# Tests for the vnext build/install refactor
# Tests that packages are built in a temp directory and only necessary files are installed

{.used.}

import unittest, os, osproc, strutils
import testscommon
from nimblepkg/common import cd

suite "Build/Install refactor":
  setup:
    # Clean up nimbleDir before each test
    removeDir(installDir)
    createDir(installDir)

  test "package with installDirs installs only whitelisted directories":
    cd "buildInstall/pkgWithInstallDirs":
      let (_, exitCode) = execNimbleYes("install")
      check exitCode == QuitSuccess

      # Find the installed package directory
      var installedDir = ""
      for kind, path in walkDir(pkgsDir):
        if kind == pcDir and "pkgWithInstallDirs" in path:
          installedDir = path
          break

      check installedDir.len > 0

      # Check that installDirs content is installed
      check dirExists(installedDir / "extra")
      check fileExists(installedDir / "extra" / "data.txt")

      # Check that the binary is installed
      check fileExists(installedDir / "pkgWithInstallDirs") or
            fileExists(installedDir / "pkgWithInstallDirs.exe")

      # Check that .nimble file is installed
      check fileExists(installedDir / "pkgWithInstallDirs.nimble")

  test "installDirs and installFiles named after the package are copied once (#608)":
    # Without a srcDir, nimble adds the directory and the module named after
    # the package to installDirs and installFiles. When the .nimble file
    # already lists them, they were added a second time and every file in
    # them was copied twice.
    cd "buildInstall/sameNameDir":
      let (output, exitCode) = execNimbleYes("--verbose", "install")
      check exitCode == QuitSuccess

      proc timesCopied(file: string): int =
        for line in output.splitLines:
          if "Copying" in line and line.endsWith(DirSep & file):
            inc result

      check timesCopied("sameNameDir" / "helper.nim") == 1
      check timesCopied("sameNameDir.nim") == 1

  test "package with skipDirs does not install skipped directories":
    cd "buildInstall/pkgWithSkipDirs":
      let (_, exitCode) = execNimbleYes("install")
      check exitCode == QuitSuccess

      # Find the installed package directory
      var installedDir = ""
      for kind, path in walkDir(pkgsDir):
        if kind == pcDir and "pkgWithSkipDirs" in path:
          installedDir = path
          break

      check installedDir.len > 0

      # Check that skipDirs content is NOT installed
      check not dirExists(installedDir / "internal")

      # Check that tests/ is NOT installed (skipped by default)
      check not dirExists(installedDir / "tests")

      # Check that the binary is installed
      check fileExists(installedDir / "pkgWithSkipDirs") or
            fileExists(installedDir / "pkgWithSkipDirs.exe")

      # Check that srcDir content is installed (flattened to root)
      check fileExists(installedDir / "pkgWithSkipDirs.nim")

  test "buildtemp directory is cleaned up after install":
    cd "buildInstall/pkgWithSkipDirs":
      let (_, exitCode) = execNimbleYes("install")
      check exitCode == QuitSuccess

      # Check that buildtemp is empty or doesn't exist
      let buildTempDir = installDir / "buildtemp"
      if dirExists(buildTempDir):
        var hasDirs = false
        for kind, path in walkDir(buildTempDir):
          hasDirs = true
          break
        check not hasDirs  # buildtemp should be empty

  test "installed binaries are executable":
    cd "buildInstall/pkgWithSkipDirs":
      let (_, exitCode) = execNimbleYes("install")
      check exitCode == QuitSuccess

      # Try to run the binary
      let (binOutput, binExitCode) = execBin("pkgWithSkipDirs")
      check binExitCode == QuitSuccess
      check "Hello from pkgWithSkipDirs!" in binOutput

  test "build and run make a debug build unless asked otherwise, install a release one":
    # As documented: `build` and `run` pass only the user's flags to Nim, while
    # `install` builds in release mode.
    cd "buildInstall/pkgBuildMode":
      let binary = getCurrentDir() / "pkgBuildMode".addFileExt(ExeExt)
      defer: removeFile(binary)
      check execNimbleYes("build").exitCode == QuitSuccess
      check execCmdEx(binary.quoteShell).output.strip == "debug build"
      check execNimbleYes("build", "-d:release").exitCode == QuitSuccess
      check execCmdEx(binary.quoteShell).output.strip == "release build"
      let (output, exitCode) = execNimbleYes("run")
      check exitCode == QuitSuccess
      check "debug build" in output
      check execNimbleYes("install").exitCode == QuitSuccess
      check execBin("pkgBuildMode").output.strip == "release build"

  test "non-binary packages skip buildtemp":
    cd "buildInstall/pkgNoBinary":
      # Use --verbose to see buildtemp messages
      let (output, exitCode) = execNimbleYes("--verbose", "install")
      check exitCode == QuitSuccess

      # Verify buildtemp was NOT used
      check "Using buildtemp for pkgNoBinary" notin output

      # Find the installed package directory
      var installedDir = ""
      for kind, path in walkDir(pkgsDir):
        if kind == pcDir and "pkgNoBinary" in path:
          installedDir = path
          break

      check installedDir.len > 0
      check fileExists(installedDir / "pkgNoBinary.nim")
      check fileExists(installedDir / "pkgNoBinary.nimble")

  test "before-install hook uses buildtemp":
    cd "buildInstall/pkgWithHook":
      # Use --verbose to see buildtemp messages
      let (output, exitCode) = execNimbleYes("--verbose", "install")
      check exitCode == QuitSuccess

      # Verify buildtemp was used (verbose message)
      check "Using buildtemp for pkgWithHook" in output
      check "before-install hook: true" in output

      # Check that the before-install hook was executed
      check "HOOK_EXECUTED: before-install hook ran successfully" in output
      # Check that the after-install hook was also executed
      check "HOOK_EXECUTED: after-install hook ran successfully" in output

      # Verify the package was installed correctly
      var installedDir = ""
      for kind, path in walkDir(pkgsDir):
        if kind == pcDir and "pkgWithHook" in path:
          installedDir = path
          break

      check installedDir.len > 0
      check fileExists(installedDir / "pkgWithHook.nim")
      check fileExists(installedDir / "pkgWithHook.nimble")

  test "after-install-only hook skips buildtemp":
    cd "buildInstall/pkgWithAfterHookOnly":
      # Use --verbose to see buildtemp messages
      let (output, exitCode) = execNimbleYes("--verbose", "install")
      check exitCode == QuitSuccess

      # Verify buildtemp was NOT used (no before-install hook)
      check "Using buildtemp for pkgWithAfterHookOnly" notin output

      # Check that the after-install hook was executed
      check "HOOK_EXECUTED: after-install hook ran successfully" in output

      # Find the installed package directory
      var installedDir = ""
      for kind, path in walkDir(pkgsDir):
        if kind == pcDir and "pkgWithAfterHookOnly" in path:
          installedDir = path
          break

      check installedDir.len > 0
      check fileExists(installedDir / "pkgWithAfterHookOnly.nim")
      check fileExists(installedDir / "pkgWithAfterHookOnly.nimble")

  test "conditional before-install hook uses buildtemp":
    cd "buildInstall/pkgWithConditionalHook":
      # Use --verbose to see buildtemp messages
      let (output, exitCode) = execNimbleYes("--verbose", "install")
      check exitCode == QuitSuccess

      # Verify buildtemp was used (declarative parser detected the hook in when block)
      check "Using buildtemp for pkgWithConditionalHook" in output
      check "before-install hook: true" in output

      # Check that the conditional before-install hook was executed
      check "HOOK_EXECUTED: conditional before-install hook ran successfully" in output
      # Check that the after-install hook was also executed
      check "HOOK_EXECUTED: after-install hook ran successfully" in output

      # Verify the package was installed correctly
      var installedDir = ""
      for kind, path in walkDir(pkgsDir):
        if kind == pcDir and "pkgWithConditionalHook" in path:
          installedDir = path
          break

      check installedDir.len > 0
      check fileExists(installedDir / "pkgWithConditionalHook.nim")
      check fileExists(installedDir / "pkgWithConditionalHook.nimble")

  test "binary packages use buildtemp":
    cd "buildInstall/pkgWithSkipDirs":
      # Use --verbose to see buildtemp messages
      let (output, exitCode) = execNimbleYes("--verbose", "install")
      check exitCode == QuitSuccess

      # Verify buildtemp was used for binary package
      check "Using buildtemp for pkgWithSkipDirs" in output
      check "binaries: true" in output

  test "package with state-modifying ops installs successfully":
    cd "buildInstall/pkgWithStateOps":
      # Clean up before test
      removeDir("generated_dir")

      let (_, exitCode) = execNimbleYes("install")
      check exitCode == QuitSuccess

      # Verify the package was installed correctly
      var installedDir = ""
      for kind, path in walkDir(pkgsDir):
        if kind == pcDir and "pkgWithStateOps" in path:
          installedDir = path
          break

      check installedDir.len > 0
      check fileExists(installedDir / "pkgWithStateOps.nim")
      check fileExists(installedDir / "pkgWithStateOps.nimble")

      # Clean up generated_dir created by the VM parser for local packages.
      # For local packages the VM parser runs in-place (expected behavior).
      # The temp dir protection applies to pkgcache packages only.
      removeDir("generated_dir")

  test "-g flag installs globally, not to nimbledeps":
    cd "buildInstall/pkgNoBinary":
      # Ensure clean state
      removeDir("nimbledeps")

      # Install packagea with -g from a project directory
      let (_, exitCode1) = execNimbleYes("-g", "install", pkgAUrl)
      check exitCode1 == QuitSuccess

      # Package should be in the global install dir (pkgsDir)
      var foundInGlobal = false
      for kind, path in walkDir(pkgsDir):
        if kind == pcDir and "packagea" in path.toLower:
          foundInGlobal = true
          break
      check foundInGlobal

      # Package should NOT be in nimbledeps
      check not dirExists("nimbledeps" / "pkgs2")

  test "without -g flag installs to nimbledeps in local mode":
    cd "buildInstall/pkgNoBinary":
      # Create nimbledeps so localdeps mode activates
      createDir("nimbledeps")

      # Install packagea with -l (local mode) - no -g
      let (_, exitCode2) = execNimbleYes("-l", "install", pkgAUrl)
      check exitCode2 == QuitSuccess

      # Package should be in nimbledeps
      var foundInLocal = false
      if dirExists("nimbledeps" / "pkgs2"):
        for kind, path in walkDir("nimbledeps" / "pkgs2"):
          if kind == pcDir and "packagea" in path.toLower:
            foundInLocal = true
            break
      check foundInLocal

      # Clean up
      removeDir("nimbledeps")

  test "special versions do not have # in directory names":
    # Install a package with an explicit special version (#head)
    # This test verifies our fix strips # from directory names
    let (_, exitCode) = execNimbleYes("install", "https://github.com/jmgomez/packagebin2.git@#head")
    check exitCode == QuitSuccess

    proc checkNoPoundInDirs(baseDir: string): bool =
      if not dirExists(baseDir):
        return true
      for kind, path in walkDir(baseDir):
        if '#' in path:
          echo "Found # in path: ", path
          return false
        if kind == pcDir:
          if not checkNoPoundInDirs(path):
            return false
      return true

    let pkgCacheDir = installDir / "pkgcache"
    check checkNoPoundInDirs(pkgCacheDir)

    let buildTempDir = installDir / "buildtemp"
    check checkNoPoundInDirs(buildTempDir)

    check checkNoPoundInDirs(pkgsDir)

    # Verify a package was installed and no directory contains '#'
    var foundPackage = false
    for kind, path in walkDir(pkgsDir):
      if kind == pcDir and "packagebin2" in path.toLowerAscii:
        foundPackage = true
        check '#' notin path
        break
    check foundPackage

  test "before-install hook with git submodules copies empty directories":
    # Test for issue where empty .git directories weren't copied to buildtemp,
    # causing before-install hooks that use git (like libbacktrace) to fail
    let tempDir = getTempDir() / "nimble_test_install"
    removeDir(tempDir)
    createDir(tempDir)
    defer: removeDir(tempDir)

    cd tempDir:
      # Install libbacktrace which has a before-install hook that runs git submodule
      let (output, exitCode) = execNimbleYes("install", "libbacktrace")
      check exitCode == QuitSuccess
      check output.contains("libbacktrace installed successfully")

      # Verify it's in pkgs2
      var found = false
      for kind, path in walkDir(pkgsDir):
        if kind == pcDir and "libbacktrace" in path:
          found = true
          break
      check found

  test "submodules are fetched in buildtemp not pkgcache":
    # Test for issue #1592: submodule update was running directly on pkgcache,
    # mutating shared state. If the submodule fetch fails, the cache is left
    # in a broken state requiring manual rm -rf to fix.
    let tempDir = getTempDir() / "nimble_test_submodule_cache"
    removeDir(tempDir)
    createDir(tempDir)
    defer: removeDir(tempDir)

    cd tempDir:
      let (_, exitCode) = execNimbleYes("install", "libbacktrace")
      check exitCode == QuitSuccess

      # Verify pkgcache does NOT contain populated submodule directories.
      # Submodules should only be fetched in buildtemp, not in the shared cache.
      let pkgCacheDir = installDir / "pkgcache"
      var cacheDir = ""
      for kind, path in walkDir(pkgCacheDir):
        if kind == pcDir and "libbacktrace" in path:
          cacheDir = path
          break
      check cacheDir.len > 0
      # The submodule directory should exist (from the clone) but be empty
      # (submodules not fetched in cache)
      if dirExists(cacheDir / "vendor" / "libbacktrace-upstream"):
        var hasContent = false
        for kind, path in walkDir(cacheDir / "vendor" / "libbacktrace-upstream"):
          hasContent = true
          break
        check not hasContent

  test "installing a root builds a binary dependency with a symlinked file (#1730)":
    # Regression test for issue #1730. The root package (buildInstall/symlinkroot)
    # depends on a binary package, https://github.com/jmgomez/symlink_dep, whose
    # binary imports a module through a symlink (src/shared.nim -> realmod/shared.nim).
    # Installing the root builds that dependency in buildtemp; if symlinked files
    # are not copied there, the build fails with "cannot open file: shared".
    when defined(windows):
      # git does not preserve symlinks on Windows by default, so the fixture
      # repository can't reproduce the symlink condition there.
      skip()
    else:
      cd "buildInstall/symlinkroot":
        let (output, exitCode) = execNimbleYes("install")
        check exitCode == QuitSuccess
        check not output.contains("cannot open file")

  test "rebuilding with a commit-pinned dependency finds its sources (#1752)":
    # Regression test for issue #1752. A commit-pinned (special version)
    # dependency is installed into pkgs2 on the first build. On the second build
    # the SAT solver cannot match the special constraint against the cached
    # normal version, so the dependency is re-routed through the install path,
    # where packageExists read it back with the wrong package source (psLocal
    # instead of psInstalled). getRealDir() then appended srcDir to its --path,
    # pointing at a non-existent subdirectory, and the build failed with
    # "cannot open file: uirelays". The build must succeed on every run.
    cd "buildInstall/commitpinnedbuild":
      let (output1, exitCode1) = execNimbleYes("build")
      check exitCode1 == QuitSuccess
      check not output1.contains("cannot open file")

      # Second build re-uses the cached, installed dependency: this is what used
      # to fail before the fix.
      let (output2, exitCode2) = execNimbleYes("build")
      check exitCode2 == QuitSuccess
      check not output2.contains("cannot open file")
