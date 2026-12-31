## Atomic writes: content, permissions, symbolic links, no temporary file left.
import std/[unittest, os, strutils, tempfiles]
when defined(linux): import std/[posix, atomics]
when defined(windows): import std/winlean
import ide/fileio
when defined(posix): from std/posix import geteuid

suite "folder boundaries":
  test "roots and trailing separators keep a boundary when moved":
    check isAt("/foo", "/")
    check movedPath("/foo", "/", "/new") == "/new/foo"
    check movedPath("old/file", "old/", "new") == "new/file"
    check movedPath("old/a/b.nim", "old", "new") == "new/a/b.nim"
    check not isAt("older/file", "old")

suite "writeFileAtomic":
  let dir = createTempDir("nimrad-fileio", "")
  defer: removeDir dir

  test "a new-only write never replaces a file (links or rename; else it fails)":
    proc check1() =
      let f = dir / "only.txt"
      removeFile f
      check writeFileAtomicNew(f, "first")
      check not writeFileAtomicNew(f, "second")
      check readFile(f) == "first"
      for k, p in walkDir(dir):
        check not p.endsWith(".tmp")
    check1()
    when defined(posix):
      # a file system without hard links or no-replace rename: nothing can be
      # published safely, so it fails and touches nothing (it used to claim the
      # name and rename over the claim)
      linkFreePublishOnly = true
      defer: linkFreePublishOnly = false
      let f = dir / "only.txt"
      check readFile(f) == "first"
      expect IOError: discard writeFileAtomicNew(f, "second")
      check readFile(f) == "first"
      let fresh = dir / "fresh.txt"
      expect IOError: discard writeFileAtomicNew(fresh, "x")
      check not fileExists(fresh)
      let link = dir / "claimed-link.txt"
      createSymlink(dir / "nowhere", link)
      expect IOError: discard writeFileAtomicNew(link, "x")
      check symlinkExists(link) and not fileExists(dir / "nowhere")
      for k, p in walkDir(dir):
        check not p.endsWith(".tmp")

  test "the folder above keeps a drive root a root":
    check folderAbove("D:\\a", windowsStyle = true) == "D:\\"
    check folderAbove("D:/a/", windowsStyle = true) == "D:\\"
    check folderAbove("D:\\", windowsStyle = true) == ""
    check folderAbove("D:", windowsStyle = true) == ""
    check folderAbove(dir / "x") == dir
    when defined(windows):
      # `D:` is the current directory of the drive, never the parent of its folders
      let drive = getCurrentDir()[0 .. 1]
      check canonicalPath(drive & "\\nimrad-no-such\\x") == drive & "\\nimrad-no-such\\x"
      check canonicalPath(drive & "\\") == drive & "\\"
      check not isInside(drive & "\\nimrad-no-such", getCurrentDir())

  test "a trailing separator does not change the canonical path":
    check canonicalPath(dir & $DirSep) == canonicalPath(dir)

  test "writes and replaces the content, leaving no temporary file":
    let f = dir / "a.txt"
    writeFileAtomic(f, "one")
    writeFileAtomic(f, "two")
    check readFile(f) == "two"
    for k, p in walkDir(dir):
      check not p.endsWith(".tmp")

  when defined(posix):
    test "the permissions of the existing file are kept":
      let f = dir / "script.sh"
      writeFile(f, "old")
      setFilePermissions(f, {fpUserRead, fpUserWrite, fpUserExec, fpGroupRead})
      writeFileAtomic(f, "new")
      check readFile(f) == "new"
      check getFilePermissions(f) == {fpUserRead, fpUserWrite, fpUserExec, fpGroupRead}

    test "a symbolic link is written through and stays a link":
      let real = dir / "real.txt"
      let link = dir / "link.txt"
      writeFile(real, "old")
      createSymlink("real.txt", link)
      writeFileAtomic(link, "new")
      check symlinkExists(link)
      check readFile(real) == "new"
      check readFile(link) == "new"

    test "a dangling link is replaced by a file":
      let link = dir / "dangling.txt"
      createSymlink("nowhere.txt", link)
      writeFileAtomic(link, "x")
      check readFile(link) == "x"

  when defined(linux):
    test "a write cut short by a file size limit raises and keeps the old file":
      var RLIMIT_FSIZE {.importc: "RLIMIT_FSIZE", header: "<sys/resource.h>".}: cint
      let f = dir / "limited.txt"
      writeFile(f, "old\n")
      let oldXfsz = signal(SIGXFSZ, SIG_IGN)    # EFBIG instead of the signal
      var lim, saved: RLimit
      doAssert getrlimit(RLIMIT_FSIZE, saved) == 0
      lim = saved
      lim.rlim_cur = 64
      doAssert setrlimit(RLIMIT_FSIZE, lim) == 0
      var failed = false
      try:
        writeFileAtomic(f, "x".repeat(620))
      except CatchableError:
        failed = true
      finally:
        doAssert setrlimit(RLIMIT_FSIZE, saved) == 0
        discard signal(SIGXFSZ, oldXfsz)           # as the other tests expect
      check failed
      check readFile(f) == "old\n"
      for k, p in walkDir(dir):
        check not p.endsWith(".tmp")

  when defined(linux):
    test "the content is never readable by others before the file has its permissions":
      # the temporary file was made 0666 less the umask and only narrowed to
      # the file's 0600 after the write: a private file was open to others
      # while it was written (and after a crash)
      let sub = dir / "perm"
      createDir sub
      let f = sub / "secret.txt"
      writeFile(f, "old")
      setFilePermissions(f, {fpUserRead, fpUserWrite})
      let mask = umask(0o022)
      var stop, wide: Atomic[bool]
      var flags = (sub, addr stop, addr wide)
      var th: Thread[ptr (string, ptr Atomic[bool], ptr Atomic[bool])]
      createThread(th, proc (a: ptr (string, ptr Atomic[bool], ptr Atomic[bool])) {.thread.} =
        while not a[1][].load:
          for k, p in walkDir(a[0]):
            if p.endsWith(".tmp"):
              var st: Stat
              if stat(p.cstring, st) == 0 and (st.st_mode.int and 0o077) != 0:
                a[2][].store(true)
      , addr flags)
      let big = "x".repeat(32 * 1024 * 1024)
      for i in 0 ..< 6:
        if wide.load: break
        writeFileAtomic(f, big)
      stop.store(true)
      joinThread th
      discard umask(mask)
      check not wide.load
      check getFilePermissions(f) == {fpUserRead, fpUserWrite}
      removeDir sub

  when defined(linux):
    test "a new file gets the umask in force when it is written":
      # the umask was read once at start
      let sub = dir / "newmode"
      createDir sub
      let saved = umask(0o077)
      try:
        writeFileAtomic(sub / "private.txt", "x")
        discard umask(0o002)
        writeFileAtomic(sub / "shared.txt", "x")
      finally:
        discard umask(saved)
      check getFilePermissions(sub / "private.txt") == {fpUserRead, fpUserWrite}
      check getFilePermissions(sub / "shared.txt") ==
        {fpUserRead, fpUserWrite, fpGroupRead, fpGroupWrite, fpOthersRead}
      var n = 0
      for k, p in walkDir(sub): inc n
      check n == 2                                     # no probe left
      removeDir sub

  test "a file at a temporary name is never written through nor removed":
    let f = dir / "taken.txt"
    writeFile(f, "old\n")
    var theirs: seq[string]
    for k in 1 .. 60:                          # the names the next writes would use
      let t = f & "." & $getCurrentProcessId() & "-" & $k & ".tmp"
      writeFile(t, "theirs\n")
      theirs.add t
    writeFileAtomic(f, "new\n")
    check readFile(f) == "new\n"
    for t in theirs: check readFile(t) == "theirs\n"
    for t in theirs: removeFile t

  test "a name outside the ANSI code page is written under that name":
    # Windows: the narrow fopen read "é" in the ANSI code page ("Ã©")
    let sub = dir / "names"
    createDir sub
    writeFileAtomic(sub / "é ж 字.txt", "x")
    var left: seq[string]
    for k, p in walkDir(sub): left.add p.extractFilename
    check left == @["é ж 字.txt"]
    check readFile(sub / "é ж 字.txt") == "x"
    removeDir sub

  test "relPosix uses slashes":
    check relPosix(dir / "sub" / "x.nim", dir) == "sub/x.nim"

  when defined(posix):
    test "a parent step follows a symlink before a missing leaf":
      let base = dir / "base"
      let target = dir / "outside"
      createDir(base)
      createDir(target / "sub")
      createSymlink(target / "sub", base / "link")
      let path = base / "link" & "/../new.nim"
      check canonicalPath(path) == canonicalPath(target / "new.nim")
      check not isInside(path, base)

    test "canonicalPath resolves symlinked parent even for non-existent child":
      let realDir = dir / "real_parent"
      let linkDir = dir / "link_parent"
      createDir(realDir)
      createSymlink(realDir, linkDir)
      let missingViaLink = canonicalPath(linkDir / "fonts" / "test.ttf")
      let missingViaReal = canonicalPath(realDir / "fonts" / "test.ttf")
      check missingViaLink == missingViaReal
      check relPosix(missingViaLink, canonicalPath(linkDir)) == "fonts/test.ttf"
      # `..` after a link is the parent of the link's target, as the system has it
      createDir(realDir / "inner")
      writeFile(realDir / "x.txt", "")
      createSymlink(realDir / "inner", dir / "inner_link")
      check canonicalPath(dir & "/inner_link/../x.txt") == canonicalPath(realDir / "x.txt")

  test "roots keep their drive or UNC share, whatever system runs the test":
    check splitRoot("C:\\proj\\build", true) == ("C:/", "proj\\build")
    check splitRoot("c:/", true) == ("c:/", "")
    check splitRoot("\\\\server\\share\\a\\b", true) == ("//server/share/", "a\\b")
    check splitRoot("//server/share", true) == ("//server/share/", "")
    check splitRoot("\\\\?\\UNC\\server\\share\\a", true) == ("//server/share/", "a")
    check splitRoot("\\\\?\\unc\\server\\share", true) == ("//server/share/", "")
    check splitRoot("\\\\?\\C:\\x", true) == ("C:/", "x")
    check splitRoot("\\x", true) == ("/", "x")
    check splitRoot("/a/b", false) == ("/", "a/b")
    check splitRoot("a/b", false) == ("", "a/b")
    check splitRoot("a\\b", true) == ("", "a\\b")
    check stripExtendedPrefix("\\\\?\\C:\\proj") == "C:\\proj"
    check stripExtendedPrefix("\\\\?\\UNC\\server\\share\\a") == "\\\\server\\share\\a"
    check stripExtendedPrefix("C:\\proj") == "C:\\proj"

  test "a file in a root stays in that root (not in the drive's current folder)":
    check splitFolder("C:\\copy.nim", true) == ("C:\\", "copy.nim")
    check splitFolder("c:/copy.nim", true) == ("c:/", "copy.nim")
    check splitFolder("C:\\a\\b.nim", true) == ("C:\\a", "b.nim")
    check splitFolder("C:copy.nim", true) == ("C:", "copy.nim")
    check splitFolder("\\\\server\\share\\x.nim", true) == ("\\\\server\\share\\", "x.nim")
    check splitFolder("\\\\server\\share\\d\\x.nim", true) == ("\\\\server\\share\\d", "x.nim")
    check splitFolder("\\\\?\\C:\\x.nim", true) == ("\\\\?\\C:\\", "x.nim")
    check splitFolder("\\x.nim", true) == ("\\", "x.nim")
    check splitFolder("/x", false) == ("/", "x")
    check splitFolder("/a/b", false) == ("/a", "b")
    check splitFolder("b", false) == (".", "b")
    check splitFolder("a/b", false) == ("a", "b")

  test "destinations compare by root and components, case-insensitively where the file system is":
    check sameDestination("C:\\Proj\\Build\\Debug", "c:/proj/BUILD/debug", true, true)
    check not sameDestination("C:\\Proj\\Build", "c:/proj/BUILD", false, true)
    check not sameDestination("C:\\proj", "D:\\proj", true, true)
    check sameDestination("\\\\Srv\\Share\\a", "//srv/share/A", true, true)
    check not sameDestination("\\\\srv\\share\\a", "/srv/share/a", true, true)    # a UNC root is not the drive's root
    check not sameDestination("\\\\srv\\share1\\a", "\\\\srv\\share2\\a", true, true)
    check insideDestination("//srv/share/proj/build", "\\\\SRV\\Share\\proj", true, true)
    check insideDestination("C:\\proj", "C:/proj", true, true)
    check not insideDestination("//srv/share2/proj", "//srv/share/proj", true, true)
    check not insideDestination("C:\\projx\\a", "C:\\proj", true, true)
    check not insideDestination("C:\\proj\\..\\other", "C:\\proj", true, true)
    check not insideDestination("/Proj/a", "/proj", false, false)
    check insideDestination("/proj/a/../b", "/proj", false, false)

  test "physical resolution refuses an unresolved path even inside an existing folder":
    let missing = dir / "missing-test.nim"
    expect OSError: discard physicalPath(missing)
    check sameDestination(resolveDestination(missing), physicalPath(dir) / "missing-test.nim")

  when defined(posix):
    test "resolution resumes after a missing folder and `..`":
      let base = dir / "resume"
      createDir(base / "real")
      createSymlink(base / "real", base / "link")
      let rb = expandFilename(base)
      check resolveDestination(base / "gone" / ".." / "link" / "out") == rb / "real" / "out"
      check resolveDestination(base / "link" / ".." / "x") == rb / "x"
      check resolveDestination(base / "a" / "b" / ".." / ".." / "link") == rb / "real"

  when defined(windows):
    test "a junction and a differently spelled path are the folder they lead to":
      let base = dir / "winresolve"
      createDir(base / "real")
      let junction = base / "junction"
      check execShellCmd("mklink /J \"" & junction & "\" \"" & (base / "real") & "\" > nul") == 0
      defer:                                    # removeDir cannot delete a junction
        discard removeDirectoryW(newWideCString(junction))
      writeFile(base / "real" / "test.nim", "discard")
      check sameDestination(physicalPath(junction / "test.nim"), physicalPath(base / "real" / "test.nim"))
      let viaJunction = resolveDestination(junction / "out")
      let viaReal = resolveDestination(base / "real" / "out")
      check sameDestination(viaJunction, viaReal)
      check insideDestination(viaJunction, resolveDestination(base / "real"))
      check not insideDestination(viaJunction, resolveDestination(base / "other"))
      # `junction\..` leaves the target
      check sameDestination(resolveDestination(junction / ".." / "x"), resolveDestination(base / "x"))
      # a spelling in other case is the same folder
      check sameDestination(resolveDestination(base.toUpperAscii / "REAL" / "Out"), viaReal)
      check insideDestination(resolveDestination(base.toLowerAscii / "real"), resolveDestination(base.toUpperAscii))
      # the results keep their drive
      check resolveDestination(base)[1] == ':'

suite "pathKey":
  test "folds case only where the platform ignores it":
    let a = "/proj/Forms/Unit1.NIF"
    let b = "/proj/forms/unit1.nif"
    check pathKey(a, caseInsensitive = true) == pathKey(b, caseInsensitive = true)
    check pathKey("/p/Été.nim", caseInsensitive = true) == pathKey("/p/éTÉ.nim", caseInsensitive = true)
    check pathKey(a, caseInsensitive = false) == a
    check pathKey(a, caseInsensitive = false) != pathKey(b, caseInsensitive = false)
    check (pathKey(a) == pathKey(b)) == defined(windows)

  test "accent forms are not guessed to be one name":
    let composed = "/p/caf\u00E9.nim"       # é as one code point
    let decomposed = "/p/cafe\u0301.nim"    # e + combining acute
    for ci in [false, true]:
      check pathKey(composed, ci) != pathKey(decomposed, ci)

  test "fileKey is the file's identity when it exists":
    let dir = createTempDir("nimrad-pathkey", "")
    defer: removeDir dir
    let f = dir / "Unit1.nim"
    writeFile(f, "")
    check fileKey(dir / "sub" / ".." / "Unit1.nim") == fileKey(f)
    when not FileSystemCaseSensitive:
      check fileKey(dir / "unit1.NIM") == fileKey(f)
    when defined(posix):
      createHardlink(f, dir / "other.nim")       # one file under two names
      check fileKey(dir / "other.nim") == fileKey(f)
      writeFile(dir / "unit1.nim", "")           # a second file only on case-sensitive systems
      check (fileKey(dir / "unit1.nim") == fileKey(f)) == not FileSystemCaseSensitive
    let missing = dir / "Missing.nim"
    check fileKey(missing) == pathKey(canonicalPath(missing))
    check fileKey(missing) != fileKey(f)

  test "isInside compares folders by identity":
    let dir = createTempDir("nimrad-inside", "")
    defer: removeDir dir
    createDir dir / "src"
    writeFile(dir / "src" / "a.nim", "")
    check isInside(dir / "src" / "a.nim", dir)
    check isInside(dir / "src" / "new.nim", dir)
    check isInside(dir, dir)
    check not isInside(dir / "src" / "a.nim", dir / "other")
    check not isInside(parentDir(dir), dir)
    when defined(posix):
      createSymlink(dir, dir & "-link")
      defer: removeFile(dir & "-link")
      check isInside(dir & "-link" / "src" / "a.nim", dir)
      check isInside(dir / "src" / "a.nim", dir & "-link")

suite "isOwn":
  test "a link counts as itself, a file of another user is not ours":
    when defined(posix):
      if geteuid() != 0:
        check not isOwn("/etc/passwd")
        let link = getTempDir() / "nimrad-own-" & $getCurrentProcessId()
        createSymlink("/etc/passwd", link)
        check isOwn(link)
        removeFile(link)
      check not isOwn("/no/such/file")
