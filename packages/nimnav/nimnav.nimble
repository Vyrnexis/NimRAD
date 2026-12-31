# Package

version       = "0.1.0"
author        = "Sultan Al Isaiee (@foxoman), Vyrnexis"
description   = "Reusable, zero-dependency Nim & Nimony (Nim 3) IDE navigation engine extracted from ned"
license       = "MIT"
srcDir        = "src"
skipDirs      = @["tests"]

# Dependencies — standard library only

requires "nim >= 2.2.0"

task test, "Run nimnav standalone unit tests":
  exec "nim c -r --hints:off --path:src tests/tnimnav.nim"
