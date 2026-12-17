## Writing the user's files: a crash or a full disk in the middle of a write
## must not leave a truncated file behind.

import std/[os, strutils, times]

proc toPosixPath*(path: string): string =
  ## `path` with `/` separators.
  path.replace('\\', '/')

proc relPosix*(path, base: string): string =
  ## `path` relative to `base`, with `/` separators (how paths are stored and imported).
  relativePath(path, base).toPosixPath

proc canonicalPath*(path: string): string =
  ## Absolute path with symlinks resolved; when `path` itself does not exist yet,
  ## resolves symlinks on its deepest existing parent directory.
  var cur = normalizedPath(absolutePath(path))
  try: return expandFilename(cur)
  except OSError: discard
  var tail: seq[string]
  while cur.len > 0:
    let parent = parentDir(cur)
    let leaf = extractFilename(cur)
    if parent == cur or leaf.len == 0: break
    tail.add leaf
    cur = parent
    try:
      var res = expandFilename(cur)
      for i in countdown(tail.high, 0): res = res / tail[i]
      return normalizedPath(res)
    except OSError: discard
  normalizedPath(absolutePath(path))

proc fileStamp*(path: string): string =
  ## Size and modification time ("" when the file is not there): what the
  ## editors compare to notice a change on disk.
  try:
    let i = getFileInfo(path)
    $i.size & "|" & $i.lastWriteTime.toUnixFloat
  except OSError: ""

var atomicWriteHook*: proc(path: string) {.closure.}
  ## Tests only: called with the path before every `writeFileAtomic`; raising
  ## from it simulates a write that fails.

when defined(posix):
  import std/posix

  proc writeAllChecked(tmp, content: string, mode: Mode) =
    ## Creates `tmp` (never an existing file or link: `O_EXCL`), writes all of
    ## `content`, syncs it to disk and closes it, checking every step.
    let fd = posix.open(tmp.cstring, O_WRONLY or O_CREAT or O_EXCL or O_CLOEXEC, mode)
    if fd < 0: raiseOSError(osLastError(), tmp)
    var closed = false
    try:
      var off = 0
      while off < content.len:
        let n = posix.write(fd, unsafeAddr content[off], content.len - off)
        if n < 0:
          if errno == EINTR: continue
          raiseOSError(osLastError(), tmp)
        if n == 0: raise newException(IOError, "cannot write " & tmp)
        off += n
      if fsync(fd) != 0: raiseOSError(osLastError(), tmp)
      closed = true
      if posix.close(fd) != 0: raiseOSError(osLastError(), tmp)
    finally:
      if not closed: discard posix.close(fd)
else:
  proc c_fflush(f: File): cint {.importc: "fflush", header: "<stdio.h>".}
  proc c_ferror(f: File): cint {.importc: "ferror", header: "<stdio.h>".}
  proc c_fclose(f: File): cint {.importc: "fclose", header: "<stdio.h>".}

  proc writeAllChecked(tmp, content: string) =
    ## Writes `content` to `tmp`, checking the write, the flush and the close
    ## (Nim's `close` and `flushFile` drop their errors).
    if fileExists(tmp): removeFile tmp
    var f: File
    if not open(f, tmp, fmWrite): raise newException(IOError, "cannot create " & tmp)
    var closed = false
    try:
      if content.len > 0 and f.writeBuffer(unsafeAddr content[0], content.len) != content.len:
        raise newException(IOError, "cannot write " & tmp)
      if c_fflush(f) != 0 or c_ferror(f) != 0: raise newException(IOError, "cannot write " & tmp)
      closed = true
      if c_fclose(f) != 0: raise newException(IOError, "cannot close " & tmp)
    finally:
      if not closed: discard c_fclose(f)

var tmpCounter = 0

proc writeAtomic(path, content: string, private: bool) =
  ## Writes to a temporary file next to `path` and renames it over `path`. The
  ## file keeps its permissions, a symbolic link is written through (the link
  ## stays, its target is replaced), and the temporary name has the process id,
  ## so two instances of the IDE do not use the same one. Every step is
  ## checked (the write, the sync to disk, the close, the size of the result)
  ## before the rename: a full disk or a size limit raises and leaves the old
  ## file as it was.
  ##
  ## `private`: the IDE's own storage (recovery copies, local history). The
  ## file is readable by its owner only from the moment it exists (0600), and
  ## a symbolic link at `path` is refused instead of written through.
  if atomicWriteHook != nil: atomicWriteHook(path)
  var target = path
  if private and symlinkExists(path):
    raise newException(IOError, "refusing to write through the link " & path)
  if symlinkExists(path):
    try: target = expandFilename(path)
    except OSError: discard                  # a dangling link: replaced as before
  inc tmpCounter
  let tmp = target & "." & $getCurrentProcessId() & "-" & $tmpCounter & ".tmp"
  try:
    when defined(posix): writeAllChecked(tmp, content, Mode(if private: 0o600 else: 0o666))
    else: writeAllChecked(tmp, content)
    if getFileSize(tmp) != content.len:
      raise newException(IOError, "cannot write " & tmp & ": the file is incomplete")
    if not private and fileExists(target):
      try: setFilePermissions(tmp, getFilePermissions(target))
      except OSError: discard
    moveFile(tmp, target)
  except CatchableError:
    try: removeFile tmp
    except OSError: discard
    raise

proc writeFileAtomic*(path, content: string) =
  ## See `writeAtomic`: the user's files.
  writeAtomic(path, content, false)

proc writePrivateFile*(path, content: string) =
  ## See `writeAtomic`: the IDE's own storage (0600, links refused).
  writeAtomic(path, content, true)

proc privateDir*(dir: string) =
  ## Makes sure `dir` is a folder of the IDE's own storage: created readable
  ## by its owner only (0700; its parent must exist), tightened when it is
  ## there already. A symbolic link (or a file) in its place is refused, so
  ## nothing is written or deleted through it.
  if symlinkExists(dir): raise newException(IOError, "refusing the link " & dir)
  if dirExists(dir):
    when defined(posix): discard posix.chmod(dir.cstring, Mode(0o700))
    return
  if fileExists(dir): raise newException(IOError, dir & " is not a folder")
  when defined(posix):
    if posix.mkdir(dir.cstring, Mode(0o700)) != 0:
      let err = osLastError()
      if not dirExists(dir) or symlinkExists(dir): raiseOSError(err, dir)
  else:
    createDir dir

proc privateDirs*(base: string, parts: varargs[string]): string =
  ## `base / parts[0] / parts[1] ...`, each part made with `privateDir` (the
  ## `base` itself is an ordinary folder, made when missing).
  createDir base
  result = base
  for p in parts:
    result = result / p
    privateDir result

proc removeEmptyDir*(dir: string): bool {.discardable.} =
  ## Removes `dir` only when it is empty (never what is inside, so a file
  ## another instance writes just then stays). True when it went.
  when defined(posix):
    posix.rmdir(dir.cstring) == 0
  else:
    proc removeDirectoryW(p: WideCString): int32 {.stdcall, dynlib: "kernel32",
                                                   importc: "RemoveDirectoryW".}
    removeDirectoryW(newWideCString(dir)) != 0

func decodeFileText*(data: string): string =
  ## The bytes of a file as an editor holds them: without a UTF-8 BOM, with
  ## "\n" line ends ("\r\n" and a lone "\r" become "\n").
  let off = if data.len >= 3 and data[0] == '\xEF' and data[1] == '\xBB' and data[2] == '\xBF': 3 else: 0
  if data.find('\r', off) < 0: return (if off == 0: data else: data[off .. ^1])
  result = newStringOfCap(data.len - off)
  var i = off
  while i < data.len:
    if data[i] == '\r':
      if i + 1 < data.len and data[i + 1] == '\n': inc i
      result.add '\n'
    else: result.add data[i]
    inc i

proc privateStore*(dir: string, levels: int) =
  ## `dir` and its `levels - 1` parents made with `privateDir` (the folder
  ## above them is an ordinary one): `privateStore(base/recovery/key, 2)`.
  var chain: seq[string]
  var d = dir
  for _ in 0 ..< levels:
    chain.add d
    d = d.parentDir
  createDir d
  for i in countdown(chain.high, 0): privateDir chain[i]

proc isStoreDir*(dir: string): bool =
  ## A folder of the IDE's storage to look into: there, and not a link.
  dirExists(dir) and not symlinkExists(dir)
