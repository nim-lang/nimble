{.used.}

import unittest, os, osproc, strutils, sequtils, json
import testscommon

template withEnvVar(name, value: string, body: untyped) =
  let previous = getEnv(name)
  let hadIt = existsEnv(name)
  putEnv(name, value)
  try:
    body
  finally:
    if hadIt: putEnv(name, previous)
    else: delEnv(name)

suite "Package sources":
  # The package list has `goodlib` and `leaf`, and `handy`, whose repository
  # holds a package named `goodlib` too. Every repository is a local one,
  # reached as https://example.invalid/... through git's `url.insteadOf`.
  let base = getTempDir() / "nimble_package_sources"
  let nimbleDir = base / "nimbleDir"
  const
    listed = "https://example.invalid/good/goodlib"
    other = "https://example.invalid/other/goodlib"

  proc git(dir: string, args: varargs[string]) =
    let (output, code) = execCmdEx("git -c user.name=t -c user.email=t@t -C " &
      dir.quoteShell & " " & @args.join(" "))
    doAssert code == 0, "git " & @args.join(" ") & " failed:\n" & output

  proc repo(path, name: string, versions: openArray[string], requires = "") =
    ## A repository of package `name`, with a tag for each of `versions`.
    let dir = base / "repos" / path
    createDir(dir)
    git(dir, "init", "-q")
    for version in versions:
      var nimble = "version = \"" & version & "\"\n" &
                   "author = \"t\"\ndescription = \"t\"\nlicense = \"MIT\"\n"
      if requires.len > 0:
        nimble &= "requires \"" & requires & "\"\n"
      writeFile(dir / name & ".nimble", nimble)
      writeFile(dir / name & ".nim", "const origin* = \"" & path & " " & version & "\"\n")
      git(dir, "add", "-A")
      git(dir, "commit", "-q", "-m", "v" & version)
      git(dir, "tag", "v" & version)

  proc packageList() =
    var list = newJArray()
    for (name, url) in [("goodlib", listed),
                        ("leaf", "https://example.invalid/leaf/leaf"),
                        ("handy", other)]:
      list.add %*{"name": name, "url": url, "method": "git", "tags": [],
                  "description": "t", "license": "MIT"}
    createDir(nimbleDir)
    writeFile(nimbleDir / "packages_official.json", $list)

  proc setUp(leafRequires: string) =
    ## The repositories and the package list. `leaf` requires `leafRequires`.
    removeDir(base)
    repo("good/goodlib", "goodlib", ["1.0.0", "1.1.0"])
    repo("other/goodlib", "goodlib", ["1.0.0", "1.1.0", "1.2.0"])
    repo("leaf/leaf", "leaf", ["1.0.0"], leafRequires)
    packageList()

  proc project(name: string, requires: openArray[string]): string =
    result = base / name
    createDir(result)
    var nimble = "version = \"0.1.0\"\nauthor = \"t\"\ndescription = \"t\"\nlicense = \"MIT\"\n"
    for req in requires:
      nimble &= "requires \"" & req & "\"\n"
    writeFile(result / name & ".nimble", nimble)

  proc nimble(dir: string, args: varargs[string]): tuple[output: string, exitCode: int] =
    let repos = base.replace('\\', '/') & "/repos/"
    let params = strip(getEnv("GIT_CONFIG_PARAMETERS") &
      " 'url." & repos & ".insteadOf=https://example.invalid/'")
    # Run the way people do, without the `--global` that `execNimble` adds.
    var cmd = @[nimblePath, "--noColor", "--info", "-y", "--nimbleDir:" & nimbleDir] & @args
    withEnvVar("GIT_CONFIG_PARAMETERS", params):
      result = execCmdEx(cmd.mapIt(it.quoteShell).join(" "), workingDir = dir)
    checkpoint cmd.join(" ")
    checkpoint result.output

  proc setInstalledSource(url: string) =
    # Windows only expands wildcards in the final path component.
    let dirs = toSeq(walkDirs(nimbleDir / "pkgs2" / "goodlib-*"))
    doAssert dirs.len > 0, "goodlib must be installed before changing its source"
    for dir in dirs:
      let meta = dir / "nimblemeta.json"
      var json = parseFile(meta)
      json["metaData"]["url"] = %url
      writeFile(meta, $json)

  test "a dependency's URL requirement for a listed package's name is reported":
    setUp(other & " >= 1.0.0")
    let (output, exitCode) = nimble(project("app", ["goodlib >= 1.0.0", "leaf >= 1.0.0"]), "install")
    check exitCode == QuitSuccess
    check ("goodlib comes from " & other & " (required by leaf 1.0.0), " &
           "but the package list has it at " & listed) in output
    check "To keep using that repository, add requires \"" & other & "\" to app.nimble." in output

  test "the root package may take a listed package's name from another repository":
    setUp(other & " >= 1.0.0")
    let (output, exitCode) = nimble(project("app", [other & " >= 1.0.0", "leaf >= 1.0.0"]), "install")
    check exitCode == QuitSuccess
    check "the package list has it at" notin output

  test "a URL requirement for the listed repository is not reported":
    setUp(listed & " >= 1.0.0")
    let (output, exitCode) = nimble(project("app", ["goodlib >= 1.0.0", "leaf >= 1.0.0"]), "install")
    check exitCode == QuitSuccess
    check "the package list has it at" notin output

  test "an installed package from another repository is reported":
    setUp(other & " >= 1.0.0")
    check nimble(project("app", ["goodlib >= 1.0.0", "leaf >= 1.0.0"]), "install").exitCode == QuitSuccess
    let (output, exitCode) = nimble(project("other_app", ["goodlib >= 1.0.0"]), "install")
    check exitCode == QuitSuccess
    check "goodlib 1.2.0 in " in output
    check ("was installed from " & other & ", but the package list has it at " & listed) in output
    check "To keep using that repository, add requires \"" & other & "\" to other_app.nimble." in output

  test "a package installed from its listed URL, as git rewrites it, is not reported":
    # A clone's remote has the URL as git's `url.insteadOf` rewrote it, and a
    # package installed by name can keep that one.
    setUp(other & " >= 1.0.0")
    check nimble(project("app", ["goodlib >= 1.0.0"]), "install").exitCode == QuitSuccess
    setInstalledSource(base.replace('\\', '/') & "/repos/good/goodlib")
    let (output, exitCode) = nimble(project("other_app", ["goodlib >= 1.0.0"]), "install")
    check exitCode == QuitSuccess
    check "goodlib 1.1.0 in " notin output

  test "SSH sources distinguish the listed repository from other repositories":
    setUp("goodlib >= 1.0.0")
    require nimble(project("app", ["goodlib >= 1.0.0"]), "install").exitCode == QuitSuccess
    let app = project("other_app", ["goodlib >= 1.0.0"])
    # Only HTTPS is rewritten by the fixture. The SSH URLs must compare by
    # repository identity, without contacting an SSH server.
    for (source, shouldWarn) in [
        ("ssh://git@example.invalid/good/goodlib.git", false),
        ("ssh://git@example.invalid:22/good/goodlib.git", false),
        ("git@example.invalid:good/goodlib.git", false),
        ("git@example.invalid:/good/goodlib.git", false),
        ("example.invalid:good/goodlib.git", false),
        ("git-user@example.invalid:good/goodlib.git", false),
        ("ssh://git@example.invalid/other/goodlib.git", true),
        ("git@example.invalid:other/goodlib.git", true),
        ("ssh://git@another.invalid/good/goodlib.git", true),
        ("ssh://git@example.invalid:2222/good/goodlib.git", true)]:
      checkpoint source
      setInstalledSource(source)
      let (output, exitCode) = nimble(app, "install", "--offline")
      check exitCode == QuitSuccess
      check ("the package list has it at" in output) == shouldWarn

  test "a retained lock source takes precedence over a dependency's URL":
    setUp("goodlib >= 1.0.0")
    let app = project("app", ["goodlib >= 1.0.0", "leaf >= 1.0.0"])
    # Locking stores sync state in the root project's VCS directory.
    git(app, "init", "-q")
    git(app, "add", "app.nimble")
    git(app, "commit", "-q", "-m", "initial")
    require nimble(app, "lock").exitCode == QuitSuccess
    let pinned = parseFile(app / "nimble.lock")["packages"]["goodlib"]

    # Updating leaf discovers its fork requirement, but goodlib keeps the
    # root's pin. Remove the installed copy to exercise the download path.
    repo("leaf/leaf", "leaf", ["1.1.0"], other & " >= 1.0.0")
    let installed = toSeq(walkDirs(nimbleDir / "pkgs2" / "goodlib-*"))
    require installed.len > 0
    for dir in installed:
      removeDir(dir)
    let (output, exitCode) = nimble(app, "lock", "leaf", "--refresh")
    require exitCode == QuitSuccess
    check "the package list has it at" notin output
    let locked = parseFile(app / "nimble.lock")["packages"]
    check locked["leaf"]["version"].getStr == "1.1.0"
    for field in ["version", "url", "vcsRevision"]:
      check locked["goodlib"][field] == pinned[field]
    let reinstalled = toSeq(walkDirs(nimbleDir / "pkgs2" / "goodlib-*"))
    require reinstalled.len == 1
    let moduleFile = reinstalled[0] / "goodlib.nim"
    require fileExists(moduleFile)
    check "good/goodlib 1.1.0" in readFile(moduleFile)

  test "installing a package whose repository has another name is reported":
    setUp(other & " >= 1.0.0")
    let (output, exitCode) = nimble(base, "install", "handy")
    check exitCode == QuitSuccess
    check "The repository of handy has the package goodlib, so it is installed as goodlib. " &
          "This will become an error in future versions." in output

  proc listedAs(name, url: string) =
    ## Points the package list's `name` at `url`.
    let file = nimbleDir / "packages_official.json"
    let list = parseFile(file)
    for entry in list.elems:
      if entry["name"].getStr == name:
        entry["url"] = %url
    writeFile(file, $list)

  proc installedFrom(url: string): seq[string] =
    ## The installed packages that came from `url`.
    for dir in walkDirs(nimbleDir / "pkgs2" / "*"):
      let meta = dir / "nimblemeta.json"
      if fileExists(meta) and parseFile(meta)["metaData"]["url"].getStr == url:
        result.add dir.extractFilename

  const otherPackage = "The package list has handy at " & other &
    ", but that repository has the package goodlib. To use it, require it by its URL: " &
    "requires \"" & other & "\""

  test "a listed name whose repository has another package is not installed":
    setUp("")
    let (output, exitCode) = nimble(project("app", ["handy >= 1.0.0"]), "install")
    check exitCode != QuitSuccess
    check otherPackage in output
    check installedFrom(other).len == 0

  test "a dependency's requirement for a listed name whose repository has another package":
    # The root needs the listed goodlib too: none of the other repository's
    # versions may stand in for it.
    setUp("handy >= 1.0.0")
    let (output, exitCode) = nimble(project("app", ["goodlib >= 1.0.0", "leaf >= 1.0.0"]), "install")
    check exitCode != QuitSuccess
    check otherPackage in output
    check installedFrom(other).len == 0

  test "a version whose nimble file has another package is not installed":
    # The newest version is handy, the one the solution needs is goodlib.
    setUp("handy < 1.1.0")
    let renamed = "https://example.invalid/renamed/handy"
    repo("renamed/handy", "goodlib", ["1.0.0"])
    for file in ["goodlib.nimble", "goodlib.nim"]:
      removeFile(base / "repos" / "renamed" / "handy" / file)
    repo("renamed/handy", "handy", ["1.1.0"])
    listedAs("handy", renamed)
    let (output, exitCode) = nimble(project("app", ["handy >= 1.0.0", "leaf >= 1.0.0"]), "install")
    check exitCode != QuitSuccess
    check ("The package list has handy at " & renamed &
           ", but that repository has the package goodlib.") in output
    check installedFrom(renamed).len == 0

  test "a renamed package's old name in the package list still resolves":
    setUp("")
    let file = nimbleDir / "packages_official.json"
    let list = parseFile(file)
    list.add %*{"name": "oldgood", "alias": "goodlib"}
    writeFile(file, $list)
    check nimble(project("app", ["oldgood >= 1.0.0"]), "install").exitCode == QuitSuccess
    check installedFrom(listed).len == 1
