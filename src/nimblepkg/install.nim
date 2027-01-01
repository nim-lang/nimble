## Package install pipeline: downloading (via download.nim), copying into
## pkgcache/pkgs2, before/after hooks, bin symlinks and reverse-dep bookkeeping.

import std/[sequtils, sets, options, os, strutils, tables, strformat]
import chronos
import nimblesolver, packageinfotypes, options, version, declarativeparser, packageinfo, common,
  cli, tools, nimscriptexecutor, packagemetadatafile,
  displaymessages, reversedeps, developfile, urls, download, sha1hashes,
  versiondiscovery, nimresolution, build, checksums

type PkgDownloadEntry = object
  name: string 
  ver: Version 
  pv: PkgTuple 
  vcsRevision: Sha1Hash 
  lockFileDep: Option[LockFileDep]
  isRoot: bool 
  dlInfo: Option[PackageDownloadInfo] # resolved after collectDownloadEntries, before download
  download: Future[void] # set during downloadPkgs; nil if cached or skipped

proc getPkgInfoFromSolved*(satResult: SATResult, solvedPkg: SolvedPackage, options: Options): PackageInfo =
  for pkg in satResult.pkgs.toSeq:
    if nameMatches(pkg, solvedPkg.pkgName, options):
      return pkg
  for pkg in satResult.pkgList.toSeq:
    #For the pkg list we need to check the version as there may be multiple versions of the same package
    if nameMatches(pkg, solvedPkg.pkgName, options) and pkg.basicInfo.version == solvedPkg.version:
      return pkg
  if solvedPkg.pkgName.isNim:
    result = initPackageInfo()
    result.basicInfo.name = solvedPkg.pkgName
    result.basicInfo.version = solvedPkg.version
    return
  writeStackTrace()
  raise newNimbleError[NimbleError]("Package not found in solution: " & $solvedPkg.pkgName & " " & $solvedPkg.version)

proc isInDevelopMode*(pkgInfo: PackageInfo, options: Options): bool =
  if pkgInfo.developFileExists or
    (not pkgInfo.myPath.startsWith(options.getPkgsDir) and pkgInfo.basicInfo.name != options.satResult.rootPackage.basicInfo.name):
    return true
  return false

proc displaySatisfiedMsg*(solvedPkgs: seq[SolvedPackage], pkgToInstall: seq[(string, Version)], options: Options) =
  if options.verbosity == LowPriority:
    for pkg in solvedPkgs:
      if pkg.pkgName notin pkgToInstall.mapIt(it[0]):
        for req in pkg.requirements:
          displayInfo(pkgDepsAlreadySatisfiedMsg(req), MediumPriority)

proc displayDevelopDepsMsg*(satResult: SATResult, options: Options) =
  ## Surface develop-linked dependencies so users can confirm the link is active
  for pkg in satResult.pkgs:
    if pkg.basicInfo.name.isNim: continue
    if pkg.basicInfo.name == satResult.rootPackage.basicInfo.name: continue
    if pkg.isInDevelopMode(options):
      let srcDir = pkg.myPath.parentDir
      displayInfo(&"{pkg.basicInfo.name} [develop: {srcDir}]", HighPriority)

proc activateSolvedPkgFeatures*(satResult: SATResult, options: Options) =
  for pkg in satResult.pkgs:
    for pkgTuple, activeFeatures in pkg.activeFeatures:
      let pkgWithFeature = satResult.getPkgInfoFromSolution(pkgTuple, options)
      appendGloballyActiveFeatures(pkgWithFeature.basicInfo.name, activeFeatures)

proc addReverseDeps*(satResult: SATResult, options: Options) =
  for solvedPkg in satResult.solvedPkgs:
    if solvedPkg.pkgName.isNim or solvedPkg.pkgName.isFileURL: continue #Dont add fileUrl to reverse deps.
    var reverseDepPkg = satResult.getPkgInfoFromSolved(solvedPkg, options)
    # Check if THIS package (the one that depends on others) is a development package
    if reverseDepPkg.isInDevelopMode(options):
      reverseDepPkg.source = psDevelop

    for dep in solvedPkg.deps:
      if dep.pkgName.isNim: continue
      try:
        if dep.pkgName.isFileURL:
          continue
        let depPkg = satResult.getPkgInfoFromSolved(dep, options)
        addRevDep(options.nimbleData, depPkg.basicInfo, reverseDepPkg)
      except CatchableError:
        # Skip packages that can't be found (e.g., installed during hook execution)
        # This can happen when packages are installed recursively during hooks
        displayInfo("Skipping reverse dependency for package not found in solution: " & $dep, MediumPriority)

proc executeHook(nimBin: Option[string], dir: string, options: var Options, action: ActionType, before: bool) =
  let nimbleFile = findNimbleFile(dir, false, options).splitFile.name
  let hook = VisitedHook(pkgName: nimbleFile, action: action, before: before)
  if hook in options.visitedHooks:
    return
  options.visitedHooks.add(hook)

  cd dir: # Make sure `execHook` executes the correct .nimble file.
    if not execHook(nimBin, options, action, before):
      if before:
        raise nimbleError("Pre-hook prevented further execution.")
      else:
        raise nimbleError("Post-hook prevented further execution.")

proc packageExists(nimBin: Option[string], pkgInfo: PackageInfo, options: Options):
    Option[PackageInfo] =
  ## Checks whether a package `pkgInfo` already exists in the Nimble cache. If a
  ## package already exists returns the `PackageInfo` of the package in the
  ## cache otherwise returns `none`. Raises a `NimbleError` in the case the
  ## package exists in the cache but it is not valid.
  ##
  ## Also checks for packages with the same name and checksum but different version
  ## to avoid storing the same content multiple times with different version labels.
  let pkgDestDir = pkgInfo.getPkgDest(options)
  if fileExists(pkgDestDir / packageMetaDataFileName):
    var oldPkgInfo = initPackageInfo()
    try:
      oldPkgInfo = pkgDestDir.getPkgInfo(options, nimBin = nimBin)
    except CatchableError as error:
      raise nimbleError(&"The package inside \"{pkgDestDir}\" is invalid.",
                        details = error)
    fillMetaData(oldPkgInfo, pkgDestDir, true, options)
    return some(oldPkgInfo)

  # Check if a package with the same name and checksum exists with a different version.
  # This prevents storing the same content multiple times with different version labels.
  if pkgInfo.basicInfo.checksum != notSetSha1Hash:
    let pkgsDir = options.getPkgsDir()
    let pkgNamePrefix = pkgInfo.basicInfo.name & "-"
    let checksumSuffix = "-" & $pkgInfo.basicInfo.checksum
    for kind, path in walkDir(pkgsDir):
      if kind == pcDir:
        let dirName = path.extractFilename
        # Check if this is the same package (name matches) with same checksum
        if dirName.startsWith(pkgNamePrefix) and dirName.endsWith(checksumSuffix):
          if fileExists(path / packageMetaDataFileName):
            var oldPkgInfo = initPackageInfo()
            try:
              oldPkgInfo = path.getPkgInfo(options, nimBin = nimBin)
            except CatchableError:
              continue  # Skip invalid packages
            fillMetaData(oldPkgInfo, path, true, options)
            return some(oldPkgInfo)

  return none[PackageInfo]()


proc copyInstallFiles(srcDir, destDir: string, pkgInfo: PackageInfo,
                      options: Options): HashSet[string] =
  ## Copies selected files from srcDir to destDir during installation.
  ## Skips dot directories (like .git) and tests unless explicitly in installDirs.
  var copied: HashSet[string]
  iterInstallFiles(srcDir, pkgInfo, options,
    proc (file: string) =
      let relPath = file.relativePath(srcDir).replace('\\', '/')
      for part in relPath.split('/'):
        if part.len > 0 and part[0] == '.':
          if part notin pkgInfo.installDirs:
            return
        if part == "tests":
          if part notin pkgInfo.installDirs:
            return
      createDir(changeRoot(srcDir, destDir, file.splitFile.dir))
      let dest = changeRoot(srcDir, destDir, file)
      copied.incl copyFileD(file, dest)
  )
  copied


proc installFromDirDownloadInfo(nimBin: Option[string], downloadDir: string,
    url: string, pv: PkgTuple, options: var Options,
    relinkExistingBinaries = false): PackageInfo {.instrument.} =
  ## Installs a package from a download directory (pkgcache).
  ## flow: pkgcache -> buildtemp (build) -> pkgs2 (install minimum)

  let dir = downloadDir
  var pkgInfo = getPkgInfo(dir, options, nimBin = nimBin)
  var depsOptions = options
  depsOptions.depsOnly = false

  # Handle version mismatch between git tag/lock file and .nimble file.
  # Tag version takes precedence - if the nimble file has a different version,
  # it's simply stale/wrong. Override it with the tag version.
  if pv.ver.kind == verEq and pkgInfo.basicInfo.version != pv.ver.ver:
    pkgInfo.basicInfo.version = pv.ver.ver

  display("Installing", "$1@$2" %
    [pkgInfo.basicInfo.name, $pkgInfo.basicInfo.version],
    priority = MediumPriority)

  let oldPkg = packageExists(nimBin, pkgInfo, options)
  if oldPkg.isSome:
    # Merge the new package special versions into the cached package.
    displayWarning(pkgAlreadyExistsInTheCacheMsg(pkgInfo), MediumPriority)
    var oldPkg = oldPkg.get
    # Add the requested version to specialVersions so this package can satisfy
    # requirements for that version (important when same content has multiple version tags)
    oldPkg.metaData.specialVersions.incl pkgInfo.basicInfo.version
    oldPkg.metaData.specialVersions.incl pkgInfo.metaData.specialVersions
    saveMetaData(oldPkg.metaData, oldPkg.getNimbleFileDir, changeRoots = false)
    if relinkExistingBinaries:
      createBinSymlink(oldPkg, options)
    return oldPkg

  let pkgDestDir = pkgInfo.getPkgDest(options)

  # Fill package Meta data
  pkgInfo.metaData.url = url
  pkgInfo.source = psLocal  # Not psDevelop — this is being installed, not developed

  # Don't copy artifacts if project local deps mode and "installing" the top level package.
  if not (options.localdeps and options.isInstallingTopLevel(dir)):
    var filesInstalled: HashSet[string]
    let hasBinaries = pkgInfo.bin.len > 0 and not pkgInfo.basicInfo.name.isNim
    let hasPreInstallHook = pkgInfo.hasBeforeInstallHook and not pkgInfo.basicInfo.name.isNim

    # Install pipeline: workDir → before-install hook → build → copy to pkgDestDir → after-install hook
    # Optimization: skip buildtemp when we know it's safe (no binaries, no before-install hook, no submodules)
    let hasSubmodules = not options.ignoreSubmodules and fileExists(downloadDir / ".gitmodules")
    let canSkipBuildTemp = not hasBinaries and not hasPreInstallHook and not hasSubmodules

    var workDir, buildTempDir: string
    var workPkgInfo: PackageInfo

    if canSkipBuildTemp:
      # Optimized path: work directly from pkgcache
      workDir = downloadDir
      workPkgInfo = pkgInfo
    else:
      display("Info:", "Using buildtemp for " & pkgInfo.basicInfo.name &
              " (binaries: " & $hasBinaries & ", before-install hook: " & $hasPreInstallHook &
              ", submodules: " & $hasSubmodules & ")",
              priority = LowPriority)
      buildTempDir = options.getPkgBuildTempDir(
        pkgInfo.basicInfo.name,
        pkgInfo.basicInfo.version.toDirectoryName,
        $pkgInfo.basicInfo.checksum
      )

    # The try starts right after the buildtemp directory is created, so the
    # finally below cleans it up even when the copy, the before-install hook
    # or the build fails: nothing else removes a per-process buildtemp
    # directory (on master the next install reused the same name and cleaned
    # up the leftover).
    try:
      if not canSkipBuildTemp:
        # Copy ALL files and directories from pkgcache to temp build dir
        let buildTempBase = options.getBuildTempDir()
        let nimbleDirBase = options.getNimbleDir()
        let buildTempIsInsideDownload = buildTempBase.len > 0 and
                                         buildTempBase.startsWith(downloadDir & "/")
        let nimbleDirIsInsideDownload = nimbleDirBase.len > 0 and
                                         nimbleDirBase.startsWith(downloadDir & "/")

        # Use yieldFilter to also yield directories (important for empty dirs like .git/refs/)
        # and symlinks. Issue #1730: symlinked files (a shared source module a binary
        # imports, a shared binary.nim.cfg, ...) were skipped here, so the build in
        # buildtemp failed even though `nimble build` (which builds in place) worked.
        for path in walkDirRec(downloadDir,
                               yieldFilter = {pcFile, pcDir, pcLinkToFile, pcLinkToDir}):
          if buildTempIsInsideDownload and path.startsWith(buildTempBase):
            continue
          if nimbleDirIsInsideDownload and path.startsWith(nimbleDirBase):
            continue
          let relPath = path.substr(downloadDir.len)
          if (DirSep & "nimbledeps" & DirSep) in relPath or
             relPath.endsWith(DirSep & "nimbledeps"):
            continue

          if (DirSep & "tests" & DirSep) in relPath or
             (DirSep & "testdata" & DirSep) in relPath:
            continue

          let destPath = changeRoot(downloadDir, buildTempDir, path)
          if path.symlinkExists:
            # Recreate the symlink so the build can resolve it (e.g. a shared
            # source module or binary.nim.cfg). Fall back to copying the
            # dereferenced content when the symlink can't be recreated (e.g.
            # unprivileged Windows).
            createDir(destPath.splitFile.dir)
            try:
              createSymlink(expandSymlink(path), destPath)
            except OSError:
              if path.fileExists:
                discard copyFileD(path, destPath)
          elif path.dirExists:
            createDir(destPath)
          else:
            createDir(destPath.splitFile.dir)
            discard copyFileD(path, destPath)

        workPkgInfo = getPkgInfo(buildTempDir, options, nimBin = nimBin)
        if pv.ver.kind == verEq and workPkgInfo.basicInfo.version != pv.ver.ver:
          workPkgInfo.basicInfo.version = pv.ver.ver
        workDir = buildTempDir

        # Populate submodules in buildtemp
        if hasSubmodules:
          updateSubmodules(workDir)

        # Run before-install hook (in buildtemp, before build)
        executeHook(nimBin, workDir, options, actionInstall, before = true)

        # Build binaries (only if there are any)
        if hasBinaries:
          let paths = getPathsAllPkgs(options, nimBin)
          let flags = if options.action.typ in {actionInstall, actionPath, actionUninstall, actionDevelop}:
                        options.action.passNimFlags
                      else:
                        @[]
          buildFromDir(workPkgInfo, paths, "-d:release" & flags, options, nimBin)

      createDir(pkgDestDir)
      # For global installs, flatten srcDir so --nimblePath scanning finds modules
      # at the package root (e.g. pkgs2/intops-xxx/intops.nim instead of .../src/intops.nim).
      # For local installs (nimbledeps), keep srcDir structure because --path entries
      # use getRealDir() which points to the srcDir subdirectory.
      let isLocalInstall = dirExists(nimbledeps) or fileExists(developFileName)
      let installSrcDir = if isLocalInstall: workPkgInfo.getNimbleFileDir()
                          else: workPkgInfo.getRealDir()
      filesInstalled.incl copyInstallFiles(installSrcDir, pkgDestDir, workPkgInfo, options)

      # When srcDir is flattened (global install), installDirs at the package root
      # won't be found by copyInstallFiles (which starts from srcDir). Copy them separately.
      if not isLocalInstall and workPkgInfo.srcDir.len > 0:
        let realDir = workPkgInfo.getRealDir()
        for dir in workPkgInfo.installDirs:
          let srcDirPath = workDir / dir
          if dirExists(srcDirPath) and not dirExists(realDir / dir):
            let destDirPath = pkgDestDir / dir
            createDir(destDirPath)
            for path in walkDirRec(srcDirPath):
              let relPath = path.relativePath(srcDirPath)
              let dest = destDirPath / relPath
              createDir(dest.splitFile.dir)
              filesInstalled.incl copyFileD(path, dest)

      # Copy the .nimble file
      let nimbleFileDest = changeRoot(workPkgInfo.myPath.splitFile.dir, pkgDestDir, workPkgInfo.myPath)
      filesInstalled.incl copyFileD(workPkgInfo.myPath, nimbleFileDest)

      # Copy built binaries (only if there are any)
      if hasBinaries:
        for bin, src in workPkgInfo.bin:
          let binDest = if dirExists(pkgDestDir / bin): bin & ".out" else: bin
          let srcBin = workPkgInfo.getOutputDir(bin)
          if fileExists(srcBin):
            createDir((pkgDestDir / binDest).parentDir())
            filesInstalled.incl copyFileD(srcBin, pkgDestDir / binDest)

      pkgInfo.myPath = nimbleFileDest
      pkgInfo.metaData.files = filesInstalled.toSeq
      pkgInfo.metaData.tagsFetched = none(bool)  # About the download's clone.
      if pv.ver.kind == verSpecial:
        pkgInfo.metadata.specialVersions.incl pv.ver.spe

      saveMetaData(pkgInfo.metaData, pkgDestDir)

      # Run after-install hook
      executeHook(nimBin, pkgDestDir, options, actionInstall, before = false)

      # Create bin symlinks (only if there are binaries)
      if hasBinaries:
        createBinSymlink(pkgInfo, options)

    finally:
      # Cleanup buildtemp if used. This used to start only after the build,
      # which left the per-process buildtemp dir behind on a failed copy,
      # hook or build (see the comment above the try).
      if not canSkipBuildTemp and dirExists(buildTempDir):
        removeDir(buildTempDir)

  else:
    display("Warning:", "Skipped copy in project local deps mode", Warning)

  pkgInfo.source = psInstalled
  displaySuccess(pkgInstalledMsg(pkgInfo.basicInfo.name), MediumPriority)
  pkgInfo

proc isRoot(pkgInfo: PackageInfo, satResult: SATResult): bool =
  pkgInfo.basicInfo.name == satResult.rootPackage.basicInfo.name and pkgInfo.basicInfo.version == satResult.rootPackage.basicInfo.version


proc getVersionRangeFoPkgToInstall(satResult: SATResult, name: string, ver: Version): VersionRange =
  if satResult.rootPackage.basicInfo.name == name and satResult.rootPackage.basicInfo.version == ver:
    #It could be the case that we are installing a special version of a root package
    if name == satResult.rootPackage.basicInfo.name and ver == satResult.rootPackage.basicInfo.version:
      let specialVersion = satResult.rootPackage.getNimbleFileDir().lastPathPart().split("_")[^1]
      if "#" in specialVersion:
        return parseVersionRange(specialVersion)
  return ver.toVersionRange()

proc collectDownloadEntries(satResult: SATResult, pkgsToInstall: seq[(string, Version)],
                            rootName: string, installedPkgs: HashSet[PackageInfo],
                            options: Options): seq[PkgDownloadEntry] =
  for (name, ver) in pkgsToInstall:
    let verRange = satResult.getVersionRangeFoPkgToInstall(name, ver)
    let lockFileDep =
      if name in satResult.lockFileDeps: some(satResult.lockFileDeps[name])
      else: none(LockFileDep)
    let vcsRevision =
      if lockFileDep.isSome: lockFileDep.get.vcsRevision
      else: notSetSha1Hash
    var pv = (name: name, ver: verRange)
    let isRootPkg = pv.name == rootName and
      (rootName notin installedPkgs.mapIt(it.basicInfo.name) or satResult.rootPackage.hasLockFile(options))
    if not isRootPkg and pv.name in options.satResult.normalizedRequirements:
      pv.name = options.satResult.normalizedRequirements[pv.name]
    result.add(PkgDownloadEntry(name: name, ver: ver, pv: pv,
                vcsRevision: vcsRevision, lockFileDep: lockFileDep,
                isRoot: isRootPkg))

proc resolveDownloadInfo(entries: var seq[PkgDownloadEntry], options: Options) =
  for i in 0 ..< entries.len:
    if entries[i].isRoot:
      continue
    var pv = entries[i].pv
    var dlInfo: PackageDownloadInfo
    if entries[i].lockFileDep.isSome and
       entries[i].lockFileDep.get.url.len > 0:
      dlInfo = getLockFileDownloadInfo(
        pv, entries[i].lockFileDep.get, options)
      entries[i].pv = dlInfo.pv
      entries[i].dlInfo = some(dlInfo)
      continue
    try:
      dlInfo = getPackageDownloadInfo(pv, options, doPrompt = true, vcsRevision = entries[i].vcsRevision)
    except CatchableError as e:
      let url = getUrlFromPkgName(pv.name, options.satResult.pkgVersionTable, options)
      if url != "":
        pv.name = url
        entries[i].pv = pv
        dlInfo = getPackageDownloadInfo(pv, options, doPrompt = true, vcsRevision = entries[i].vcsRevision)
      else:
        raise e
    entries[i].dlInfo = some(dlInfo)

proc doDownload(dlInfo: PackageDownloadInfo, options: Options, nimBin: Option[string]): Future[void] {.async.} =
  discard await downloadFromDownloadInfoAsync(dlInfo, options, nimBin)

proc downloadPkgs(entries: var seq[PkgDownloadEntry], options: Options, nimBin: Option[string]) =
  # Deduplicate by downloadDir so packages sharing a repo (different subdirs) only clone once
  var started: Table[string, Future[void]]

  for i in 0 ..< entries.len:
    if entries[i].isRoot or entries[i].pv.name.isFileURL:
      continue
    let dlInfo = entries[i].dlInfo.get
    if dirExists(dlInfo.downloadDir) and pkgDirHasNimble(dlInfo.downloadDir, options):
      # Validate cached version matches expected version (issue #1692)
      if not isCacheVersionValid(dlInfo.downloadDir, entries[i].pv.ver, options):
        displayWarning(&"Cached version doesn't match expected {entries[i].pv.ver} for {entries[i].name}, re-downloading", HighPriority)
        removeDir(dlInfo.downloadDir)
      elif not isDownloadOf(dlInfo.downloadDir / dlInfo.subdir, dlInfo.downloadDir,
                            dlInfo.url, options):
        displayWarning(&"Cached download of {entries[i].name} isn't from {dlInfo.url}, re-downloading", HighPriority)
        removeDir(dlInfo.downloadDir)
      else:
        continue
    if dirExists(dlInfo.downloadDir) and not pkgDirHasNimble(dlInfo.downloadDir, options):
      displayWarning(&"Cache directory is corrupted (no .nimble file found): {dlInfo.downloadDir}", HighPriority)
      displayWarning("Removing corrupted cache and re-downloading...", HighPriority)
      try:
        removeDir(dlInfo.downloadDir)
      except CatchableError as e:
        displayWarning(&"Failed to remove corrupted cache: {e.msg}", HighPriority)

    if dlInfo.downloadDir in started:
      entries[i].download = started[dlInfo.downloadDir]
    else:
      var dlOptions = options
      dlOptions.ignoreSubmodules = true
      dlOptions.enableTarballs = false
      entries[i].download = doDownload(dlInfo, dlOptions, nimBin)
      started[dlInfo.downloadDir] = entries[i].download

    if not options.parallelDiscovery:
      waitFor entries[i].download

  if options.parallelDiscovery:
    var pending: seq[Future[void]] = @[]
    for entry in entries:
      if not entry.download.isNil:
        pending.add entry.download
    if pending.len > 0:
      waitFor allFutures(pending)

  var errors: seq[string] = @[]
  for entry in entries:
    if not entry.download.isNil and entry.download.failed:
      errors.add("Failed to download " & entry.name & ": " & entry.download.error.msg)
  if errors.len > 0:
    raise nimbleError(errors.join("\n"))

proc installEntry(entry: PkgDownloadEntry, satResult: var SATResult,
                  options: var Options, nimBin: Option[string]): (PackageInfo, bool) =
  var installedPkgInfo: PackageInfo
  var wasNewlyInstalled = false
  if entry.isRoot:
    if satResult.rootPackage.developFileExists or options.localdeps:
      satResult.rootPackage.source = psDevelop
      installedPkgInfo = satResult.rootPackage
      wasNewlyInstalled = true
    else:
      if satResult.rootPackage.basicInfo.name.isNim:
        createBinSymlinkForNim(satResult.rootPackage, options)
        installedPkgInfo = satResult.rootPackage
        wasNewlyInstalled = true
      else:
        let tempPkgInfo = getPkgInfo(satResult.rootPackage.getNimbleFileDir(), options, nimBin = nimBin)
        let oldPkg = packageExists(nimBin, tempPkgInfo, options)
        # Explicit root installs select the active binaries even when cached.
        # Dependency installs must not change the user's selected version.
        installedPkgInfo = installFromDirDownloadInfo(nimBin,
          satResult.rootPackage.getNimbleFileDir(), satResult.rootPackage.metaData.url,
          entry.pv, options,
          relinkExistingBinaries = options.action.typ == actionInstall and
            not options.depsOnly).toRequiresInfo(options, nimBin = nimBin)
        wasNewlyInstalled = oldPkg.isNone
  else:
    let dlInfo = entry.dlInfo.get
    var downloadDir = dlInfo.downloadDir / dlInfo.subdir
    if entry.pv.name.isFileURL:
      downloadDir = dlInfo.url.extractFilePathFromURL()
    assert dirExists(downloadDir)
    if entry.pv.name.isFileURL:
      installedPkgInfo = getPackageFromFileUrl(dlInfo.url, options, nimBin = nimBin).toRequiresInfo(options, nimBin = nimBin)
    else:
      let tempPkgInfo = getPkgInfo(downloadDir, options, nimBin = nimBin)
      checkListedPackage(entry.name, dlInfo.url, [tempPkgInfo.basicInfo.name], options)
      if entry.lockFileDep.isSome:
        let locked = entry.lockFileDep.get
        warnIfNotLocked(&"{entry.name} {locked.version} from {dlInfo.url}",
                        tempPkgInfo.basicInfo.checksum, locked.checksums.sha1)
      let oldPkg = packageExists(nimBin, tempPkgInfo, options)
      installedPkgInfo = installFromDirDownloadInfo(nimBin, downloadDir, dlInfo.url, entry.pv, options).toRequiresInfo(options, nimBin = nimBin)
      wasNewlyInstalled = oldPkg.isNone
      if installedPkgInfo.metadata.url == "" and entry.pv.name.isUrl:
        installedPkgInfo.metadata.url = entry.pv.name
  (installedPkgInfo, wasNewlyInstalled)

proc installPkgs*(satResult: var SATResult, options: var Options, nimBin: Option[string]) {.instrument.} =
  # options.debugSATResult("installPkgs")
  #At this point the packages are already downloaded.
  #We still need to install them aka copy them from the cache to the nimbleDir + run preInstall and postInstall scripts
  let isInRootDir = options.startDir == satResult.rootPackage.myPath.parentDir
  var pkgsToInstall = satResult.pkgsToInstall
  # Always filter out nim - it's handled separately through installNimFromBinariesDir
  pkgsToInstall = pkgsToInstall.filterIt(not it[0].isNim)
   #If we are not in the root folder, means user is installing a package globally so we need to install root
  var installedPkgs = initHashSet[PackageInfo]()
  # echo "isInRootDir ", isInRootDir, " startDir ", options.startDir, " rootDir ", satResult.rootPackage.myPath.parentDir
  if options.action.typ == actionInstall and not options.depsOnly and
     not (isInRootDir and options.action.packages.len > 0): #only install action install the root package: #skip root when in localdeps mode and in rootdir or when installing specific packages from root
    pkgsToInstall.add((name: satResult.rootPackage.basicInfo.name, ver: satResult.rootPackage.basicInfo.version))
  else:
    #Root can be assumed as installed as the only global action one can do is install
    installedPkgs.incl(satResult.rootPackage)

  displaySatisfiedMsg(satResult.solvedPkgs, pkgsToInstall, options)
  displayDevelopDepsMsg(satResult, options)
  #If package is in develop mode, we dont need to install it.
  var newlyInstalledPkgs = initHashSet[PackageInfo]()
  let rootName = satResult.rootPackage.basicInfo.name
  # options.debugSATResult()

  # For develop, resolve pkgsToInstall from vendor packages instead of downloading.
  # The SAT solver may flag vendor packages for installation when cached versions
  # shadow them in processRequirements's hasVersion check.
  if options.action.typ == actionDevelop:
    let developPkgs = processDevelopDependencies(satResult.rootPackage, options, nimBin)
    var remaining: seq[(string, Version)] = @[]
    for (name, ver) in pkgsToInstall:
      var found = false
      for devPkg in developPkgs:
        if cmpIgnoreCase(devPkg.basicInfo.name, name) == 0:
          satResult.pkgs.incl(devPkg)
          found = true
          break
      if not found:
        remaining.add((name, ver))
    pkgsToInstall = remaining

  if isInRootDir and options.action.typ == actionInstall and not options.depsOnly:
    executeHook(nimBin, getCurrentDir(), options, actionInstall, before = true)

  var downloadEntries = collectDownloadEntries(satResult, pkgsToInstall, rootName, installedPkgs, options)
  resolveDownloadInfo(downloadEntries, options)
  downloadPkgs(downloadEntries, options, nimBin)

  # === Phase 2: Install all packages sequentially ===
  for i in 0 ..< downloadEntries.len:
    let (installedPkgInfo, wasNewlyInstalled) = installEntry(downloadEntries[i], satResult, options, nimBin)
    satResult.pkgs.incl(installedPkgInfo)
    installedPkgs.incl(installedPkgInfo)
    if wasNewlyInstalled:
      newlyInstalledPkgs.incl(installedPkgInfo)
  #we need to activate the features for the recently installed package
  #so they are activated in the build step
  options.satResult.activateSolvedPkgFeatures(options)

  for pkg in installedPkgs:
    var pkg = pkg
    # fillMetaData(pkg, pkg.getRealDir(), false, options)
    options.satResult.pkgs.incl pkg

  #Only build root for this actions
  let rootBuildActions = { actionInstall, actionBuild, actionRun }


  # For build action, only build the root package
  # For install action, only build newly installed packages
  var pkgsToBuild = if options.action.typ == actionBuild:
    installedPkgs.toSeq.filterIt(it.isRoot(options.satResult))
  else:
    # Only build packages that were newly installed in this session
    newlyInstalledPkgs.toSeq
  if options.action.typ == actionInstall and not options.thereIsNimbleFile and not options.depsOnly:
    if not satResult.rootPackage.basicInfo.name.isNim:
      #RootPackage shouldnt be in the pkgcache for global installs. We need to move it to the
      #install dir.
      let downloadDir = satResult.rootPackage.myPath.parentDir()
      let pv = (name: satResult.rootPackage.basicInfo.name, ver: satResult.rootPackage.basicInfo.version.toVersionRange())
      satResult.rootPackage = installFromDirDownloadInfo(nimBin, downloadDir, satResult.rootPackage.metaData.url, pv, options).toRequiresInfo(options, nimBin)
    pkgsToBuild.add(satResult.rootPackage)

  satResult.installedPkgs = installedPkgs.toSeq()

  # Note: before-install and after-install hooks for installed packages now run
  # inside installFromDirDownloadInfo (in buildtemp and install dir respectively).
  # We only need to build packages that were NOT installed via installFromDirDownloadInfo:
  # - Root package for actionBuild (built in current directory)
  # - Develop mode packages (isLink = true)

  for pkgToBuild in pkgsToBuild:
    # Skip packages that were already built during install (not isLink)
    # Only build root package in place or develop mode packages
    if not pkgToBuild.isLink:
      let isRoot = pkgToBuild.isRoot(options.satResult)
      if not (isRoot and isInRootDir and options.action.typ == actionBuild):
        # Package was installed via installFromDirDownloadInfo, already built
        continue

    if pkgToBuild.bin.len == 0:
      if options.action.typ == actionBuild:
        raise nimbleError(
          "Nothing to build. Did you specify a module to build using the" &
          " `bin` key in your .nimble file?")
      else: #Skips building the package if it has no binaries
        continue
    # echo "Building package: ", pkgToBuild.basicInfo.name, " at ", pkgToBuild.myPath, " binaries: ", pkgToBuild.bin
    let isRoot = pkgToBuild.isRoot(options.satResult) and isInRootDir
    if isRoot and options.action.typ in rootBuildActions:
      buildPkg(nimBin, pkgToBuild, isRoot, options)
      satResult.buildPkgs.add(pkgToBuild)
    elif pkgToBuild.isLink:
      # Build develop mode packages
      buildPkg(nimBin, pkgToBuild, false, options)
      satResult.buildPkgs.add(pkgToBuild)

  for pkg in satResult.installedPkgs.mitems:
    satResult.pkgs.incl pkg
