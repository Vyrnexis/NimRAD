import std/[unittest, os, times, monotimes, tempfiles]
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

when defined(posix):
  proc fakeNim(dir, prefix: string, delaySecs: int) =
    ## A `nim` in `dir` whose `dump` sleeps and then names `prefix`.
    createDir dir
    createDir prefix / "bin"
    writeFile(prefix / "bin" / "nimpretty", "#!/bin/sh\n")
    setFilePermissions(prefix / "bin" / "nimpretty", {fpUserRead, fpUserWrite, fpUserExec})
    writeFile(dir / "nim", "#!/bin/sh\nsleep " & $delaySecs & "\necho '{\"prefixdir\": \"" &
              prefix & "\", \"libpath\": \"" & prefix & "/lib\"}'\n")
    setFilePermissions(dir / "nim", {fpUserRead, fpUserWrite, fpUserExec})

  suite "toolchain discovery off the UI thread":
    let root = createTempDir("nimrad-tc-", "")
    let oldPath = getEnv("PATH")
    defer:
      putEnv("PATH", oldPath)
      resetToolchainCache()
      removeDir root

    test "toolExeCached answers at once while a slow nim dump runs":
      let prefix = root / "p1"
      fakeNim(root / "bin1", prefix, 2)
      putEnv("PATH", root / "bin1" & ":" & oldPath)
      resetToolchainCache()
      let t0 = getMonoTime()
      let early = toolExeCached("nimpretty")
      check (getMonoTime() - t0).inMilliseconds < 1_500     # the dump takes 2 s
      check early != prefix / "bin" / "nimpretty"          # not discovered yet
      check toolchainWarming()
      check waitToolchain()
      check toolExeCached("nimpretty") == prefix / "bin" / "nimpretty"

    test "a discovery for a nim that was replaced is dropped":
      let slowPrefix = root / "p2"
      let newPrefix = root / "p3"
      fakeNim(root / "bin2", slowPrefix, 2)
      fakeNim(root / "bin3", newPrefix, 0)
      putEnv("PATH", root / "bin2" & ":" & oldPath)
      resetToolchainCache()
      discard toolExeCached("nimpretty")                   # starts discovery of bin2
      check toolchainWarming()
      putEnv("PATH", root / "bin3" & ":" & oldPath)         # settings changed meanwhile
      check waitToolchain()
      # the late result belongs to bin2's nim and was not stored for bin3
      check toolExe("nimpretty") == newPrefix / "bin" / "nimpretty"
      check nimLibPath() == newPrefix / "lib"
