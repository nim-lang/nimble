# Package

version       = "0.1.0"
author        = "Test"
description   = "Package to test whether builds are in release mode"
license       = "MIT"

srcDir        = "src"
bin           = @["pkgBuildMode"]

# Dependencies

requires "nim >= 1.6.0"
