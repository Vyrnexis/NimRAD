## Numbered bookmarks (Delphi's Ctrl+Shift+0..9 and Ctrl+0..9) of one code
## editor. The editor shows a bookmark marker in the gutter; which slot
## (0 .. 9) owns the line is kept here, because nimvcl's markers have no number.
##
## The slots follow their lines. Before each edit of the text they move by the
## rule of nimvcl's `markersSplice` (an Enter or a multi-line insert at the
## start of a line pushes the line down, a deleted or joined line is dropped,
## Alt+Up/Down carries its lines); a change that is not an edit (a load) moves
## them like `markersChanged`.
##
## Undo and redo do not guess from the text. Every undo step of the model (by
## its id, `undoTopId` / `redoTopId`) has a record of where the slots were
## before it and after it; undoing the step puts the slots back where they
## were before it, redoing it where they were after it. Two edits that look the
## same (the same text removed at the same place) are two steps, never taken
## for an undo or redo of each other. Setting or clearing a slot by hand takes
## it out of every record: an undo or redo then moves it with its line only
## (lines moved by Alt+Up/Down move back and forth with the step, as they
## moved with the edit).
## Clearing a free slot does too (the IDE does that when another editor takes
## the slot), so an undo never gives a slot to a second editor.
## Records are kept as long as the model can still undo or redo their step.
##
## The slots are the truth for the bookmark markers: after every change the
## markers are made to match them (nimvcl's own marker stash may disagree), and
## a slot whose marker was removed from outside (a load clears all markers) is
## freed.

import nimvcl

const BookmarkSlots* = 10

type
  LinesMove = tuple[active: bool, first, last, nbFirst, nbLast: int, up: bool]

  Slots = array[BookmarkSlots, int]

  StepSlots = object
    ## Where the slots were before and after the undo step `id`; only the
    ## slots in `live` are restored by its undo and redo.
    id: int
    before, after: Slots
    live: set[0 .. BookmarkSlots - 1]
    move: LinesMove                      ## the step is this Alt+Up/Down alone

  Bookmarks* = ref object
    code: CodeEdit
    lines: Slots                         ## -1: the slot is free
    steps: seq[StepSlots]                ## by ascending id
    prevUndo, maxSeen: int               ## the model's undo top at the last change, the
                                         ## highest step id seen
    pending: Slots                       ## the slots before the first splice of a change
    havePending: bool
    spliced: bool                        ## the slots were moved by `splice`
    move: LinesMove                      ## an Alt+Up/Down about to happen
    changeMove: LinesMove                ## the change is that Alt+Up/Down

func shifted(l, first, oldN, newN: int): int =
  ## The rule of nimvcl's `markersChanged` (a change that is not an edit).
  if l >= first + oldN: l + newN - oldN
  elif l >= first + newN: first + max(newN, 1) - 1
  else: l

func movedLine(l: int, mv: LinesMove): int =
  ## Where Alt+Up/Down takes line `l`.
  let blk = mv.last - mv.first + 1
  let nb = mv.nbLast - mv.nbFirst + 1
  if l in mv.first .. mv.last: l + (if mv.up: -nb else: nb)
  elif l in mv.nbFirst .. mv.nbLast: l + (if mv.up: blk else: -blk)
  else: l

func reversed(mv: LinesMove): LinesMove =
  ## The Alt+Up/Down that takes the lines back where `mv` found them.
  let blk = mv.last - mv.first + 1
  let nb = mv.nbLast - mv.nbFirst + 1
  if mv.up: (true, mv.nbFirst + blk, mv.last, mv.nbFirst, mv.nbFirst + blk - 1, true)
  else: (true, mv.first, mv.first + nb - 1, mv.first + nb, mv.nbLast, false)

func splicedLine*(l: int, a, b: CodePos, repl: string): int =
  ## Where the text between `a` and `b` being replaced by `repl` takes line
  ## `l`, -1 when the line goes away: the rule of nimvcl's `markersSplice` and
  ## `spliceMarkerLine`.
  var k = 0
  for c in repl:
    if c == '\n': inc k
  let span = b.line - a.line
  if l < a.line: return l
  if l > b.line: return l + k - span
  let i = l - a.line
  let r =
    if span == 0:
      # Enter (or several lines) at the start of a line push the line down
      if k > 0 and a == b and a.col == 0 and repl.len > 0 and repl[^1] == '\n': k else: 0
    elif k == 0:
      if a.col == 0 and b.col == 0 and repl.len == 0:   # whole lines deleted
        (if i == span: 0 else: -1)
      else: (if i == 0: 0 else: -1)                     # joined into the first line
    elif i == span: (if k >= span: k else: -1)
    else: (if i <= k: i else: -1)
  if r < 0: -1 else: a.line + r

const MaxStepRecords = 10_000            ## nimvcl's default undo depth

proc swapsNothing(e: CodeEdit, first, last, nbFirst, nbLast: int, up: bool): bool =
  ## Alt+Up/Down puts the lines `first .. last` and `nbFirst .. nbLast` in each
  ## other's place: true when that leaves every line as it is (equal lines).
  let blk = last - first + 1
  let nb = nbLast - nbFirst + 1
  let lo = if up: nbFirst else: first
  for i in 0 ..< blk + nb:
    let src =
      if up: (if i < blk: first + i else: nbFirst + i - blk)
      else: (if i < nb: nbFirst + i else: first + i - nb)
    if e.lineAt(lo + i) != e.lineAt(src): return false
  true

proc splice(b: Bookmarks, a, z: CodePos, repl: string) =
  ## Before an edit of the text (an undo and a redo too): the slots move with
  ## their lines.
  b.spliced = true
  if not b.havePending:
    b.pending = b.lines
    b.havePending = true
  let mv = b.move
  b.move.active = false
  var k = 0
  for c in repl:
    if c == '\n': inc k
  # the whole range of the move's edit: from the start of its first line to the end of its last
  let isMove = mv.active and a.col == 0 and k == z.line - a.line and
               a.line == (if mv.up: mv.nbFirst else: mv.first) and
               z.line == (if mv.up: mv.last else: mv.nbLast) and
               z.col == b.code.lineAt(z.line).len
  if isMove: b.changeMove = mv
  for i in 0 ..< BookmarkSlots:
    let l = b.lines[i]
    if l < 0: continue
    b.lines[i] = if isMove and l in a.line .. z.line: movedLine(l, mv)
                 else: splicedLine(l, a, z, repl)

proc findStep(b: Bookmarks, id: int): int =
  for j in countdown(b.steps.high, 0):
    if b.steps[j].id == id: return j
    if b.steps[j].id < id: break
  -1

proc stepDone(b: Bookmarks) =
  ## After the change an edit, an undo or a redo made: which step it was is told
  ## by the model's step ids, and the slots are recorded (an edit) or restored
  ## (an undo or a redo).
  let m = b.code.model
  let u = m.undoTopId
  let r = m.redoTopId
  proc restore(st: StepSlots, to: Slots, mv: LinesMove) =
    # the slots of the record go back; one set by hand since moves with its
    # line, as the step moved the lines (the edit undo or redo makes replaces
    # them all, which moves no slot)
    for i in 0 ..< BookmarkSlots:
      if i in st.live: b.lines[i] = to[i]
      elif mv.active and b.pending[i] >= 0: b.lines[i] = movedLine(b.pending[i], mv)
  if r != 0 and r == b.prevUndo and u != b.prevUndo:          # step `r` undone
    let j = b.findStep(r)
    if j >= 0:
      let st = b.steps[j]
      restore(st, st.before, if st.move.active: st.move.reversed else: st.move)
  elif u != 0 and u != b.prevUndo and u <= b.maxSeen:         # step `u` redone
    let j = b.findStep(u)
    if j >= 0:
      let st = b.steps[j]
      restore(st, st.after, st.move)
  elif u != 0 and u > b.maxSeen:                              # a new step
    var keep = b.steps.len                                    # the redo branch is gone
    while keep > 0 and b.steps[keep - 1].id > b.prevUndo: dec keep
    b.steps.setLen keep
    b.steps.add StepSlots(id: u, before: b.pending, after: b.lines,
                          live: {0 .. BookmarkSlots - 1}, move: b.changeMove)
    if b.steps.len > 2 * MaxStepRecords:                      # older steps are gone from the model
      b.steps = b.steps[b.steps.len - MaxStepRecords .. ^1]
  elif u != 0:                                                # more edits in the same step
    let j = b.findStep(u)
    if j >= 0:
      b.steps[j].after = b.lines
      b.steps[j].move.active = false                          # not a move alone any more

proc syncMarkers(b: Bookmarks) =
  ## The bookmark markers are put where the slots are, and only there.
  var want: seq[int]
  for l in b.lines:
    if l >= 0 and l < b.code.lineCount and l notin want: want.add l
  for l in b.code.markerLines(MarkerKind.mkBookmark):
    if l notin want: b.code.removeMarker(l, MarkerKind.mkBookmark)
  for l in want: b.code.addMarker(l, MarkerKind.mkBookmark)

proc reconcile(b: Bookmarks) =
  ## A slot whose marker was removed from outside (a load clears the markers)
  ## is freed.
  let marks = b.code.markerLines(MarkerKind.mkBookmark)
  for i in 0 ..< BookmarkSlots:
    if b.lines[i] >= 0 and b.lines[i] notin marks: b.lines[i] = -1

proc forget(b: Bookmarks, slot: int) =
  ## The slot was set or cleared by hand: undo and redo no longer restore it.
  for st in b.steps.mitems: st.live.excl slot

proc newBookmarks*(code: CodeEdit): Bookmarks =
  let b = Bookmarks(code: code)
  for i in 0 ..< BookmarkSlots:
    b.lines[i] = -1
  let m = code.model
  b.prevUndo = m.undoTopId
  b.maxSeen = max(b.prevUndo, m.redoTopId)
  code.onLinesMove = proc(e: CodeEdit, first, last, nbFirst, nbLast: int, up: bool) =
    ## Alt+Up/Down: the slots go with their lines when the edit comes. Not when
    ## it does not come: swapping equal lines changes no text, so no edit follows
    ## and the move would stay pending for the next one.
    b.move = (not e.swapsNothing(first, last, nbFirst, nbLast, up), first, last, nbFirst,
              nbLast, up)
  let inner = code.model.onSplice        # the editor's own markers keep moving
  code.model.onSplice = proc(a, z: CodePos, repl: string) =
    b.splice(a, z, repl)
    if inner != nil: inner(a, z, repl)
  discard code.model.addChangeListener(proc(first, oldN, newN: int) =
    if b.spliced:
      b.spliced = false
      b.stepDone()
    else:                                # a load: no undo brings the slots back
      b.steps.setLen 0
      for i in 0 ..< BookmarkSlots:
        if b.lines[i] >= 0: b.lines[i] = shifted(b.lines[i], first, oldN, newN)
    b.havePending = false
    b.changeMove.active = false
    b.prevUndo = m.undoTopId
    b.maxSeen = max(b.maxSeen, max(b.prevUndo, m.redoTopId))
    b.syncMarkers())
  b

proc lineOf*(b: Bookmarks, slot: int): int =
  ## The line (0 based) of the bookmark, -1 when the slot is free.
  if slot notin 0 ..< BookmarkSlots: return -1
  b.reconcile()
  b.lines[slot]

proc shared(b: Bookmarks, line, skip: int): bool =
  for i in 0 ..< BookmarkSlots:
    if i != skip and b.lines[i] == line: return true

proc clear*(b: Bookmarks, slot: int) =
  ## Frees the slot and removes its marker (when no other slot is on that line).
  ## A free slot is forgotten too: a slot is one for the whole IDE, and the
  ## IDE clears it here when another editor takes it, so an undo here must not
  ## bring it back (two editors would hold it).
  if slot notin 0 ..< BookmarkSlots: return
  b.forget slot
  let l = b.lineOf(slot)
  if l < 0: return
  b.lines[slot] = -1
  if not b.shared(l, slot): b.code.removeMarker(l, MarkerKind.mkBookmark)

proc set*(b: Bookmarks, slot, line: int) =
  ## Puts the bookmark `slot` on `line` (0 based), moving it from where it was.
  if slot notin 0 ..< BookmarkSlots or line notin 0 ..< b.code.lineCount: return
  b.clear slot
  b.lines[slot] = line
  b.forget slot
  b.code.addMarker(line, MarkerKind.mkBookmark)

proc toggle*(b: Bookmarks, slot, line: int): bool =
  ## Like Delphi: the bookmark on its own line is removed, otherwise it is put
  ## on `line`. True when it is set afterwards.
  if b.lineOf(slot) == line:
    b.clear slot
    false
  else:
    b.set(slot, line)
    b.lineOf(slot) == line
