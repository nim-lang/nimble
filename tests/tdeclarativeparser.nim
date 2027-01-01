{.used.}
import unittest
import testscommon
import std/[options, tables, sequtils, os, strutils, sets, tempfiles]
import chronos
import
  nimblepkg/[packageinfotypes, packageinfo, version, options, config, declarativeparser, versiondiscovery, cli, common, packageparser]

proc getNimbleFileFromPkgNameHelper(pkgName: string, ver = VersionRange(kind: verAny)): string =
  let pv: PkgTuple = (pkgName, ver)
  var options = initOptions()
  options.nimBin = some options.makeNimBin("nim")
  options.config.packageLists["official"] = PackageList(
    name: "Official",
    urls:
      @[
        "https://raw.githubusercontent.com/nim-lang/packages/master/packages.json",
        "https://nim-lang.org/nimble/packages.json",
      ],
  )
  options.pkgCachePath = installDir / "pkgcache"
  let pkgInfo = downloadPkInfoForPv(pv, options, nimBin = some("nim"))
  pkgInfo.myPath

suite "Declarative parsing":
  setup:
    removeDir(installDir)

  test "should parse requires from a nimble file":
    # The latest nimlangserver release changes its dependencies over time, so
    # rather than listing them the test checks the declarative parser finds the
    # same ones as evaluating the nimble file with NimScript.
    let nimbleFile = getNimbleFileFromPkgNameHelper("nimlangserver")
    var options = initOptions()
    let nimbleFileInfo = extractRequiresInfo(nimbleFile, options)
    var activeFeatures = initTable[PkgTuple, seq[string]]()
    let requires = nimbleFileInfo.getRequires(activeFeatures)
    let vmRequires = getPkgInfoVm(nimbleFile.parentDir, options, some("nim")).requires

    check "nim" in requires.mapIt(it.name)
    check requires == vmRequires
  
  test "should not split dependency feature lists on commas (#1832)":
    let content = """
version = "0.1.0"
requires "figdraw[siwin, sharedlib, harfbuzz] >= 0.35.2"
requires "sigils >= 0.27.4[sigNameAsString,closures,siwin,chronos]"
requires "plaindep, otherdep"
"""
    var options = initOptions()
    let nimbleFileInfo = extractRequiresInfoFromContent(content, options)
    var activeFeatures = initTable[PkgTuple, seq[string]]()
    let requires = nimbleFileInfo.getRequires(activeFeatures)
    check requires.mapIt(it.name) == @["figdraw", "sigils", "plaindep", "otherdep"]
    check activeFeatures.len == 2
    if requires.len == 4:
      check requires[0].ver == parseVersionRange(">= 0.35.2")
      check requires[1].ver == parseVersionRange(">= 0.27.4")
      check activeFeatures.getOrDefault(requires[0]) ==
        @["siwin", "sharedlib", "harfbuzz"]
      check activeFeatures.getOrDefault(requires[1]) ==
        @["sigNameAsString", "closures", "siwin", "chronos"]

  test "minimal package info retains feature dependencies":
    let content = """
version = "0.35.2"
feature "harfbuzz":
  requires "harfbuzzy >= 0.3.0"
"""
    var options = initOptions()
    let pkgInfo = getMinimalInfoFromContent(
      content, "figdraw", newVersion("0.0.0"), "", options)

    check pkgInfo.isSome
    if pkgInfo.isSome:
      check pkgInfo.get.features.hasKey("harfbuzz")
      if pkgInfo.get.features.hasKey("harfbuzz"):
        let featureRequires = pkgInfo.get.features["harfbuzz"]
        check featureRequires.len == 1
        if featureRequires.len == 1:
          check featureRequires[0].name == "harfbuzzy"
          check featureRequires[0].ver == parseVersionRange(">= 0.3.0")

  test "should detect nested requires and fail":
    let nimbleFile = getNimbleFileFromPkgNameHelper("jester")
    var options = initOptions()
    let nimbleFileInfo = extractRequiresInfo(nimbleFile, options)

    check nimbleFileInfo.nestedRequires

  test "an INI-format nimble file is read by the INI reader":
    # pragmagic/uuids, which nim-raft requires, still has one. Read as Nim it
    # has no version, so installing it failed with "wanted >= 0.1.11 got .",
    # and `Requires:` lines were skipped altogether.
    let dir = getTempDir() / "nimble_ini_format"
    createDir(dir)
    defer: removeDir(dir)
    writeFile(dir / "uuids.nimble", """
[Package]
name = "uuids"
version: "0.1.12"
author: "Xored Software, Inc."
description: "UUID library"
license: "MIT"

[Deps]
Requires: "nim >= 1.0, isaac >= 0.1.3"
""")
    var options = initOptions()
    check not isParsableByDeclarative(readFile(dir / "uuids.nimble"), options)
    let pkgInfo = getPkgInfo(dir, options, none(string), pikRequires)
    check pkgInfo.basicInfo.version == newVersion("0.1.12")
    check pkgInfo.requires.mapIt(it.name) == @["nim", "isaac"]

  test "should parse bin from a nimble file":
    let nimbleFile = getNimbleFileFromPkgNameHelper("nimlangserver")
    var options = initOptions()
    let nimbleFileInfo = extractRequiresInfo(nimbleFile, options)
    check nimbleFileInfo.bin.len == 1
    when defined(windows):
      check nimbleFileInfo.bin["nimlangserver.exe"] == "nimlangserver.exe"
    else:
      check nimbleFileInfo.bin["nimlangserver"] == "nimlangserver"

  test "should be able to get all the released PackageVersions from a git local repository using the declarative parser":
    var options = initOptions()
    options.nimBin = some options.makeNimBin("nim")
    options.config.packageLists["official"] = PackageList(
      name: "Official",
      urls:
        @[
          "https://raw.githubusercontent.com/nim-lang/packages/master/packages.json",
          "https://nim-lang.org/nimble/packages.json",
        ],
    )
    options.pkgCachePath = installDir / "pkgcache"
    options.noColor = true
    options.verbosity = DebugPriority
    options.localDeps = false
    setSuppressMessages(false)
    removeDir(options.pkgCachePath)
    let pv = parseRequires("nimfp >= 0.3.4")
    let downloadRes = pv.downloadPkgFromUrl(options, nimBin = some("nim"))[0]
      #This is just to setup the test. We need a git dir to work on
    let repoDir = downloadRes.dir
    let downloadMethod = DownloadMethod git
    let packageVersions = waitFor getPackageMinimalVersionsFromRepo(
      repoDir, pv, downloadMethod, options, nimBin = some("nim")
    )

    #we know these versions are available
    let availableVersions =
      @["0.3.4", "0.3.5", "0.3.6", "0.4.5", "0.4.4"].mapIt(newVersion(it))
    for version in availableVersions:
      check version in packageVersions.mapIt(it.version)

    check fileExists(options.pkgCachePath / TaggedVersionsFileName)

  test "should be able to install a package using the declarative parser":
    let (output, exitCode) = execNimble("--parser:declarative", "install", "nimlangserver@#head")
    echo output
    check exitCode == QuitSuccess

  test "should be able to retrieve the nim info from a nim directory":
    let versions = @["1.6.12", "2.2.0"]
    for ver in versions:
      let nimbleFile = getNimbleFileFromPkgNameHelper("nim", parseVersionRange(ver))
      check extractNimVersion(nimbleFile) == ver

  test "develop package read by the declarative parser seeds specialVersions with its version":
    # A develop-mode package (nimble file NOT under pkgsDir) read via the declarative
    # parser must seed metaData.specialVersions with its ordinary version, upholding the
    # invariant withinRange(pkgInfo, range) relies on ("the ordinary version is always
    # added to the special versions set"). The legacy reader does this; the declarative
    # one did not, so any concrete version range on a develop dep was a false negative.
    let testDir = "test_develop_specialversions"
    removeDir(testDir)
    createDir(testDir)
    writeFile(testDir / "pkgdev.nimble", """
version = "0.2.0"
author = "test"
description = "develop package"
license = "MIT"

requires "nim"
""")
    var options = initOptions()
    options.nimBin = some options.makeNimBin("nim")
    let pkgInfo = getPkgInfo(testDir, options, nimBin = some("nim"), level = pikRequires)
    check pkgInfo.basicInfo.version == newVersion("0.2.0")
    check pkgInfo.basicInfo.version in pkgInfo.metaData.specialVersions
    check withinRange(pkgInfo, parseVersionRange(">= 0.2.0"))
    removeDir(testDir)

suite "Declarative parser features":
  test "should be able to parse features from a nimble file":
    let nimbleFile =  "./features/features.nimble"
    var options = initOptions()
    let nimbleFileInfo = extractRequiresInfo(nimbleFile, options)
    let features = nimbleFileInfo.features
    check features.len == 2 #we need to account for the default 'dev' feature
    check features["feature1"] == @["stew"]
    check nimbleFileInfo.requires == @["nim", "result[resultfeature]"]

  test "should be able to install a package using the declarative parser with a feature":
    cd "features":
      #notice it imports stew, which will fail to compile if feature1 is not activated although it only imports it in the when part
      let (output, exitCode) = execNimble("--parser:declarative", "--features:feature1", "run")      
      check exitCode == QuitSuccess
      check output.processOutput.inLines("feature1 is enabled")

  test "should not enable features if not specified":
    cd "features":
      let (output, exitCode) = execNimble("run")
      check exitCode == QuitSuccess
      check output.processOutput.inLines("feature1 is disabled")

  test "should globally activate features specified in requires":
    cd "features":
      let (output, exitCode) = execNimble("--parser:declarative", "run")
      check exitCode == QuitSuccess
      check output.processOutput.inLines("resultfeature is enabled")

  test "should activate transitive features specified in `requires`":
    cd "features-deps":
      removeDir("nimbledeps")
      let (output, exitCode) = execNimble("--parser:declarative", "--features:ver1", "run")      
      check exitCode == QuitSuccess
      check output.processOutput.inLines("Feature ver1 activated")      
      check output.processOutput.inLines("Feature1 activated")

  test "should not activate transitive features specified in `requires` when using a dependency that do not enable them":
    cd "features-deps":
      removeDir("nimbledeps")
      let (output, exitCode) = execNimble("--parser:declarative", "--features:ver2", "run")
      check exitCode == QuitSuccess
      check output.processOutput.inLines("Feature ver2 activated")
      check output.processOutput.inLines("Feature1 deactivated")

  test "should activate dev feature if the root package is a development package":
    cd "features":
      let (output, exitCode) = execNimble("--parser:declarative", "run")
      check exitCode == QuitSuccess
      check output.processOutput.inLines("dev is enabled")

  test "should activate features via file:// URL dependencies":
    cd "fileurlfeature":
      removeDir("nimbledeps")
      let libPath = (getCurrentDir().parentDir / "fileurlfeaturelib").replace("\\", "/")
      writeFile("fileurlfeature.nimble", """
# Package
version       = "0.1.0"
author        = "test"
description   = "Consumer of file:// dependency with features"
license       = "MIT"
srcDir        = "src"
bin           = @["fileurlfeature"]

requires "nim"
requires "file://""" & libPath & """[extra]"
""")
      let (output, exitCode) = execNimble("-l", "run")
      let lines = output.processOutput()
      check exitCode == QuitSuccess
      check lines.inLines("extra is enabled")
      check lines.inLines("consumer sees extra enabled")
      removeDir("nimbledeps")

  test "should activate features on deps when explicitly enabled in root":
    # consumer requires lib[withresult] and result[resultfeature] explicitly
    # both features should be activated
    cd "transitivefeatureconsumer":
      removeDir("nimbledeps")
      let libPath = (getCurrentDir().parentDir / "transitivefeaturelib").replace("\\", "/")
      writeFile("transitivefeatureconsumer.nimble", """
# Package
version       = "0.1.0"
author        = "test"
description   = "Consumer with explicit features"
license       = "MIT"
srcDir        = "src"
bin           = @["transitivefeatureconsumer"]

requires "nim"
requires "file://""" & libPath & """[withresult]"
requires "result[resultfeature]"
""")
      let (output, exitCode) = execNimble("-l", "run")
      let lines = output.processOutput()
      check exitCode == QuitSuccess
      check lines.inLines("withresult is enabled")
      check lines.inLines("transitive resultfeature is enabled")
      removeDir("nimbledeps")

suite "Declarative parser requires file":
  
  test "should parse requires from a separate requires file":
    let testDir = "test_requires_file"
    createDir(testDir)
    
    # Create a simple nimble file
    writeFile(testDir / "test.nimble", """
version = "0.1.0"
author = "test"
description = "Test package"
license = "MIT"

requires "nim >= 1.6.0"
""")
    
    # Create a requires file with additional dependencies
    writeFile(testDir / "requires", """
# Additional requirements
stew
chronos >= 3.0.0

# Another requirement
json_rpc
""")
    
    var options = initOptions()
    let nimbleFileInfo = extractRequiresInfo(testDir / "test.nimble", options)
    
    # Should have requires from both nimble file and requires file
    check "nim >= 1.6.0" in nimbleFileInfo.requires
    check "stew" in nimbleFileInfo.requires
    check "chronos >= 3.0.0" in nimbleFileInfo.requires
    check "json_rpc" in nimbleFileInfo.requires
    
    # Clean up
    removeDir(testDir)

  test "should work without requires file":
    let testDir = "test_no_requires_file"
    createDir(testDir)
    
    # Create a simple nimble file without requires file
    writeFile(testDir / "test.nimble", """
version = "0.1.0"
author = "test"
description = "Test package"
license = "MIT"

requires "nim >= 1.6.0"
""")
    
    var options = initOptions()
    let nimbleFileInfo = extractRequiresInfo(testDir / "test.nimble", options)
    
    # Should only have requires from nimble file
    check "nim >= 1.6.0" in nimbleFileInfo.requires
    check nimbleFileInfo.requires.len == 1
    
    # Clean up
    removeDir(testDir)

  test "should ignore comments and empty lines in requires file":
    let testDir = "test_requires_comments"
    createDir(testDir)
    
    # Create a nimble file
    writeFile(testDir / "test.nimble", """
version = "0.1.0"
requires "nim"
""")
    
    # Create a requires file with comments and empty lines
    writeFile(testDir / "requires", """
# This is a comment
stew

# Another comment
chronos

# Empty line above and below


json_rpc
""")
    
    var options = initOptions()
    let nimbleFileInfo = extractRequiresInfo(testDir / "test.nimble", options)
    
    # Should only have actual requirements, not comments
    check "nim" in nimbleFileInfo.requires
    check "stew" in nimbleFileInfo.requires
    check "chronos" in nimbleFileInfo.requires
    check "json_rpc" in nimbleFileInfo.requires
    check nimbleFileInfo.requires.len == 4

    # Clean up
    removeDir(testDir)

suite "Declarative parser paths":
  test "should parse paths from nimble content":
    let content = """
version = "0.1.0"
author = "test"
description = "Test package"
license = "MIT"
paths = @["src", "lib"]

requires "nim >= 1.6.0"
"""
    var options = initOptions()
    let nimbleFileInfo = extractRequiresInfoFromContent(content, options)
    check nimbleFileInfo.paths.len == 2
    check nimbleFileInfo.paths[0] == "src"
    check nimbleFileInfo.paths[1] == "lib"

  test "should parse empty paths":
    let content = """
version = "0.1.0"
author = "test"
description = "Test package"
license = "MIT"
paths = @[]

requires "nim >= 1.6.0"
"""
    var options = initOptions()
    let nimbleFileInfo = extractRequiresInfoFromContent(content, options)
    check nimbleFileInfo.paths.len == 0

  test "should have empty paths when not specified":
    let content = """
version = "0.1.0"
author = "test"
description = "Test package"
license = "MIT"

requires "nim >= 1.6.0"
"""
    var options = initOptions()
    let nimbleFileInfo = extractRequiresInfoFromContent(content, options)
    check nimbleFileInfo.paths.len == 0

suite "Declarative parser style insensitivity":
  test "should parse snake_case src_dir as srcDir (#1779)":
    let content = """
version = "0.1.0"
author = "test"
description = "Test package"
license = "MIT"
src_dir = "src"

requires "nim >= 1.6.0"
"""
    var options = initOptions()
    let nimbleFileInfo = extractRequiresInfoFromContent(content, options)
    check nimbleFileInfo.srcDir == "src"

  test "should parse camelCase binDir (#1779)":
    let content = """
version = "0.1.0"
binDir = "bin"
requires "nim >= 1.6.0"
"""
    var options = initOptions()
    let nimbleFileInfo = extractRequiresInfoFromContent(content, options)
    check nimbleFileInfo.binDir == "bin"

  test "should parse snake_case bin_dir as binDir (#1779)":
    let content = """
version = "0.1.0"
bin_dir = "bin"
requires "nim >= 1.6.0"
"""
    var options = initOptions()
    let nimbleFileInfo = extractRequiresInfoFromContent(content, options)
    check nimbleFileInfo.binDir == "bin"

  test "should parse every assignment field in snake_case (#1779)":
    # Exercises all style-insensitive assignment fields the declarative parser
    # reads: srcDir, binDir, version, bin, paths.
    let content = """
ver_sion = "0.2.0"
src_dir = "source"
bin_dir = "binaries"
paths = @["p1", "p2"]
bin = @["app"]

requires "nim >= 1.6.0"
"""
    var options = initOptions()
    let nimbleFileInfo = extractRequiresInfoFromContent(content, options)
    check nimbleFileInfo.version == "0.2.0"
    check nimbleFileInfo.srcDir == "source"
    check nimbleFileInfo.binDir == "binaries"
    check nimbleFileInfo.paths == @["p1", "p2"]
    when defined(windows):
      check "app.exe" in nimbleFileInfo.bin
    else:
      check "app" in nimbleFileInfo.bin

  test "snake_case old-style metadata call is not flagged as a side effect (#1779)":
    # Call-form (rather than assignment) metadata written in snake_case must be
    # recognised as a safe op, not misclassified as a state-modifying call.
    let content = """
version "0.1.0"
src_dir "src"
bin_dir "bin"
skip_dirs "tests"
"""
    check contentHasStateModifyingOps(content) == false

  test "taskRequires in any spelling sends the root package to the VM parser (#1889)":
    # Nim reads `taskrequires` and `task_requires` as `taskRequires`. Only the
    # VM parser reads task requirements, so the root package has to go there
    # for every spelling; otherwise the task's dependencies are silently
    # dropped. A dependency's task requirements are never used, so it doesn't.
    var options = initOptions()
    for spelling in ["taskRequires", "taskrequires", "task_requires"]:
      let content = """
version = "0.1.0"
requires "nim >= 1.6.0"
$1 "clitest", "cligen"
""" % spelling
      checkpoint spelling
      let nimbleFileInfo = extractRequiresInfoFromContent(content, options)
      check nfiTaskRequires in nimbleFileInfo.issues
      check nimbleFileInfo.requiresVmFallback(readTaskRequires = true)
      check not nimbleFileInfo.requiresVmFallback()
      check isParsableByDeclarative(content, options)

  test "a dependency with taskRequires is read without the VM parser (#1889)":
    let testDir = "test_dep_task_requires"
    removeDir(testDir)
    createDir(testDir)
    defer: removeDir(testDir)
    writeFile(testDir / "deptask.nimble", """
version = "0.1.0"
author = "test"
description = "dependency with task requirements"
license = "MIT"

requires "stew"
taskRequires "test", "unittest2"
""")
    var options = initOptions()
    # No Nim binary, so going to the VM would raise.
    let pkgInfo = getPkgInfo(testDir, options, nimBin = none(string), level = pikRequires)
    check pkgInfo.requires.mapIt(it.name) == @["stew"]
    expect NeedsNimBinError:
      discard getPkgInfo(testDir, options, nimBin = none(string), level = pikRequires,
                         readTaskRequires = true)

  test "a call spelled another way Nim allows falls back to the VM parser (#1889)":
    # The declarative parser only reads the exact spelling. Any other spelling
    # is left to the VM rather than silently dropped.
    var options = initOptions()
    for content in ["""
version = "0.1.0"
re_quires "nim >= 1.6.0"
""", """
version = "0.1.0"
foreigndep "openssl"
""", """
version = "0.1.0"
feature "ssl":
  requireS "bearssl"
"""]:
      checkpoint content
      let nimbleFileInfo = extractRequiresInfoFromContent(content, options)
      check nfiNestedRequires in nimbleFileInfo.issues
      check not isParsableByDeclarative(content, options)

  test "should build a package that uses snake_case src_dir (#1779)":
    cd "buildInstall/snakecasefields":
      let (_, exitCode) = execNimbleYes("build")
      check exitCode == QuitSuccess

suite "isParsableByDeclarative":
  test "should return true for simple nimble content":
    let content = """
version = "0.1.0"
author = "test"
description = "Test package"
license = "MIT"

requires "nim >= 1.6.0"
requires "stew"
"""
    var options = initOptions()
    check isParsableByDeclarative(content, options) == true

  test "should return false for content with nested requires":
    let content = """
version = "0.1.0"
author = "test"

when defined(windows):
  requires "winapi"
else:
  requires "posix"
"""
    var options = initOptions()
    check isParsableByDeclarative(content, options) == false

  test "should return false for content with syntax errors":
    let content = """
version = "0.1.0"
author = "test"

requires "nim >= 1.6.0"
invalid syntax here!!!
"""
    var options = initOptions()
    check isParsableByDeclarative(content, options) == false

  test "should return true for content with tasks (no nested requires)":
    let content = """
version = "0.1.0"
author = "test"
description = "Test"
license = "MIT"

requires "nim"

task test, "Run tests":
  exec "nim c -r tests/test.nim"
"""
    var options = initOptions()
    check isParsableByDeclarative(content, options) == true

  test "should return false for content with if statements around requires":
    let content = """
version = "0.1.0"

if NimMajor >= 2:
  requires "nim >= 2.0.0"
else:
  requires "nim >= 1.6.0"
"""
    var options = initOptions()
    check isParsableByDeclarative(content, options) == false

  test "non-literal version flags nfiNonLiteralVersion, not a hard error":
    # Real beacon_chain.nimble shape: `version` is an identifier imported from
    # another module (a computed const). The declarative parser can't resolve it
    # without running code, so it records a distinct issue (nfiNonLiteralVersion)
    # that routes the file to the VM parser 
    let content = """
mode = ScriptMode.Verbose

import
  beacon_chain/version as ver

packageName   = "beacon_chain"
version       = versionAsStr
author        = "Status Research & Development GmbH"
description   = "Eth2.0 research implementation of the beacon chain"
license       = "MIT or Apache License 2.0"

requires "nim >= 1.6.0"
requires "chronos"
"""
    var options = initOptions()
    let info = extractRequiresInfoFromContent(content, options)
    check nfiNonLiteralVersion in info.issues   # the distinct issue for this case
    check nfiNestedRequires notin info.issues   # not conflated with nested requires
    check info.requiresVmFallback               # routes to the VM parser
    check not info.hasErrors                    # but NOT a hard parse error
    var activeFeatures = initTable[PkgTuple, seq[string]]()
    let reqs = info.getRequires(activeFeatures)
    check reqs.anyIt(it.name == "chronos")
    # Not parseable by the declarative path alone -> routes to the VM fallback.
    check isParsableByDeclarative(content, options) == false

  test "non-literal version: VM fallback computes the real version":
    let testDir = "test_nonliteral_version"
    removeDir(testDir)
    createDir(testDir / "pkgnlv")
    writeFile(testDir / "pkgnlv" / "buildver.nim", "const pkgVersion* = \"0.5.0\"\n")
    writeFile(testDir / "pkgnlv.nimble", """
import pkgnlv/buildver
version       = pkgVersion
author        = "test"
description   = "non-literal version package"
license       = "MIT"

requires "nim"
""")
    var options = initOptions()
    options.nimBin = some options.makeNimBin("nim")
    let pkgInfo = getPkgInfo(testDir, options, nimBin = some("nim"), level = pikRequires)
    check pkgInfo.basicInfo.version == newVersion("0.5.0")
    removeDir(testDir)

  test "VM fallback evaluates non-literal requires":
    let testDir = "test_vm_fallback_requires"
    removeDir(testDir)
    createDir(testDir)
    writeFile(testDir / "pkgrequires.nimble", """
version = "0.1.0"
author = "test"
description = "VM fallback requires"
license = "MIT"

let suffix = "_dependency"
when defined(js):
  requires "js" & suffix
else:
  requires "other" & suffix
""")
    var options = initOptions()
    options.nimBin = some options.makeNimBin("nim")
    let pkgInfo = getPkgInfo(testDir, options, nimBin = some("nim"), level = pikRequires)
    let expected = when defined(js): "js_dependency" else: "other_dependency"
    check pkgInfo.requires.mapIt(it.name) == @[expected]
    removeDir(testDir)

  test "VM fallback evaluates requires inside templates":
    let testDir = "test_vm_fallback_template_requires"
    removeDir(testDir)
    createDir(testDir)
    writeFile(testDir / "pkgtemplate.nimble", """
version = "0.1.0"
author = "test"
description = "VM fallback template requires"
license = "MIT"

template addDependency(name: string) =
  requires name

addDependency "template_dependency"
""")
    var options = initOptions()
    options.nimBin = some options.makeNimBin("nim")
    let pkgInfo = getPkgInfo(testDir, options, nimBin = some("nim"), level = pikRequires)
    check pkgInfo.requires.mapIt(it.name) == @["template_dependency"]
    removeDir(testDir)

  test "VM fallback preserves evaluated paths":
    let testDir = "test_vm_fallback_paths"
    removeDir(testDir)
    createDir(testDir)
    writeFile(testDir / "pkgpaths.nimble", """
version = "0.5.0"
author = "test"
description = "VM fallback paths"
license = "MIT"
let dependencyPath = "lib"
paths = @[dependencyPath]
requires "nim"
""")
    createDir(testDir / "lib")
    var options = initOptions()
    options.nimBin = some options.makeNimBin("nim")
    let pkgInfo = getPkgInfo(testDir, options, nimBin = some("nim"), level = pikRequires)
    check pkgInfo.paths == @["lib"]
    removeDir(testDir)

suite "fileHasStateModifyingOps":
  test "should detect state ops in fixture with mkDir":
    check fileHasStateModifyingOps("buildInstall/pkgWithStateOps/pkgWithStateOps.nimble") == true

  test "should return false for simple library package":
    check fileHasStateModifyingOps("buildInstall/pkgNoBinary/pkgNoBinary.nimble") == false

proc nimblecacheEntries(): HashSet[string] =
  ## What the nimble dir keeps of the NimScript made from nimble files.
  let options = initOptions()
  let dir = expandTilde(options.config.nimbleDir).absolutePath() / "nimblecache"
  toSeq(walkDir(dir, relative = true)).mapIt(it.path).toHashSet

suite "VM parser on a copy of a cached package":
  test "the copy is made in a directory of nimble's own and keeps no NimScript in the nimble dir":
    let base = createTempDir("nimble_vm_copy_", "")
    defer: removeDir(base)
    var options = initOptions()
    options.nimBin = some options.makeNimBin("nim")
    options.pkgCachePath = base / "pkgcache"
    # A nimble file with a state-modifying op and a `requires` only the VM reads.
    let pkgDir = options.pkgCachePath / "vmcopy"
    createDir(pkgDir)
    writeFile(pkgDir / "vmcopy.nimble", """
version = "0.1.0"
author = "test"
description = "test"
license = "MIT"
mkDir "generated"
when true:
  requires "dep >= 0.1.0"
""")
    # A file already where nimble used to make its temp dir.
    let tmp = base / "tmp"
    createDir(tmp)
    writeFile(tmp / ("nimble_" & $getCurrentProcessId()), "")
    let cached = nimblecacheEntries()
    var pkgInfo: PackageInfo
    withTempDir(tmp):
      pkgInfo = getPkgInfo(pkgDir, options, some("nim"), pikRequires)
    check pkgInfo.requires.anyIt(it.name == "dep")
    check not dirExists(pkgDir / "generated")
    check nimblecacheEntries() == cached

suite "hasSideEffects":
  test "should return false for simple nimble file":
    let content = """
version = "0.1.0"
author = "test"
description = "Test"
license = "MIT"
requires "nim >= 1.6.0"
"""
    check contentHasStateModifyingOps(content) == false

  test "should detect exec at top level":
    let content = """
version = "0.1.0"
requires "nim"
exec "echo hello"
"""
    check contentHasStateModifyingOps(content) == true

  test "should detect createDir at top level":
    let content = """
version = "0.1.0"
requires "nim"
createDir "somedir"
"""
    check contentHasStateModifyingOps(content) == true

  test "should detect mkDir at top level":
    let content = """
version = "0.1.0"
mkDir "somedir"
"""
    check contentHasStateModifyingOps(content) == true

  test "should detect writeFile at top level":
    let content = """
version = "0.1.0"
writeFile "test.txt", "hello"
"""
    check contentHasStateModifyingOps(content) == true

  test "should detect cpFile at top level":
    let content = """
version = "0.1.0"
cpFile "a.txt", "b.txt"
"""
    check contentHasStateModifyingOps(content) == true

  test "should detect mvFile at top level":
    let content = """
version = "0.1.0"
mvFile "a.txt", "b.txt"
"""
    check contentHasStateModifyingOps(content) == true

  test "should detect rmFile at top level":
    let content = """
version = "0.1.0"
rmFile "a.txt"
"""
    check contentHasStateModifyingOps(content) == true

  test "should detect rmDir at top level":
    let content = """
version = "0.1.0"
rmDir "somedir"
"""
    check contentHasStateModifyingOps(content) == true

  test "should detect selfExec at top level":
    let content = """
version = "0.1.0"
selfExec "c test.nim"
"""
    check contentHasStateModifyingOps(content) == true

  test "should detect patchFile at top level":
    let content = """
version = "0.1.0"
patchFile "pkg", "file", "patch"
"""
    check contentHasStateModifyingOps(content) == true

  test "should NOT detect ops inside task blocks":
    let content = """
version = "0.1.0"
requires "nim"

task build, "Build":
  exec "nim c src/main.nim"
  mkDir "output"
"""
    check contentHasStateModifyingOps(content) == false

  test "should NOT detect ops inside before hook blocks":
    let content = """
version = "0.1.0"
requires "nim"

before install:
  exec "echo pre-install"
  mkDir "build"
"""
    check contentHasStateModifyingOps(content) == false

  test "should NOT detect ops inside after hook blocks":
    let content = """
version = "0.1.0"
requires "nim"

after install:
  exec "echo post-install"
  rmDir "temp"
"""
    check contentHasStateModifyingOps(content) == false

  test "should detect ops inside when blocks":
    let content = """
version = "0.1.0"
requires "nim"

when defined(linux):
  mkDir "linux_dir"
"""
    check contentHasStateModifyingOps(content) == true

  test "should detect ops inside if blocks":
    let content = """
version = "0.1.0"
requires "nim"

if NimMajor >= 2:
  exec "echo nim2"
"""
    check contentHasStateModifyingOps(content) == true

  test "should detect ops in else branch":
    let content = """
version = "0.1.0"

when defined(windows):
  discard
else:
  createDir "unix_dir"
"""
    check contentHasStateModifyingOps(content) == true

  test "should return false for file with only tasks and hooks":
    let content = """
version = "0.1.0"
author = "test"
description = "Test"
license = "MIT"
srcDir = "src"
bin = @["myapp"]
requires "nim >= 1.6.0"

task test, "Run tests":
  exec "nim c -r tests/test.nim"

before install:
  echo "preparing"

after install:
  echo "done"
"""
    check contentHasStateModifyingOps(content) == false

  test "should flag unknown calls as potentially having side effects":
    let content = """
version = "0.1.0"
requires "nim"
someUnknownProc "arg1", "arg2"
"""
    check contentHasStateModifyingOps(content) == true

  test "should return false for echo at top level":
    let content = """
version = "0.1.0"
requires "nim"
echo "hello"
"""
    check contentHasStateModifyingOps(content) == false

  test "should flag unknown calls inside when blocks":
    let content = """
version = "0.1.0"
when defined(linux):
  customSetup()
"""
    check contentHasStateModifyingOps(content) == true

  test "should return false for conditional requires":
    let content = """
version = "0.1.0"
when defined(windows):
  requires "winapi"
else:
  requires "posix"
"""
    check contentHasStateModifyingOps(content) == false

  test "should return false for old-style metadata calls":
    let content = """
version "0.1.0"
author "test"
description "A test package"
license "MIT"
srcDir "src"
bin "myapp"
skipDirs "tests"
installExt "nim"
foreignDep "openssl"
"""
    check contentHasStateModifyingOps(content) == false

  test "should return false for switch and taskrequires":
    let content = """
version = "0.1.0"
requires "nim"
switch "threads", "on"
taskrequires "docgen", "nimdoc >= 1.0"
"""
    check contentHasStateModifyingOps(content) == false

  test "should be case-insensitive for Requires":
    let content = """
version = "0.1.0"
Requires "nim >= 1.6.0"
"""
    check contentHasStateModifyingOps(content) == false

suite "Declarative parser full metadata (#1857)":
  # `nimble dump` used to always go through the VM parser for full metadata,
  # which forced it to bootstrap (and download) a Nim toolchain. These fields
  # are plain literals in an ordinary .nimble file, so read them statically.
  test "should extract every metadata field dump prints":
    let content = """
packageName    = "renamed"
version        = "0.2.0"
author         = "repro"
description    = "dump must not need the VM"
license        = "MIT"
srcDir         = "src"
binDir         = "build"
backend        = "cpp"
skipDirs       = @["tests"]
skipFiles      = @["ignore.txt"]
skipExt        = @["nim"]
installDirs    = @["data"]
installFiles   = @["readme.md"]
installExt     = @["png"]
entryPoints    = @["entry.nim"]
testEntryPoint = "tests/tall.nim"

requires "nim >= 2.0.8"
"""
    var options = initOptions()
    let info = extractRequiresInfoFromContent(content, options)
    check info.issues == {}
    check info.packageName == "renamed"
    check info.author == "repro"
    check info.description == "dump must not need the VM"
    check info.license == "MIT"
    check info.backend == "cpp"
    check info.skipDirs == @["tests"]
    check info.skipFiles == @["ignore.txt"]
    check info.skipExt == @["nim"]
    check info.installDirs == @["data"]
    check info.installFiles == @["readme.md"]
    check info.installExt == @["png"]
    check info.entryPoints == @["entry.nim"]
    check info.testEntryPoint == "tests/tall.nim"

  test "should parse metadata fields in snake_case":
    let content = """
package_name     = "renamed"
skip_dirs        = @["tests"]
install_ext      = @["png"]
entry_points     = @["entry.nim"]
test_entry_point = "tests/tall.nim"
"""
    var options = initOptions()
    let info = extractRequiresInfoFromContent(content, options)
    check info.packageName == "renamed"
    check info.skipDirs == @["tests"]
    check info.installExt == @["png"]
    check info.entryPoints == @["entry.nim"]
    check info.testEntryPoint == "tests/tall.nim"

  test "should flag a non-literal metadata value for the VM parser":
    let content = """
version = "0.1.0"
const who = "repro"
author = who
"""
    var options = initOptions()
    let info = extractRequiresInfoFromContent(content, options)
    check nfiNonLiteralMetadata in info.issues

  test "should flag old-style call metadata for the VM parser":
    # `author "x"` (call form) carries a value the assignment walker never sees,
    # so a static read would silently report an empty author.
    let content = """
version "0.1.0"
author "repro"
license "MIT"
"""
    var options = initOptions()
    let info = extractRequiresInfoFromContent(content, options)
    check nfiNonLiteralMetadata in info.issues

  test "should flag namedBin for the VM parser":
    let content = """
version = "0.1.0"
namedBin["src/app"] = "tool"
"""
    var options = initOptions()
    let info = extractRequiresInfoFromContent(content, options)
    check nfiNonLiteralMetadata in info.issues

  test "should flag namedBin however it is written (#1946)":
    # A static read finds no binaries in any of these. They stay parsable for
    # minimal info: only full-metadata readers (`nimble dump`) need the VM.
    for content in ["""
version = "0.1.0"
import std/tables
namedBin = {"src/app": "tool"}.toTable()
""", """
version = "0.1.0"
import std/tables
namedBin = toTable({"src/app": "tool"})
""", """
version = "0.1.0"
for (src, name) in [("src/app", "tool")]:
  namedBin[src] = name
""", """
version = "0.1.0"
when defined(windows):
  namedBin["src/app"] = "tool"
"""]:
      checkpoint content
      var options = initOptions()
      check nfiNonLiteralMetadata in extractRequiresInfoFromContent(content, options).issues
      check isParsableByDeclarative(content, options)

  test "should not flag an ordinary declarative nimble file":
    let content = """
version = "0.1.0"
author = "repro"
description = "ordinary"
license = "MIT"
srcDir = "src"

requires "nim >= 2.0.8"
"""
    var options = initOptions()
    let info = extractRequiresInfoFromContent(content, options)
    check info.issues == {}

  test "should stay parsable for minimal info when only metadata is unreadable":
    # nfiNonLiteralMetadata must not knock a file off the fast discovery path:
    # minimal info is name/version/requires, none of which it touches.
    let content = """
version = "0.1.0"
author "old style"
namedBin["src/app"] = "tool"

requires "nim >= 1.6.0"
"""
    var options = initOptions()
    check isParsableByDeclarative(content, options)

  test "should extract foreignDep declarations":
    let content = """
version = "0.1.0"
foreignDep "openssl"
foreignDep "libcurl"
"""
    var options = initOptions()
    let info = extractRequiresInfoFromContent(content, options)
    check info.issues == {}
    check info.foreignDeps == @["openssl", "libcurl"]
