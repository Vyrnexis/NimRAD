## Numbered bookmarks (Delphi's Ctrl+Shift+0..9 and Ctrl+0..9) of one code
## editor. The editor shows a bookmark marker in the gutter; which slot
## (0 .. 9) owns the line is kept here, because nimvcl's markers have no number.
##
## nimvcl's markers are the truth: they follow their line when lines are
## inserted or removed, are dropped with a deleted line, are carried by
## Alt+Up/Down and come back with an undo. The slots follow them. Before each
## edit of the text the slots move by the same rule as the markers (nimvcl's
## `markersSplice`: an Enter or a multi-line insert at the start of a line
## pushes the line down, a deleted or joined line is dropped); a change that is
## not an edit (a load) moves them like `markersChanged`. `reconcile` then
## compares them with `markerLines`: a slot whose marker is not where the slot
## is takes the unclaimed marker on a neighbouring line, else it is dropped.
## An edit that dropped or moved slots remembers, in `stash`, which slot was on
## which line of the replaced range (before and after), keyed like nimvcl's
## marker stash by where and what the edit replaced. The undo of that edit puts
## every slot back on its own line (a marker is shared by the slots on its
## line), and the redo moves them again; nothing is guessed from line numbers.
## A slot never stays on a line without a marker.

import nimvcl

const BookmarkSlots* = 10

type
  LinesMove = tuple[active: bool, first, last, nbFirst, nbLast: int, up: bool]

  SlotLine = tuple[slot, line: int]    ## `line` relative to the first line of the range

  SlotStash = object
    ## The slots an edit moved or dropped: [pos, ..) held `removed` before the
    ## edit and `inserted` after it.
    pos: CodePos
    removed, inserted: string
    before, after: seq[SlotLine]

  Bookmarks* = ref object
    code: CodeEdit
    lines: array[BookmarkSlots, int]     ## -1: the slot is free
    stash: seq[SlotStash]                ## for undo / redo, oldest first
    spliced: bool                        ## the slots were moved by `splice`
    move: LinesMove                      ## an Alt+Up/Down about to happen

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

const MaxSlotStash = 64                  ## like nimvcl's marker stash

proc restoreFromStash(b: Bookmarks, a, z: CodePos, repl: string): bool =
  ## An undo or redo of an edit that dropped or moved slots: they go back to
  ## the lines they had (undo) or to where the edit put them (redo).
  if b.stash.len == 0: return false
  var now = ""
  var haveNow = false
  for j in countdown(b.stash.high, 0):
    let st = b.stash[j]
    if st.pos != a: continue
    if not haveNow:
      now = b.code.model.textBetween(a, z)
      haveNow = true
    let set = if st.inserted == now and st.removed == repl: st.before
              elif st.removed == now and st.inserted == repl: st.after
              else: continue
    var k = 0
    for c in repl:
      if c == '\n': inc k
    let delta = k - (z.line - a.line)
    for i in 0 ..< BookmarkSlots:
      let l = b.lines[i]
      if l > z.line: b.lines[i] = l + delta
      elif l >= a.line: b.lines[i] = -1
    for (slot, line) in set: b.lines[slot] = a.line + line
    return true

proc splice(b: Bookmarks, a, z: CodePos, repl: string) =
  ## Before an edit of the text: the slots move with their lines.
  b.spliced = true
  let mv = b.move
  b.move.active = false
  if b.restoreFromStash(a, z, repl): return
  var k = 0
  for c in repl:
    if c == '\n': inc k
  let isMove = mv.active and a.col == 0 and k == z.line - a.line and
               a.line == (if mv.up: mv.nbFirst else: mv.first)
  var before, after: seq[SlotLine]
  for i in 0 ..< BookmarkSlots:
    let l = b.lines[i]
    if l < 0: continue
    let inside = l in a.line .. z.line
    if isMove and inside:
      b.lines[i] = movedLine(l, mv)
    else:
      b.lines[i] = splicedLine(l, a, z, repl)
    if inside:
      before.add (i, l - a.line)
      if b.lines[i] >= 0: after.add (i, b.lines[i] - a.line)
  if before.len > 0 and before != after:
    b.stash.add SlotStash(pos: a, removed: b.code.model.textBetween(a, z), inserted: repl,
                          before: before, after: after)
    if b.stash.len > MaxSlotStash: b.stash.delete 0

proc reconcile(b: Bookmarks) =
  let marks = b.code.markerLines(MarkerKind.mkBookmark)
  var claimed: seq[int]
  for i in 0 ..< BookmarkSlots:
    if b.lines[i] >= 0 and b.lines[i] in marks: claimed.add b.lines[i]
  for i in 0 ..< BookmarkSlots:
    let l = b.lines[i]
    if l < 0 or l in marks: continue
    b.lines[i] = -1
    for d in [1, -1]:                    # the line was moved up or down
      if l + d in marks and l + d notin claimed:
        b.lines[i] = l + d
        claimed.add l + d
        break

proc newBookmarks*(code: CodeEdit): Bookmarks =
  let b = Bookmarks(code: code)
  for i in 0 ..< BookmarkSlots:
    b.lines[i] = -1
  code.onLinesMove = proc(e: CodeEdit, first, last, nbFirst, nbLast: int, up: bool) =
    ## Alt+Up/Down: the slots go with their lines when the edit comes.
    b.move = (true, first, last, nbFirst, nbLast, up)
  let inner = code.model.onSplice        # the editor's own markers keep moving
  code.model.onSplice = proc(a, z: CodePos, repl: string) =
    b.splice(a, z, repl)
    if inner != nil: inner(a, z, repl)
  discard code.model.addChangeListener(proc(first, oldN, newN: int) =
    if b.spliced:
      b.spliced = false
    else:                                # a load: no undo brings markers back
      b.stash.setLen 0
      for i in 0 ..< BookmarkSlots:
        if b.lines[i] >= 0: b.lines[i] = shifted(b.lines[i], first, oldN, newN)
    b.reconcile())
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
  let l = b.lineOf(slot)
  if l < 0: return
  b.lines[slot] = -1
  if not b.shared(l, slot): b.code.removeMarker(l, MarkerKind.mkBookmark)

proc set*(b: Bookmarks, slot, line: int) =
  ## Puts the bookmark `slot` on `line` (0 based), moving it from where it was.
  if slot notin 0 ..< BookmarkSlots or line notin 0 ..< b.code.lineCount: return
  b.clear slot
  b.lines[slot] = line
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
