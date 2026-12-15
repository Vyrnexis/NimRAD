## Event-based filesystem watcher backed by vendored septag/dmon (BSD-2-Clause).
##
## * Watches a single project directory recursively on a background OS thread
##   (inotify on Linux/FreeBSD >= 15, FSEvents on macOS, ReadDirectoryChangesW
##   on Windows).
## * Path filtering and event queueing run in C (`third_party/dmon/dmon_shim.c`)
##   so the foreign OS thread never allocates Nim GC memory.
## * Zero UI / SDL / nimvcl imports: `mainform` wires `setWatchPoster` to
##   `runOnUi(deliverWatchSignal)` and `ideeditors` installs the UI-thread
##   handler via `setWatchHandler`.
## * `startFileWatch` returns `false` when watching is unavailable or fails,
##   so the IDE falls back to periodic polling cleanly.
## * `shutdownFileWatch` stops the watch and joins dmon's background thread
##   (also registered via `addExitProc` so tests and CLI runs always exit cleanly).

import std/[atomics, exitprocs, os, strutils]

when defined(macosx):
  {.passL: "-framework CoreServices -framework CoreFoundation".}
elif defined(linux) or defined(freebsd):
  {.passL: "-lpthread".}

const FileWatchSupported* = not defined(windows) or defined(nimradDmonWindows)
  ## Windows uses polling for now: the dmon thread crashed the Windows CI test
  ## programs. `-d:nimradDmonWindows` turns it on there for testing.

when defined(windows) and defined(nimradDmonWindows):
  {.passC: "-DNIMRAD_DMON_WINDOWS".}

{.compile: "third_party/dmon/dmon_shim.c".}

type
  CDrainItemCb = proc(path: cstring, pathLen: cint, ctx: pointer) {.cdecl.}

  WatchBatch* = object
    paths*: seq[string]      ## relative POSIX paths changed since the last drain
    overflow*: bool          ## true when a burst exceeded the C queue cap
    gitChanged*: bool        ## true when `.git/HEAD`, `.git/index`, `.git/refs/...`, etc. changed

  WatchPoster* = proc() {.nimcall, gcsafe, raises: [].}
  WatchHandler* = proc(batch: WatchBatch)

proc nimrad_dmon_prepare_relay() {.importc, cdecl.}
proc nimrad_dmon_wait_event(): bool {.importc, cdecl.}
proc nimrad_dmon_start(rootdir, extraIgnore: cstring): bool {.importc, cdecl.}
proc nimrad_dmon_stop() {.importc, cdecl.}
proc nimrad_dmon_shutdown() {.importc, cdecl.}
proc nimrad_dmon_is_watching(): bool {.importc, cdecl.}
proc nimrad_dmon_is_initialized(): bool {.importc, cdecl.}
proc nimrad_dmon_drain(itemCb: CDrainItemCb, ctx: pointer,
                       outOverflow, outGitChanged: ptr bool) {.importc, cdecl.}

const
  IgnoredDirNames = ["build", "nimcache", ".nimcache", "node_modules", ".claude"]
  RelevantGitFiles = [
    "HEAD", "index", "packed-refs",
    "MERGE_HEAD", "REBASE_HEAD", "CHERRY_PICK_HEAD", "ORIG_HEAD", "FETCH_HEAD"
  ]

# --------------------------------------------------------- pure path filtering

proc normalizeWatchRel*(path: string): string =
  ## Normalizes a relative path to POSIX `/` form without leading `./` or `/`.
  var s = path.replace('\\', '/')
  var i = 0
  while i < s.len and s[i] == '/': inc i
  while i + 1 < s.len and s[i] == '.' and s[i + 1] == '/':
    i += 2
    while i < s.len and s[i] == '/': inc i
  var outStr = newStringOfCap(s.len - i)
  while i < s.len:
    let c = s[i]
    if c == '/' and outStr.len > 0 and outStr[^1] == '/':
      inc i
      continue
    outStr.add c
    inc i
  while outStr.len > 0 and outStr[^1] == '/':
    outStr.setLen(outStr.len - 1)
  outStr

proc isRelevantGitPath*(relPath: string): bool =
  ## True for `.git/` files that signal a branch switch, commit, reset, or
  ## index update (ignoring lockfiles and `.git/objects`, `.git/logs`, etc.).
  let norm = normalizeWatchRel(relPath)
  if not norm.startsWith(".git/"): return false
  let sub = norm[5 .. ^1]
  if sub.len == 0 or sub.endsWith(".lock"): return false
  if sub in RelevantGitFiles: return true
  sub.startsWith("refs/")

proc shouldIgnoreWatchPath*(relPath: string, extraIgnore = ""): bool =
  ## Mirrors `dmon_shim.c`: true when `relPath` lies in build/cache directories,
  ## `extraIgnore`, or irrelevant `.git/` internals.
  let norm = normalizeWatchRel(relPath)
  if norm.len == 0: return true
  if norm == ".git": return true
  if norm.startsWith(".git/"):
    return not isRelevantGitPath(norm)
  let extra = normalizeWatchRel(extraIgnore)
  if extra.len > 0 and (norm == extra or norm.startsWith(extra & "/")):
    return true
  for seg in norm.split('/'):
    if seg in IgnoredDirNames:
      return true
  false

# --------------------------------------------------------- watcher lifecycle

var
  gPosterPtr: Atomic[pointer]
  gRelayThread: Thread[void]
  gRelayRunning: bool           ## UI thread only
  gHandler: WatchHandler        ## UI thread only
  gWatchedDir: string           ## UI thread only
  fileWatchForceFail*: bool     ## Test seam: force `startFileWatch` to fail

proc relayWorker() {.thread.} =
  while nimrad_dmon_wait_event():
    let raw = gPosterPtr.load(moAcquire)
    if raw != nil:
      let poster = cast[WatchPoster](raw)
      poster()

proc ensureRelayStarted() =
  if gRelayRunning: return
  createThread(gRelayThread, relayWorker)
  gRelayRunning = true

proc stopRelay() =
  if not gRelayRunning: return
  joinThread(gRelayThread)
  gRelayRunning = false

proc setWatchPoster*(poster: WatchPoster) =
  ## Installs (or clears when `nil`) the UI-thread wake poster called from the
  ## Nim relay thread when new filesystem events are queued.
  gPosterPtr.store(cast[pointer](poster), moRelease)

proc setWatchHandler*(handler: WatchHandler) =
  ## Installs (or clears) the UI-thread consumer invoked by `deliverWatchSignal`.
  gHandler = handler

proc onDrainItem(path: cstring, pathLen: cint, ctx: pointer) {.cdecl.} =
  if path == nil or pathLen <= 0 or ctx == nil: return
  let batch = cast[ptr WatchBatch](ctx)
  var s = newString(pathLen)
  copyMem(addr s[0], path, pathLen)
  batch.paths.add s

proc drainWatchBatch*(): WatchBatch =
  ## Drains all queued events since the last drain. Must be called on the UI thread.
  var ov = false
  var gitCh = false
  nimrad_dmon_drain(onDrainItem, addr result, addr ov, addr gitCh)
  result.overflow = ov
  result.gitChanged = gitCh

proc deliverWatchSignal*() {.nimcall.} =
  ## UI-thread entry point queued via `runOnUi` by the poster.
  let batch = drainWatchBatch()
  if batch.paths.len == 0 and not batch.overflow and not batch.gitChanged:
    return
  let h = gHandler
  if h != nil: h(batch)

proc startFileWatch*(dir: string, extraIgnore = ""): bool =
  ## Starts watching `dir` recursively, stopping any previous watch first.
  ## Returns `false` if watching cannot start (caller should keep polling).
  gWatchedDir = ""
  if not FileWatchSupported or fileWatchForceFail or dir.len == 0 or not dirExists(dir):
    nimrad_dmon_stop()
    return false
  let absDir = normalizedPath(absolutePath(dir))
  if not dirExists(absDir):
    nimrad_dmon_stop()
    return false
  let extra = normalizeWatchRel(extraIgnore)
  if not gRelayRunning:
    nimrad_dmon_prepare_relay()
  if nimrad_dmon_start(absDir.cstring, extra.cstring):
    ensureRelayStarted()
    gWatchedDir = absDir
    return true
  false

proc stopFileWatch*() =
  ## Stops watching the current directory and drops queued events.
  gWatchedDir = ""
  nimrad_dmon_stop()

proc shutdownFileWatch*() =
  ## Stops any watch and shuts down/joins dmon's background thread and the Nim
  ## relay thread cleanly. Idempotent.
  gWatchedDir = ""
  gHandler = nil
  nimrad_dmon_shutdown()
  stopRelay()

proc fileWatchActive*(): bool =
  ## True when a directory watch is currently running.
  nimrad_dmon_is_watching()

proc fileWatchThreadRunning*(): bool =
  ## True when dmon's background monitoring thread or relay thread is alive.
  nimrad_dmon_is_initialized() or gRelayRunning

proc fileWatchDir*(): string =
  ## The currently watched directory (`""` when inactive).
  if nimrad_dmon_is_watching(): gWatchedDir else: ""

addExitProc(proc() {.noconv.} =
  gPosterPtr.store(nil, moRelease)
  nimrad_dmon_shutdown()
  stopRelay())
