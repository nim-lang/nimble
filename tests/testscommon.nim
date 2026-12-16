# Copyright (C) the Nimble contributors. All rights reserved.
# BSD License. Look at license.txt for more info.

{.used.}

import sequtils, strutils, strformat, os, osproc, sugar, unittest, macros
import pkg/checksums/sha1

import nimblepkg/cli
from nimblepkg/common import cd, nimblePackagesDirName, ProcessOutput
from nimblepkg/developfile import developFileVersion

const
  stringNotFound* = -1
  pkgAUrl* = "https://github.com/jmgomez/packagea.git"
  pkgBUrl* = "https://github.com/jmgomez/packageb.git"
  pkgBinUrl* = "https://github.com/jmgomez/packagebin.git"
  pkgBin2Url* = "https://github.com/jmgomez/packagebin2.git"
  pkgMultiUrl = "https://github.com/nimble-test/multi"
  pkgMultiAlphaUrl* = &"{pkgMultiUrl}?subdir=alpha"
  pkgMultiBetaUrl* = &"{pkgMultiUrl}?subdir=beta"

proc testTempBase(): string {.used.} =  # unused on Windows (see testWorkDir below)
  ## Base dir for the out-of-repo test work tree. On macOS getTempDir() yields a
  ## /var/folders/… path, but /var is a symlink to /private/var and nimble
  ## reports the resolved path — so canonicalize here, otherwise test path
  ## comparisons against installDir would mismatch nimble's output.
  result = getTempDir()
  try: result = result.expandFilename
  except CatchableError: discard

let
  rootDir = getCurrentDir().parentDir
  nimblePath* = rootDir / "src" / addFileExt("nimble", ExeExt)
  nimbleCompilePath = rootDir / "src" / "nimble.nim"
  testWorkDir =
    when defined(windows):
      # Windows MAX_PATH (260): a deep temp base plus packages with long nested
      # paths (e.g. nim-libp2p → lsquic/boringssl testdata, ~150 chars on their
      # own) overflow it. Keep the short in-repo location on Windows — the
      # out-of-repo move is only about local-dev git hygiene on unix.
      getEnv("NIMBLE_TEST_DIR", rootDir / "tests")
    else:
      getEnv("NIMBLE_TEST_DIR", testTempBase() / "nimble_test_dir")
  installDir* = testWorkDir / "nimbleDir"
  # Absolute path to the tests/ dir with the checked-in fixtures (package lists,
  # develop fixtures, …). Tests that `cd` into installDir (now outside the repo)
  # must reach fixtures through this, not via cwd-relative `../` paths.
  testsDir* = rootDir / "tests"
  buildTests* = rootDir / "buildTests"
  pkgsDir* = installDir / nimblePackagesDirName

proc execNimble*(args: varargs[string]): ProcessOutput =
  var quotedArgs = @args
  quotedArgs.insert("--info")
  quotedArgs.insert("--noColor")
  if not args.anyIt("--nimbleDir:" in it or "-l"  == it or "--local" == it):
    quotedArgs.insert("--nimbleDir:" & installDir)
  # `refresh` is the one action where -g/--global means something beyond "use
  # the global nimble dir": it selects refreshing every globally known package
  # over the current project's dependencies. Adding it here would rob those
  # tests of the ability to exercise the project path, so they pass it (or not)
  # themselves.
  if not args.anyIt("-l" == it or "--local" == it or "refresh" == it):
    quotedArgs.insert("--global") #default to global mode for tests
  quotedArgs.insert(nimblePath)
  quotedArgs = quotedArgs.map((x: string) => x.quoteShell)

  let path {.used.} = getCurrentDir().parentDir() / "src"

  var cmd =
    when not defined(windows):
      "PATH=" & path & ":$PATH " & quotedArgs.join(" ")
    else:
      quotedArgs.join(" ")
  when defined(macosx):
    # TODO: Yeah, this is really specific to my machine but for my own sanity...
    cmd = "DYLD_LIBRARY_PATH=/usr/local/opt/openssl@1.1/lib " & cmd

  result = execCmdEx(cmd)
  checkpoint(cmd)
  checkpoint(result.output)

proc execNimbleYes*(args: varargs[string]): ProcessOutput =
  # issue #6314
  execNimble(@args & "-y")

proc execBin*(name: string): tuple[output: string, exitCode: int] =
  var
    cmd = installDir / "bin" / name

  when defined(windows):
    cmd = "cmd /c " & cmd & ".cmd"

  result = execCmdEx(cmd)

template verify*(res: (string, int)) =
  let r = res
  checkpoint r[0]
  check r[1] == QuitSuccess

proc processOutput*(output: string): seq[string] =
  checkpoint(output)
  result = output.strip.splitLines().filter(
    (x: string) => (
      x.len > 0 and
      "Using env var NIM_LIB_PREFIX" notin x
    )
  )

macro defineInLinesProc(procName, extraLine: untyped): untyped  =
  var LinesType = quote do: seq[string]
  if extraLine[0].kind != nnkDiscardStmt:
    LinesType = newTree(nnkVarTy, LinesType)

  let linesParam = ident("lines")
  let linesLoopCounter = ident("i")

  result = quote do:
    proc `procName`*(`linesParam`: `LinesType`, msg: string): bool =
      let msgLines = msg.splitLines
      for msgLine in msgLines:
        let msgLine = msgLine.normalize
        var msgLineFound = false
        for `linesLoopCounter`, line in `linesParam`:
          if msgLine in line.normalize:
            msgLineFound = true
            `extraLine`
            break
        if not msgLineFound:
          return false
      return true

defineInLinesProc(inLines): discard
defineInLinesProc(inLinesOrdered): lines = lines[i + 1 .. ^1]

proc hasLineStartingWith*(lines: seq[string], prefix: string): bool =
  for line in lines:
    if line.strip(trailing = false).startsWith(prefix):
      return true
  return false

proc getPackageDir*(pkgCacheDir, pkgDirPrefix: string, fullPath = true): string =
  for kind, dir in walkDir(pkgCacheDir):
    if kind != pcDir or not dir.startsWith(pkgCacheDir / pkgDirPrefix):
      continue
    let pkgChecksumStartIndex = dir.rfind('-')
    if pkgChecksumStartIndex == -1:
      continue
    let pkgChecksum = dir[pkgChecksumStartIndex + 1 .. ^1]
    if pkgChecksum.isValidSha1Hash():
      return if fullPath: dir else: dir.splitPath.tail
  return ""

proc packageDirExists*(pkgCacheDir, pkgDirPrefix: string): bool =
  getPackageDir(pkgCacheDir, pkgDirPrefix).len > 0

proc safeMoveFile(src, dest: string) =
  try:
    moveFile(src, dest)
  except OSError:
    copyFile(src, dest)
    removeFile(src)

proc uninstallDeps*() =
  ## Uninstalls all installed dependencies.
  ## Useful for cleaning up after a test case
  let (output, _) = execNimble("list", "-i")
  for line in output.splitLines:
    let package = line.split("  ")[0]
    if package != "":
      discard execNimbleYes("uninstall", "-i", package)


template testRefresh*(body: untyped) =
  # Backup current config
  let configFile {.inject.} = getConfigDir() / "nimble" / "nimble.ini"
  let configBakFile = getConfigDir() / "nimble" / "nimble.ini.bak"
  if fileExists(configFile):
    safeMoveFile(configFile, configBakFile)

  try:
    createDir(getConfigDir() / "nimble")
    body
  finally:
    removeFile configFile
    if fileExists(configBakFile):
      safeMoveFile(configBakFile, configFile)

template usePackageListFile*(fileName: string, body: untyped) =
  testRefresh():
    # Override the default list: adding a list named "local" leaves the
    # official URLs enabled, so even local fixtures depend on network access.
    # Restore the shared cache too, so later tests do not inherit this fixture.
    let cacheFile = installDir / "packages_official.json"
    let hadCache = fileExists(cacheFile)
    let cachedContent = if hadCache: readFile(cacheFile) else: ""
    try:
      writeFile(configFile, """
        [PackageList]
        name = "official"
        path = "$1"
      """.unindent % fileName.absolutePath().replace("\\", "\\\\"))
      # --packageListOnly: these fixtures only want the package list swapped in.
      # A plain `refresh` inside a package also fetches its dependency clones,
      # which needs the project to resolve — several fixtures deliberately don't.
      check execNimble(["refresh", "--packageListOnly"]).exitCode == QuitSuccess
      body
    finally:
      if hadCache:
        createDir(installDir)
        writeFile(cacheFile, cachedContent)
      else:
        removeFile(cacheFile)

template cleanFile*(fileName: string) =
  removeFile fileName
  defer: removeFile fileName

macro cleanFiles*(fileNames: varargs[string]) =
  result = newStmtList()
  for fn in fileNames:
    result.add quote do: cleanFile(`fn`)

template cleanDir*(dirName: string) =
  removeDir dirName
  defer: removeDir dirName

template createTempDir*(dirName: string) =
  createDir dirName
  defer: removeDir dirName

template cdCleanDir*(dirName: string, body: untyped) =
  cleanDir dirName
  createDir dirName
  cd dirName:
    body

template withEnv*(vars: openArray[(string, string)], body: untyped) =
  ## Runs `body` with the environment variables `vars` set, then puts them back.
  var previous: seq[(string, string, bool)]
  for (name, value) in vars:
    previous.add (name, getEnv(name), existsEnv(name))
    putEnv(name, value)
  try:
    body
  finally:
    for (name, value, existed) in previous:
      if existed: putEnv(name, value)
      else: delEnv(name)

template withTempDir*(dir: string, body: untyped) =
  ## Runs `body` with `dir` as the temp dir (`getTempDir()`), on every platform.
  withEnv({"TMPDIR": dir, "TMP": dir, "TEMP": dir}):
    body

proc filesList(filesNames: seq[string]): string =
  for fileName in filesNames:
    result.addQuoted fileName
    result.add ','

proc developFile*(includes: seq[string], dependencies: seq[string]): string =
  result = """{"version":$#,"includes":[$#],"dependencies":[$#]}""" %
    [$developFileVersion, filesList(includes), filesList(dependencies)]

proc writeDevelopFile*(path: string, includes: seq[string],
                      dependencies: seq[string]) =
  writeFile(path, developFile(includes, dependencies))

# Set env var to propagate nimble binary path
putEnv("NIMBLE_TEST_BINARY_PATH", nimblePath)

setVerbosity(MediumPriority)
setShowColor(false)

# Always recompile.
block:
  # Verbose name is used for exit code so assert is clearer
  let (output, nimbleCompileExitCode) = execCmdEx("nim c " & nimbleCompilePath)
  doAssert nimbleCompileExitCode == QuitSuccess, output

# Test timing instrumentation — compile with -d:timedTests to enable
when defined(timedTests):
  import std/times, std/algorithm, std/exitprocs

  type
    TestTiming = object
      suite: string
      test: string
      duration: Duration

    TimingFormatter = ref object of OutputFormatter
      currentSuite: string
      suiteStart: DateTime
      testStart: DateTime
      timings: seq[TestTiming]

  method suiteStarted(f: TimingFormatter, suiteName: string) =
    f.currentSuite = suiteName
    f.suiteStart = times.now()

  method testStarted(f: TimingFormatter, testName: string) =
    f.testStart = times.now()

  method testEnded(f: TimingFormatter, testResult: TestResult) =
    f.timings.add(TestTiming(
      suite: f.currentSuite,
      test: testResult.testName,
      duration: times.now() - f.testStart))

  method suiteEnded(f: TimingFormatter) =
    f.timings.add(TestTiming(
      suite: f.currentSuite,
      test: "[total]",
      duration: times.now() - f.suiteStart))

  var timingFmt = TimingFormatter()
  addOutputFormatter(timingFmt)

  proc printTimingReport() =
    var sorted = timingFmt.timings.filterIt(it.duration.inMilliseconds > 0)
    sorted.sort proc(a, b: TestTiming): int = cmp(b.duration, a.duration)
    echo ""
    echo "=== Test Timing Report (slowest first) ==="
    for t in sorted:
      let ms = t.duration.inMilliseconds
      if t.test == "[total]":
        echo &"  [{ms:>8}ms] SUITE: {t.suite}"
      else:
        echo &"  [{ms:>8}ms]   {t.suite} > {t.test}"
    echo "==========================================="

  addExitProc printTimingReport
