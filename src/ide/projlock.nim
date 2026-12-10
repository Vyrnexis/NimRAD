## Single-instance project lock for NimRAD.
##
## Holds an OS-level advisory/sharing lock on a per-project lock file stored
## under NimRAD's user config directory (`<configDir>/nimrad/locks/<sha1>.lock`)
## so project directories are never polluted with `.lock` files.
##
## - Windows: `CreateFileW` without `FILE_SHARE_WRITE` (sharing violation 32
##   indicates another instance holds the lock) and non-inheritable handle.
## - POSIX: `open(..., O_RDWR or O_CREAT or O_CLOEXEC, 0o644)` + `flock` with
##   `LOCK_EX or LOCK_NB` (`EWOULDBLOCK`/`EAGAIN` indicates lock contention).
##
## The OS automatically releases the lock if the process exits or crashes, and
## child processes never inherit the lock handle/descriptor.

import std/[os, json, strutils]

when defined(windows):
  import std/winlean
else:
  import std/posix

  proc flock(fd, op: cint): cint {.importc, header: "<sys/file.h>".}
  const
    LockEx = cint(2)
    LockNb = cint(4)

type
  ProjectLock* = object
    when defined(windows):
      handle: Handle
    else:
      fd: cint
    held: bool

proc defaultLockDir*(): string =
  ## Default directory where NimRAD stores project lock files.
  getConfigDir() / "nimrad" / "locks"

proc canonicalProjectPath(projectPath: string): string =
  try:
    result = expandFilename(projectPath)
  except OSError:
    result = normalizedPath(absolutePath(projectPath))

proc pathHexHash(s: string): string =
  ## Deterministic 128-bit hex digest (dual-seed 64-bit FNV-1a) for lock filenames.
  var h1 = 0xcbf29ce484222325'u64
  var h2 = 0xaf63dc4c8601ec8c'u64
  const Prime = 0x100000001b3'u64
  for i, ch in s:
    h1 = (h1 xor uint64(ord(ch))) * Prime
    h2 = (h2 xor uint64(ord(ch)) xor uint64(i + 1)) * Prime
  toHex(h1, 16).toLowerAscii() & toHex(h2, 16).toLowerAscii()

proc lockFilePath*(projectPath: string, lockDir = defaultLockDir()): string =
  ## Returns the lock file path for `projectPath` inside `lockDir`.
  let canonical = canonicalProjectPath(projectPath)
  let key = when defined(windows) or defined(macosx): canonical.toLowerAscii() else: canonical
  lockDir / (pathHexHash(key) & ".lock")

proc isHeld*(lock: ProjectLock): bool =
  ## Returns `true` if `lock` currently holds an active OS lock.
  lock.held

proc tryAcquire*(projectPath: string, lock: var ProjectLock,
                 lockDir = defaultLockDir()): bool =
  ## Attempts to acquire the single-instance lock for `projectPath`.
  ## Returns `false` if another instance (or another open handle/fd in this
  ## process) already holds the lock. Raises `OSError` or `IOError` on other
  ## filesystem failures.
  let canonical = canonicalProjectPath(projectPath)
  let path = lockFilePath(projectPath, lockDir)
  createDir(path.parentDir)

  let payload = $(%*{"pid": getCurrentProcessId(), "project": canonical}) & "\n"

  when defined(windows):
    const ErrorSharingViolation = 32
    let h = createFileW(newWideCString(path), GENERIC_READ or GENERIC_WRITE,
                        FILE_SHARE_READ, nil, CREATE_ALWAYS,
                        FILE_ATTRIBUTE_NORMAL, 0)
    if h == INVALID_HANDLE_VALUE:
      let err = osLastError()
      if err.int32 == ErrorSharingViolation:
        return false
      raiseOSError(err, path)

    var written: int32
    if writeFile(h, payload.cstring, payload.len.int32, addr written, nil) == 0 or
       written != payload.len.int32:
      let err = osLastError()
      discard closeHandle(h)
      raiseOSError(err, path)

    lock = ProjectLock(handle: h, held: true)
  else:
    let fd = posix.open(path.cstring, O_RDWR or O_CREAT or O_CLOEXEC, 0o644)
    if fd < 0:
      raiseOSError(osLastError(), path)

    if flock(fd, LockEx or LockNb) != 0:
      let err = osLastError()
      discard posix.close(fd)
      if err.cint == EWOULDBLOCK or err.cint == EAGAIN:
        return false
      raiseOSError(err, path)

    if ftruncate(fd, 0) != 0 or
       pwrite(fd, payload.cstring, payload.len, 0) != payload.len:
      let err = osLastError()
      discard posix.close(fd)
      raiseOSError(err, path)

    lock = ProjectLock(fd: fd, held: true)

  result = true

proc release*(lock: var ProjectLock) =
  ## Releases the lock by closing its underlying OS handle/descriptor.
  ## Safe to call multiple times (idempotent).
  if not lock.held:
    return
  when defined(windows):
    discard closeHandle(lock.handle)
  else:
    discard posix.close(lock.fd)
  lock.held = false

proc lockOwnerPid*(projectPath: string, lockDir = defaultLockDir()): int =
  ## Reads the `"pid"` field from the project's lock file, or returns `0` if
  ## the file does not exist, cannot be read, or contains invalid JSON.
  try:
    let j = parseJson(readFile(lockFilePath(projectPath, lockDir)))
    result = j{"pid"}.getInt(0)
  except CatchableError:
    result = 0
