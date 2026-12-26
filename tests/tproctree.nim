## Unit tests for `PipedChild` and `startChildPiped` (LSP stdio JSON-RPC transport).
import std/[unittest, os, tempfiles]
when defined(posix): import std/[strutils, times, posix]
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

    test "a log that cannot be opened, or is a link, does not stop the child":
      let victim = dir / "victim.txt"
      writeFile(victim, "keep me")
      createSymlink(victim, dir / "log-link")
      for log in [dir / "log-link", dir / "no-such-folder" / "log"]:
        var c = startChildPiped("/bin/sh", @["-c", "echo oops >&2; echo fine"], "", stderrLog = log)
        check readAllOut(c) == "fine\n"
        check c.waitChild() == 0
      check readFile(victim) == "keep me"
      setFilePermissions(victim, {fpUserRead, fpUserWrite, fpOthersRead})     # an old log
      var c = startChildPiped("/bin/sh", @["-c", "echo oops >&2"], "", stderrLog = victim)
      check c.waitChild() == 0
      check getFilePermissions(victim) == {fpUserRead, fpUserWrite}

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
      check elapsed < 20
      # closePipes is idempotent even after waitChild
      c.closePipes()
      c.closePipes()

suite "Child guards and runChildCapture":
  test "a default Child is inert":
    var c: Child
    var buf = newString(16)
    check c.readSome(buf) == 0
    c.waitExited()
    check c.waitChild() == -1

  when defined(posix):
    test "stdout-only capture keeps bytes and excludes diagnostics":
      let r = runChildCapture("/bin/sh", ["-c", "echo warning >&2; printf ' a\\r\\n\\000b '"],
                              "", stdoutOnly = true)
      check r.ok and r.exitCode == 0 and r.output == " a\r\n\0b "

  test "runChildCapture raises OSError for a missing executable":
    expect OSError:
      discard runChildCapture(getTempDir() / "does-not-exist-xyz", [], "")

  when defined(posix):
    test "captures merged output and the exit code":
      let r = runChildCapture("/bin/sh", ["-c", "echo out; echo err >&2; exit 3"], "")
      check r.ok
      check not r.timedOut
      check r.exitCode == 3
      check "out\n" in r.output
      check "err\n" in r.output

    test "an empty read buffer reads nothing":
      var c = startChild("/bin/sh", @["-c", "echo hi"], "")
      var empty = ""
      check c.readSome(empty) == 0
      c.waitExited()
      check c.waitChild() == 0

    test "output is capped at maxBytes and the child still ends":
      let r = runChildCapture("/bin/sh", ["-c", "yes | head -c 200000"], "",
                              maxBytes = 1000)
      check r.ok
      check r.exitCode == 0
      check r.output.len == 1000

    test "a child that never stops writing still times out":
      let t0 = epochTime()
      let r = runChildCapture("/bin/sh", ["-c", "yes"], "", timeoutMs = 300,
                              maxBytes = 4096)
      check r.timedOut
      check not r.ok
      check r.exitCode != 0
      check r.output.len <= 4096
      check epochTime() - t0 < 20

    test "a silent child times out and its tree is killed":
      let t0 = epochTime()
      let r = runChildCapture("/bin/sh", ["-c", "sleep 60 & wait"], "", timeoutMs = 300)
      check r.timedOut
      check not r.ok
      check epochTime() - t0 < 20

    test "a timeout also kills a descendant that ignores SIGTERM":
      # the leader closes stdio and dies of the SIGTERM; the grandchild traps it
      let tmp = createTempDir("nimrad-proctree-kill-", "")
      defer: removeDir tmp
      let pidFile = tmp / "grandchild.pid"
      let r = runChildCapture("/bin/sh",
        ["-c", "exec >/dev/null 2>&1; " &
               "/bin/sh -c 'trap \"\" TERM; echo $$ > \"$1\"; exec sleep 30' sh \"$1\" & " &
               "sleep 30", "sh", pidFile], "", timeoutMs = 500)
      check r.timedOut
      check r.exitCode == 128 + 15
      let grandchild = parseInt(readFile(pidFile).strip)
      proc alive(pid: int): bool =
        if posix.kill(Pid(pid), 0) != 0: return false
        when defined(linux):       # a zombie waiting for init is already dead
          try: result = " Z " notin readFile("/proc/" & $pid & "/stat")
          except IOError: result = false
        else:
          result = true
      let until = epochTime() + 60.0
      while alive(grandchild) and epochTime() < until: sleep 10
      check not alive(grandchild)

    test "fast programs are not slowed by the exit poll":
      let trueExe = findExe("true")   # /bin/true on Linux, /usr/bin/true on macOS
      let t0 = epochTime()
      for i in 0 ..< 50:
        check runChildCapture(trueExe, [], "").ok
      check epochTime() - t0 < 2.0            # a 50 ms poll would take 2.5 s

    test "more than 64 pending kills are all escalated":
      # ignore SIGTERM so every child needs the SIGKILL escalation
      var kids: seq[Child]
      for i in 0 ..< 70:
        kids.add startChild("/bin/sh", @["-c", "trap '' TERM; echo up; sleep 60"], "")
      var buf = newString(16)
      for k in kids.mitems:
        discard k.readSome(buf)        # the trap is set once it printed
      let t0 = epochTime()
      for k in kids: killTree(k.pid, k.job)
      var codes: seq[int]
      for k in kids.mitems: codes.add k.waitChild()
      for c in codes: check c == 128 + 9
      check epochTime() - t0 < 20             # one after another: 21 s

suite "findLaunchExe":
  test "a bare name never resolves to a file in the working directory":
    let dir = createTempDir("nimrad-launchexe-", "")
    let old = getCurrentDir()
    defer:
      setCurrentDir old
      removeDir dir
    writeFile(dir / "nrx-cwd-only-tool", "#!/bin/sh\n")
    when defined(posix):
      setFilePermissions(dir / "nrx-cwd-only-tool", {fpUserExec, fpUserRead})
    setCurrentDir dir
    check findLaunchExe("nrx-cwd-only-tool") == ""
    check findLaunchExe("./nrx-cwd-only-tool") == "./nrx-cwd-only-tool"
    check findLaunchExe(dir / "nrx-cwd-only-tool").len > 0
