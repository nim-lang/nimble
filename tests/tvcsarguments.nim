# Copyright (C) the Nimble contributors. All rights reserved.
# BSD License. Look at license.txt for more info.

{.used.}

import unittest, os, strformat, chronos
import nimblepkg/[common, download, options, packageinfotypes, tools, sha1hashes,
                  paths, vcstools]

# URLs and refs come from package lists, lock files and other packages'
# requirements. Malicious inputs must not run commands or be read as options;
# legitimate paths containing spaces must still work.
suite "URLs and refs reach git and hg only as arguments":
  let
    tmpDir = getTempDir() / "nimble vcs arguments"
    marker = tmpDir / "ran"
    gitRepo = tmpDir / "gitrepo"

  setup:
    removeDir tmpDir
    createDir tmpDir
    tryDoCmdEx(&"git init -q {gitRepo.quoteShell}")
    writeFile(gitRepo / "pkg.nimble", "version = \"1.0.0\"\n")
    tryDoCmdEx(&"git -C {gitRepo.quoteShell} add pkg.nimble")
    tryDoCmdEx(&"git -c user.name=t -c user.email=t@t -C {gitRepo.quoteShell} " &
               "commit -q -m one")

  teardown:
    removeDir tmpDir

  test "a URL is not run by the shell when listing remote tags":
    let separator = when defined(windows): " & " else: "; "
    let url = tmpDir / "missing" & separator & "echo injected > " & marker.quoteShell
    expect NimbleError:
      discard getTagsListRemote(url, DownloadMethod.git)
    expect NimbleError:
      discard waitFor getTagsListRemoteAsync(url, DownloadMethod.git)
    check not fileExists(marker)

  test "a URL or ref without spaces is not run by the shell":
    # `echo.>ran` creates `ran` in the current directory on any shell.
    let injected = "missing&echo.>ran"
    createDir tmpDir / "work"
    cd tmpDir / "work":
      expect NimbleError:
        discard waitFor getTagsListRemoteAsync(injected, DownloadMethod.git)
      expect NimbleError:
        waitFor doCloneAsync(DownloadMethod.git, injected, tmpDir / "clone",
                             options = initOptions())
      check not waitFor doCheckoutAsync(DownloadMethod.git, gitRepo, injected,
                                        initOptions())
      check not fileExists("ran")

  test "a URL is not read as a git option":
    # git runs `--upload-pack` through a shell for the repository named next.
    let url = &"--upload-pack=echo injected > {marker.quoteShell};git-upload-pack"
    expect NimbleError:
      discard getRevision(url, gitRepo)
    # Read as an option, the clone would go to `gitrepo` in the current dir.
    createDir tmpDir / "work"
    cd tmpDir / "work":
      expect NimbleError:
        waitFor doCloneAsync(DownloadMethod.git, url, gitRepo,
                             options = initOptions())
    check not fileExists(marker)

  test "a URL is not read as an hg option":
    if findExe("hg") == "":
      skip()
    else:
      let url = &"--config=hooks.pre-clone=echo injected > {marker.quoteShell}"
      expect NimbleError:
        waitFor doCloneAsync(DownloadMethod.hg, url, tmpDir / "clone",
                             options = initOptions())
      check not fileExists(marker)

  test "a ref is not read as an hg option on checkout":
    if findExe("hg") == "":
      skip()
    else:
      let hgRepo = tmpDir / "hgrepo"
      tryDoCmdEx(&"hg init {hgRepo.quoteShell}")
      writeFile(hgRepo / "a", "")
      tryDoCmdEx(&"hg --cwd {hgRepo.quoteShell} commit -q -A -u t -m one")
      let options = initOptions()
      let reference = &"--config=hooks.preupdate=echo injected > {marker.quoteShell}"
      check not doCheckout(DownloadMethod.hg, hgRepo, reference, options)
      check not waitFor doCheckoutAsync(DownloadMethod.hg, hgRepo, reference, options)
      check not fileExists(marker)

  test "a tag is not read as a git option":
    # A remote can publish any tag name, and `git show --output` writes a file.
    check not isReleaseVersionTag("--output=/tmp/x/1.0")
    let shown = tmpDir / "shown"
    expect NimbleError:
      discard gitShowFile(gitRepo, "--output=" & shown, "pkg.nimble")
    expect NimbleError:
      discard waitFor gitShowFileAsync(gitRepo, "--output=" & shown, "pkg.nimble")
    check not fileExists(shown & ":pkg.nimble")

  test "an option-like ref is rejected when listing nimble files":
    expect NimbleError:
      discard gitListNimbleFilesInCommit(gitRepo, "--help")
    expect NimbleError:
      discard waitFor gitListNimbleFilesInCommitAsync(gitRepo, "--help")

  test "a branch name is not run by the shell when syncing":
    # `nimble sync` switches to the branch that holds the locked revision, and
    # the remote names its branches: git allows `$`, `(` and `)` in them.
    let branch = "x$(touch${IFS}ran)"
    tryDoCmdEx(&"git -C {gitRepo.quoteShell} branch {branch.quoteShell}")
    let clone = tmpDir / "clone"
    tryDoCmdEx(&"git clone -q {gitRepo.quoteShell} {clone.quoteShell}")
    let remoteBranch = "origin/" & branch
    # A command in the name would run in the current directory.
    createDir tmpDir / "work"
    cd tmpDir / "work":
      check getLocalBranchesTrackingRemoteBranch(clone, remoteBranch).len == 0
      check not fileExists("ran")
      fastForwardMerge(clone, remoteBranch, branch)
      switchBranch(clone, branch)
      check getCurrentBranch(clone) == branch
      tryDoCmdEx(&"git -C {clone.quoteShell} branch -u {remoteBranch.quoteShell}")
      check getLocalBranchesTrackingRemoteBranch(clone, remoteBranch) == @[branch]
      # A second sync starts on that branch and returns to it.
      retrieveRemoteChangeSets(clone, "origin", branch)
      fastForwardMerge(clone, remoteBranch, branch)
      check getCurrentBranch(clone) == branch
      check not fileExists("ran")

  test "an option-like branch name is rejected when syncing":
    let clone = tmpDir / "clone"
    tryDoCmdEx(&"git clone -q {gitRepo.quoteShell} {clone.quoteShell}")
    let current = getCurrentBranch(clone)
    expect NimbleError:
      switchBranch(clone, "--orphan=evil")
    expect NimbleError:
      fastForwardMerge(clone, "origin/" & current, "--orphan=evil")
    expect NimbleError:
      retrieveRemoteChangeSets(clone, "origin", "--orphan=evil")
    check getCurrentBranch(clone) == current

  test "an hg branch name is not run by the shell or read as an option when syncing":
    if findExe("hg") == "":
      skip()
    else:
      let hgRepo = tmpDir / "hgrepo"
      tryDoCmdEx(&"hg init {hgRepo.quoteShell}")
      writeFile(hgRepo / "a", "")
      tryDoCmdEx(&"hg --cwd {hgRepo.quoteShell} commit -q -A -u t -m one")
      # Mercurial keeps the branch name in each commit, so its author picks it.
      let branch = "x$(touch${IFS}ran)"
      tryDoCmdEx(&"hg --cwd {hgRepo.quoteShell} branch -q {branch.quoteShell}")
      tryDoCmdEx(&"hg --cwd {hgRepo.quoteShell} commit -q -u t -m two")
      let clone = tmpDir / "hgclone"
      tryDoCmdEx(&"hg clone -q -r default {hgRepo.quoteShell} {clone.quoteShell}")
      createDir tmpDir / "work"
      cd tmpDir / "work":
        retrieveRemoteChangeSets(clone, "default", branch)
        switchBranch(clone, branch)
        check getCurrentBranch(clone) == branch
        check not fileExists("ran")
      let option = &"--config=hooks.preupdate=echo injected > {marker.quoteShell}"
      expect NimbleError:
        switchBranch(clone, option)
      expect NimbleError:
        retrieveRemoteChangeSets(clone, "default", option)
      check not fileExists(marker)

  test "Git repositories with spaces still support tags, cloning and checkout":
    tryDoCmdEx(&"git -C {gitRepo.quoteShell} tag v1.0.0")
    let options = initOptions()
    check checkUrlType(gitRepo, options) == DownloadMethod.git
    check getTagsListRemote(gitRepo, DownloadMethod.git) == @["v1.0.0"]
    check waitFor(getTagsListRemoteAsync(gitRepo, DownloadMethod.git)) == @["v1.0.0"]
    let revision = getRevision(gitRepo, "v1.0.0")
    check revision != notSetSha1Hash
    let cloneDir = tmpDir / "git clone"
    waitFor cloneSpecificRevisionAsync(DownloadMethod.git, gitRepo, cloneDir, revision, options)
    check fileExists(cloneDir / "pkg.nimble")
    check doCheckout(DownloadMethod.git, gitRepo, "v1.0.0", options)
    check waitFor doCheckoutAsync(DownloadMethod.git, gitRepo, "v1.0.0", options)
    check gitShowFile(gitRepo, "v1.0.0", "pkg.nimble") == "version = \"1.0.0\"\n"
    check waitFor(gitShowFileAsync(gitRepo, "v1.0.0", "pkg.nimble")) == "version = \"1.0.0\"\n"
    check gitListNimbleFilesInCommit(gitRepo, "v1.0.0") == @["pkg.nimble"]
    check waitFor(gitListNimbleFilesInCommitAsync(gitRepo, "v1.0.0")) == @["pkg.nimble"]

  test "Mercurial repositories with spaces still support cloning and checkout":
    if findExe("hg") == "":
      skip()
    else:
      let hgRepo = tmpDir / "hg repo"
      tryDoCmdEx(&"hg init {hgRepo.quoteShell}")
      writeFile(hgRepo / "a", "content")
      tryDoCmdEx(&"hg --cwd {hgRepo.quoteShell} commit -q -A -u t -m one")
      let options = initOptions()
      check checkUrlType(hgRepo, options) == DownloadMethod.hg
      let cloneDir = tmpDir / "hg clone"
      waitFor doCloneAsync(DownloadMethod.hg, hgRepo, cloneDir, options = options)
      check readFile(cloneDir / "a") == "content"
      check doCheckout(DownloadMethod.hg, cloneDir, "tip", options)
      check waitFor doCheckoutAsync(DownloadMethod.hg, cloneDir, "tip", options)
