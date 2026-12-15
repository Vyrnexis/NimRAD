## Ported from Araq/focim's pty.nim (MIT, Andreas Rumpf, see NOTICE).
## The UI owns the nonblocking master. proctree owns the child until reap.
import std/[os, posix]
import ./proctree

const ptyHeader =
  when defined(macosx) or defined(openbsd) or defined(netbsd): "<util.h>"
  elif defined(freebsd) or defined(dragonfly): "<libutil.h>"
  else: "<pty.h>"

when not (defined(macosx) or defined(android)):
  {.passL: "-lutil".}

type
  Winsize {.importc: "struct winsize", header: "<sys/ioctl.h>", final, pure.} = object
    ws_row, ws_col, ws_xpixel, ws_ypixel: cushort
  Pty* = object
    master: cint
    child*: Child
    pending: string
    offset: int

proc forkpty(amaster: ptr cint, name: cstring, termp: pointer, winp: ptr Winsize): Pid
  {.importc, header: ptyHeader.}
proc exitNow(code: cint) {.importc: "_exit", header: "<unistd.h>", noreturn.}
var TIOCSWINSZ {.importc, header: "<sys/ioctl.h>".}: uint

func size(cols, rows: int): Winsize =
  Winsize(ws_row: cushort(clamp(rows, 1, 65535)), ws_col: cushort(clamp(cols, 1, 65535)))

proc setSize*(p: Pty, cols, rows: int) =
  if p.master < 0: return
  var ws = size(cols, rows)
  discard ioctl(p.master, TIOCSWINSZ, addr ws)

proc closeMaster*(p: var Pty) =
  if p.master >= 0:
    discard posix.close(p.master)
    p.master = -1
  p.pending = ""
  p.offset = 0

proc terminate*(p: var Pty) =
  ## An interactive shell can put its foreground job in a separate group.
  if p.master >= 0:
    let fg = tcgetpgrp(p.master)
    if fg > 0 and int(fg) != p.child.pid: discard kill(-fg, SIGHUP)
  killTree(p.child.pid, 0)
  p.closeMaster()

proc startPty*(cmd, workDir: string, cols, rows: int): Pty =
  ## Prepare argv and environment before forking the multithreaded IDE.
  var env = @["TERM=xterm-256color", "COLORTERM=truecolor"]
  for k, v in envPairs():
    if k notin ["TERM", "COLORTERM", "COLUMNS", "LINES"]: env.add k & "=" & v
  let argv = allocCStringArray(["/bin/sh", "-c", cmd])
  let envp = allocCStringArray(env)
  defer:
    deallocCStringArray(argv)
    deallocCStringArray(envp)
  var ws = size(cols, rows)
  let dir = workDir.cstring
  var master = -1.cint
  let pid = forkpty(addr master, nil, nil, addr ws)
  if pid < 0: raiseOSError(osLastError())
  if pid == 0:
    var mask, old: Sigset
    discard sigemptyset(mask)
    discard sigprocmask(SIG_SETMASK, mask, old)
    for sig in [SIGPIPE, SIGINT, SIGQUIT, SIGTERM, SIGHUP, SIGTSTP, SIGTTIN, SIGTTOU]:
      discard signal(sig, SIG_DFL)
    if workDir.len != 0 and chdir(dir) != 0: exitNow(127)
    discard execve(argv[0], argv, envp)
    exitNow(127)
  result = Pty(master: master, child: adoptChild(pid))
  if fcntl(master, F_SETFD, FD_CLOEXEC) < 0 or
      fcntl(master, F_SETFL, O_NONBLOCK) < 0:
    let err = osLastError()
    result.terminate()
    discard result.child.waitChild()
    raiseOSError(err)

proc readAvailable*(p: Pty, buf: var string): int =
  ## Positive byte count, 0 when quiet, -1 on EOF (including Linux EIO).
  if p.master < 0: return -1
  result = posix.read(p.master, addr buf[0], buf.len)
  if result == 0: return -1
  if result < 0 and (errno == EAGAIN or errno == EWOULDBLOCK or errno == EINTR): return 0

proc flushInput*(p: var Pty) =
  ## A paste may exceed the driver's queue. Retry on the next UI tick.
  if p.master < 0 or p.offset >= p.pending.len: return
  let n = posix.write(p.master, addr p.pending[p.offset], min(16384, p.pending.len - p.offset))
  if n > 0: p.offset += n
  if p.offset == p.pending.len or
      (n < 0 and errno != EAGAIN and errno != EWOULDBLOCK and errno != EINTR):
    p.pending.setLen(0)
    p.offset = 0

proc writeInput*(p: var Pty, data: string) =
  if p.master < 0: return
  if p.offset > 65536 and p.offset > p.pending.len div 2:
    p.pending = p.pending[p.offset..^1]
    p.offset = 0
  p.pending.add data
  p.flushInput()
