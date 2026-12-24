## Reloading a clean, externally edited code file as one undo step
## (`reloaddiff` and `UnitEditor.reloadCode` with `preserveUndo`): the bounded
## line diff, the caret and bookmark mapping, undo / redo of the reload, the
## fallbacks that load the file as a whole, and the history shared with
## coordinated multi-file edits.
import std/[unittest, os, osproc, json, strutils, times, monotimes, random, algorithm, sequtils, sugar]
import nimvcl
import ide/[mainform, project, uniteditor, session, bookmarks, ideform, codecmds, occurrences,
            changebatch, reloaddiff, recovery, fileio, lspsync, lspproto, lspclient, lspcmds]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

# ------------------------------------------------------------------ the pure part

func ls(s: string): seq[string] = s.split('\n')

proc hunk(os, oc, ns, nc: int): LineHunk =
  LineHunk(oldStart: os, oldCount: oc, newStart: ns, newCount: nc)

proc applyHunks(old: seq[string], plan: ReloadPlan): seq[string] =
  ## The old lines with the hunks applied: must give the new lines.
  var i = 0
  for h in plan.hunks:
    while i < h.oldStart:
      result.add old[i]
      inc i
    for j in 0 ..< h.newCount: result.add plan.newLines[h.newStart + j]
    i += h.oldCount
  while i < old.len:
    result.add old[i]
    inc i

const lf = TextFormat(bom: false, crlf: false, mixed: false)

proc plan(old, disk: string, cur = lf, limits = defaultReloadLimits()): ReloadPlan =
  planReload(old.ls, disk, cur, limits)

suite "bounded line diff":
  test "equal text is no change, whatever the trailing newline":
    check plan("a\nb\n", "a\nb\n").kind == rkNoChange
    check plan("", "").kind == rkNoChange
    check plan("a\nb", "a\nb").kind == rkNoChange
    check plan("a\nb", "a\nb\n").kind == rkDiff       # the final newline is a line

  test "an insertion above, in the middle and at the end":
    var p = plan("a\nb\nc", "x\na\nb\nc")
    check p.kind == rkDiff and p.hunks == @[hunk(0, 0, 0, 1)]
    p = plan("a\nb\nc", "a\nx\ny\nb\nc")
    check p.hunks == @[hunk(1, 0, 1, 2)]
    p = plan("a\nb\nc", "a\nb\nc\nd")
    check p.hunks == @[hunk(3, 0, 3, 1)]

  test "a deletion above, in the middle and at the end":
    var p = plan("a\nb\nc", "b\nc")
    check p.hunks == @[hunk(0, 1, 0, 0)]
    p = plan("a\nb\nc\nd", "a\nd")
    check p.hunks == @[hunk(1, 2, 1, 0)]
    p = plan("a\nb\nc", "a")
    check p.hunks == @[hunk(1, 2, 1, 0)]

  test "a replacement, and several hunks sorted and apart":
    var p = plan("a\nb\nc", "a\nB1\nB2\nc")
    check p.hunks == @[hunk(1, 1, 1, 2)]
    p = plan("a\nb\nc\nd\ne\nf\ng", "a\nB\nc\nd\nF\nf\ng\nh")
    check p.hunks == @[hunk(1, 1, 1, 1), hunk(4, 1, 4, 1), hunk(7, 0, 7, 1)]
    check applyHunks("a\nb\nc\nd\ne\nf\ng".ls, p) == "a\nB\nc\nd\nF\nf\ng\nh".ls

  test "a line appended after a trailing empty line attaches before it":
    # an insertion at the very end after an empty last line would push that line's marker
    let p = plan("a\n", "a\nx\n")
    check p.hunks == @[hunk(1, 0, 1, 1)]
    let q = plan("a\n", "a\n\nx\n")
    check q.hunks == @[hunk(1, 0, 1, 2)]
    check applyHunks("a\n".ls, q) == "a\n\nx\n".ls

  test "the final newline appears and disappears":
    var p = plan("a\nb", "a\nb\n")
    check p.hunks == @[hunk(2, 0, 2, 1)]
    p = plan("a\nb\n", "a\nb")
    check p.hunks == @[hunk(2, 1, 2, 0)]
    check applyHunks("a\nb\n".ls, p) == "a\nb".ls

  test "every random pair of texts is rebuilt exactly by its hunks":
    var r = initRand(20260418)
    for round in 0 ..< 400:
      var a: seq[string]
      for i in 0 ..< r.rand(0 .. 14): a.add $r.rand(0 .. 5)
      var b = a
      for i in 0 ..< r.rand(0 .. 5):
        case r.rand(0 .. 2)
        of 0:
          if b.len > 0: b.delete r.rand(0 .. b.high)
        of 1: b.insert($r.rand(0 .. 7), r.rand(0 .. b.len))
        else:
          if b.len > 0: b[r.rand(0 .. b.high)] = $r.rand(6 .. 9)
      let old = a.join("\n").ls
      let disk = b.join("\n")
      let p = planReload(old, disk, lf)
      if p.kind == rkNoChange: check old == disk.ls
      else:
        check p.kind == rkDiff
        check applyHunks(old, p) == disk.ls
        var end0 = 0
        var delta = 0
        for h in p.hunks:
          check h.oldCount > 0 or h.newCount > 0
          check h.oldStart >= end0
          check h.newStart == h.oldStart + delta
          end0 = h.oldStart + h.oldCount
          delta += h.newCount - h.oldCount

  test "lines map exactly where they survive and clamp where they changed":
    # old: a b c d e f -> new: x a c D1 D2 D3 e f
    let p = plan("a\nb\nc\nd\ne\nf", "x\na\nc\nD1\nD2\nD3\ne\nf")
    check p.kind == rkDiff
    check p.mapLine(0) == 1                      # a, below the insertion
    check p.mapLine(2) == 2                      # c, after the deleted b
    check p.mapLine(4) == 6                      # e, below the replacement
    check p.mapLine(5) == 7
    check survives(p.hunks, 0) and survives(p.hunks, 2) and survives(p.hunks, 4)
    check not survives(p.hunks, 1)               # the deleted b
    check not survives(p.hunks, 3)               # the replaced d
    check p.mapLine(1) == 2                      # b was deleted: the line that follows (c)
    check p.mapLine(3) == 3                      # d: the first line of its replacement
    check p.mapLine(99) == 7                     # beyond the text: the last line
    check p.mapLine(-4) == 0

  test "a longer old block clamps to the last line of a shorter replacement":
    let p = plan("a\nb\nc\nd\ne", "a\nX\ne")
    check p.hunks == @[hunk(1, 3, 1, 1)]
    check p.mapLine(1) == 1 and p.mapLine(2) == 1 and p.mapLine(3) == 1
    check p.mapLine(4) == 2

  test "carets map to the surviving line, the next line, or the end of the text":
    var p = plan("a\nb\nc\nd", "a\nb")
    check p.mapPos((3, 0)) == (1, 1)             # deleted at the end: the end of the text
    check p.mapPos((1, 1)) == (1, 1)
    p = plan("a\nb\nc\nd", "a\nc\nd")
    check p.mapPos((1, 1)) == (1, 0)             # b was deleted: the start of c
    check p.mapPos((2, 1)) == (1, 1)             # c survives, one line up
    p = plan("a\nxxxxx\nb", "a\nabc\nb")
    check p.mapPos((1, 5)) == (1, 3)             # a shorter line: the end of it
    check p.mapPos((1, 2)) == (1, 2)
    p = plan("x\ny", "x\ny\nz")
    check p.mapPos((1, 1)) == (1, 1)
    check p.mapPos((7, 9)) == (2, 1)             # clamped to the document

  test "without a diff a position maps to itself":
    check plan("a\nb", "a\nb").kind == rkNoChange
    check plan("a\nb", "a\nb").mapPos((1, 2)) == (1, 2)
    check plan("a\nb", "a\nb").mapPos((7, 9)) == (7, 9)
    check plan("a\nb", "a\r\nb").kind == rkFallback
    check plan("a\nb", "a\r\nb").mapPos((1, 1)) == (1, 1)

  test "a column inside a multibyte character snaps to its start":
    let p = plan("a\nxxxxxx\nb", "a\né😃\nb")     # é is 2 bytes, 😃 is 4
    check p.hunks == @[hunk(1, 1, 1, 1)]
    check p.mapPos((1, 5)) == (1, 2)             # inside the emoji
    check p.mapPos((1, 3)) == (1, 2)             # the emoji's second byte
    check p.mapPos((1, 6)) == (1, 6)
    check p.mapPos((1, 99)) == (1, 6)

  test "format changes and bad bytes are fallbacks decided before any diff":
    let a = "a\nb\n"
    check plan(a, "\xEF\xBB\xBFa\nb\nc\n").reason == frBomChanged
    check plan(a, "a\nb\nc\n", TextFormat(bom: true)).reason == frBomChanged
    check plan(a, "a\r\nb\r\nc\r\n").reason == frLineEndingChanged
    check plan(a, "a\nb\nc\n", TextFormat(crlf: true)).reason == frLineEndingChanged
    check plan(a, "a\r\nb\nc\n").reason == frMixedEndings
    check plan(a, "a\nb\nc\n", TextFormat(mixed: true)).reason == frMixedEndings
    check plan(a, "a\nb\xff\n").reason == frInvalidUtf8
    # a UTF-16 surrogate (ED A0 80) passes Nim's validator but not the editor's
    check plan(a, "a\n\xED\xA0\x80\n").reason == frInvalidUtf8
    check plan(a, "a\nb\xC0\x80\n").reason == frInvalidUtf8
    check plan(a, "a\rb\nc\n").reason == frLoneCr
    check plan(a, "a\nb\r").reason == frLoneCr
    for p in [plan(a, "\xEF\xBB\xBFa\n"), plan(a, "a\nb\xff\n"), plan(a, "a\r\nb\r\n")]:
      check p.kind == rkFallback and p.hunks.len == 0 and p.newLines.len == 0
    # the same format on both sides is fine, also CRLF and a BOM
    check plan(a, "\xEF\xBB\xBFa\r\nb\r\nc\r\n", TextFormat(bom: true, crlf: true)).kind == rkDiff
    check plan(a, "\xEF\xBB\xBFa\nb\n", TextFormat(bom: true)).kind == rkNoChange

  test "limits give a reason, not a partial result":
    var big = ""
    var other = ""
    for i in 0 ..< 60:
      big.add "line " & $i & "\n"
      other.add "other " & $i & "\n"
    var l = defaultReloadLimits()
    l.maxLines = 20
    check plan(big, big & "x", lf, l).reason == frTooManyLines
    l = defaultReloadLimits()
    l.maxBytes = 100
    check plan(big, big & "x", lf, l).reason == frTooLarge
    check plan("a", big, lf, l).reason == frTooLarge
    l = defaultReloadLimits()
    l.maxEditDistance = 10
    check plan(big, other, lf, l).reason == frTooManyChanges
    l = defaultReloadLimits()
    l.maxChangedLines = 50
    check plan(big, other, lf, l).reason == frTooManyChanges
    l = defaultReloadLimits()
    l.maxBudget = 5
    check plan(big, other, lf, l).reason == frBudget
    check plan(big, other).kind == rkDiff        # the defaults take it

  test "two edits far apart are two hunks, however long the span between them":
    var old: seq[string]
    for i in 0 ..< 11_000: old.add "line " & $i
    var new = old
    new[0] = "first changed"
    new[^1] = "last changed"
    let p = planReload(old, new.join("\n"), lf)          # 22,000 lines in the span
    check p.kind == rkDiff
    check p.hunks == @[hunk(0, 1, 0, 1), hunk(10_999, 1, 10_999, 1)]
    check applyHunks(old, p) == new
    new.insert("inserted", 5_000)                       # and a third one in the middle
    let q = planReload(old, new.join("\n"), lf)
    check q.kind == rkDiff and q.hunks.len == 3
    check applyHunks(old, q) == new
    # the limits still count the edits themselves
    var l = defaultReloadLimits()
    l.maxChangedLines = 4                               # 2 + 2 replaced lines and 1 inserted
    check planReload(old, new.join("\n"), lf, l).reason == frTooManyChanges
    l.maxChangedLines = 5
    check planReload(old, new.join("\n"), lf, l).kind == rkDiff

  test "a pure insertion or deletion obeys the same limits":
    var big = ""
    var fits = ""
    for i in 0 ..< 2_001:
      if i < 2_000: fits.add "new " & $i & "\n"
      big.add "new " & $i & "\n"
    check plan("a\nb\n", "a\n" & big & "b\n").reason == frTooManyChanges    # 2,001 > 2,000
    check plan("a\n" & big & "b\n", "a\nb\n").reason == frTooManyChanges
    check plan("a\nb\n", "a\n" & fits & "b\n").kind == rkDiff
    var l = defaultReloadLimits()
    l.shouldStop = proc(): bool = true                  # a request to stop is not ignored
    check plan("a\nb\n", "a\nx\nb\n", lf, l).reason == frTimeout
    check plan("a\nx\nb\n", "a\nb\n", lf, l).reason == frTimeout
    check plan("a\nb\n", "a\nb\n", lf, l).kind == rkNoChange   # nothing to do, nothing to stop
    l = defaultReloadLimits()
    l.maxBudget = 2
    check plan("a\nb\n", "a\nx\ny\nz\nb\n", lf, l).reason == frBudget
    var calls = 0
    l = defaultReloadLimits()
    l.timeoutMs = 10
    l.clock = proc(): int64 =
      inc calls
      if calls < 2: 0 else: 100
    check plan("a\nb\n", "a\nx\nb\n", lf, l).reason == frTimeout

  test "the round that reaches the end is bounded too":
    var l = defaultReloadLimits()
    l.maxBudget = 6                                     # a to b needs more steps than that
    check plan("a", "b", lf, l).reason == frBudget
    l.maxBudget = 4_000
    check plan("a", "b", lf, l).kind == rkDiff
    var calls = 0
    l = defaultReloadLimits()
    l.timeoutMs = 10
    l.clock = proc(): int64 =                           # runs out after the first rounds
      inc calls
      if calls < 4: 0 else: 100
    check plan("a", "b", lf, l).reason == frTimeout

  test "a clock that runs out, or a stop request, is a timeout":
    var big = ""
    var other = ""
    for i in 0 ..< 60:
      big.add "line " & $i & "\n"
      other.add "other " & $i & "\n"
    var ticks = 0'i64
    var l = defaultReloadLimits()
    l.timeoutMs = 10
    l.clock = proc(): int64 =
      ticks += 100
      ticks
    check plan(big, other, lf, l).reason == frTimeout
    l = defaultReloadLimits()
    l.shouldStop = proc(): bool = true
    check plan(big, other, lf, l).reason == frTimeout
    ticks = 0
    l = defaultReloadLimits()
    l.clock = proc(): int64 =        # a clock that stands still never times out
      ticks
    check plan(big, other, lf, l).kind == rkDiff

# ----------------------------------------------------------------- the editor

let root = canonicalPath(getTempDir()) / ("nimrad-reloadundo-" & $getCurrentProcessId())
removeDir root
createDir root

Application.init()
let ide = newIdeForm(settingsFile = root / "settings.json", diskCheckDelay = 0.0)
ide.showWindow(1000, 700)

var errors: seq[string]
ide.showError = proc(text: string) = errors.add text
# A multi-file step that cannot be stepped together asks; the tests keep the step.
ide.askForgetStep = proc(text, choice: string): bool =
  errors.add text
  false
ide.askSave = proc(unitName: string): SaveChoice = scCancel
ide.askMissing = proc(unitName: string, files: seq[string]): MissingChoice = mcCancel

var dir: string
var counter = 0
var stamp = 0

proc external(path, data: string) =
  ## Another program writes `path` (a time of its own, so the stamp always differs).
  writeFile(path, data)
  inc stamp
  setLastModificationTime(path, fromUnix(1_900_000_000 + stamp))

proc reload(path, data: string): int =
  external(path, data)
  ide.checkDiskChanges(force = true)

type Unit = tuple[ed: UnitEditor, path: string]

proc addUnit(text: string): Unit =
  ## A plain code unit of the project, open, holding `text`.
  inc counter
  let name = "ru" & $counter
  let path = dir / (name & ".nim")
  writeFile(path, text)
  doAssert ide.addToProject(path)
  result = (ide.openUnit(name), path)
  doAssert result.ed != nil
  result.ed.showCode()
  doAssert not result.ed.modified

proc withHistory(text: string): Unit =
  ## A clean unit with one earlier undo step: "#" typed in front, then saved.
  result = addUnit(text)
  result.ed.code.insertAt((0, 0), "#")
  doAssert ide.trySave(result.ed)
  doAssert not result.ed.modified and result.ed.code.model.canUndo

proc marks(ed: UnitEditor): array[BookmarkSlots, int] =
  for s in 0 ..< BookmarkSlots: result[s] = ed.bookmarks.lineOf(s)

proc orphanFree(ed: UnitEditor): bool =
  ## Every bookmark marker belongs to a slot and the other way round.
  var onSlots: seq[int]
  for s in 0 ..< BookmarkSlots:
    let l = ed.bookmarks.lineOf(s)
    if l >= 0 and l notin onSlots: onSlots.add l
  onSlots.sort()
  var seen = ed.code.markerLines(MarkerKind.mkBookmark)
  seen.sort()
  seen == onSlots

suite "reloading clean code as one undo step":
  test "a project to work in":
    dir = root / "Proj"
    check ide.newApplication(dir, "Proj")
    check ide.editors.len > 0

  test "the reload is one step; undo leaves the old text unsaved, redo saves it again":
    let (ed, path) = addUnit("one\ntwo\nthree\n")
    ed.code.insertAt((0, 0), "# ")
    check ide.trySave(ed)
    let before = ed.code.text
    check before == "# one\ntwo\nthree\n"
    ed.code.caretPos = (1, 2)
    let top = ed.code.model.undoTopId
    check reload(path, "# one\nTWO\nthree\nfour\n") == 1
    check ed.lastReload == (rkDiff, frNone)
    check ed.code.text == "# one\nTWO\nthree\nfour\n"
    check not ed.modified and not ed.code.modified
    check ed.diskChanged == (nim: false, nfm: false)
    check ed.code.model.undoTopId != top
    check ide.status.panels[ord spMessage].text == "Reloaded " & ed.unitName & " from disk"
    check ed.code.caretPos == (1, 2)
    # one undo takes the whole reload back, and the text is unsaved
    check ed.code.undo()
    check ed.code.text == before
    check ed.modified and ed.code.modified
    check ed.code.caretPos == (1, 2)
    # the next one is the edit made before the reload
    check ed.code.undo()
    check ed.code.text == "one\ntwo\nthree\n"
    check ed.modified
    check not ed.code.model.canUndo
    check ed.code.redo()
    check ed.code.text == before
    check ed.code.redo()
    check ed.code.text == "# one\nTWO\nthree\nfour\n"
    check not ed.modified                    # the reloaded text is the saved one
    check not ed.code.model.canRedo
    # and the disk was never written by the editor
    check readFile(path) == "# one\nTWO\nthree\nfour\n"

  test "two reloads in a row are two steps":
    let (ed, path) = addUnit("a\nb\n")
    check reload(path, "a\nb\nc\n") == 1
    check reload(path, "a\nB\nc\n") == 1
    check ed.code.text == "a\nB\nc\n" and not ed.modified
    check ed.code.undo()
    check ed.code.text == "a\nb\nc\n" and ed.modified
    check ed.code.undo()
    check ed.code.text == "a\nb\n" and ed.modified
    check not ed.code.model.canUndo
    check ed.code.redo() and ed.code.redo()
    check ed.code.text == "a\nB\nc\n" and not ed.modified

  test "the fold map is built once for the whole reload, not after every hunk":
    # thousands of hunks each rebuilding the regions over the whole text froze the IDE
    var text, disk = ""
    for i in 0 ..< 40:
      text.add "proc p" & $i & "() =\n  discard 1\n  discard 2\n"
      disk.add "proc p" & $i & "() =\n  discard 1\n"
      if i mod 2 == 0: disk.add "  # new\n"
      disk.add "  discard 2\n"
    let (ed, path) = addUnit(text)
    ed.code.folding = true
    ed.code.caretPos = (0, 0)
    check ed.code.canFold(3) and ed.code.canFold(9)
    ed.code.toggleFold(3)                            # p1, above the hunk of p2
    ed.code.toggleFold(9)                            # p3, below hunks: it moves down
    check ed.code.isFolded(3) and ed.code.isFolded(9)
    var notes, withFolds = 0
    let id = ed.code.model.addChangeListener(proc(first, oldN, newN: int) =
      inc notes
      if ed.code.foldMap != nil: inc withFolds)
    check reload(path, disk) == 1
    ed.code.model.removeChangeListener(id)
    check ed.lastReload.kind == rkDiff and ed.code.text == disk
    check notes == 20                                # one edit per hunk ...
    check withFolds == 0                             # ... and no fold map to keep up to date
    check ed.code.folding and ed.code.foldMap != nil
    check ed.code.isFolded(4) and ed.code.isFolded(11)   # collapsed again where they went
    check not ed.code.isFolded(3)
    check ed.code.undo() and ed.code.text == text

  test "folds survive a reload whose hunks did not come out as planned":
    var text, disk = "# top\n"
    for i in 0 ..< 6:
      text.add "proc p" & $i & "() =\n  discard 1\n"
      disk.add "proc p" & $i & "() =\n  discard " & (if i == 2: "2" else: "1") & "\n"
    let (ed, path) = addUnit(text)
    ed.code.folding = true
    ed.code.caretPos = (0, 0)
    ed.code.toggleFold(3)                            # p1
    ed.code.toggleFold(9)                            # p4
    check ed.code.isFolded(3) and ed.code.isFolded(9)
    var armed = true
    let id = ed.code.model.addChangeListener(proc(first, oldN, newN: int) =
      if armed:                                      # something else edits the text meanwhile
        armed = false
        discard ed.code.model.replace((0, 0), (0, 0), "x"))
    check reload(path, "\n" & disk) == 1
    ed.code.model.removeChangeListener(id)
    check not armed
    check ed.lastReload == (rkFallback, frNone)
    check ed.code.text == "\n" & disk and not ed.modified
    check ed.code.folding
    check ed.code.isFolded(4) and ed.code.isFolded(10)   # where they went
    check not ed.code.isFolded(6)

  test "after Fold All a one-line reload takes time in proportion to the regions":
    # every region collapsed again on its own redid the hidden ranges of all of them
    proc timed(regions: int): float =
      var text = ""
      for i in 0 ..< regions: text.add "proc p" & $i & "() =\n  discard\n"
      result = Inf
      for run in 0 ..< 3:
        let (ed, path) = addUnit(text)
        ed.code.folding = true
        ed.code.caretPos = (0, 0)
        ed.code.foldAll()
        check ed.code.isFolded(0) and ed.code.isFolded(2 * regions - 2)
        external(path, "# top\n" & text)
        let t0 = getMonoTime()                        # the reload alone, not the IDE's disk check
        check ed.reloadFromDisk(nim = true, nfm = false, preserveUndo = true)
        result = min(result, float((getMonoTime() - t0).inMicroseconds) / 1000)
        check ed.lastReload.kind == rkDiff
        check ed.code.isFolded(1) and ed.code.isFolded(2 * regions - 1)   # all collapsed again
        check not ed.code.isFolded(0)
        discard ide.closeEditor(ed)
    let small = timed(1_000)
    let big = timed(4_000)
    checkpoint "1000 regions: " & $small & " ms, 4000 regions: " & $big & " ms"
    echo "    fold all + reload: 1000 regions ", small.formatFloat(ffDecimal, 1), " ms, 4000 regions ",
         big.formatFloat(ffDecimal, 1), " ms"
    check big < 10 * max(small, 5.0)                 # four times the regions: not sixteen times the time

  test "a reload that changes nothing leaves the history alone":
    let (ed, path) = withHistory("a\nb\nc\n")
    ed.code.caretPos = (2, 1)
    let top = ed.code.model.undoTopId
    let ver = ed.code.model.version
    check reload(path, readFile(path)) == 1        # a new time, the same bytes
    check ed.lastReload.kind == rkNoChange
    check ed.code.model.undoTopId == top
    check ed.code.model.version == ver
    check ed.code.caretPos == (2, 1)
    check not ed.modified
    check ed.diskChanged == (nim: false, nfm: false)
    check ide.checkDiskChanges(force = true) == 0

  test "the explicit reload still drops the changes and the history":
    let (ed, path) = withHistory("a\nb\n")
    ed.code.insertAt((1, 0), "unsaved ")
    external(path, "disk\n")
    check ed.reloadFromDisk()
    check ed.code.text == "disk\n"
    check not ed.modified and not ed.code.model.canUndo and not ed.code.model.canRedo

  test "the caret and the numbered bookmarks follow their lines":
    var text = ""
    for i in 0 ..< 10: text.add "l" & $i & "\n"
    let (ed, path) = addUnit(text)
    ed.bookmarks.set(1, 2)
    ed.bookmarks.set(2, 5)
    ed.bookmarks.set(3, 8)
    ed.bookmarks.set(4, 3)                           # on the line that goes away
    ed.code.caretPos = (6, 1)
    let was = ed.marks
    # n1 n2 inserted above l1, l3 deleted
    let disk = "l0\nn1\nn2\nl1\nl2\nl4\nl5\nl6\nl7\nl8\nl9\n"
    check reload(path, disk) == 1
    check ed.lastReload.kind == rkDiff
    check ed.code.text == disk
    check ed.bookmarks.lineOf(1) == 4 and ed.code.lineAt(4) == "l2"
    check ed.bookmarks.lineOf(2) == 6 and ed.code.lineAt(6) == "l5"
    check ed.bookmarks.lineOf(3) == 9 and ed.code.lineAt(9) == "l8"
    check ed.bookmarks.lineOf(4) == -1               # its line is gone
    check ed.code.caretPos == (7, 1) and ed.code.lineAt(7) == "l6"
    check ed.orphanFree
    let after = ed.marks
    # undo brings every bookmark and the caret back
    check ed.code.undo()
    check ed.marks == was
    check ed.code.caretPos == (6, 1)
    check ed.code.text == text
    check ed.orphanFree
    # redo moves them again, the dropped one is dropped again
    check ed.code.redo()
    check ed.marks == after
    check ed.code.caretPos == (7, 1)
    check ed.orphanFree
    check not ed.modified

  test "a caret on a deleted line goes to the start of the next one":
    let (ed, path) = addUnit("a\nb\nc\nd\n")
    ed.code.caretPos = (1, 1)
    check reload(path, "a\nc\nd\n") == 1
    check ed.code.caretPos == (1, 0) and ed.code.lineAt(1) == "c"
    check ed.code.undo()
    check ed.code.caretPos == (1, 1)

  test "a selection maps at both ends":
    let (ed, path) = addUnit("a\nb\nc\nd\ne\n")
    ed.code.select((1, 0), (3, 1))
    check reload(path, "x\ny\na\nb\nc\nd\ne\n") == 1
    check ed.code.model.selection == sel((3, 0), (5, 1))
    check ed.code.undo()
    check ed.code.model.selection == sel((1, 0), (3, 1))

  test "secondary carets follow their lines, and undo and redo bring them back":
    let (ed, path) = addUnit("a\nb\nc\nd\ne\n")
    ed.code.caretPos = (4, 1)
    ed.code.addCaret((2, 1))
    ed.code.addCaret((3, 1), (3, 0))                 # with a selection
    check ed.code.extraCaretCount == 2
    check reload(path, "x\ny\na\nc\nd\ne\n") == 1  # two above, b deleted
    check ed.code.text == "x\ny\na\nc\nd\ne\n"
    check ed.code.caretPos == (5, 1)
    check ed.code.extraCaretCount == 2
    let extra = ed.code.extraCarets
    check extra[0].pos == (3, 1) and extra[0].anchor == (3, 1)   # c
    check extra[1].pos == (4, 1) and extra[1].anchor == (4, 0)   # d
    check ed.code.undo()
    check ed.code.caretPos == (4, 1)
    check ed.code.extraCaretCount == 2
    check ed.code.extraCarets[0].pos == (2, 1) and ed.code.extraCarets[1].pos == (3, 1)
    check ed.code.extraCarets[1].anchor == (3, 0)
    check ed.code.redo()
    check ed.code.caretPos == (5, 1)
    check ed.code.extraCarets == extra
    check not ed.modified

  test "secondary carets on lines that merge are one caret":
    let (ed, path) = addUnit("a\nb\nc\nd\n")
    ed.code.caretPos = (3, 0)
    ed.code.addCaret((1, 1))
    ed.code.addCaret((2, 1))                         # b and c both go
    check reload(path, "a\nd\n") == 1
    check ed.code.caretPos == (1, 0)
    check ed.code.extraCaretCount == 0               # both land on the start of d: the primary's place
    check ed.code.undo()
    check ed.code.extraCaretCount == 2

  test "a caret that lands on a selection merges with it, the same after redo":
    for backward in [true, false]:
      let (ed, path) = addUnit("a\nb\nc\nd\n")
      ed.code.caretPos = (1, 1)                      # on b, which goes
      if backward: ed.code.addCaret((2, 0), (2, 1))  # c, selected from its start
      else: ed.code.addCaret((2, 1), (2, 0))
      check ed.code.extraCaretCount == 1
      check reload(path, "a\nc\nd\n") == 1
      checkpoint "backward=" & $backward
      check ed.code.extraCaretCount == 0             # one selection, not two on top of each other
      let merged = ed.code.model.selections
      check merged == @[sel((1, 0), (1, 1))]
      check ed.code.undo()
      check ed.code.caretPos == (2 - 1, 1)
      check ed.code.extraCaretCount == 1
      let x = ed.code.extraCarets[0]
      check x.pos == (if backward: (2, 0) else: (2, 1))
      check x.anchor == (if backward: (2, 1) else: (2, 0))
      check ed.code.redo()
      check ed.code.extraCaretCount == 0
      check ed.code.model.selections == merged

  test "a bookmark on a line the file shortened is dropped and comes back with undo":
    let (ed, path) = addUnit("a\nb\nc\nd\ne\n")
    ed.bookmarks.set(7, 4)
    ed.bookmarks.set(2, 1)
    check reload(path, "a\nb\n") == 1
    check ed.code.text == "a\nb\n"
    check ed.bookmarks.lineOf(2) == 1
    check ed.bookmarks.lineOf(7) == -1
    check ed.orphanFree
    check ed.code.undo()
    check ed.bookmarks.lineOf(7) == 4 and ed.bookmarks.lineOf(2) == 1
    check ed.orphanFree

  test "two reloads that each drop a bookmark give them back to their own slots":
    let (ed, path) = addUnit("a\nb\nc\n")
    ed.bookmarks.set(1, 1)                           # on b
    ed.bookmarks.set(2, 2)                           # on c
    check reload(path, "a\nc\n") == 1               # b goes
    check ed.bookmarks.lineOf(1) == -1 and ed.bookmarks.lineOf(2) == 1
    check reload(path, "a\n") == 1                   # c goes
    check ed.bookmarks.lineOf(1) == -1 and ed.bookmarks.lineOf(2) == -1
    check ed.orphanFree
    check ed.code.undo()                             # c is back, and it is slot 2
    check ed.code.text == "a\nc\n"
    check ed.bookmarks.lineOf(2) == 1 and ed.bookmarks.lineOf(1) == -1
    check ed.orphanFree
    check ed.code.undo()                             # b is back, and it is slot 1
    check ed.code.text == "a\nb\nc\n"
    check ed.bookmarks.lineOf(1) == 1 and ed.bookmarks.lineOf(2) == 2
    check ed.orphanFree
    check ed.code.redo() and ed.code.redo()          # both are dropped again
    check ed.code.text == "a\n"
    check ed.bookmarks.lineOf(1) == -1 and ed.bookmarks.lineOf(2) == -1
    check ed.orphanFree

  test "two bookmarks on one deleted line both come back with undo":
    let (ed, path) = addUnit("a\nb\nc\nd\n")
    ed.bookmarks.set(3, 2)
    ed.bookmarks.set(4, 2)
    ed.bookmarks.set(6, 3)                           # d, below
    check reload(path, "a\nb\nd\n") == 1
    check ed.bookmarks.lineOf(3) == -1 and ed.bookmarks.lineOf(4) == -1
    check ed.bookmarks.lineOf(6) == 2
    check ed.code.undo()
    check ed.bookmarks.lineOf(3) == 2 and ed.bookmarks.lineOf(4) == 2
    check ed.bookmarks.lineOf(6) == 3
    check ed.orphanFree
    check ed.code.redo()
    check ed.bookmarks.lineOf(3) == -1 and ed.bookmarks.lineOf(4) == -1
    check ed.bookmarks.lineOf(6) == 2
    check ed.orphanFree

  test "text added after a trailing empty line leaves a bookmark on it alone":
    let (ed, path) = addUnit("a\n")                   # lines "a" and ""
    ed.bookmarks.set(5, 1)                           # on the empty last line
    check reload(path, "a\n\nx\n") == 1
    check ed.bookmarks.lineOf(5) == 3                # the final "" is still the same line
    check ed.code.lineAt(3) == ""
    check ed.code.undo()
    check ed.bookmarks.lineOf(5) == 1
    check ed.code.redo()
    check ed.bookmarks.lineOf(5) == 3

  test "the final newline added or removed":
    let (ed, path) = addUnit("a\nb")
    ed.bookmarks.set(1, 1)
    check reload(path, "a\nb\n") == 1
    check ed.code.text == "a\nb\n" and ed.bookmarks.lineOf(1) == 1
    check reload(path, "a\nb") == 1
    check ed.code.text == "a\nb" and ed.bookmarks.lineOf(1) == 1
    check ed.code.undo() and ed.code.text == "a\nb\n"
    check ed.code.undo() and ed.code.text == "a\nb"
    check ed.bookmarks.lineOf(1) == 1

  test "an emptied file":
    let (ed, path) = addUnit("a\nb\n")
    ed.bookmarks.set(1, 1)
    ed.code.caretPos = (1, 1)
    check reload(path, "") == 1
    check ed.code.text == "" and ed.code.lineCount == 1
    check ed.code.caretPos == (0, 0)
    check not ed.modified
    check ed.orphanFree
    check ed.code.undo()
    check ed.code.text == "a\nb\n"
    check ed.bookmarks.lineOf(1) == 1
    check ed.code.redo() and ed.code.text == ""

  test "a file filled from nothing":
    let (ed, path) = addUnit("")
    check reload(path, "a\nb\n") == 1
    check ed.code.text == "a\nb\n" and not ed.modified
    check ed.code.undo() and ed.code.text == ""

  test "unsaved edits are never replaced: the conflict is reported once":
    let (ed, path) = withHistory("a\nb\n")
    ed.code.insertAt((0, 0), "mine ")
    let top = ed.code.model.undoTopId
    let kind = ed.lastReload
    check reload(path, "#a\nb\nfrom outside\n") == 0
    check ed.code.text == "mine #a\nb\n"
    check ed.modified and ed.code.model.undoTopId == top
    check ed.lastReload == kind
    check ed.diskChanged.nim
    check ed.diskConflict == false                   # the idle poll already told about it
    check ide.status.panels[ord spMessage].text == ed.unitName & " changed on disk (unsaved edits kept)"
    check ide.checkDiskChanges(force = true) == 0
    # undoing the edit makes it clean again: the next poll takes the disk text as a step
    check ed.code.undo()
    check ed.code.text == "#a\nb\n"
    check ide.checkDiskChanges(force = true) == 1
    check ed.code.text == "#a\nb\nfrom outside\n" and not ed.modified

  test "a read-only code view is reloaded without a history":
    let (ed, path) = withHistory("a\nb\n")
    ed.code.readOnly = true
    check reload(path, "a\nb\nc\n") == 1
    check ed.code.text == "a\nb\nc\n"
    ed.code.readOnly = false

  test "a form unit takes the new .nim as an undo step":
    check ide.openUnit("unit1") != nil
    let ed = ide.openUnit("unit1")
    ed.showCode()
    check ed.isForm and not ed.modified
    let nim = ide.project.nimPathOf(ide.project.units[ide.project.findUnit("unit1")])
    let old = ed.code.text
    check reload(nim, readFile(nim) & "\nproc agentMadeThis*() = discard\n") == 1
    check ed.lastReload.kind == rkDiff
    check "agentMadeThis" in ed.code.text and not ed.modified
    check ed.code.undo()
    check ed.code.text == old and ed.modified
    check ed.code.redo()
    check "agentMadeThis" in ed.code.text and not ed.modified

  test "the .nim and the form file changed together: one undo step, the unit stays unsaved":
    # another program adds a Button to the form file and a proc to the .nim, but not
    # the control's import: the IDE adds that line (the unit needs saving to keep it)
    let ed = ide.openUnit("unit1")
    ed.showCode()
    check ed.isForm and not ed.modified
    let u = ide.project.units[ide.project.findUnit("unit1")]
    let nim = ide.project.nimPathOf(u)
    let nfmPath = ide.project.nfmPathOf(u)
    let old = ed.code.text
    check "controls/button" notin old
    let top = ed.code.model.undoTopId
    let nfm = readFile(nfmPath)
    let at = nfm.rfind(")")
    external(nim, readFile(nim) & "\nproc reloadedTogether*() = discard\n")
    external(nfmPath, nfm[0 ..< at] &
             "\n  (object :ReloadBtn Button (left 10) (top 12) (caption \"Hi\"))" & nfm[at .. ^1])
    check ide.checkDiskChanges(force = true) == 1
    check ed.lastReload.kind == rkDiff
    let after = ed.code.text
    check "reloadedTogether" in after and "import nimvcl/controls/button" in after
    var names: seq[string]
    for (c, _) in ed.componentTree: names.add c.name
    check "ReloadBtn" in names
    check ed.modified and ed.code.modified               # the import line is not on disk
    check ed.code.model.undoTopId != top
    check ed.code.undo()                                 # ONE undo takes both the diff and the import
    check ed.code.text == old
    check ed.code.model.undoTopId == top
    check ed.modified
    check ed.code.redo()
    check ed.code.text == after
    check ed.modified                                    # still unsaved after the redo
    check ed.code.undo() and ed.code.text == old
    check ed.code.redo()
    check ide.trySave(ed)
    check not ed.modified and "controls/button" in readFile(nim)
    check ed.code.undo() and ed.code.text == old and ed.modified   # saved text is a step away
    check ed.code.redo() and not ed.modified

  test "secondary carets go through a reload of both files, its undo and its redo":
    let ed = ide.openUnit("unit1")
    ed.showCode()
    let u = ide.project.units[ide.project.findUnit("unit1")]
    let nim = ide.project.nimPathOf(u)
    let nfmPath = ide.project.nfmPathOf(u)
    for (cls, imports) in [("Label", true), ("Button", false)]:   # Button is imported already
      checkpoint cls
      check not ed.modified
      let old = ed.code.text
      let n = ed.code.lineCount
      let want = [ed.code.lineAt(n - 4), ed.code.lineAt(n - 3), ed.code.lineAt(n - 2)]
      check want[0].len >= 2
      ed.code.caretPos = (n - 3, 0)
      ed.code.addCaret((n - 2, 0))
      ed.code.addCaret((n - 4, 2), (n - 4, 0))       # a selection
      let before = (ed.code.caretPos, ed.code.extraCarets)
      check ed.code.extraCaretCount == 2
      let nfm = readFile(nfmPath)
      let at = nfm.rfind(")")
      external(nim, "# above\n" & readFile(nim) & "\nproc carets" & cls & "*() = discard\n")
      external(nfmPath, nfm[0 ..< at] & "\n  (object :Carets" & cls & " " & cls &
               " (left 10) (top 40))" & nfm[at .. ^1])
      check ide.checkDiskChanges(force = true) == 1
      check ed.lastReload.kind == rkDiff
      check ed.modified == imports                    # an import the IDE added is not on disk
      proc where(): seq[string] =
        result.add ed.code.lineAt(ed.code.caretPos.line)
        for x in ed.code.extraCarets: result.add ed.code.lineAt(x.pos.line)
      proc check3() =
        check ed.code.extraCaretCount == 2
        check where() == @[want[1], want[0], want[2]]
        let x = ed.code.extraCarets
        if x.len == 2:
          check ed.code.caretPos.col == 0 and x[0].anchor.col == 0 and x[0].pos.col == 2
          check x[1].pos.col == 0 and x[0].pos.line + 2 == x[1].pos.line
      check3()
      let after = (ed.code.caretPos, ed.code.extraCarets)
      check ed.code.undo()
      check ed.code.text == old
      check (ed.code.caretPos, ed.code.extraCarets) == before
      check ed.code.redo()
      check3()
      check (ed.code.caretPos, ed.code.extraCarets) == after
      check ide.trySave(ed)
      ed.code.clearExtraCarets()

  test "secondary carets go through a touched .nim and a form file that needs an import":
    # the .nim gets a new time but the same bytes (no diff): the import the form file
    # needs is the only edit, and it must not drop the secondary carets either
    let ed = ide.openUnit("unit1")
    ed.showCode()
    let u = ide.project.units[ide.project.findUnit("unit1")]
    let nim = ide.project.nimPathOf(u)
    let nfmPath = ide.project.nfmPathOf(u)
    check not ed.modified
    let old = ed.code.text
    check "controls/checkbox" notin old
    let n = ed.code.lineCount
    let want = [ed.code.lineAt(n - 4), ed.code.lineAt(n - 3), ed.code.lineAt(n - 2)]
    check want[0].len >= 2
    ed.code.caretPos = (n - 3, 0)
    ed.code.addCaret((n - 2, 0))
    ed.code.addCaret((n - 4, 2), (n - 4, 0))         # a selection
    let before = (ed.code.caretPos, ed.code.extraCarets)
    let nfm = readFile(nfmPath)
    let at = nfm.rfind(")")
    external(nim, readFile(nim))                     # touched, not changed
    external(nfmPath, nfm[0 ..< at] & "\n  (object :TouchedBox CheckBox (left 10) (top 70))" &
             nfm[at .. ^1])
    check ide.checkDiskChanges(force = true) == 1
    check ed.lastReload.kind == rkNoChange
    check "controls/checkbox" in ed.code.text and ed.modified
    proc where(): seq[string] =
      result.add ed.code.lineAt(ed.code.caretPos.line)
      for x in ed.code.extraCarets: result.add ed.code.lineAt(x.pos.line)
    check ed.code.extraCaretCount == 2
    check where() == @[want[1], want[0], want[2]]
    let after = (ed.code.caretPos, ed.code.extraCarets)
    check ed.code.undo()
    check ed.code.text == old
    check (ed.code.caretPos, ed.code.extraCarets) == before
    check ed.code.redo()
    check (ed.code.caretPos, ed.code.extraCarets) == after
    check ide.trySave(ed)
    ed.code.clearExtraCarets()

  test "folds that a multi-hunk reload keeps come back with its undo and its redo":
    let (ed, path) = addUnit("# top\nproc a() =\n  echo 1\nproc b() =\n  echo 2\n# tail\n")
    ed.code.folding = true
    ed.code.caretPos = (0, 0)
    ed.code.toggleFold(1)
    ed.code.toggleFold(3)
    check ed.code.foldMap.collapsedLines == @[1, 3]
    let old = ed.code.text
    check reload(path, "# extra\n" & old & "# more\n") == 1   # lines above and below
    check ed.lastReload.kind == rkDiff
    check ed.code.foldMap.collapsedLines == @[2, 4]
    check ed.code.undo()
    check ed.code.text == old
    check ed.code.foldMap.collapsedLines == @[1, 3]
    check ed.code.redo()
    check ed.code.foldMap.collapsedLines == @[2, 4]
    check ed.code.undo() and ed.code.redo() and ed.code.undo()
    check ed.code.foldMap.collapsedLines == @[1, 3]
    # a fold the user changed since: undo and redo carry what is collapsed then
    ed.code.redo()
    ed.code.toggleFold(4)                            # b opens
    check ed.code.foldMap.collapsedLines == @[2]
    check ed.code.undo()
    check ed.code.foldMap.collapsedLines == @[1]
    check ed.code.redo()
    check ed.code.foldMap.collapsedLines == @[2]
    ed.code.folding = false

  test "folds go through undo and redo of a reload of both files too":
    # the imports the form file needs are part of the step: the folds map through them as well
    let ed = ide.openUnit("unit1")
    ed.showCode()
    let u = ide.project.units[ide.project.findUnit("unit1")]
    let nim = ide.project.nimPathOf(u)
    let nfmPath = ide.project.nfmPathOf(u)
    ed.code.insertAt(ed.code.model.docEnd, "proc foldA() =\n  echo 1\nproc foldB() =\n  echo 2\n")
    check ide.trySave(ed)
    ed.code.folding = true
    ed.code.foldMap.collapseAll()
    proc headers(): seq[string] = ed.code.foldMap.collapsedLines.mapIt(ed.code.lineAt(it))
    let heads = headers()
    check heads.len > 1
    check ed.code.foldMap.collapsedLines[0] > 0
    let old = ed.code.text
    check "controls/trackbar" notin old
    let nfm = readFile(nfmPath)
    let at = nfm.rfind(")")
    external(nim, "# top\n" & readFile(nim))
    external(nfmPath, nfm[0 ..< at] & "\n  (object :FoldBar TrackBar (left 10) (top 200))" &
             nfm[at .. ^1])
    check ide.checkDiskChanges(force = true) == 1
    check ed.lastReload.kind == rkDiff and "controls/trackbar" in ed.code.text
    check headers() == heads
    let after = ed.code.foldMap.collapsedLines
    check ed.code.undo()
    check ed.code.text == old and headers() == heads
    check ed.code.redo()
    check headers() == heads and ed.code.foldMap.collapsedLines == after
    check ide.trySave(ed)
    ed.code.foldMap.expandAll()
    ed.code.folding = false

  test "a reload folds nothing over a secondary caret":
    # the caret's line joins the folded procedure: the fold opens, so typing edits what shows
    let (ed, path) = addUnit("proc a() =\n  discard\necho 1\n# tail\n")
    ed.code.folding = true
    ed.code.caretPos = (3, 0)
    ed.code.addCaret((2, 1))
    ed.code.toggleFold(0)
    check ed.code.foldMap.collapsedLines == @[0]
    check reload(path, "proc a() =\n  discard\n  echo 1\n# tail\n") == 1
    check ed.lastReload.kind == rkDiff and ed.code.extraCaretCount == 1
    check ed.code.extraCarets[0].pos == (2, 1)
    check not ed.code.foldMap.isHidden(2) and not ed.code.foldMap.isHidden(3)
    var key = "Z"
    ed.code.doKeyPress(key)
    check ed.code.text == "proc a() =\n  discard\n Z echo 1\nZ# tail\n"
    ed.code.folding = false

  test "undoing an import added to a touched .nim brings back the saved state":
    # same bytes on disk, a form file that needs an import: the import edit is a step
    # of its own, so undoing it gives the file as it is on disk and the unit is clean
    let ed = ide.openUnit("unit1")
    ed.showCode()
    let u = ide.project.units[ide.project.findUnit("unit1")]
    let nim = ide.project.nimPathOf(u)
    let nfmPath = ide.project.nfmPathOf(u)
    check not ed.modified
    let old = ed.code.text
    check "controls/memo" notin old
    let nfm = readFile(nfmPath)
    let at = nfm.rfind(")")
    external(nim, readFile(nim))
    external(nfmPath, nfm[0 ..< at] & "\n  (object :TouchedMemo Memo (left 10) (top 120))" &
             nfm[at .. ^1])
    check ide.checkDiskChanges(force = true) == 1
    check ed.lastReload.kind == rkNoChange
    check "controls/memo" in ed.code.text and ed.modified
    let withImport = ed.code.text
    check ed.code.undo()
    check ed.code.text == old and old == readFile(nim)
    check not ed.modified and not ed.code.modified
    check ed.code.redo()
    check ed.code.text == withImport and ed.modified
    check ed.code.undo()
    check not ed.modified
    check ed.code.redo()
    check ide.trySave(ed)
    check not ed.modified

  test "an import sync leaves the bookmarks and breakpoints of the lines it keeps":
    # Button + Label become Label + Edit: the Label import survives, and its markers
    # stay on it through the reload, its undo and its redo
    let ed = ide.openUnit("unit1")
    ed.showCode()
    let u = ide.project.units[ide.project.findUnit("unit1")]
    let nim = ide.project.nimPathOf(u)
    let nfmPath = ide.project.nfmPathOf(u)
    var head: seq[string]                            # the form file up to its first component
    for l in readFile(nfmPath).splitLines:
      if l.startsWith("  (object :"): break
      head.add l
    proc form(classes: seq[string]): string =
      result = head.join("\n") & "\n"
      for cls in classes: result.add "  (object :Obj" & cls & " " & cls & " (left 10) (top 70))\n"
      result.add ")\n"
    external(nfmPath, form(@["Button", "Label"]))
    check ide.checkDiskChanges(force = true) == 1
    check ide.trySave(ed)
    proc labelLine(): int = ed.code.text.splitLines.find("import nimvcl/controls/label")
    let ln = labelLine()
    check ln >= 0 and "controls/edit" notin ed.code.text
    ed.code.caretPos = (ln, 2)
    ed.bookmarks.set(2, ln)
    ed.code.addMarker(ln, MarkerKind.mkBreakpoint)
    let before = ed.code.text
    external(nim, "# top\n" & readFile(nim))
    external(nfmPath, form(@["Label", "Edit"]))
    check ide.checkDiskChanges(force = true) == 1
    check ed.lastReload.kind == rkDiff and "controls/edit" in ed.code.text
    proc markersOnLabel(): bool =
      let l = labelLine()
      l >= 0 and ed.bookmarks.lineOf(2) == l and ed.code.caretPos.line == l and
        ed.code.markerLines(MarkerKind.mkBreakpoint) == @[l]
    check markersOnLabel()
    let after = ed.code.text
    check ed.code.undo()
    check ed.code.text == before and markersOnLabel()
    check ed.code.redo()
    check ed.code.text == after and markersOnLabel()
    check ed.orphanFree
    check ide.trySave(ed)
    ed.code.removeMarker(labelLine(), MarkerKind.mkBreakpoint)
    ed.bookmarks.clear 2

template fallbackTest(initial, disk: string, reason: FallbackReason, expectText: string,
                      bom = false, crlf = false) =
  ## `initial` is the unit's text (saved once after a typed "#", so there is a history),
  ## `disk` what another program writes; `expectText` is what the editor must hold afterwards.
  block:
    let (ed, path) = withHistory(initial)
    check ed.code.model.canUndo
    ed.bookmarks.set(2, max(0, ed.code.lineCount - 1))
    ed.code.caretPos = (ed.code.lineCount - 1, 0)
    check reload(path, disk) == 1
    check ed.lastReload == (rkFallback, reason)
    check ed.code.text == expectText
    check not ed.modified and not ed.code.modified
    check not ed.code.model.canUndo and not ed.code.model.canRedo
    check ed.code.model.hasBom == bom
    check (ed.code.model.lineEnding == leCRLF) == crlf
    check ed.diskChanged == (nim: false, nfm: false)
    # the caret and the bookmark are clamped into the new text
    let last = ed.code.lineCount - 1
    check ed.code.caretPos.line <= last
    check ed.code.caretPos.col <= ed.code.lineAt(ed.code.caretPos.line).len
    check ed.bookmarks.lineOf(2) in 0 .. last
    check ed.orphanFree
    # what was read is what the editor would write back
    if reason notin {frInvalidUtf8, frLoneCr, frMixedEndings}:
      check ed.code.model.toText == (if bom: disk[3 .. ^1] else: disk)
    check not ed.code.undo()

suite "fallbacks load the file as a whole":
  test "a BOM that appears":
    fallbackTest("a\nb\n", "\xEF\xBB\xBFa\nb\nc\n", frBomChanged, "a\nb\nc\n", bom = true)

  test "a BOM that goes":
    fallbackTest("\xEF\xBB\xBFa\nb\n", "a\nb\nc\n", frBomChanged, "a\nb\nc\n")

  test "LF becomes CRLF":
    fallbackTest("a\nb\n", "a\r\nb\r\nc\r\n", frLineEndingChanged, "a\nb\nc\n", crlf = true)

  test "CRLF becomes LF":
    fallbackTest("a\r\nb\r\n", "a\nb\nc\n", frLineEndingChanged, "a\nb\nc\n")

  test "CRLF stays CRLF: a diff":
    let (ed, path) = withHistory("a\r\nb\r\n")
    check reload(path, "#a\r\nb\r\nc\r\n") == 1
    check ed.lastReload.kind == rkDiff
    check ed.code.model.lineEnding == leCRLF and not ed.code.model.mixedEndings
    check ed.code.undo()
    check ed.code.text == "#a\nb\n"
    check ed.code.redo()
    check not ed.modified
    check ed.code.model.toText == "#a\r\nb\r\nc\r\n"

  test "a BOM that stays is a diff":
    let (ed, path) = withHistory("\xEF\xBB\xBFa\nb\n")
    check reload(path, "\xEF\xBB\xBF#a\nb\nc\n") == 1
    check ed.lastReload.kind == rkDiff
    check ed.code.model.hasBom and ed.code.text == "#a\nb\nc\n"

  test "mixed endings in the file":
    fallbackTest("a\nb\n", "a\r\nb\nc\n", frMixedEndings, "a\nb\nc\n")

  test "mixed endings in the editor":
    # two LF and one CRLF: LF wins, the file is mixed
    fallbackTest("a\r\nb\nc\n", "a\nb\nc\nd\n", frMixedEndings, "a\nb\nc\nd\n")

  test "bytes that are not UTF-8":
    fallbackTest("a\nb\n", "a\nb\xff\xfe\nc\n", frInvalidUtf8, "a\nb\xEF\xBF\xBD\xEF\xBF\xBD\nc\n")

  test "a lone CR":
    fallbackTest("a\nb\n", "a\rb\nc\n", frLoneCr, "a\nb\nc\n")

  test "too many differences":
    reloadLimits.maxEditDistance = 4
    defer: reloadLimits = defaultReloadLimits()
    var old, disk: string
    for i in 0 ..< 30:
      old.add "line " & $i & "\n"
      disk.add "other " & $i & "\n"
    fallbackTest(old, disk, frTooManyChanges, disk)

  test "too many changed lines":
    reloadLimits.maxChangedLines = 6
    defer: reloadLimits = defaultReloadLimits()
    fallbackTest("1\n2\n3\n4\n5\n6\n7\n", "a\nb\nc\nd\ne\nf\ng\nh\n", frTooManyChanges,
                 "a\nb\nc\nd\ne\nf\ng\nh\n")

  test "hunks that would shift too many lines fall back instead of freezing the editor":
    # 1,200 separate inserted lines at the start of a 150,000-line file: each edit
    # would move all the lines below it. No time limit: a slow runner would
    # give up with `frTimeout` before the limit this is about.
    reloadLimits.timeoutMs = 0
    defer: reloadLimits = defaultReloadLimits()
    var old, disk: seq[string]
    for i in 0 ..< 150_000: old.add "line " & $i
    for i in 0 ..< 150_000:
      disk.add old[i]
      if i < 1_200: disk.add "inserted " & $i
    let p = planReload(old, disk.join("\n"), lf)
    check p.kind == rkFallback and p.reason == frTooCostly
    check p.hunks.len == 0 and p.newLines.len == 0
    # the work counts the lines below each hunk that adds or removes lines
    check applyWork([hunk(10, 0, 10, 1), hunk(20, 2, 21, 1), hunk(30, 1, 30, 1)], 100) ==
          90 + 80 + 1
    var l = defaultReloadLimits()
    l.maxApplyWork = 1_000
    check plan("a\nb\nc\nd\n", "x\na\nb\nc\nd\n", lf, l).kind == rkDiff
    l.maxApplyWork = 4
    check plan("a\nb\nc\nd\n", "x\na\nb\nc\nd\n", lf, l).reason == frTooCostly
    # in the editor: the file is loaded as a whole, quickly, with the history gone
    var text = old.join("\n") & "\n"
    var newText = disk.join("\n") & "\n"
    let (ed, path) = withHistory(text)
    ed.bookmarks.set(3, 70_000)
    # the shared Windows runners are several times slower than a desktop
    const budget = when defined(windows): 10.0 else: 3.0
    let t0 = cpuTime()
    check reload(path, newText) == 1
    let took = cpuTime() - t0
    check ed.lastReload == (rkFallback, frTooCostly)
    check ed.code.text == newText and not ed.modified
    check not ed.code.model.canUndo
    check ed.orphanFree
    check took < budget                                   # 1,200 edits took ~3 s (release)
    # a few hunks in a long file are still a diff
    var few = old
    for i in 0 ..< 20: few.insert("inserted " & $i, 1_000 * i + i)
    let (ed2, path2) = withHistory(text)
    let t1 = cpuTime()
    check reload(path2, few.join("\n") & "\n") == 1
    check ed2.lastReload == (rkDiff, frNone)
    check cpuTime() - t1 < budget
    check ed2.code.undo() and ed2.code.model.toText == "#" & text

  test "a file with too many lines or bytes":
    reloadLimits.maxLines = 5
    defer: reloadLimits = defaultReloadLimits()
    fallbackTest("1\n2\n3\n", "1\n2\n3\n4\n5\n6\n7\n", frTooManyLines, "1\n2\n3\n4\n5\n6\n7\n")
    reloadLimits = defaultReloadLimits()
    reloadLimits.maxBytes = 12
    fallbackTest("1\n2\n3\n", "1\n2\n3\n" & "x".repeat(40) & "\n", frTooLarge,
                 "1\n2\n3\n" & "x".repeat(40) & "\n")

  test "a diff that runs out of steps":
    reloadLimits.maxBudget = 3
    defer: reloadLimits = defaultReloadLimits()
    var old, disk: string
    for i in 0 ..< 30:
      old.add "line " & $i & "\n"
      disk.add "other " & $i & "\n"
    fallbackTest(old, disk, frBudget, disk)

  test "a diff that takes too long":
    var ticks = 0'i64
    reloadLimits.timeoutMs = 5
    reloadLimits.clock = proc(): int64 =
      ticks += 50
      ticks
    defer: reloadLimits = defaultReloadLimits()
    fallbackTest("a\nb\nc\n", "x\ny\nz\n", frTimeout, "x\ny\nz\n")

  test "a stop request is a timeout too":
    reloadLimits.shouldStop = proc(): bool = true
    defer: reloadLimits = defaultReloadLimits()
    fallbackTest("a\nb\nc\n", "x\ny\nz\n", frTimeout, "x\ny\nz\n")

  test "after a fallback the next reload is a diff again":
    let (ed, path) = withHistory("a\nb\n")
    check reload(path, "a\r\nb\r\nc\r\n") == 1
    check ed.lastReload == (rkFallback, frLineEndingChanged)
    check reload(path, "a\r\nB\r\nc\r\n") == 1
    check ed.lastReload.kind == rkDiff
    check ed.code.undo()
    check ed.code.text == "a\nb\nc\n"
    check ed.modified

suite "coordinated multi-file history":
  var first, second, firstPath, secondPath: string
  var mainEd: UnitEditor

  proc span(col: int): TextEditSpan =
    TextEditSpan(line: 0, col: col, endLine: 0, endCol: col + 5, newText: "item")

  proc setup(peer = false): ChangeBatch =
    ## `echo token` in an open unit and in a closed one (an open one with `peer`), renamed together.
    inc counter
    first = "cb" & $counter & "a"
    second = "cb" & $counter & "b"
    firstPath = dir / (first & ".nim")
    secondPath = dir / (second & ".nim")
    writeFile(firstPath, "echo token\nlet y = 1\n")
    writeFile(secondPath, "echo token\n")
    for p in [firstPath, secondPath]:
      doAssert ide.addToProject(p)
    let tab = ide.editorOf(second)
    if tab != nil and not peer: doAssert ide.closeEditor(tab, promptSave = false)
    if peer: ide.openUnit(second).showCode()
    mainEd = ide.openUnit(first)
    mainEd.showCode()
    ide.changeHistory.setLen 0
    let plans = @[FileRenamePlan(file: firstPath, edits: @[span(5)]),
                  FileRenamePlan(file: secondPath, edits: @[span(5)])]
    doAssert ide.applyRenamePlans(plans, "token", "item") == (2, 2)
    doAssert ide.changeHistory.len == 1
    result = ide.changeHistory[0]

  test "reload after a saved batch: undo takes the reload, then the whole batch":
    let batch = setup()
    check mainEd.code.text == "echo item\nlet y = 1\n"
    check ide.trySave(mainEd)
    check not mainEd.modified
    check reload(firstPath, "# new\necho item\nlet y = 1\n") == 1
    check mainEd.lastReload.kind == rkDiff
    check ide.changeHistory.len == 1 and not batch.detached and not batch.undone
    ide.stepHistory(mainEd, redo = false)            # the reload only
    check mainEd.code.text == "echo item\nlet y = 1\n"
    check readFile(secondPath) == "echo item\n"
    check not batch.undone
    ide.stepHistory(mainEd, redo = false)            # now the batch, in both files
    check batch.undone and not batch.detached
    check mainEd.code.text == "echo token\nlet y = 1\n"
    check readFile(secondPath) == "echo token\n"
    ide.stepHistory(mainEd, redo = true)             # the batch again
    check not batch.undone
    check mainEd.code.text == "echo item\nlet y = 1\n"
    check readFile(secondPath) == "echo item\n"
    ide.stepHistory(mainEd, redo = true)             # and the reload
    check mainEd.code.text == "# new\necho item\nlet y = 1\n"
    check not mainEd.modified
    check ide.changeHistory.len == 1 and not batch.detached
    check errors.len == 0

  test "an undone batch loses its redo to the reload and detaches":
    let batch = setup()
    ide.stepHistory(mainEd, redo = false)
    check batch.undone and mainEd.code.text == "echo token\nlet y = 1\n"
    check not mainEd.modified                        # back at the saved text
    check reload(firstPath, "echo token\nlet y = 2\n") == 1
    check mainEd.lastReload.kind == rkDiff
    check batch.detached
    for t in batch.targets:
      check t.before.len == 0 and t.after.len == 0 and t.edits.len == 0
    check ide.changeHistory.len == 0
    check not mainEd.code.model.canRedo
    check readFile(secondPath) == "echo token\n"     # the closed file was restored by the undo
    # the reload itself is an ordinary step
    ide.stepHistory(mainEd, redo = false)
    check mainEd.code.text == "echo token\nlet y = 1\n" and mainEd.modified

  test "a peer editor cannot redo half of a batch whose redo the reload dropped":
    let batch = setup(peer = true)
    let peer = ide.editorOf(second)
    check peer != nil and peer.code.text == "echo item\n"   # both buffers hold the rename, unsaved
    check readFile(secondPath) == "echo token\n"
    ide.stepHistory(mainEd, redo = false)
    check batch.undone and peer.code.text == "echo token\n"
    check reload(firstPath, "echo token\nlet y = 3\n") == 1
    check batch.detached
    check ide.changeHistory.len == 1                 # kept for the peer, as a guard
    let errs = errors.len
    ide.stepHistory(peer, redo = true)
    check errors.len == errs + 1 and "lost its history" in errors[^1]
    check peer.code.text == "echo token\n"
    check ide.closeEditor(peer, promptSave = false)
    check ide.changeHistory.len == 0

  test "a fallback reload clears the history and detaches the batch":
    let batch = setup()
    check ide.trySave(mainEd)
    check reload(firstPath, "echo item\r\nlet y = 1\r\n") == 1
    check mainEd.lastReload == (rkFallback, frLineEndingChanged)
    let errs = errors.len
    check batch.detached
    check ide.changeHistory.len == 0
    check not mainEd.code.model.canUndo
    ide.stepHistory(mainEd, redo = false)            # nothing to undo
    check mainEd.code.text == "echo item\nlet y = 1\n"
    check readFile(secondPath) == "echo item\n"
    check errors.len == errs

  test "the explicit reload detaches the batch as before":
    let batch = setup()
    check mainEd.reloadFromDisk()
    check batch.detached and ide.changeHistory.len == 0

suite "bookmarks through multi-hunk reloads, undo and redo":
  test "random edits: survivors move exactly, undo restores all, redo repeats":
    let (ed, path) = addUnit("x\n")
    var r = initRand(parseInt(getEnv("RELOAD_FUZZ_SEED", "424242")))
    let rounds = parseInt(getEnv("RELOAD_FUZZ_ROUNDS", "250"))
    var diffs = 0
    for round in 0 ..< rounds:
      let n = r.rand(4 .. 45)
      var old: seq[string]
      for i in 0 ..< n:
        # a few repeated lines make some alignments ambiguous
        old.add (if r.rand(0 .. 9) == 0: "dup" else: "line " & $round & "." & $i)
      var oldText = old.join("\n") & "\n"
      external(path, oldText)
      check ed.reloadFromDisk()                      # start state, no history
      for s in 0 ..< BookmarkSlots: ed.bookmarks.clear s
      var slotLine: array[BookmarkSlots, int]
      var used: seq[int]
      for s in 0 ..< BookmarkSlots:
        slotLine[s] = -1
        if r.rand(0 .. 3) != 0:
          let l = r.rand(0 .. n)                    # the last (empty) line too
          if l notin used:
            used.add l
            slotLine[s] = l
            ed.bookmarks.set(s, l)
      let start = ed.marks
      check ed.orphanFree
      # the file changes in a few places
      var b = old
      for k in 0 ..< r.rand(1 .. 5):
        case r.rand(0 .. 3)
        of 0:
          if b.len > 1: b.delete r.rand(0 .. b.high)
        of 1:
          for j in 0 ..< r.rand(1 .. 3): b.insert("ins " & $round & "." & $k & "." & $j, r.rand(0 .. b.len))
        of 2:
          if b.len > 0: b[r.rand(0 .. b.high)] = "changed " & $round & "." & $k
        else:
          if b.len > 3:
            let at = r.rand(0 .. b.len - 3)
            b.delete(at .. at + r.rand(1 .. 2))
      let newText = b.join("\n") & "\n"
      let p = planReload(oldText.ls, newText, lf)
      let ver = ed.code.model.version
      check reload(path, newText) == 1
      check ed.code.text == newText
      check not ed.modified
      check ed.orphanFree
      if p.kind == rkNoChange:
        check ed.marks == start
        check ed.code.model.version == ver
        continue
      inc diffs
      check p.kind == rkDiff
      check ed.lastReload.kind == rkDiff
      for s in 0 ..< BookmarkSlots:
        if slotLine[s] >= 0 and survives(p.hunks, slotLine[s]):
          check ed.bookmarks.lineOf(s) == p.mapLine(slotLine[s])
      let after = ed.marks
      checkpoint "round " & $round & " old=" & oldText.escape & " new=" & newText.escape &
                 " hunks=" & $p.hunks & " start=" & $start & " after=" & $after
      check ed.code.undo()
      check ed.code.text == oldText
      check ed.modified
      check ed.marks == start
      check ed.orphanFree
      check ed.code.redo()
      check ed.code.text == newText
      check not ed.modified
      check ed.marks == after
      check ed.orphanFree
    check diffs > rounds * 3 div 5

  test "two reloads that make the same edit are two steps, not an undo and a redo":
    let (ed, path) = addUnit("a\nx\nx\nc\n")
    ed.bookmarks.set(1, 1)                           # both x lines
    ed.bookmarks.set(2, 2)
    let start = ed.marks
    check reload(path, "a\nx\nc\n") == 1             # one x goes ...
    let one = ed.marks
    check (one[1] == -1) != (one[2] == -1)           # one slot dropped, the other on the x left
    check ed.orphanFree
    check reload(path, "a\nc\n") == 1                # ... then the other: the same edit again
    check ed.bookmarks.lineOf(1) == -1 and ed.bookmarks.lineOf(2) == -1
    check not ed.code.hasMarker(1, MarkerKind.mkBookmark)   # nothing left on c
    check ed.orphanFree
    check ed.code.undo()
    check ed.code.text == "a\nx\nc\n" and ed.marks == one and ed.orphanFree
    check ed.code.undo()
    check ed.code.text == "a\nx\nx\nc\n" and ed.marks == start and ed.orphanFree
    check ed.code.redo()
    check ed.marks == one and ed.orphanFree
    check ed.code.redo()
    check ed.bookmarks.lineOf(1) == -1 and ed.bookmarks.lineOf(2) == -1 and ed.orphanFree

  test "a slot cleared or set by hand is not brought back by undo":
    let (ed, path) = addUnit("a\nb\nc\n")
    ed.bookmarks.set(1, 1)                           # on b
    ed.code.insertAt((1, 0), "\n")                   # b goes down
    check ed.bookmarks.lineOf(1) == 2
    ed.bookmarks.clear 1
    ed.bookmarks.set(2, 2)                           # another slot on b
    check ed.code.undo()
    check ed.code.text == "a\nb\nc\n"
    check ed.bookmarks.lineOf(1) == -1               # stays cleared
    check ed.bookmarks.lineOf(2) == 1                # follows b
    check ed.orphanFree
    check ed.code.redo()
    check ed.bookmarks.lineOf(1) == -1 and ed.bookmarks.lineOf(2) == 2
    check ed.orphanFree
    # a slot a reload dropped, set elsewhere before the undo, stays where it was set
    check ide.trySave(ed)
    ed.bookmarks.set(3, 3)                           # on c
    check reload(path, "a\n\nb\n") == 1              # c goes
    check ed.bookmarks.lineOf(3) == -1
    ed.bookmarks.set(3, 0)
    check ed.code.undo()
    check ed.code.text == "a\n\nb\nc\n"
    check ed.bookmarks.lineOf(3) == 0
    check not ed.code.hasMarker(3, MarkerKind.mkBookmark)   # no marker left behind on c
    check ed.orphanFree

  test "a slot set by hand on moved lines follows them through undo and redo of the move":
    let (ed, _) = addUnit("l0\nl1\nl2\nl3\nl4\n")
    proc on(slot: int): string =
      let l = ed.bookmarks.lineOf(slot)
      if l < 0: "-" else: ed.code.lineAt(l)
    ed.code.caretPos = (2, 0)
    ed.code.moveLineUp()                             # Alt+Up: l2 above l1
    check ed.code.text == "l0\nl2\nl1\nl3\nl4\n"
    ed.bookmarks.set(6, 1)                           # set after the move, on l2
    ed.bookmarks.set(7, 2)                           # on l1
    check ed.code.undo()
    check ed.code.text == "l0\nl1\nl2\nl3\nl4\n"
    check on(6) == "l2" and on(7) == "l1"
    check ed.code.redo()
    check on(6) == "l2" and on(7) == "l1"
    check ed.orphanFree
    ed.code.select((1, 0), (2, 1))                   # l2 and l1 go below l3
    ed.code.moveLineDown()
    check ed.code.text == "l0\nl3\nl2\nl1\nl4\n"
    ed.bookmarks.set(8, 3)                           # on l1
    ed.bookmarks.set(9, 1)                           # on l3
    check ed.code.undo()
    check ed.code.text == "l0\nl2\nl1\nl3\nl4\n"
    check on(6) == "l2" and on(7) == "l1" and on(8) == "l1" and on(9) == "l3"
    check ed.code.undo()
    check on(6) == "l2" and on(7) == "l1" and on(8) == "l1" and on(9) == "l3"
    check ed.code.redo() and ed.code.redo()
    check ed.code.text == "l0\nl3\nl2\nl1\nl4\n"
    check on(6) == "l2" and on(7) == "l1" and on(8) == "l1" and on(9) == "l3"
    check ed.orphanFree

  test "a move of identical lines is no edit and leaves no move pending":
    # Alt+Up/Down over two equal lines changes nothing; the move it announced must not
    # be taken for the next edit (an external replace of the first line)
    for up in [true, false]:
      let (ed, path) = addUnit("same\nsame\nlast\n")
      ed.bookmarks.set(1, 0)
      ed.bookmarks.set(2, 1)
      if up:
        ed.code.caretPos = (1, 0)
        ed.code.moveLineUp()
      else:
        ed.code.caretPos = (0, 0)
        ed.code.moveLineDown()
      check ed.code.text == "same\nsame\nlast\n"
      check not ed.modified
      check reload(path, "changed\nsame\nlast\n") == 1
      check ed.code.text == "changed\nsame\nlast\n"
      check ed.bookmarks.lineOf(1) == 0 and ed.bookmarks.lineOf(2) == 1
      check ed.code.undo()
      check ed.bookmarks.lineOf(1) == 0 and ed.bookmarks.lineOf(2) == 1
      check ed.code.redo()
      check ed.bookmarks.lineOf(1) == 0 and ed.bookmarks.lineOf(2) == 1
      check ed.orphanFree

  test "a slot taken in another editor is not brought back by an undo here":
    # slots are one for the whole IDE: an undo must never give a slot to a second editor
    let (a, _) = addUnit("a\nb\nc\n")
    let (b, _) = addUnit("x\ny\n")
    check ide.openUnit(a.unitName) == a
    ide.activeControl = a.code
    a.code.caretPos = (1, 0)
    check ide.toggleBookmark(4)                      # on b
    check a.code.model.replace((1, 0), (2, 0), "")   # b deleted: the slot is free here
    check a.bookmarks.lineOf(4) == -1
    check ide.openUnit(b.unitName) == b
    ide.activeControl = b.code
    b.code.caretPos = (1, 0)
    check ide.toggleBookmark(4)                      # taken by the other editor
    check a.code.undo()
    check a.code.text == "a\nb\nc\n"
    check a.bookmarks.lineOf(4) == -1                # still only in the other editor
    check b.bookmarks.lineOf(4) == 1
    check a.orphanFree and not a.code.hasMarker(1, MarkerKind.mkBookmark)
    check a.code.redo() and a.code.undo()
    check a.bookmarks.lineOf(4) == -1 and b.bookmarks.lineOf(4) == 1

  test "a dropped slot comes back however many edits came after the reload":
    let (ed, path) = addUnit("a\nb\nc\nd\n")
    ed.bookmarks.set(4, 2)                           # on c
    ed.bookmarks.set(5, 0)                           # on a: every edit below moves it
    check reload(path, "a\nb\nd\n") == 1
    check ed.bookmarks.lineOf(4) == -1
    for i in 0 ..< 100: ed.code.insertAt((0, 0), "\n")
    check ed.bookmarks.lineOf(5) == 100
    for i in 0 ..< 100: check ed.code.undo()
    check ed.code.text == "a\nb\nd\n" and ed.bookmarks.lineOf(5) == 0
    check ed.code.undo()
    check ed.code.text == "a\nb\nc\nd\n"
    check ed.bookmarks.lineOf(4) == 2 and ed.bookmarks.lineOf(5) == 0
    check ed.orphanFree

suite "recovery and local history stay independent":
  test "a clean reload leaves no recovery copy; undoing it leaves the unsaved text":
    let (ed, path) = withHistory("a\nb\n")
    ide.recoveryFlush()
    check listRecovery(ide.projectRecoveryDir, all = true).filterIt(it.unit == ed.unitName).len == 0
    check reload(path, "#a\nb\nc\n") == 1
    ide.recoveryFlush()
    check listRecovery(ide.projectRecoveryDir, all = true).filterIt(it.unit == ed.unitName).len == 0
    check ed.code.undo()
    ide.recoveryFlush()
    let copies = listRecovery(ide.projectRecoveryDir, all = true).filterIt(it.unit == ed.unitName)
    check copies.len == 1
    var text = ""
    check readPayload(ide.projectRecoveryDir, copies[0].code, text) == ""
    check text == "#a\nb\n"
    # saving it writes the old text over the newer disk text: the usual conflict path is the
    # editor's, not the reload's; the disk still has the reloaded text until then
    check readFile(path) == "#a\nb\nc\n"
    check ed.code.redo()
    check not ed.modified

# ------------------------------------------------------- language server sync

# A tiny language server over stdio that keeps what it is told: the text of each document,
# built from the notifications alone, and how many of them it got. A definition request
# at line 90 makes it write its state down (the test's barrier: the server has handled
# every notification sent before).
const mockSrc = """
import std/[json, os, strutils, tables]
import ide/lspproto

let statePrefix = paramStr(1)

proc readMsg(): string =
  var len = -1
  while true:
    var line: string
    if not stdin.readLine(line): quit 0
    if line.len == 0: break
    if line.toLowerAscii.startsWith("content-length:"): len = parseInt(line[15 .. ^1].strip)
  if len < 0: quit 2
  result = newString(len)
  if len > 0 and stdin.readBuffer(addr result[0], len) != len: quit 0

proc send(n: JsonNode) =
  stdout.write encodeMessage($n)
  stdout.flushFile

proc offset(doc: string, line, ch: int): int =
  var l = 0
  var i = 0
  while l < line and i < doc.len:
    if doc[i] == '\n': inc l
    inc i
  var stop = i
  while stop < doc.len and doc[stop] notin {'\r', '\n'}: inc stop
  i + utf16ColToUtf8(doc[i ..< stop], ch)

var docs = initTable[string, string]()
var opens, changes, ranged, whole = 0
while true:
  let n = parseJson(readMsg())
  let meth = n{"method"}.getStr
  let id = n{"id"}
  let p = n{"params"}
  case meth
  of "initialize":
    send %*{"jsonrpc": "2.0", "id": id, "result": {"capabilities": {"definitionProvider": true,
            "textDocumentSync": {"openClose": true, "change": 2}}}}
  of "textDocument/didOpen":
    let td = p["textDocument"]
    docs[td["uri"].getStr] = td["text"].getStr
    inc opens
  of "textDocument/didChange":
    let uri = p["textDocument"]["uri"].getStr
    var cur = docs.getOrDefault(uri)
    inc changes
    for ch in p["contentChanges"]:
      if ch.hasKey("range"):
        inc ranged
        let r = ch["range"]
        let a = offset(cur, r["start"]["line"].getInt, r["start"]["character"].getInt)
        let b = offset(cur, r["end"]["line"].getInt, r["end"]["character"].getInt)
        cur = cur[0 ..< a] & ch["text"].getStr & cur[b .. ^1]
      else:
        inc whole
        cur = ch["text"].getStr
    docs[uri] = cur
  of "textDocument/definition":
    writeFile(statePrefix & ".doc", docs.getOrDefault(p["textDocument"]["uri"].getStr))
    writeFile(statePrefix & ".stats", $(%*{"opens": opens, "changes": changes,
                                           "ranged": ranged, "whole": whole}))
    send %*{"jsonrpc": "2.0", "id": id, "result": newJNull()}
  of "shutdown": send %*{"jsonrpc": "2.0", "id": id, "result": newJNull()}
  of "exit": quit 0
  else: discard
"""

proc pumpUntil(cond: proc(): bool, seconds = 60.0): bool =
  let t0 = epochTime()
  while not cond():
    if epochTime() - t0 > seconds: return false
    Application.processMessages(20)
    lspTick()
  true

suite "the language server follows a reload":
  test "a multi-hunk reload, its undo and its redo reach the server as notifications":
    # The text the server holds is built from what the IDE sent it (the notifications
    # of the editor's own sync path), never from what the editor computes here.
    let mockExe = root / addFileExt("mocklsp", ExeExt)
    block buildMock:
      let src = root / "mocklsp.nim"
      writeFile(src, mockSrc)
      let srcDir = currentSourcePath().parentDir.parentDir / "src"
      let (output, code) = execCmdEx(quoteShellCommand([getCurrentCompilerExe(), "c",
        "--hints:off", "--warnings:off", "--path:" & srcDir, "--nimcache:" & root / "mockcache",
        "-o:" & mockExe, src]))
      if code != 0: echo output
      require code == 0
    let state = root / "mockstate"
    check startLsp(LspConfig(exe: mockExe, args: @[state], rootDir: dir,
                             mainFile: dir / "main.nim", configGraceMs: 50))
    defer: stopLsp()
    require pumpUntil(() => lspReady())
    check lspSyncKind() == lskIncremental
    proc held(ed: UnitEditor): tuple[doc: string, stats: JsonNode] =
      ## What the server holds of the editor's unit, after it has handled everything sent.
      var done = false
      require lspRequestDefinition(lspFileOf(ed), 90, 0, proc(ls: seq[LspLocation]) = done = true)
      require pumpUntil(() => done)
      (readFile(state & ".doc"), parseJson(readFile(state & ".stats")))
    for crlf in [false, true]:
      let eol = if crlf: "\r\n" else: "\n"
      let before = ["proc a() =", "  echo \"😀 café\"", "  let x = 1", "", "proc b() = discard",
                    "proc c() = discard", "# tail"].join(eol) & eol
      let after = ["# new header", "proc a() =", "  echo \"😁 café\"", "  let x = 1", "",
                   "proc c() = discard", "# 🚀 tail", "# more"].join(eol) & eol
      let (ed, path) = addUnit("")
      ed.code.text = before                          # a text with the line ending of the file
      writeFile(path, before)
      check not ed.modified
      ide.lspOpenEditor(ed)
      let opened = ed.held
      check opened.doc == ed.code.text and opened.stats["opens"].getInt >= 1
      var changes = opened.stats["changes"].getInt
      var ranged = opened.stats["ranged"].getInt
      proc step(what: string): bool =
        ## The editor's own sync sends the change; true when the server's text is the editor's
        ## and it got exactly one more change notification, a ranged one.
        ide.lspSyncEditorNow(ed)
        let h = ed.held
        inc changes
        inc ranged
        result = h.doc == ed.code.text and h.stats["changes"].getInt == changes and
                 h.stats["ranged"].getInt == ranged and h.stats["whole"].getInt == 0
        if not result: echo "  not as the editor holds it after ", what, ": ", h.stats
      check reload(path, after) == 1
      check ed.lastReload.kind == rkDiff
      check ed.code.model.toText == after
      check step("the reload")
      check ed.code.undo()
      check ed.code.model.toText == before
      check step("its undo")
      check ed.code.redo()
      check ed.code.model.toText == after
      check step("its redo")
      ide.lspCloseEditor(ed)
