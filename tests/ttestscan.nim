## Test discovery: which files are tests and which suites and tests they declare.
import std/[unittest, os, strutils, sequtils]
when defined(posix): import std/posix
import ide/[fileio, testscan]

let root = canonicalPath(getTempDir()) / ("nimrad-testscan-" & $getCurrentProcessId())
removeDir root
createDir root

proc put(rel, text: string) =
  createDir (root / rel).parentDir
  writeFile(root / rel, text)

suite "test file names":
  test "names":
    check isTestFileName("tfoo.nim")
    check isTestFileName("test_foo.nim")
    check isTestFileName("foo_test.nim")
    check isTestFileName("Tfoo.nim")
    check not isTestFileName("headless.nim")
    check not isTestFileName("tfoo.nims")
    check not isTestFileName("tfoo.txt")
    check not isTestFileName(".nim")

suite "scanning a source":
  test "a module name in a comment on an import line does not count":
    check not scanSource("import std/os # unittest\n").usesUnittest
    let f = scanSource("import std/unittest # unlike unittest2\n")
    check f.usesUnittest and not f.usesUnittest2
    check scanSource("import std/[os,  # unittest\n  strutils]\n").usesUnittest == false
    check scanSource("import unittest2 # ok\n").usesUnittest2

  test "suites, tests and lines":
    let f = scanSource("""
import std/[os, unittest]
suite "Alpha":
  test "one":
    check true
  test("two"):
    check true

  # test "commented":
  test "with \"quote\"":
    discard
suite "Beta":
  setup:
    discard
  test "three":
    discard
test "top level":
  discard
""")
    check f.usesUnittest
    check f.suites.mapIt(it.name) == @["Alpha", "Beta"]
    check f.suites.mapIt(it.line) == @[2, 11]
    check f.tests.mapIt((it.suite, it.name, it.line)) == @[
      ("Alpha", "one", 3), ("Alpha", "two", 5), ("Alpha", "with \"quote\"", 9),
      ("Beta", "three", 14), ("", "top level", 16)]

  test "no unittest, no tests of its own":
    let f = scanSource("import std/os\necho 1\n")
    check not f.usesUnittest
    check f.tests.len == 0

  test "unittest in every import form":
    check scanSource("import unittest").usesUnittest
    check scanSource("from std/unittest import test").usesUnittest
    check scanSource("import std/[os,\n  unittest]\n").usesUnittest
    check scanSource("import unittest2").usesUnittest
    check scanSource("import unittest2").usesUnittest2
    check scanSource("import std/[os,\n  unittest2]\n").usesUnittest2
    check not scanSource("import unittest").usesUnittest2
    check not scanSource("import myunittests").usesUnittest
    check not scanSource("# import unittest\n").usesUnittest

  test "names that cannot be matched are ignored":
    let f = scanSource("import unittest\ntest \"a\\x41\":\n  discard\ntest \"\"\"raw\"\"\":\n  discard\ntest name:\n  discard\n")
    check f.tests.len == 0

  test "triple-quoted text is not code":
    let f = scanSource("import unittest\nconst s = \"\"\"\ntest \"inside\":\n  discard\n\"\"\"\ntest \"real\":\n  discard\n")
    check f.tests.mapIt(it.name) == @["real"]

  test "a test after a suite at the same level is top level":
    let f = scanSource("import unittest\nsuite \"S\":\n  test \"in\":\n    discard\ntest \"out\":\n  discard\n")
    check f.tests.mapIt((it.suite, it.name)) == @[("S", "in"), ("", "out")]

suite "discovery":
  test "finds test files in tests and test, sorted, with their tests":
    put "tests/tb.nim", "import unittest\ntest \"b\":\n  discard\n"
    put "tests/ta.nim", "echo 1\n"
    put "tests/helper.nim", "echo 2\n"
    put "tests/sub/test_c.nim", "import unittest\nsuite \"C\":\n  test \"c1\":\n    discard\n"
    put "test/d_test.nim", "echo 3\n"
    put "tests/nimcache/tx.nim", "echo 4\n"
    put "tests/.hidden/ty.nim", "echo 5\n"
    put "src/tz.nim", "echo 6\n"
    let d = discoverTests(root)
    check d.files.mapIt(it.rel) == @["test/d_test.nim", "tests/sub/test_c.nim", "tests/ta.nim", "tests/tb.nim"]
    check not d.truncated
    check d.files[1].usesUnittest and d.files[1].tests.len == 1
    check d.files[1].tests[0].suite == "C"
    check not d.files[2].usesUnittest

  test "a file that is too big is listed but not read":
    put "tests/tbig.nim", "import unittest\n" & " ".repeat(MaxScanSize + 10) & "\n"
    let d = discoverTests(root)
    let big = d.files.filterIt(it.rel == "tests/tbig.nim")
    check big.len == 1
    check not big[0].scanned
    check big[0].tests.len == 0

  test "no tests folder, no files":
    createDir root / "empty"
    check discoverTests(root / "empty").files.len == 0
    check discoverTests("").files.len == 0

  test "a link to a folder is not followed":
    when not defined(windows):
      put "other/tl.nim", "echo 1\n"
      createSymlink(root / "other", root / "tests" / "linked")
      check discoverTests(root).files.allIt(not it.rel.startsWith("tests/linked"))

  test "a link to a test file outside the project is skipped, one inside is kept":
    when not defined(windows):
      let outside = root / "outside-proj"
      createDir outside
      writeFile(outside / "tevil.nim", "import unittest\ntest \"x\": check true\n")
      let proj = root / "linkproj"
      createDir proj / "tests"
      writeFile(proj / "tests" / "tgood.nim", "echo 1\n")
      createSymlink(outside / "tevil.nim", proj / "tests" / "tevil.nim")
      createSymlink(proj / "tests" / "tgood.nim", proj / "tests" / "tinside.nim")
      let d = discoverTests(canonicalPath(proj))
      check d.files.mapIt(it.rel) == @["tests/tgood.nim", "tests/tinside.nim"]

suite "special files and the read budget":
  test "a named pipe called like a test is skipped without being opened":
    when defined(posix):
      let proj = root / "fifoproj"
      createDir proj / "tests"
      writeFile(proj / "tests" / "tgood.nim", "echo 1\n")
      check mkfifo((proj / "tests" / "tpipe.nim").cstring, 0o600) == 0
      let pipe = proj / "tests" / "tpipe.nim"
      check not isRegularFile(pipe) and isRegularFile(proj / "tests" / "tgood.nim")
      # a reader of a pipe with no writer would block here for ever
      let d = discoverTests(canonicalPath(proj))
      check d.files.mapIt(it.rel) == @["tests/tgood.nim"]
      check d.skipped == 1
      check not scanTestFile(pipe, proj).scanned
      # a link to a pipe is no better
      createSymlink(pipe, proj / "tests" / "tlink.nim")
      check discoverTests(canonicalPath(proj)).files.mapIt(it.rel) == @["tests/tgood.nim"]

  test "one discovery reads a bounded number of bytes":
    let proj = root / "budgetproj"
    createDir proj / "tests"
    let body = "import unittest\n" & " ".repeat(MaxScanSize - 100) & "\n"
    let n = MaxScanTotal div body.len + 5
    for i in 0 ..< n: writeFile(proj / "tests" / ("tfile" & align($i, 3, '0') & ".nim"), body)
    let d = discoverTests(canonicalPath(proj))
    check d.files.len == n                      # all are listed ...
    let read = d.files.countIt(it.scanned)
    check read * body.len <= MaxScanTotal + body.len    # ... but only so many are read
    check read >= 1 and read < n
    check not d.files[^1].scanned

removeDir root
