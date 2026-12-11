import std/[unittest, os]
import ide/recentfiles

suite "recentfiles":
  test "default initialized and clear state":
    var r: RecentFiles
    check r.len == 0
    check r.items().len == 0
    check r.items("a.nim").len == 0

    r.touch("a.nim")
    r.touch("b.nim")
    check r.len == 2
    r.clear()
    check r.len == 0
    check r.items().len == 0

  test "ignores empty path and normalizes paths":
    var r: RecentFiles
    r.touch("")
    check r.len == 0

    r.touch("src/ide/../ide/a.nim")
    check r.len == 1
    check r.items() == @[normalizedPath("src/ide/../ide/a.nim")]

    # Touching an unnormalized equivalent moves/deduplicates without adding duplicate
    r.touch("b.nim")
    r.touch("src/ide/a.nim")
    check r.len == 2
    check r.items() == @[normalizedPath("src/ide/a.nim"), normalizedPath("b.nim")]

  test "touch maintains MRU order and deduplicates":
    var r: RecentFiles
    r.touch("a.nim")
    r.touch("b.nim")
    r.touch("c.nim")
    check r.items() == @["c.nim", "b.nim", "a.nim"]

    r.touch("a.nim")
    check r.len == 3
    check r.items() == @["a.nim", "c.nim", "b.nim"]

    r.touch("c.nim")
    check r.items() == @["c.nim", "a.nim", "b.nim"]

  test "caps at MaxRecentFiles":
    var r: RecentFiles
    for i in 0 ..< MaxRecentFiles + 10:
      r.touch("file" & $i & ".nim")
    check r.len == MaxRecentFiles
    let list = r.items()
    check list.len == MaxRecentFiles
    check list[0] == "file" & $(MaxRecentFiles + 9) & ".nim"
    check list[^1] == "file10.nim"

    # Re-touching oldest kept file promotes it to index 0 without changing length
    r.touch("file10.nim")
    check r.len == MaxRecentFiles
    check r.items()[0] == "file10.nim"

  test "remove deletes normalized match and ignores missing or empty":
    var r: RecentFiles
    r.touch("src/ide/a.nim")
    r.touch("src/ide/b.nim")
    r.touch("src/ide/c.nim")

    r.remove("")
    r.remove("does_not_exist.nim")
    check r.len == 3

    r.remove("src/ide/../ide/b.nim")
    check r.len == 2
    check r.items() == @[normalizedPath("src/ide/c.nim"), normalizedPath("src/ide/a.nim")]

  test "items with excludeCurrent puts current file at end":
    var r: RecentFiles
    r.touch("a.nim")
    r.touch("b.nim")
    r.touch("c.nim")

    # Head matches excludeCurrent -> previous file (b.nim) becomes #1, current at end
    check r.items("c.nim") == @["b.nim", "a.nim", "c.nim"]
    check r.items("src/../c.nim") == @["b.nim", "a.nim", "c.nim"]

    # Does not mutate stored order
    check r.items() == @["c.nim", "b.nim", "a.nim"]

    # Non-head or unknown excludeCurrent leaves order unchanged
    check r.items("other.nim") == @["c.nim", "b.nim", "a.nim"]
    check r.items("a.nim") == @["c.nim", "b.nim", "a.nim"]

    # Single item matching excludeCurrent still keeps it reachable
    var single: RecentFiles
    single.touch("only.nim")
    check single.items("only.nim") == @["only.nim"]

  test "value semantics on copy":
    var a: RecentFiles
    a.touch("a.nim")
    var b = a
    b.touch("b.nim")
    check a.len == 1
    check a.items() == @["a.nim"]
    check b.len == 2
    check b.items() == @["b.nim", "a.nim"]
