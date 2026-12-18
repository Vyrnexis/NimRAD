## Atomic writes: content, permissions, symbolic links, no temporary file left.
import std/[unittest, os, strutils, tempfiles]
when defined(linux): import std/[posix, atomics]
import ide/fileio

suite "writeFileAtomic":
  let dir = createTempDir("nimrad-fileio", "")
  defer: removeDir dir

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
