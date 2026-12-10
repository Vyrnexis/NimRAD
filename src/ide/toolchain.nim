## ide/toolchain.nim - the real Nim executables and the stdlib folder.
##
## choosenim puts proxy shims on PATH (`~/.nimble/bin/nim`, ...). A shim
## starts the toolchain's real executable as its child, so killing the shim
## leaves the real one running, and the shim's memory is not the real one's.
##
## `toolExe` takes the executable from `nim dump`'s `prefixdir`
## (`<prefixdir>/bin/<name>`) when it exists there, else falls back to PATH.
## `nim dump` runs once per process on the first call and is cached under a
## lock and refreshed when `nim` on PATH, its mtime, or (for a choosenim shim
## under `.nimble/bin`) the mtime of `~/.choosenim/current` changes. `nim dump`
## runs through `proctree.runChildCapture` (O_CLOEXEC, process group / job
## object, 10 s timeout), so a hung shim cannot hold the lock forever.

import std/[os, strutils, json, locks, times]
import ./proctree

var
  lock: Lock
  known: bool              ## guarded by lock
  cachedNim: string        ## guarded by lock: `findExe("nim")` when cached
  cachedMtime: Time        ## guarded by lock: mtime of `cachedNim` when cached
  cachedChoose: Time       ## guarded by lock: mtime of choosenim's `current` when cached
  prefix, lib: string      ## guarded by lock: from `nim dump`, "" if unknown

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

proc dump() =
  ## Fills `prefix` and `lib`, refreshing automatically if `nim` on PATH or its
  ## mtime changed (e.g. after `choosenim <version>`). Call with `lock` held.
  let nim = findExe("nim")
  if nim.len == 0:
    known = true
    cachedNim = ""
    cachedMtime = Time()
    cachedChoose = Time()
    prefix = ""
    lib = ""
    return
  let mtime = fileMtime(nim)
  let choose = if isNimbleShim(nim): fileMtime(chooseCurrentFile()) else: Time()
  if known and nim == cachedNim and mtime == cachedMtime and choose == cachedChoose: return
  known = true
  cachedNim = nim
  cachedMtime = mtime
  cachedChoose = choose
  prefix = ""
  lib = ""
  try:
    let r = runChildCapture(nim, ["dump", "--dump.format:json", "--hints:off",
                                  "--colors:off", "--skipProjCfg", "--skipParentCfg", "."],
                            getTempDir(), timeoutMs = DumpTimeoutMs)
    let start = r.output.find('{')
    if r.ok and r.exitCode == 0 and start >= 0:
      let j = parseJson(r.output[start .. ^1])
      prefix = j{"prefixdir"}.getStr
      lib = j{"libpath"}.getStr
  except CatchableError:
    discard

proc toolExe*(name: string): string {.gcsafe.} =
  ## The real executable `name` ("nim", "nimsuggest"): from the toolchain's
  ## `bin` folder, else from PATH; "" if neither has it.
  if name.len == 0: return ""
  {.cast(gcsafe).}:
    withLock lock:
      dump()
      if prefix.len > 0:
        let exe = prefix / "bin" / addFileExt(name, ExeExt)
        if fileExists(exe): return exe
  findExe(name)

proc resolveNimExe*(exe: string): string {.gcsafe.} =
  ## Resolves bare `"nim"` (or `"nim.exe"`) via `toolExe("nim")` so proxy shims
  ## are bypassed. Explicit paths or custom/fake executables are returned
  ## unchanged.
  let isBareNim =
    when defined(windows):
      exe.cmpIgnoreCase("nim") == 0 or exe.cmpIgnoreCase("nim.exe") == 0
    else:
      exe == "nim" or exe == "nim.exe"
  if isBareNim:
    let resolved = toolExe("nim")
    if resolved.len > 0: return resolved
  exe

proc nimLibPath*(): string {.gcsafe.} =
  ## The stdlib folder (`libpath`), "" if `nim dump` didn't say.
  {.cast(gcsafe).}:
    withLock lock:
      dump()
      result = lib

proc resetToolchainCache*() {.gcsafe.} =
  ## Clears the cached `nim dump` result (for unit tests).
  {.cast(gcsafe).}:
    withLock lock:
      known = false
      cachedNim = ""
      cachedMtime = Time()
      cachedChoose = Time()
      prefix = ""
      lib = ""
