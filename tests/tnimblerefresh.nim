# Copyright (C) the Nimble contributors. All rights reserved.
# BSD License. Look at license.txt for more info.

{.used.}

import unittest, os, strutils, strformat, json
import std/[tables, tempfiles, times]
import testscommon

from nimblepkg/common import cd, cdNewDir
from nimblepkg/tools import tryDoCmdEx
from nimblepkg/packageinfotypes import DownloadMethod
from nimblepkg/options import defaultLockFileName
from nimblepkg/config import parseConfig

type FixtureBodyError = object of CatchableError

template withFixtureConfig(body: untyped) =
  let configDir = tempfiles.createTempDir("nimble_fixture_config_", "")
  let configEnv = when defined(windows): "APPDATA" else: "XDG_CONFIG_HOME"
  let hadConfigEnv = existsEnv(configEnv)
  let oldConfigEnv = getEnv(configEnv)
  putEnv(configEnv, configDir)
  try:
    body
  finally:
    if hadConfigEnv: putEnv(configEnv, oldConfigEnv)
    else: delEnv(configEnv)
    removeDir(configDir)

suite "package-list test fixtures":
  test "config is restored after the fixture body raises":
    for hadConfig in [false, true]:
      withFixtureConfig:
        let configPath = getConfigDir() / "nimble" / "nimble.ini"
        let originalConfig = "# original config\n"
        if hadConfig:
          createDir(configPath.parentDir)
          writeFile(configPath, originalConfig)

        expect FixtureBodyError:
          testRefresh():
            writeFile(configFile, "# fixture config\n")
            raise newException(FixtureBodyError, "fixture failed")

        check fileExists(configPath) == hadConfig
        if hadConfig:
          check readFile(configPath) == originalConfig
        check not fileExists(configPath & ".bak")

  test "package-list fixtures use local sources and restore the registry cache":
    withFixtureConfig:
      let fixtureFile = getConfigDir() / "packages.json"
      let fixtureContent = "[]\n"
      writeFile(fixtureFile, fixtureContent)
      let cacheFile = installDir / "packages_official.json"
      let hadOriginalCache = fileExists(cacheFile)
      let originalCache = if hadOriginalCache: readFile(cacheFile) else: ""
      createDir(installDir)
      try:
        for hadCache in [false, true]:
          for failBody in [false, true]:
            checkpoint "hadCache=" & $hadCache & ", failBody=" & $failBody
            let cachedContent = "[\n]\n"
            if hadCache: writeFile(cacheFile, cachedContent)
            else: removeFile(cacheFile)

            var bodyRan = false
            var bodyRaised = false
            try:
              usePackageListFile fixtureFile.relativePath(getCurrentDir()):
                bodyRan = true
                let config = parseConfig()
                check config.packageLists.len == 1
                for list in config.packageLists.values:
                  check list.urls.len == 0
                  check list.path == fixtureFile
                check readFile(cacheFile) == fixtureContent
                if failBody:
                  raise newException(FixtureBodyError, "fixture failed")
            except FixtureBodyError:
              bodyRaised = true

            check bodyRan
            check bodyRaised == failBody
            check fileExists(cacheFile) == hadCache
            if hadCache:
              check readFile(cacheFile) == cachedContent
      finally:
        if hadOriginalCache: writeFile(cacheFile, originalCache)
        else: removeFile(cacheFile)

suite "nimble refresh":
  test "can refresh with default urls":
    let (output, exitCode) = execNimble(["refresh"])
    checkpoint(output)
    check exitCode == QuitSuccess

  test "can refresh with custom urls":
    testRefresh():
      writeFile(configFile, """
        [PackageList]
        name = "official"
        url = "https://google.com"
        url = "https://google.com/404"
        url = "https://irclogs.nim-lang.org/packages.json"
        url = "https://nim-lang.org/nimble/packages.json"
        url = "https://github.com/nim-lang/packages/raw/master/packages.json"
      """.unindent)

      let (output, exitCode) = execNimble(["refresh", "--verbose"])
      checkpoint(output)
      let lines = output.strip.processOutput()
      check exitCode == QuitSuccess
      check inLines(lines, "config file at")
      check inLines(lines, "official package list")
      check inLines(lines, "https://google.com")
      check inLines(lines, "packages.json file is invalid")
      check inLines(lines, "404")
      check inLines(lines, "Package list downloaded.")

  test "a mirror that cannot be reached does not abort the refresh (#1845)":
    # chronos raises HttpConnectionError for DNS/TCP/TLS-level failures. Nimble
    # used to re-raise it on the spot, claiming a certificate problem, so the
    # remaining mirrors were never tried. `.invalid` is reserved by RFC 2606 and
    # never resolves, which produces a connection-level failure - unlike the
    # 404/bad-JSON mirrors above, which fail at the HTTP level.
    testRefresh():
      writeFile(configFile, """
        [PackageList]
        name = "official"
        url = "https://nimble-1845.invalid/packages.json"
        url = "https://raw.githubusercontent.com/nim-lang/packages/master/packages.json"
      """.unindent)

      let (output, exitCode) = execNimble(["refresh", "--verbose"])
      checkpoint(output)
      let lines = output.strip.processOutput()
      check exitCode == QuitSuccess
      # The unreachable mirror is reported for what it is ...
      check not output.contains("Failed to verify the SSL certificate")
      # ... and the next one is still tried.
      check inLines(lines, "raw.githubusercontent.com/nim-lang/packages")
      check inLines(lines, "Package list downloaded.")

  test "can refresh with local package list":
    testRefresh():
      writeFile(configFile, """
        [PackageList]
        name = "local"
        path = "$1"
      """.unindent % (getCurrentDir() / "issue368" / "packages.json").replace(
        "\\", "\\\\"))
      let (output, exitCode) = execNimble(["refresh", "--verbose"])
      let lines = output.strip.processOutput()
      check inLines(lines, "config file at")
      check inLines(lines, "Copying")
      check inLines(lines, "Package list copied.")
      check exitCode == QuitSuccess

  test "missing package refreshes a fresh package list only once (#1793)":
    testRefresh():
      let
        tempNimbleDir = getTempDir() / "nimble_missing_package_refresh"
        packageList = getCurrentDir() / "issue368" / "packages.json"
      removeDir(tempNimbleDir)
      defer: removeDir(tempNimbleDir)

      writeFile(configFile, """
        [PackageList]
        name = "Official"
        path = "$1"
      """.unindent % packageList.replace("\\", "\\\\"))

      let (output, exitCode) = execNimble(
        "--nimbleDir:" & tempNimbleDir,
        "-y", "install", "definitely-not-a-nimble-package")
      checkpoint output
      check exitCode == QuitFailure
      check output.count("Copying Official package list") == 1
      check output.contains("Package definitely-not-a-nimble-package")

  test "package list source required":
    testRefresh():
      writeFile(configFile, """
        [PackageList]
        name = "local"
      """)
      let (output, exitCode) = execNimble(["refresh", "--verbose"])
      let lines = output.strip.processOutput()
      check inLines(lines, "config file at")
      check inLines(lines, "Package list 'local' requires either url or path")
      check exitCode == QuitFailure

  test "package list can only have one source":
    testRefresh():
      writeFile(configFile, """
        [PackageList]
        name = "local"
        path = "$1"
        url = "http://nim-lang.org/nimble/packages.json"
      """)
      let (output, exitCode) = execNimble(["refresh", "--verbose"])
      let lines = output.strip.processOutput()
      check inLines(lines, "config file at")
      check inLines(lines, "Attempted to specify `url` and `path` for the " &
                           "same package list 'local'")
      check exitCode == QuitFailure

suite "nimble refresh dependencies":
  ## `nimble refresh` inside a package also fetches the repos backing its
  ## (transitive) dependencies and reports what newer versions that made
  ## visible.
  type
    PackagesListFileRecord = object
      name: string
      url: string
      `method`: DownloadMethod
      tags: seq[string]
      description: string
      license: string

  const
    tempDir = getTempDir() / "trefreshdeps"
    originsDirPath = tempDir / "origins"
    pkgListFilePath = tempDir / "packages.json"
    mainPkgPath = tempDir / "main"
    depOriginPath = originsDirPath / "dep1"
    depClonePath = tempDir / "dep1"
    nimbleFileTemplate = """
version       = "$1"
author        = "John Doe"
description   = "A test package"
license       = "MIT"
"""

  proc configUserAndEmail() =
    tryDoCmdEx("git config user.name \"John Doe\"")
    tryDoCmdEx("git config user.email \"john.doe@example.com\"")

  proc initRepo() =
    tryDoCmdEx("git init")
    configUserAndEmail()

  proc commitAll(msg: string) =
    tryDoCmdEx("git add .")
    tryDoCmdEx("git commit -am " & msg.quoteShell)

  proc writeDepVersion(version: string, name = "dep1", requirement = "",
                       requirements: seq[string] = @[]) =
    ## Writes <name>.nimble at `version` in the cwd and tags it. `requirement`
    ## lets a new version raise its floor on another dependency.
    var content = nimbleFileTemplate % version
    if requirement.len > 0:
      content.add &"requires \"{requirement}\"\n"
    for req in requirements:
      content.add &"requires \"{req}\"\n"
    writeFile(&"{name}.nimble", content)
    commitAll(version)
    tryDoCmdEx(&"git tag v{version}")

  proc initDepOrigin(versions: seq[string], name = "dep1") =
    cdNewDir originsDirPath / name:
      initRepo()
      for v in versions:
        writeDepVersion(v, name)

  proc addDepVersion(version: string, name = "dep1", requirement = "") =
    cd originsDirPath / name:
      writeDepVersion(version, name, requirement)

  proc initMainPkg(requirement: string, underVcs = false) =
    createDir mainPkgPath
    cd mainPkgPath:
      writeFile("main.nimble",
        (nimbleFileTemplate % "0.1.0") & &"requires \"{requirement}\"\n")
      if underVcs:
        # Rewriting an existing lock file requires the project dir to be under
        # version control (creating one does not).
        initRepo()
        commitAll("main")

  proc writePkgListFile(names = @["dep1"], fileUrls = false) =
    ## `fileUrls` makes downloads shallow clones, as from a remote: git ignores
    ## `--depth` when it clones a plain local path.
    createDir tempDir
    var records: seq[PackagesListFileRecord]
    for name in names:
      var url = originsDirPath / name
      if fileUrls:
        url = when defined(windows): "file:///" & url.replace('\\', '/')
              else: "file://" & url
      records.add PackagesListFileRecord(
        name: name, url: url, `method`: DownloadMethod.git,
        tags: @["test"], description: "A test package.", license: "MIT")
    writeFile(pkgListFilePath, (%records).pretty)

  template withCleanDirs(body: untyped) =
    removeDir tempDir
    removeDir installDir
    defer:
      removeDir tempDir
      removeDir installDir
    body

  template withDepProject(requirement: string, body: untyped) =
    ## dep1 origin at 0.1.0, a main package requiring it, and a warm cache
    ## (`nimble install` resolved dep1 once, so tagged_versions.json knows 0.1.0).
    withDepProject(requirement, false, body)

  template withDepProject(requirement: string, underVcs, body: untyped) =
    ## As the 2-arg overload, but with the main package's directory under git
    ## control so the lock file can be rewritten in place.
    withCleanDirs:
      writePkgListFile()
      usePackageListFile pkgListFilePath:
        initDepOrigin(@["0.1.0"])
        initMainPkg(requirement, underVcs)
        cd mainPkgPath:
          check execNimbleYes("install").exitCode == QuitSuccess
        body

  template withTwoDepProject(body: untyped) =
    ## dep1 and dep2 origins at 0.1.0 and a main package requiring both, under
    ## git so its lock file can be rewritten. Two deps are what make "only the
    ## named package moved" observable.
    withCleanDirs:
      writePkgListFile(@["dep1", "dep2"])
      usePackageListFile pkgListFilePath:
        initDepOrigin(@["0.1.0"], "dep1")
        initDepOrigin(@["0.1.0"], "dep2")
        createDir mainPkgPath
        cd mainPkgPath:
          writeFile("main.nimble", (nimbleFileTemplate % "0.1.0") &
            "requires \"dep1 >= 0.1.0\"\nrequires \"dep2 >= 0.1.0\"\n")
          initRepo()
          commitAll("main")
          check execNimbleYes("install").exitCode == QuitSuccess
        body

  proc lockedVersion(pkg: string): string =
    ## The version `pkg` is pinned to in the main package's lock file.
    let lock = parseJson(readFile(mainPkgPath / defaultLockFileName))
    for name, dep in lock["packages"].pairs:
      if name.cmpIgnoreCase(pkg) == 0:
        return dep["version"].getStr
    return ""

  proc lockedRevision(pkg: string): string =
    ## The revision `pkg` is pinned to in the main package's lock file.
    let lock = parseJson(readFile(mainPkgPath / defaultLockFileName))
    for name, dep in lock["packages"].pairs:
      if name.cmpIgnoreCase(pkg) == 0:
        return dep["vcsRevision"].getStr
    return ""

  template withSharedDepProject(body: untyped) =
    # json_rpc can keep the old chronos and websock. The newer websock needs
    # the newer chronos, while the old websock explicitly rules it out.
    withCleanDirs:
      writePkgListFile(@["chronos", "websock", "json_rpc"])
      testRefresh():
        # Override the official list, since these fixture names also exist in
        # the real registry. Every dependency must come from the local repos.
        writeFile(configFile, """
          [PackageList]
          name = "official"
          path = "$1"
        """.unindent % pkgListFilePath.replace("\\", "\\\\"))
        require execNimbleYes("refresh", "--packageListOnly").exitCode == QuitSuccess
        initDepOrigin(@["4.2.3"], "chronos")
        cdNewDir originsDirPath / "websock":
          initRepo()
          writeDepVersion("0.4.0", "websock", "chronos >= 4.2.0 & < 4.4.0")
        let rpcRequirements = @[
          "chronos >= 4.0.3 & < 5.0.0", "websock >= 0.2.1 & < 0.5.0"]
        cdNewDir originsDirPath / "json_rpc":
          initRepo()
          writeDepVersion("0.6.1", "json_rpc", requirements = rpcRequirements)
        initMainPkg("json_rpc >= 0.6.1", underVcs = true)
        cd mainPkgPath:
          require execNimbleYes("lock", "--useSystemNim").exitCode == QuitSuccess
        addDepVersion("4.4.1", "chronos")
        addDepVersion("0.4.1", "websock", "chronos >= 4.4.0 & < 5.0.0")
        cd originsDirPath / "json_rpc":
          writeDepVersion("0.7.0", "json_rpc", requirements = rpcRequirements)
        body

  test "refresh makes a newly published tag visible":
    withDepProject("dep1 >= 0.1.0"):
      addDepVersion("0.2.0")   # published after the cache was warmed
      cd mainPkgPath:
        let (output, exitCode) = execNimbleYes("refresh")
        check exitCode == QuitSuccess
        check output.contains("dep1 0.1.0 -> 0.2.0")
      # The new version is a real candidate for the next resolve.
      let cache = (installDir / "pkgcache" / "tagged_versions.json").readFile
      check cache.contains("0.2.0")

  test "refresh keeps reporting a dependency that is behind":
    # The summary diffed the cache against itself, so only the refresh that
    # first learned of 0.2.0 mentioned it and every later one claimed everything
    # was up to date - while 0.1.0 was still the version in use. What the
    # project uses is what it has to be compared against.
    withDepProject("dep1 >= 0.1.0"):
      addDepVersion("0.2.0")
      cd mainPkgPath:
        let (first, firstCode) = execNimbleYes("refresh")
        check firstCode == QuitSuccess
        check first.contains("dep1 0.1.0 -> 0.2.0")

        let (second, secondCode) = execNimbleYes("refresh")
        check secondCode == QuitSuccess
        check second.contains("dep1 0.1.0 -> 0.2.0")
        check not second.contains("Everything is up to date")

  test "install --refresh picks up a version the warm cache hides":
    withDepProject("dep1 >= 0.1.0"):
      addDepVersion("0.2.0")   # published after the cache was warmed
      cd mainPkgPath:
        # 0.1.0 is installed and satisfies the requirement, so resolving from
        # the cache never looks at the origin and never sees 0.2.0.
        check execNimbleYes("install").exitCode == QuitSuccess
        check getPackageDir(pkgsDir, "dep1-0.2.0") == ""

        check execNimbleYes("install", "--refresh").exitCode == QuitSuccess
        check getPackageDir(pkgsDir, "dep1-0.2.0") != ""

  test "an upper bound resolves after another install read only the newest version (#1964)":
    # As in the report. A first project requires chronos >= 4.0.0, so only the
    # newest, 4.6.0, is read and cached. The second requires chronos >= 4.4.0,
    # which downloads a new clone holding just the 4.6.0 tag, the one version
    # the cache has. json_rpc rules 4.6.0 out, so the second project needs
    # 4.4.0, a version only the remote's tags show.
    withCleanDirs:
      writePkgListFile(@["chronos", "json_rpc"], fileUrls = true)
      usePackageListFile pkgListFilePath:
        initDepOrigin(@["4.0.0", "4.2.0", "4.4.0", "4.6.0"], "chronos")
        cdNewDir originsDirPath / "json_rpc":
          initRepo()
          for version in ["0.7.0", "0.8.0", "0.9.0"]:
            writeDepVersion(version, "json_rpc", "chronos >= 4.0.0 & < 4.6.0")
        cdNewDir tempDir / "eth":
          writeFile("eth.nimble",
            (nimbleFileTemplate % "0.1.0") & "requires \"chronos >= 4.0.0\"\n")
          check execNimbleYes("install").exitCode == QuitSuccess
        check getPackageDir(pkgsDir, "chronos-4.6.0") != ""

        cdNewDir mainPkgPath:
          writeFile("main.nimble", (nimbleFileTemplate % "0.1.0") &
            "requires \"json_rpc >= 0.7.0\"\nrequires \"chronos >= 4.4.0\"\n")
          let (output, exitCode) = execNimbleYes("install")
          checkpoint output
          check exitCode == QuitSuccess
        check getPackageDir(pkgsDir, "chronos-4.4.0") != ""
        check getPackageDir(pkgsDir, "json_rpc-0.9.0") != ""

  test "install <pkg> is not pinned to the version its cached clone sits on":
    # The version of an explicitly named package used to come from whatever tag
    # the shared pkgcache clone happened to be parked on: `downloadPkg` treats a
    # `verAny` request as always cache-valid, so it never looked further, and
    # `--refresh` could not move it either.
    withCleanDirs:
      writePkgListFile()
      usePackageListFile pkgListFilePath:
        initDepOrigin(@["0.1.0"])
        createDir mainPkgPath        # a plain directory, not a package
        cd mainPkgPath:
          check execNimbleYes("install", "dep1").exitCode == QuitSuccess
        check getPackageDir(pkgsDir, "dep1-0.1.0") != ""

        addDepVersion("0.2.0")
        cd mainPkgPath:
          let (output, exitCode) = execNimbleYes("install", "dep1", "--refresh")
          checkpoint output
          check exitCode == QuitSuccess
        check getPackageDir(pkgsDir, "dep1-0.2.0") != ""

  test "install --refresh --offline installs from what refresh already fetched":
    # `--refresh` means two things at once: don't reuse the current solution,
    # and go look at the remotes. Offline only the first half is possible, and
    # it is enough - refresh left the new version in the tagged versions cache
    # and its objects in the clone discovery keeps for the package.
    withDepProject("dep1 >= 0.1.0"):
      addDepVersion("0.2.0")
      cd mainPkgPath:
        check execNimbleYes("refresh").exitCode == QuitSuccess
        # 0.2.0 was never installed, so nothing but the clone can provide it.
        check getPackageDir(pkgsDir, "dep1-0.2.0") == ""
        let (output, exitCode) = execNimbleYes("install", "--refresh", "--offline")
        checkpoint output
        check exitCode == QuitSuccess
      check getPackageDir(pkgsDir, "dep1-0.2.0") != ""

  test "lock --refresh --offline moves the pin the same as with a network":
    withDepProject("dep1 >= 0.1.0", underVcs = true):
      cd mainPkgPath:
        check execNimbleYes("lock").exitCode == QuitSuccess
        check lockedVersion("dep1") == "0.1.0"
      addDepVersion("0.2.0")
      cd mainPkgPath:
        check execNimbleYes("refresh").exitCode == QuitSuccess
        let (output, exitCode) = execNimbleYes("lock", "--refresh", "--offline")
        checkpoint output
        check exitCode == QuitSuccess
        check lockedVersion("dep1") == "0.2.0"

  test "refresh --offline reports from the cache instead of failing":
    withDepProject("dep1 >= 0.1.0"):
      addDepVersion("0.2.0")
      cd mainPkgPath:
        check execNimbleYes("refresh").exitCode == QuitSuccess
        let (output, exitCode) = execNimbleYes("refresh", "--offline")
        checkpoint output
        check exitCode == QuitSuccess
        check output.contains("Offline")
        check output.contains("dep1 0.1.0 -> 0.2.0")

  test "install says when a dependency has a newer version waiting":
    # Reusing what is installed is right, but silence about it is not: the cache
    # already knows about 0.2.0, so say so and name the command that takes it.
    withDepProject("dep1 >= 0.1.0"):
      addDepVersion("0.2.0")
      cd mainPkgPath:
        check execNimbleYes("refresh").exitCode == QuitSuccess
        let (output, exitCode) = execNimbleYes("install")
        checkpoint(output)
        check exitCode == QuitSuccess
        check output.contains("dep1 0.1.0 -> 0.2.0")
        check output.contains("--refresh")
        # ... and it still installed nothing.
        check getPackageDir(pkgsDir, "dep1-0.2.0") == ""

  test "refresh --packageListOnly leaves the dependency clones alone":
    withDepProject("dep1 >= 0.1.0"):
      addDepVersion("0.2.0")
      cd mainPkgPath:
        let (output, exitCode) = execNimbleYes("refresh", "--packageListOnly")
        check exitCode == QuitSuccess
        check not output.contains("Refreshed")
      let cache = (installDir / "pkgcache" / "tagged_versions.json").readFile
      check not cache.contains("0.2.0")

  template withUnlistedDep(listAge: Duration, body: untyped) =
    ## dep1 registered after the package list was last refreshed, `listAge`
    ## ago, and a main package requiring it.
    withCleanDirs:
      writePkgListFile(@[])
      usePackageListFile pkgListFilePath:
        initDepOrigin(@["0.1.0"])
        writePkgListFile()
        setLastModificationTime(installDir / "packages_official.json",
                                getTime() - listAge)
        initMainPkg("dep1 >= 0.1.0")
        body

  test "a dependency missing from a stale package list refreshes the list":
    withUnlistedDep(initDuration(hours = 2)):
      cd mainPkgPath:
        let (output, exitCode) = execNimbleYes("install")
        checkpoint output
        check exitCode == QuitSuccess
        check output.count("dep1 is not in the package list, refreshing it") == 1
        check output.count("Copying official package list") == 1
        check not output.contains("Refreshed")

  test "a dependency missing from a fresh package list does not refresh it":
    withUnlistedDep(initDuration(minutes = 1)):
      cd mainPkgPath:
        let (output, exitCode) = execNimbleYes("install")
        checkpoint output
        check exitCode == QuitFailure
        check not output.contains("refreshing it")
        check not output.contains("Copying official package list")

  test "a dependency missing from a stale package list does not refresh it offline":
    withUnlistedDep(initDuration(hours = 2)):
      cd mainPkgPath:
        let (output, exitCode) = execNimbleYes("--offline", "install")
        checkpoint output
        check exitCode == QuitFailure
        check not output.contains("Copying official package list")

  test "refresh with nothing new is a no-op":
    withDepProject("dep1 >= 0.1.0"):
      cd mainPkgPath:
        check execNimbleYes("refresh").exitCode == QuitSuccess
        let (output, exitCode) = execNimbleYes("refresh")
        check exitCode == QuitSuccess
        check output.contains("Everything is up to date")
        # picks nothing, writes no lock file
        check not fileExists("nimble.lock")

  test "refresh -g refreshes every globally known package":
    withDepProject("dep1 >= 0.1.0"):
      addDepVersion("0.2.0")
      cd mainPkgPath:
        let (output, exitCode) = execNimbleYes("refresh", "-g")
        check exitCode == QuitSuccess
        # The global pass, not the project one.
        check output.contains("global packages")
        check not output.contains("dependencies of main")
        check output.contains("dep1 0.1.0 -> 0.2.0")

  test "refresh outside a package refreshes globally without -g":
    withDepProject("dep1 >= 0.1.0"):
      addDepVersion("0.2.0")
      # tempDir holds the fixtures but no nimble file, so there is no project
      # to scope the refresh to.
      cd tempDir:
        let (output, exitCode) = execNimbleYes("refresh")
        check exitCode == QuitSuccess
        check output.contains("global packages")
        check output.contains("dep1 0.1.0 -> 0.2.0")

  test "refresh inside a package stays scoped to it without -g":
    withDepProject("dep1 >= 0.1.0"):
      cd mainPkgPath:
        let (output, exitCode) = execNimbleYes("refresh")
        check exitCode == QuitSuccess
        check output.contains("dependencies of main")
        check not output.contains("global packages")

  test "refresh updates a clean develop dependency to its newest tag":
    withDepProject("dep1 >= 0.1.0"):
      tryDoCmdEx(&"git clone {depOriginPath} {depClonePath}")
      cd depClonePath:
        configUserAndEmail()
        tryDoCmdEx("git checkout v0.1.0")
      addDepVersion("0.2.0")
      cd mainPkgPath:
        writeDevelopFile("nimble.develop", @[], @[depClonePath])
        let (output, exitCode) = execNimbleYes("refresh")
        check exitCode == QuitSuccess
        check output.contains("Updated develop dependencies")
        check output.contains("dep1 0.1.0 -> 0.2.0")
      cd depClonePath:
        let tag = tryDoCmdEx("git describe --tags").strip
        check tag == "v0.2.0"

  test "refresh never touches a dirty develop dependency":
    withDepProject("dep1 >= 0.1.0"):
      tryDoCmdEx(&"git clone {depOriginPath} {depClonePath}")
      cd depClonePath:
        configUserAndEmail()
        tryDoCmdEx("git checkout v0.1.0")
      addDepVersion("0.2.0")
      # A tracked file with uncommitted changes; untracked files don't count
      # as dirty (see isWorkingCopyClean).
      let depNimbleFile = depClonePath / "dep1.nimble"
      writeFile(depNimbleFile, readFile(depNimbleFile) & "# local edit\n")
      cd mainPkgPath:
        writeDevelopFile("nimble.develop", @[], @[depClonePath])
        let (output, exitCode) = execNimbleYes("refresh")
        check exitCode == QuitSuccess
        check output.contains("Skipped (uncommitted changes)")
      cd depClonePath:
        let tag = tryDoCmdEx("git describe --tags").strip
        check tag == "v0.1.0"

  test "lock keeps an installed version a newer release would replace":
    # `install` keeps an installed version that still satisfies the
    # requirements; `lock` re-resolved and pinned whatever the cache had
    # learned since. Only `--refresh` goes looking for something newer.
    withDepProject("dep1 >= 0.1.0", true):
      addDepVersion("0.2.0", "dep1")
      cd mainPkgPath:
        check execNimbleYes("refresh").exitCode == QuitSuccess
        check execNimbleYes("lock").exitCode == QuitSuccess
        check lockedVersion("dep1") == "0.1.0"
        # ... and `--refresh` is what moves it.
        check execNimbleYes("lock", "--refresh").exitCode == QuitSuccess
        check lockedVersion("dep1") == "0.2.0"

  test "lock --refresh relocks to a newly published version":
    withDepProject("dep1 >= 0.1.0", true):
      cd mainPkgPath:
        # Lock first so the next publish has an existing pin to keep or move.
        check execNimbleYes("lock").exitCode == QuitSuccess
        check (defaultLockFileName.readFile).contains("0.1.0")
      addDepVersion("0.2.0")   # published after the lock was written
      cd mainPkgPath:
        # A plain `lock` keeps its pins; the newly published version is not used.
        check execNimbleYes("lock").exitCode == QuitSuccess
        check not (defaultLockFileName.readFile).contains("0.2.0")
        check (defaultLockFileName.readFile).contains("0.1.0")

        # `lock --refresh` ignores the pins and relocks to the newest.
        check execNimbleYes("lock", "--refresh").exitCode == QuitSuccess
        check (defaultLockFileName.readFile).contains("0.2.0")
        check not (defaultLockFileName.readFile).contains("0.1.0")

  test "upgrade still works and says it is deprecated":
    withDepProject("dep1 >= 0.1.0", true):
      cd mainPkgPath:
        # Lock first so `upgrade` relocks an existing pin rather than creating one.
        check execNimbleYes("lock").exitCode == QuitSuccess
        check (defaultLockFileName.readFile).contains("0.1.0")
      addDepVersion("0.2.0")   # published after the lock was written
      cd mainPkgPath:
        let (output, exitCode) = execNimbleYes("upgrade")
        check exitCode == QuitSuccess
        # `upgrade` is an alias of `lock --refresh`, so it fetches the remotes
        # and finds 0.2.0 the same way `lock --refresh` does.
        check output.contains("`nimble upgrade` is deprecated")
        check output.contains("nimble lock --refresh")
        check (defaultLockFileName.readFile).contains("0.2.0")
        check not (defaultLockFileName.readFile).contains("0.1.0")

  test "lock --refresh pkg relocks only that package":
    withTwoDepProject:
      cd mainPkgPath:
        check execNimbleYes("lock").exitCode == QuitSuccess
        check lockedVersion("dep1") == "0.1.0"
        check lockedVersion("dep2") == "0.1.0"
      addDepVersion("0.2.0", "dep1")
      addDepVersion("0.2.0", "dep2")
      cd mainPkgPath:
        check execNimbleYes("lock", "--refresh", "dep1").exitCode == QuitSuccess
        # Naming a package scopes the relock to it; dep2 keeps its pin even
        # though 0.2.0 is available for it too.
        check lockedVersion("dep1") == "0.2.0"
        check lockedVersion("dep2") == "0.1.0"

  test "a new requirement leaves the other pins alone":
    withCleanDirs:
      writePkgListFile(@["dep1", "dep2"])
      usePackageListFile pkgListFilePath:
        initDepOrigin(@["0.1.0"], "dep1")
        initDepOrigin(@["0.1.0"], "dep2")
        createDir mainPkgPath
        cd mainPkgPath:
          writeFile("main.nimble", (nimbleFileTemplate % "0.1.0") &
            "requires \"dep1 >= 0.1.0\"\n")
          initRepo()
          commitAll("main")
          check execNimbleYes("lock").exitCode == QuitSuccess
          check lockedVersion("dep1") == "0.1.0"
        # dep1 0.2.0 is published and a refresh makes it visible to resolution,
        # which is the stale-solution state the pins are supposed to hold in.
        addDepVersion("0.2.0", "dep1")
        cd mainPkgPath:
          check execNimbleYes("refresh").exitCode == QuitSuccess
          writeFile("main.nimble", readFile("main.nimble") &
            "requires \"dep2 >= 0.1.0\"\n")
          let (output, exitCode) = execNimbleYes("lock")
          checkpoint(output)
          check exitCode == QuitSuccess
          check lockedVersion("dep2") == "0.1.0"  # the new one is resolved
          check lockedVersion("dep1") == "0.1.0"  # the old pin is not dragged along

  test "lock --refresh preserves compatible transitive pins regardless of lock order (#1849)":
    withSharedDepProject:
      cd mainPkgPath:
        let original = defaultLockFileName.readFile.parseJson
        # Both orders describe exactly the same graph. Resolution must not
        # depend on whether a shared dependency is visited before its users.
        for order in [@["chronos", "websock", "json_rpc"],
                      @["json_rpc", "websock", "chronos"]]:
          var reordered = original.copy
          reordered["packages"] = newJObject()
          for name in order:
            reordered["packages"][name] = original["packages"][name]
          writeFile(defaultLockFileName, reordered.pretty)
          let (output, exitCode) = execNimbleYes("lock", "--refresh", "json_rpc", "--useSystemNim")
          checkpoint(output)
          check exitCode == QuitSuccess
          let updated = defaultLockFileName.readFile.parseJson
          check updated["packages"]["json_rpc"]["version"].getStr == "0.7.0"
          for name in ["chronos", "websock"]:
            check updated["packages"][name] == original["packages"][name]
          check not packageDirExists(pkgsDir, "chronos-4.4.1")
          check not packageDirExists(pkgsDir, "websock-0.4.1")

  test "lock --refresh upgrades an incompatible reverse dependency (#1849)":
    withSharedDepProject:
      cd mainPkgPath:
        let original = defaultLockFileName.readFile.parseJson
        let (output, exitCode) = execNimbleYes("lock", "--refresh", "chronos", "--useSystemNim")
        checkpoint(output)
        check exitCode == QuitSuccess
        let updated = defaultLockFileName.readFile.parseJson
        check lockedVersion("chronos") == "4.4.1"
        check lockedVersion("websock") == "0.4.1"
        check updated["packages"]["json_rpc"] == original["packages"]["json_rpc"]
        check not packageDirExists(pkgsDir, "json_rpc-0.7.0")
        let paths = readFile("nimble.paths")
        check paths.contains("chronos-4.4.1")
        check paths.contains("websock-0.4.1")
        check not paths.contains("websock-0.4.0")

  test "lock --refresh preserves pins whose packages are not installed (#1849)":
    withSharedDepProject:
      cd mainPkgPath:
        let original = defaultLockFileName.readFile.parseJson
        removeDir getPackageDir(pkgsDir, "chronos-4.2.3")
        removeDir getPackageDir(pkgsDir, "websock-0.4.0")
        let (output, exitCode) = execNimbleYes("lock", "--refresh", "json_rpc", "--useSystemNim")
        checkpoint(output)
        check exitCode == QuitSuccess
        let updated = defaultLockFileName.readFile.parseJson
        check lockedVersion("json_rpc") == "0.7.0"
        for name in ["chronos", "websock"]:
          check updated["packages"][name] == original["packages"][name]
        check packageDirExists(pkgsDir, "chronos-4.2.3")
        check packageDirExists(pkgsDir, "websock-0.4.0")

  test "lock pkg relocks from the cache without fetching":
    withTwoDepProject:
      cd mainPkgPath:
        check execNimbleYes("lock").exitCode == QuitSuccess
      addDepVersion("0.2.0", "dep1")
      cd mainPkgPath:
        # Without --refresh nothing is fetched, so the newly published 0.2.0 is
        # not visible yet and the pin stays put.
        check execNimbleYes("lock", "dep1").exitCode == QuitSuccess
        check lockedVersion("dep1") == "0.1.0"

        # Once discovery has seen it, naming the package moves it - and only it.
        check execNimbleYes("refresh").exitCode == QuitSuccess
        check execNimbleYes("lock", "dep1").exitCode == QuitSuccess
        check lockedVersion("dep1") == "0.2.0"
        check lockedVersion("dep2") == "0.1.0"

  test "lock --refresh pkg drags along the dependencies its new version needs":
    withTwoDepProject:
      cd mainPkgPath:
        check execNimbleYes("lock").exitCode == QuitSuccess
        check lockedVersion("dep1") == "0.1.0"
        check lockedVersion("dep2") == "0.1.0"
      # dep1 0.2.0 raises its floor on dep2. Moving dep1 alone would leave the
      # lock file contradicting dep1's own requirements.
      addDepVersion("0.2.0", "dep2")
      addDepVersion("0.2.0", "dep1", requirement = "dep2 >= 0.2.0")
      cd mainPkgPath:
        check execNimbleYes("lock", "--refresh", "dep1").exitCode == QuitSuccess
        check lockedVersion("dep1") == "0.2.0"
        check lockedVersion("dep2") == "0.2.0"

  test "lock --requires moves a pin the tightened constraint rules out":
    withTwoDepProject:
      addDepVersion("0.2.0", "dep2")
      cd mainPkgPath:
        check execNimbleYes("lock", "--refresh").exitCode == QuitSuccess
        check lockedVersion("dep2") == "0.2.0"
        # The constraint has to survive as far as the lock file: dep2 is pinned
        # at a version it forbids, so that pin cannot be carried over as-is.
        check execNimbleYes("lock", "dep1", "--requires: dep2 < 0.2.0")
          .exitCode == QuitSuccess
        check lockedVersion("dep2") == "0.1.0"

  template withCommitPinProject(body: untyped) =
    ## dep1 0.1.0 requires dep2 == 0.1.0; a commit made afterwards raises that
    ## floor to dep2 >= 0.2.0 and is exposed as `pinned`. The main package is
    ## installed while still on dep1 0.1.0, so a cached release of dep1 is
    ## present to be mistaken for the pinned revision.
    withCleanDirs:
      writePkgListFile(@["dep1", "dep2"])
      usePackageListFile pkgListFilePath:
        initDepOrigin(@["0.1.0", "0.2.0"], "dep2")
        cdNewDir originsDirPath / "dep1":
          initRepo()
          writeDepVersion("0.1.0", "dep1", "dep2 == 0.1.0")
        initMainPkg("dep1 == 0.1.0", underVcs = true)
        cd mainPkgPath:
          check execNimbleYes("install").exitCode == QuitSuccess
        var pinned {.inject.} = ""
        cd originsDirPath / "dep1":
          writeDepVersion("0.2.0", "dep1", "dep2 >= 0.2.0")
          pinned = tryDoCmdEx("git rev-parse HEAD").strip
        body

  proc requireCommit(pinned: string) =
    ## Repoint the main package at dep1#<pinned>.
    writeFile(mainPkgPath / "main.nimble",
      (nimbleFileTemplate % "0.1.0") & &"requires \"dep1#{pinned}\"\n")

  test "moving a requirement onto a commit pin relocks it":
    withCommitPinProject:
      cd mainPkgPath:
        check execNimbleYes("lock", "--useSystemNim").exitCode == QuitSuccess
        check lockedVersion("dep1") == "0.1.0"
        requireCommit(pinned)
        # The lock still pins the release the requirement used to name. That
        # release does not answer `#<commit>`, so the lock cannot stand.
        let (output, exitCode) = execNimbleYes("lock", "--useSystemNim")
        checkpoint(output)
        check exitCode == QuitSuccess
        check lockedVersion("dep1") == "#" & pinned
        check lockedRevision("dep1") == pinned

  test "a commit pin resolves offline from a clone that already has the commit":
    # The commit carries a tag here, but nothing ever cloned it on its own: what
    # makes it reachable is that refresh fetched it into the clone backing dep1,
    # and cloning that locally shares its objects.
    withDepProject("dep1 >= 0.1.0", underVcs = true):
      addDepVersion("0.2.0")
      var pinned = ""
      cd originsDirPath / "dep1":
        pinned = tryDoCmdEx("git rev-parse HEAD").strip
      cd mainPkgPath:
        check execNimbleYes("refresh").exitCode == QuitSuccess
        writeFile("main.nimble", (nimbleFileTemplate % "0.1.0") &
          &"requires \"dep1#{pinned}\"\n")
        let (output, exitCode) = execNimbleYes("lock", "--offline")
        checkpoint output
        check exitCode == QuitSuccess
        check lockedVersion("dep1") == "#" & pinned

  test "a commit pin locks the dependencies that revision asks for":
    withCommitPinProject:
      requireCommit(pinned)
      cd mainPkgPath:
        let (output, exitCode) = execNimbleYes("lock", "--useSystemNim")
        checkpoint(output)
        check exitCode == QuitSuccess
        # dep1 at `pinned` needs dep2 >= 0.2.0. The installed dep1 0.1.0 must
        # not stand in for the pinned revision, which would hold dep2 down to
        # the floor that release asked for.
        check lockedVersion("dep1") == "#" & pinned
        check lockedVersion("dep2") == "0.2.0"
