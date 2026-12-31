## Child processes that can be stopped as a whole tree.
##
## `startChild` runs a program with stdout and stderr merged into one pipe.
## `startChildPiped` runs a program with separate writable stdin and readable
## stdout pipes while redirecting stderr to a log file or `/dev/null` (`NUL`).
## The child leads a process group (posix) or a job object (Windows), so
## `killTree` also ends the helpers it started (the C compiler of `nim c`, the
## processes a program spawned). The read end of the pipe then reaches its end,
## because nobody keeps the write end open any more.

import std/[os, monotimes, times, atomics, strutils]
when defined(posix): import std/[posix, locks]
elif defined(windows): import std/[winlean, locks]
else: import std/[osproc, streams]

type
  Child* = object
    pid*: int
    job*: int              ## Windows: the job object handle (0 elsewhere)
    when defined(posix):
      fd: cint
    elif defined(windows):
      procHandle: Handle
      outHandle: Handle    ## read end of the merged stdout/stderr pipe
      exitFlag: bool
      exitStatus: int
    else:
      process: Process

  PipedChild* = object
    ## Child process with separate writable stdin, readable stdout, and stderr
    ## redirected to a log file or the null device (never merged into stdout).
    pid*: int
    job*: int              ## Windows: the job object handle (0 elsewhere)
    when defined(posix):
      inFd: cint           ## write end of child's stdin (-1 when closed)
      outFd: cint          ## read end of child's stdout (-1 when closed)
    elif defined(windows):
      procHandle: Handle
      inHandle: Handle
      outHandle: Handle
      exitFlag: bool
      exitStatus: int
    else:
      process: Process
      inClosed: bool
      outClosed: bool

when defined(windows):
  const
    JobObjectExtendedLimitInformation = 9'i32
    JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x00002000'i32
    CREATE_SUSPENDED = 0x00000004'i32
    ERROR_BROKEN_PIPE = 109'i32

  type
    JobObjectBasicLimitInfo = object
      perProcessUserTimeLimit: int64
      perJobUserTimeLimit: int64
      limitFlags: DWORD
      minimumWorkingSetSize: uint
      maximumWorkingSetSize: uint
      activeProcessLimit: DWORD
      affinity: uint
      priorityClass: DWORD
      schedulingClass: DWORD

    IoCounters = object
      readOperationCount: uint64
      writeOperationCount: uint64
      otherOperationCount: uint64
      readTransferCount: uint64
      writeTransferCount: uint64
      otherTransferCount: uint64

    JobObjectExtendedLimitInfo = object
      basicLimitInformation: JobObjectBasicLimitInfo
      ioInfo: IoCounters
      processMemoryLimit: uint
      jobMemoryLimit: uint
      peakProcessMemoryUsed: uint
      peakJobMemoryUsed: uint

  proc createJobObjectW(attrs: pointer, name: WideCString): Handle
    {.stdcall, dynlib: "kernel32", importc: "CreateJobObjectW".}
  proc setInformationJobObject(job: Handle, infoClass: cint, info: pointer,
                               infoLen: DWORD): WINBOOL
    {.stdcall, dynlib: "kernel32", importc: "SetInformationJobObject".}
  proc assignProcessToJobObject(job, process: Handle): WINBOOL
    {.stdcall, dynlib: "kernel32", importc: "AssignProcessToJobObject".}
  proc terminateJobObject(job: Handle, exitCode: cuint): WINBOOL
    {.stdcall, dynlib: "kernel32", importc: "TerminateJobObject".}
  proc openProcess(access: DWORD, inherit: WINBOOL, pid: DWORD): Handle
    {.stdcall, dynlib: "kernel32", importc: "OpenProcess".}
  proc terminateProcess(process: Handle, exitCode: cuint): WINBOOL
    {.stdcall, dynlib: "kernel32", importc: "TerminateProcess".}
  proc setNamedPipeHandleState(pipe: Handle, mode, maxCollect, timeout: ptr int32): WINBOOL
    {.stdcall, dynlib: "kernel32", importc: "SetNamedPipeHandleState".}

proc findLaunchExe*(exe: string): string {.gcsafe.} =
  ## The program `startChild` runs for `exe`, "" when there is none. A bare
  ## name ("nim") is looked up in PATH only (with the executable suffixes of
  ## the platform), never in the current directory; a name with a directory
  ## part is taken as given.
  if exe.len == 0: return ""
  if exe.isAbsolute or '/' in exe or '\\' in exe:
    return if fileExists(exe): exe else: ""
  var exts: seq[string] = @[]
  when defined(windows):
    let hasExt = splitFile(exe).ext.len > 0
    if hasExt:
      exts.add ""
    for e in getEnv("PATHEXT", ".COM;.EXE;.BAT;.CMD").split(';'):
      if e.len > 0: exts.add e
    if not hasExt:
      exts.add ""
  else:
    exts.add ""
  for dir in getEnv("PATH").split(PathSep):
    if dir.len == 0 or not dir.isAbsolute: continue  # "" / relative = cwd
    for e in exts:
      let cand = dir / (exe & e)
      if fileExists(cand):
        when defined(windows):
          return cand
        else:
          if access(cand.cstring, X_OK) == 0: return cand    # by this user, not by the owner
  ""

when defined(posix):
  let O_NOFOLLOW {.importc, header: "<fcntl.h>".}: cint     # not in std/posix

  when defined(macosx):
    # macOS declares no `environ` for programs linked as a whole; ask libSystem
    proc nsGetEnviron(): ptr cstringArray {.importc: "_NSGetEnviron", header: "<crt_externs.h>".}
    template cEnviron: cstringArray = nsGetEnviron()[]
  else:
    var cEnviron {.importc: "environ", header: "<unistd.h>".}: cstringArray

  when defined(linux):
    proc cPipe2(fds: var array[2, cint], flags: cint): cint {.importc: "pipe2", header: "<unistd.h>".}
  var cWEXITED {.importc: "WEXITED", header: "<sys/wait.h>".}: cint
  var cWNOWAIT {.importc: "WNOWAIT", header: "<sys/wait.h>".}: cint
  var cPPID {.importc: "P_PID", header: "<sys/wait.h>".}: cint
  var cFDupFdCloexec {.importc: "F_DUPFD_CLOEXEC", header: "<fcntl.h>".}: cint

  proc adoptChild*(pid: Pid): Child =
    ## Track a process group spawned with its own I/O (e.g. forkpty).
    Child(pid: int(pid), fd: -1)

  proc startChild*(exe: string, args: seq[string], workDir: string,
                   stdoutOnly = false): Child =
    ## Raises `OSError` when the program cannot be started.
    var cmd = findLaunchExe(exe)
    if cmd.len == 0: raise newException(OSError, "no such program")
    if workDir.len > 0: cmd = absolutePath(cmd)
    var fds: array[2, cint]
    # close-on-exec from the start, so a program spawned by another thread meanwhile
    # does not inherit the write end (the read would then never see the end)
    when defined(linux):
      if cPipe2(fds, O_CLOEXEC) != 0: raiseOSError(osLastError())
    else:
      if pipe(fds) != 0: raiseOSError(osLastError())
      discard fcntl(fds[0], F_SETFD, FD_CLOEXEC)
      discard fcntl(fds[1], F_SETFD, FD_CLOEXEC)
    # if stdio fds were closed in the parent, fds[1] could be 0, 1, or 2; move it
    # above fd 2 so addopen/adddup2/addclose cannot clobber or leave CLOEXEC on it
    if fds[1] <= 2:
      let moved = fcntl(fds[1], cFDupFdCloexec, cint(3))
      if moved < 0:
        let err = osLastError()
        discard close(fds[0])
        discard close(fds[1])
        raiseOSError(err)
      discard close(fds[1])
      fds[1] = moved
    var acts: Tposix_spawn_file_actions
    var attr: Tposix_spawnattr
    discard posix_spawn_file_actions_init(acts)
    discard posix_spawnattr_init(attr)
    defer:
      discard posix_spawn_file_actions_destroy(acts)
      discard posix_spawnattr_destroy(attr)
    # no input: a program that reads stdin sees the end of the file at once
    discard posix_spawn_file_actions_addopen(acts, 0, "/dev/null", O_RDONLY, 0)
    discard posix_spawn_file_actions_adddup2(acts, fds[1], 1)
    if stdoutOnly:
      discard posix_spawn_file_actions_addopen(acts, 2, "/dev/null", O_WRONLY, 0)
    else:
      discard posix_spawn_file_actions_adddup2(acts, fds[1], 2)
    if fds[1] > 2:
      discard posix_spawn_file_actions_addclose(acts, fds[1])
    var mask, defaults: Sigset
    discard sigemptyset(mask)
    discard sigfillset(defaults)
    discard posix_spawnattr_setsigmask(attr, mask)
    discard posix_spawnattr_setsigdefault(attr, defaults)
    discard posix_spawnattr_setpgroup(attr, 0)       # its own group: pgid = its pid
    discard posix_spawnattr_setflags(attr, POSIX_SPAWN_SETSIGMASK or POSIX_SPAWN_SETSIGDEF or
                                           POSIX_SPAWN_SETPGROUP)
    var argv: seq[string]
    if workDir.len > 0:
      # posix_spawn cannot change directory: let the shell do it, then replace itself
      argv = @["sh", "-c", "cd -- \"$1\" || exit 127; shift; exec \"$@\"", "sh", workDir, cmd]
    else:
      argv = @[cmd]
    argv.add args
    let cargv = allocCStringArray(argv)
    defer: deallocCStringArray(cargv)
    var pid: Pid
    let prog = if workDir.len > 0: "/bin/sh" else: cmd
    let rc = posix_spawn(pid, prog.cstring, acts, attr, cargv, cEnviron)
    discard close(fds[1])
    if rc != 0:
      discard close(fds[0])
      raiseOSError(OSErrorCode(rc))
    Child(pid: int(pid), fd: fds[0])

  proc closePipe*(c: var Child) =
    ## Closes the read end of the pipe (idempotent). Calling this before
    ## `waitExited` prevents deadlocking a child still writing if reading stopped
    ## before EOF.
    if c.fd >= 0:
      discard close(c.fd)
      c.fd = -1

  proc readSome*(c: var Child, buf: var string): int =
    ## Blocks until output is there; 0 = the end, -1 = failure.
    if c.pid <= 0 or c.fd < 0 or buf.len == 0: return 0
    while true:
      result = posix.read(c.fd, addr buf[0], buf.len)
      if result < 0 and errno == EINTR: continue
      return

  proc waitExited*(c: var Child) =
    ## Blocks until the child has ended without reaping it: until `waitChild` its
    ## pid stays its own, so `killTree` cannot hit another process.
    if c.pid <= 0: return
    var info: SigInfo
    while waitid(cPPID, Id(c.pid), info, cWEXITED or cWNOWAIT) < 0:
      if errno != EINTR: return

  proc hasExited*(c: Child | PipedChild): bool =
    ## Whether the child has ended (not reaped), without waiting. A descendant
    ## that still holds the output pipe does not matter here.
    if c.pid <= 0: return true
    var info: SigInfo
    while waitid(cPPID, Id(c.pid), info, cWEXITED or WNOHANG or cWNOWAIT) < 0:
      if errno != EINTR: return true
    info.si_pid != 0

  proc fdReadable(fd: cint, ms: int): bool =
    if fd < 0: return true
    var pfd = TPollfd(fd: fd, events: POLLIN)
    while true:
      let r = poll(addr pfd, 1, cint(ms))
      if r < 0 and errno == EINTR: continue
      return r != 0

  proc readable*(c: Child | PipedChild, ms: int): bool =
    ## Whether a read would not block within `ms` milliseconds (the end counts).
    result = fdReadable(when c is Child: c.fd else: c.outFd, ms)

  const KillGraceMs = 300

  type PendingKill = object
    pid: int
    at: MonoTime
    reaped: bool ## the leader is reaped; only other group members are left

  var
    escalatorLock: Lock
    escalatorCond: Cond
    escalatorThread: Thread[void]
    escalatorStarted: bool
    escalatorStopping: bool
    sigpipeIgnored: bool
    pendingKills: seq[PendingKill]   ## guarded by escalatorLock
  initLock escalatorLock
  initCond escalatorCond

  proc makePipeCloexec(fds: var array[2, cint]): bool =
    when defined(linux):
      cPipe2(fds, O_CLOEXEC) == 0
    else:
      if pipe(fds) != 0: return false
      discard fcntl(fds[0], F_SETFD, FD_CLOEXEC)
      discard fcntl(fds[1], F_SETFD, FD_CLOEXEC)
      true

  proc moveAboveStdio(fd: var cint): bool =
    ## If `fd` landed on 0, 1, or 2 (when parent closed stdio), relocate it above
    ## fd 2 so posix_spawn dup2/close actions cannot clobber or keep CLOEXEC on it.
    if fd <= 2:
      let moved = fcntl(fd, cFDupFdCloexec, cint(3))
      if moved < 0: return false
      discard close(fd)
      fd = moved
    true

  proc startChildPiped*(exe: string, args: seq[string], workDir: string,
                        stderrLog = ""): PipedChild =
    ## Starts a child with separate stdin/stdout pipes and stderr redirected to
    ## `stderrLog` (or `/dev/null` when empty). Raises `OSError` on failure.
    withLock escalatorLock:
      if not sigpipeIgnored:
        # Ignore SIGPIPE so `writeAll` gets EPIPE instead of killing the process.
        # Spawned children still get default signal handlers via POSIX_SPAWN_SETSIGDEF.
        discard signal(SIGPIPE, SIG_IGN)
        sigpipeIgnored = true
    var cmd = findLaunchExe(exe)
    if cmd.len == 0: raise newException(OSError, "no such program")
    if workDir.len > 0: cmd = absolutePath(cmd)

    var inPipe: array[2, cint] = [-1'i32, -1'i32]
    var outPipe: array[2, cint] = [-1'i32, -1'i32]
    var errFd: cint = -1'i32

    proc closeOpened() =
      if inPipe[0] >= 0: discard close(inPipe[0]); inPipe[0] = -1
      if inPipe[1] >= 0: discard close(inPipe[1]); inPipe[1] = -1
      if outPipe[0] >= 0: discard close(outPipe[0]); outPipe[0] = -1
      if outPipe[1] >= 0: discard close(outPipe[1]); outPipe[1] = -1
      if errFd >= 0: discard close(errFd); errFd = -1

    if not makePipeCloexec(inPipe):
      raiseOSError(osLastError())
    if not makePipeCloexec(outPipe):
      let err = osLastError()
      closeOpened()
      raiseOSError(err)
    if stderrLog.len > 0:
      errFd = posix.open(stderrLog.cstring, O_WRONLY or O_CREAT or O_TRUNC or O_CLOEXEC or
                                            O_NOFOLLOW, Mode(0o600))
      if errFd >= 0: discard fchmod(errFd, Mode(0o600))     # one from an older version
    if errFd < 0:      # no log wanted, or none possible (another user's file): the child runs without
      errFd = posix.open("/dev/null", O_WRONLY or O_CLOEXEC, Mode(0))
    if errFd < 0:
      let err = osLastError()
      closeOpened()
      raiseOSError(err)

    if not moveAboveStdio(inPipe[0]) or not moveAboveStdio(outPipe[1]) or
       not moveAboveStdio(errFd):
      let err = osLastError()
      closeOpened()
      raiseOSError(err)

    var acts: Tposix_spawn_file_actions
    var attr: Tposix_spawnattr
    discard posix_spawn_file_actions_init(acts)
    discard posix_spawnattr_init(attr)
    defer:
      discard posix_spawn_file_actions_destroy(acts)
      discard posix_spawnattr_destroy(attr)
    discard posix_spawn_file_actions_adddup2(acts, inPipe[0], 0)
    discard posix_spawn_file_actions_adddup2(acts, outPipe[1], 1)
    discard posix_spawn_file_actions_adddup2(acts, errFd, 2)
    discard posix_spawn_file_actions_addclose(acts, inPipe[0])
    discard posix_spawn_file_actions_addclose(acts, outPipe[1])
    discard posix_spawn_file_actions_addclose(acts, errFd)

    var mask, defaults: Sigset
    discard sigemptyset(mask)
    discard sigfillset(defaults)
    discard posix_spawnattr_setsigmask(attr, mask)
    discard posix_spawnattr_setsigdefault(attr, defaults)
    discard posix_spawnattr_setpgroup(attr, 0)       # its own group: pgid = its pid
    discard posix_spawnattr_setflags(attr, POSIX_SPAWN_SETSIGMASK or POSIX_SPAWN_SETSIGDEF or
                                           POSIX_SPAWN_SETPGROUP)
    var argv: seq[string]
    if workDir.len > 0:
      # posix_spawn cannot change directory: let the shell do it, then replace itself
      argv = @["sh", "-c", "cd -- \"$1\" || exit 127; shift; exec \"$@\"", "sh", workDir, cmd]
    else:
      argv = @[cmd]
    argv.add args
    let cargv = allocCStringArray(argv)
    defer: deallocCStringArray(cargv)
    var pid: Pid
    let prog = if workDir.len > 0: "/bin/sh" else: cmd
    let rc = posix_spawn(pid, prog.cstring, acts, attr, cargv, cEnviron)
    discard close(inPipe[0])
    discard close(outPipe[1])
    discard close(errFd)
    if rc != 0:
      discard close(inPipe[1])
      discard close(outPipe[0])
      raiseOSError(OSErrorCode(rc))
    PipedChild(pid: int(pid), inFd: inPipe[1], outFd: outPipe[0])

  proc writeAll*(c: var PipedChild, data: string): bool =
    ## Writes all bytes of `data` to the child's stdin, retrying on EINTR and
    ## partial writes. Returns false when stdin is closed or the pipe is broken.
    if c.inFd < 0: return false
    if data.len == 0: return true
    var off = 0
    while off < data.len:
      let n = posix.write(c.inFd, unsafeAddr data[off], data.len - off)
      if n < 0:
        if errno == EINTR: continue
        return false
      if n == 0: return false
      off += int(n)
    true

  proc offer*(c: var PipedChild, data: string, start: int): int =
    ## Writes what fits of `data[start..^1]` without waiting for the child.
    ## 0 = the pipe is full, -1 = stdin is closed. Do not mix with `writeAll`.
    if c.inFd < 0: return -1
    if start == 0:
      let flags = fcntl(c.inFd, F_GETFL)
      if flags < 0 or fcntl(c.inFd, F_SETFL, flags or O_NONBLOCK) < 0: return -1
    while true:
      result = posix.write(c.inFd, unsafeAddr data[start], data.len - start)
      if result >= 0: return
      if errno == EINTR: continue
      return (if errno == EAGAIN: 0 else: -1)

  proc readSome*(c: var PipedChild, buf: var string): int =
    ## Blocks until stdout data is available; 0 = EOF, -1 = error.
    if c.outFd < 0 or buf.len == 0: return 0
    while true:
      result = posix.read(c.outFd, addr buf[0], buf.len)
      if result < 0 and errno == EINTR: continue
      return

  proc closeStdin*(c: var PipedChild) =
    ## Closes the write end of the child's stdin (idempotent).
    if c.inFd >= 0:
      discard close(c.inFd)
      c.inFd = -1

  proc closePipes*(c: var PipedChild) =
    ## Closes both stdin and stdout pipes (idempotent).
    c.closeStdin()
    if c.outFd >= 0:
      discard close(c.outFd)
      c.outFd = -1

  proc waitExited*(c: var PipedChild) =
    ## Blocks until the child has ended without reaping it.
    if c.pid <= 0: return
    var info: SigInfo
    while waitid(cPPID, Id(c.pid), info, cWEXITED or cWNOWAIT) < 0:
      if errno != EINTR: return

  proc removePendingKillLocked(pid: int) =
    ## Call with `escalatorLock` held.
    if pid <= 0: return
    {.cast(gcsafe).}:
      var i = 0
      while i < pendingKills.len:
        if pendingKills[i].pid == pid: pendingKills.del(i)
        else: inc i

  proc groupAlive(pid: int): bool =
    ## Whether the process group `pid` has members. While it has one, neither
    ## the group id nor the leader's pid can be given to another process.
    kill(Pid(-pid), 0) == 0

  proc reapChild(pid: int): int =
    ## Waits for `pid` to end, then reaps it with `escalatorLock` held, so the
    ## escalator's "still unreaped?" check and its SIGKILL can never straddle
    ## the reap (after which the pid may belong to another process). When a
    ## `killTree` escalation is pending and the group outlives its leader (a
    ## descendant that ignored the SIGTERM), the escalation stays, aimed at the
    ## group alone.
    if pid <= 0: return -1
    while true:
      var info: SigInfo
      if waitid(cPPID, Id(pid), info, cWEXITED or cWNOWAIT) < 0:
        if errno == EINTR: continue
        withLock escalatorLock: removePendingKillLocked(pid)
        return -1
      var status: cint
      var r: Pid
      withLock escalatorLock:
        while true:
          r = waitpid(Pid(pid), status, WNOHANG)
          if r < 0 and errno == EINTR: continue
          break
        {.cast(gcsafe).}:
          if r > 0:
            for k in pendingKills.mitems:
              if k.pid == pid:
                if groupAlive(pid) and escalatorStarted and not escalatorStopping:
                  k.reaped = true
                else:
                  discard kill(Pid(-pid), SIGKILL)   # ESRCH when the group is empty
                  removePendingKillLocked(pid)
                break
          elif r < 0:
            removePendingKillLocked(pid)
      if r < 0: return -1
      if r == 0: continue          # not reapable yet after all: wait again
      return (if WIFSIGNALED(status): 128 + int(WTERMSIG(status))
              else: int(WEXITSTATUS(status)))

  proc waitChild*(c: var Child): int =
    ## The exit code (128 + signal when it was killed).
    c.closePipe()
    reapChild(c.pid)

  proc waitChild*(c: var PipedChild): int =
    ## Reaps the child and returns its exit code (128 + signal when killed).
    c.closePipes()
    reapChild(c.pid)

  proc escalateOne(k: PendingKill) =
    ## After the grace period: SIGKILL for what ignored the SIGTERM. Signals the
    ## leader only while it is still our unreaped child (`waitid` returns 0), so
    ## a reaped child's pid can never be killed after OS reuse; once reaped, only
    ## its surviving group is signalled. Call with `escalatorLock` held
    ## (`reapChild` reaps only under it).
    if k.reaped:
      discard kill(Pid(-k.pid), SIGKILL)
      return
    var info: SigInfo
    var rc: cint
    while true:
      rc = waitid(cPPID, Id(k.pid), info, cWEXITED or WNOHANG or cWNOWAIT)
      if rc < 0 and errno == EINTR: continue
      break
    if rc == 0:
      discard kill(Pid(-k.pid), SIGKILL)
      discard kill(Pid(k.pid), SIGKILL)

  proc escalateAllLocked() =
    ## SIGKILL for every pending kill now. Call with `escalatorLock` held.
    {.cast(gcsafe).}:
      while pendingKills.len > 0:
        escalateOne(pendingKills.pop())

  proc escalatorLoop() {.thread.} =
    while true:
      var sleepMs = 0
      withLock escalatorLock:
        {.cast(gcsafe).}:
          while pendingKills.len == 0 and not escalatorStopping:
            wait(escalatorCond, escalatorLock)
          if escalatorStopping:
            escalateAllLocked()
            return
          let now = getMonoTime()
          var i = 0
          var nextWait = KillGraceMs
          var escalated = false
          while i < pendingKills.len:
            if pendingKills[i].reaped and not groupAlive(pendingKills[i].pid):
              pendingKills.del(i)        # nothing left: never signal that id again
            elif now >= pendingKills[i].at:
              let k = pendingKills[i]
              pendingKills.del(i)
              escalateOne(k)
              escalated = true
            else:
              let rem = int(inMilliseconds(pendingKills[i].at - now))
              if rem < nextWait: nextWait = rem
              inc i
          if not escalated and pendingKills.len > 0:
            sleepMs = max(1, min(nextWait, 50))
      if sleepMs > 0:
        sleep sleepMs

  proc killTree*(pid, job: int) =
    ## SIGTERM to the group, SIGKILL after a short grace period when something
    ## is still there. Does not wait: the UI thread may call it.
    if pid <= 0: return
    discard kill(Pid(-pid), SIGTERM)
    discard kill(Pid(pid), SIGTERM)
    withLock escalatorLock:
      {.cast(gcsafe).}:
        for k in pendingKills:
          if k.pid == pid and not k.reaped: return
        removePendingKillLocked(pid)
        pendingKills.add PendingKill(
          pid: pid, at: getMonoTime() + initDuration(milliseconds = KillGraceMs))
      if not escalatorStarted and not escalatorStopping:
        escalatorStarted = true
        createThread(escalatorThread, escalatorLoop)
      signal(escalatorCond)

  proc flushEscalator*() =
    ## Immediately sends SIGKILL to any remaining pending escalations without
    ## waiting for the grace period.
    withLock escalatorLock:
      escalateAllLocked()

  proc shutdownProctree*() =
    ## Immediately escalates any remaining pending kills with SIGKILL and joins
    ## the escalator thread cleanly.
    var needJoin = false
    withLock escalatorLock:
      escalateAllLocked()
      if escalatorStarted:
        escalatorStopping = true
        needJoin = true
        signal(escalatorCond)
    if needJoin:
      joinThread(escalatorThread)
      withLock escalatorLock:
        escalatorStarted = false
        escalatorStopping = false
elif defined(windows):
  var spawnLock: Lock
    ## Held from creating inheritable handles until the parent closed its copies,
    ## so a concurrent spawn (bInheritHandles = TRUE) cannot inherit them: the
    ## other child would keep a pipe end open and a read would never see the end.
  initLock spawnLock

  proc validHandle(h: Handle): bool {.inline.} =
    h != 0 and h != INVALID_HANDLE_VALUE

  proc closeIfValid(h: var Handle) =
    if validHandle(h): discard closeHandle(h)
    h = INVALID_HANDLE_VALUE

  proc commandLineFor(cmd: string, args: openArray[string]): string =
    result = quoteShell(cmd)
    for a in args:
      result.add ' '
      result.add quoteShell(a)

  proc spawnSuspended(cmd: string, args: openArray[string], workDir: string,
                      stdinH, stdoutH, stderrH: Handle): PROCESS_INFORMATION =
    ## Starts `cmd` suspended, without a console window. Call with `spawnLock`
    ## held. Raises `OSError`.
    var si: STARTUPINFO
    si.cb = sizeof(si).int32
    si.dwFlags = STARTF_USESTDHANDLES
    si.hStdInput = stdinH
    si.hStdOutput = stdoutH
    si.hStdError = stderrH
    var wcmd = newWideCString(commandLineFor(cmd, args))
    var wwd = if workDir.len > 0: newWideCString(workDir) else: newWideCString(cstring(nil))
    let flags = NORMAL_PRIORITY_CLASS or CREATE_UNICODE_ENVIRONMENT or
                CREATE_NO_WINDOW or CREATE_SUSPENDED
    if winlean.createProcessW(nil, wcmd, nil, nil, 1, flags, nil, wwd, si, result) == 0:
      raiseOSError(osLastError())

  proc resumeInJob(pi: PROCESS_INFORMATION): int =
    ## Puts the still suspended process into a kill-on-close job object, then
    ## lets it run: nothing it spawns can escape the job. Returns the job (0
    ## when it could not be made; `killTree` then ends just the process).
    let job = createJobObjectW(nil, nil)
    if job != 0:
      var info: JobObjectExtendedLimitInfo
      info.basicLimitInformation.limitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
      discard setInformationJobObject(
        job, JobObjectExtendedLimitInformation, addr info, DWORD(sizeof(info)))
      if assignProcessToJobObject(job, pi.hProcess) != 0:
        result = int(job)
      else:
        discard closeHandle(job)
    discard resumeThread(pi.hThread)
    discard closeHandle(pi.hThread)

  proc readHandle(h: Handle, buf: var string): int =
    if not validHandle(h) or buf.len == 0: return 0
    var nread: int32 = 0
    let ok = winlean.readFile(h, addr buf[0], int32(min(buf.len, int(high(int32)))),
                              addr nread, nil)
    if ok == 0:
      if getLastError() == ERROR_BROKEN_PIPE: return 0
      return -1
    int(nread)

  proc waitProcess(procHandle: Handle, exitFlag: var bool, exitStatus: var int) =
    if exitFlag or not validHandle(procHandle): return
    discard waitForSingleObject(procHandle, INFINITE)
    var status: int32 = 0
    if getExitCodeProcess(procHandle, status) != 0 and status != STILL_ACTIVE:
      exitFlag = true
      exitStatus = int(status)

  proc startChild*(exe: string, args: seq[string], workDir: string,
                   stdoutOnly = false): Child =
    ## Raises `OSError` when the program cannot be started.
    var cmd = findLaunchExe(exe)
    if cmd.len == 0: raise newException(OSError, "no such program")
    if workDir.len > 0: cmd = absolutePath(cmd)
    var sa: SECURITY_ATTRIBUTES
    sa.nLength = sizeof(SECURITY_ATTRIBUTES).int32
    sa.lpSecurityDescriptor = nil
    sa.bInheritHandle = 1
    var
      outRd = INVALID_HANDLE_VALUE
      outWr = INVALID_HANDLE_VALUE
      inRd = INVALID_HANDLE_VALUE
      pi: PROCESS_INFORMATION
    withLock spawnLock:
      try:
        if createPipe(outRd, outWr, sa, 0) == 0'i32: raiseOSError(osLastError())
        if setHandleInformation(outRd, HANDLE_FLAG_INHERIT, 0) == 0'i32:
          raiseOSError(osLastError())
        # no input: a program that reads stdin sees the end of the file at once
        let wnul = newWideCString("NUL")
        inRd = createFileW(wnul, GENERIC_READ, FILE_SHARE_READ or FILE_SHARE_WRITE,
                           addr sa, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, 0)
        if inRd == INVALID_HANDLE_VALUE: raiseOSError(osLastError())
        if stdoutOnly:
          var errWr = createFileW(wnul, GENERIC_WRITE, FILE_SHARE_READ or FILE_SHARE_WRITE,
                                  addr sa, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, 0)
          if errWr == INVALID_HANDLE_VALUE: raiseOSError(osLastError())
          defer: closeIfValid(errWr)
          pi = spawnSuspended(cmd, args, workDir, inRd, outWr, errWr)
        else:
          pi = spawnSuspended(cmd, args, workDir, inRd, outWr, outWr)
      except OSError:
        closeIfValid(outRd)
        raise
      finally:
        closeIfValid(outWr)
        closeIfValid(inRd)
    result.pid = int(pi.dwProcessId)
    result.procHandle = pi.hProcess
    result.outHandle = outRd
    result.job = resumeInJob(pi)

  proc closePipe*(c: var Child) =
    ## Closes the read end of the pipe (idempotent): a child still writing then
    ## fails instead of blocking.
    closeIfValid(c.outHandle)

  proc readSome*(c: var Child, buf: var string): int =
    ## Blocks until output is there; 0 = the end, -1 = failure.
    if c.pid <= 0: return 0
    readHandle(c.outHandle, buf)

  proc waitExited*(c: var Child) =
    ## Blocks until the child has ended; the process handle stays open until
    ## `waitChild`, so its pid cannot be reused meanwhile.
    if c.pid <= 0: return
    waitProcess(c.procHandle, c.exitFlag, c.exitStatus)

  proc hasExited*(c: Child | PipedChild): bool =
    ## Whether the child has ended, without waiting.
    if c.pid <= 0 or c.exitFlag or not validHandle(c.procHandle): return true
    waitForSingleObject(c.procHandle, 0) == 0

  proc readable*(c: Child | PipedChild, ms: int): bool =
    ## Whether a read would not block within `ms` milliseconds (the end and a
    ## broken pipe count): polls `PeekNamedPipe` in short sleeps.
    if not validHandle(c.outHandle): return true
    let start = getMonoTime()
    while true:
      var avail: int32 = 0
      if not peekNamedPipe(c.outHandle, nil, 0, nil, addr avail, nil): return true
      if avail > 0: return true
      let elapsed = int(inMilliseconds(getMonoTime() - start))
      if elapsed >= ms: return false
      sleep min(10, ms - elapsed)

  proc waitChild*(c: var Child): int =
    ## The exit code (-1 when unknown).
    c.closePipe()
    if c.pid > 0: waitProcess(c.procHandle, c.exitFlag, c.exitStatus)
    result = if c.exitFlag: c.exitStatus else: -1
    closeIfValid(c.procHandle)
    if c.job != 0:
      discard closeHandle(Handle(c.job))
      c.job = 0

  proc killTree*(pid, job: int) =
    if job != 0 and terminateJobObject(Handle(job), 1) != 0: return
    # no job (assignment failed): end at least the direct child
    if pid <= 0: return
    let h = openProcess(0x0001, 0, DWORD(pid))               # PROCESS_TERMINATE
    if h != 0:
      discard terminateProcess(h, 1)
      discard closeHandle(h)

  proc flushEscalator*() = discard

  proc shutdownProctree*() = discard

  proc startChildPiped*(exe: string, args: seq[string], workDir: string,
                        stderrLog = ""): PipedChild =
    ## Starts a child with separate stdin/stdout pipes and stderr redirected to
    ## `stderrLog` (or `NUL` when empty), assigned to a kill-on-close Job Object.
    var cmd = findLaunchExe(exe)
    if cmd.len == 0: raise newException(OSError, "no such program")
    if workDir.len > 0: cmd = absolutePath(cmd)

    var sa: SECURITY_ATTRIBUTES
    sa.nLength = sizeof(SECURITY_ATTRIBUTES).int32
    sa.lpSecurityDescriptor = nil
    sa.bInheritHandle = 1

    var
      childInRd = INVALID_HANDLE_VALUE
      parentInWr = INVALID_HANDLE_VALUE
      parentOutRd = INVALID_HANDLE_VALUE
      childOutWr = INVALID_HANDLE_VALUE
      childErrWr = INVALID_HANDLE_VALUE
      pi: PROCESS_INFORMATION

    withLock spawnLock:
      try:
        if createPipe(childInRd, parentInWr, sa, 0) == 0'i32:
          raiseOSError(osLastError())
        if setHandleInformation(parentInWr, HANDLE_FLAG_INHERIT, 0) == 0'i32:
          raiseOSError(osLastError())
        if createPipe(parentOutRd, childOutWr, sa, 0) == 0'i32:
          raiseOSError(osLastError())
        if setHandleInformation(parentOutRd, HANDLE_FLAG_INHERIT, 0) == 0'i32:
          raiseOSError(osLastError())
        if stderrLog.len > 0:
          let wlog = newWideCString(stderrLog)
          childErrWr = createFileW(wlog, GENERIC_WRITE, FILE_SHARE_READ or FILE_SHARE_WRITE,
                                   addr sa, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, 0)
        if childErrWr == INVALID_HANDLE_VALUE:      # no log wanted, or none possible
          let wnul = newWideCString("NUL")
          childErrWr = createFileW(wnul, GENERIC_WRITE, FILE_SHARE_READ or FILE_SHARE_WRITE,
                                   addr sa, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, 0)
        if childErrWr == INVALID_HANDLE_VALUE: raiseOSError(osLastError())
        pi = spawnSuspended(cmd, args, workDir, childInRd, childOutWr, childErrWr)
      except OSError:
        closeIfValid(parentInWr)
        closeIfValid(parentOutRd)
        raise
      finally:
        closeIfValid(childInRd)
        closeIfValid(childOutWr)
        closeIfValid(childErrWr)

    result.pid = int(pi.dwProcessId)
    result.procHandle = pi.hProcess
    result.inHandle = parentInWr
    result.outHandle = parentOutRd
    result.job = resumeInJob(pi)

  proc writeAll*(c: var PipedChild, data: string): bool =
    if not validHandle(c.inHandle): return false
    if data.len == 0: return true
    var off = 0
    while off < data.len:
      let chunk = min(data.len - off, int(high(int32)))
      var written: int32 = 0
      if winlean.writeFile(c.inHandle, unsafeAddr data[off], int32(chunk),
                           addr written, nil) == 0:
        return false
      if written <= 0: return false
      off += int(written)
    true

  proc offer*(c: var PipedChild, data: string, start: int): int =
    ## Writes what fits of `data[start..^1]` without waiting for the child.
    ## 0 = the pipe is full, -1 = stdin is closed. Do not mix with `writeAll`.
    if not validHandle(c.inHandle): return -1
    var mode = 1'i32                                         # PIPE_NOWAIT
    if start == 0 and setNamedPipeHandleState(c.inHandle, addr mode, nil, nil) == 0: return -1
    # Small pieces, because a full pipe can refuse a large one entirely.
    var written: int32 = 0
    if winlean.writeFile(c.inHandle, unsafeAddr data[start], int32(min(data.len - start, 1024)),
                         addr written, nil) == 0: return -1
    result = int(written)

  proc readSome*(c: var PipedChild, buf: var string): int =
    readHandle(c.outHandle, buf)

  proc closeStdin*(c: var PipedChild) =
    closeIfValid(c.inHandle)

  proc closePipes*(c: var PipedChild) =
    c.closeStdin()
    closeIfValid(c.outHandle)

  proc waitExited*(c: var PipedChild) =
    waitProcess(c.procHandle, c.exitFlag, c.exitStatus)

  proc waitChild*(c: var PipedChild): int =
    c.closePipes()
    waitProcess(c.procHandle, c.exitFlag, c.exitStatus)
    result = if c.exitFlag: c.exitStatus else: -1
    closeIfValid(c.procHandle)
    if c.job != 0:
      discard closeHandle(Handle(c.job))
      c.job = 0
else:
  proc startChild*(exe: string, args: seq[string], workDir: string,
                   stdoutOnly = false): Child =
    let found = findLaunchExe(exe)
    let cmd = if found.len > 0: found else: exe      # osproc reports the failure
    if stdoutOnly: raise newException(OSError, "stdout-only capture unavailable")
    result.process = startProcess(cmd, workDir, args, nil, {poUsePath, poStdErrToStdOut})
    result.pid = result.process.processID
    # no input: close our end of the stdin pipe so a program that reads it sees
    # the end of the file at once
    result.process.inputStream.close()

  proc closePipe*(c: var Child) = discard

  proc readSome*(c: var Child, buf: var string): int =
    if c.process == nil or buf.len == 0: return 0
    c.process.outputStream.readData(addr buf[0], buf.len)

  proc waitExited*(c: var Child) =
    if c.process != nil: discard c.process.waitForExit()

  proc readable*(c: Child | PipedChild, ms: int): bool = true      # a read simply blocks

  proc hasExited*(c: Child | PipedChild): bool = false             # the read ends with the pipe

  proc waitChild*(c: var Child): int =
    if c.process == nil: return -1
    result = c.process.waitForExit()
    c.process.close()
    c.process = nil

  proc killTree*(pid, job: int) = discard

  proc flushEscalator*() = discard

  proc shutdownProctree*() = discard

  proc startChildPiped*(exe: string, args: seq[string], workDir: string,
                        stderrLog = ""): PipedChild =
    discard stderrLog
    let found = findLaunchExe(exe)
    let cmd = if found.len > 0: found else: exe      # osproc reports the failure
    result.process = startProcess(cmd, workDir, args, nil, {poUsePath})
    result.pid = result.process.processID

  proc writeAll*(c: var PipedChild, data: string): bool =
    if c.inClosed or c.process == nil: return false
    if data.len == 0: return true
    try:
      c.process.inputStream.writeData(unsafeAddr data[0], data.len)
      true
    except CatchableError:
      false

  proc offer*(c: var PipedChild, data: string, start: int): int =
    result = if c.writeAll(data[start..^1]): data.len - start else: -1

  proc readSome*(c: var PipedChild, buf: var string): int =
    if c.outClosed or c.process == nil or buf.len == 0: return 0
    try:
      c.process.outputStream.readData(addr buf[0], buf.len)
    except CatchableError:
      -1

  proc closeStdin*(c: var PipedChild) =
    if not c.inClosed and c.process != nil:
      c.inClosed = true
      try: c.process.inputStream.close()
      except CatchableError: discard

  proc closePipes*(c: var PipedChild) =
    c.closeStdin()
    c.outClosed = true

  proc waitExited*(c: var PipedChild) =
    if c.process != nil: discard c.process.waitForExit()

  proc waitChild*(c: var PipedChild): int =
    c.closePipes()
    if c.process == nil: return -1
    result = c.process.waitForExit()
    c.process.close()
    c.process = nil

proc killTree*(c: PipedChild) =
  ## Terminates `c` and any descendants in its process group / job object.
  killTree(c.pid, c.job)

when defined(posix) or defined(windows):
  const
    FirstPollUs = 50          ## first wait for a child that closed its pipe
    MaxPollUs = 10_000

  proc pauseUs(us: int) =
    when defined(posix):
      var req = Timespec(tv_sec: posix.Time(0), tv_nsec: us * 1000)
      var rem: Timespec
      discard nanosleep(req, rem)     # an early wake-up only polls sooner
    else:
      sleep max(1, us div 1000)

type ChildCapture* = tuple[ok: bool, exitCode: int, timedOut: bool, output: string,
                           cancelled: bool]

proc runChildCapture*(exe: string, args: openArray[string], workDir: string,
                      timeoutMs = 10_000, maxBytes = 1024 * 1024,
                      cancel: ptr Atomic[bool] = nil, stdoutOnly = false): ChildCapture =
  ## Runs `exe` with stdout and stderr merged (or discards stderr with
  ## `stdoutOnly` on POSIX and Windows) and collects its output (at most
  ## `maxBytes`; the rest is read and dropped so the child never blocks on a
  ## full pipe). After `timeoutMs` (a monotonic deadline, checked before every
  ## read, so a child that never stops writing is stopped too) the process
  ## tree is killed and `timedOut` is set. `ok` is true when the child ran to
  ## its end on its own and was read without error; `exitCode` is its exit
  ## code (-1 when unknown). The child is always reaped. Raises `OSError` when
  ## the program cannot be started. When `cancel` (another thread's flag) turns
  ## true the process tree is killed within one poll (50 ms) and `cancelled`
  ## is set (and `ok` is false).
  var child = startChild(exe, @args, workDir, stdoutOnly)
  var failed = false
  let deadline = getMonoTime() + initDuration(milliseconds = max(timeoutMs, 1))
  try:
    var buf = newString(4096)
    while true:
      if cancel != nil and cancel[].load:
        result.cancelled = true
        killTree(child.pid, child.job)
        break
      if getMonoTime() >= deadline:
        result.timedOut = true
        killTree(child.pid, child.job)
        break
      if not child.readable(min(50, max(1, int(inMilliseconds(deadline - getMonoTime()))))):
        continue
      let n = child.readSome(buf)
      if n < 0: failed = true
      if n <= 0: break
      let room = maxBytes - result.output.len
      if room > 0:
        let take = min(n, room)
        let oldLen = result.output.len
        result.output.setLen(oldLen + take)
        copyMem(addr result.output[oldLen], addr buf[0], take)
  except CatchableError:
    failed = true
    killTree(child.pid, child.job)
  finally:
    child.closePipe()       # a child still writing fails instead of blocking
    if not result.timedOut and not result.cancelled and not failed:
      # A child may close stdout/stderr and keep running past the deadline.
      when defined(posix) or defined(windows):
        # Usually the child is only microseconds from its exit: back off from
        # a very short wait so a fast program costs next to nothing.
        var waitUs = FirstPollUs
        while not child.hasExited():
          if cancel != nil and cancel[].load:
            result.cancelled = true
            killTree(child.pid, child.job)
            break
          if getMonoTime() >= deadline:
            result.timedOut = true
            killTree(child.pid, child.job)
            break
          let remUs = max(1, int(inMicroseconds(deadline - getMonoTime())))
          pauseUs(min(waitUs, remUs))
          waitUs = min(waitUs * 2, MaxPollUs)
    child.waitExited()
    result.exitCode = child.waitChild()
  result.ok = not failed and not result.timedOut and not result.cancelled
