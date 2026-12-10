import std/[unittest, os]
import ide/toolchain

suite "toolchain":
  test "toolExe(\"nim\") returns an existing executable":
    let exe = toolExe("nim")
    check exe.len > 0
    check fileExists(exe)

  test "nimLibPath() returns an existing directory containing system.nim":
    let lib = nimLibPath()
    check lib.len > 0
    check dirExists(lib)
    check fileExists(lib / "system.nim")

  test "resolveNimExe resolves bare nim to the real binary":
    let expected = toolExe("nim")
    check expected.len > 0
    check resolveNimExe("nim") == expected
    check resolveNimExe("nim.exe") == expected

  test "resolveNimExe leaves custom paths untouched":
    check resolveNimExe("/custom/path/nim") == "/custom/path/nim"
    check resolveNimExe("./local/nim") == "./local/nim"
    check resolveNimExe("") == ""

  test "resetToolchainCache clears cache and re-resolves":
    let firstExe = toolExe("nim")
    let firstLib = nimLibPath()
    resetToolchainCache()
    check toolExe("nim") == firstExe
    check nimLibPath() == firstLib
