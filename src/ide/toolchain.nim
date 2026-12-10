## ide/toolchain.nim - the real Nim executables and the stdlib folder.
##
## choosenim puts proxy shims on PATH (`~/.nimble/bin/nim`, ...). A shim
## starts the toolchain's real executable as its child, so killing the shim
## leaves the real one running, and the shim's memory is not the real one's.
##
## `toolExe` takes the executable from `nim dump`'s `prefixdir`
## (`<prefixdir>/bin/<name>`) when it exists there, else falls back to PATH.
## `nim dump` runs once per process on the first call and is cached under a
## lock. All child spawning uses `proctree.startChild` so it inherits NimRAD's
## `O_CLOEXEC` and process-group / job-object safety.

import std/[os, strutils, json, locks, times]
import ./proctree

var
  lock: Lock
  known: bool              ## guarded by lock
  cachedNim: string        ## guarded by lock: `findExe("nim")` when cached
  cachedMtime: Time        ## guarded by lock: mtime of `cachedNim` when cached
  prefix, lib: string      ## guarded by lock: from `nim dump`, "" if unknown

initLock(lock)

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
    prefix = ""
    lib = ""
    return
  let mtime = fileMtime(nim)
  if known and nim == cachedNim and mtime == cachedMtime: return
  known = true
  cachedNim = nim
  cachedMtime = mtime
  prefix = ""
  lib = ""
  try:
    var child = startChild(nim, @["dump", "--dump.format:json", "--hints:off",
                                  "--colors:off", "--skipProjCfg", "--skipParentCfg", "."],
                           getTempDir())
    var output = ""
    var code = -1
    try:
      var buf = newString(4096)
      while true:
        let n = child.readSome(buf)
        if n <= 0: break
        output.add buf[0 ..< n]
    finally:
      code = child.waitChild()
    let start = output.find('{')
    if code == 0 and start >= 0:
      let j = parseJson(output[start .. ^1])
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
      prefix = ""
      lib = ""
