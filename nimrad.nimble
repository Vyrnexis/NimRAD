# Package

# Development version: numeric because nimble cannot read back "0.15.0-dev".
version       = "0.14.99"
author        = "Vyrnexis"
description   = "A Delphi 7-style IDE for building nimvcl applications"
license       = "MIT"
srcDir        = "src"
bin           = @["nimrad"]

# Dependencies

requires "nim >= 2.4.0"
# nimvcl brings in the SDL3 binding itself. A version range, not a #tag:
# nimble 0.22 leaves a #tag dependency off the compiler path when it is already installed. During development a sibling
# checkout (../nimvcl) is preferred, see config.nims. Capped below the next minor
# version: nimvcl is pre-1.0, so a minor release may break the IDE (as 0.7 did
# for every NimRAD before 0.9), and an uncapped range would make this release
# unbuildable then.
requires "nimvcl >= 0.11.5 & < 0.12.0"

task test, "Run the test suite headless":
  exec "bash scripts/test.sh"

task genindex, "Regenerate src/ide/symbolindex.nim from the nimvcl sources":
  exec "nim r --hints:off scripts/gen_symbolindex.nim > src/ide/symbolindex.nim.tmp"
  exec "mv src/ide/symbolindex.nim.tmp src/ide/symbolindex.nim"
