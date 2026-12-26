## Compile and run a project.
##
## * `compileProject` starts `nim c` in a worker thread; every output line and
##   the end of the build are delivered on the UI thread through nimvcl's
##   `runOnUi`, so the callbacks may touch controls. They are called from
##   `Application.run` (or `processMessages`), never from the worker.
## * `runProject` starts the built program as a child process; its stdout and
##   stderr (merged) are streamed the same way. `stopProject` kills it.
## * `compileProjectSync` / `runCapture` do the same on the calling thread
##   (tests, command-line use); they need no running UI loop.
##
## State is `idle`, `compiling` or `running`; only one thing runs at a time.
## All the non-`Sync` procs must be called from the UI thread.
##
## `runOnUi` handlers cannot capture, so the callbacks live in module globals
## that are only touched on the UI thread. The output of a job is delivered in
## batches (what one read of the pipe returned), and the worker waits while the
## UI still has a backlog, so a program that prints in a loop can neither
## flood the event queue nor use up memory. Stopping kills the whole process
## tree (see `proctree`).

import std/[os, strutils, sequtils, atomics, locks, monotimes, times, tempfiles]
import nimvcl
import ./[project, proctree, buildcheck, toolchain, fileio]
when defined(macosx): import ./sdllink

type
  BuildState* = enum bsIdle, bsCompiling, bsRunning

  BuildOptions* = object
    nimExe*: string        ## the compiler to run, "nim" = look it up in PATH
    hints*: bool           ## false adds `--hints:off`
    extraArgs*: seq[string]
    force*: bool           ## `-f`: compile everything again (`commandArgs`)
    check*: bool           ## `nim check` instead of `nim c`: no program, no stamp
    styleCheck*: bool      ## true adds `--styleCheck:hint`

  CompileResult* = object
    ok*: bool
    exe*: string           ## path of the built program (when ok)
    exitCode*: int
    lines*: seq[string]    ## compile only: the whole output (sync variant)

  LineProc* = proc(line: string)
  LinesProc* = proc(lines: seq[string])
    ## The output as it arrives: all the lines of one chunk at once.
  DoneProc* = proc(ok: bool, exe: string)
  ExitProc* = proc(exitCode: int)

const NoMainFileMsg* =
  "No Nim main file found. Open a .nim file or choose Set as Main File in Project Manager."

proc defaultBuildOptions*(): BuildOptions =
  BuildOptions(nimExe: "nim", hints: false)

# ---------------------------------------------------------------- arguments

# macOS: programs link SDL at build time (see sdllink.nim for why).
proc sdlLinkArgs(): seq[string] =
  when defined(macosx):
    for l in SdlLibs: result.add "--dynlibOverride:" & l
    result.add "--passL:" & sdlPassL()

proc buildFlagError*(p: Project, prof: BuildProfile, opts = defaultBuildOptions()): string =
  ## Non-empty actionable error when `p.nimFlags`, `prof.compilerArgs`, or
  ## `opts.extraArgs` contains a compiler flag that conflicts with NimRAD's
  ## single managed output path or isolated profile nimcache.
  # the profile set this build goes by: `prof` as it is (not the project's entry
  # of that ID, which may differ or be gone), also in the automatic import retry
  let badProfiles = p.validateProjectProfiles(p.effectiveProfiles(prof), allowedRetired = [prof.id])
  if badProfiles.len > 0: return badProfiles
  let badProj = compilerFlagError(p.nimFlags)
  if badProj.len > 0: return badProj
  let badMode = modeFlagError(p.nimFlags & p.defines.mapIt("-d:" & it))
  if badMode.len > 0: return badMode
  let badProfOut = conflictingOutputFlag(prof.compilerArgs)
  if badProfOut.len > 0:
    return "Remove '" & badProfOut & "' from profile '" & prof.name &
           "' compiler flags. NimRAD must compile a linked executable and launch it separately."
  let badProfCache = conflictingNimcacheFlag(prof.compilerArgs)
  if badProfCache.len > 0:
    return "Remove '" & badProfCache & "' from profile '" & prof.name &
           "' compiler flags. Set the profile's Nimcache folder instead."
  compilerFlagError(opts.extraArgs)

proc buildFlagError*(p: Project, opts = defaultBuildOptions()): string =
  buildFlagError(p, p.activeBuildProfile, opts)

proc compileArgsFor(p: Project, prof: BuildProfile, paths: BuildPaths, mainPath: string,
                    opts: BuildOptions): seq[string] =
  result = @["c", "--colors:off", "--listFullPaths:on"]
  # the compiler leaves the list of the files it read next to its cache, which
  # is what `isUpToDate` works from (see buildcheck)
  result.add "-d:nimBetterRun"
  if not opts.hints: result.add "--hints:off"
  if opts.styleCheck: result.add "--styleCheck:hint"
  result.add "--errorMax:100"             # list all the errors, as Delphi does (nimFlags may override)
  result.add p.nimFlags
  result.add profileModeFlags(prof.buildMode, p.nimFlags & prof.compilerArgs)
  result.add prof.compilerArgs
  for d in p.defines:
    result.add "-d:" & d
  if p.title.len > 0: result.add "-d:appTitle=" & p.title
  if p.version.len > 0: result.add "-d:appVersion=" & p.version
  if p.usesNimvcl():
    let src = p.nimvclSrc
    if src.len > 0: result.add "--path:" & src
    result.add sdlLinkArgs()
  result.add opts.extraArgs
  # A project's nim.cfg can suppress linking and still return success, leaving
  # a previous binary at the expected path. A Run build always needs a link.
  # Nim 2.4.0-2.4.2 generates code in a second `nim --compileOnly` that gets the
  # same arguments; our `--compileOnly:off` would turn that off again and each
  # child would start another, until the process limit stops them (macOS).
  result.add ["--run:off", "--genScript:off", "--compileOnly:off", "--noLinking:off", "--spawnCodegen:off"]
  # last, so that nothing before it (the flags above, a nim.cfg) can move the cache
  let cacheDir = if paths.nimcachePath.len > 0: paths.nimcachePath
                 else: paths.outputPath / "nimcache"
  result.add "--nimcache:" & cacheDir
  result.add "--outdir:" & paths.outputPath
  result.add "--out:" & paths.exePath
  result.add mainPath

proc compileArgs*(p: Project, prof: BuildProfile, opts = defaultBuildOptions()): seq[string] =
  ## Arguments of the `nim` command for `prof` (without the executable itself).
  compileArgsFor(p, prof, p.buildPaths(prof), p.mainPath, opts)

proc compileArgs*(p: Project, opts = defaultBuildOptions()): seq[string] =
  ## Arguments of the `nim` command for the active profile.
  compileArgs(p, p.activeBuildProfile, opts)

proc applyCommandOpts(args: seq[string], opts: BuildOptions): seq[string] =
  result = args
  if opts.check: result[0] = "check"
  if opts.force: result.insert("-f", 1)

proc commandArgs*(p: Project, prof: BuildProfile, opts = defaultBuildOptions()): seq[string] =
  ## What is really run for `prof`: `compileArgs` with `check` and `force` applied.
  applyCommandOpts(p.compileArgs(prof, opts), opts)

proc commandArgs*(p: Project, opts = defaultBuildOptions()): seq[string] =
  ## What is really run: `compileArgs` with `check` and `force` applied. These
  ## two are not part of `compileArgs`, so the record of a build (`buildcheck`)
  ## stays the same for a forced build.
  applyCommandOpts(p.compileArgs(opts), opts)

# ----------------------------------------------------------- process streams

type JobCtl = object
  lock: Lock             # guards pid and job: a kill never meets a reaped pid or a closed handle
  pid: int
  job: int               # Windows job object of the process
  live: bool             # a job was started and has not reached its end
  stop: Atomic[bool]

proc publish(ctl: ptr JobCtl, child: Child) =
  withLock ctl.lock:
    ctl.pid = child.pid
    ctl.job = child.job
    if ctl.stop.load: killTree(ctl.pid, ctl.job)    # stop requested before the pid was known

proc begin(ctl: ptr JobCtl) =
  withLock ctl.lock:
    ctl.pid = 0
    ctl.job = 0
    ctl.live = true

proc release(ctl: ptr JobCtl) =
  ## Called before the child is reaped (and its job closed): from here on a stop
  ## has nothing to kill, and nothing to cancel.
  withLock ctl.lock:
    ctl.pid = 0
    ctl.job = 0
    ctl.live = false

proc requestStop(ctl: ptr JobCtl): bool =
  ## Kills the job; false when it had already ended (nothing was cancelled).
  withLock ctl.lock:
    if ctl.live:
      ctl.stop.store true
      killTree(ctl.pid, ctl.job)
      result = true

const
  DrainQuietMs = 50      ## after the child ended: this long without output ends the read
  DrainMaxMs = 1000      ## ... and this long at most, however much a descendant writes

const MaxLineLen* = 65536      ## cap on a single line without '\n' before hard-wrapping

proc streamProcess(exe: string, args: seq[string], workDir: string,
                   emit: proc(lines: seq[string]) {.gcsafe.}, ctl: ptr JobCtl,
                   startErr: ptr string = nil): int =
  ## Runs the process with stdout and stderr merged, calling `emit` with the
  ## lines of every chunk read, and returns its exit code (-1 when it cannot
  ## be started).
  var child: Child
  try:
    child = startChild(exe, args, workDir)
  except CatchableError as e:
    if ctl != nil: ctl.release()
    let msg = "cannot start " & exe & ": " & e.msg
    if startErr != nil: startErr[] = msg
    else: emit @[msg]
    return -1
  if ctl != nil: ctl.publish child
  try:
    var buf = newString(16384)
    var acc = ""
    var scanStart = 0
    var exited = false
    var drainEnd = getMonoTime()
    while true:
      if not child.readable(if exited: DrainQuietMs else: 100):
        if acc.len > 0 and acc[^1] != '\r':
          emit @[acc]                    # a partial line (a prompt) must not wait for its newline
          acc.setLen 0
          scanStart = 0
        if exited: break                 # the child is gone and the pipe went quiet
        if child.hasExited:
          # A descendant may keep the pipe open for good: read what is left for
          # a short while instead of waiting for the end of the pipe.
          exited = true
          drainEnd = getMonoTime() + initDuration(milliseconds = DrainMaxMs)
        continue
      if not exited and child.hasExited:  # a descendant that never pauses must not hide the exit
        exited = true
        drainEnd = getMonoTime() + initDuration(milliseconds = DrainMaxMs)
      if exited and getMonoTime() > drainEnd: break
      let n = child.readSome(buf)
      if n <= 0: break
      let oldLen = acc.len
      acc.setLen(oldLen + n)
      copyMem(addr acc[oldLen], addr buf[0], n)
      var batch: seq[string]
      var lineStart = 0
      var scanPos = scanStart
      while scanPos < acc.len:
        let nl = acc.find('\n', scanPos)
        if nl < 0: break
        while nl - lineStart > MaxLineLen:
          batch.add acc[lineStart ..< lineStart + MaxLineLen]
          lineStart += MaxLineLen
        var line = acc[lineStart ..< nl]
        if line.endsWith('\r'): line.setLen line.len - 1
        batch.add line
        lineStart = nl + 1
        scanPos = lineStart
      while acc.len - lineStart >= MaxLineLen:
        batch.add acc[lineStart ..< lineStart + MaxLineLen]
        lineStart += MaxLineLen
      if lineStart >= acc.len:
        acc.setLen 0
      elif lineStart > 0:
        acc = acc[lineStart .. ^1]
      scanStart = acc.len
      if batch.len > 0: emit batch
    if acc.len > 0: emit @[acc]
  except CatchableError:
    killTree(child.pid, child.job)       # nobody reads its output any more
    raise
  finally:
    child.closePipe()                    # unblock a child still writing if readSome failed early
    child.waitExited()                   # always: the child is never left unwaited
    if ctl != nil: ctl.release()         # ... and no kill can reach its pid once it is reaped
    result = child.waitChild()

var failBackupCleanup* = false
  ## Test hook: makes the removal of the set-aside executable fail.

proc runCompiler(nimExe: string, args: seq[string], dir, target: string,
                 emit: proc(lines: seq[string]) {.gcsafe.}, ctl: ptr JobCtl,
                 startErr: ptr string = nil): int =
  # Nim can legitimately skip relinking an existing executable. Set it aside
  # so a successful no-op cannot pass for a build, even on coarse filesystems.
  var backup = ""
  if target.len > 0 and fileExists(target):
    let tmp = createTempDir(".nimrad-", "", target.parentDir)
    backup = tmp / target.extractFilename
    try: moveFile(target, backup)
    except OSError:
      removeDir(tmp)
      raise
  var built = false
  try:
    result = streamProcess(nimExe, args, dir, emit, ctl, startErr)
    if result == 0 and target.len > 0 and (ctl == nil or not ctl.stop.load):
      built = fileExists(target)
      if not built:
        emit @["Build completed without producing expected executable: " & target]
        result = -1
  finally:
    if backup.len > 0:
      # Cleanup must never turn a finished build into a failure (on Windows the
      # old program may still be running and cannot be deleted): note it instead.
      try:
        if built:
          {.cast(gcsafe).}:
            if failBackupCleanup: raise newException(OSError, "simulated: file in use")
          removeFile(backup)
        else: moveFile(backup, target)
        removeDir(backup.parentDir)
      except OSError as e:
        emit @[if built: "Note: the previous executable could not be removed (" & backup &
                 "): " & e.msg & ". Delete that folder when the program is closed."
               else: "Note: the previous executable could not be put back: " & e.msg &
                 ". It is kept as " & backup & "."]

# --------------------------------------------------------------- sync variants

proc buildPathsFor(p: Project, prof: BuildProfile, mainPath: string): BuildPaths =
  result = p.buildPaths(prof)
  if mainPath.len > 0:
    let wantExe = result.outputPath / (mainPath.splitFile.name.addFileExt(ExeExt))
    if result.exePath.len == 0 or cmpPaths(result.exePath, wantExe) != 0:
      result.exePath = wantExe

proc isUpToDate*(p: Project, prof: BuildProfile, opts = defaultBuildOptions()): bool =
  ## Whether the program of the last successful build of `prof` is still what
  ## building now would give (see `buildcheck`); false at any doubt.
  if not p.hasMainFile(): return false
  if p.buildFlagError(prof, opts).len > 0: return false
  let paths = p.buildPaths(prof)
  let mainPath = p.mainPath
  let args = compileArgsFor(p, prof, paths, mainPath, opts)
  fileExists(paths.exePath) and buildcheck.isUpToDate(paths, args, resolveNimExeCached(opts.nimExe))

proc isUpToDate*(p: Project, opts = defaultBuildOptions()): bool =
  isUpToDate(p, p.activeBuildProfile, opts)

proc collectLines(lines: ref seq[string], onLine: LineProc): proc(ls: seq[string]) {.gcsafe.} =
  ## The `emit` of `streamProcess` that keeps every line and passes it on.
  result = proc(ls: seq[string]) {.gcsafe.} =
    {.cast(gcsafe).}:
      for l in ls:
        lines[].add l
        if onLine != nil: onLine(l)

proc compileProjectSync*(p: Project, prof: BuildProfile, onLine: LineProc = nil,
                         opts = defaultBuildOptions(), mainPath = ""): CompileResult =
  ## Compiles `prof` on the calling thread; `onLine` (optional) gets each line,
  ## and all lines are also returned in `lines`.
  let effectiveMain = if mainPath.len > 0: mainPath else: p.mainPath
  if effectiveMain.len == 0:
    if onLine != nil: onLine(NoMainFileMsg)
    return CompileResult(ok: false, exitCode: -1, lines: @[NoMainFileMsg], exe: "")
  let flagErr = p.buildFlagError(prof, opts)
  if flagErr.len > 0:
    if onLine != nil: onLine(flagErr)
    return CompileResult(ok: false, exitCode: -1, lines: @[flagErr], exe: "")
  let paths = p.buildPathsFor(prof, effectiveMain)
  let args = compileArgsFor(p, prof, paths, effectiveMain, opts)
  let nimExe = resolveNimExe(opts.nimExe)
  createDir paths.outputPath
  if paths.nimcachePath.len > 0: createDir paths.nimcachePath
  let lines = new seq[string]
  let snap = takeSnapshot(paths, args, nimExe)
  let target = if opts.check: "" else: paths.exePath
  let code = runCompiler(nimExe, applyCommandOpts(args, opts), paths.dir, target,
                         collectLines(lines, onLine), nil)
  if code == 0 and not opts.check: recordBuild(paths, snap)
  result = CompileResult(ok: code == 0, exitCode: code, lines: lines[],
                         exe: if code == 0: target else: "")

proc compileProjectSync*(p: Project, onLine: LineProc = nil,
                         opts = defaultBuildOptions()): CompileResult =
  compileProjectSync(p, p.activeBuildProfile, onLine, opts)

proc runCapture*(exe: string, args: seq[string] = @[], workDir = "",
                 onLine: LineProc = nil): tuple[exitCode: int, lines: seq[string]] =
  ## Runs a program on the calling thread and collects its merged output.
  let lines = new seq[string]
  let code = streamProcess(exe, args, workDir, collectLines(lines, onLine), nil)
  (code, lines[])

# ------------------------------------------------------------- async variants

const MaxBacklog = 16          ## batches the UI may be behind before the worker waits

type
  JobKind = enum jkCompile, jkRun

  JobArgs = object
    kind: JobKind
    gen: int
    exe: string
    args: seq[string]
    compileArgs: seq[string]
    paths: BuildPaths
    recordStamp: bool
    dir: string
    outExe: string

  LinesMsg = object
    kind: JobKind
    gen: int
    lines: seq[string]

  DoneMsg = object
    kind: JobKind
    gen: int
    code: int
    exe: string
    startErr: string

var
  ctls: array[JobKind, JobCtl]          # shared with the workers
  threads: array[JobKind, Thread[JobArgs]]
  threadUsed: array[JobKind, bool]      # UI thread only from here on
  curGen: array[JobKind, int]           # UI thread only; ignores stale messages after shutdown
  backlog: Atomic[int]                  # batches sent and not yet delivered
  gState = bsIdle
  gCancelled = false
  gStartError = ""
  gOnLines: array[JobKind, LinesProc]
  gOnCompileDone: DoneProc
  gOnExit: ExitProc

for k in JobKind: initLock ctls[k].lock

proc buildState*(): BuildState = gState

proc wasCancelled*(): bool =
  ## Whether the job that just ended (see the `onDone` / `onExit` callbacks) was
  ## stopped by `cancelCompile` / `stopProject`.
  gCancelled

proc startError*(): string =
  ## Non-empty when the job that just ended failed to start its child process.
  gStartError

proc deliverLines(m: LinesMsg) =
  if m.gen != curGen[m.kind]: return
  discard backlog.fetchSub 1
  let cb = gOnLines[m.kind]
  if cb != nil: cb(m.lines)

proc deliverDone(m: DoneMsg) =
  if m.gen != curGen[m.kind]: return
  gState = bsIdle
  gStartError = m.startErr
  gOnLines[m.kind] = nil
  case m.kind
  of jkCompile:
    let ok = m.code == 0 and not gCancelled
    let cb = gOnCompileDone
    gOnCompileDone = nil
    if cb != nil: cb(ok, if ok: m.exe else: "")
  of jkRun:
    let cb = gOnExit
    gOnExit = nil
    if cb != nil: cb(m.code)

proc worker(a: JobArgs) {.thread.} =
  let kind = a.kind
  let gen = a.gen
  var code = -1
  var outExe = a.outExe
  var startErr = ""
  let emit = proc(ls: seq[string]) {.gcsafe.} =
    # let the UI catch up instead of piling batches into its queue; once
    # stopped, drop further output instead of flooding `runOnUi` during kill grace
    while backlog.load >= MaxBacklog:
      if ctls[kind].stop.load: return
      sleep 2
    if ctls[kind].stop.load: return
    discard backlog.fetchAdd 1
    runOnUi(LinesMsg(kind: kind, gen: gen, lines: ls), deliverLines)
  try:
    {.cast(gcsafe).}:
      let exe = if kind == jkCompile: resolveNimExe(a.exe) else: a.exe
      var snap: Snapshot
      if kind == jkCompile and a.recordStamp and not ctls[kind].stop.load:
        snap = takeSnapshot(a.paths, a.compileArgs, exe)
      if ctls[kind].stop.load:
        addr(ctls[kind]).release()
      else:
        if kind == jkCompile:
          code = runCompiler(exe, a.args, a.dir, a.outExe, emit, addr ctls[kind], addr startErr)
          if a.recordStamp and code == 0 and not ctls[kind].stop.load:
            recordBuild(a.paths, snap)
        else:
          code = streamProcess(exe, a.args, a.dir, emit, addr ctls[kind])
  except CatchableError as e:
    code = -1
    outExe = ""
    try: emit @["internal error: " & e.msg]
    except CatchableError: discard
  finally:
    # the IDE leaves its busy state only through this message: it is always sent
    runOnUi(DoneMsg(kind: kind, gen: gen, code: code, exe: outExe, startErr: startErr), deliverDone)

proc startJob(kind: JobKind, a: JobArgs, onLines: LinesProc) =
  if threadUsed[kind]:
    joinThread threads[kind]      # the previous worker has delivered its end
    threadUsed[kind] = false
  inc curGen[kind]
  var args = a
  args.gen = curGen[kind]
  ctls[kind].stop.store false
  addr(ctls[kind]).begin()
  backlog.store 0
  gCancelled = false
  gStartError = ""
  gOnLines[kind] = onLines
  try:
    createThread(threads[kind], worker, args)
    threadUsed[kind] = true
  except CatchableError:
    addr(ctls[kind]).release()
    gOnLines[kind] = nil
    raise

proc eachLine(onLine: LineProc): LinesProc =
  if onLine == nil: return nil
  result = proc(lines: seq[string]) =
    for l in lines: onLine(l)

proc deliverStartFailure(flagErr: string, onLines: LinesProc, onDone: DoneProc) =
  ## A build that cannot start: the error comes as the output of a build that
  ## failed, so that the caller needs no second path.
  if threadUsed[jkCompile]:
    joinThread threads[jkCompile]
    threadUsed[jkCompile] = false
  inc curGen[jkCompile]
  let gen = curGen[jkCompile]
  gState = bsCompiling
  gCancelled = false
  gStartError = ""
  gOnLines[jkCompile] = onLines
  gOnCompileDone = onDone
  backlog.store 1
  runOnUi(LinesMsg(kind: jkCompile, gen: gen, lines: @[flagErr]), deliverLines)
  runOnUi(DoneMsg(kind: jkCompile, gen: gen, code: -1, exe: ""), deliverDone)

proc compileProject*(p: Project, prof: BuildProfile, onLines: LinesProc, onDone: DoneProc,
                     opts = defaultBuildOptions(), mainPath = ""): bool =
  ## Starts the compiler for `prof` in a worker thread. Returns false (and does
  ## nothing) when a build or program is already running. `onLines` and `onDone`
  ## run on the UI thread; `onDone(ok, exe)` gets `exe = ""` when the build failed.
  if gState != bsIdle: return false
  let effectiveMain = if mainPath.len > 0: mainPath else: p.mainPath
  if effectiveMain.len == 0:
    deliverStartFailure(NoMainFileMsg, onLines, onDone)
    return true
  let flagErr = p.buildFlagError(prof, opts)
  if flagErr.len > 0:
    deliverStartFailure(flagErr, onLines, onDone)
    return true
  gState = bsCompiling
  gOnCompileDone = onDone
  try:
    let paths = p.buildPathsFor(prof, effectiveMain)
    createDir paths.outputPath
    if paths.nimcachePath.len > 0: createDir paths.nimcachePath
    let cArgs = compileArgsFor(p, prof, paths, effectiveMain, opts)
    # the worker resolves a bare `nim` (it may run `nim dump`), not the UI thread
    startJob(jkCompile, JobArgs(kind: jkCompile, exe: opts.nimExe, args: applyCommandOpts(cArgs, opts),
                                compileArgs: if opts.check: @[] else: cArgs,
                                paths: if opts.check: BuildPaths() else: paths,
                                recordStamp: not opts.check,
                                dir: paths.dir,
                                outExe: if opts.check: "" else: paths.exePath), onLines)
    true
  except CatchableError:
    gState = bsIdle
    gOnCompileDone = nil
    raise

proc fileBuildPaths*(p: Project, prof: BuildProfile, srcPath: string): BuildPaths =
  ## Where `prof` builds another program of the project (a test file): below
  ## `<profile output>/tests`, mirroring the path of `srcPath` in the project
  ## folder, with a nimcache of its own so the project's build record and cache
  ## stay what they were.
  result = p.buildPaths(prof)
  var rel = ""
  try: rel = relPosix(canonicalPath(srcPath), canonicalPath(p.dir))
  except CatchableError: discard
  if rel.len == 0 or rel.startsWith(".."): rel = srcPath.extractFilename
  let (dir, stem, _) = splitFile(rel)
  let base = result.outputPath / "tests"
  result.nimcachePath =
    if prof.nimcacheDir.len > 0: result.nimcachePath / "tests"
    else: base / "nimcache"
  result.outputPath = if dir.len > 0: base / "bin" / dir else: base / "bin"
  result.exePath = result.outputPath / stem.addFileExt(ExeExt)
  result.filePath = srcPath

proc fileBuildError*(p: Project, prof: BuildProfile, paths: BuildPaths): string =
  ## Non-empty error when a file build of `prof` would write outside the
  ## folders the profile's validation approved. Those are checked as the
  ## profile's own output and nimcache; the `tests` folders below them are not
  ## (a link at `<output>/tests` or deeper could lead anywhere), so what the
  ## build will really open is resolved and must lie inside them.
  let approved = [resolveDestination(p.profileOutputPath(prof)),
                  resolveDestination(p.profileNimcachePath(prof))]
  for (path, what) in [(paths.outputPath, "output folder"), (paths.nimcachePath, "nimcache folder")]:
    if path.len == 0: continue
    let real = resolveDestination(path)
    if not approved.anyIt(insideDestination(real, it)):
      return "The " & what & " of the test build (" & toPosixPath(real) & ") is outside the " &
             "folders of profile '" & prof.name & "': a link below them leads elsewhere. Remove the link."
  if paths.exePath.len > 0 and symlinkExists(paths.exePath):
    return "The test program " & toPosixPath(paths.exePath) & " is a link. Remove it."

proc compileFile*(p: Project, prof: BuildProfile, srcPath: string, paths: BuildPaths,
                  onLines: LinesProc, onDone: DoneProc, opts = defaultBuildOptions()): bool =
  ## Like `compileProject`, for the program `srcPath` of the project built with
  ## `prof`'s settings into `paths` (see `fileBuildPaths`). No build record is
  ## kept: the program is always compiled (the compiler's own cache makes that
  ## quick when nothing changed).
  if gState != bsIdle: return false
  var flagErr = p.buildFlagError(prof, opts)
  if flagErr.len == 0: flagErr = p.fileBuildError(prof, paths)
  if flagErr.len > 0:
    deliverStartFailure(flagErr, onLines, onDone)
    return true
  gState = bsCompiling
  gOnCompileDone = onDone
  try:
    createDir paths.outputPath
    if paths.nimcachePath.len > 0: createDir paths.nimcachePath
    let cArgs = compileArgsFor(p, prof, paths, srcPath, opts)
    startJob(jkCompile, JobArgs(kind: jkCompile, exe: opts.nimExe, args: applyCommandOpts(cArgs, opts),
                                recordStamp: false, dir: paths.dir, outExe: paths.exePath), onLines)
    true
  except CatchableError:
    gState = bsIdle
    gOnCompileDone = nil
    raise

proc compileProject*(p: Project, onLines: LinesProc, onDone: DoneProc,
                     opts = defaultBuildOptions()): bool =
  compileProject(p, p.activeBuildProfile, onLines, onDone, opts)

proc compileProject*(p: Project, onLine: LineProc, onDone: DoneProc,
                     opts = defaultBuildOptions()): bool =
  compileProject(p, p.activeBuildProfile, eachLine(onLine), onDone, opts)

proc runProject*(p: Project, exe: string, args: seq[string], workDir: string,
                 onLines: LinesProc, onExit: ExitProc): bool =
  ## Starts `exe` with explicit structured `args` and `workDir` (never via a shell).
  ## Output goes to `onLines`, and `onExit(code)` is called when it ends.
  if gState != bsIdle or exe.len == 0 or not fileExists(exe): return false
  let dir = if workDir.len > 0: workDir else: p.dir
  gState = bsRunning
  gOnExit = onExit
  try:
    startJob(jkRun, JobArgs(kind: jkRun, exe: exe, args: args, dir: dir,
                            outExe: exe), onLines)
    true
  except CatchableError:
    gState = bsIdle
    gOnExit = nil
    raise

proc runProject*(p: Project, prof: BuildProfile, exe: string,
                 onLines: LinesProc, onExit: ExitProc): bool =
  ## Starts `exe` with `prof`'s structured run arguments and working directory.
  runProject(p, exe, p.profileRunArgs(prof), p.profileWorkingDir(prof), onLines, onExit)

proc runProject*(p: Project, exe: string, onLines: LinesProc, onExit: ExitProc): bool =
  ## Starts `exe` with the active profile's run arguments and working directory.
  runProject(p, p.activeBuildProfile, exe, onLines, onExit)

proc runProject*(p: Project, exe: string, onLine: LineProc, onExit: ExitProc): bool =
  runProject(p, exe, eachLine(onLine), onExit)

proc runProject*(p: Project, onLines: LinesProc, onExit: ExitProc): bool =
  ## Starts the built program (`exePath`) with the active profile's run arguments.
  runProject(p, p.exePath, onLines, onExit)

proc runProject*(p: Project, onLine: LineProc, onExit: ExitProc): bool =
  runProject(p, p.exePath, eachLine(onLine), onExit)

proc stopJob(kind: JobKind) =
  if addr(ctls[kind]).requestStop(): gCancelled = true

proc stopProject*() =
  ## Kills the running program and everything it started (its `onExit` still
  ## fires). No-op otherwise.
  if gState == bsRunning: stopJob jkRun

proc cancelCompile*() =
  ## Kills a running compiler and its helpers (`onDone(false, "")` still fires).
  if gState == bsCompiling: stopJob jkCompile

proc shutdownBuilder*() =
  ## Cancels any active compile or run job, joins all worker threads cleanly,
  ## and flushes/stops the process-tree kill escalator so no background thread
  ## can race with `Application.shutdown`.
  for k in JobKind:
    stopJob k
    ctls[k].stop.store true
    inc curGen[k]
    gOnLines[k] = nil
  gState = bsIdle
  gStartError = ""
  gOnCompileDone = nil
  gOnExit = nil
  for k in JobKind:
    if threadUsed[k]:
      joinThread threads[k]
      threadUsed[k] = false
  shutdownProctree()
