## Writing the user's files: a crash or a full disk in the middle of a write
## must not leave a truncated file behind.

import std/[os, strutils, times]
from std/unicode import nil
when defined(posix): import std/posix
when defined(windows):
  import std/[winlean, widestrs]

proc toPosixPath*(path: string): string =
  ## `path` with `/` separators.
  path.replace('\\', '/')

proc relPosix*(path, base: string): string =
  ## `path` relative to `base`, with `/` separators (how paths are stored and imported).
  relativePath(path, base).toPosixPath

when defined(windows):
  proc getLongPathNameW(short, long: WideCString, size: uint32): uint32 {.
    stdcall, dynlib: "kernel32", importc: "GetLongPathNameW".}

proc folderAbove*(path: string, windowsStyle = defined(windows)): string =
  ## `parentDir`, but a drive root stays one: std gives `D:` for the parent of
  ## `D:\a`, which Windows reads as the current directory of that drive. Every
  ## walk up the folders goes through here. "" above a root.
  if windowsStyle and path.len >= 2 and path[1] == ':':
    let rest = path[2 .. ^1].strip(leading = false, chars = {'/', '\\'})
    if rest.len == 0: return ""
    if rest.rfind({'/', '\\'}) == 0: return path[0 .. 1] & "\\"
  parentDir(path)

proc expandLong(path: string): string =
  ## `expandFilename`, plus long names for 8.3 short names on Windows
  ## (`RUNNER~1`): Git and other tools report the long form of a folder.
  result = expandFilename(path)
  when defined(windows):
    let wide = newWideCString(result)
    var buf = newSeq[Utf16Char](1024)
    var n = getLongPathNameW(wide, cast[WideCString](addr buf[0]), buf.len.uint32)
    if n.int >= buf.len:
      buf.setLen n.int + 1
      n = getLongPathNameW(wide, cast[WideCString](addr buf[0]), buf.len.uint32)
    if n > 0 and n.int < buf.len:
      result = $cast[WideCString](addr buf[0])
    # Windows keeps a trailing separator: the same folder, another spelling.
    # A drive root (`D:\`) needs its own.
    while result.len > 3 and result[^1] in {'/', '\\'}: result.setLen(result.len - 1)

proc resolveDestination*(path: string): string {.gcsafe.}

proc canonicalPath*(path: string): string =
  ## Absolute path with symlinks resolved (and long names on Windows); when
  ## `path` itself does not exist yet, resolves its deepest existing parent.
  # absolutePath can fold a parent step before the preceding link is resolved.
  if ".." in path:
    for component in path.split({'/', DirSep}):
      if component == "..": return resolveDestination(path)
  try: return expandLong(absolutePath(path))
  except OSError: discard
  var cur = normalizedPath(absolutePath(path))
  var tail: seq[string] = @[]
  while cur.len > 0:
    let parent = folderAbove(cur)
    let leaf = extractFilename(cur)
    if parent == cur or leaf.len == 0: break
    tail.add leaf
    cur = parent
    try:
      var res = expandLong(cur)
      for i in countdown(tail.high, 0): res = res / tail[i]
      return normalizedPath(res)
    except OSError: discard
  normalizedPath(absolutePath(path))

func pathKey*(path: string, caseInsensitive = defined(windows)): string =
  ## The fallback identity of a canonical path that does not name an existing
  ## file. Names are distinct unless the system is known to ignore case
  ## (Windows): no Unicode normalisation is guessed, and macOS names that differ
  ## only in case or accent form stay distinct until file ids say otherwise.
  ## Prefer `fileKey`.
  if caseInsensitive: unicode.toUpper(path) else: path

proc canonicalKey(canonical: string): string =
  try:
    let id = getFileInfo(canonical).id
    "\0" & $id.device & ":" & $id.file
  except OSError:
    pathKey(canonical)

proc fileKey*(path: string): string =
  ## The identity of the file `path` names, for everything that decides whether
  ## two paths are one file (exclusions, editors, edit targets, membership):
  ## device and file id (inode, or the volume and file index on Windows) when it
  ## exists, otherwise `pathKey` of its canonical form.
  canonicalKey(canonicalPath(path))

proc isInside*(path, dir: string): bool =
  ## Whether `path` is `dir` or lies inside it, comparing folders by `fileKey`.
  result = false
  let target = fileKey(dir)
  var cur = canonicalPath(path)
  while true:
    if canonicalKey(cur) == target: return true
    let parent = folderAbove(cur)
    if parent.len == 0 or parent == cur: return false
    cur = parent

proc isRegularFile*(path: string): bool =
  ## Whether `path` (a link is followed) is an ordinary file: not a named pipe,
  ## socket or device, which a read could wait on forever. Never opens it.
  when defined(posix):
    var st = default(Stat)
    stat(path.cstring, st) == 0 and S_ISREG(st.st_mode)
  else:
    try: getFileInfo(path).kind in {pcFile, pcLinkToFile}
    except OSError: false

# ------------------------------------------------------------ destinations
# Folders a build writes to are compared after they are resolved to where the
# system really puts them. The pieces that do not depend on the system the code
# runs on (roots, `..`, case) are plain string functions, so that they are
# tested everywhere.

const PathSeps = {'/', '\\'}

proc splitRoot*(path: string, windowsStyle = defined(windows)): tuple[root, rest: string] =
  ## The root of an absolute `path` (always spelled with `/` and a closing one:
  ## `/`, `C:/`, `//server/share/`) and what follows it. A Windows UNC root
  ## keeps its leading `//` and names its share; `\\?\C:\` and `\\?\UNC\s\x\`
  ## are the same roots as `C:\` and `\\s\x\`. No root ("") for a relative path.
  var p = path
  if windowsStyle:
    if p.len >= 4 and p[0] in PathSeps and p[1] in PathSeps and p[2] in {'?', '.'} and p[3] in PathSeps:
      p = p[4 .. ^1]                                    # the extended prefix
      if p.len >= 4 and cmpIgnoreCase(p[0 .. 2], "UNC") == 0 and p[3] in PathSeps:
        p = "\\\\" & p[4 .. ^1]
    if p.len >= 2 and p[0] in PathSeps and p[1] in PathSeps and not (p.len > 2 and p[2] in PathSeps):
      var i = 2                                         # `//server/share/`
      var parts: seq[string] = @[]
      while parts.len < 2 and i <= p.len:
        var j = i
        while j < p.len and p[j] notin PathSeps: inc j
        parts.add p[i ..< j]
        i = j + 1
      if parts.len == 2 and parts[0].len > 0:
        let rest = if i <= p.len: p[i .. ^1] else: ""
        return ("//" & parts[0] & "/" & parts[1] & "/", rest.strip(chars = PathSeps, trailing = false))
      if parts.len >= 1 and parts[0].len > 0:
        return ("//" & parts[0] & "/", "")
    if p.len >= 2 and p[1] == ':' and p[0] in {'a' .. 'z', 'A' .. 'Z'}:
      return (p[0 .. 1] & "/", p[2 .. ^1].strip(chars = PathSeps, trailing = false))
  if p.len > 0 and (p[0] == '/' or (windowsStyle and p[0] == '\\')):
    return ("/", p.strip(chars = {'/'} + (if windowsStyle: {'\\'} else: {}), trailing = false))
  ("", p)

proc stripExtendedPrefix*(path: string): string =
  ## A Windows final path without its `\\?\` (or `\\?\UNC\`, which becomes `\\`) prefix.
  if path.len >= 8 and path.startsWith("\\\\?\\") and cmpIgnoreCase(path[4 .. 6], "UNC") == 0 and
     path[7] == '\\':
    "\\\\" & path[8 .. ^1]
  elif path.startsWith("\\\\?\\") and path.len > 4: path[4 .. ^1]
  else: path

proc pathParts*(path: string, windowsStyle = defined(windows)): tuple[root: string, parts: seq[string]] =
  ## `path` as its root and its components, `.` and `..` folded away (so only
  ## for a path whose links were resolved already).
  let (root, rest) = splitRoot(path, windowsStyle)
  result = (root, newSeq[string]())
  let seps = if windowsStyle: PathSeps else: {'/'}
  for c in rest.split(seps):
    if c.len == 0 or c == ".": continue
    if c == "..":
      if result.parts.len > 0: result.parts.setLen(result.parts.len - 1)
      continue
    result.parts.add c

proc foldedParts(path: string, caseInsensitive, windowsStyle: bool): tuple[root: string, parts: seq[string]] =
  result = pathParts(path, windowsStyle)
  if caseInsensitive:
    result.root = unicode.toLower(result.root)
    for c in result.parts.mitems: c = unicode.toLower(c)

proc sameDestination*(a, b: string, caseInsensitive = not FileSystemCaseSensitive,
                      windowsStyle = defined(windows)): bool =
  ## Whether two resolved paths name the same folder: roots and components are
  ## compared, case-insensitively where the file system is.
  foldedParts(a, caseInsensitive, windowsStyle) == foldedParts(b, caseInsensitive, windowsStyle)

proc insideDestination*(path, dir: string, caseInsensitive = not FileSystemCaseSensitive,
                        windowsStyle = defined(windows)): bool =
  ## Whether the resolved `path` is `dir` or in it (same root, `dir`'s components first).
  let (rp, pp) = foldedParts(path, caseInsensitive, windowsStyle)
  let (rd, pd) = foldedParts(dir, caseInsensitive, windowsStyle)
  if rp != rd or pd.len > pp.len: return false
  for i in 0 ..< pd.len:
    if pp[i] != pd[i]: return false
  true

when defined(windows):
  proc getFinalPathNameByHandleW(h: Handle, buf: pointer, n: int32, flags: int32): int32 {.
    stdcall, dynlib: "kernel32", importc: "GetFinalPathNameByHandleW".}

  proc physicalPath*(path: string): string =
    ## The folder or file `path` really is: links and junctions followed, the
    ## names spelled as the file system has them (`expandFilename` does neither
    ## for a junction). Raises OSError when it is not there.
    let h = createFileW(newWideCString(path), 0,
                        FILE_SHARE_READ or FILE_SHARE_WRITE or FILE_SHARE_DELETE, nil,
                        OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, 0)   # a folder opens only with this
    if h == INVALID_HANDLE_VALUE: raiseOSError(osLastError(), path)
    defer: discard closeHandle(h)
    var buf = newSeq[uint16](1024)
    var n = getFinalPathNameByHandleW(h, addr buf[0], buf.len.int32, 0)
    if n > buf.len:
      buf = newSeq[uint16](n + 1)
      n = getFinalPathNameByHandleW(h, addr buf[0], buf.len.int32, 0)
    if n <= 0 or n >= buf.len: raiseOSError(osLastError(), path)
    stripExtendedPrefix($cast[WideCString](addr buf[0]))
else:
  proc physicalPath*(path: string): string = expandFilename(path)

proc joinSlash(dir, name: string): string =
  if dir.endsWith('/'): dir & name else: dir & "/" & name

proc parentSlash(dir: string, windowsStyle: bool): string =
  let root = splitRoot(dir, windowsStyle).root
  if dir.len <= root.len: return dir
  let i = dir.rfind('/')
  if i < root.len: root else: dir[0 ..< i]

proc resolveDestination*(path: string): string =
  ## Absolute path of a folder that may not exist yet, the way the system would
  ## open it: components are walked from the root, symlinks (and, on Windows,
  ## junctions) are resolved as they are met (so `link/..` leaves the link's
  ## target, not the link's folder), and the part that does not exist is
  ## appended as written (a `..` after it steps back out of it, resuming the
  ## resolution). Two paths that reach the same place give the same string;
  ## roots (drive, UNC share) are kept.
  let windows = defined(windows)
  let abs = if path.isAbsolute: path else: getCurrentDir() & "/" & path   # `absolutePath` folds `..`
  var (root, rest) = splitRoot(abs, windows)
  if root.len == 0: root = "/"
  elif windows and root == "/":                      # `\dir`: the drive of the current folder
    let cwdRoot = splitRoot(getCurrentDir(), true).root
    if cwdRoot.len > 0: root = cwdRoot
  var cur = root
  for comp in rest.split(if windows: PathSeps else: {'/'}):
    if comp.len == 0 or comp == ".": continue
    if comp == "..":
      cur = parentSlash(cur, windows)      # `cur` is physical (or missing, so no link): lexical is right
      continue
    let cand = joinSlash(cur, comp)
    # every component is tried again: after `missing/..` the walk is back in a
    # folder that exists, and what follows may be a link
    try:
      cur = physicalPath(cand)
      if windows:
        cur = cur.replace('\\', '/')
        if splitRoot(cur, true).root.len == 0: cur = cand    # not a full path: keep the walk
    except OSError: cur = cand
  if windows: cur.replace('/', '\\') else: cur

proc splitFolder*(path: string, windowsStyle = defined(windows)): tuple[dir, name: string] =
  ## `path` as the folder to open and the name in it. A root stays a root:
  ## `C:\copy.nim` is in `C:\` (not in `C:`, the current folder of drive C), `/x` in
  ## `/`, `\\server\share\x` in `\\server\share\`. A bare name is in `.`.
  var cut = -1
  let seps = if windowsStyle: PathSeps else: {'/', DirSep, AltSep}
  for i in countdown(path.high, 0):
    if path[i] in seps:
      cut = i
      break
  if cut < 0:
    if windowsStyle and path.len >= 2 and path[1] == ':' and path[0] in {'a' .. 'z', 'A' .. 'Z'}:
      return (path[0 .. 1], path[2 .. ^1])              # `C:name`: drive-relative, as written
    return (".", path)
  let upTo = splitRoot(path[0 .. cut], windowsStyle)
  let dir = if upTo.root.len > 0 and upTo.rest.len == 0: path[0 .. cut]  # the separator that closes a root
            else: path[0 ..< cut]
  (dir, path[cut + 1 .. ^1])

proc osPath*(path: string): string =
  ## The file the system opens for `path`: its folder resolved the way the
  ## system does it (links first, then `..`, which a lexical normalisation
  ## gets wrong after a link), and the name in it. Raises OSError when the
  ## folder is not there.
  let (dir, name) = splitFolder(path)
  when defined(posix):
    var buf = newString(4096)
    if realpath(dir.cstring, buf.cstring) == nil: raiseOSError(osLastError(), dir)
    buf.setLen(buf.cstring.len)
    buf / name
  else:
    expandFilename(dir) / name

proc fileStamp*(path: string): string =
  ## Size and modification time ("" when the file is not there): what the
  ## editors compare to notice a change on disk.
  try:
    let i = getFileInfo(path)
    $i.size & "|" & $i.lastWriteTime.toUnixFloat
  except OSError: ""

var atomicWriteHook* {.threadvar.}: proc(path: string) {.closure.}
  ## Tests only: called with the path before every `writeFileAtomic`; raising
  ## from it simulates a write that fails.

when defined(posix):
  proc c_rename(a, b: cstring): cint {.importc: "rename", header: "<stdio.h>".}

  proc newFileMode(probe: string): Mode =
    ## The permissions a new file made now at `probe` gets (0666 less the
    ## umask, or what the folder's default ACL makes of it): a file is made
    ## there to see, and removed. The umask cannot be read without setting
    ## it, which other threads would see. 0600 when the probe fails.
    let fd = posix.open(probe.cstring, O_WRONLY or O_CREAT or O_EXCL or O_CLOEXEC, Mode(0o666))
    if fd < 0: return Mode(0o600)
    var st = default(Stat)
    result = if fstat(fd, st) == 0: Mode(st.st_mode.int and 0o777) else: Mode(0o600)
    discard posix.close(fd)
    discard posix.unlink(probe.cstring)

  proc createExclusive(tmp: string): (bool, cint) =
    ## Creates `tmp` readable by its owner only (never an existing file or
    ## link: `O_EXCL`); false when the name is taken.
    result = (false, -1.cint)
    let fd = posix.open(tmp.cstring, O_WRONLY or O_CREAT or O_EXCL or O_CLOEXEC, Mode(0o600))
    if fd >= 0: return (true, fd)
    if errno == EEXIST: return (false, -1.cint)
    raiseOSError(osLastError(), tmp)

  proc writeAllChecked(tmp: string, fd: cint, content: string, mode: Mode) =
    ## Writes all of `content` to the new file `fd`, gives it `mode`, syncs
    ## it to disk and closes it, checking every step.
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
      if mode != Mode(0o600):
        discard fchmod(fd, mode)              # a file system without modes: as made
      if fsync(fd) != 0: raiseOSError(osLastError(), tmp)
      closed = true
      if posix.close(fd) != 0: raiseOSError(osLastError(), tmp)
    finally:
      if not closed: discard posix.close(fd)

  proc replaceFile(tmp, path: string) =
    ## Renames `tmp` over `path` in one step, or raises (never a copy).
    if c_rename(tmp.cstring, path.cstring) != 0: raiseOSError(osLastError(), path)

  {.emit: """
#include <errno.h>
#include <stdio.h>
#include <unistd.h>
#include <sys/syscall.h>
static int nimrad_rename_noreplace(const char* from, const char* to) {
#if defined(__APPLE__)
  return renamex_np(from, to, 0x00000004);          /* RENAME_EXCL */
#elif defined(SYS_renameat2)
  return (int)syscall(SYS_renameat2, -100, from, -100, to, 1u); /* AT_FDCWD, RENAME_NOREPLACE */
#else
  errno = ENOSYS;
  return -1;
#endif
}
""".}
  proc c_renameNoReplace(a, b: cstring): cint {.importc: "nimrad_rename_noreplace", nodecl.}

  var linkFreePublishOnly* = false
    ## Tests only: publish as on a file system that has neither hard links nor a
    ## no-replace rename.

  proc publishNew(tmp, path: string): bool =
    ## Gives `tmp` the name `path` only when no file has it; false when it is
    ## taken. A hard link (fails when the name is taken), else a rename that
    ## refuses to replace (Linux `renameat2`, macOS `renamex_np`), else - on a
    ## file system with neither - an `IOError`: nothing is published and nothing
    ## else is touched.
    if not linkFreePublishOnly:
      if posix.link(tmp.cstring, path.cstring) == 0:
        discard posix.unlink(tmp.cstring)
        return true
      if errno == EEXIST: return false
      if errno notin [EPERM, EOPNOTSUPP, ENOSYS, EXDEV]: raiseOSError(osLastError(), path)
      if c_renameNoReplace(tmp.cstring, path.cstring) == 0: return true
      if errno == EEXIST: return false
      if errno notin [EINVAL, EPERM, EOPNOTSUPP, ENOSYS, EXDEV]: raiseOSError(osLastError(), path)
    # No way to publish without replacing: claiming the name first and renaming over
    # the claim would let a competing replacement of the claim be overwritten (and
    # its cleanup delete a file that is not ours). Refuse instead of risking a file.
    raise newException(IOError, "cannot publish " & path & " as a new file: this file system " &
                       "has neither hard links nor a rename that refuses to replace")
elif defined(windows):
  import std/winlean
  proc c_open_osfhandle(h: int, flags: cint): cint {.importc: "_open_osfhandle", header: "<io.h>".}
  proc c_fflush(f: File): cint {.importc: "fflush", header: "<stdio.h>".}
  proc c_ferror(f: File): cint {.importc: "ferror", header: "<stdio.h>".}
  proc c_fclose(f: File): cint {.importc: "fclose", header: "<stdio.h>".}

  proc createExclusive(tmp: string): (bool, File) =
    ## Creates `tmp` (CREATE_NEW: never an existing file; a wide-char name,
    ## so any characters); false when the name is taken.
    let h = createFileW(newWideCString(tmp), GENERIC_WRITE, 0, nil, CREATE_NEW,
                        FILE_ATTRIBUTE_NORMAL, 0)
    if h == INVALID_HANDLE_VALUE:
      if getLastError() in [ERROR_FILE_EXISTS.int32, 183'i32]:   # 183: ERROR_ALREADY_EXISTS
        return (false, nil)
      raiseOSError(osLastError(), tmp)
    let fd = c_open_osfhandle(h.int, 0x8001)  # _O_BINARY | _O_WRONLY
    var f: File = nil
    if fd < 0 or not open(f, FileHandle(fd), fmWrite):
      discard closeHandle(h)
      discard tryRemoveFile(tmp)
      raise newException(IOError, "cannot open " & tmp)
    (true, f)

  proc writeAllChecked(tmp: string, f: File, content: string) =
    ## Writes `content` to the new file `f`, checking the write, the flush and
    ## the close (Nim's `close` and `flushFile` drop their errors).
    var closed = false
    try:
      if content.len > 0 and f.writeBuffer(unsafeAddr content[0], content.len) != content.len:
        raise newException(IOError, "cannot write " & tmp)
      if c_fflush(f) != 0 or c_ferror(f) != 0: raise newException(IOError, "cannot write " & tmp)
      if flushFileBuffers(get_osfhandle(f.getFileHandle.cint)) == 0:    # on the disk, as with `fsync`
        raiseOSError(osLastError(), tmp)
      closed = true
      if c_fclose(f) != 0: raise newException(IOError, "cannot close " & tmp)
    finally:
      if not closed: discard c_fclose(f)

  proc moveRetrying(tmp, path: string, flags: int32): int32 =
    ## `MoveFileExW`, tried again for up to about 3 s while another process
    ## (a compiler reading the file, a virus scanner, an indexer) has `path`
    ## open without delete sharing: access denied, sharing or lock violation.
    ## Gives the last error, 0 when moved.
    var wait = 10
    var waited = 0
    while true:
      if moveFileExW(newWideCString(tmp), newWideCString(path), flags) != 0: return 0
      result = getLastError()
      if result notin [5'i32, 32'i32, 33'i32] or waited >= 3000: return
      sleep wait
      waited += wait
      wait = min(wait * 2, 250)

  proc replaceFile(tmp, path: string) =
    ## Renames `tmp` over `path` in one step, or raises (never a copy).
    let err = moveRetrying(tmp, path, MOVEFILE_REPLACE_EXISTING or MOVEFILE_WRITE_THROUGH)
    if err != 0: raiseOSError(OSErrorCode(err), path)

  proc publishNew(tmp, path: string): bool =
    ## Gives `tmp` the name `path` only when no file has it; false when it
    ## is taken.
    let err = moveRetrying(tmp, path, MOVEFILE_WRITE_THROUGH)
    if err == 0: return true
    if err in [ERROR_FILE_EXISTS.int32, 183'i32]: return false
    raiseOSError(OSErrorCode(err), path)
else:
  {.error: "fileio needs exclusive file creation on this system".}

var syncDirHook* {.threadvar.}: proc(dir: string): bool {.closure.}
  ## Tests only: called with the folder by every `syncDir`; false makes it
  ## a sync that failed.

proc syncDir*(dir: string): bool {.discardable.} =
  ## Makes the names in `dir` (a file renamed into it) durable: the folder is
  ## synced to disk (POSIX; elsewhere the system offers no way, and this
  ## says true). False when the sync failed: what depends on the new names
  ## being on disk must not be deleted then.
  if syncDirHook != nil and not syncDirHook(dir): return false
  when defined(posix):
    let fd = posix.open(dir.cstring, O_RDONLY or O_CLOEXEC)
    if fd < 0: return false
    result = fsync(fd) == 0
    discard posix.close(fd)
  else:
    true

var tmpCounter {.threadvar.}: int

type WriteGuard* = proc(): string {.closure.}
  ## Called right before a staged file replaces `path`: "" lets it, anything else
  ## is why it must not (the write then raises `IOError` with that text).

proc writeAtomic(path, content: string, private: bool, newOnly = false,
                 compare = false, expected = "",
                 guard: WriteGuard = nil): bool {.discardable.} =
  ## Writes to a temporary file next to `path` and renames it over `path`. The
  ## file keeps its permissions, a symbolic link is written through (the link
  ## stays, its target is replaced), and the temporary name has the process id
  ## and a serial, so two instances of the IDE do not use the same one. The
  ## temporary file is created here (a name that is taken is skipped, never
  ## written through or removed). Every step is checked (the write, the sync
  ## to disk, the close, the size of the result) before the rename: a full
  ## disk or a size limit raises and leaves the old file as it was.
  ##
  ## `private`: the IDE's own storage (recovery copies, local history). The
  ## file is readable by its owner only from the moment it exists (0600), and
  ## a symbolic link at `path` is refused instead of written through.
  result = false
  if atomicWriteHook != nil: atomicWriteHook(path)
  var target = path
  if private and symlinkExists(path):
    raise newException(IOError, "refusing to write through the link " & path)
  if symlinkExists(path):
    try: target = expandFilename(path)
    except OSError: discard                  # a dangling link: replaced as before
  var tmp = ""
  var created = false
  try:
    for attempt in 0 ..< 100:
      inc tmpCounter
      tmp = target & "." & $getCurrentProcessId() & "-" & $tmpCounter & ".tmp"
      when defined(posix):
        let (ok, fd) = createExclusive(tmp)
        if ok:
          created = true
          # the permissions it will have, set before it is synced and named;
          # until then readable by its owner only
          var st = default(Stat)
          let mode = if private: Mode(0o600)
                     elif posix.stat(target.cstring, st) == 0: Mode(st.st_mode.int and 0o7777)
                     else: newFileMode(tmp & ".mode")
          writeAllChecked(tmp, fd, content, mode)
          break
      else:
        let (ok, f) = createExclusive(tmp)
        if ok:
          created = true
          writeAllChecked(tmp, f, content)
          break
    if not created: raise newException(IOError, "cannot create a temporary file next to " & target)
    if getFileSize(tmp) != content.len:
      raise newException(IOError, "cannot write " & tmp & ": the file is incomplete")
    if newOnly:
      result = publishNew(tmp, target)
      if not result: removeFile tmp          # the name is taken: nothing written
    else:
      # Check as late as possible, after staging and syncing the new bytes.
      if compare and (canonicalPath(path) != path or readFile(path) != expected):
        raise newException(IOError, "file changed during write")
      if guard != nil:
        let why = guard()
        if why.len > 0: raise newException(IOError, why)
      replaceFile(tmp, target)
      result = true
  except CatchableError:
    if created:                              # only the file this call made
      try: removeFile tmp
      except OSError: discard
    raise

proc writeFileAtomic*(path, content: string) =
  ## See `writeAtomic`: the user's files.
  writeAtomic(path, content, false)

proc writeFileAtomicIfUnchanged*(path, content, expected: string) =
  ## Replace a canonical path only if it still holds the expected bytes.
  writeAtomic(path, content, false, compare = true, expected = expected)

proc writeFileAtomicGuarded*(path, content: string, guard: WriteGuard) =
  ## `writeFileAtomic`, but `guard` is asked once the new bytes are staged and
  ## synced, immediately before the rename: it can refuse (see `WriteGuard`) when
  ## the file is no longer the one the caller approved replacing.
  writeAtomic(path, content, false, guard = guard)

proc writeFileAtomicNew*(path, content: string): bool =
  ## `writeFileAtomic` of a file that must not exist yet: false (and nothing
  ## written) when `path` is taken, also by a file another process published at
  ## the same moment.
  writeAtomic(path, content, false, newOnly = true)

proc isAt*(path, base: string): bool =
  ## `path` is `base`, or something inside the folder `base`. Both absolute or
  ## both relative to the same root.
  path.len >= base.len and base.len > 0 and
    (path.len == base.len or base[^1] in {'/', DirSep} or path[base.len] in {'/', DirSep}) and
    cmpPaths(path[0 ..< base.len], base) == 0

proc movedPath*(path, oldBase, newBase: string): string =
  ## Where `path` is after the file or folder `oldBase` became `newBase`;
  ## unchanged when it has nothing to do with it.
  if not isAt(path, oldBase): return path
  if path.len == oldBase.len: return newBase
  # Workspace unit names use forward slashes even on Windows.
  var first = oldBase.len
  while first < path.len and path[first] in {'/', DirSep}: inc first
  result = newBase
  if first == path.len: return
  if result.len > 0 and result[^1] notin {'/', DirSep}: result.add(path[first - 1])
  result.add(path[first..^1])

proc renameFileNew*(path, dest: string): bool =
  ## Renames the file or folder `path` to `dest` unless something has that name: false (and
  ## nothing changed) when it is taken, also by a file another process made at
  ## the same moment (`moveFile` would replace it).
  when defined(posix):
    if c_renameNoReplace(path.cstring, dest.cstring) == 0: return true
    if errno == EEXIST: return false
    if errno notin [EINVAL, EPERM, EOPNOTSUPP, ENOSYS]: raiseOSError(osLastError(), path)
    if dirExists(path) and not symlinkExists(path):
      # A folder cannot have a second name: look, then rename. POSIX would
      # replace only an empty folder made in between.
      if fileExists(dest) or dirExists(dest) or symlinkExists(dest): return false
      moveDir(path, dest)        # beside itself: one rename, never a copy
      return true
    # No such rename here (NFS, say): a second name, then the first one goes -
    # unless another program has put a new file there meanwhile.
    if posix.link(path.cstring, dest.cstring) != 0:
      if errno == EEXIST: return false
      raiseOSError(osLastError(), path)
    if not sameFile(path, dest):
      raise newException(IOError, path.extractFilename & " changed meanwhile and stays; " &
                         dest.extractFilename & " has the text from before")
    if posix.unlink(path.cstring) != 0: raiseOSError(osLastError(), path)
    true
  else:
    publishNew(path, dest)

proc renameCase*(path, dest: string): bool =
  ## Renames the file `path` to `dest`, the same name in another case, where
  ## file names ignore case: through a temporary name, as a move of a file onto
  ## itself keeps the old spelling. False (and nothing changed) when `dest` is
  ## another file after all, such as a hard link beside it.
  result = false
  var tmp = path & ".renaming"
  var n = 1
  while not renameFileNew(path, tmp):        # that name is taken
    if n == 100: raise newException(IOError, "cannot find a free name beside " & path)
    inc n
    tmp = path & ".renaming" & $n
  try: result = renameFileNew(tmp, dest)
  finally:
    if not result: discard renameFileNew(tmp, path)

proc writePrivateFile*(path, content: string) =
  ## See `writeAtomic`: the IDE's own storage (0600, links refused).
  writeAtomic(path, content, true)

proc writeNewPrivateFile*(path, content: string): bool =
  ## `writePrivateFile` of a file that must be new: false (and nothing
  ## written) when `path` is taken, also by a file another process
  ## published at the same moment.
  writeAtomic(path, content, true, newOnly = true)

proc fileHolds*(path, content: string): bool =
  ## The file at `path` is exactly `content` (read in chunks of 1 MB, so a
  ## large file is not read into memory at once). False when unreadable.
  try:
    if getFileSize(path) != content.len: return false
    var f: File = nil
    if not open(f, path, fmRead): return false
    defer: close(f)
    var buf = newString(1024 * 1024)
    var off = 0
    while off < content.len:
      let n = f.readBuffer(addr buf[0], min(buf.len, content.len - off))
      if n <= 0: return false
      if not equalMem(addr buf[0], unsafeAddr content[off], n): return false
      off += n
    f.readBuffer(addr buf[0], 1) == 0       # nothing after it
  except CatchableError: false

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

proc isOwn*(path: string): bool =
  ## Whether `path` itself (not what a link names) belongs to this user. True on
  ## Windows, where the temporary folder is the user's own.
  when defined(posix):
    var st = default(Stat)
    posix.lstat(path.cstring, st) == 0 and st.st_uid == posix.geteuid()
  else: true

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
  var chain: seq[string] = @[]
  var d = dir
  for _ in 0 ..< levels:
    chain.add d
    d = d.folderAbove
  createDir d
  for i in countdown(chain.high, 0): privateDir chain[i]

proc linkFree*(dir: string, levels: int): bool =
  ## Neither `dir` nor its `levels - 1` parents (the folders of the store
  ## below the settings folder) is a symbolic link; missing ones are fine.
  var d = dir
  for _ in 0 ..< levels:
    if d.len == 0 or symlinkExists(d): return d.len == 0
    d = d.folderAbove
  true

proc isStoreDir*(dir: string, levels: int): bool =
  ## A folder of the IDE's storage to look into, delete in or move: there,
  ## and no link on the way to it from the settings folder (`levels` folders
  ## of the store, `dir` included), so nothing outside the store is touched.
  dirExists(dir) and linkFree(dir, levels)
