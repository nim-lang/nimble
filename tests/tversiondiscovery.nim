{.used.}
import unittest, os
import testscommon
import std/[tables, sequtils, strutils, options, strformat, osproc, tempfiles, algorithm]
import chronos
import nimblepkg/[version, nimblesolver, options, config, download, packageinfotypes, versiondiscovery, sha1hashes,
  packagemetadatafile]
from nimblepkg/common import cd, NimbleError
from nimblepkg/packageparser import validateVersion

let nimBin = some("nim")

suite "Version Discovery":
  test "should be able to download a package and select its deps":
    # Solves the latest release of a real package, so its dependencies have to
    # be looked up in the live package list too. With no nimble dir of its own
    # the test would read the snapshot checked in as `packages_official.json`,
    # which misses every package published since (e.g. `intops`, required by
    # stint 0.9.0).
    let pkgName: string = "nimlangserver"
    let pv: PkgTuple = (pkgName, VersionRange(kind: verAny))
    var options = initOptions()
    options.nimBin = some options.makeNimBin("nim")
    options.config.packageLists["official"] = PackageList(name: "Official", urls: @[
      "https://raw.githubusercontent.com/nim-lang/packages/master/packages.json",
      "https://nim-lang.org/nimble/packages.json"
    ])
    let nimbleDir = installDir.parentDir / "versionDiscoveryNimbleDir"
    removeDir(nimbleDir)
    createDir(nimbleDir)
    defer: removeDir(nimbleDir)
    options.nimbleDir = nimbleDir
    options.pkgCachePath = nimbleDir / "pkgcache"
    waitFor refresh(options)

    var pkgInfo = downloadPkInfoForPv(pv, options, nimBin = nimBin)
    var root = pkgInfo.getMinimalInfo(options)
    root.isRoot = true
    var pkgVersionTable = waitFor collectAllVersions(root, options, downloadMinimalPackage, nimBin = nimBin)
    pkgVersionTable[pkgName] = PackageVersions(pkgName: pkgName, versions: @[root])

    # Resolved by the default solver, like any nimble command would.
    var output = ""
    let solved = pkgVersionTable[].getSolvedPackages(output, options)
    if solved.len == 0:
      echo output
    check solved.len > 0

  test "should be able to retrieve the package minimal info from the nimble directory":
    var options = initOptions()
    options.nimbleDir = getCurrentDir() / "conflictingdepres" / "nimbledeps"
    let pkgs = getInstalledMinimalPackages(options)
    var pkgVersionTable = initTable[string, PackageVersions]()
    fillPackageTableFromPreferred(pkgVersionTable, pkgs)
    check pkgVersionTable.hasVersion("b", newVersion "0.1.4")
    check pkgVersionTable.hasVersion("c", newVersion "0.1.0")
    check pkgVersionTable.hasVersion("c", newVersion "0.2.1")

  test "duplicate special versions retain package identity and merge semantic metadata":
    let nimRequirement = parseRequires("nim >= 1.6.0")
    let installed = PackageMinimalInfo(
      name: "nim",
      version: newVersion("#head"),
      requires: @[nimRequirement],
      isRoot: true,
      url: "local-install")
    var discoveredVersion = newVersion("#head")
    discoveredVersion.speSemanticVersion = some("2.2.8")
    let discovered = PackageMinimalInfo(
      name: "nim",
      version: discoveredVersion,
      url: "nimbinaries")

    var pkgVersionTable = {
      "nim": PackageVersions(pkgName: "nim", versions: @[installed])
    }.toTable
    pkgVersionTable.fillPackageTableFromPreferred(@[discovered])

    check pkgVersionTable["nim"].versions.len == 1
    let merged = pkgVersionTable["nim"].versions[0]
    check merged.url == installed.url
    check merged.requires == installed.requires
    check merged.isRoot == installed.isRoot
    check merged.version.speSemanticVersion == some("2.2.8")
    check merged.version.satisfiesConstraint(parseVersionRange(">= 1.6.0"))

  test "active feature requirements remain specific to each package version":
    let oldFeatureReq = parseRequires("oldfeaturedep >= 1.0.0")
    let newFeatureReq = parseRequires("newfeaturedep >= 2.0.0")

    proc mockGetMinimalPackage(
        pv: PkgTuple, options: Options,
        nimBin: Option[string]
    ): Future[seq[PackageMinimalInfo]] {.async.} =
      case pv.name
      of "featurepkg":
        return @[
          PackageMinimalInfo(
            name: "featurepkg",
            version: newVersion("1.0.0"),
            features: {
              "enabled": @[parseRequires("oldfeaturedep >= 1.0.0")]
            }.toTable,
          ),
          PackageMinimalInfo(
            name: "featurepkg",
            version: newVersion("2.0.0"),
            features: {
              "enabled": @[parseRequires("newfeaturedep >= 2.0.0")]
            }.toTable,
          ),
        ]
      of "oldfeaturedep":
        return @[
          PackageMinimalInfo(
            name: "oldfeaturedep", version: newVersion("1.0.0"))
        ]
      of "newfeaturedep":
        return @[
          PackageMinimalInfo(
            name: "newfeaturedep", version: newVersion("2.0.0"))
        ]
      else:
        return @[]

    appendGloballyActiveFeatures("featurepkg", @["enabled"])
    let root = PackageMinimalInfo(
      name: "root",
      version: newVersion("1.0.0"),
      requires: @[parseRequires("featurepkg")],
      isRoot: true,
    )
    let discovered = waitFor collectAllVersions(
      root, initOptions(), mockGetMinimalPackage, nimBin = some("nim"))

    check discovered.hasKey("featurepkg")
    check discovered.hasKey("oldfeaturedep")
    check discovered.hasKey("newfeaturedep")
    if discovered.hasKey("featurepkg"):
      let versions = discovered["featurepkg"].versions
      check versions.len == 2
      for pkg in versions:
        case $pkg.version
        of "1.0.0":
          check oldFeatureReq in pkg.requires
          check newFeatureReq notin pkg.requires
        of "2.0.0":
          check newFeatureReq in pkg.requires
          check oldFeatureReq notin pkg.requires
        else:
          check false

  test "should fallback to the download if the package is not found in the list of packages":
    let root =
      PackageMinimalInfo(
        name: "a", version: newVersion "3.0",
        requires: @[
        (name:"b", ver: parseVersionRange ">= 0.1.4"),
        (name:"c", ver: parseVersionRange ">= 0.0.5 & <= 0.1.0"),
        (name: "random", ver: VersionRange(kind: verAny)),
      ],
      isRoot:true)

    var options = initOptions()
    options.config.packageLists["official"] = PackageList(name: "Official", urls: @[
      "https://raw.githubusercontent.com/nim-lang/packages/master/packages.json",
      "https://nim-lang.org/nimble/packages.json"
    ])
    options.nimbleDir = getCurrentDir() / "conflictingdepres" / "nimbledeps"
    options.nimBin = some options.makeNimBin("nim")
    options.pkgCachePath = getCurrentDir() / "conflictingdepres" / "download"
    let pkgs = getInstalledMinimalPackages(options)
    var pkgVersionTable = initTable[string, PackageVersions]()
    pkgVersionTable["a"] = PackageVersions(pkgName: "a", versions: @[root])
    fillPackageTableFromPreferred(pkgVersionTable, pkgs)
    let discovered = waitFor collectAllVersions(root, options, downloadMinimalPackage, nimBin = nimBin)
    for k, v in discovered:
      if k notin pkgVersionTable: pkgVersionTable[k] = v
      else:
        for ver in v.versions: pkgVersionTable[k].versions.addVersionUnique ver
    var output = ""
    let solvedPkgs = pkgVersionTable.getSolvedPackages(output, options)
    let pkgB = solvedPkgs.filterIt(it.pkgName == "b")[0]
    let pkgC = solvedPkgs.filterIt(it.pkgName == "c")[0]
    check pkgB.pkgName == "b" and pkgB.version == newVersion "0.1.4"
    check pkgC.pkgName == "c" and pkgC.version == newVersion "0.1.0"
    check "random" in pkgVersionTable

    removeDir(options.pkgCachePath)

  test "should be able to get all the released PackageVersions from a git local repository":
    var options = initOptions()
    options.nimBin = some options.makeNimBin("nim")
    options.config.packageLists["official"] = PackageList(name: "Official", urls: @[
    "https://raw.githubusercontent.com/nim-lang/packages/master/packages.json",
    "https://nim-lang.org/nimble/packages.json"
    ])
    options.localDeps = false
    let pv = parseRequires("nimfp >= 0.3.4")
    let downloadRes = pv.downloadPkgFromUrl(options, nimBin = nimBin)[0] #This is just to setup the test. We need a git dir to work on
    let repoDir = downloadRes.dir
    let downloadMethod = DownloadMethod git
    let packageVersions = waitFor getPackageMinimalVersionsFromRepo(repoDir, pv, downloadMethod, options, nimBin = nimBin)

    #we know these versions are available
    let availableVersions = @["0.3.4", "0.3.5", "0.3.6", "0.4.5", "0.4.4"].mapIt(newVersion(it))
    for version in availableVersions:
      check version in packageVersions.mapIt(it.version)
    # Check that the centralized cache file exists
    check fileExists(options.pkgCachePath / TaggedVersionsFileName)

  test "should use the centralized cache for package versions":
    var options = initOptions()
    options.nimBin = some options.makeNimBin("nim")
    options.localDeps = false
    options.config.packageLists["official"] = PackageList(name: "Official", urls: @[
    "https://raw.githubusercontent.com/nim-lang/packages/master/packages.json",
    "https://nim-lang.org/nimble/packages.json"
    ])
    # Clean up any existing cache
    removeFile(options.pkgCachePath / TaggedVersionsFileName)
    for dir in walkDir(".", true):
      if dir.kind == PathComponent.pcDir and dir.path.startsWith("githubcom_vegansknimfp"):
        echo "Removing dir", dir.path
        removeDir(dir.path)

    let pvPrev = parseRequires("nimfp >= 0.3.4")
    let downloadResPrev = pvPrev.downloadPkgFromUrl(options, nimBin = nimBin)[0]
    let repoDirPrev = downloadResPrev.dir
    discard waitFor getPackageMinimalVersionsFromRepo(repoDirPrev, pvPrev, DownloadMethod.git, options, nimBin = nimBin)
    # Check that the centralized cache file exists
    check fileExists(options.pkgCachePath / TaggedVersionsFileName)

    # Requesting a different version should use the same centralized cache
    let pv = parseRequires("nimfp >= 0.4.4")
    let downloadRes = pv.downloadPkgFromUrl(options, nimBin = nimBin)[0]
    let repoDir = downloadRes.dir

    # The second call should use the cached versions from the centralized cache
    let packageVersions = waitFor getPackageMinimalVersionsFromRepo(repoDir, pv, DownloadMethod.git, options, nimBin = nimBin)
    #we know these versions are available
    let availableVersions = @["0.4.5", "0.4.4"].mapIt(newVersion(it))
    for version in availableVersions:
      check version in packageVersions.mapIt(it.version)

  test "collectAllVersions should retrieve all releases of a given package":
    var options = initOptions()
    options.nimBin = some options.makeNimBin("nim")
    options.config.packageLists["official"] = PackageList(name: "Official", urls: @[
    "https://raw.githubusercontent.com/nim-lang/packages/master/packages.json",
    "https://nim-lang.org/nimble/packages.json"
    ])
    let pv = parseRequires("chronos >= 4.0.0")
    var pkgInfo = downloadPkInfoForPv(pv, options, nimBin = nimBin)
    var root = pkgInfo.getMinimalInfo(options)
    root.isRoot = true
    var pkgVersionTable = waitFor collectAllVersions(root, options, downloadMinimalPackage, nimBin = nimBin)
    for k, v in pkgVersionTable:
      # All packages should have at least one version
      check v.versions.len > 0
      echo &"{k} versions {v.versions.len}"

  test "should fallback to a previous version of a dependency when is unsatisfable":
    #version 0.4.5 of nimfp requires nim as `nim 0.18.0` and other deps require `nim > 0.18.0`
    #version 0.4.4 tags it properly, so we test thats the one used
    #i.e when maxTaggedVersions is 1 it would fail as it would use 0.4.5
    cd "wronglytaggednim":
      removeDir("nimbledeps")
      let (_, exitCode) = execNimble("install", "-l")
      check exitCode == QuitSuccess

  test "should be able to collect all requires from old versions":
    #We know this nimble version has additional requirements (new nimble use submodules)
    #so if the requires are not collected we will not be able solve the package
    cd "oldnimble": #0.16.2
      removeDir("nimbledeps")
      let (_, exitCode) = execNimbleYes("install", "-l")
      check exitCode == QuitSuccess

  test "special versions should not replace tagged versions during collection":
    # This test verifies the fix for the issue where #head would replace all tagged versions
    # in processRequirements. When collecting versions, if one dependency path requires #head
    # and another requires a normal version, both should be kept in the version table.

    # Mock getMinimalPackage that returns controlled versions
    proc mockGetMinimalPackage(pv: PkgTuple, options: Options, nimBin: Option[string]): Future[seq[PackageMinimalInfo]] {.async.} =
      case pv.name
      of "dep":
        if pv.ver.kind == verSpecial:
          var headVer = newVersion("#head")
          headVer.speSemanticVersion = some("0.3.0")
          return @[PackageMinimalInfo(name: "dep", version: headVer)]
        else:
          return @[
            PackageMinimalInfo(name: "dep", version: newVersion("0.2.5")),
            PackageMinimalInfo(name: "dep", version: newVersion("0.2.0")),
            PackageMinimalInfo(name: "dep", version: newVersion("0.1.0"))
          ]
      of "wrapper":
        return @[
          PackageMinimalInfo(name: "wrapper", version: newVersion("1.0.0"), requires: @[
            (name: "dep", ver: parseVersionRange(">= 0.2.0"))
          ]),
          PackageMinimalInfo(name: "wrapper", version: newVersion("0.5.0"), requires: @[
            (name: "dep", ver: parseVersionRange("#head"))
          ])
        ]
      else:
        return @[]

    var options = initOptions()

    # Root package requires wrapper and dep
    let root = PackageMinimalInfo(
      name: "root",
      version: newVersion("1.0.0"),
      requires: @[
        (name: "wrapper", ver: parseVersionRange(">= 0.5.0")),
        (name: "dep", ver: parseVersionRange(">= 0.1.0"))
      ],
      isRoot: true
    )

    # Collect all versions - this triggers processRequirements
    var pkgVersionTable = waitFor collectAllVersions(root, options, mockGetMinimalPackage, nimBin = some("nim"))
    pkgVersionTable["root"] = PackageVersions(pkgName: "root", versions: @[root])

    check pkgVersionTable.hasKey("dep")
    let depVersions = pkgVersionTable["dep"].versions.mapIt($it.version)

    # Should have tagged versions (not replaced by #head)
    check "0.2.5" in depVersions or "0.2.0" in depVersions or "0.1.0" in depVersions
    # Should also have #head
    check "#head" in depVersions

  test "cachedTagsCoverLocalTags detects stale tagged_versions.json":
    # Regression for: SAT solver doesn't fetch git tags when resolving
    # `requires "pkg >= X.Y.Z"` by name. Stale tagged_versions.json entries
    # must be detected so the resolution path refreshes them instead of
    # returning only locally-installed versions.

    # Cache has only 0.1.0, but the repo has v0.1.0 and v0.1.1 tagged locally.
    let cached = @[
      PackageMinimalInfo(name: "kairos", version: newVersion("0.1.0"))
    ]
    check not cachedTagsCoverLocalTags(cached, @["v0.1.0", "v0.1.1"])

    # Cache covers all local tags — fresh.
    let cachedFresh = @[
      PackageMinimalInfo(name: "kairos", version: newVersion("0.1.0")),
      PackageMinimalInfo(name: "kairos", version: newVersion("0.1.1"))
    ]
    check cachedTagsCoverLocalTags(cachedFresh, @["v0.1.0", "v0.1.1"])

    # Cache has MORE than local — fresh (local repo just hasn't fetched all tags).
    check cachedTagsCoverLocalTags(cachedFresh, @["v0.1.0"])

    # Empty tag list — vacuously fresh.
    check cachedTagsCoverLocalTags(cached, @[])

  test "downloadMinimalPackage memoizes a dep reached by many branches (75x ls-remote bug)":
    # A near-universal transitive dep (e.g. unittest2 in nimbus-eth1) is reached by
    # many top-level dependency branches, each with its own `visited` set. It must be
    # downloaded ONCE per resolution pass. The bug: the cache evicted each entry the
    # moment its download completed, so every branch that reached the dep *afterward*
    # re-ran `git ls-remote` — 75 times in the wild. Remote tags don't change within a
    # single invocation, so the result must be memoized for the whole pass.
    var fetchCount = 0
    proc countingFetch(pv: PkgTuple, options: Options, nimBin: Option[string]): Future[seq[PackageMinimalInfo]] {.async.} =
      inc fetchCount
      return @[PackageMinimalInfo(name: "diamonddep", version: newVersion("1.0.0"))]

    let pv: PkgTuple = ("https://github.com/example/diamonddep.git", VersionRange(kind: verAny))
    var options = initOptions()

    # Branches reach the same dep one after another (staggered, not concurrent).
    for i in 0 ..< 10:
      let res = waitFor memoizedDownloadMinimal(pv, options, nimBin, countingFetch)
      check res.len == 1

    check fetchCount == 1

  test "downloadMinimalPackage does not memoize a failed download":
    # A failed discovery must be evicted so a later reach can retry (and so the real
    # error surfaces) instead of replaying a cached failure for the rest of the pass.
    var attempt = 0
    proc flakyFetch(pv: PkgTuple, options: Options, nimBin: Option[string]): Future[seq[PackageMinimalInfo]] {.async.} =
      inc attempt
      if attempt == 1:
        raise newException(NimbleError, "transient failure")
      return @[PackageMinimalInfo(name: "flakydep", version: newVersion("2.0.0"))]

    let pv: PkgTuple = ("https://github.com/example/flakydep.git", VersionRange(kind: verAny))
    var options = initOptions()

    expect CatchableError:
      discard waitFor memoizedDownloadMinimal(pv, options, nimBin, flakyFetch)

    # Second reach must retry, not replay the cached failure.
    let res = waitFor memoizedDownloadMinimal(pv, options, nimBin, flakyFetch)
    check res.len == 1
    check attempt == 2

  test "packages in subdirectories of one repository are discovered together":
    # Both live in github.com/nimble-test/issue678, so their discoveries share
    # its pkgcache clone, and both run at once. Each download starts by
    # deleting the clone, so one of them used to fail.
    var options = initOptions()
    options.pkgCachePath = installDir.parentDir / "subdirsDiscoveryPkgCache"
    removeDir(options.pkgCachePath)
    defer: removeDir(options.pkgCachePath)
    let repo = "https://github.com/nimble-test/issue678"
    let subdirs = [repo & "?subdir=dependency_2", repo & "?subdir=dependency_1"]
    let root = PackageMinimalInfo(name: "root", version: newVersion("1.0.0"), isRoot: true,
      requires: subdirs.mapIt((name: it, ver: VersionRange(kind: verAny))))
    let found = waitFor collectAllVersions(root, options, downloadMinimalPackage, nimBin = nimBin)
    for subdir in subdirs:
      check subdir in found[]
      check found[].getOrDefault(subdir).versions.len > 0

  test "a git:// URL is looked up over https, like its download":
    # bump 1.8.13 requires git://github.com/disruptek/cutelog.git. Its download
    # uses https (cloneUsingHttps, on by default), but the lookup before it used
    # git:// as written, which GitHub no longer serves: every lookup hung until
    # the connection timed out, then failed.
    var options = initOptions()
    options.config.cloneUsingHttps = true
    check checkUrlType("git://github.com/nim-lang/sat.git", options) == DownloadMethod.git

  test "verAny uses version-agnostic cache directory for discovery":
    # Test that verAny (used during package discovery) uses version-agnostic cache
    # to avoid downloading the same repo multiple times.
    # Specific version requirements use version-specific directories to ensure
    # correct version is installed.
    var options = initOptions()
    options.nimBin = some options.makeNimBin("nim")
    options.config.packageLists["official"] = PackageList(name: "Official", urls: @[
      "https://raw.githubusercontent.com/nim-lang/packages/master/packages.json",
      "https://nim-lang.org/nimble/packages.json"
    ])

    let url = "https://github.com/vegansk/nimfp"

    # verAny uses version-agnostic cache (for package discovery/enumeration)
    let cacheDirAny = getCacheDownloadDir(url, VersionRange(kind: verAny), options)

    # Specific version requirements use version-specific directories
    let cacheDir1 = getCacheDownloadDir(url, parseVersionRange(">= 0.3.0"), options)
    let cacheDir2 = getCacheDownloadDir(url, parseVersionRange(">= 0.4.0"), options)
    let cacheDir3 = getCacheDownloadDir(url, parseVersionRange("== 0.4.5"), options)

    # verAny should differ from specific versions
    check cacheDirAny != cacheDir1
    check cacheDirAny != cacheDir2
    check cacheDirAny != cacheDir3

    # Different version requirements should have different directories
    check cacheDir1 != cacheDir2
    check cacheDir2 != cacheDir3

    # Special versions (commit hashes) should also get separate directories
    let cacheDir4 = getCacheDownloadDir(url, parseVersionRange("#abc123"), options)
    let cacheDir5 = getCacheDownloadDir(url, parseVersionRange("#def456"), options)

    # Different special versions should have different directories
    check cacheDir4 != cacheDir5

  test "getVersionList ignores tags that are not real version tags":
    let tags = @[
      "v1.0.0", "0.6.0", "v23.2.0-rc1", "v1.0.5",       # real version tags
      "v7", "v20240112",                                 # single-segment versions (require a `v`)
      "2024",                                            # single-segment WITHOUT `v` -> rejected
      "201903-testnet0", "delete", "nightly", "latest", # junk
      "not_a_release_0", "altona_v1", "altair-beta",    # junk
    ]
    let kept = toSeq(getVersionList(tags).values)
    # real version tags are kept
    check "v1.0.0" in kept
    check "0.6.0" in kept
    check "v23.2.0-rc1" in kept
    check "v1.0.5" in kept
    # single-segment versions are kept only with a `v` prefix
    check "v7" in kept
    check "v20240112" in kept
    check "2024" notin kept
    # junk tags are dropped (incl. junk that merely starts/ends with digits)
    check "201903-testnet0" notin kept
    check "delete" notin kept
    check "nightly" notin kept
    check "latest" notin kept
    check "not_a_release_0" notin kept
    check "altona_v1" notin kept
    check "altair-beta" notin kept

# --- Pre-release version discovery from real git tags -----------------------

proc runGit(dir, args: string) =
  let (output, code) = execCmdEx("git -C " & dir.quoteShell & " " & args)
  doAssert code == 0, "git " & args & " failed:\n" & output

proc nimbleContent(version: string, requires: seq[string] = @[]): string =
  ## A minimal, declaratively-parseable nimble file.
  result = "version = \"" & version & "\"\n" &
           "author = \"t\"\ndescription = \"t\"\nlicense = \"MIT\"\n"
  for r in requires:
    result &= "requires \"" & r & "\"\n"

proc makeTaggedRepo(remoteDir, pkgName: string,
                    tags: seq[tuple[tag, content: string]]) =
  ## Build a git repo where each tag points at a specific nimble file state.
  removeDir(remoteDir)
  createDir(remoteDir)
  runGit(remoteDir, "init")
  runGit(remoteDir, "config user.email test@test.com")
  runGit(remoteDir, "config user.name test")
  let nimbleFile = remoteDir / (pkgName & ".nimble")
  for (tag, content) in tags:
    writeFile(nimbleFile, content)
    runGit(remoteDir, "add .")
    runGit(remoteDir, "commit -m " & tag.quoteShell)
    runGit(remoteDir, "tag " & tag)

proc cloneLocalRepo(remoteDir, workDir: string) =
  ## A local clone gets `origin` pointing at `remoteDir`, so the discovery
  ## code's `git fetch --tags` works offline.
  removeDir(workDir)
  let (output, code) = execCmdEx(
    "git clone " & remoteDir.quoteShell & " " & workDir.quoteShell)
  doAssert code == 0, "git clone failed:\n" & output

proc writeDownloadMetaData(workDir, url: string) =
  ## The `nimblemeta.json` a download writes in its directory.
  var metaData = initPackageMetaData()
  metaData.url = url
  metaData.downloadMethod = DownloadMethod.git
  saveMetaData(metaData, workDir)

proc discoverVersions(workDir, reqStr, cacheDir: string): seq[PackageMinimalInfo] =
  var options = initOptions()
  options.nimBin = some options.makeNimBin("nim")
  removeDir(cacheDir)
  createDir(cacheDir)
  options.pkgCachePath = cacheDir
  let pv = parseRequires(reqStr)
  result = waitFor getPackageMinimalVersionsFromRepo(
    workDir, pv, DownloadMethod.git, options, nimBin = nimBin)

suite "Cached HEAD version discovery":
  test "a cached release must not hide a newer untagged checkout":
    let base = createTempDir("nimble_head_discovery_", "")
    defer: removeDir(base)
    let remote = base / "remote"
    let releaseWork = base / "release"
    let headWork = base / "head"
    let cache = base / "cache"

    makeTaggedRepo(remote, "headlib", @[
      ("v0.6.3", nimbleContent("0.6.3")),
    ])
    writeFile(remote / "headlib.nimble", nimbleContent("0.6.4"))
    runGit(remote, "add .")
    runGit(remote, "commit -m untagged")
    cloneLocalRepo(remote, releaseWork)
    runGit(releaseWork, "checkout v0.6.3")
    cloneLocalRepo(remote, headWork)

    # An earlier package discovers the latest release. A later requirement
    # has no matching tag, so its download falls back to the untagged HEAD.
    let released = discoverVersions(releaseWork, "headlib >= 0.6.3", cache)
    check newVersion("0.6.4") notin released.mapIt(it.version)
    let fresh = discoverVersions(headWork, "headlib >= 0.6.4", base / "fresh")
    check newVersion("0.6.4") in fresh.mapIt(it.version)

    var options = initOptions()
    options.nimBin = some options.makeNimBin("nim")
    options.pkgCachePath = cache
    let req = parseRequires("headlib >= 0.6.4")
    let cached = waitFor getPackageMinimalVersionsFromRepo(
      headWork, req, DownloadMethod.git, options, nimBin)
    check cached.mapIt(it.version) == fresh.mapIt(it.version)
    check newVersion("0.6.4") in getTaggedVersions("headlib", options).get.mapIt(it.version)

    # The discovered checkout must be usable by either dependency solver.
    let root = PackageMinimalInfo(name: "root", version: newVersion("1.0.0"),
      requires: @[req], isRoot: true)
    let versions = {
      "root": PackageVersions(pkgName: "root", versions: @[root]),
      "headlib": PackageVersions(pkgName: "headlib", versions: cached),
    }.toTable
    for solver in [skSat, skPubGrub]:
      options.solver = solver
      var output = ""
      let solved = versions.getSolvedPackages(output, options)
      checkpoint output
      check solved.anyIt(it.pkgName == "headlib" and it.version == newVersion("0.6.4"))

suite "Pre-release version discovery (integration)":
  let base = getTempDir() / "nimble_prerelease_it"

  test "pre-release git tags are discovered and ordered below the final release":
    let remote = base / "ordering_remote"
    let work = base / "ordering_work"
    let cache = base / "ordering_cache"
    try:
      makeTaggedRepo(remote, "prerelib", @[
        ("v1.0.0-rc1", nimbleContent("1.0.0-rc1")),
        ("v1.0.0", nimbleContent("1.0.0")),
        ("v1.1.0", nimbleContent("1.1.0")),
      ])
      cloneLocalRepo(remote, work)
      let vers = discoverVersions(work, "prerelib >= 1.0.0-rc1", cache).mapIt(it.version)
      check newVersion("1.0.0-rc1") in vers
      check newVersion("1.0.0") in vers
      check newVersion("1.1.0") in vers
      # the pre-release orders below its final release
      check newVersion("1.0.0-rc1") < newVersion("1.0.0")
    finally:
      for d in [remote, work, cache]: removeDir(d)

  test "a pre-release requires in a real nimble file is parsed end-to-end":
    let remote = base / "requires_remote"
    let work = base / "requires_work"
    let cache = base / "requires_cache"
    try:
      makeTaggedRepo(remote, "reqlib", @[
        ("v1.0.0", nimbleContent("1.0.0", @["dep >= 1.0.0-rc1"])),
      ])
      cloneLocalRepo(remote, work)
      let versions = discoverVersions(work, "reqlib >= 1.0.0", cache)
      let v = versions.filterIt(it.version == newVersion("1.0.0"))[0]
      let depReq = v.requires.filterIt(it.name == "dep")[0]
      check depReq.ver.kind == verEqLater
      check depReq.ver.ver == newVersion("1.0.0-rc1")
    finally:
      for d in [remote, work, cache]: removeDir(d)

  test "the package version field accepts a pre-release through the VM parser gate":
    # validateVersion is the full/VM parser's gate on the `version` field. It
    # must accept the same semver charset that newVersion and parseVersionRange
    # accept, otherwise a package declaring `version = "1.0.0-rc1"` fails to
    # parse whenever the VM fallback is used (complex/computed nimble files).
    validateVersion("1.0.0-rc1")
    validateVersion("2.0.0-alpha.1")
    validateVersion("1.0.0+build.5")
    # genuinely invalid characters are still rejected
    expect NimbleError:
      validateVersion("1.0.0/bad")

  test "nimble file version field wins when it disagrees with the git tag":
    # Tag says v2.0.0 but the nimble file declares 2.0.0-rc1. Discovery must use
    # the nimble file version (declarativeparser: file version overrides the tag).
    let remote = base / "mismatch_remote"
    let work = base / "mismatch_work"
    let cache = base / "mismatch_cache"
    try:
      makeTaggedRepo(remote, "mmlib", @[
        ("v2.0.0", nimbleContent("2.0.0-rc1")),
      ])
      cloneLocalRepo(remote, work)
      let vers = discoverVersions(work, "mmlib >= 1.0.0", cache).mapIt($it.version)
      check "2.0.0-rc1" in vers   # file version wins
      check "2.0.0" notin vers    # the tag's version is not used
    finally:
      for d in [remote, work, cache]: removeDir(d)

suite "Special-version download memoization (#1785)":
  # A special version (e.g. a pinned #<commit>) is downloaded on its own — it
  # does NOT enumerate the repo's tags — and that download is what learns the
  # commit's semantic version. A range/tag download of the same repo fetches
  # tags but never that commit. So the two must NOT share a download-memoization
  # cache entry: if a range download wins the shared entry first, the pinned
  # commit is never fetched, its semantic version is never learned, and it can no
  # longer satisfy a coexisting normal `>=` constraint. This made libp2p's
  # `nimble install <url@#commit ...>` (install_pinned) fail nondeterministically.
  test "a pinned special version and a range of the same repo get distinct cache keys":
    var options = initOptions()
    let url = "https://github.com/vacp2p/nim-boringssl"
    let pinned: PkgTuple = (url, parseVersionRange("#e77caabae78fbc9aa5b78a0a521181b077c82571"))
    let rangeReq: PkgTuple = (url, parseVersionRange(">= 0.0.8"))
    # The pinned commit must not reuse the range download's result.
    check computeDownloadCacheKey(pinned, options) !=
          computeDownloadCacheKey(rangeReq, options)

  test "two ranges of the same repo still share one download (dedup preserved)":
    var options = initOptions()
    let url = "https://github.com/vacp2p/nim-boringssl"
    check computeDownloadCacheKey((url, parseVersionRange(">= 0.0.8")), options) ==
          computeDownloadCacheKey((url, parseVersionRange(">= 0.0.4")), options)

  test "the same pinned commit shares one download":
    var options = initOptions()
    let url = "https://github.com/vacp2p/nim-boringssl"
    let a: PkgTuple = (url, parseVersionRange("#e77caabae78fbc9aa5b78a0a521181b077c82571"))
    let b: PkgTuple = (url, parseVersionRange("#e77caabae78fbc9aa5b78a0a521181b077c82571"))
    check computeDownloadCacheKey(a, options) == computeDownloadCacheKey(b, options)

suite "Reading versions as they are needed":
  # PubGrub reads a package's versions as its search tries them. Listing a
  # package reads what is at hand - its checkout, and what the cache holds -
  # and lists its other tags unread.
  proc lazyOptions(cacheDir: string): Options =
    result = initOptions()
    result.nimBin = some result.makeNimBin("nim")
    result.pkgCachePath = cacheDir

  proc list(workDir, reqStr: string, options: Options):
      tuple[read, unread: seq[PackageMinimalInfo]] =
    waitFor listPackageMinimalVersionsFromRepo(
      workDir, parseRequires(reqStr), DownloadMethod.git, options, nimBin = nimBin)

  test "an unread version reads as it does when all are read at once":
    let base = createTempDir("nimble_lazy_read_", "")
    defer: removeDir(base)
    makeTaggedRepo(base / "remote", "lazylib", @[
      ("v0.1.0", nimbleContent("0.1.0", @["foo"])),
      ("v0.2.0", nimbleContent("0.2.0", @["bar >= 1.0"])),
      ("v0.3.0", nimbleContent("0.3.0", @["foo", "bar"]))])
    cloneLocalRepo(base / "remote", base / "work")
    let options = lazyOptions(base / "cache")
    let listed = list(base / "work", "lazylib >= 0.1.0", options)
    checkpoint $listed.read.mapIt($it.version) & " / " & $listed.unread.mapIt($it.version)
    check listed.read.mapIt($it.version) == @["0.3.0"]  # the checkout
    check listed.unread.mapIt($it.version).sorted == @["0.1.0", "0.2.0"]
    check listed.unread.allIt(it.isUnreadVersion and it.requires.len == 0)

    let all = discoverVersions(base / "work", "lazylib >= 0.1.0", base / "eager")
    for read in waitFor readUnreadVersions(listed.unread, options, nimBin):
      check read.isSome
      check all.anyIt(it.version == read.get.version and it.requires == read.get.requires)

    # The cache keeps what was read: listed again, nothing is left unread.
    check list(base / "work", "lazylib >= 0.1.0", options).unread.len == 0

  test "a listing doesn't fetch the tags of a package the cache knows":
    # Only `nimble refresh` (forceFetch) looks for new ones, as for a package
    # whose versions are all cached.
    let base = createTempDir("nimble_lazy_fetch_", "")
    defer: removeDir(base)
    makeTaggedRepo(base / "remote", "fetchlib", @[
      ("v0.1.0", nimbleContent("0.1.0")),
      ("v0.2.0", nimbleContent("0.2.0"))])
    cloneLocalRepo(base / "remote", base / "work")
    writeDownloadMetaData(base / "work", base / "remote")
    var options = lazyOptions(base / "cache")
    check list(base / "work", "fetchlib >= 0.1.0", options).unread.mapIt($it.version) == @["0.1.0"]

    writeFile(base / "remote" / "fetchlib.nimble", nimbleContent("0.3.0"))
    runGit(base / "remote", "commit -am v0.3.0")
    runGit(base / "remote", "tag v0.3.0")
    let again = list(base / "work", "fetchlib >= 0.1.0", options)
    check "0.3.0" notin (again.read & again.unread).mapIt($it.version)

    options.forceFetch = true
    let refreshed = list(base / "work", "fetchlib >= 0.1.0", options)
    check "0.3.0" in refreshed.unread.mapIt($it.version)

  test "a new clone doesn't hide the versions a listing left unread (#1964)":
    # A download clones only the tag it checks out. The cache holds just the
    # versions read, so it covers such a clone's tags without being complete.
    let base = createTempDir("nimble_lazy_new_clone_", "")
    defer: removeDir(base)
    makeTaggedRepo(base / "remote", "clonelib", @[
      ("v0.1.0", nimbleContent("0.1.0")),
      ("v0.2.0", nimbleContent("0.2.0")),
      ("v0.3.0", nimbleContent("0.3.0"))])
    proc download(dir: string) =
      let url = "file://" & base / "remote"
      let (output, code) = execCmdEx("git clone --depth 1 -b v0.3.0 " &
        url.quoteShell & " " & dir.quoteShell)
      doAssert code == 0, "git clone failed:\n" & output
      writeDownloadMetaData(dir, url)
    let options = lazyOptions(base / "cache")
    download(base / "first")
    check list(base / "first", "clonelib >= 0.1.0", options).read.mapIt($it.version) == @["0.3.0"]

    download(base / "listed")
    let listed = list(base / "listed", "clonelib >= 0.2.0", options)
    check listed.read.mapIt($it.version) == @["0.3.0"]
    check listed.unread.mapIt($it.version).sorted == @["0.1.0", "0.2.0"]

    download(base / "read")
    let read = waitFor getPackageMinimalVersionsFromRepo(base / "read",
      parseRequires("clonelib >= 0.2.0"), DownloadMethod.git, options, nimBin)
    check read.mapIt($it.version).deduplicate.sorted == @["0.1.0", "0.2.0", "0.3.0"]

  test "a checkout is read the way its tags are":
    # Tags are read with the declarative parser: a version is what its nimble
    # file declares. So is the checkout, both on its first read and when the
    # cache is checked against it. Nothing in the file is evaluated.
    let base = createTempDir("nimble_checkout_read_", "")
    defer: removeDir(base)
    let evaluated = base / "evaluated"
    makeTaggedRepo(base / "remote", "checkoutlib", @[
      ("v0.1.0", nimbleContent("0.1.0") &
                 "writeFile(" & evaluated.escape & ", \"\")\n")])
    cloneLocalRepo(base / "remote", base / "work")
    for i in 1 .. 2:
      # Fresh options each time: the second listing finds the cache the
      # first one wrote, and checks it against the checkout.
      let listed = list(base / "work", "checkoutlib >= 0.1.0",
                        lazyOptions(base / "cache"))
      check listed.read.mapIt($it.version) == @["0.1.0"]
      check not fileExists(evaluated)

suite "Reusing cached downloads":
  # A cache directory's name keeps only the letters and digits of its URL, so
  # `a-b/cachedpkg` and `ab/cachedpkg` are given the same one.
  proc collidingRepos(base: string): tuple[first, second: string] =
    result = (base / "a-b" / "cachedpkg", base / "ab" / "cachedpkg")
    makeTaggedRepo(result.first, "cachedpkg", @[("v0.1.0", nimbleContent("0.1.0"))])
    makeTaggedRepo(result.second, "cachedpkg", @[("v0.2.0", nimbleContent("0.2.0"))])

  proc download(url: string, options: Options): string =
    let anyVersion = VersionRange(kind: verAny)
    downloadPkg(url, anyVersion, DownloadMethod.git, "", options,
      downloadPath = getCacheDownloadDir(url, anyVersion, options),
      vcsRevision = notSetSha1Hash, nimBin = nimBin).dir

  test "a cached download is reused only for the URL it came from":
    let base = createTempDir("nimble_cached_source_", "")
    defer: removeDir(base)
    let (first, second) = collidingRepos(base)
    var options = initOptions()
    options.pkgCachePath = base / "cache"
    let anyVersion = VersionRange(kind: verAny)
    check getCacheDownloadDir(first, anyVersion, options) ==
          getCacheDownloadDir(second, anyVersion, options)
    for (url, version) in [(first, "0.1.0"), (second, "0.2.0"), (first, "0.1.0")]:
      checkpoint url
      check ("version = \"" & version & "\"") in
            readFile(download(url, options) / "cachedpkg.nimble")

  test "offline, only a clone of the same URL stands in for it":
    let base = createTempDir("nimble_cached_source_offline_", "")
    defer: removeDir(base)
    let (first, second) = collidingRepos(base)
    var options = initOptions()
    options.pkgCachePath = base / "cache"
    discard download(second, options)
    options.offline = true
    let range = parseVersionRange(">= 0.1.0")
    check localSourceRepo(second, range, options, notSetSha1Hash).len > 0
    check localSourceRepo(first, range, options, notSetSha1Hash) == ""

proc makeVmTaggedRepo(base, pkgName: string) =
  ## A repo in `base / "work"` whose tag v0.1.0 has a nimble file only the VM
  ## parser reads (its `requires` is in a `when`). The checkout is a later,
  ## plain one, so only the tag needs the VM.
  makeTaggedRepo(base / "remote", pkgName, @[
    ("v0.1.0", nimbleContent("0.1.0") & "when true:\n  requires \"dep >= 0.1.0\"\n"),
  ])
  writeFile(base / "remote" / (pkgName & ".nimble"), nimbleContent("0.2.0"))
  runGit(base / "remote", "commit -am untagged")
  cloneLocalRepo(base / "remote", base / "work")

proc nimblecacheEntries(): seq[string] =
  ## What the nimble dir keeps of the NimScript made from nimble files.
  let options = initOptions()
  let dir = expandTilde(options.config.nimbleDir).absolutePath() / "nimblecache"
  toSeq(walkDir(dir, relative = true)).mapIt(it.path).sorted

suite "Tags read with the VM parser":
  test "a tag whose nimble file only the VM parser reads is discovered":
    let base = createTempDir("nimble_vm_tag_", "")
    defer: removeDir(base)
    makeVmTaggedRepo(base, "vmlib")
    let versions = discoverVersions(base / "work", "vmlib >= 0.1.0", base / "cache")
    let tagged = versions.filterIt(it.version == newVersion("0.1.0"))
    check tagged.len == 1
    if tagged.len == 1:
      check tagged[0].name == "vmlib"
      check tagged[0].requires.anyIt(it.name == "dep" and
        it.ver.kind == verEqLater and it.ver.ver == newVersion("0.1.0"))

  test "a tag whose nimble file only the VM parser reads is read when it is tried":
    # PubGrub lists it unread, like any other tag, and reads it only if its
    # search tries that version.
    let base = createTempDir("nimble_vm_tag_", "")
    defer: removeDir(base)
    makeVmTaggedRepo(base, "vmlazy")
    var options = initOptions()
    options.nimBin = some options.makeNimBin("nim")
    options.pkgCachePath = base / "cache"
    let listed = waitFor listPackageMinimalVersionsFromRepo(base / "work",
      parseRequires("vmlazy >= 0.1.0"), DownloadMethod.git, options, nimBin = nimBin)
    check listed.unread.mapIt($it.version) == @["0.1.0"]
    let read = waitFor readUnreadVersions(listed.unread, options, nimBin)
    check read.len == 1 and read[0].isSome
    if read.len == 1 and read[0].isSome:
      check read[0].get.requires.anyIt(it.name == "dep" and
        it.ver.kind == verEqLater and it.ver.ver == newVersion("0.1.0"))

  test "reading a tag with the VM parser leaves the temp dir and the nimble dir as they were":
    let base = createTempDir("nimble_vm_tag_", "")
    defer: removeDir(base)
    makeVmTaggedRepo(base, "vmtemp")
    # A file already where nimble used to write the tag's nimble file to.
    let tmp = base / "tmp"
    let existing = tmp / "vmtemp_v0.1.0.nimble"
    createDir(tmp)
    writeFile(existing, "kept")
    let cached = nimblecacheEntries()
    var versions: seq[PackageMinimalInfo]
    withTempDir(tmp):
      versions = discoverVersions(base / "work", "vmtemp >= 0.1.0", base / "cache")
    check newVersion("0.1.0") in versions.mapIt(it.version)
    check fileExists(existing) and readFile(existing) == "kept"
    check nimblecacheEntries() == cached
