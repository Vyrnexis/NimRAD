## Child processes that can be stopped as a whole tree.
##
## `startChild` runs a program with stdout and stderr merged into one pipe.
## The child leads a process group (posix) or a job object (Windows), so
## `killTree` also ends the helpers it started (the C compiler of `nim c`, the
## processes a program spawned). The read end of the pipe then reaches its end,
## because nobody keeps the write end open any more.

import std/os
when defined(posix): import std/[posix, locks, monotimes, times]
else: import std/[osproc, streams]
when defined(windows): import std/winlean

type
  Child* = object
    pid*: int
    job*: int              ## Windows: the job object handle (0 elsewhere)
    when defined(posix):
      fd: cint
    else:
      process: Process

when defined(windows):
  const
    JobObjectExtendedLimitInformation = 9'i32
    JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x00002000'i32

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

proc resolveExe(exe: string): string =
  ## A bare name ("nim") is looked up in PATH; findExe also tries the
  ## executable suffixes of the platform (nim.exe, ...).
  result = exe
  if not (exe.isAbsolute or '/' in exe or '\\' in exe):
    let found = findExe(exe)
    if found.len > 0: result = found

when defined(posix):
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

  proc startChild*(exe: string, args: seq[string], workDir: string): Child =
    ## Raises `OSError` when the program cannot be started.
    var cmd = resolveExe(exe)
    if not fileExists(cmd): raise newException(OSError, "no such program")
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
    if c.fd < 0: return 0
    while true:
      result = posix.read(c.fd, addr buf[0], buf.len)
      if result < 0 and errno == EINTR: continue
      return

  proc waitExited*(c: var Child) =
    ## Blocks until the child has ended without reaping it: until `waitChild` its
    ## pid stays its own, so `killTree` cannot hit another process.
    var info: SigInfo
    while waitid(cPPID, Id(c.pid), info, cWEXITED or cWNOWAIT) < 0:
      if errno != EINTR: return

  proc readable*(c: Child, ms: int): bool =
    ## Whether a read would not block within `ms` milliseconds (the end counts).
    if c.fd < 0: return true
    var pfd = TPollfd(fd: c.fd, events: POLLIN)
    while true:
      let r = poll(addr pfd, 1, cint(ms))
      if r < 0 and errno == EINTR: continue
      return r != 0

  const KillGraceMs = 300

  type PendingKill = object
    pid: int
    at: MonoTime

  var
    escalatorLock: Lock
    escalatorCond: Cond
    escalatorThread: Thread[void]
    escalatorStarted: bool
    escalatorStopping: bool
    pendingKills: array[64, PendingKill]
    pendingLen: int
  initLock escalatorLock
  initCond escalatorCond

  proc removePendingKill(pid: int) =
    if pid <= 0: return
    withLock escalatorLock:
      var i = 0
      while i < pendingLen:
        if pendingKills[i].pid == pid:
          dec pendingLen
          pendingKills[i] = pendingKills[pendingLen]
        else:
          inc i

  proc waitChild*(c: var Child): int =
    ## The exit code (128 + signal when it was killed).
    c.closePipe()
    var status: cint
    while waitpid(Pid(c.pid), status, 0) < 0:
      if errno != EINTR:
        removePendingKill(c.pid)
        return -1
    removePendingKill(c.pid)
    if WIFSIGNALED(status): 128 + int(WTERMSIG(status)) else: int(WEXITSTATUS(status))

  proc escalateOne(pid: int) =
    ## After the grace period: SIGKILL for what ignored the SIGTERM. Only signal
    ## while `pid` is still our unreaped child (`waitid` returns 0), so a reaped
    ## child's PID/PGID can never be killed after OS reuse.
    var info: SigInfo
    var rc: cint
    while true:
      rc = waitid(cPPID, Id(pid), info, cWEXITED or WNOHANG or cWNOWAIT)
      if rc < 0 and errno == EINTR: continue
      break
    if rc == 0:
      discard kill(Pid(-pid), SIGKILL)
      discard kill(Pid(pid), SIGKILL)

  proc escalatorLoop() {.thread.} =
    while true:
      var sleepMs = 0
      withLock escalatorLock:
        while pendingLen == 0 and not escalatorStopping:
          wait(escalatorCond, escalatorLock)
        if escalatorStopping:
          while pendingLen > 0:
            dec pendingLen
            let pid = pendingKills[pendingLen].pid
            escalateOne(pid)
          return
        let now = getMonoTime()
        var i = 0
        var nextWait = KillGraceMs
        var escalated = false
        while i < pendingLen:
          if now >= pendingKills[i].at:
            let pid = pendingKills[i].pid
            dec pendingLen
            pendingKills[i] = pendingKills[pendingLen]
            escalateOne(pid)
            escalated = true
          else:
            let rem = int(inMilliseconds(pendingKills[i].at - now))
            if rem < nextWait: nextWait = rem
            inc i
        if not escalated and pendingLen > 0:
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
      for i in 0 ..< pendingLen:
        if pendingKills[i].pid == pid: return
      if pendingLen < pendingKills.len:
        pendingKills[pendingLen] = PendingKill(
          pid: pid, at: getMonoTime() + initDuration(milliseconds = KillGraceMs))
        inc pendingLen
        if not escalatorStarted and not escalatorStopping:
          escalatorStarted = true
          createThread(escalatorThread, escalatorLoop)
        signal(escalatorCond)

  proc flushEscalator*() =
    ## Immediately sends SIGKILL to any remaining pending escalations without
    ## waiting for the grace period.
    withLock escalatorLock:
      while pendingLen > 0:
        dec pendingLen
        let pid = pendingKills[pendingLen].pid
        escalateOne(pid)

  proc shutdownProctree*() =
    ## Immediately escalates any remaining pending kills with SIGKILL and joins
    ## the escalator thread cleanly.
    var needJoin = false
    withLock escalatorLock:
      while pendingLen > 0:
        dec pendingLen
        let pid = pendingKills[pendingLen].pid
        escalateOne(pid)
      if escalatorStarted:
        escalatorStopping = true
        needJoin = true
        signal(escalatorCond)
    if needJoin:
      joinThread(escalatorThread)
      withLock escalatorLock:
        escalatorStarted = false
        escalatorStopping = false
else:
  proc startChild*(exe: string, args: seq[string], workDir: string): Child =
    let cmd = resolveExe(exe)
    result.process = startProcess(cmd, workDir, args, nil, {poUsePath, poStdErrToStdOut})
    result.pid = result.process.processID
    # no input: close our end of the stdin pipe so a program that reads it sees
    # the end of the file at once
    result.process.inputStream.close()
    when defined(windows):
      let job = createJobObjectW(nil, nil)
      if job != 0:
        var info: JobObjectExtendedLimitInfo
        info.basicLimitInformation.limitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
        discard setInformationJobObject(
          job, JobObjectExtendedLimitInformation, addr info, DWORD(sizeof(info)))
        let h = openProcess(0x0101, 0, DWORD(result.pid))     # SET_QUOTA or TERMINATE
        var assigned = false
        if h != 0:
          assigned = assignProcessToJobObject(job, h) != 0
          discard closeHandle(h)
        if assigned:
          result.job = int(job)
        else:
          discard closeHandle(job)

  proc closePipe*(c: var Child) = discard

  proc readSome*(c: var Child, buf: var string): int =
    c.process.outputStream.readData(addr buf[0], buf.len)

  proc waitExited*(c: var Child) =
    discard c.process.waitForExit()

  proc readable*(c: Child, ms: int): bool = true      # a read simply blocks

  proc waitChild*(c: var Child): int =
    result = c.process.waitForExit()
    c.process.close()
    when defined(windows):
      if c.job != 0:
        discard closeHandle(Handle(c.job))
        c.job = 0

  proc killTree*(pid, job: int) =
    when defined(windows):
      if job != 0 and terminateJobObject(Handle(job), 1) != 0: return
      # no job (assignment failed): end at least the direct child
      if pid <= 0: return
      let h = openProcess(0x0001, 0, DWORD(pid))               # PROCESS_TERMINATE
      if h != 0:
        discard terminateProcess(h, 1)
        discard closeHandle(h)

  proc flushEscalator*() = discard

  proc shutdownProctree*() = discard
