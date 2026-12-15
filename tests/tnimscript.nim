# Copyright (C) the Nimble contributors. All rights reserved.
# BSD License. Look at license.txt for more info.

{.used.}

import unittest, os, strutils, sequtils
import std/options as stdoptions
import std/tables
import testscommon
from nimblepkg/common import cd
import nimblepkg/[declarativeparser, options, packageinfotypes, packageparser,
  version]

template withEnv(vars: openArray[(string, string)], body: untyped) =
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

suite "nimscript":
  test "collects feature blocks as VM metadata and through fallback":
    let testDir = "test_vm_features"
    removeDir(testDir)
    createDir(testDir)
    defer:
      removeDir(testDir)
    writeFile(testDir / "vmfeatures.nimble", """
const packageVersion = "0.1.0"
let featureDependency = "stew >= 0.2.0[featA, featB]"
const includeExtraDependency = true

version = packageVersion
author = "test"
description = "VM feature test"
license = "MIT"

feature "feature1":
  requires featureDependency
  if includeExtraDependency:
    requires "results"

feature "empty":
  discard

dev:
  requires "unittest2"
""")

    var vmOptions = initOptions()
    vmOptions.nimBin = stdoptions.some(vmOptions.makeNimBin("nim"))
    let vmPkgInfo = getPkgInfoVm(testDir, vmOptions, stdoptions.some("nim"))

    var fallbackOptions = initOptions()
    fallbackOptions.nimBin = stdoptions.some(fallbackOptions.makeNimBin("nim"))
    let fallbackPkgInfo = getPkgInfo(
      testDir, fallbackOptions, stdoptions.some("nim"), pikRequires
    )

    for pkgInfo in [vmPkgInfo, fallbackPkgInfo]:
      check pkgInfo.isNimScript
      check "feature1" in pkgInfo.features
      check "empty" in pkgInfo.features
      check "dev" in pkgInfo.features
      if "feature1" in pkgInfo.features:
        check pkgInfo.features["feature1"] == @[
          parseRequires("stew >= 0.2.0[featA, featB]"),
          parseRequires("results"),
        ]
      if "empty" in pkgInfo.features:
        check pkgInfo.features["empty"].len == 0
      if "dev" in pkgInfo.features:
        check pkgInfo.features["dev"] == @[parseRequires("unittest2")]

  test "can install nimscript package":
    cleanDir installDir
    cd "nimscript":
      let
        nim = findExe("nim").relativePath(base = getCurrentDir())
      check execNimbleYes(["install", "--nim:" & nim]).exitCode == QuitSuccess

  test "before/after install pkg dirs are correct":
    cleanDir installDir
    cd "nimscript":
      let (output, exitCode) = execNimbleYes(["install", "--nim:nim"])
      check exitCode == QuitSuccess
      check output.contains("Before build")
      check output.contains("After build")
      let lines = output.strip.processOutput()
      for line in lines:
        if line.startsWith("Before PkgDir:"):
          check line.endsWith("tests" / "nimscript")
      let afterPkgDirLine = lines.filterIt(it.startsWith("After PkgDir:"))[0]
      check afterPkgDirLine.startsWith("After PkgDir:")
      let packageDir = getPackageDir(pkgsDir, "nimscript-0.1.0")
      check afterPkgDirLine.strip(trailing = true).endsWith(packageDir)

  test "before/after on build":
    cd "nimscript":
      let (output, exitCode) = execNimble([
        "build", "--nim:" & findExe("nim"), "--silent"])
      check exitCode == QuitSuccess
      check output.contains("Before build")
      check output.contains("After build")
      check not output.contains("Verifying")

  test "can execute nimscript tasks":
    cd "nimscript":
      let (output, exitCode) = execNimble("work")
      let lines = output.strip.processOutput()
      check exitCode == QuitSuccess
      check lines[^1] == "10"

  test "can use nimscript's setCommand":
    cd "nimscript":
      let (output, exitCode) = execNimble("cTest")
      let lines = output.strip.processOutput()
      check exitCode == QuitSuccess
      check "Execution finished".normalize in lines[^1].normalize

  test "can use nimscript's setCommand with flags":
    cd "nimscript":
      let (output, exitCode) = execNimble("--debug", "cr")
      let lines = output.strip.processOutput()
      check exitCode == QuitSuccess
      check inLines(lines, "Hello World")

  test "can use nimscript with repeated flags (issue #329)":
    cd "nimscript":
      let (output, exitCode) = execNimble("--debug", "repeated")
      let lines = output.strip.processOutput()
      check exitCode == QuitSuccess
      var found = false
      for line in lines:
        if line.contains("--define:foo"):
          found = true
      check found == true

  test "can list nimscript tasks":
    cd "nimscript":
      let (output, exitCode) = execNimble("tasks")
      check "work".normalize in output.normalize
      check "test description".normalize in output.normalize
      check exitCode == QuitSuccess

  test "can use pre/post hooks":
    cd "nimscript":
      let (output, exitCode) = execNimble("hooks")
      let lines = output.strip.processOutput()
      check exitCode == QuitSuccess
      check inLines(lines, "First")
      check inLines(lines, "middle")
      check inLines(lines, "last")

  test "pre hook can prevent action":
    cd "nimscript":
      let (output, exitCode) = execNimble("hooks2")
      let lines = output.strip.processOutput()
      check exitCode == QuitFailure
      check(not inLines(lines, "Shouldn't happen"))
      check inLines(lines, "Hook prevented further execution")

  test "nimble script api":
    cd "nimscript":
      let (output, exitCode) = execNimble("api")
      let lines = output.strip.processOutput()
      check exitCode == QuitSuccess
      check inLines(lines, "thisDirCT: " & getCurrentDir())
      check inLines(lines, "PKG_DIR: " & getCurrentDir())
      check inLines(lines, "thisDir: " & getCurrentDir())

  test "nimscript evaluation error message":
    cd "invalidPackage":
      let (output, exitCode) = execNimble("check")
      let lines = output.strip.processOutput()
      check(lines.inLines("undeclared identifier: 'thisFieldDoesNotExist'"))
      check exitCode == QuitFailure

  test "can accept short flags (#329)":
    cd "nimscript":
      let (_, exitCode) = execNimble("c", "-d:release", "nimscript.nim")
      check exitCode == QuitSuccess

  test "a config.nims in the temp or home dir doesn't apply to a nimble file's NimScript":
    # Nim applies the config files of every directory above the script it
    # runs. None of them belongs to the package.
    let lab = getTempDir() / "tnimscriptconfig"
    removeDir(lab)
    defer: removeDir(lab)
    for dir in ["tmp", "home"]:
      createDir(lab / dir)
      writeFile(lab / dir / "config.nims",
                "writeFile(" & escape(lab / dir & "_config_ran") & ", \"\")\n")
    let tmp = lab / "tmp"
    withEnv({"TMPDIR": tmp, "TMP": tmp, "TEMP": tmp, "HOME": lab / "home"}):
      cd "nimscript":
        let (output, exitCode) = execNimble("work")
        check exitCode == QuitSuccess
        check output.strip.processOutput()[^1] == "10"
    check not fileExists(lab / "tmp_config_ran")
    check not fileExists(lab / "home_config_ran")

  test "a nimble file's NimScript files stay out of the temp dir":
    # `--debug` keeps the output file, so it is checked too.
    let tmp = getTempDir() / "tnimscripttemp"
    removeDir(tmp)
    createDir(tmp)
    defer: removeDir(tmp)
    withEnv({"TMPDIR": tmp, "TMP": tmp, "TEMP": tmp}):
      cd "nimscript":
        check execNimble("--debug", "work").exitCode == QuitSuccess
    let leftOver = toSeq(walkDir(tmp, relative = true)).mapIt(it.path)
    check leftOver == newSeq[string]()

  test "a package named like a .nimble field can be read":
    # The code of `version.nimble` used to be in the module `version`,
    # which `version = "0.1.0"` then found next to the field.
    let dir = getTempDir() / "tnimscriptfieldname"
    removeDir(dir)
    defer: removeDir(dir)
    for name in ["version", "author", "description", "license"]:
      createDir(dir / name)
      writeFile(dir / name / name & ".nimble", """
version = "0.1.0"
author = "test"
description = "A package named like a field"
license = "MIT"
""")
      cd dir / name:
        let (output, exitCode) = execNimble("dump")
        checkpoint output
        check exitCode == QuitSuccess
        check output.contains("name: \"" & name & "\"")
        check output.contains("version: \"0.1.0\"")

  test "projectName() gives the package's name in modules the .nimble imports":
    let dir = getTempDir() / "tnimscriptprojectname"
    removeDir(dir)
    defer: removeDir(dir)
    # `nimblescript` and `version` check that the module nimble keeps the
    # .nimble file's code in clashes neither with the package nor with a field.
    for name in ["foo", "version", "nimblescript"]:
      createDir(dir / name)
      writeFile(dir / name / "build_helpers.nim",
        "proc defaultBinary*(): string = projectName()\n")
      writeFile(dir / name / name & ".nimble", """
import ./build_helpers

version = "0.1.0"
author = "test"
description = "Names its binary from a module it imports"
license = "MIT"
bin = @[defaultBinary()]
""")
      cd dir / name:
        let (output, exitCode) = execNimble("dump")
        checkpoint output
        check exitCode == QuitSuccess
        check output.contains("bin: \"" & name.addFileExt(ExeExt) & "\"")

  test "isMainModule is true in the .nimble and the .nimble can declare it":
    # Nim's own nim.nimble includes lib/system/compilation.nim, which declares
    # `isMainModule` next to the version numbers.
    let dir = getTempDir() / "tnimscriptismainmodule"
    removeDir(dir)
    defer: removeDir(dir)
    createDir(dir / "usesit")
    writeFile(dir / "usesit" / "usesit.nimble", """
version = "0.1.0"
author = "test"
description = (when isMainModule: "main" else: "not main")
license = "MIT"
""")
    createDir(dir / "declaresit")
    writeFile(dir / "declaresit" / "consts.nim",
      "const isMainModule* = false\n")
    writeFile(dir / "declaresit" / "declaresit.nimble", """
include "consts.nim"
version = "0.1.0"
author = "test"
description = "Declares isMainModule"
license = "MIT"
""")
    cd dir / "usesit":
      let (output, exitCode) = execNimble("dump")
      checkpoint output
      check exitCode == QuitSuccess
      check output.contains("desc: \"main\"")
    cd dir / "declaresit":
      let (output, exitCode) = execNimble("dump")
      checkpoint output
      check exitCode == QuitSuccess
      check output.contains("version: \"0.1.0\"")
