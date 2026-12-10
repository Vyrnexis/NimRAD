## Cross-platform OS shell integration and safe Trash/Recycle Bin operations.
##
## Pure Nim/OS module (no UI dependencies, no regex modules):
##
## - `revealInFileManager`: opens the OS file manager with `path` selected
##   (Explorer `/select,` on Windows, Finder `open -R` on macOS, D-Bus
##   `org.freedesktop.FileManager1.ShowItems` with `xdg-open` fallback on the
##   parent directory—or the directory itself when `path` is a directory—on
##   Linux). Commands are started detached without leaving zombie processes.
##   Returns `(ok: bool, err: string)` so callers can report failures cleanly
##   without crashing; accepts an optional `runner` hook for headless tests.
##
## - `moveToTrash`: moves a file, directory, or symlink to the OS Trash /
##   Recycle Bin (Win32 `SHFileOperationW` on Windows, `NSFileManager`
##   `trashItemAtURL` on macOS, pure-Nim FreeDesktop Trash 1.0 on Linux).
##   Raises `OSError` if trashing fails and never permanently deletes.

import std/[os, osproc, strutils]

when defined(windows):
  import std/[widestrs, winlean]
elif defined(linux):
  import std/[posix, times]

type
  RevealResult* = tuple[ok: bool, err: string]
  RevealCommand* = tuple[exe: string, args: seq[string]]
  RevealRunner* = proc (exe: string; args: seq[string]): RevealResult {.closure.}

proc entryExists(path: string): bool =
  fileExists(path) or dirExists(path) or symlinkExists(path)

proc fileUri*(path: string): string =
  ## `file://` URI for an absolute POSIX path. Every byte outside
  ## `[A-Za-z0-9-._~/]` is percent-encoded (including commas, which
  ## `dbus-send` uses to split `array:string:` arguments).
  result = "file://"
  for c in path:
    if c in {'A'..'Z', 'a'..'z', '0'..'9', '-', '.', '_', '~', '/'}:
      result.add c
    else:
      result.add '%' & toHex(ord(c), 2)

proc fallbackRevealDir(absPath: string; isDir: bool): string =
  if isDir:
    return absPath
  result = absPath.parentDir.replace('\\', '/')
  if result.len == 0:
    result = "/"

proc buildRevealCommands*(absPath: string; isDir: bool;
                          osKind = hostOS): seq[RevealCommand] =
  ## Builds the ordered list of OS shell commands to reveal `absPath`.
  ## On Linux, returns the D-Bus `ShowItems` command followed by the
  ## `xdg-open` fallback on the parent directory (or `absPath` itself if
  ## `isDir` is true).
  case osKind
  of "windows":
    result.add (exe: "explorer.exe", args: @["/select," & absPath])
  of "macosx":
    result.add (exe: "open", args: @["-R", absPath])
  else:
    result.add (
      exe: "dbus-send",
      args: @[
        "--session",
        "--print-reply",
        "--dest=org.freedesktop.FileManager1",
        "--type=method_call",
        "/org/freedesktop/FileManager1",
        "org.freedesktop.FileManager1.ShowItems",
        "array:string:" & fileUri(absPath),
        "string:"
      ]
    )
    result.add (exe: "xdg-open", args: @[fallbackRevealDir(absPath, isDir)])

when not defined(windows):
  proc quoteCommand(cmd: RevealCommand): string =
    result = quoteShell(cmd.exe)
    for a in cmd.args:
      result.add ' '
      result.add quoteShell(a)

  proc runDetachedShell*(shellCmd: string): RevealResult =
    ## Runs `shellCmd` in a backgrounded subshell via `/bin/sh -c` and reaps
    ## the immediate `/bin/sh` parent so the launched process is adopted by
    ## init and leaves no zombie behind.
    try:
      let p = startProcess(
        "/bin/sh",
        args = ["-c", "(" & shellCmd & ") </dev/null >/dev/null 2>&1 &"],
        options = {poParentStreams}
      )
      discard p.waitForExit(5000)
      p.close()
      (true, "")
    except OSError as e:
      (false, e.msg)

proc revealInFileManager*(path: string; runner: RevealRunner = nil): RevealResult =
  ## Reveals `path` in the OS file manager, returning `(true, "")` on success
  ## or `(false, reason)` on failure.
  ##
  ## When `runner` is provided, each command from `buildRevealCommands` is
  ## passed to `runner` in order until one succeeds (avoiding launching any
  ## real GUI file manager in tests).
  if path.len == 0:
    return (false, "path is empty")
  let absPath = normalizedPath(absolutePath(path))
  if not entryExists(absPath):
    return (false, "path does not exist: " & absPath)
  let isDir = dirExists(absPath) and not symlinkExists(absPath)
  let cmds = buildRevealCommands(absPath, isDir)

  if runner != nil:
    var lastErr = "no reveal command available"
    for cmd in cmds:
      let res = runner(cmd.exe, cmd.args)
      if res.ok:
        return (true, "")
      lastErr = if res.err.len > 0: res.err else: cmd.exe & " failed"
    return (false, lastErr)

  when defined(windows):
    # Explorer parses `/select,<path>` itself and exits with code 1 even on
    # success, so start detached without waiting.
    try:
      let exe = findExe("explorer.exe")
      let p = startProcess(
        if exe.len > 0: exe else: "explorer.exe",
        args = ["/select," & absPath],
        options = {poParentStreams}
      )
      p.close()
      (true, "")
    except OSError as e:
      (false, e.msg)
  elif defined(macosx):
    runDetachedShell(quoteCommand(cmds[0]))
  else:
    if findExe("dbus-send").len == 0 and findExe("xdg-open").len == 0:
      return (false, "neither dbus-send nor xdg-open was found on PATH")
    let chain = quoteCommand(cmds[0]) & " || " & quoteCommand(cmds[1])
    runDetachedShell(chain)

# --- Safe Trash / Recycle Bin -------------------------------------------------

proc trashUrl*(path: string): string =
  ## RFC 2396 URL-escaping for FreeDesktop Trash `.trashinfo` `Path=` values.
  for c in path:
    if c in {'a'..'z', 'A'..'Z', '0'..'9', '-', '_', '.', '!', '~', '*', '\'', '(', ')', '/'}:
      result.add c
    else:
      result.add '%' & toHex(ord(c), 2)

proc trashName*(name: string; n: int): string =
  ## Collision numbering for Trash entries: `a.txt`, `a.2.txt`, `a.3.txt`, ...
  ## Preserves the file extension when present.
  if n <= 1:
    return name
  let dot = name.rfind('.')
  if dot <= 0:
    name & "." & $n
  else:
    name[0 ..< dot] & "." & $n & name[dot .. ^1]

when defined(windows):
  when sizeof(int) == 4:
    type
      ShFileOpStruct {.pure, packed.} = object
        hwnd: Handle
        wFunc: uint32
        pFrom: WideCString
        pTo: WideCString
        fFlags: uint16
        fAnyOperationsAborted: WINBOOL
        hNameMappings: pointer
        lpszProgressTitle: WideCString
  else:
    type
      ShFileOpStruct {.pure.} = object
        hwnd: Handle
        wFunc: uint32
        pFrom: WideCString
        pTo: WideCString
        fFlags: uint16
        fAnyOperationsAborted: WINBOOL
        hNameMappings: pointer
        lpszProgressTitle: WideCString

  proc shFileOperationW(op: var ShFileOpStruct): cint
    {.stdcall, dynlib: "shell32", importc: "SHFileOperationW".}

  const
    FO_DELETE = 3'u32
    FOF_SILENT = 0x4'u16
    FOF_NOCONFIRMATION = 0x10'u16
    FOF_ALLOWUNDO = 0x40'u16
    FOF_NOERRORUI = 0x400'u16
    FOF_WANTNUKEWARNING = 0x4000'u16

  proc trashWindows(absPath: string) =
    let src = newWideCString(absPath & "\0") # double-NUL-terminated list
    var op = ShFileOpStruct(
      wFunc: FO_DELETE,
      pFrom: src,
      fFlags: FOF_ALLOWUNDO or FOF_NOCONFIRMATION or FOF_SILENT or
              FOF_NOERRORUI or FOF_WANTNUKEWARNING
    )
    let code = shFileOperationW(op)
    if op.fAnyOperationsAborted != 0:
      raise newException(OSError, "moving to Recycle Bin was cancelled: " & absPath)
    if code != 0:
      raise newException(
        OSError,
        "could not move " & absPath & " to Recycle Bin (error 0x" & toHex(code.int, 4) & ")"
      )
    if entryExists(absPath):
      raise newException(OSError, "could not move " & absPath & " to Recycle Bin")

elif defined(macosx):
  {.passL: "-framework Foundation".}
  proc objc_getClass(name: cstring): pointer {.importc, header: "<objc/runtime.h>".}
  proc sel_registerName(name: cstring): pointer {.importc, header: "<objc/runtime.h>".}
  proc objc_msgSend() {.importc, header: "<objc/message.h>".}
  proc objc_autoreleasePoolPush(): pointer {.importc, cdecl.}
  proc objc_autoreleasePoolPop(pool: pointer) {.importc, cdecl.}

  proc trashMac(absPath: string): bool =
    type
      Msg0 = proc (obj, sel: pointer): pointer {.cdecl, gcsafe.}
      Msg1 = proc (obj, sel, arg: pointer): pointer {.cdecl, gcsafe.}
      Trash = proc (fm, sel, url, resultUrl, error: pointer): int8 {.cdecl, gcsafe.}
    let pool = objc_autoreleasePoolPush()
    defer: objc_autoreleasePoolPop(pool)
    let str = cast[Msg1](objc_msgSend)(
      objc_getClass("NSString"),
      sel_registerName("stringWithUTF8String:"),
      absPath.cstring
    )
    let url =
      if str == nil: nil
      else:
        cast[Msg1](objc_msgSend)(
          objc_getClass("NSURL"),
          sel_registerName("fileURLWithPath:"),
          str
        )
    if str == nil or url == nil:
      return false
    let fm = cast[Msg0](objc_msgSend)(
      objc_getClass("NSFileManager"),
      sel_registerName("defaultManager")
    )
    if fm == nil:
      return false
    cast[Trash](objc_msgSend)(
      fm,
      sel_registerName("trashItemAtURL:resultingItemURL:error:"),
      url, nil, nil
    ) != 0

elif defined(linux):
  proc c_rename(a, b: cstring): cint {.importc: "rename", header: "<stdio.h>".}
  proc renameat2(olddirfd: cint; oldpath: cstring; newdirfd: cint;
                 newpath: cstring; flags: cuint): cint
    {.importc, header: "<stdio.h>".}

  const
    AtFdCwd = cint(-100)
    RenameNoReplace = cuint(1)

  proc homeTrashDir*(): string =
    ## `$XDG_DATA_HOME/Trash`, or `~/.local/share/Trash` when `XDG_DATA_HOME`
    ## is unset or not an absolute path (per FreeDesktop Trash 1.0).
    var data = getEnv("XDG_DATA_HOME")
    if not data.isAbsolute:
      data = getHomeDir() / ".local" / "share"
    data / "Trash"

  proc devOf(path: string): Dev =
    var st: Stat
    if stat(path.cstring, st) != 0:
      raiseOSError(osLastError(), path)
    st.st_dev

  proc isOwnDir(path: string; uid: Uid): bool =
    var st: Stat
    lstat(path.cstring, st) == 0 and S_ISDIR(st.st_mode) and st.st_uid == uid

  proc makeDir700(path: string): bool =
    mkdir(path.cstring, 0o700) == 0 or errno == EEXIST

  proc makeTopTrash(dir: string; uid: Uid): bool =
    if not makeDir700(dir) or not isOwnDir(dir, uid):
      return false
    for sub in ["files", "info"]:
      if not makeDir700(dir / sub) or not isOwnDir(dir / sub, uid):
        return false
    true

  proc topTrashDir*(top: string; uid: Uid): string =
    ## Per-mount Trash directory under `top`: `$top/.Trash/$uid` when
    ## `$top/.Trash` is a real sticky directory, else `$top/.Trash-$uid`.
    ## Returns "" if neither can be used safely.
    let shared = top / ".Trash"
    var st: Stat
    if lstat(shared.cstring, st) == 0 and S_ISDIR(st.st_mode) and
        (st.st_mode.cint and S_ISVTX) != 0:
      let d = shared / $uid
      if makeTopTrash(d, uid):
        return d
    let d = top / (".Trash-" & $uid)
    if makeTopTrash(d, uid):
      return d
    ""

  proc mountTop(path: string): string =
    result = path.parentDir
    if result.len == 0:
      result = "/"
    let dev = devOf(result)
    while result != "/":
      let up = result.parentDir
      let nextUp = if up.len == 0: "/" else: up
      if devOf(nextUp) != dev:
        break
      result = nextUp

  proc trashInto(absPath, trash, infoPath: string): OSErrorCode =
    let info = "[Trash Info]\nPath=" & trashUrl(infoPath) & "\nDeletionDate=" &
               now().format("yyyy-MM-dd'T'HH:mm:ss") & "\n"
    let name = absPath.extractFilename
    for n in 1 .. 10_000:
      let cand = trashName(name, n)
      let infoFile = trash / "info" / (cand & ".trashinfo")
      let fd = posix.open(
        infoFile.cstring,
        O_WRONLY or O_CREAT or O_EXCL or O_CLOEXEC,
        0o600
      )
      if fd < 0:
        if errno == EEXIST:
          continue
        return osLastError()
      let wrote = posix.write(fd, unsafeAddr info[0], info.len)
      let werr = osLastError()
      if posix.close(fd) != 0 or wrote != info.len:
        discard unlink(infoFile.cstring)
        return (if wrote < 0: werr else: OSErrorCode(EIO))
      let dst = trash / "files" / cand
      if renameat2(AtFdCwd, absPath.cstring, AtFdCwd, dst.cstring, RenameNoReplace) == 0:
        return OSErrorCode(0)
      var err = osLastError()
      if err.cint in [EINVAL, ENOSYS, ENOTSUP]:
        err =
          if entryExists(dst): OSErrorCode(EEXIST)
          elif c_rename(absPath.cstring, dst.cstring) == 0: OSErrorCode(0)
          else: osLastError()
        if err.int == 0:
          return err
      discard unlink(infoFile.cstring)
      if err.cint notin [EEXIST, ENOTEMPTY]:
        return err
    OSErrorCode(EEXIST)

  proc trashLinux(absPath: string) =
    proc fail(why: string) =
      raise newException(
        OSError,
        "could not move " & absPath & " to the Trash (" & why & ")"
      )

    let uid = getuid()
    let parent = if absPath.parentDir.len > 0: absPath.parentDir else: "/"
    let dev = devOf(parent)
    proc ensureDir700(path: string) =
      let p = path.parentDir
      if p.len > 0 and not dirExists(p):
        createDir(p)
      if mkdir(path.cstring, 0o700) != 0:
        let err = osLastError()
        if err.cint != EEXIST or not dirExists(path):
          raiseOSError(err, path)

    let home = homeTrashDir()
    var homeErr = ""
    var sameDev = false
    try:
      ensureDir700(home)
      ensureDir700(home / "files")
      ensureDir700(home / "info")
      sameDev = devOf(home) == dev
    except OSError as e:
      homeErr = e.msg
    if sameDev:
      let err = trashInto(absPath, home, absPath)
      if err.int == 0:
        return
      if err.cint != EXDEV:
        fail(osErrorMsg(err))

    let top = mountTop(absPath)
    let trash = topTrashDir(top, uid)
    if trash.len == 0:
      fail(
        "no trash folder can be used on " & top &
        (if homeErr.len > 0: ", and the home trash: " & homeErr else: "")
      )
    let relToTop =
      if top == "/": absPath[1 .. ^1]
      else: absPath[top.len + 1 .. ^1]
    let err = trashInto(absPath, trash, relToTop)
    if err.int != 0:
      fail(osErrorMsg(err))

proc moveToTrash*(path: string) =
  ## Moves a file, directory, or symlink to the OS Trash / Recycle Bin.
  ## Raises `OSError` if `path` does not exist or cannot be trashed.
  ## Never permanently deletes the target.
  if path.len == 0:
    raise newException(OSError, "path is empty")
  let absPath = normalizedPath(absolutePath(path))
  if absPath.extractFilename.len == 0:
    raise newException(OSError, "cannot move root directory to Trash: " & absPath)
  if not entryExists(absPath):
    raise newException(OSError, "no such file or directory: " & absPath)

  when defined(windows):
    trashWindows(absPath)
  elif defined(macosx):
    if not trashMac(absPath) or entryExists(absPath):
      raise newException(OSError, "could not move " & absPath & " to the Trash")
  elif defined(linux):
    trashLinux(absPath)
  else:
    raise newException(OSError, "moving to the Trash is not supported on this platform")
