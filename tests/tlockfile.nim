# Copyright (C) the Nimble contributors. All rights reserved.
# BSD License. Look at license.txt for more info.

{.used.}

import unittest, os, strformat, json, strutils, sequtils, tables

import testscommon

import nimblepkg/displaymessages
import nimblepkg/sha1hashes
import nimblepkg/paths
import nimblepkg/vcstools

from nimblepkg/common import cd, dump, cdNewDir
from nimblepkg/tools import tryDoCmdEx, doCmdEx
from nimblepkg/packageinfotypes import DownloadMethod
from nimblepkg/version import PkgTuple, `$`, newVersion, withinRange
from nimblepkg/lockfile import LockFileJsonKeys
from nimblepkg/options import defaultLockFileName, defaultDevelopPath, initOptions
from nimblepkg/developfile import ValidationError, ValidationErrorKind,
  developFileName, getValidationErrorMessage
from nimblepkg/declarativeparser import extractRequiresInfo, getRequires
from nimblepkg/checksums import calculateDirSha1Checksum

suite "lock file":
  type
    PackagesListFileRecord = object
      name: string
      url: string
      `method`: DownloadMethod
      tags: seq[string]
      description: string
      license: string

    PackagesListFileContent = seq[PackagesListFileRecord]

    PkgIdent {.pure.} = enum
      main = "main"
      dep1 = "dep1"
      dep2 = "dep2"

  template definePackageConstants(pkgName: PkgIdent) =
    ## By given dependency number defines all relevant constants for it.

    const
      `pkgName"PkgName"` {.used, inject.} = $pkgName
      `pkgName"PkgNimbleFileName"` {.used, inject.} =
        `pkgName"PkgName"` & ".nimble"
      `pkgName"PkgRepoPath"` {.used, inject.} = tempDir / `pkgName"PkgName"`
      `pkgName"PkgOriginRepoPath"`{.used, inject.} =
        originsDirPath / `pkgName"PkgName"`
      `pkgName"PkgRemoteName"` {.used, inject.} =
        `pkgName"PkgName"` & "Remote"
      `pkgName"PkgRemotePath"` {.used, inject.} =
        additionalRemotesDirPath / `pkgName"PkgRemoteName"`
      `pkgName"PkgOriginRemoteName"` {.used, inject.} =
        `pkgName"PkgName"` & "OriginRemote"
      `pkgName"PkgOriginRemotePath"` {.used, inject.} =
        additionalRemotesDirPath / `pkgName"PkgOriginRemoteName"`

      `pkgName"PkgListFileRecord"` {.used, inject.} = PackagesListFileRecord(
        name: `pkgName"PkgName"`,
        url: `pkgName"PkgOriginRepoPath"`,
        `method`: DownloadMethod.git,
        tags: @["test"],
        description: "This is a test package.",
        license: "MIT")

  const
    tempDir = getTempDir() / "tlockfile"

    originsDirName = "origins"
    originsDirPath = tempDir / originsDirName

    additionalRemotesDirName = "remotes"
    additionalRemotesDirPath = tempDir / additionalRemotesDirName

    pkgListFileName = "packages.json"
    pkgListFilePath = tempDir / pkgListFileName

    nimbleFileTemplate = """
version       = "0.1.0"
author        = "Ivan Bobev"
description   = "A new awesome nimble package"
license       = "MIT"
requires "nim >= 1.5.1"
"""
    additionalFileContent = "proc foo() =\n  echo \"foo\"\n"
    # alternativeAdditionalFileContent  = "proc bar() =\n  echo \"bar\"\n"

  definePackageConstants(PkgIdent.main)
  definePackageConstants(PkgIdent.dep1)
  definePackageConstants(PkgIdent.dep2)

  proc newNimbleFileContent(pkgName, fileTemplate: string,
                            deps: seq[string]): string =
    result = fileTemplate % pkgName
    if deps.len == 0:
      return
    result &= "requires "
    for i, dep in deps:
      result &= &"\"{dep}\""
      if i != deps.len - 1:
        result &= ","

  proc addFiles(files: varargs[string]) =
    var filesStr = ""
    for file in files:
      filesStr &= file & " "
    tryDoCmdEx("git add " & filesStr)

  proc commit(msg: string) =
    tryDoCmdEx("git commit -am " & msg.quoteShell)

  proc push(remote: string) =
    tryDoCmdEx(
      &"git push --set-upstream {remote} {vcsTypeGit.getVcsDefaultBranchName}")

  proc pull(remote: string) =
    tryDoCmdEx("git pull " & remote)

  proc addRemote(remoteName, remoteUrl: string) =
    tryDoCmdEx(&"git remote add {remoteName} {remoteUrl}")

  proc configUserAndEmail =
    tryDoCmdEx("git config user.name \"John Doe\"")
    tryDoCmdEx("git config user.email \"john.doe@example.com\"")

  proc initRepo(isBare = false) =
    let bare = if isBare: "--bare" else: ""
    tryDoCmdEx("git init " & bare)
    configUserAndEmail()

  proc clone(urlFrom, pathTo: string) =
    tryDoCmdEx(&"git clone {urlFrom} {pathTo}")
    cd pathTo: configUserAndEmail()

  proc branch(branchName: string) =
    tryDoCmdEx(&"git branch {branchName}")

  proc checkout(what: string) =
    tryDoCmdEx(&"git checkout {what}")

  proc createBranchAndSwitchToIt(branchName: string) =
    if branchName.len > 0:
      branch(branchName)
      checkout(branchName)

  proc initNewNimbleFile(dir: string, deps: seq[string] = @[]): string =
    let pkgName = dir.splitPath.tail
    let nimbleFileName = pkgName & ".nimble"
    let nimbleFileContent = newNimbleFileContent(
      pkgName, nimbleFileTemplate, deps)
    writeFile(nimbleFileName, nimbleFileContent)
    return nimbleFileName

  proc initNewNimblePackage(dir, clonePath: string, deps: seq[string] = @[]) =
    cdNewDir dir:
      initRepo()
      let nimbleFileName = dir.initNewNimbleFile(deps)
      addFiles(nimbleFileName)
      commit("Initial commit")

    clone(dir, clonePath)

  proc addAdditionalFileToTheRepo(fileName, fileContent: string) =
    writeFile(fileName, fileContent)
    addFiles(fileName)
    commit("Add additional file")

  proc testLockedVcsRevisions(deps: seq[tuple[name, path: string]], lockFileName = defaultLockFileName) =
    check lockFileName.fileExists
    let json = lockFileName.readFile.parseJson 
    for (depName, depPath) in deps:
      let expectedVcsRevision = depPath.getVcsRevision
      check depName in json{$lfjkPackages}
      let lockedVcsRevision =
        json{$lfjkPackages}{depName}{$lfjkPkgVcsRevision}.str.initSha1Hash
      check lockedVcsRevision == expectedVcsRevision

  proc testLockFile(deps: seq[tuple[name, path: string]], isNew: bool, lockFileName = defaultLockFileName) =
    ## Generates or updates a lock file and tests whether it contains
    ## dependencies with given names at given repository paths and whether their
    ## VCS revisions match the written in the lock file ones.
    ##
    ## `isNew` - indicates whether it is expected a new lock file to be
    ## generated if its value is `true` or already existing lock file to be
    ## updated otherwise.

    if isNew:
      check not fileExists(lockFileName)
    else:
      check fileExists(lockFileName)

    let (output, exitCode) = if lockFileName == defaultLockFileName:
        execNimbleYes("lock")
      else:
        execNimbleYes("--lock-file=" & lockFileName, "lock")
    check exitCode == QuitSuccess

    var lines = output.processOutput
    if isNew:
      check lines.inLinesOrdered(generatingTheLockFileMsg)
      check lines.inLinesOrdered(lockFileIsGeneratedMsg)
    else:
      check lines.inLinesOrdered(updatingTheLockFileMsg)
      check lines.inLinesOrdered(lockFileIsUpdatedMsg)

    testLockedVcsRevisions(deps, lockFileName)

  template filesAndDirsToRemove() =
    removeFile pkgListFilePath
    removeDir installDir
    removeDir tempDir

  template cleanUp() =
    filesAndDirsToRemove()
    defer: filesAndDirsToRemove()

  proc writePackageListFile(path: string, content: PackagesListFileContent) =
    let dir = path.splitPath.head
    createDir dir
    writeFile(path, (%content).pretty)

  template withPkgListFile(body: untyped) =
    writePackageListFile(
      pkgListFilePath, @[dep1PkgListFileRecord, dep2PkgListFileRecord])
    usePackageListFile pkgListFilePath:
      body

  proc getRepoRevision(): string =
    result = tryDoCmdEx("git rev-parse HEAD").replace("\n", "")

  proc getRevision(dep: string, lockFileName = defaultLockFileName): string =
    result = lockFileName.readFile.parseJson{$lfjkPackages}{dep}{$lfjkPkgVcsRevision}.str

  proc addAdditionalFileAndPushToRemote(
      repoPath, remoteName, remotePath, fileContent: string) {.used.} =
    cdNewDir remotePath:
      initRepo(isBare = true)
    cd repoPath:
      # Add commit to the dependency.
      addAdditionalFileToTheRepo("dep1.nim", fileContent)
      addRemote(remoteName, remotePath)
      # Push it to the newly added remote to be able to lock.
      push(remoteName)

  proc testDepsSync =
    let (output, exitCode) = execNimbleYes("sync")
    check exitCode == QuitSuccess
    let lines = output.processOutput
    check lines.inLines(
      pkgWorkingCopyIsSyncedMsg(dep1PkgName, dep1PkgRepoPath))
    check lines.inLines(
      pkgWorkingCopyIsSyncedMsg(dep2PkgName, dep2PkgRepoPath))

    cd mainPkgRepoPath:
      # After successful sync the revisions written in the lock file must
      # match those in the lock file.
      testLockedVcsRevisions(@[(dep1PkgName, dep1PkgRepoPath),
                                (dep2PkgName, dep2PkgRepoPath)])

  template outOfSyncDepsTest(branchName: string, body: untyped) =
    cleanUp()
    withPkgListFile:
      initNewNimblePackage(mainPkgOriginRepoPath, mainPkgRepoPath,
                           @[dep1PkgName, dep2PkgName])
      initNewNimblePackage(dep1PkgOriginRepoPath, dep1PkgRepoPath)
      initNewNimblePackage(dep2PkgOriginRepoPath, dep2PkgRepoPath)

      cd dep1PkgOriginRepoPath:
        createBranchAndSwitchToIt(branchName)
        addAdditionalFileToTheRepo("dep1.nim", additionalFileContent)

      cd dep2PkgOriginRepoPath:
        createBranchAndSwitchToIt(branchName)
        addAdditionalFileToTheRepo("dep2.nim", additionalFileContent)

      cd mainPkgOriginRepoPath:
        testLockFile(@[(dep1PkgName, dep1PkgOriginRepoPath),
                       (dep2PkgName, dep2PkgOriginRepoPath)],
                     isNew = true)
        addFiles(defaultLockFileName)
        commit("Add the lock file to version control")

      cd mainPkgRepoPath:
        pull("origin")
        let (_ {.used.}, devCmdExitCode) = execNimble("develop",
          &"-a:{dep1PkgRepoPath}", &"-a:{dep2PkgRepoPath}")
        check devCmdExitCode == QuitSuccess
        `body`

  test "can generate lock file":
    cleanUp()
    withPkgListFile:
      initNewNimblePackage(mainPkgOriginRepoPath, mainPkgRepoPath,
                           @[dep1PkgName])
      initNewNimblePackage(dep1PkgOriginRepoPath, dep1PkgRepoPath)
      cd mainPkgRepoPath:
        testLockFile(@[(dep1PkgName, dep1PkgRepoPath)], isNew = true)

  test "develop dependencies are locked with url and checksum":
    # After `nimble develop -a:<dep>` + `nimble lock` each develop dependency
    # must land in the lock file with a non-empty url and checksum. Regression
    # for `develop --with-dependencies` producing an unusable lock file whose
    # develop/vendor deps had empty `url` and `checksums.sha1`.
    cleanUp()
    withPkgListFile:
      initNewNimblePackage(mainPkgOriginRepoPath, mainPkgRepoPath,
                           @[dep1PkgName, dep2PkgName])
      initNewNimblePackage(dep1PkgOriginRepoPath, dep1PkgRepoPath)
      initNewNimblePackage(dep2PkgOriginRepoPath, dep2PkgRepoPath)
      cd mainPkgRepoPath:
        let (_, devExitCode) = execNimble("develop",
          &"-a:{dep1PkgRepoPath}", &"-a:{dep2PkgRepoPath}")
        check devExitCode == QuitSuccess

        let (_, exitCode) = execNimbleYes("lock")
        check exitCode == QuitSuccess

        let json = defaultLockFileName.readFile.parseJson
        for depName in @[dep1PkgName, dep2PkgName]:
          check depName in json{$lfjkPackages}
          let entry = json{$lfjkPackages}{depName}
          check entry{"url"}.getStr.len > 0
          check entry{"checksums"}{"sha1"}.getStr.len > 0

  test "a develop dependency with srcDir keeps its checksum when installed":
    cleanUp()
    withPkgListFile:
      initNewNimblePackage(mainPkgOriginRepoPath, mainPkgRepoPath,
                           @[dep1PkgName])
      cdNewDir dep1PkgOriginRepoPath:
        initRepo()
        writeFile(dep1PkgNimbleFileName,
                  nimbleFileTemplate & "srcDir = \"src\"\n")
        createDir("src")
        writeFile("src" / "dep1.nim", "const fromSrcDir* = true\n")
        writeFile("README.md", "This file belongs to the package root.\n")
        addFiles(dep1PkgNimbleFileName, "src" / "dep1.nim", "README.md")
        commit("Add a source directory")
      # Match locked downloads from the first checkout, including on Windows.
      tryDoCmdEx("git clone -c core.autocrlf=false -- " &
                 dep1PkgOriginRepoPath.quoteShell & " " & dep1PkgRepoPath.quoteShell)

      cd mainPkgRepoPath:
        require execNimble("develop", &"-a:{dep1PkgRepoPath}").exitCode == QuitSuccess
        require execNimbleYes("lock").exitCode == QuitSuccess
        let locked = parseFile(defaultLockFileName)["packages"][dep1PkgName]
        let lockedChecksum = locked["checksums"]["sha1"].getStr
        require lockedChecksum.len == 40

        # Use the lock in a fresh install, without the develop dependency.
        removeFile(developFileName)
        for dir in toSeq(walkDirs(pkgsDir / (dep1PkgName & "-*"))):
          removeDir(dir)
        let (output, exitCode) = execNimbleYes("setup")
        checkpoint output
        require exitCode == QuitSuccess
        check "match the checksum in the lock file" notin output

        let installed = toSeq(walkDirs(pkgsDir / (dep1PkgName & "-*")))
        require installed.len == 1
        check installed[0].endsWith("-" & lockedChecksum)
        let moduleFile = installed[0] / "dep1.nim"
        require fileExists(moduleFile)
        check "const fromSrcDir* = true" in readFile(moduleFile)

  test "can generate overridden lock file":
    cleanUp()
    withPkgListFile:
      initNewNimblePackage(mainPkgOriginRepoPath, mainPkgRepoPath,
                           @[dep1PkgName])
      initNewNimblePackage(dep1PkgOriginRepoPath, dep1PkgRepoPath)
      cd mainPkgRepoPath:
        testLockFile(@[(dep1PkgName, dep1PkgRepoPath)],
                     isNew = true,
                     lockFileName = "changed-lock-file.lock")

  test "can generate overridden lock file absolute path":
    cleanUp()
    withPkgListFile:
      initNewNimblePackage(mainPkgOriginRepoPath, mainPkgRepoPath,
                           @[dep1PkgName])
      initNewNimblePackage(dep1PkgOriginRepoPath, dep1PkgRepoPath)
      cd mainPkgRepoPath:
        testLockFile(@[(dep1PkgName, dep1PkgRepoPath)],
                     isNew = true,
                     lockFileName = mainPkgRepoPath / "changed-lock-file.lock")

  test "cannot lock because develop dependency is out of range":
    cleanUp()
    withPkgListFile:
      initNewNimblePackage(mainPkgOriginRepoPath, mainPkgRepoPath,
                           @[dep1PkgName, dep2PkgName])
      initNewNimblePackage(dep1PkgOriginRepoPath, dep1PkgRepoPath)
      initNewNimblePackage(dep2PkgOriginRepoPath, dep2PkgRepoPath)
      cd mainPkgRepoPath:
        writeDevelopFile(developFileName, @[],
                         @[dep1PkgRepoPath, dep2PkgRepoPath])

        # Make main package's Nimble file to require dependencies versions
        # different than provided in the develop file.
        let nimbleFileContent = mainPkgNimbleFileName.readFile
        mainPkgNimbleFileName.writeFile(nimbleFileContent.replace(
          &"\"{dep1PkgName}\",\"{dep2PkgName}\"",
          &"\"{dep1PkgName} > 0.1.0\",\"{dep2PkgName} < 0.1.0\""))

        let (output, exitCode) = execNimbleYes("lock")
        check exitCode == QuitFailure
        let mainPkgRepoPath =
          when defined(macosx):
            # This is a workaround for the added `/private` prefix to the main
            # repository Nimble file path when executing the test on macOS.
            "/private" / mainPkgRepoPath
          else:
            mainPkgRepoPath
        let errors = @[
          notInRequiredRangeMsg(dep1PkgName, dep1PkgRepoPath, "0.1.0",
                                mainPkgName, mainPkgRepoPath, "> 0.1.0"),
          notInRequiredRangeMsg(dep2PkgName, dep2PkgRepoPath, "0.1.0",
                                mainPkgName, mainPkgRepoPath, "< 0.1.0")
          ]
        check output.processOutput.inLines(
          invalidDevelopDependenciesVersionsMsg(errors)) or
          output.processOutput.inLines(
          "Downloaded package's version does not satisfy requested version range: wanted > 0.1.0 got 0.1.0.")

  test "lock aligns an out-of-range develop dependency to the resolved version":
    cleanUp()
    withPkgListFile:
      initNewNimblePackage(mainPkgOriginRepoPath, mainPkgRepoPath, @[dep1PkgName])

      # dep1 origin with TWO tagged versions: 0.1.0 then 0.2.0.
      cdNewDir dep1PkgOriginRepoPath:
        initRepo()
        discard dep1PkgOriginRepoPath.initNewNimbleFile()   # version 0.1.0
        addFiles(dep1PkgNimbleFileName)
        commit("v0.1.0")
        tryDoCmdEx("git tag v0.1.0")
        # bump to 0.2.0
        writeFile(dep1PkgNimbleFileName,
          readFile(dep1PkgNimbleFileName).replace("0.1.0", "0.2.0"))
        commit("v0.2.0")
        tryDoCmdEx("git tag v0.2.0")

      # develop clone has BOTH tags; park it on the OLD version 0.1.0.
      clone(dep1PkgOriginRepoPath, dep1PkgRepoPath)
      var oldRev, newRev: string
      cd dep1PkgRepoPath:
        checkout("v0.1.0")
        oldRev = getRepoRevision()
        newRev = tryDoCmdEx("git rev-parse v0.2.0").replace("\n", "")
      check oldRev != newRev

      cd mainPkgRepoPath:
        # require the NEW version; develop checkout (0.1.0) is out of range.
        let nimbleFileContent = mainPkgNimbleFileName.readFile
        mainPkgNimbleFileName.writeFile(
          nimbleFileContent.replace(&"\"{dep1PkgName}\"", &"\"{dep1PkgName} >= 0.2.0\""))
        writeDevelopFile(developFileName, @[], @[dep1PkgRepoPath])

        let (output {.used.}, exitCode) = execNimbleYes("lock")
        check exitCode == QuitSuccess
        # the develop checkout was moved from v0.1.0 to the v0.2.0 commit
        cd dep1PkgRepoPath: check getRepoRevision() == newRev
        # and the lock records dep1 at the aligned (v0.2.0) revision
        check getRevision(dep1PkgName) == newRev

  test "lock refuses to align a develop dependency with a dirty working copy":
    cleanUp()
    withPkgListFile:
      initNewNimblePackage(mainPkgOriginRepoPath, mainPkgRepoPath, @[dep1PkgName])

      cdNewDir dep1PkgOriginRepoPath:
        initRepo()
        discard dep1PkgOriginRepoPath.initNewNimbleFile()
        addFiles(dep1PkgNimbleFileName)
        commit("v0.1.0")
        tryDoCmdEx("git tag v0.1.0")
        writeFile(dep1PkgNimbleFileName,
          readFile(dep1PkgNimbleFileName).replace("0.1.0", "0.2.0"))
        commit("v0.2.0")
        tryDoCmdEx("git tag v0.2.0")

      clone(dep1PkgOriginRepoPath, dep1PkgRepoPath)
      cd dep1PkgRepoPath:
        checkout("v0.1.0")
        # Dirty a TRACKED file. `isWorkingCopyClean` runs `git status
        # --untracked-files=no`, so an untracked file would NOT count as dirty.
        writeFile(dep1PkgNimbleFileName,
          readFile(dep1PkgNimbleFileName) & "\n# dirty\n")

      cd mainPkgRepoPath:
        let nimbleFileContent = mainPkgNimbleFileName.readFile
        mainPkgNimbleFileName.writeFile(
          nimbleFileContent.replace(&"\"{dep1PkgName}\"", &"\"{dep1PkgName} >= 0.2.0\""))
        writeDevelopFile(developFileName, @[], @[dep1PkgRepoPath])

        var revBefore: string
        cd dep1PkgRepoPath: revBefore = getRepoRevision()
        let (output, exitCode) = execNimbleYes("lock")
        check exitCode == QuitFailure
        check output.contains("uncommitted changes")
        check output.contains(dep1PkgName)
        # checkout did NOT move (we raise before doCheckout on a dirty repo)
        var revAfter: string
        cd dep1PkgRepoPath: revAfter = getRepoRevision()
        check revAfter == revBefore

  test "lock leaves an in-range develop dependency untouched":
    cleanUp()
    withPkgListFile:
      initNewNimblePackage(mainPkgOriginRepoPath, mainPkgRepoPath, @[dep1PkgName])
      initNewNimblePackage(dep1PkgOriginRepoPath, dep1PkgRepoPath)   # single version 0.1.0
      cd mainPkgRepoPath:
        writeDevelopFile(developFileName, @[], @[dep1PkgRepoPath])
        var revBefore: string
        cd dep1PkgRepoPath: revBefore = getRepoRevision()
        let (_, exitCode) = execNimbleYes("lock")
        check exitCode == QuitSuccess
        var revAfter: string
        cd dep1PkgRepoPath: revAfter = getRepoRevision()
        check revAfter == revBefore                  # no move
        check getRevision(dep1PkgName) == revBefore

  test "can download locked dependencies":
    cleanUp()
    withPkgListFile:
      initNewNimblePackage(mainPkgOriginRepoPath, mainPkgRepoPath,
                           @[dep1PkgName, dep2PkgName])
      initNewNimblePackage(dep1PkgOriginRepoPath, dep1PkgRepoPath)
      initNewNimblePackage(dep2PkgOriginRepoPath, dep2PkgRepoPath)
      cd mainPkgRepoPath:
        testLockFile(@[(dep1PkgName, dep1PkgRepoPath),
                       (dep2PkgName, dep2PkgRepoPath)],
                     isNew = true)
        removeDir installDir
        let (output, exitCode) = execNimbleYes("install", "--debug")
        check exitCode == QuitSuccess
        let lines = output.processOutput
        check lines.inLines(&"Downloading {dep1PkgOriginRepoPath}") or
              lines.inLines(&"Fetching {dep1PkgOriginRepoPath}")
        check lines.inLines(&"Downloading {dep2PkgOriginRepoPath}") or
              lines.inLines(&"Fetching {dep2PkgOriginRepoPath}")

  test "uses the repository URL from the lock file (#1837)":
    cleanUp()
    withPkgListFile:
      initNewNimblePackage(mainPkgOriginRepoPath, mainPkgRepoPath,
                           @[dep1PkgName])

      # packages.json points dep1 at this repository. Its revision is
      # deliberately unrelated to the one in the lock file.
      initNewNimblePackage(dep1PkgOriginRepoPath, dep1PkgRepoPath)

      # The lock file points the same package name at a different repository.
      # A marker module makes it possible to verify which source was installed.
      let lockedOrigin = originsDirPath / "locked-dep1"
      cdNewDir lockedOrigin:
        initRepo()
        writeFile(dep1PkgNimbleFileName,
                  newNimbleFileContent(dep1PkgName, nimbleFileTemplate, @[]))
        writeFile(dep1PkgName & ".nim", "const fromLockedRepository* = true\n")
        addFiles(dep1PkgNimbleFileName, dep1PkgName & ".nim")
        commit("Create locked dep1 fork")

      var lockedRevision: string
      cd lockedOrigin:
        lockedRevision = getRepoRevision()
      let lockedChecksum = calculateDirSha1Checksum(lockedOrigin)

      cd mainPkgRepoPath:
        writeFile(defaultLockFileName, (%*{
          "version": 2,
          "packages": {
            dep1PkgName: {
              "version": "0.1.0",
              "vcsRevision": lockedRevision,
              "url": lockedOrigin,
              "downloadMethod": "git",
              "dependencies": [],
              "checksums": {"sha1": $lockedChecksum}
            }
          },
          "tasks": {}
        }).pretty)

        let (output, exitCode) = execNimbleYes("setup", "--debug")
        checkpoint output
        check exitCode == QuitSuccess
        check output.contains(lockedOrigin)
        check not output.contains(
          &"Downloading {dep1PkgOriginRepoPath} (")
        check not output.contains(
          &"Fetching {dep1PkgOriginRepoPath} (")

        var installedLockedSource = false
        for kind, path in walkDir(pkgsDir):
          if kind == pcDir and
             path.extractFilename.startsWith(dep1PkgName & "-"):
            installedLockedSource = fileExists(path / (dep1PkgName & ".nim"))
            break
        check installedLockedSource

  proc writeDep1LockFile(checksum: string) =
    ## A lock file with `dep1` at its origin's revision and the given checksum.
    var revision: string
    cd dep1PkgOriginRepoPath:
      revision = getRepoRevision()
    writeFile(defaultLockFileName, (%*{
      "version": 2,
      "packages": {
        dep1PkgName: {
          "version": "0.1.0",
          "vcsRevision": revision,
          "url": dep1PkgOriginRepoPath,
          "downloadMethod": "git",
          "dependencies": [],
          "checksums": {"sha1": checksum}
        }
      },
      "tasks": {}
    }).pretty)

  const otherChecksum = "0123456789abcdef0123456789abcdef01234567"

  test "a download that doesn't match the lock file's checksum is reported":
    cleanUp()
    withPkgListFile:
      initNewNimblePackage(mainPkgOriginRepoPath, mainPkgRepoPath,
                           @[dep1PkgName])
      initNewNimblePackage(dep1PkgOriginRepoPath, dep1PkgRepoPath)
      cd mainPkgRepoPath:
        writeDep1LockFile(otherChecksum)
        let (output, exitCode) = execNimbleYes("setup")
        checkpoint output
        check exitCode == QuitSuccess
        check &"{dep1PkgName} 0.1.0 from {dep1PkgOriginRepoPath} doesn't " &
              "match the checksum in the lock file" in output
        check "This will become an error in a future version." in output

  test "an installed package that doesn't match the lock file's checksum is reported":
    cleanUp()
    withPkgListFile:
      initNewNimblePackage(mainPkgOriginRepoPath, mainPkgRepoPath,
                           @[dep1PkgName])
      initNewNimblePackage(dep1PkgOriginRepoPath, dep1PkgRepoPath)
      cd mainPkgRepoPath:
        writeDep1LockFile($calculateDirSha1Checksum(dep1PkgOriginRepoPath))
        var (output, exitCode) = execNimbleYes("setup")
        checkpoint output
        check exitCode == QuitSuccess
        check "match the checksum in the lock file" notin output

        writeDep1LockFile(otherChecksum)
        (output, exitCode) = execNimbleYes("setup")
        checkpoint output
        check exitCode == QuitSuccess
        check &"{dep1PkgName} 0.1.0 in " in output
        check "doesn't match the checksum in the lock file" in output
        check "This will become an error in a future version." in output

  test "a lock file without checksums can be used":
    cleanUp()
    withPkgListFile:
      initNewNimblePackage(mainPkgOriginRepoPath, mainPkgRepoPath,
                           @[dep1PkgName])
      initNewNimblePackage(dep1PkgOriginRepoPath, dep1PkgRepoPath)
      cd mainPkgRepoPath:
        writeDep1LockFile(otherChecksum)
        var lock = parseFile(defaultLockFileName)
        lock["packages"][dep1PkgName].delete("checksums")
        writeFile(defaultLockFileName, lock.pretty)
        var (output, exitCode) = execNimbleYes("setup")
        checkpoint output
        check exitCode == QuitSuccess
        check "match the checksum in the lock file" notin output

        lock["packages"][dep1PkgName].delete("vcsRevision")
        writeFile(defaultLockFileName, lock.pretty)
        (output, exitCode) = execNimbleYes("setup")
        checkpoint output
        check exitCode == QuitFailure
        check &"The package \"{dep1PkgName}\" has no \"vcsRevision\"" in output

  # test "can update already existing lock file":
  #   cleanUp()
  #   withPkgListFile:
  #     initNewNimblePackage(mainPkgOriginRepoPath, mainPkgRepoPath,
  #                          @[dep1PkgName])
  #     initNewNimblePackage(dep1PkgOriginRepoPath, dep1PkgRepoPath)
  #     initNewNimblePackage(dep2PkgOriginRepoPath, dep2PkgRepoPath)

  #     cd mainPkgRepoPath:
  #       testLockFile(@[(dep1PkgName, dep1PkgRepoPath)], isNew = true)
  #       # Add additional dependency to the nimble file.
  #       let mainPkgNimbleFileContent = newNimbleFileContent(mainPkgName,
  #         nimbleFileTemplate, @[dep1PkgName, dep2PkgName])
  #       writeFile(mainPkgNimbleFileName, mainPkgNimbleFileContent)
  #       # Make first dependency to be in develop mode.
  #       writeDevelopFile(developFileName, @[], @[dep1PkgRepoPath, dep2PkgRepoPath])

  #     cd dep1PkgOriginRepoPath:
  #       # Add additional file to the first dependency, commit and push.
  #       addAdditionalFileToTheRepo("dep1.nim", additionalFileContent)

  #     cd dep1PkgRepoPath:
  #       pull("origin")

  #     cd mainPkgRepoPath:
  #       # On second lock the first package revision is updated and a second
  #       # package is added as dependency.
  #       testLockFile(@[(dep1PkgName, dep1PkgRepoPath),
  #                      (dep2PkgName, dep2PkgRepoPath)],
  #                    isNew = false)

  test "can list out of sync develop dependencies":
    outOfSyncDepsTest(""):
      let (output, exitCode) = execNimbleYes("sync", "--list-only")
      check exitCode == QuitSuccess
      let lines = output.processOutput
      check lines.inLines(
        pkgWorkingCopyNeedsSyncingMsg(dep1PkgName, dep1PkgRepoPath))
      check lines.inLines(
        pkgWorkingCopyNeedsSyncingMsg(dep2PkgName, dep2PkgRepoPath))

  test "can sync out of sync develop dependencies":
    outOfSyncDepsTest(""):
      testDepsSync()

  test "can switch to another branch when syncing":
    const newBranchName = "new-branch"
    outOfSyncDepsTest(newBranchName):
      testDepsSync()
      check dep1PkgRepoPath.getCurrentBranch == newBranchName
      check dep2PkgRepoPath.getCurrentBranch == newBranchName

  test "cannot lock because the directory is not under version control":
    cleanUp()
    withPkgListFile:
      initNewNimblePackage(mainPkgOriginRepoPath,  mainPkgRepoPath,
                           @[dep1PkgName])
      initNewNimblePackage(dep1PkgOriginRepoPath, dep1PkgRepoPath)
      cd dep1PkgRepoPath:
        # Remove working copy from version control.
        removeDir(".git")
      cd mainPkgRepoPath:
        writeDevelopFile(developFileName, @[], @[dep1PkgRepoPath])
        let (output, exitCode) = execNimbleYes("lock")
        check exitCode == QuitFailure
        let
          error = ValidationError(kind: vekDirIsNotUnderVersionControl,
                                  path: dep1PkgRepoPath)
          errorMessage = getValidationErrorMessage(dep1PkgName, error)
        check output.processOutput.inLines(errorMessage)

  test "cannot lock because the working copy is not clean":
    cleanUp()
    withPkgListFile:
      initNewNimblePackage(mainPkgOriginRepoPath,  mainPkgRepoPath,
                           @[dep1PkgName])
      initNewNimblePackage(dep1PkgOriginRepoPath, dep1PkgRepoPath)
      cd dep1PkgRepoPath:
        # Add a file to make the working copy not clean.
        writeFile("dirty", "dirty")
        addFiles("dirty")
      cd mainPkgRepoPath:
        writeDevelopFile(developFileName, @[], @[dep1PkgRepoPath])
        let (output, exitCode) = execNimbleYes("lock")
        check exitCode == QuitFailure
        let
          error = ValidationError(kind: vekWorkingCopyIsNotClean,
                                  path: dep1PkgRepoPath)
          errorMessage = getValidationErrorMessage(dep1PkgName, error)
        check output.processOutput.inLines(errorMessage)

  test "cannot lock because the working copy has not pushed VCS revision":
    cleanUp()
    withPkgListFile:
      initNewNimblePackage(mainPkgOriginRepoPath,  mainPkgRepoPath,
                           @[dep1PkgName])
      initNewNimblePackage(dep1PkgOriginRepoPath, dep1PkgRepoPath)
      cd dep1PkgRepoPath:
        addAdditionalFileToTheRepo("dep1.nim", additionalFileContent)
      cd mainPkgRepoPath:
        writeDevelopFile(developFileName, @[], @[dep1PkgRepoPath])
        let (output, exitCode) = execNimbleYes("lock")
        check exitCode == QuitFailure
        let
          error = ValidationError(kind: vekVcsRevisionIsNotPushed,
                                  path: dep1PkgRepoPath)
          errorMessage = getValidationErrorMessage(dep1PkgName, error)
        check output.processOutput.inLines(errorMessage)

  test "cannot sync because the working copy needs lock":
    cleanUp()
    withPkgListFile:
      initNewNimblePackage(mainPkgOriginRepoPath,  mainPkgRepoPath,
                           @[dep1PkgName])
      initNewNimblePackage(dep1PkgOriginRepoPath, dep1PkgRepoPath)
      cd mainPkgRepoPath:
        writeDevelopFile(developFileName, @[], @[dep1PkgRepoPath])
        testLockFile(@[(dep1PkgName, dep1PkgRepoPath)], isNew = true)
      cd dep1PkgOriginRepoPath:
        addAdditionalFileToTheRepo("dep1.nim", additionalFileContent)
      cd dep1PkgRepoPath:
        pull("origin")
      cd mainPkgRepoPath:
        let (output, exitCode) = execNimbleYes("sync")
        check exitCode == QuitFailure
        let
          error = ValidationError(kind: vekWorkingCopyNeedsLock,
                                  path: dep1PkgRepoPath)
          errorMessage = getValidationErrorMessage(dep1PkgName, error)
        check output.processOutput.inLines(errorMessage)

  test "check fails because the working copy needs sync":
     outOfSyncDepsTest(""):
       let (output, exitCode) = execNimble("check")
       check exitCode == QuitFailure
       let
         error = ValidationError(kind: vekWorkingCopyNeedsSync,
                                 path: dep1PkgRepoPath)
         errorMessage = getValidationErrorMessage(dep1PkgName, error)
       check output.processOutput.inLines(errorMessage)

  test "can lock with dirty non-deps in develop file":
    cleanUp()
    withPkgListFile:
      initNewNimblePackage(mainPkgOriginRepoPath, mainPkgRepoPath,
                           @[dep1PkgName])
      initNewNimblePackage(dep1PkgOriginRepoPath, dep1PkgRepoPath)
      initNewNimblePackage(dep2PkgOriginRepoPath, dep2PkgRepoPath)

      cd dep2PkgRepoPath:
        # make dep2 dirty
        writeFile("dirty", "dirty")
        addFiles("dirty")


      cd mainPkgRepoPath:
        # make main dirty
        writeFile("dirty", "dirty")
        addFiles("dirty")
        writeDevelopFile(developFileName, @[],
                         @[dep2PkgRepoPath, mainPkgRepoPath, dep1PkgRepoPath])
        testLockFile(@[(dep1PkgName, dep1PkgRepoPath)], isNew = true)

  test "can sync ignoring deps not present in lock file even if they are in develop file":
    cleanUp()
    withPkgListFile:
      initNewNimblePackage(mainPkgOriginRepoPath, mainPkgRepoPath,
                           @[dep1PkgName])
      initNewNimblePackage(dep1PkgOriginRepoPath, dep1PkgRepoPath)
      cd mainPkgRepoPath:
        testLockFile(@[(dep1PkgName, dep1PkgRepoPath)], isNew = true)
        writeDevelopFile(developFileName, @[], @[dep1PkgRepoPath, mainPkgOriginRepoPath])
        let (_, exitCode) = execNimbleYes("--debug", "--verbose", "sync")
        check exitCode == QuitSuccess

  #TODO we are going to introduce a new way to lock nim, this is too convoluted
  # test "can generate lock file for nim as dep":
  #   cleanUp()
  #   let nimDir = defaultDevelopPath / "Nim"
  #   cd "nimdep":
  #     removeFile "nimble.develop"
  #     removeFile "nimble.lock"
  #     removeDir nimDir
  #     check execNimbleYes("-y", "develop", "nim").exitCode == QuitSuccess
  #     cd nimDir:
  #       let (_, exitCode) = execNimbleYes("-y", "install")
  #       check exitCode == QuitSuccess

  #     # check if the compiler version will be used when doing build
  #     testLockFile(@[("nim", nimDir)], isNew = true)
  #     removeFile "nimble.develop"
  #     removeDir nimDir

  #     let (output, exitCodeInstall) = execNimbleYes("-y", "build")
  #     check exitCodeInstall == QuitSuccess
  #     let usingNim = when defined(Windows): "nim.exe for compilation" else: "bin/nim for compilation"
  #     check output.contains(usingNim)

  #     # check the nim version
  #     let (outputVersion, _) = execNimble("version")
  #     check outputVersion.contains(getRevision("nim"))

  #     let (outputGlobalNim, exitCodeGlobalNim) = execNimbleYes("-y", "--use-system-nim", "build")
  #     check exitCodeGlobalNim == QuitSuccess
  #     check not outputGlobalNim.contains(usingNim)

  test "can install task level deps when dep has subdeb":
    cleanUp()
    cd "lockfile-subdep":
      check execNimbleYes("test").exitCode == QuitSuccess

  test "can upgrade a dependency.":
    cleanUp()
    withPkgListFile:
      initNewNimblePackage(mainPkgOriginRepoPath, mainPkgRepoPath,
                           @[dep1PkgName])
      initNewNimblePackage(dep1PkgOriginRepoPath, dep1PkgRepoPath)

      cd mainPkgRepoPath:
        check execNimbleYes("lock").exitCode == QuitSuccess

      cd dep1PkgOriginRepoPath:
        addAdditionalFileToTheRepo("dep1.nim", "echo 42")
        let newRevision = getRepoRevision()
        cd mainPkgRepoPath:
          check newRevision != getRevision(dep1PkgName)
          let res = execNimbleYes("upgrade", fmt "{dep1PkgName}@#{newRevision}")
          check newRevision == getRevision(dep1PkgName)
          check res.exitCode == QuitSuccess

  test "upgrade with no args does not change nim":
    cleanUp()
    withPkgListFile:
      initNewNimblePackage(mainPkgOriginRepoPath, mainPkgRepoPath, @[dep1PkgName])
      initNewNimblePackage(dep1PkgOriginRepoPath, dep1PkgRepoPath)

      var nimBefore: string
      cd mainPkgRepoPath:
        check execNimbleYes("lock").exitCode == QuitSuccess
        let j = defaultLockFileName.readFile.parseJson
        nimBefore =
          if "nim" in j{$lfjkPackages}: j{$lfjkPackages}{"nim"}{$lfjkPkgVcsRevision}.str
          else: ""

      cd dep1PkgOriginRepoPath:
        addAdditionalFileToTheRepo("dep1.nim", "echo 1")
        check execNimbleYes("install").exitCode == QuitSuccess
        cd mainPkgRepoPath:
          check execNimbleYes("upgrade").exitCode == QuitSuccess
          let j2 = defaultLockFileName.readFile.parseJson
          let nimAfter =
            if "nim" in j2{$lfjkPackages}: j2{$lfjkPackages}{"nim"}{$lfjkPkgVcsRevision}.str
            else: ""
          check nimAfter == nimBefore     # nim unchanged

  test "upgrade with no args is a no-op when already newest":
    cleanUp()
    withPkgListFile:
      initNewNimblePackage(mainPkgOriginRepoPath, mainPkgRepoPath, @[dep1PkgName])
      initNewNimblePackage(dep1PkgOriginRepoPath, dep1PkgRepoPath)
      var before: string
      cd mainPkgRepoPath:
        check execNimbleYes("lock").exitCode == QuitSuccess
        before = getRevision(dep1PkgName)
      cd mainPkgRepoPath:
        let (_, exitCode) = execNimbleYes("upgrade")     # nothing newer exists
        check exitCode == QuitSuccess
        check getRevision(dep1PkgName) == before          # lock unchanged

  test "upgrade with no args realigns a develop dependency":
    cleanUp()
    withPkgListFile:
      initNewNimblePackage(mainPkgOriginRepoPath, mainPkgRepoPath, @[dep1PkgName])

      cdNewDir dep1PkgOriginRepoPath:
        initRepo()
        discard dep1PkgOriginRepoPath.initNewNimbleFile()
        addFiles(dep1PkgNimbleFileName)
        commit("v0.1.0"); tryDoCmdEx("git tag v0.1.0")
        writeFile(dep1PkgNimbleFileName, readFile(dep1PkgNimbleFileName).replace("0.1.0", "0.2.0"))
        commit("v0.2.0"); tryDoCmdEx("git tag v0.2.0")

      clone(dep1PkgOriginRepoPath, dep1PkgRepoPath)
      var oldRev, newRev: string
      cd dep1PkgRepoPath:
        checkout("v0.1.0"); oldRev = getRepoRevision()
        newRev = tryDoCmdEx("git rev-parse v0.2.0").replace("\n", "")
      check oldRev != newRev

      cd mainPkgRepoPath:
        let nf = mainPkgNimbleFileName.readFile
        mainPkgNimbleFileName.writeFile(nf.replace(&"\"{dep1PkgName}\"", &"\"{dep1PkgName} >= 0.2.0\""))
        writeDevelopFile(developFileName, @[], @[dep1PkgRepoPath])
        let res = execNimbleYes("upgrade")
        check res.exitCode == QuitSuccess
        var afterRev: string
        cd dep1PkgRepoPath: afterRev = getRepoRevision()
        check afterRev == newRev                        # vendor checkout aligned to v0.2.0
        check getRevision(dep1PkgName) == newRev

  test "upgrade with no args bumps to a newer tagged version":
    cleanUp()
    withPkgListFile:
      initNewNimblePackage(mainPkgOriginRepoPath, mainPkgRepoPath, @[dep1PkgName])

      # dep1 origin starts at version 0.1.0 (one tag).
      cdNewDir dep1PkgOriginRepoPath:
        initRepo()
        discard dep1PkgOriginRepoPath.initNewNimbleFile()   # version 0.1.0
        addFiles(dep1PkgNimbleFileName)
        commit("v0.1.0"); tryDoCmdEx("git tag v0.1.0")
      clone(dep1PkgOriginRepoPath, dep1PkgRepoPath)

      cd mainPkgRepoPath:
        check execNimbleYes("lock").exitCode == QuitSuccess     # locks dep1 0.1.0

      # dep1 0.2.0 appears upstream and is installed (cache populated).
      var newRev: string
      cd dep1PkgOriginRepoPath:
        writeFile(dep1PkgNimbleFileName,
          readFile(dep1PkgNimbleFileName).replace("0.1.0", "0.2.0"))
        commit("v0.2.0"); tryDoCmdEx("git tag v0.2.0")
        newRev = getRepoRevision()                            # the v0.2.0 commit
        check execNimbleYes("install").exitCode == QuitSuccess
        cd mainPkgRepoPath:
          let (_, exitCode) = execNimbleYes("upgrade")
          check exitCode == QuitSuccess
          check getRevision(dep1PkgName) == newRev            # lock bumped to dep1 0.2.0

  test "upgrade with no args does not add nim to a lock that has none":
    cleanUp()
    withPkgListFile:
      initNewNimblePackage(mainPkgOriginRepoPath, mainPkgRepoPath, @[dep1PkgName])
      initNewNimblePackage(dep1PkgOriginRepoPath, dep1PkgRepoPath)

      cd mainPkgRepoPath:
        # Drop the `requires "nim >= 1.5.1"` line so nim is never locked.
        let nf = mainPkgNimbleFileName.readFile
        mainPkgNimbleFileName.writeFile(nf.replace("requires \"nim >= 1.5.1\"", ""))
        check execNimbleYes("lock").exitCode == QuitSuccess
        check "nim" notin defaultLockFileName.readFile.parseJson{$lfjkPackages}

      cd dep1PkgOriginRepoPath:
        addAdditionalFileToTheRepo("dep1.nim", "echo 1")
        check execNimbleYes("install").exitCode == QuitSuccess
        cd mainPkgRepoPath:
          check execNimbleYes("upgrade").exitCode == QuitSuccess
          check "nim" notin defaultLockFileName.readFile.parseJson{$lfjkPackages}   # still no nim

  test "can upgrade: the new version of the package has a new dep":
    cleanUp()
    withPkgListFile:
      initNewNimblePackage(mainPkgOriginRepoPath, mainPkgRepoPath, @[dep1PkgName])
      initNewNimblePackage(dep1PkgOriginRepoPath, dep1PkgRepoPath)
      initNewNimblePackage(dep2PkgOriginRepoPath, dep2PkgRepoPath)

      cd mainPkgRepoPath:
        check execNimbleYes("lock").exitCode == QuitSuccess

      cd dep1PkgOriginRepoPath:
        let nimbleFile = initNewNimbleFile(dep1PkgOriginRepoPath, @[dep2PkgName])
        addFiles(nimbleFile)
        commit("Add dependency to pkg2")

        let newRevision = getRepoRevision()
        cd mainPkgRepoPath:
          let res = execNimbleYes("upgrade", fmt "{dep1PkgName}@#{newRevision}")
          check newRevision == getRevision(dep1PkgName)
          check res.exitCode == QuitSuccess         
          
          testLockedVcsRevisions(@[(dep1PkgName, dep1PkgOriginRepoPath),
                                   (dep2PkgName, dep2PkgOriginRepoPath)])

  test "can upgrade: upgrade minimal set of deps":
    cleanUp()
    withPkgListFile:
      initNewNimblePackage(mainPkgOriginRepoPath, mainPkgRepoPath,
                           @[dep1PkgName])
      initNewNimblePackage(dep1PkgOriginRepoPath, dep1PkgRepoPath, @[dep2PkgName])
      initNewNimblePackage(dep2PkgOriginRepoPath, dep2PkgRepoPath)

      cd mainPkgRepoPath:
        check execNimbleYes("lock").exitCode == QuitSuccess

      cd dep1PkgOriginRepoPath:
        addAdditionalFileToTheRepo("dep1.nim", "echo 1")

      cd dep2PkgOriginRepoPath:
        let first =  getRepoRevision()
        addAdditionalFileToTheRepo("dep2.nim", "echo 2")
        let second = getRepoRevision()

        check execNimbleYes("install").exitCode == QuitSuccess

        cd mainPkgRepoPath:
          # verify that it won't upgrade version first
          check execNimbleYes("upgrade", fmt "{dep1PkgName}@#HEAD").exitCode == QuitSuccess
          check getRevision(dep2PkgName) == first

          check execNimbleYes("upgrade", fmt "{dep2PkgName}@#{second}").exitCode == QuitSuccess
          check getRevision(dep2PkgName) == second

          # # verify that it won't upgrade version second
          check execNimbleYes("upgrade", fmt "{dep1PkgName}@#HEAD").exitCode == QuitSuccess
          check getRevision(dep2PkgName) == second

  test "can upgrade: the new version of the package with removed dep":
    cleanUp()
    withPkgListFile:
      initNewNimblePackage(mainPkgOriginRepoPath, mainPkgRepoPath, @[dep1PkgName])
      initNewNimblePackage(dep1PkgOriginRepoPath, dep1PkgRepoPath, @[dep2PkgName])
      initNewNimblePackage(dep2PkgOriginRepoPath, dep2PkgRepoPath)

      cd mainPkgRepoPath:
        check execNimbleYes("lock").exitCode == QuitSuccess

      cd dep1PkgOriginRepoPath:
        let nimbleFile = initNewNimbleFile(dep1PkgOriginRepoPath)
        addFiles(nimbleFile)
        commit("Remove pkg2 dep")

        cd mainPkgRepoPath:
          let res = execNimbleYes("upgrade", fmt "{dep1PkgName}@#HEAD")
          check res.exitCode == QuitSuccess
          let pkgs = defaultLockFileName.readFile.parseJson{$lfjkPackages}.keys.toSeq
          check "dep1" in pkgs
          check "dep2" notin pkgs

  test "can upgrade: changing nimble requirement only upgrades target pkg (#1693)":
    # Reproduces https://github.com/nim-lang/nimble/issues/1693
    # When the .nimble file's version requirement for a package changes,
    # `nimble upgrade pkg` should only upgrade that package, not the entire lock file.
    cleanUp()
    withPkgListFile:
      initNewNimblePackage(mainPkgOriginRepoPath, mainPkgRepoPath,
                           @[dep1PkgName, dep2PkgName])
      initNewNimblePackage(dep1PkgOriginRepoPath, dep1PkgRepoPath)
      initNewNimblePackage(dep2PkgOriginRepoPath, dep2PkgRepoPath)

      var dep2RevisionBefore: string
      cd mainPkgRepoPath:
        check execNimbleYes("lock").exitCode == QuitSuccess
        dep2RevisionBefore = getRevision(dep2PkgName)

      # Bump dep1 to version 0.2.0 in its origin repo
      cd dep1PkgOriginRepoPath:
        let nimbleFile = dep1PkgName & ".nimble"
        writeFile(nimbleFile, """
version       = "0.2.0"
author        = "Ivan Bobev"
description   = "A new awesome nimble package"
license       = "MIT"
requires "nim >= 1.5.1"
""")
        addFiles(nimbleFile)
        commit("Bump to 0.2.0")

      # Also add a new commit to dep2 (simulating upstream activity)
      cd dep2PkgOriginRepoPath:
        addAdditionalFileToTheRepo("dep2_extra.nim", "echo \"extra\"")

      # Update main's .nimble to require dep1 >= 0.2.0
      cd mainPkgRepoPath:
        let mainNimbleFile = mainPkgName & ".nimble"
        writeFile(mainNimbleFile, newNimbleFileContent(mainPkgName, """
version       = "0.1.0"
author        = "Ivan Bobev"
description   = "A new awesome nimble package"
license       = "MIT"
requires "nim >= 1.5.1"
""", @[dep2PkgName]) & "\n" & "requires \"dep1 >= 0.2.0\"")
        addFiles(mainNimbleFile)
        commit("Bump dep1 requirement")

        # Upgrade only dep1
        let res = execNimbleYes("upgrade", dep1PkgName)
        check res.exitCode == QuitSuccess

        # dep2 should NOT have been upgraded — its revision must be unchanged
        let dep2RevisionAfter = getRevision(dep2PkgName)
        check dep2RevisionBefore == dep2RevisionAfter

  test "can upgrade: detects incompatible upgrade with locked deps":
    # When the upgraded package's new version has requirements incompatible
    # with the locked dependencies, the upgrade should fail with a clear error.
    cleanUp()
    withPkgListFile:
      initNewNimblePackage(mainPkgOriginRepoPath, mainPkgRepoPath,
                           @[dep1PkgName, dep2PkgName])
      initNewNimblePackage(dep1PkgOriginRepoPath, dep1PkgRepoPath)
      initNewNimblePackage(dep2PkgOriginRepoPath, dep2PkgRepoPath)

      cd mainPkgRepoPath:
        check execNimbleYes("lock").exitCode == QuitSuccess

      # Bump dep1 to require dep2 >= 0.9.0 (locked dep2 is 0.1.0, incompatible)
      cd dep1PkgOriginRepoPath:
        let nimbleFile = dep1PkgName & ".nimble"
        writeFile(nimbleFile, """
version       = "0.2.0"
author        = "Ivan Bobev"
description   = "A new awesome nimble package"
license       = "MIT"
requires "nim >= 1.5.1"
requires "dep2 >= 0.9.0"
""")
        addFiles(nimbleFile)
        commit("Bump to 0.2.0 with incompatible dep2 requirement")

      cd mainPkgRepoPath:
        let res = execNimbleYes("upgrade", dep1PkgName & "@#HEAD")
        check res.exitCode != QuitSuccess
        check "incompatible" in res.output.toLowerAscii()

  test "can lock with --developFile argument":
    cleanUp()
    withPkgListFile:
      initNewNimblePackage(mainPkgOriginRepoPath,  mainPkgRepoPath,
                           @[dep1PkgName])
      initNewNimblePackage(dep1PkgOriginRepoPath, dep1PkgRepoPath)
      cd mainPkgRepoPath:
        writeDevelopFile(developFileName, @[], @[dep1PkgRepoPath])
        moveFile("nimble.develop", "other-name.develop")

        let exitCode = execNimbleYes("lock", "--developFile=" & "other-name.develop").exitCode
        check exitCode == QuitSuccess

  test "Forge alias is generated inside lockfile":
    cleanup()
    withPkgListFile:
      cd "forgealias001":
        removeFile defaultLockFileName

        let (_, exitCode) = execNimbleYes("lock")
        check exitCode == QuitSuccess

        # Check the dependency appears in the lock file, and its expanded
        check defaultLockFileName.fileExists
        let json = defaultLockFileName.readFile.parseJson
        check json{$lfjkPackages, "librng", "url"}.str == "https://github.com/xTrayambak/librng"

  test "nim version from requires is used in lock file":
    # Test that when a package requires a specific nim version (e.g., nim == 2.0.8),
    # the lock file correctly contains that nim version, not the system nim.
    # This tests the fix for nim requirements being filtered during SAT nim selection.
    # Uses langserver as it has many dependencies and moving pieces.
    let langserverDir = tempDir / "nimlangserver"

    # Clean up any previous test
    if dirExists(langserverDir):
      removeDir(langserverDir)
    createDir(tempDir)

    # Clone langserver
    let (_, cloneExitCode) =
        doCmdEx(&"git clone --depth 1 https://github.com/nim-lang/langserver.git {langserverDir}")
    check cloneExitCode == QuitSuccess

    cd langserverDir:
      var options = initOptions()
      let nimbleInfo = extractRequiresInfo("nimlangserver.nimble", options)
      var activeFeatures = initTable[PkgTuple, seq[string]]()
      let requires = nimbleInfo.getRequires(activeFeatures)
      let nimReq = requires.filterIt(it.name == "nim")
      check nimReq.len > 0
      # Read the expectation out of langserver's own nimble file so it follows
      # whatever they declare upstream.
      let nimRequirement = nimReq[0].ver

      # Remove existing lock file to force regeneration
      removeFile defaultLockFileName
      let (_, lockExitCode) = execNimbleYes("lock")
      check lockExitCode == QuitSuccess

      check defaultLockFileName.fileExists
      let lockJson = defaultLockFileName.readFile.parseJson
      let nimVersion = lockJson{$lfjkPackages, "nim", "version"}.getStr
      check newVersion(nimVersion).withinRange(nimRequirement)

  test "lock file content is preserved when running nimble lock on existing lock file":
    # Test that running `nimble lock` on an existing lock file preserves:
    # 1. The dependencies arrays (not emptied)
    # 2. The package ordering (nim not moved to first line)
    # This tests fixes for issues: "Missing deps in lock file" and "Nim dependency moved to first line"
    let langserverDir = tempDir / "nimlangserver_preserve_test"

    # Clean up any previous test
    if dirExists(langserverDir):
      removeDir(langserverDir)
    createDir(tempDir)

    # Clone langserver which has an existing lock file
    let (_, cloneExitCode) =
        doCmdEx(&"git clone --depth 1 https://github.com/nim-lang/langserver.git {langserverDir}")
    check cloneExitCode == QuitSuccess

    cd langserverDir:
      check defaultLockFileName.fileExists
      let originalLockJson = defaultLockFileName.readFile.parseJson

      # 1. Find a package with dependencies to verify they're preserved
      var pkgWithDeps = ""
      var expectedDeps: seq[string] = @[]
      for pkgName, pkgData in originalLockJson{$lfjkPackages}.pairs:
        if pkgName == "nim":
          continue  # Skip nim as it typically has no dependencies
        let deps = pkgData{"dependencies"}
        if deps != nil and deps.kind == JArray and deps.len > 0:
          pkgWithDeps = pkgName
          for dep in deps:
            expectedDeps.add(dep.getStr)
          break
      check pkgWithDeps != ""
      check expectedDeps.len > 0

      # 2. Get original package order and nim's position
      var originalOrder: seq[string] = @[]
      for pkgName, _ in originalLockJson{$lfjkPackages}.pairs:
        originalOrder.add(pkgName)
      let originalNimIndex = originalOrder.find("nim")
      check originalNimIndex >= 0  # nim should be in the lock file

      # Run nimble lock
      let (_, lockExitCode) = execNimbleYes("lock")
      check lockExitCode == QuitSuccess

      let newLockJson = defaultLockFileName.readFile.parseJson

      # Verify 1: dependencies are preserved
      let newDeps = newLockJson{$lfjkPackages, pkgWithDeps, "dependencies"}
      check newDeps != nil
      check newDeps.kind == JArray
      check newDeps.len == expectedDeps.len
      for dep in expectedDeps:
        check newDeps.elems.anyIt(it.getStr == dep)

      # Verify 2: nim position is preserved (not moved to first)
      var newOrder: seq[string] = @[]
      for pkgName, _ in newLockJson{$lfjkPackages}.pairs:
        newOrder.add(pkgName)
      let newNimIndex = newOrder.find("nim")
      check newNimIndex >= 0  # nim should still be in the lock file
      if originalNimIndex > 0:
        check newNimIndex > 0  # nim should not be moved to first position

  test "installs correct vcsRevision from lock file":
    # Test that when installing from a lock file, the exact vcsRevision
    # specified in the lock file is installed, not just a matching version.
    let testDir = tempDir / "vcsrevision_test"

    # Clean up any previous test
    if dirExists(testDir):
      removeDir(testDir)
    createDir(testDir)

    cd testDir:
      # Create a minimal project with a lock file that specifies exact vcsRevisions
      writeFile("vcsrevision_test.nimble", """
version       = "0.1.0"
author        = "Test"
description   = "Test vcsRevision from lock file"
license       = "MIT"
requires "nim >= 2.0.0"
requires "checksums >= 0.1.0"
""")

      # Create a lock file with specific vcsRevision
      # Using checksums package which is small and has tags
      # The vcsRevision is the actual commit for v0.1.0 tag
      let lockContent = """{
  "version": 2,
  "packages": {
    "checksums": {
      "version": "0.1.0",
      "vcsRevision": "7ff0b762332d2591bbeb65df9bb86d52ea44ec01",
      "url": "https://github.com/nim-lang/checksums",
      "downloadMethod": "git",
      "dependencies": [],
      "checksums": {
        "sha1": "7ff0b762332d2591bbeb65df9bb86d52ea44ec01"
      }
    }
  },
  "tasks": {}
}"""
      writeFile(defaultLockFileName, lockContent)

      # Remove any existing checksums package to force fresh install
      let pkgsDir = installDir / "pkgs2"
      for kind, path in walkDir(pkgsDir):
        if kind == pcDir and path.extractFilename.startsWith("checksums-"):
          removeDir(path)

      # Run nimble setup which will install from lock file
      let (_, exitCode) = execNimbleYes("setup")
      check exitCode == QuitSuccess

      # Find the installed checksums package
      var installedDir = ""
      for kind, path in walkDir(pkgsDir):
        if kind == pcDir and path.extractFilename.startsWith("checksums-"):
          installedDir = path
          break

      check installedDir != ""

      # Read the nimblemeta.json to verify the correct vcsRevision was installed
      let metaFile = installedDir / "nimblemeta.json"
      check fileExists(metaFile)
      let metaJson = parseFile(metaFile)
      let installedVcsRevision = metaJson{"metaData", "vcsRevision"}.getStr

      # Verify the vcsRevision matches what was in the lock file
      check installedVcsRevision == "7ff0b762332d2591bbeb65df9bb86d52ea44ec01"

    # Cleanup
    removeDir(testDir)

  test "nimble.paths contains only one version per package":
    # This test verifies that when using a lock file, nimble.paths doesn't contain
    # multiple versions of the same package. This was a bug where satResult.pkgs
    # wasn't cleared before processing the lock file, causing old versions to remain.
    #
    # The bug scenario:
    # 1. Project requires "checksums >= 0.1.0"
    # 2. Lock file specifies checksums 0.1.0
    # 3. SAT solver runs and might pick 0.2.0 (latest satisfying version)
    # 4. Lock file processing should clear SAT result and use 0.1.0 only
    # 5. Without the fix, both 0.1.0 and 0.2.0 could appear in nimble.paths

    let testDir = tempDir / "single_version_paths_test"

    # Clean up any previous test
    if dirExists(testDir):
      removeDir(testDir)
    createDir(testDir)

    cd testDir:
      # Create a minimal project
      writeFile("single_version_test.nimble", """
version       = "0.1.0"
author        = "Test"
description   = "Test single version in paths"
license       = "MIT"
requires "nim >= 2.0.0"
requires "checksums >= 0.1.0"
""")

      # Create a lock file specifying an OLDER version (0.1.0)
      # The SAT solver would normally pick the latest (0.2.x) but lock file pins to 0.1.0
      let lockContent = """{
  "version": 2,
  "packages": {
    "checksums": {
      "version": "0.1.0",
      "vcsRevision": "7ff0b762332d2591bbeb65df9bb86d52ea44ec01",
      "url": "https://github.com/nim-lang/checksums",
      "downloadMethod": "git",
      "dependencies": [],
      "checksums": {
        "sha1": "7ff0b762332d2591bbeb65df9bb86d52ea44ec01"
      }
    }
  },
  "tasks": {}
}"""
      writeFile(defaultLockFileName, lockContent)

      let pkgsDir = installDir / "pkgs2"

      # Remove any existing checksums packages first
      for kind, path in walkDir(pkgsDir):
        if kind == pcDir and path.extractFilename.startsWith("checksums-"):
          removeDir(path)

      # First, install the LATEST version without using lock file
      # This simulates having a newer version installed
      removeFile(defaultLockFileName)  # Temporarily remove lock file
      let (_, buildExitCode) = execNimbleYes("setup")
      check buildExitCode == QuitSuccess

      # Check what version was installed (should be latest, like 0.2.x)
      var installedVersionWithoutLock = ""
      for kind, path in walkDir(pkgsDir):
        if kind == pcDir and path.extractFilename.startsWith("checksums-"):
          let afterChecksums = path.extractFilename[10 .. ^1]  # skip "checksums-"
          let dashPos = afterChecksums.find("-")
          if dashPos > 0:
            installedVersionWithoutLock = afterChecksums[0 ..< dashPos]
            break

      # Now restore the lock file and run setup again
      # This is where the bug manifests - both versions could appear
      writeFile(defaultLockFileName, lockContent)
      let (_, setupExitCode) = execNimbleYes("setup")
      check setupExitCode == QuitSuccess

      # Read nimble.paths and check for duplicate package versions
      let pathsFile = "nimble.paths"
      check fileExists(pathsFile)
      let pathsContent = readFile(pathsFile)

      # Extract version numbers from checksums paths
      # A package may have multiple paths (root and src), but all should be same version
      var checksumsVersions: seq[string] = @[]
      for line in pathsContent.splitLines():
        if "checksums-" in line and line.startsWith("--path:"):
          # Extract version from path like "checksums-0.1.0-hash"
          let pathStart = line.find("checksums-")
          if pathStart >= 0:
            let afterChecksums = line[pathStart + 10 .. ^1]  # skip "checksums-"
            let dashPos = afterChecksums.find("-")
            if dashPos > 0:
              let version = afterChecksums[0 ..< dashPos]
              if version notin checksumsVersions:
                checksumsVersions.add(version)

      # There should be exactly one VERSION of checksums (though possibly multiple paths)
      # The bug would cause both 0.1.0 and 0.2.x to appear
      check checksumsVersions.len == 1

      # And it should be the version from the lock file (0.1.0), not the latest
      check checksumsVersions[0] == "0.1.0"

    # Cleanup
    removeDir(testDir)

  test "package checksum ignores an unrelated parent repository":
    # A package directory can sit inside a git repository that does not track
    # it - a package cache under a `$HOME` kept as a dotfiles repo, a vendored
    # copy dropped into a checkout. There `git ls-files` succeeds and prints
    # nothing, which is not the same as "this package has no files": the empty
    # listing used to be hashed as the empty string, so every such package got
    # the checksum da39a3ee... and lock files stopped being reproducible
    # between machines.
    let testDir = getTempDir() / "nimble_test_1840"
    removeDir(testDir)
    defer: removeDir(testDir)

    proc writePackage(dir: string) =
      createDir(dir / "src")
      writeFile(dir / "pkg.nimble", "version = \"0.1.0\"\n")
      writeFile(dir / "src" / "pkg.nim", "const answer* = 42\n")

    # The very same content, once nested in a foreign repository and once not.
    let nestedInRepo = testDir / "foreign" / "nested" / "pkg"
    createDir(testDir / "foreign")
    cd testDir / "foreign":
      discard tryDoCmdEx("git init")
    writePackage(nestedInRepo)

    let standalone = testDir / "standalone" / "pkg"
    writePackage(standalone)

    let nestedChecksum = calculateDirSha1Checksum(nestedInRepo)

    # sha1 of no input at all - what hashing the empty listing produced.
    check $nestedChecksum != "da39a3ee5e6b4b0d3255bfef95601890afd80709"
    check nestedChecksum == calculateDirSha1Checksum(standalone)

  test "building with a lock file does not re-download commit-pinned deps":
    # Packages that had a special version (e.g. a commit) would always get redownloaded
    # since the cache compared the version (e.g. 0.12.0) against the special version (e.g. #12345abcd)
    cleanUp()
    
    withPkgListFile:
      initNewNimblePackage(dep1PkgOriginRepoPath, dep1PkgRepoPath)
      var dep1Rev: string
      cd dep1PkgOriginRepoPath:
        dep1Rev = getRepoRevision()
        
      cdNewDir mainPkgOriginRepoPath:
        initRepo()
        writeFile(mainPkgNimbleFileName, &"""
version       = "0.1.0"
author        = "Ivan Bobev"
description   = "A new awesome nimble package"
license       = "MIT"
srcDir        = "src"
bin           = @["main"]
requires "nim >= 2.0.0"
requires "{dep1PkgName}#{dep1Rev}"
""")
        createDir("src")
        writeFile("src" / "main.nim", "echo \"hello\"\n")
        addFiles(mainPkgNimbleFileName, "src" / "main.nim")
        commit("Initial commit")

      clone(mainPkgOriginRepoPath, mainPkgRepoPath)
      
      cd mainPkgRepoPath:
        # `nimble lock` writes nimble.lock with dep1 pinned to `#<rev>` and its
        # setup phase installs dep1 into pkgs2 under its declared version.
        let (_, lockExitCode) = execNimbleYes("lock")
        check lockExitCode == QuitSuccess
        check fileExists(defaultLockFileName)
        let lockJson = defaultLockFileName.readFile.parseJson
        check lockJson{$lfjkPackages}{dep1PkgName}{$lfjkVersion}.str ==
          "#" & dep1Rev
        check packageDirExists(pkgsDir, dep1PkgName & "-0.1.0-")
        
        # A build with the warm cache must reuse the installed dep instead of
        # re-downloading it.
        let (output, exitCode) = execNimbleYes("build")
        check exitCode == QuitSuccess
        check not output.contains(&"Downloading {dep1PkgOriginRepoPath}")
