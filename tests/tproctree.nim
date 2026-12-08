## Unit tests for `PipedChild` and `startChildPiped` (LSP stdio JSON-RPC transport).
import std/[unittest, os, tempfiles]
when defined(posix): import std/[strutils, times]
import ide/proctree

when defined(posix):
  proc readAllOut(c: var PipedChild): string =
    var buf = newString(4096)
    while true:
      let n = c.readSome(buf)
      if n <= 0: break
      result.add buf[0 ..< n]

  proc readUntil(c: var PipedChild, needle: string): string =
    var buf = newString(1024)
    while needle notin result:
      let n = c.readSome(buf)
      if n <= 0: break
      result.add buf[0 ..< n]

suite "startChildPiped":
  let dir = createTempDir("nimrad-proctree-", "")
  defer:
    shutdownProctree()
    removeDir dir

  test "raises OSError for missing executable":
    expect OSError:
      discard startChildPiped(dir / "does-not-exist-xyz", @[], "")

  when defined(posix):
    test "stdin write and stdout echo roundtrip":
      var c = startChildPiped("/bin/sh",
        @["-c", "while IFS= read -r line; do printf 'echo:%s\\n' \"$line\"; done"],
        "")
      check c.pid > 0
      check c.writeAll("first\n")
      check readUntil(c, "echo:first\n") == "echo:first\n"
      check c.writeAll("second\n")
      check readUntil(c, "echo:second\n") == "echo:second\n"
      # closeStdin is idempotent and closes write end cleanly
      c.closeStdin()
      c.closeStdin()
      check not c.writeAll("after-close\n")
      var buf = newString(64)
      check c.readSome(buf) == 0
      check c.waitChild() == 0

    test "LSP framed payload passes cleanly through stdin/stdout":
      let body = """{"jsonrpc":"2.0","id":1,"method":"initialize"}"""
      let frame = "Content-Length: " & $body.len & "\r\n\r\n" & body
      var c = startChildPiped("/bin/cat", @[], "")
      check c.writeAll(frame)
      c.closeStdin()
      check readAllOut(c) == frame
      check c.waitChild() == 0

    test "stderr does not pollute stdout when stderrLog is empty":
      var c = startChildPiped("/bin/sh",
        @["-c", "echo 'verbose-lsp-debug' >&2; printf 'clean-stdout\\n'; echo 'more-err' >&2"],
        "")
      let got = readAllOut(c)
      check got == "clean-stdout\n"
      check "verbose-lsp-debug" notin got
      check "more-err" notin got
      check c.waitChild() == 0

    test "stderr is redirected to stderrLog without polluting stdout":
      let logPath = dir / "lsp-stderr.log"
      var c = startChildPiped("/bin/sh",
        @["-c", "echo 'err-line-1' >&2; printf 'out-line-1\\n'; echo 'err-line-2' >&2"],
        "",
        stderrLog = logPath)
      let got = readAllOut(c)
      check got == "out-line-1\n"
      check c.waitChild() == 0
      check fileExists(logPath)
      let logged = readFile(logPath)
      check "err-line-1" in logged
      check "err-line-2" in logged
      check "out-line-1" notin logged

    test "writeAll returns false on broken pipe without killing parent":
      var c = startChildPiped("/bin/sh", @["-c", "exit 0"], "")
      c.waitExited()
      check not c.writeAll("broken-pipe-data\n")
      check c.waitChild() == 0

    test "workDir is respected":
      var c = startChildPiped("/bin/sh", @["-c", "pwd"], dir)
      let got = readAllOut(c).strip()
      check c.waitChild() == 0
      check expandFilename(got) == expandFilename(dir)

    test "killTree terminates sleeping child and descendant cleanly":
      # Descendant `sleep 60` inherits stdout; if killTree only killed the direct
      # shell, readAllOut would block for 60 seconds instead of hitting EOF.
      var c = startChildPiped("/bin/sh",
        @["-c", "sleep 60 & echo ready; wait"],
        "")
      check "ready\n" in readUntil(c, "ready\n")
      let t0 = epochTime()
      killTree(c)
      # Reading remaining stdout must reach EOF once the process group dies.
      discard readAllOut(c)
      c.waitExited()
      let code = c.waitChild()
      let elapsed = epochTime() - t0
      check code != 0
      check elapsed < 5.0
      # closePipes is idempotent even after waitChild
      c.closePipes()
      c.closePipes()
