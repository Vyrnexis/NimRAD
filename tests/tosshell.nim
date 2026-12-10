## Tests for ide/osshell: cross-platform reveal command construction,
## injectable runner/failure handling, detached execution, and Linux
## FreeDesktop Trash 1.0 moveToTrash.

import std/[os, strutils, tempfiles, times, unittest]
import ide/osshell

suite "osshell reveal":
  let tmp = createTempDir("nimrad-osshell-", "")
  defer: removeDir(tmp)

  let subDir = tmp / "sub dir"
  createDir(subDir)
  let sampleFile = subDir / "hello, world%.nim"
  writeFile(sampleFile, "echo 1\n")

  test "fileUri percent-encodes spaces, commas, percents and UTF-8":
    check fileUri("/tmp/a b,c%20/café.txt") ==
      "file:///tmp/a%20b%2Cc%2520/caf%C3%A9.txt"
    check fileUri("/home/user/proj_1/main-2.nim") ==
      "file:///home/user/proj_1/main-2.nim"

  test "buildRevealCommands for Windows, macOS and Linux":
    let winCmds = buildRevealCommands(r"C:\Proj\my file.nim", isDir = false, osKind = "windows")
    check winCmds.len == 1
    check winCmds[0].exe == "explorer.exe"
    check winCmds[0].args == @[r"/select,C:\Proj\my file.nim"]

    let macCmds = buildRevealCommands("/Users/dev/my file.nim", isDir = false, osKind = "macosx")
    check macCmds.len == 1
    check macCmds[0].exe == "open"
    check macCmds[0].args == @["-R", "/Users/dev/my file.nim"]

    let linFileCmds = buildRevealCommands("/tmp/dir/a, b.nim", isDir = false, osKind = "linux")
    check linFileCmds.len == 2
    check linFileCmds[0].exe == "dbus-send"
    check "org.freedesktop.FileManager1.ShowItems" in linFileCmds[0].args
    check "array:string:file:///tmp/dir/a%2C%20b.nim" in linFileCmds[0].args
    check linFileCmds[1].exe == "xdg-open"
    check linFileCmds[1].args == @["/tmp/dir"]

    let linDirCmds = buildRevealCommands("/tmp/dir/sub", isDir = true, osKind = "linux")
    check linDirCmds.len == 2
    check linDirCmds[1].exe == "xdg-open"
    check linDirCmds[1].args == @["/tmp/dir/sub"]

  test "revealInFileManager rejects empty and missing paths without running commands":
    var called = 0
    let runner: RevealRunner = proc (exe: string; args: seq[string]): RevealResult =
      inc called
      (true, "")

    let rEmpty = revealInFileManager("", runner)
    check not rEmpty.ok
    check rEmpty.err.len > 0

    let rMissing = revealInFileManager(tmp / "does-not-exist.nim", runner)
    check not rMissing.ok
    check "does not exist" in rMissing.err
    check called == 0

  test "revealInFileManager invokes primary command and stops on success":
    var calls: seq[RevealCommand]
    let runner: RevealRunner = proc (exe: string; args: seq[string]): RevealResult =
      calls.add (exe: exe, args: args)
      (true, "")

    let res = revealInFileManager(sampleFile, runner)
    check res.ok
    check res.err.len == 0
    check calls.len == 1
    when defined(linux):
      check calls[0].exe == "dbus-send"
      check ("array:string:" & fileUri(normalizedPath(absolutePath(sampleFile)))) in calls[0].args

  when defined(linux):
    test "revealInFileManager falls back to xdg-open on parent dir for files":
      var calls: seq[RevealCommand]
      let runner: RevealRunner = proc (exe: string; args: seq[string]): RevealResult =
        calls.add (exe: exe, args: args)
        if exe == "dbus-send":
          return (false, "no session bus")
        (true, "")

      let res = revealInFileManager(sampleFile, runner)
      check res.ok
      check calls.len == 2
      check calls[0].exe == "dbus-send"
      check calls[1].exe == "xdg-open"
      check calls[1].args == @[normalizedPath(absolutePath(subDir))]

    test "revealInFileManager falls back to xdg-open on dir itself for directories":
      var calls: seq[RevealCommand]
      let runner: RevealRunner = proc (exe: string; args: seq[string]): RevealResult =
        calls.add (exe: exe, args: args)
        if exe == "dbus-send":
          return (false, "no session bus")
        (true, "")

      let res = revealInFileManager(subDir, runner)
      check res.ok
      check calls.len == 2
      check calls[1].exe == "xdg-open"
      check calls[1].args == @[normalizedPath(absolutePath(subDir))]

    test "revealInFileManager reports error when all commands fail":
      let runner: RevealRunner = proc (exe: string; args: seq[string]): RevealResult =
        (false, exe & " unavailable")

      let res = revealInFileManager(sampleFile, runner)
      check not res.ok
      check "xdg-open unavailable" in res.err

  when not defined(windows):
    test "runDetachedShell launches detached command without blocking":
      let marker = tmp / "detached.ok"
      let res = runDetachedShell("echo ok > " & quoteShell(marker))
      check res.ok
      var found = false
      for _ in 0 .. 40:
        if fileExists(marker) and readFile(marker).strip() == "ok":
          found = true
          break
        sleep(25)
      check found

suite "osshell trash helpers":
  test "trashName preserves extensions and handles dotfiles":
    check trashName("a.txt", 1) == "a.txt"
    check trashName("a.txt", 2) == "a.2.txt"
    check trashName("a.tar.gz", 3) == "a.tar.3.gz"
    check trashName("Makefile", 2) == "Makefile.2"
    check trashName(".gitignore", 2) == ".gitignore.2"

  test "trashUrl escapes spaces and special characters":
    check trashUrl("/tmp/a b/c%d.txt") == "/tmp/a%20b/c%25d.txt"

when defined(linux):
  proc isValidDeletionDate(s: string): bool =
    # Expected format: YYYY-MM-DDTHH:MM:SS
    if s.len != 19:
      return false
    try:
      discard parse(s, "yyyy-MM-dd'T'HH:mm:ss")
      true
    except TimeParseError:
      false

  suite "osshell moveToTrash (Linux FreeDesktop Trash 1.0)":
    let tmp = createTempDir("nimrad-trash-", "")
    defer: removeDir(tmp)

    let xdgDir = tmp / "xdg-data"
    let workDir = tmp / "work"
    createDir(xdgDir)
    createDir(workDir)

    let hadXdg = existsEnv("XDG_DATA_HOME")
    let prevXdg = getEnv("XDG_DATA_HOME")
    putEnv("XDG_DATA_HOME", xdgDir)
    defer:
      if hadXdg:
        putEnv("XDG_DATA_HOME", prevXdg)
      else:
        delEnv("XDG_DATA_HOME")

    test "moves file into XDG_DATA_HOME/Trash with valid .trashinfo":
      let f = workDir / "hello world.txt"
      writeFile(f, "payload-1")
      moveToTrash(f)

      check not fileExists(f)
      let trashRoot = xdgDir / "Trash"
      let trashedFile = trashRoot / "files" / "hello world.txt"
      let infoFile = trashRoot / "info" / "hello world.txt.trashinfo"
      check fileExists(trashedFile)
      check readFile(trashedFile) == "payload-1"
      check fileExists(infoFile)

      let lines = readFile(infoFile).strip(leading = false, chars = {'\n'}).splitLines()
      check lines.len == 3
      check lines[0] == "[Trash Info]"
      check lines[1] == "Path=" & trashUrl(normalizedPath(absolutePath(f)))
      check lines[2].startsWith("DeletionDate=")
      check isValidDeletionDate(lines[2]["DeletionDate=".len .. ^1])

    test "handles filename collisions (a.txt -> a.2.txt -> a.3.txt)":
      let trashRoot = xdgDir / "Trash"
      let f = workDir / "a.txt"

      writeFile(f, "first")
      moveToTrash(f)
      check not fileExists(f)
      check readFile(trashRoot / "files" / "a.txt") == "first"
      check fileExists(trashRoot / "info" / "a.txt.trashinfo")

      writeFile(f, "second")
      moveToTrash(f)
      check not fileExists(f)
      check readFile(trashRoot / "files" / "a.2.txt") == "second"
      check fileExists(trashRoot / "info" / "a.2.txt.trashinfo")
      check readFile(trashRoot / "files" / "a.txt") == "first"

      writeFile(f, "third")
      moveToTrash(f)
      check not fileExists(f)
      check readFile(trashRoot / "files" / "a.3.txt") == "third"
      check fileExists(trashRoot / "info" / "a.3.txt.trashinfo")

    test "does not overwrite orphan entry in files/ when .trashinfo is missing":
      let trashRoot = xdgDir / "Trash"
      createDir(trashRoot / "files")
      createDir(trashRoot / "info")
      writeFile(trashRoot / "files" / "orphan.txt", "keep-me")

      let f = workDir / "orphan.txt"
      writeFile(f, "new-file")
      moveToTrash(f)

      check not fileExists(f)
      check readFile(trashRoot / "files" / "orphan.txt") == "keep-me"
      check not fileExists(trashRoot / "info" / "orphan.txt.trashinfo")
      check readFile(trashRoot / "files" / "orphan.2.txt") == "new-file"
      check fileExists(trashRoot / "info" / "orphan.2.txt.trashinfo")

    test "moves directories and symlinks safely":
      let trashRoot = xdgDir / "Trash"
      let dirPath = workDir / "myfolder"
      createDir(dirPath)
      writeFile(dirPath / "inside.txt", "nested")
      moveToTrash(dirPath)

      check not dirExists(dirPath)
      check dirExists(trashRoot / "files" / "myfolder")
      check readFile(trashRoot / "files" / "myfolder" / "inside.txt") == "nested"
      check fileExists(trashRoot / "info" / "myfolder.trashinfo")

      let target = workDir / "target.txt"
      let link = workDir / "link.txt"
      writeFile(target, "untouched")
      createSymlink(target, link)
      moveToTrash(link)

      check not symlinkExists(link)
      check fileExists(target)
      check readFile(target) == "untouched"
      check symlinkExists(trashRoot / "files" / "link.txt")
      check fileExists(trashRoot / "info" / "link.txt.trashinfo")

    test "raises OSError on empty, missing, or root paths":
      expect OSError:
        moveToTrash("")
      expect OSError:
        moveToTrash(workDir / "nonexistent.txt")
      expect OSError:
        moveToTrash("/")
