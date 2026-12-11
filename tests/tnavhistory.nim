import std/[unittest, os]
import ide/navhistory

func loc(f: string; l = 0; c = 0): NavLocation =
  NavLocation(file: f, line: l, col: c)

suite "navhistory":
  test "default initialized and clear state":
    var h: NavHistory
    check h.len == 0
    check not h.canBack
    check not h.canForward
    check not h.current.ok
    check not h.back(loc("a.nim", 1, 0)).ok
    check not h.forward().ok

    h.record(loc("a.nim", 5, 2))
    check h.len == 1
    check h.current.ok
    h.clear()
    check h.len == 0
    check not h.canBack
    check not h.canForward
    check not h.current.ok

  test "ignores empty file and normalizes paths":
    var h: NavHistory
    h.record(loc("", 10, 0))
    check h.len == 0

    h.record(loc("src/ide/../ide/a.nim", 10, 3))
    check h.len == 1
    check h.current.ok
    check h.current.loc.file == normalizedPath("src/ide/../ide/a.nim")
    check h.current.loc.line == 10
    check h.current.loc.col == 3

  test "deduplicates same file within +/- 1 line":
    var h: NavHistory
    h.record(loc("a.nim", 10, 2))
    h.record(loc("a.nim", 11, 7))
    check h.len == 1
    check h.current.loc.line == 11
    check h.current.loc.col == 7

    h.record(loc("a.nim", 10, 4))
    check h.len == 1
    check h.current.loc.line == 10
    check h.current.loc.col == 4

    h.record(loc("src/../a.nim", 11, 9))
    check h.len == 1
    check h.current.loc.line == 11
    check h.current.loc.col == 9

    # Jump > 1 line creates a new entry
    h.record(loc("a.nim", 13, 0))
    check h.len == 2
    check h.canBack

  test "back and forward navigation":
    var h: NavHistory
    h.record(loc("a.nim", 1, 0))
    h.record(loc("b.nim", 20, 4))
    h.record(loc("c.nim", 30, 8))
    check h.len == 3
    check h.canBack
    check not h.canForward

    # At tail and currentLoc matches tail -> goes back without pushing
    let r1 = h.back(loc("c.nim", 30, 8))
    check r1.ok and r1.loc == loc("b.nim", 20, 4)
    check h.canBack and h.canForward

    # Not at tail: currentLoc is ignored so forward history stays intact
    let r2 = h.back(loc("other.nim", 99, 0))
    check r2.ok and r2.loc == loc("a.nim", 1, 0)
    check not h.canBack and h.canForward

    let r3 = h.back(loc("other.nim", 99, 0))
    check not r3.ok

    let f1 = h.forward()
    check f1.ok and f1.loc == loc("b.nim", 20, 4)
    let f2 = h.forward()
    check f2.ok and f2.loc == loc("c.nim", 30, 8)
    check not h.canForward
    check not h.forward().ok

  test "back pushes differing current location at tail (including single-entry stack)":
    var h: NavHistory
    h.record(loc("a.nim", 5, 1))
    check not h.canBack

    # Same location -> cannot go back
    check not h.back(loc("a.nim", 6, 0)).ok
    check h.len == 1

    # Different location -> pushes currentLoc so user can jump back to A and forward to B
    let b1 = h.back(loc("b.nim", 40, 2))
    check b1.ok
    check b1.loc == loc("a.nim", 5, 1)
    check h.len == 2
    check h.canForward

    let f1 = h.forward()
    check f1.ok
    check f1.loc == loc("b.nim", 40, 2)

    # Also works on multi-entry stack when user moved further away from tail
    let b2 = h.back(loc("b.nim", 50, 3))
    check b2.ok and b2.loc == loc("b.nim", 40, 2)
    check h.len == 3
    check h.forward().loc == loc("b.nim", 50, 3)

  test "record after back truncates forward entries":
    var h: NavHistory
    h.record(loc("a.nim", 1, 0))
    h.record(loc("b.nim", 10, 0))
    h.record(loc("c.nim", 20, 0))
    check h.back(loc("c.nim", 20, 0)).ok
    check h.canForward

    h.record(loc("d.nim", 30, 0))
    check not h.canForward
    check h.len == 3
    check h.current.loc == loc("d.nim", 30, 0)
    check h.back(loc("d.nim", 30, 0)).loc == loc("b.nim", 10, 0)

  test "caps at MaxNavHistory":
    var h: NavHistory
    for i in 0 ..< MaxNavHistory + 25:
      h.record(loc("f.nim", i * 5, i))
    check h.len == MaxNavHistory
    check h.current.loc.line == (MaxNavHistory + 24) * 5

    var steps = 0
    while h.canBack:
      let r = h.back(h.current.loc)
      check r.ok
      inc steps
    check steps == MaxNavHistory - 1
    check h.current.loc.line == 25 * 5

    # Advancing back to tail and going back with a differing currentLoc at full capacity
    while h.canForward:
      check h.forward().ok
    let prevTail = h.current.loc
    let bFull = h.back(loc("tail.nim", 999, 1))
    check bFull.ok and bFull.loc == prevTail
    check h.len == MaxNavHistory
    check h.forward().loc == loc("tail.nim", 999, 1)
