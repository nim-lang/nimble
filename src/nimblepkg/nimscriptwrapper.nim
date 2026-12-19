# Copyright (C) Andreas Rumpf. All rights reserved.
# BSD License. Look at license.txt for more info.

## Implements the new configuration system for Nimble. Uses Nim as a
## scripting language.

import std/options as stdoptions
import std/tempfiles
import hashes, os, strutils, tables, times
import compat/json
import common, options, cli, tools
import compat/osproc

type
  Flags = TableRef[string, seq[string]]
  ExecutionResult*[T] = object
    success*: bool
    command*: string
    arguments*: seq[string]
    flags*: Flags
    retVal*: T
    stdout*: string

const
  internalCmd = "e"
  nimscriptApi = staticRead("nimscriptapi.nim")
  printPkgInfo = "printPkgInfo"

proc isCustomTask(actionName: string, options: Options): bool =
  options.action.typ == actionCustom and actionName != printPkgInfo

proc needsLiveOutput(actionName: string, options: Options, isHook: bool): bool =
  let isCustomTask = isCustomTask(actionName, options)
  return isCustomTask or isHook or actionName == ""

proc writeExecutionOutput(data: string) =
  # TODO: in the future we will likely want this to be live, users will
  # undoubtedly be doing loops and other crazy things in their top-level
  # Nimble files.
  display("Info", data)

proc getNimblecache(scriptName: string, options: Options): string =
  ## Where the NimScript made from .nimble files is kept: in the global nimble
  ## dir, like `buildtemp`, so never inside a project. That of a .nimble file in
  ## nimble's own temp dir (a copy made to read it) is kept in that dir, so it
  ## goes when the dir does.
  let tempDir = existingNimbleTempDir()
  if tempDir.len > 0 and scriptName.isSubdirOf(tempDir):
    tempDir / "nimblecache"
  else:
    expandTilde(options.config.nimbleDir).absolutePath() / "nimblecache"

proc execNimscript(nimBin: Option[string],
  nimbleFile, nimsFile, actionName: string, options: Options, isHook: bool
): tuple[output: string, exitCode: int, stdout: string] =
  # Next to the .nims file, under a name of its own: nimble processes running
  # the same script at once must not share it.
  let (outHandle, outFile) = createTempFile("nimscript_", ".out",
                                            nimsFile.parentDir)
  outHandle.close()
  let
    isCustomTask = isCustomTask(actionName, options)
    compFlags = if isCustomTask: join(options.getCompilationFlags(), " ")
      else: ""

  # Set environment variable with visited hooks to prevent recursion
  # This ensures child nimble processes know which hooks have already been executed
  if isHook:
    putEnv("NIMBLE_VISITED_HOOKS", serializeVisitedHooks(options.visitedHooks))

  let nimbleVersion = common.nimbleVersion.split(".")
  var cmd = (
    "$# e $# $# --colors:on $# $# $# $# $# $# $# $# $#" % [
      nimBin.getNimBin,
      # Nim would also apply the config files of every directory above
      # `nimsFile`, which have nothing to do with the package.
      "--hints:off --verbosity:0 --skipParentCfg",
      "--define:nimbleExe=" & getAppFilename().quoteShell,
      "--define:NimbleVersion=" & common.nimbleVersion,
      "--define:NimbleMajor=" & nimbleVersion[0],
      "--define:NimbleMinor=" & nimbleVersion[1],
      "--define:NimblePatch=" & nimbleVersion[2],
      compFlags,
      nimsFile.quoteShell,
      nimbleFile.quoteShell,
      outFile.quoteShell,
      actionName
    ]
  ).strip()

  if isCustomTask:
    for i in options.action.arguments:
      cmd &= " " & i.quoteShell()
    cmd &= " " & join(options.action.custRunFlags, " ")

  displayDebug("Executing", cmd)

  if needsLiveOutput(actionName, options, isHook):
    result.exitCode = execCmd(cmd)
  else:
    # We want to capture any possible errors when parsing a .nimble
    # file's metadata. See #710.
    (result.stdout, result.exitCode) = execCmdEx(cmd)
  if outFile.fileExists():
    result.output = outFile.readFile()
    if options.shouldRemoveTmp(outFile):
      discard outFile.tryRemoveFile()

proc getNimsFile(scriptName: string, options: Options): string =
  # Create .nims and .ini file out of .nimble file in nimblecache
  let
    scriptName = scriptName.absolutePath()

    nimbleLastModified = getAppFilename().getLastModificationTime()
    cacheDir = getNimblecache(scriptName, options)

    # nimscriptapi.nim caching
    nhash = $($nimbleLastModified).hash().abs()
    nimscriptApiFile = cacheDir / ("nimscriptapi_" & nhash).addFileExt("nim")

    # .nims and .ini caching
    shash = $(scriptName & $nimbleLastModified).hash().abs()
    prjCacheDir = cacheDir / scriptName.splitFile().name & "_" & shash
    # Named after the package, as `projectName()` gives this file's name, also
    # in the modules the .nimble file imports.
    nimsFile = prjCacheDir / scriptName.extractFilename().changeFileExt("nims")
    # The .nimble file's code goes in a module of its own: in the module
    # `version` (from `version.nimble`), `version = "0.1.0"` would also find
    # the module, and so would `author` and the other fields. The module has a
    # dir of its own, so that a package named `nimblescript` can't clash.
    scriptModule = prjCacheDir / "nimblescript" / "nimblescript.nim"
    iniFile = nimsFile.changeFileExt("ini")

  # Create nimscriptapi.nim unique to this version of nimble
  if not fileExists(nimscriptApiFile):
    createDir(cacheDir)
    writeFile(nimscriptApiFile, nimscriptApi)

  # Create .nims file contents
  if not fileExists(nimsFile) or not fileExists(scriptModule):
    createDir(scriptModule.parentDir())
    writeFile(scriptModule, """
import system except getCommand, setCommand, switch, `--`, thisDir,
  packageName, version, author, description, license, srcDir, binDir, backend,
  skipDirs, skipFiles, skipExt, installDirs, installFiles, installExt, bin, foreignDeps,
  requires, requiresData, task, packageName, isMainModule

import strutils
import "$1"

include "$2"

onExit()
""" % [nimscriptApiFile.replace("\\", "/"), scriptName.replace("\\", "/")])
    writeFile(nimsFile, "import \"nimblescript/nimblescript\"\n")
    discard tryRemoveFile(iniFile)

  result = nimsFile

proc getIniFile*(scriptName: string, options: Options, nimBin: Option[string]): string =
  let
    nimsFile = getNimsFile(scriptName, options)

  result = nimsFile.changeFileExt(".ini")

  let
    isIniResultCached =
      result.fileExists() and result.getLastModificationTime() >
      scriptName.getLastModificationTime()

  if not isIniResultCached:
    let (output, exitCode, stdout) = execNimscript(
      nimBin, scriptName, nimsFile, printPkgInfo, options, isHook=false
    )

    if exitCode == 0 and output.len != 0:
      result.writeFile(output)
      stdout.writeExecutionOutput()
    else:
      raise nimbleError(stdout & "\nprintPkgInfo() failed")

proc execScript(
  nimBin: Option[string], scriptName, actionName: string, options: Options, isHook: bool
): ExecutionResult[bool] =
  let nimsFile = getNimsFile(scriptName, options)

  let (output, exitCode, stdout) =
    execNimscript(
      nimBin, scriptName, nimsFile, actionName, options, isHook
    )

  if exitCode != 0:
    if isCustomTask(actionName, options) and not isHook:
      # The task ran with live output, so its errors are already visible.
      # Propagate its exit code so `nimble <task>` is usable in scripts/CI.
      raise nimbleQuit(exitCode)
    let errMsg =
      if stdout.len != 0:
        stdout
      else:
        "Exception raised during nimble script execution"
    raise nimbleError(errMsg)

  let
    j =
      if output.len != 0:
        parseJson(output)
      else:
        parseJson("{}")

  result.flags = newTable[string, seq[string]]()
  result.success = j{"success"}.getBool()
  result.command = j{"command"}.getStr()
  if "project" in j:
    result.arguments.add j["project"].getStr()
  if "flags" in j:
    for flag, vals in j["flags"].pairs:
      result.flags[flag] = @[]
      for val in vals.items():
        result.flags[flag].add val.getStr()
  result.retVal = j{"retVal"}.getBool()

  stdout.writeExecutionOutput()

proc execTask*(nimBin: Option[string], scriptName, taskName: string,
    options: Options): ExecutionResult[bool] =
  ## Executes the specified task in the specified script.
  ##
  ## `scriptName` should be a filename pointing to the nimscript file.
  display("Executing",  "task $# in $#" % [taskName, scriptName],
          priority = HighPriority)

  result = execScript(nimBin, scriptName, taskName, options, isHook=false)

proc execHook*(nimBin: Option[string], scriptName, actionName: string, before: bool,
    options: Options): ExecutionResult[bool] =
  ## Executes the specified action's hook. Depending on ``before``, either
  ## the "before" or the "after" hook.
  ##
  ## `scriptName` should be a filename pointing to the nimscript file.
  let hookName =
    if before: actionName.toLowerAscii & "Before"
    else: actionName.toLowerAscii & "After"
  display("Attempting", "to execute hook $# in $#" % [hookName, scriptName],
          priority = MediumPriority)

  result = execScript(nimBin, scriptName, hookName, options, isHook=true)

proc hasTaskRequestedCommand*(execResult: ExecutionResult): bool =
  ## Determines whether the last executed task used ``setCommand``
  return execResult.command != internalCmd

proc listTasks*(nimBin: Option[string], scriptName: string, options: Options) =
  discard execScript(nimBin, scriptName, "", options, isHook=false)
