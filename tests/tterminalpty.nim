when defined(posix):
  import std/[assertions, monotimes, os, strutils, times]
  import nimvcl/graphics/color
  import ide/[ansi, proctree, pty]

  block shell:
    var p = startPty("test -t 0 && test -t 1 && test -t 2 || exit 2; " &
      "stty -echo; printf '\\033[38;5;202mready\\033[0m\\n'; stty size; " &
      "read line; printf '%s\\n' \"$line\"; stty size", getTempDir(), 80, 24)
    var reaped = false
    defer:
      if not reaped:
        p.terminate()
        discard p.child.waitChild()
    var s = initTermScreen()
    var buf = newString(128)
    let deadline = getMonoTime() + initDuration(seconds = 60)
    var resized = false
    while getMonoTime() < deadline:
      p.flushInput()
      let n = p.readAvailable(buf)
      if n > 0: s.feed(buf[0..<n])
      elif p.child.hasExited: break
      else: sleep(5)
      if not resized and s.cy >= 2:
        doAssert s.row(0).text == "ready"
        doAssert s.row(0)[0].style.fg == rgb(255, 95, 0)
        doAssert s.row(1).text.strip == "24 80"
        p.setSize(95, 31)
        s.resize(95, 31)
        p.writeInput("hello\r")
        resized = true
    doAssert p.child.hasExited
    p.closeMaster()
    let status = p.child.waitChild()
    reaped = true
    doAssert status == 0
    doAssert resized
    doAssert s.row(2).text == "hello"
    doAssert s.row(3).text.strip == "31 95"
