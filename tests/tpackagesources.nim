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
    let (output, code) = execCmdEx("git -C " & dir.quoteShell & " " & @args.join(" "))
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
      " 'url." & repos & ".insteadOf=https://example.invalid/'" &
      " 'user.email=t@t' 'user.name=t'")
    # Run the way people do, without the `--global` that `execNimble` adds.
    var cmd = @[nimblePath, "--noColor", "--info", "-y", "--nimbleDir:" & nimbleDir] & @args
    withEnvVar("GIT_CONFIG_PARAMETERS", params):
      result = execCmdEx(cmd.mapIt(it.quoteShell).join(" "), workingDir = dir)
    checkpoint cmd.join(" ")
    checkpoint result.output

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
    for meta in walkPattern(nimbleDir / "pkgs2" / "goodlib-*" / "nimblemeta.json"):
      var json = parseFile(meta)
      json["metaData"]["url"] = %(base.replace('\\', '/') & "/repos/good/goodlib")
      writeFile(meta, $json)
    let (output, exitCode) = nimble(project("other_app", ["goodlib >= 1.0.0"]), "install")
    check exitCode == QuitSuccess
    check "goodlib 1.1.0 in " notin output

  test "installing a package whose repository has another name is reported":
    setUp(other & " >= 1.0.0")
    let (output, exitCode) = nimble(base, "install", "handy")
    check exitCode == QuitSuccess
    check "The repository of handy has the package goodlib, so it is installed as goodlib. " &
          "This will become an error in future versions." in output
