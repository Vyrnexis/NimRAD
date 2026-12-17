## ide/toolchain.nim - the real Nim executables and the stdlib folder.
##
## choosenim puts proxy shims on PATH (`~/.nimble/bin/nim`, ...). A shim
## starts the toolchain's real executable as its child, so killing the shim
## leaves the real one running, and the shim's memory is not the real one's.
##
## `toolExe` takes the executable from `nim dump`'s `prefixdir`
## (`<prefixdir>/bin/<name>`) when it exists there, else falls back to PATH.
## `nim dump` is cached together with the key it was computed for (`nim` on
## PATH, its mtime, and for a choosenim shim under `.nimble/bin` the mtime of
## `~/.choosenim/current`); an entry whose key no longer matches is ignored.
## `nim dump` runs through `proctree.runChildCapture` (O_CLOEXEC, process
## group / job object, 10 s timeout) and never under the lock.
##
## `toolExe` and `nimLibPath` block until discovery is done: for worker
## threads. A worker that may be abandoned passes a `cancel` flag, which stops
## `nim dump`; a stopped discovery is not cached. UI code uses `toolExeCached`: it answers at once from the cache
## (else from PATH) and starts discovery in a background thread
## (`warmToolchain`). A discovery result is stored only when its key is still
## the current one, so a result computed before `nim` changed is dropped.

import std/[os, strutils, json, locks, times, monotimes, atomics]
import ./proctree

type
  CacheKey = object
    nim: string
    mtime, choose: Time

var
  lock: Lock
  haveEntry: bool          ## guarded by lock
  entryKey: CacheKey       ## guarded by lock: what `prefix` and `lib` were computed for
  prefix, lib: string      ## guarded by lock: from `nim dump`, "" if unknown
  warming: Atomic[bool]    ## a discovery thread is running
  warmThread: Thread[void]
  warmUsed: bool           ## guarded by lock

initLock(lock)

const DumpTimeoutMs = 10_000

proc isNimbleShim(nim: string): bool =
  ## Whether `nim` is a choosenim proxy in a `.nimble/bin` folder.
  let dir = nim.parentDir
  dir.lastPathPart == "bin" and dir.parentDir.lastPathPart == ".nimble"

proc chooseCurrentFile(): string =
  ## choosenim's record of the selected toolchain (`<choosenimDir>/current`).
  let dir = getEnv("CHOOSENIM_DIR")
  (if dir.len > 0: dir else: getHomeDir() / ".choosenim") / "current"

proc fileMtime(path: string): Time =
  try: getLastModificationTime(path)
  except OSError: Time()

proc currentKey(): CacheKey =
  ## The key of `nim` as it is now: a PATH lookup and one or two `stat`s.
  let nim = findExe("nim")
  if nim.len == 0: return
  result.nim = nim
  result.mtime = fileMtime(nim)
  if isNimbleShim(nim): result.choose = fileMtime(chooseCurrentFile())

proc sameKey(a, b: CacheKey): bool =
  a.nim == b.nim and a.mtime == b.mtime and a.choose == b.choose

proc runDump(key: CacheKey, cancel: ptr Atomic[bool]): tuple[prefix, lib: string] =
  ## `nim dump` of the toolchain `key` names; ("", "") when it says nothing.
  if key.nim.len == 0: return
  try:
    let r = runChildCapture(key.nim, ["dump", "--dump.format:json", "--hints:off",
                                      "--colors:off", "--skipProjCfg", "--skipParentCfg", "."],
                            getTempDir(), timeoutMs = DumpTimeoutMs, cancel = cancel)
    let start = r.output.find('{')
    if r.ok and r.exitCode == 0 and start >= 0:
      let j = parseJson(r.output[start .. ^1])
      result = (j{"prefixdir"}.getStr, j{"libpath"}.getStr)
  except CatchableError:
    discard

proc cachedFor(key: CacheKey, p, l: var string): bool =
  ## Whether the cache holds the answer for `key`. No `nim` needs no dump.
  if key.nim.len == 0:
    p = ""
    l = ""
    return true
  {.cast(gcsafe).}:
    withLock lock:
      if haveEntry and sameKey(entryKey, key):
        p = prefix
        l = lib
        return true
  false

proc discover(p, l: var string, cancel: ptr Atomic[bool] = nil) =
  ## Blocking discovery for the current `nim`. The result is stored only when
  ## `nim` is still the one it was computed for.
  let key = currentKey()
  if cachedFor(key, p, l): return
  let r = runDump(key, cancel)
  p = r.prefix
  l = r.lib
  if (cancel == nil or not cancel[].load) and sameKey(currentKey(), key):
    {.cast(gcsafe).}:
      withLock lock:
        haveEntry = true
        entryKey = key
        prefix = p
        lib = l

proc warmMain() {.thread.} =
  var p, l: string
  try:
    {.cast(gcsafe).}:
      discover(p, l)
  except CatchableError:
    discard
  finally:
    warming.store false

proc warmToolchain*() {.gcsafe.} =
  ## Starts discovery in a background thread unless the cache is current or a
  ## discovery is running. Returns at once.
  var p, l: string
  if cachedFor(currentKey(), p, l): return
  var expected = false
  if not warming.compareExchange(expected, true): return
  {.cast(gcsafe).}:
    withLock lock:
      if warmUsed: joinThread warmThread     # the previous one has finished or is about to
      warmUsed = false
      try:
        createThread(warmThread, warmMain)
        warmUsed = true
      except CatchableError:
        warming.store false

proc toolchainWarming*(): bool =
  ## Whether a background discovery is running.
  warming.load

proc waitToolchain*(timeoutMs = DumpTimeoutMs + 1000): bool =
  ## Waits for a running background discovery (for tests and shutdown);
  ## false when it is still running after `timeoutMs`.
  let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
  while warming.load:
    if getMonoTime() >= deadline: return false
    sleep 5
  true

proc inToolchain(p, name: string): string =
  if p.len > 0:
    let exe = p / "bin" / addFileExt(name, ExeExt)
    if fileExists(exe): return exe

proc toolExe*(name: string, cancel: ptr Atomic[bool] = nil): string {.gcsafe.} =
  ## The real executable `name` ("nim", "nimsuggest"): from the toolchain's
  ## `bin` folder, else from PATH; "" if neither has it. Blocks while `nim
  ## dump` runs (up to 10 s): call it from worker threads only.
  if name.len == 0: return ""
  var p, l: string
  discover(p, l, cancel)
  result = inToolchain(p, name)
  if result.len == 0: result = findExe(name)

proc toolExeCached*(name: string): string {.gcsafe.} =
  ## Like `toolExe` but never waits: while the toolchain is not discovered it
  ## answers from PATH (a choosenim shim at worst) and starts the discovery in
  ## the background (`warmToolchain`). For the UI thread.
  if name.len == 0: return ""
  var p, l: string
  if cachedFor(currentKey(), p, l):
    result = inToolchain(p, name)
  else:
    warmToolchain()
  if result.len == 0: result = findExe(name)

proc resolveNimExe*(exe: string, cancel: ptr Atomic[bool] = nil): string {.gcsafe.} =
  ## Resolves bare `"nim"` (or `"nim.exe"`) via `toolExe("nim")` so proxy shims
  ## are bypassed. Explicit paths or custom/fake executables are returned
  ## unchanged. Blocks like `toolExe`: not for the UI thread.
  let isBareNim =
    when defined(windows):
      exe.cmpIgnoreCase("nim") == 0 or exe.cmpIgnoreCase("nim.exe") == 0
    else:
      exe == "nim" or exe == "nim.exe"
  if isBareNim:
    let resolved = toolExe("nim", cancel)
    if resolved.len > 0: return resolved
  exe

proc resolveNimExeCached*(exe: string): string {.gcsafe.} =
  ## `resolveNimExe` that never waits (see `toolExeCached`), for the UI thread.
  let isBareNim =
    when defined(windows):
      exe.cmpIgnoreCase("nim") == 0 or exe.cmpIgnoreCase("nim.exe") == 0
    else:
      exe == "nim" or exe == "nim.exe"
  if isBareNim:
    let resolved = toolExeCached("nim")
    if resolved.len > 0: return resolved
  exe

proc nimLibPath*(): string {.gcsafe.} =
  ## The stdlib folder (`libpath`), "" if `nim dump` didn't say. Blocks like
  ## `toolExe`.
  var p: string
  discover(p, result)

proc findNimLangServer*(configuredPath = "", fallback = true): string {.gcsafe.} =
  ## The `nimlangserver` to run: `configuredPath` when it exists (a path or a
  ## name in PATH), else (when `fallback`) `nimlangserver` in PATH, else the one
  ## in nimble's `bin` directory. "" when there is none.
  if configuredPath.len > 0:
    if fileExists(configuredPath): return absolutePath(configuredPath)
    result = findExe(configuredPath)
    if result.len > 0 or not fallback: return
  result = findExe("nimlangserver")
  if result.len > 0: return
  var dirs: seq[string]
  let nimbleDir = getEnv("NIMBLE_DIR")
  if nimbleDir.len > 0: dirs.add nimbleDir / "bin"
  dirs.add getHomeDir() / ".nimble" / "bin"
  for d in dirs:
    let p = d / addFileExt("nimlangserver", ExeExt)
    if fileExists(p): return p

proc resetToolchainCache*() {.gcsafe.} =
  ## Clears the cached `nim dump` result (for unit tests).
  {.cast(gcsafe).}:
    withLock lock:
      haveEntry = false
      entryKey = CacheKey()
      prefix = ""
      lib = ""
