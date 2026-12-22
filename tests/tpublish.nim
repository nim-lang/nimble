# Copyright (C) Andreas Rumpf. All rights reserved.
# BSD License. Look at license.txt for more info.

{.used.}
import std/[unittest, os, osproc, strutils, json, random, sets, sequtils]
import nimblepkg/[publish, options, packageinfo, cli]

template withEnvVar(name, value: string, body: untyped) =
  let hadOld = existsEnv(name)
  let old = getEnv(name)
  putEnv(name, value)
  try:
    body
  finally:
    if hadOld: putEnv(name, old)
    else: delEnv(name)

suite "publish":
  test "the GitHub token file is the user's only":
    when defined(windows):
      skip()
    else:
      let dir = getTempDir() / "nimble_publish_token"
      removeDir(dir)
      createDir(dir)
      defer: removeDir(dir)
      let file = dir / "github_api_token"
      const userOnly = {fpUserRead, fpUserWrite}

      saveToken(file, "secret")
      check readFile(file) == "secret"
      check getFilePermissions(file) == userOnly

      # A file written by an earlier nimble.
      writeFile(file, "earlier\n")
      setFilePermissions(file, userOnly + {fpGroupRead, fpOthersRead})
      check loadToken(file) == "earlier"
      check getFilePermissions(file) == userOnly

  test "pushes to the fork get the token from a credential helper":
    let dir = getTempDir() / "nimble_publish_helper"
    removeDir(dir)
    createDir(dir)
    defer: removeDir(dir)
    # One of the user's own helpers, which must not be the one that answers.
    let params = strip(getEnv("GIT_CONFIG_PARAMETERS") &
                       " 'credential.helper=!echo password=other'")
    var output = ""
    withEnvVar("GIT_CONFIG_PARAMETERS", params):
      withEnvVar("GIT_TERMINAL_PROMPT", "0"):
        withPushToken "tok123":
          output = execCmdEx(gitWithPushToken("credential fill"),
            workingDir = dir,
            input = "protocol=https\nhost=github.com\nusername=someone\n\n").output
    check "password=tok123" in output.splitLines

  test "pushes to the fork pass the names to git as they are":
    when defined(windows):
      skip()
    else:
      let dir = getTempDir() / "nimble_publish_push"
      removeDir(dir)
      createDir(dir / "bin")
      defer: removeDir(dir)
      # A `git` that only records its arguments, one per line.
      let argsFile = dir / "args"
      writeFile(dir / "bin" / "git", "#!/bin/sh\n" &
        "for a in \"$@\"; do printf '%s\\n' \"$a\"; done > " &
        quoteShell(argsFile) & "\n")
      setFilePermissions(dir / "bin" / "git",
                         {fpUserRead, fpUserWrite, fpUserExec})

      let user = "someone$(touch ran)"
      let branch = "add-pkg;touch ran"
      withEnvVar("PATH", dir / "bin" & PathSep & getEnv("PATH")):
        withPushToken "tok123":
          check execCmdEx(pushCmd(user, branch), workingDir = dir).exitCode == 0
      let args = readFile(argsFile).strip.splitLines
      check "https://" & user & "@github.com/" & user & "/packages" in args
      check args[^1] == branch
      check not fileExists(dir / "ran")
      check "tok123" notin args.join("\n")

  test "gatherPublishData resolves the repo URL from the local repo without any GitHub network access (#1738)":
    # The publish flow used to open the GitHub session *before* prompting the
    # user for tags, so a slow answer let the connection go stale. All the
    # information the user has to provide (repo URL + tags) is derived purely
    # from the local repository and the prompts, so it must be gatherable
    # without ever touching GitHub. This test constructs a local repo with a
    # bogus, unreachable remote to prove no network is required.
    let tmp = getTempDir() / "nimble_publish_1738"
    if dirExists(tmp): removeDir(tmp)
    createDir(tmp)
    defer: removeDir(tmp)

    let q = quoteShell(tmp)
    check execCmd("git -C " & q & " init -q") == 0
    check execCmd("git -C " & q &
      " remote add origin https://github.com/nim-lang/testpkg.git") == 0

    var p = initPackageInfo()
    p.basicInfo.name = "testpkg"
    var options = initOptions()
    # Force prompts so the tags prompt returns its default instead of blocking
    # on stdin in a non-interactive test.
    options.forcePrompts = forcePromptYes

    let old = getCurrentDir()
    setCurrentDir(tmp)
    defer: setCurrentDir(old)

    let data = gatherPublishData(p, options)
    check data.downloadMethod == "git"
    check data.url == "https://github.com/nim-lang/testpkg"

  test "a new package goes before a random package, not at the end":
    # Packages waiting to be merged that are all added at the end of
    # packages.json conflict with each other.
    proc entry(name: string): JsonNode = %*{"name": name, "url": "https://x/" & name}
    let before = %*[entry("a"), entry("b"), entry("c"), entry("d")]
    var r = initRand(1970)
    var places: HashSet[int]
    for _ in 1..50:
      var packages = before.copy
      packages.addPackage(entry("new"), r)
      let names = packages.elems.mapIt(it["name"].getStr)
      check names.len == 5
      check names[^1] != "new"
      check names.filterIt(it != "new") == @["a", "b", "c", "d"]
      places.incl names.find("new")
    check places.len > 1

  test "a new package can still go into an empty list":
    var packages = newJArray()
    var r = initRand(1)
    packages.addPackage(%*{"name": "new"}, r)
    check packages.len == 1
