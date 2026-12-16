## Utility API for Nim package managers.
## (c) 2021 Andreas Rumpf

import std/strutils

import compiler/[ast, idents, options, pathutils, lineinfos]
import compiler/[renderer]
from compiler/nimblecmd import getPathVersionChecksum

import compat/[msgs, sequtils, syntaxes]
import version, packageinfotypes, packageinfo, options, packageparser, cli,
  packagemetadatafile, common
import sha1hashes, vcstools, urls
import std/[tables, strformat, os, options, sets, tempfiles]
import tools

type
  NimbleFileIssue* = enum
    ## Conditions the declarative parser detected that prevent fully static
    ## parsing. Most route the nimble file to the VM parser fallback so the
    ## value can be evaluated; a parse error is a genuine failure instead.
    nfiParseError          ## hard parse/validation error (syntax, invalid literal)
    nfiNestedRequires      ## `requires` nested in control flow, or a call
                           ## spelled another way Nim allows
    nfiTaskRequires        ## `taskRequires`, which only the VM parser reads.
                           ## Only the root package's are ever used, so only
                           ## its load sends the file to the VM for them.
    nfiNonLiteralVersion   ## `version` assigned a non-string-literal expression
    nfiNonLiteralSrcDir    ## `srcDir` assigned a non-string-literal expression
    nfiNonLiteralSeq       ## `bin`/`paths` seq with non-string-literal contents
    nfiNonLiteralMetadata  ## a `dump`-only metadata field (author, license, ...)
                           ## that can't be read statically: assigned a
                           ## non-literal, written in old-style call form, or
                           ## `namedBin`, written any way. Deliberately NOT part of
                           ## `requiresVmFallback` — solving never looks at these
                           ## fields, so only full-metadata readers need to care.
    nfiIniFormat           ## the INI format nimble files had before NimScript
                           ## (`[Package]`, `version: "1.0"`, `Requires: "a, b"`).
                           ## It parses as Nim but means something else, so
                           ## packageparser's INI reader reads it instead.

  NimbleFileInfo* = object
    nimbleFile*: string
    requires*: seq[string]
    srcDir*: string
    binDir*: string
    version*: string
    tasks*: seq[(string, string)]
    features*: Table[string, seq[string]]
    bin*: Table[string, string]
    paths*: seq[string]
    preHooks*: HashSet[string]
    postHooks*: HashSet[string]
    # Metadata only full-info readers (`nimble dump`) need. See #1857.
    packageName*: string
    author*: string
    description*: string
    license*: string
    backend*: string
    testEntryPoint*: string
    skipDirs*: seq[string]
    skipFiles*: seq[string]
    skipExt*: seq[string]
    installDirs*: seq[string]
    installFiles*: seq[string]
    installExt*: seq[string]
    entryPoints*: seq[string]
    foreignDeps*: seq[string]
    issues*: set[NimbleFileIssue]
      ## Problems found while parsing; empty means fully statically parseable.
    declarativeParserErrorLines*: seq[string]

proc hasErrors*(info: NimbleFileInfo): bool =
  nfiParseError in info.issues

proc nestedRequires*(info: NimbleFileInfo): bool =
  nfiNestedRequires in info.issues

proc requiresVmFallback*(info: NimbleFileInfo, readTaskRequires = false): bool =
  ## `readTaskRequires` is for the root package, the only one whose task
  ## requirements are used.
  {nfiNestedRequires, nfiNonLiteralVersion, nfiNonLiteralSrcDir, nfiNonLiteralSeq} *
    info.issues != {} or (readTaskRequires and nfiTaskRequires in info.issues)

proc newNimbleParserConfig(): ConfigRef =
  ## A compiler `ConfigRef` for statically parsing nimble files. Notes/warnings
  ## are silenced and message output is routed nowhere (`m.errorOutputs = {}`),
  ## so parse diagnostics — including from unrelated packages read during a
  ## solve — never leak to stdout/stderr and pollute machine-readable output
  ## like `nimble dump` (#1717). `errorCounter` still increments, so callers can
  ## detect failures via `conf.errorCounter`.
  result = newConfigRef()
  result.foreignPackageNotes = {}
  result.notes = {}
  result.mainPackageNotes = {}
  result.errorMax = high(int)
  result.m.errorOutputs = {}

proc eqIdent(a, b: string): bool {.inline.} =
  a.len > 0 and b.len > 0 and a[0] == b[0] and cmpIgnoreStyle(a, b) == 0

const knownCalls = ["requires", "feature", "dev", "task", "foreignDep",
                    "before", "after"]
  ## Calls the parser reads, spelled the only way it matches them.

proc respelledCall(name: string): string =
  ## The call in `knownCalls` that Nim reads `name` as when it is spelled
  ## another way (`re_quires`, `foreigndep`), or "" if there is none.
  for call in knownCalls:
    if name != call and eqIdent(name, call):
      return call

proc collectRequiresFromNode(n: PNode, result: var seq[string]) =
  case n.kind
  of nkStmtList, nkStmtListExpr:
    for child in n:
      collectRequiresFromNode(child, result)
  of nkCallKinds:
    if n[0].kind == nkIdent and n[0].ident.s == "requires":
      for i in 1 ..< n.len:
        var ch = n[i]
        while ch.kind in {nkStmtListExpr, nkStmtList} and ch.len > 0:
          ch = ch.lastSon
        if ch.kind in {nkStrLit .. nkTripleStrLit}:
          result.add ch.strVal
    else:
      for child in n:
        collectRequiresFromNode(child, result)
  else:
    discard

proc validateNoNestedRequires(nfl: var NimbleFileInfo, n: PNode, conf: ConfigRef, inControlFlow: bool = false) =
  case n.kind
  of nkStmtList, nkStmtListExpr:
    for child in n:
      validateNoNestedRequires(nfl, child, conf, inControlFlow)
  of nkWhenStmt, nkIfStmt, nkIfExpr, nkElifBranch, nkElse, nkElifExpr, nkElseExpr:
    for child in n:
      validateNoNestedRequires(nfl, child, conf, true)
  of nkCallKinds:
    if n[0].kind == nkIdent:
      let
        name = n[0].ident.s
        respelled = respelledCall(name)
      if name == "requires":
        if inControlFlow:
          nfl.issues.incl nfiNestedRequires
          let errorLine = &"{nfl.nimbleFile}({n.info.line}, {n.info.col}) 'requires' cannot be nested inside control flow statements"
          nfl.declarativeParserErrorLines.add errorLine
      elif eqIdent(name, "taskRequires"):
        # taskRequires is not supported in declarative parser yet. Nim reads
        # `taskrequires` as the same call (#1889).
        nfl.issues.incl nfiTaskRequires
        let errorLine = &"{nfl.nimbleFile}({n.info.line}, {n.info.col}) 'taskRequires' is not supported in declarative parser"
        nfl.declarativeParserErrorLines.add errorLine
      elif respelled.len > 0:
        # Only the exact spelling is read here, so let the VM read the others
        # rather than silently dropping them.
        nfl.issues.incl nfiNestedRequires
        let errorLine = &"{nfl.nimbleFile}({n.info.line}, {n.info.col}) '{name}' is only read as '{respelled}' by the VM parser"
        nfl.declarativeParserErrorLines.add errorLine
      else:
        for child in n:
          validateNoNestedRequires(nfl, child, conf, inControlFlow)
    else:
      for child in n:
        validateNoNestedRequires(nfl, child, conf, inControlFlow)
  else:
    # Requires inside nested declarations are evaluated by NimScript and cannot
    # be represented by the declarative parser.
    for child in n:
      validateNoNestedRequires(nfl, child, conf, true)

proc flagNonLiteralSeq(nfl: var NimbleFileInfo, info: TLineInfo, msg: string,
                       issue = nfiNonLiteralSeq) =
  nfl.issues.incl issue
  nfl.declarativeParserErrorLines.add(
    &"{nfl.nimbleFile}({info.line}, {info.col}) {msg}")

proc extractSeqLiteral(n: PNode, nfl: var NimbleFileInfo, varName: string,
                       issue = nfiNonLiteralSeq): seq[string] =
  ## Extracts a sequence literal of the form @["item1", "item2"]. A non-literal
  ## element or shape (e.g. `bin = @[appName]`) can't be read statically, so it
  ## is flagged for the VM parser rather than reported as a compiler error.
  ## `issue` says which fallback it triggers: `bin`/`paths` feed the solver, so
  ## they flag `nfiNonLiteralSeq`; metadata-only seqs flag `nfiNonLiteralMetadata`.
  if n.kind == nkPrefix and n[0].kind == nkIdent and n[0].ident.s == "@":
    if n[1].kind == nkBracket:
      for item in n[1]:
        if item.kind in {nkStrLit .. nkTripleStrLit}:
          result.add item.strVal
        else:
          nfl.flagNonLiteralSeq(item.info, &"'{varName}' sequence items must be string literals; falling back to the VM parser", issue)
    else:
      nfl.flagNonLiteralSeq(n.info, &"'{varName}' must be assigned a sequence of strings; falling back to the VM parser", issue)
  else:
    nfl.flagNonLiteralSeq(n.info, &"'{varName}' must be assigned a sequence with @ prefix; falling back to the VM parser", issue)

const metadataFields = [
  "packageName", "name", "author", "description", "license", "backend",
  "testEntryPoint", "skipDirs", "skipFiles", "skipExt", "installDirs",
  "installFiles", "installExt", "entryPoints"]

proc isMetadataField(name: string): bool =
  ## True for the .nimble fields only full-metadata readers (`nimble dump`) need.
  ## The solver never looks at them, which is why they get their own fallback
  ## flag instead of joining `requiresVmFallback`. See #1857.
  metadataFields.anyIt(eqIdent(name, it))

proc extractMetadataAsgn(n: PNode, nfl: var NimbleFileInfo) =
  ## Reads one `<metadata field> = <literal>` assignment. A non-literal value
  ## flags `nfiNonLiteralMetadata` so the field is evaluated by the VM parser
  ## rather than silently reported as empty.
  # `name` is the nimscript alias of `packageName`.
  let key = if eqIdent(n[0].ident.s, "name"): "packageName" else: n[0].ident.s
  # The NimbleFileInfo field is named after its .nimble key, so the identifier
  # passed in is also what the assignment is matched against.
  template str(field: untyped) =
    if eqIdent(key, astToStr(field)):
      if n[1].kind in {nkStrLit .. nkTripleStrLit}:
        nfl.field = n[1].strVal
      else:
        nfl.issues.incl nfiNonLiteralMetadata
        nfl.declarativeParserErrorLines.add(
          &"{nfl.nimbleFile}({n[1].info.line}, {n[1].info.col}) '{key}' is not a string literal; falling back to the VM parser")
  template strs(field: untyped) =
    if eqIdent(key, astToStr(field)):
      nfl.field = extractSeqLiteral(n[1], nfl, key, nfiNonLiteralMetadata)

  str packageName
  str author
  str description
  str license
  str backend
  str testEntryPoint
  strs skipDirs
  strs skipFiles
  strs skipExt
  strs installDirs
  strs installFiles
  strs installExt
  strs entryPoints

proc validateFileUrlRequires(nfl: var NimbleFileInfo, n: PNode, conf: ConfigRef, currentFeature: string = "", options: Options) =
  if options.isFilePathDiscovering:
    return
  let pkgPaths = options.filePathPkgs.mapIt(it.myPath)
  let isAllowedToHaveFileUrlRequires = nfl.nimbleFile in pkgPaths
  case n.kind
  of nkStmtList, nkStmtListExpr:
    for child in n:
      validateFileUrlRequires(nfl, child, conf, currentFeature, options)
  of nkCallKinds:
    if n[0].kind == nkIdent and n[0].ident.s == "requires":
      for i in 1 ..< n.len:
        var ch = n[i]
        while ch.kind in {nkStmtListExpr, nkStmtList} and ch.len > 0:
          ch = ch.lastSon
        if ch.kind in {nkStrLit .. nkTripleStrLit}:
          let requireStr = ch.strVal
          if requireStr.isFileURL and not isAllowedToHaveFileUrlRequires:
            let errorLine = &"{nfl.nimbleFile}({n.info.line}, {n.info.col}) 'file://' requires are only allowed in top level requires or requires opened from a file:// require"
            # echo "Allowed to have file:// requires: ", isAllowedToHaveFileUrlRequires
            # echo "Package paths: ", pkgPaths
            # echo "Nimble file: ", nfl.nimbleFile
            # writeStackTrace()
            raise nimbleError(errorLine)
    else:
      for child in n:
        validateFileUrlRequires(nfl, child, conf, currentFeature, options)
  else:
    discard

proc extractFeatures(featureNode: PNode, conf: ConfigRef, nfl: var NimbleFileInfo, featureName: string = "", options: Options): seq[string] =
  ## Extracts requirements from a feature declaration
  if featureNode.kind in {nkStmtList, nkStmtListExpr}:
    for stmt in featureNode:
      if stmt.kind in nkCallKinds and stmt[0].kind == nkIdent and
         stmt[0].ident.s == "requires":
        var requires: seq[string]
        collectRequiresFromNode(stmt, requires)
        result.add requires
        # Validate file:// requires in this feature context
        validateFileUrlRequires(nfl, stmt, conf, featureName, options)

proc extractHooksOnly(n: PNode, result: var NimbleFileInfo) =
  ## Extract only before/after install hooks from conditional blocks.
  ## Does not extract requires or other declarations.
  case n.kind
  of nkStmtList, nkStmtListExpr:
    for child in n:
      extractHooksOnly(child, result)
  of nkIfStmt, nkWhenStmt:
    for branch in n:
      extractHooksOnly(branch, result)
  of nkElifBranch, nkElifExpr, nkElse, nkElseExpr:
    for child in n:
      extractHooksOnly(child, result)
  of nkCallKinds:
    if n[0].kind == nkIdent:
      case n[0].ident.s
      of "before":
        if n.len >= 3 and n[1].kind == nkIdent and n[1].ident.s == "install":
          result.preHooks.incl("install")
      of "after":
        if n.len >= 3 and n[1].kind == nkIdent and n[1].ident.s == "install":
          result.postHooks.incl("install")
      else:
        discard
  else:
    discard

const safeNimbleOps = [
  # Dependency declarations
  "requires",
  # Feature declarations
  "feature", "dev",
  # Block definitions (not executed during parsing)
  "task", "before", "after",
  # Foreign dependency declaration
  "foreignDep",
  # Task dependency declaration
  "taskrequires",
  # Compiler switch declaration
  "switch",
  # Old-style nimble metadata (used as calls instead of assignments in some packages)
  "version", "author", "description", "license", "name",
  "srcDir", "srcdir",
  "bin", "binDir",
  "skipDirs", "skipFiles", "skipExt",
  "installDirs", "installFiles", "installExt",
  "packageName", "backend",
  # Safe output
  "echo",
]

proc isSafeOp(name: string): bool =
  for op in safeNimbleOps:
    if cmpIgnoreStyle(name, op) == 0:
      return true
  return false

proc hasSideEffects(n: PNode): bool =
  ## Detects if the AST contains operations that may have side effects.
  ## Uses a whitelist approach: only known-safe operations are allowed.
  ## Any unrecognized call at the top level or in when/if blocks is treated
  ## as potentially having side effects.
  case n.kind
  of nkStmtList, nkStmtListExpr:
    for child in n:
      if hasSideEffects(child):
        return true
  of nkIfStmt, nkWhenStmt:
    for branch in n:
      if hasSideEffects(branch):
        return true
  of nkElifBranch, nkElifExpr:
    # First child is the condition (e.g., defined(windows)), last child is the body.
    # Only check the body — conditions are compile-time expressions without side effects.
    if n.len > 1 and hasSideEffects(n[^1]):
      return true
  of nkElse, nkElseExpr:
    for child in n:
      if hasSideEffects(child):
        return true
  of nkCallKinds:
    if n[0].kind == nkIdent:
      let name = n[0].ident.s
      if name in ["task", "before", "after"]:
        # Block definitions - their body is not executed during parsing
        return false
      if not isSafeOp(name):
        return true
  of nkAsgn, nkFastAsgn:
    # Property assignments (version = ..., srcDir = ..., etc.) are safe
    discard
  of nkCommentStmt, nkEmpty, nkImportStmt, nkFromStmt, nkIncludeStmt:
    discard
  else:
    discard
  return false

proc contentHasStateModifyingOps*(content: string): bool =
  ## Parses nimble file content and checks if it contains state-modifying operations.
  var conf = newNimbleParserConfig()
  let fileIdx = fileInfoIdx(conf, AbsoluteFile "memory.nimble")
  let stream = llStreamOpen(content)
  var parser: Parser
  openParser(parser, fileIdx, stream, newIdentCache(), conf)
  let ast = parseAll(parser)
  result = hasSideEffects(ast)
  closeParser(parser)

proc mentions(n: PNode, ident: string): bool =
  ## Whether the identifier `ident` appears anywhere in `n`.
  if n.kind == nkIdent:
    return eqIdent(n.ident.s, ident)
  for child in n:
    if child.mentions(ident):
      return true

proc extract(n: PNode, conf: ConfigRef, result: var NimbleFileInfo, options: Options)  {.raises: [CatchableError].}=
  validateNoNestedRequires(result, n, conf)
  if n.kind notin {nkStmtList, nkStmtListExpr} and n.mentions("namedBin"):
    # Only the VM parser reads `namedBin`, however it is written: an entry
    # (`namedBin["src/app"] = "tool"`), a whole table, a loop, a `when` branch.
    result.issues.incl nfiNonLiteralMetadata
  case n.kind
  of nkStmtList, nkStmtListExpr:
    for child in n:
      extract(child, conf, result, options)
  of nkBracket:
    # A `[Package]` section header. NimScript can't have a bare array as a
    # statement, so this is an INI-format file.
    result.issues.incl nfiIniFormat
  of nkIfStmt, nkWhenStmt:
    # Only extract hooks from conditional blocks, not requires or other declarations
    extractHooksOnly(n, result)
  of nkCallKinds:
    if n[0].kind == nkIdent:
      case n[0].ident.s
      of "requires":
        collectRequiresFromNode(n, result.requires)
        # Validate file:// requires in global scope
        validateFileUrlRequires(result, n, conf, "", options)
      of "feature":
        if n.len >= 3 and n[1].kind in {nkStrLit .. nkTripleStrLit}:
          let featureName = n[1].strVal
          if not result.features.hasKey(featureName):
            result.features[featureName] = @[]
          result.features[featureName] = extractFeatures(n[2], conf, result, featureName, options)
      of "dev":
        let featureName = "dev"
        if not result.features.hasKey(featureName):
          result.features[featureName] = @[]
        result.features[featureName] = extractFeatures(n[1], conf, result, featureName, options)
      of "task":
        if n.len >= 3 and n[1].kind == nkIdent and
            n[2].kind in {nkStrLit .. nkTripleStrLit}:
          result.tasks.add((n[1].ident.s, n[2].strVal))
      of "foreignDep":
        if n.len >= 2 and n[1].kind in {nkStrLit .. nkTripleStrLit}:
          result.foreignDeps.add n[1].strVal
      of "before":
        if n.len >= 3 and n[1].kind == nkIdent and n[1].ident.s == "install":
          result.preHooks.incl("install")
      of "after":
        if n.len >= 3 and n[1].kind == nkIdent and n[1].ident.s == "install":
          result.postHooks.incl("install")
      else:
        # Old-style call form (`author "x"`) carries a value the assignment
        # walker never sees. Flag it so full-metadata readers fall back to the
        # VM instead of silently reporting the field as empty.
        if isMetadataField(n[0].ident.s) or eqIdent(n[0].ident.s, "version"):
          result.issues.incl nfiNonLiteralMetadata
  of nkAsgn, nkFastAsgn:
    if n[0].kind == nkIdent and eqIdent(n[0].ident.s, "srcDir"):
      if n[1].kind in {nkStrLit .. nkTripleStrLit}:
        result.srcDir = n[1].strVal
      else:
        result.issues.incl nfiNonLiteralSrcDir
        result.declarativeParserErrorLines.add(
          &"{result.nimbleFile}({n[1].info.line}, {n[1].info.col}) 'srcDir' is not a string literal; falling back to the VM parser")
    elif n[0].kind == nkIdent and eqIdent(n[0].ident.s, "binDir"):
      if n[1].kind in {nkStrLit .. nkTripleStrLit}:
        result.binDir = n[1].strVal
      else:
        result.issues.incl nfiNonLiteralSrcDir
        result.declarativeParserErrorLines.add(
          &"{result.nimbleFile}({n[1].info.line}, {n[1].info.col}) 'binDir' is not a string literal; falling back to the VM parser")
    elif n[0].kind == nkIdent and eqIdent(n[0].ident.s, "version"):
      if n[1].kind in {nkStrLit .. nkTripleStrLit}:
        result.version = n[1].strVal
      else:
        # A non-literal version (e.g. `version = versionAsStr` imported from
        # another module) can't be read statically. Don't hard-fail — flag the
        # file as needing the VM parser2.
        result.issues.incl nfiNonLiteralVersion
        result.declarativeParserErrorLines.add(
          &"{result.nimbleFile}({n[1].info.line}, {n[1].info.col}) 'version' is not a string literal; falling back to the VM parser")
    elif n[0].kind == nkIdent and eqIdent(n[0].ident.s, "bin"):
      let binSeq = extractSeqLiteral(n[1], result, "bin")
      for bin in binSeq:
        when defined(windows):
          var bin = bin & ".exe"
          result.bin[bin] = bin
        else:
          result.bin[bin] = bin
    elif n[0].kind == nkIdent and eqIdent(n[0].ident.s, "paths"):
      let pathsSeq = extractSeqLiteral(n[1], result, "paths")
      result.paths = pathsSeq
    elif n[0].kind == nkIdent and isMetadataField(n[0].ident.s):
      extractMetadataAsgn(n, result)
    else:
      discard
  else:
    discard

proc isNimbleFileNim(nimbleFilePath: string): bool =
  # Nim 1.x distributions ship `compiler.nimble` (renamed to `nim.nimble` in
  # 2.x). Both refer to the compiler package and need the special version
  # extraction path that walks `compiler/compilation.nim` instead of treating
  # `version = NimVersion` as an invalid string-literal assignment.
  let file = nimbleFilePath.splitFile
  let nimbleFile = file.name & file.ext
  nimbleFile == "nim.nimble" or nimbleFile == "compiler.nimble"

proc getNimCompilationPath*(nimbleFile: string): string =
  ## Extracts the path to the Nim compilation.nim file from the nimble file
  var conf = newNimbleParserConfig()
  
  let fileIdx = fileInfoIdx(conf, AbsoluteFile nimbleFile)
  var parser: Parser
  var includePath = ""
  if setupParser(parser, fileIdx, newIdentCache(), conf):
    let ast = parseAll(parser)
    proc findIncludePath(n: PNode) =
      case n.kind
      of nkStmtList, nkStmtListExpr:
        for child in n:
          findIncludePath(child)
      of nkIncludeStmt:
        # Found an include statement
        if n.len > 0 and n[0].kind in {nkStrLit..nkTripleStrLit}:
          includePath = n[0].strVal
          # echo "Found include: ", includePath
      else:
        for i in 0..<n.safeLen:
          findIncludePath(n[i])

    findIncludePath(ast)
    closeParser(parser)
  
  if includePath.len > 0:
    if includePath.contains("compilation.nim"):
      result = nimbleFile.parentDir / includePath

proc extractNimVersion*(nimbleFile: string): string =
  ## Extracts Nim version numbers from the system's compilation.nim file
  ## using the compiler API.
  var compilationPath = getNimCompilationPath(nimbleFile)
  
  if not fileExists(compilationPath):
    return ""  
  # Now parse the compilation.nim file to get version numbers
  var major, minor, patch = 0
  
  var conf = newNimbleParserConfig()
  
  let compFileIdx = fileInfoIdx(conf, AbsoluteFile compilationPath)
  var parser: Parser
  if setupParser(parser, compFileIdx, newIdentCache(), conf):
    let ast = parseAll(parser)

    # Process AST to find NimMajor, NimMinor, NimPatch definitions
    proc processNode(n: PNode) =
      case n.kind
      of nkStmtList, nkStmtListExpr:
        for child in n:
          processNode(child)
      of nkConstSection:
        for child in n:
          if child.kind == nkConstDef:
            var identName = ""
            case child[0].kind
            of nkPostfix:
              if child[0][1].kind == nkIdent:
                identName = child[0][1].ident.s
            of nkIdent:
              identName = child[0].ident.s
            of nkPragmaExpr:
              # Handle pragma expression (like NimMajor* {.intdefine.})
              if child[0][0].kind == nkIdent:
                identName = child[0][0].ident.s
              elif child[0][0].kind == nkPostfix and child[0][0][1].kind == nkIdent:
                identName = child[0][0][1].ident.s
            else: discard
              # echo "Unhandled node kind for const name: ", child[0].kind
            # Extract value
            if child.len > 2:
              case child[2].kind
              of nkIntLit:
                let value = child[2].intVal.int
                case identName
                of "NimMajor": major = value
                of "NimMinor": minor = value
                of "NimPatch": patch = value
                else: discard
              else:
                discard
      else:
        discard

    processNode(ast)
    closeParser(parser)
  # echo "Extracted version: ", major, ".", minor, ".", patch
  return &"{major}.{minor}.{patch}"

proc parseRequiresFile*(requiresFile: string): seq[string] =
  ## Parse a plain text requires file.
  ## Each line should contain a requirement (like "nim >= 1.6.0", "stew", "file:///path/to/package", etc.)
  ## Empty lines and lines starting with # are ignored.
  if not fileExists(requiresFile):
    return
  for line in lines(requiresFile):
    let trimmedLine = line.strip()
    # Skip empty lines and comments
    if trimmedLine.len > 0 and not trimmedLine.startsWith("#"):
      result.add(trimmedLine)

proc extractRequiresFromFile*(nimbleFileDir: string): seq[string] =
  ## Extract requires from a "requires" file in the same directory as the nimble file.
  let requiresFile = nimbleFileDir / "requires"
  if fileExists(requiresFile):
    return parseRequiresFile(requiresFile)
  return @[]

proc extractRequiresInfo*(nimbleFile: string, options: Options): NimbleFileInfo =
  ## Extract the `requires` information from a Nimble file. This does **not**
  ## evaluate the Nimble file. Errors are produced on stderr/stdout and are
  ## formatted as the Nim compiler does it. The parser uses the Nim compiler
  ## as an API. The result can be empty, this is not an error, only parsing
  ## errors are reported.
  result.nimbleFile = nimbleFile
  if isNimbleFileNim(nimbleFile):
    let nimVersion = extractNimVersion(nimbleFile)
    result.version = nimVersion
    return result
  var conf = newNimbleParserConfig()
  conf.structuredErrorHook = proc(
      config: ConfigRef, info: TLineInfo, msg: string, severity: Severity
  ) {.gcsafe.} =
    localError(config, info, warnUser, msg)

  let fileIdx = fileInfoIdx(conf, AbsoluteFile nimbleFile)
  var parser: Parser
  if setupParser(parser, fileIdx, newIdentCache(), conf):
    let ast = parseAll(parser)
    extract(ast, conf, result, options)
    closeParser(parser)
  if conf.errorCounter > 0:
    result.issues.incl nfiParseError

  # Add requires from external requires file
  let nimbleDir = nimbleFile.splitFile.dir
  let additionalRequires = extractRequiresFromFile(nimbleDir)
  result.requires.add(additionalRequires)

proc extractRequiresInfoFromContent*(content: string, options: Options): NimbleFileInfo =
  ## Extract requires information from nimble file content (as a string).
  ## This is useful for parsing content obtained via `git show` without
  ## needing to write to a temp file.
  var conf = newNimbleParserConfig()
  conf.structuredErrorHook = proc(
      config: ConfigRef, info: TLineInfo, msg: string, severity: Severity
  ) {.gcsafe.} =
    localError(config, info, warnUser, msg)

  # Create a dummy file index for the parser (it needs one for error reporting)
  let fileIdx = fileInfoIdx(conf, AbsoluteFile "memory.nimble")
  let stream = llStreamOpen(content)
  var parser: Parser
  openParser(parser, fileIdx, stream, newIdentCache(), conf)
  let ast = parseAll(parser)
  extract(ast, conf, result, options)
  closeParser(parser)
  if conf.errorCounter > 0:
    result.issues.incl nfiParseError

proc isParsableByDeclarative*(content: string, options: Options): bool =
  ## Check if nimble file content can be fully parsed by the declarative parser.
  ## Returns true if the content has no errors and no nested requires
  ## (i.e., requires inside if/when blocks that need VM evaluation).
  ## `nfiNonLiteralMetadata` is excluded: callers here want name/version/requires,
  ## never the metadata fields that flag it (#1857). So is `nfiTaskRequires`:
  ## these are dependencies, whose task requirements are never used.
  let info = extractRequiresInfoFromContent(content, options)
  result = info.issues - {nfiNonLiteralMetadata, nfiTaskRequires} == {}

type PluginInfo* = object
  builderPatterns*: seq[(string, string)]

proc extractPlugin(
    nimscriptFile: string, n: PNode, conf: ConfigRef, result: var PluginInfo
) =
  case n.kind
  of nkStmtList, nkStmtListExpr:
    for child in n:
      extractPlugin(nimscriptFile, child, conf, result)
  of nkCallKinds:
    if n[0].kind == nkIdent:
      case n[0].ident.s
      of "builder":
        if n.len >= 3 and n[1].kind in {nkStrLit .. nkTripleStrLit}:
          result.builderPatterns.add((n[1].strVal, nimscriptFile))
      else:
        discard
  else:
    discard

proc extractPluginInfo*(nimscriptFile: string, info: var PluginInfo) =
  var conf = newNimbleParserConfig()

  let fileIdx = fileInfoIdx(conf, AbsoluteFile nimscriptFile)
  var parser: Parser
  if setupParser(parser, fileIdx, newIdentCache(), conf):
    extractPlugin(nimscriptFile, parseAll(parser), conf, info)
    closeParser(parser)

const Operators* = {'<', '>', '=', '&', '@', '!', '^'}

proc token(s: string, idx: int, lit: var string): int =
  var i = idx
  if i >= s.len:
    return i
  while s[i] in Whitespace:
    inc(i)
  case s[i]
  of Letters, '#':
    lit.add s[i]
    inc i
    while i < s.len and s[i] notin (Whitespace + {'@', '#'}):
      lit.add s[i]
      inc i
  of '0' .. '9':
    while i < s.len and s[i] in {'0' .. '9', '.'}:
      lit.add s[i]
      inc i
  of '"':
    inc i
    while i < s.len and s[i] != '"':
      lit.add s[i]
      inc i
    inc i
  of Operators:
    while i < s.len and s[i] in Operators:
      lit.add s[i]
      inc i
  else:
    lit.add s[i]
    inc i
  result = i

iterator tokenizeRequires*(s: string): string =
  var start = 0
  var tok = ""
  while start < s.len:
    tok.setLen 0
    start = token(s, start, tok)
    yield tok


iterator splitRequirements(require: string): string =
  ## Split package requirements on commas outside dependency feature lists.
  var bracketDepth = 0
  var start = 0
  for i, c in require:
    case c
    of '[':
      inc bracketDepth
    of ']':
      if bracketDepth > 0:
        dec bracketDepth
    of ',':
      if bracketDepth == 0:
        yield require[start ..< i].strip
        start = i + 1
    else:
      discard

  if start < require.len:
    yield require[start .. ^1].strip
  else:
    yield ""

proc parseRequiresWithFeatures(require: string): seq[(PkgTuple, seq[string])] =
  # Features are expressed as require[feature1, feature2]. The version range
  # may appear before or after that suffix, so remove only the bracketed list.
  for req in splitRequirements(require):
    if req.len == 0:
      continue

    let openBracket = req.find('[')
    let closeBracket = req.find(']', openBracket + 1)
    if openBracket >= 0 and closeBracket > openBracket:
      let features = req[openBracket + 1 ..< closeBracket]
        .split(",").mapIt(it.strip)
      let requireStr = (req[0 ..< openBracket] & req[closeBracket + 1 .. ^1]).strip
      result.add((parseRequires(requireStr), features))
    else:
      result.add((parseRequires(req), @[]))

proc getRequires*(nimbleFileInfo: NimbleFileInfo, pkgActiveFeatures: var Table[PkgTuple, seq[string]]): seq[PkgTuple] =
  for require in nimbleFileInfo.requires:
    for (pkgTuple, activeFeatures) in parseRequiresWithFeatures(require):
      if activeFeatures.len > 0:      
        # displayInfo &"Package {nimbleFileInfo.nimbleFile} Found active features {activeFeatures} for {pkgTuple}", priority = HighPriority
        pkgActiveFeatures[pkgTuple] = activeFeatures

      result.add(pkgTuple)

proc getFeatures*(nimbleFileInfo: NimbleFileInfo): Table[string, seq[PkgTuple]] =
  result = initTable[string, seq[PkgTuple]]()
  for feature, requires in nimbleFileInfo.features:
    result[feature] = requires.map(parseRequires)

proc copyDirRec(src, dest: string) =
  ## Recursively copy a directory, skipping nimbledeps and nimcache.
  createDir(dest)
  for kind, path in walkDir(src):
    let name = path.extractFilename
    if name in ["nimbledeps", "nimcache"]:
      continue
    let destPath = dest / name
    if kind == pcFile:
      copyFile(path, destPath)
    elif kind == pcDir:
      copyDirRec(path, destPath)

proc isInPkgCache(pkgDir: string, options: Options): bool =
  ## Check if the given directory is inside the pkgcache.
  options.pkgCachePath.len > 0 and pkgDir.startsWith(options.pkgCachePath)

proc fileHasStateModifyingOps*(nimbleFile: string): bool =
  ## Parses a nimble file and checks if it contains state-modifying operations.
  var conf = newNimbleParserConfig()
  let fileIdx = fileInfoIdx(conf, AbsoluteFile nimbleFile)
  var parser: Parser
  if setupParser(parser, fileIdx, newIdentCache(), conf):
    let ast = parseAll(parser)
    result = hasSideEffects(ast)
    closeParser(parser)

proc getPkgInfoMaybeInTempDir(pkgDir: string, options: Options, nimBin: string, nimbleFile: string): PackageInfo =
  ## Runs getPkgInfo, potentially in a temp directory copy.
  ## Only copies to temp dir when the package is in pkgcache AND has state-modifying ops.
  ## This prevents the VM parser from creating files/directories in pkgcache.
  let nimBinOpt = some(nimBin)
  if not isInPkgCache(pkgDir, options):
    return getPkgInfoVm(pkgDir, options, nimBinOpt)
  if not fileHasStateModifyingOps(nimbleFile):
    return getPkgInfoVm(pkgDir, options, nimBinOpt)
  let tempDir = createTempDir("vmparse_", "", getNimbleTempDir())
  try:
    copyDirRec(pkgDir, tempDir)
    result = getPkgInfoVm(tempDir, options, nimBinOpt)
    # Update myPath to point back to original location
    let nimbleFileName = result.myPath.extractFilename
    result.myPath = pkgDir / nimbleFileName
  finally:
    # Clean up temp directory
    if dirExists(tempDir):
      try:
        removeDir(tempDir)
      except CatchableError:
        discard # Ignore cleanup errors

proc toRequiresInfo*(pkgInfo: PackageInfo, options: Options, nimBin: Option[string], nimbleFileInfo: Option[NimbleFileInfo] = none(NimbleFileInfo),
                     readTaskRequires = false): PackageInfo =
  #For nim we only need the version. Since version is usually in the form of `version = $NimMajor & "." & $NimMinor & "." & $NimPatch
  #we need to use the vm to get the version. Another option could be to use the binary and ask for the version
  # echo "toRequiresInfo: ", $pkgInfo.basicInfo, $pkgInfo.requires
  result = pkgInfo
  # Resolve nimBin from parameter, memoized bootstrap, or raise NeedsNimBinError.
  # Uses memoized bootstrap result when available, avoiding repeated resolution.
  proc resolveNimBinOrBootstrap(nimBin: Option[string], options: Options): string =
    if nimBin.isSome: return nimBin.unsafeGet
    if options.satResult.bootstrapNim.nimResolved.pkg.isSome:
      return options.satResult.bootstrapNim.nimResolved.getNimBin()
    raise newNimbleError[NeedsNimBinError]("VM parser needed but no Nim binary available yet")

  if pkgInfo.myPath.splitFile.ext == ".babel":
    let msg = &"Package '{pkgInfo.basicInfo.name}' version {pkgInfo.basicInfo.version} uses the unsupported .babel format — skipping. Migrate to a .nimble file."
    display("Warning", msg, Warning, HighPriority)
    raise newNimbleError[BabelPackageError](msg)

  let nimbleFileInfo = nimbleFileInfo.get(extractRequiresInfo(pkgInfo.myPath, options))
  result.requires = getRequires(nimbleFileInfo, result.activeFeatures)
  if pkgInfo.basicInfo.name.isNim:
    return result
  if pkgInfo.infoKind != pikFull: #dont update as full implies pik requires
    result.infoKind = pikRequires

  # The INI reader needs no Nim. `nimble check` sends INI files there too: the
  # declarative parser has no reading of them to check.
  let iniFormat = nfiIniFormat in nimbleFileInfo.issues
  let usedVmFallback = not iniFormat and
    nimbleFileInfo.requiresVmFallback(readTaskRequires) and
    options.action.typ != actionCheck
  if iniFormat:
    result = getPkgInfoFromFile(nimBin, result.myPath, options)
  elif usedVmFallback: #When checking we want to fail on porpuse
    let resolvedBin = resolveNimBinOrBootstrap(nimBin, options)

    if options.verbosity <= LowPriority:
      for line in nimbleFileInfo.declarativeParserErrorLines:
        displayWarning line

    result = getPkgInfoMaybeInTempDir(result.myPath.parentDir, options, resolvedBin, result.myPath)
    for line in nimbleFileInfo.declarativeParserErrorLines:
      if line notin result.declarativeParserErrors:
        result.declarativeParserErrors.add(line)

  if not result.isNimScript and not iniFormat:
    result.features = getFeatures(nimbleFileInfo)
  # A VM fallback has already evaluated these fields. Do not replace them with
  # the declarative parser's incomplete values (for example, non-literal paths).
  if not usedVmFallback and not iniFormat:
    result.binDir = nimbleFileInfo.binDir
    result.srcDir = nimbleFileInfo.srcDir
    result.paths = nimbleFileInfo.paths
  fillMetaData(result, result.getRealDir(), false, options)

  # A develop dependency is a working copy, so its revision is whatever HEAD is
  # right now. 
  if result.isLink:
    let realDir = result.getRealDir()
    try:
      result.metaData.vcsRevision = getVcsRevision(realDir)
    except CatchableError:
      # Not a repository we can read - keep whatever the metadata had.
      discard
    if result.metaData.url.len == 0:
      try:
        result.metaData.url = getRemoteFetchUrl(
          realDir, getCorrespondingRemoteAndBranch(realDir).remote)
      except CatchableError:
        discard
  
  if pkgInfo.infoKind == pikRequires:
    result.bin = nimbleFileInfo.bin #Noted that we are not parsing namedBins here, they are only parsed wit full info
  result.preHooks = result.preHooks + nimbleFileInfo.preHooks
  result.postHooks = result.postHooks + nimbleFileInfo.postHooks

proc fillPkgBasicInfo(pkgInfo: var PackageInfo, nimbleFileInfo: NimbleFileInfo) =
  let (_, _, checksum) = getPathVersionChecksum(nimbleFileInfo.nimbleFile.splitPath.tail)
  let sha1Checksum = 
    try:
      initSha1Hash(checksum)
    except InvalidSha1HashError:
      notSetSha1Hash
  pkgInfo.basicInfo.name = nimbleFileInfo.nimbleFile.splitFile.name
  pkgInfo.basicInfo.checksum = sha1Checksum
  pkgInfo.myPath = nimbleFileInfo.nimbleFile
  pkgInfo.basicInfo.version = newVersion nimbleFileInfo.version
  pkgInfo.srcDir = nimbleFileInfo.srcDir
  pkgInfo.binDir = nimbleFileInfo.binDir

proc getNimPkgInfo*(dir: string, options: Options, nimBin: Option[string]): PackageInfo =
  let nimbleFile = dir / "nim.nimble"
  assert fileExists(nimbleFile), "Nim.nimble file not found in " & dir
  let nimbleFileInfo = extractRequiresInfo(nimbleFile, options)
  result = initPackageInfo()
  fillPkgBasicInfo(result, nimbleFileInfo)
  result = toRequiresInfo(result, options, nimBin, some nimbleFileInfo)

proc fillPkgFullInfo(pkgInfo: var PackageInfo, nimbleFileInfo: NimbleFileInfo) =
  ## Copies the metadata that otherwise only the VM parser produces, so a full
  ## PackageInfo can be built without a Nim binary. Mirrors the `[Package]`
  ## section of readPackageInfoFromNimble (packageparser.nim). See #1857.
  if nimbleFileInfo.packageName.len > 0:
    pkgInfo.basicInfo.name = nimbleFileInfo.packageName
  pkgInfo.author = nimbleFileInfo.author
  pkgInfo.description = nimbleFileInfo.description
  pkgInfo.license = nimbleFileInfo.license
  pkgInfo.skipDirs = nimbleFileInfo.skipDirs
  pkgInfo.skipFiles = nimbleFileInfo.skipFiles
  pkgInfo.skipExt = nimbleFileInfo.skipExt
  pkgInfo.installDirs = nimbleFileInfo.installDirs
  pkgInfo.installFiles = nimbleFileInfo.installFiles
  pkgInfo.installExt = nimbleFileInfo.installExt
  pkgInfo.entryPoints = nimbleFileInfo.entryPoints
  pkgInfo.testEntryPoint = nimbleFileInfo.testEntryPoint
  pkgInfo.foreignDeps = nimbleFileInfo.foreignDeps
  pkgInfo.backend =
    if nimbleFileInfo.backend.len == 0: "c"
    elif nimbleFileInfo.backend.normalize == "javascript": "js"
    else: nimbleFileInfo.backend.toLowerAscii()
  for (task, _) in nimbleFileInfo.tasks:
    pkgInfo.nimbleTasks.incl task.normalize
  # toRequiresInfo only copies `bin` when it was handed a pikRequires package,
  # so set it here — and give the js backend the extension the VM would.
  pkgInfo.bin.clear()
  for bin, src in nimbleFileInfo.bin:
    if pkgInfo.backend == "js":
      pkgInfo.bin[bin.changeFileExt("js")] = src
    else:
      pkgInfo.bin[bin] = src

proc getPkgInfoFromDirWithDeclarativeParser(dir: string, options: Options, nimBin: Option[string],
                                            shouldError: bool = true,
                                            preParsed: Option[NimbleFileInfo] = none(NimbleFileInfo),
                                            readTaskRequires = false): PackageInfo =
  ## `preParsed` lets a caller that already parsed the nimble file hand the
  ## result over instead of paying for a second parse.
  let nimbleFileInfo =
    if preParsed.isSome: preParsed.get
    else: extractRequiresInfo(findNimbleFile(dir, shouldError, options), options)
  let nimbleFile = nimbleFileInfo.nimbleFile
  result = initPackageInfo()
  fillPkgBasicInfo(result, nimbleFileInfo)
  if not nimbleFile.startsWith(options.getPkgsDir):
    result.source = psDevelop
  else:
    # A package whose .nimble file lives under pkgs2 is an installed package.
    # Mark it as such so getRealDir() does not append srcDir (installed packages
    # keep their sources at the package root). Mirrors the legacy reader
    # (packageparser.nim) and getInstalledPkgsMin (packageinfo.nim).
    result.source = psInstalled
  result.metadata = loadMetaData(result.getNimbleFileDir(), raiseIfNotFound = false, options)
  result = toRequiresInfo(result, options, nimBin, some nimbleFileInfo, readTaskRequires)
  # Uphold the invariant withinRange(pkgInfo, range) relies on (packageinfo.nim): for a
  # non-installed (develop) package the ordinary version is part of specialVersions.
  # Mirrors the legacy reader (packageparser.nim:330) — installed packages instead get
  # this from their metadata file, so they are left untouched here. Without it, concrete
  # version ranges on develop deps are false negatives. Done after toRequiresInfo, which
  # can replace `metadata`.
  if not nimbleFile.startsWith(options.getPkgsDir) and
      result.basicInfo.version != notSetVersion:
    result.metadata.specialVersions.incl result.basicInfo.version

proc tryGetPkgInfoFullDeclarativeFromFile*(nimbleFile: string, options: Options,
                                          nimBin: Option[string]): Option[PackageInfo] =
  ## Full package metadata read straight from the .nimble AST, so read-only
  ## consumers (`nimble dump`) neither need a Nim binary nor install one just to
  ## print a package's fields (#1857).
  ##
  ## Returns `none` whenever anything at all stopped the file from parsing
  ## cleanly — a non-literal value, old-style call metadata, `namedBin`,
  ## `taskRequires`, nested requires, a syntax error. The caller must then fall
  ## back to the VM parser, which is the only way those files can be read.
  if nimbleFile.len == 0 or nimbleFile.splitFile.name.isNim:
    # nim's own nimble file takes a bespoke, version-only path.
    return none(PackageInfo)
  let nimbleFileInfo = extractRequiresInfo(nimbleFile, options)
  if nimbleFileInfo.issues != {}:
    return none(PackageInfo)
  var pkgInfo = getPkgInfoFromDirWithDeclarativeParser(
    nimbleFile.parentDir, options, nimBin, shouldError = true,
    preParsed = some nimbleFileInfo)
  fillPkgFullInfo(pkgInfo, nimbleFileInfo)
  pkgInfo.infoKind = pikFull
  some pkgInfo

proc convertNimAliasToNim*(pv: PkgTuple): PkgTuple =
  #Compiler needs to be treated as Nim as long as it isnt a separated package. See https://github.com/nim-lang/Nim/issues/23049
  #Also notice compiler and nim are aliases.
  if pv.name notin ["nimrod", "compiler"]: pv
  else: (name: "nim", ver: pv.ver)

proc getMinimalInfo*(pkg: PackageInfo, options: Options): PackageMinimalInfo =
  result.name = if pkg.basicInfo.name.isNim: "nim" else: pkg.basicInfo.name
  result.version = pkg.basicInfo.version
  result.requires = pkg.requires.map(convertNimAliasToNim)
  result.features = pkg.features
  result.url = pkg.metadata.url

proc getMinimalInfoFromContent*(content: string, name: string, version: Version,
                                 url: string, options: Options): Option[PackageMinimalInfo] =
  ## Try to get minimal package info by parsing nimble file content with declarative parser.
  ## Returns none if content is not parseable by declarative parser (has errors or nested requires).
  if not isParsableByDeclarative(content, options):
    return none(PackageMinimalInfo)

  let info = extractRequiresInfoFromContent(content, options)
  var pkgInfo: PackageMinimalInfo
  pkgInfo.name = if name.isNim: "nim" else: name
  pkgInfo.version = if info.version != "": newVersion(info.version) else: version
  pkgInfo.url = url

  # Parse requires from string list to PkgTuple list
  var activeFeatures = initTable[PkgTuple, seq[string]]()
  pkgInfo.features = info.getFeatures()
  pkgInfo.requires = info.getRequires(activeFeatures).map(convertNimAliasToNim)

  return some(pkgInfo)

proc getPkgInfo*(dir: string, options: Options, nimBin: Option[string],
                 level: PackageInfoKind = pikFull,
                 forValidation = false, shouldError = true,
                 readTaskRequires = false): PackageInfo =
  ## Unified entry point for package parsing. Tries declarative parser first,
  ## falls back to VM parser.
  ## level=pikFull: VM parser directly (full metadata needed anyway)
  ## level=pikRequires: declarative parser with VM fallback for files that need it
  ##   (nested requires, computed/non-literal version — see NimbleFileIssue)
  ## Read-only callers that must work without a Nim binary use
  ## `tryGetPkgInfoFullDeclarativeFromFile` instead of pikFull. See #1857.
  ## `readTaskRequires` (pikRequires only): the caller is loading the root
  ## package and needs its task requirements, which only the VM reads.
  if level == pikRequires:
    return getPkgInfoFromDirWithDeclarativeParser(dir, options, nimBin, shouldError,
                                                  readTaskRequires = readTaskRequires)
  # pikFull: go straight to VM — we need full metadata (author, license, etc.)
  # which the declarative parser can't always provide
  return getPkgInfoVm(dir, options, nimBin, forValidation)

proc getMinimalInfo*(nimbleFile: string, options: Options, nimBin: Option[string]): PackageMinimalInfo =
  #TODO we can use the new getPkgInfo to get the minimal info and add the features to the packageinfo type so this whole function can be removed
  #TODO we need to handle the url here as well.
  # declarative parser is always used
  let pkg = getPkgInfo(nimbleFile.parentDir, options, nimBin, pikRequires)
  result = pkg.getMinimalInfo(options)
