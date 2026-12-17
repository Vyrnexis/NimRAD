## Atomic writes: content, permissions, symbolic links, no temporary file left.
import std/[unittest, os, strutils, tempfiles]
when defined(linux): import std/posix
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
