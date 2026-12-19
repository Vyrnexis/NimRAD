## Alternate undo branches of one code editor. See "Branching undo design" in
## docs/dev/design-editor-workflows.md.
##
## A `CodeModel` drops its redo steps when an edit follows an Undo. This keeps
## the text those steps led to, as a branch, without any help from the model and
## without undoing or redoing anything in the editor:
##
## * The first Undo away from the newest state starts an *excursion*. The
##   splices of that Undo are recorded (`onSplice` runs before each one), and
##   applying their inverses to a copy of the lines gives the text before the
##   Undo (the *tip*). Which step an Undo or Redo was is told by the model's step
##   ids (`undoTopId` / `redoTopId`), the way `bookmarks` does it.
## * Redo back to the newest state ends the excursion. An edit that starts while
##   the excursion holds redo steps discards them: the tip becomes a branch.
## * A load (no splice) clears everything; the history is gone.
##
## Branches are bounded (`branchLimits`), live as long as the editor and are
## written nowhere. A branch that holds a step of a coordinated project edit is
## flagged (`coordinated`): the IDE tells the keeper about those steps with
## `noteCoordinated`, and refuses to restore such a branch (see `changebatch`).

import std/[times, strutils, sets]
import nimvcl

type
  BranchLimits* = object
    maxBranches*: int     ## kept per editor, the oldest go first
    maxBytes*: int        ## text kept per editor
    maxText*: int         ## a text over this is never kept
    maxOps*: int          ## splices of one change that are recorded
    maxMarks*: int        ## coordinated steps remembered per editor (more than the
                          ## history can hold: see `undoSteps`)
    undoSteps*: int       ## the undo steps the editors' models keep (nimvcl's default,
                          ## 10,000): a step older than that many newer ones is gone

  UndoBranch* = ref object
    serial*: int          ## 1, 2, ... in the order the branches were abandoned
    text*: string         ## the lines of the branch joined by "\n"
    lineCount*: int
    stamp*: Time          ## when the branch was abandoned
    base*: int            ## the step the editor was at when it branched off (0: none)
    saved*: bool          ## the branch was the saved text of the file
    coordinated*: bool    ## it holds a step of a project-wide edit
    ancestry*: seq[RootRef]
      ## the project-wide edits (as `noteCoordinated` was told) that were applied
      ## in the history the branch left

  Splice = object
    a, z: CodePos
    repl, removed: string

  Mark = tuple[id: int, diskOnly: bool, owner: RootRef]

  Excursion = object
    active: bool
    text: string
    tip: int              ## the undo step on top when it started
    saved: bool
    skip: bool            ## the tip was too large or complex to keep: no text, no branch

  BranchKeeper* = ref object
    code: CodeEdit
    list: seq[UndoBranch]          ## oldest first
    bytes: int
    nextSerial: int
    ex: Excursion
    ops: seq[Splice]
    opsBytes: int
    opsLost: bool
    spliced: bool
    prevUndo, maxSeen: int
    modified: bool
    marks: seq[Mark]
    lostMark: int                  ## the oldest step whose mark was dropped unproven (high(int): none)
    skipped: int

func defaultBranchLimits*(): BranchLimits =
  BranchLimits(maxBranches: 10, maxBytes: 8 * 1024 * 1024, maxText: 4 * 1024 * 1024,
               maxOps: 2000, maxMarks: 10_000, undoSteps: 10_000)

var branchLimits*: BranchLimits = defaultBranchLimits()
  ## The limits the editors use; tests lower them.

func count*(k: BranchKeeper): int = k.list.len
func skipped*(k: BranchKeeper): int =
  ## Excursions whose text was too large or too complex to keep.
  k.skipped

func branches*(k: BranchKeeper): seq[UndoBranch] =
  ## The kept branches, newest first.
  for i in countdown(k.list.high, 0): result.add k.list[i]

func inExcursion*(k: BranchKeeper): bool = k.ex.active
func heldBytes*(k: BranchKeeper): int =
  ## Bytes of splice text recorded for the change in flight (0 once it is lost).
  k.opsBytes

proc codeLines(m: CodeModel): seq[string] =
  result = newSeqOfCap[string](m.lineCount)
  for i in 0 ..< m.lineCount: result.add m.line(i)

proc join(lines: openArray[string]): string =
  var total = 0
  for l in lines: total += l.len + 1
  result = newStringOfCap(total)
  for i, l in lines:
    if i > 0: result.add '\n'
    result.add l

proc spliceLines(lines: var seq[string], a, z: CodePos, text: string): bool =
  ## Replaces [a, z) of `lines` by `text` ("\n" separated). False (nothing
  ## changed) when the positions do not fit.
  if a.line notin 0 ..< lines.len or z.line notin a.line ..< lines.len or
     a.col < 0 or a.col > lines[a.line].len or z.col < 0 or z.col > lines[z.line].len or
     (a.line == z.line and z.col < a.col):
    return false
  var parts: seq[string]
  var start = 0
  while true:
    let i = text.find('\n', start)
    if i < 0:
      parts.add text[start .. ^1]
      break
    parts.add text[start ..< i]
    start = i + 1
  let head = lines[a.line][0 ..< a.col]
  let tail = lines[z.line][z.col .. ^1]
  parts[0] = head & parts[0]
  parts[^1].add tail
  if a.line == z.line and parts.len == 1:
    lines[a.line] = move parts[0]
  else:
    lines[a.line .. z.line] = parts
  true

proc reset(k: BranchKeeper) =
  k.list.setLen 0
  k.bytes = 0
  k.ex = Excursion()
  k.marks.setLen 0
  k.lostMark = high(int)

proc prune(k: BranchKeeper) =
  while k.list.len > 0 and (k.list.len > branchLimits.maxBranches or
                            k.bytes > branchLimits.maxBytes):
    k.bytes -= k.list[0].text.len
    k.list.delete 0

proc isCoordinated(k: BranchKeeper, base, tip: int): bool =
  # A mark dropped while its step could still be in the history may belong to
  # this branch's: refuse the restore rather than risk a one-file reapply.
  if k.lostMark <= tip: return true
  for (id, diskOnly, _) in k.marks:
    if diskOnly:
      if id >= base and id < tip: return true
    elif id > base and id <= tip: return true

proc ancestryOf(k: BranchKeeper, base: int): seq[RootRef] =
  ## The edits whose steps lie in the history up to `base`.
  for (id, diskOnly, owner) in k.marks:
    if owner != nil and (if diskOnly: id < base else: id <= base) and owner notin result:
      result.add owner

proc retire(k: BranchKeeper, base, top: int) =
  ## The steps after `base` up to `top` left the history (an edit discarded
  ## them): their marks are of no later branch. Same ranges as `isCoordinated`.
  var kept: seq[Mark]
  for m in k.marks:
    let gone = if m.diskOnly: m.id >= base and m.id < top else: m.id > base and m.id <= top
    if not gone: kept.add m
  k.marks = kept

proc dropMarks(k: BranchKeeper) =
  ## Too many marks: the oldest go. A step is out of the editor's history once
  ## `undoSteps` newer steps are in it, so a mark is dropped only for that
  ## reason; when the marks kept cannot prove it, the branches that may hold
  ## the step refuse to restore (`lostMark`).
  let keep = max(branchLimits.maxMarks, 1)
  let cut = k.marks.len - keep
  var newest, oldest = k.marks[0].id
  for i in 0 ..< cut:
    newest = max(newest, k.marks[i].id)
    oldest = min(oldest, k.marks[i].id)
  var later = initHashSet[int]()
  for i in cut ..< k.marks.len:
    if not k.marks[i].diskOnly and k.marks[i].id > newest: later.incl k.marks[i].id
  if later.len < branchLimits.undoSteps: k.lostMark = min(k.lostMark, oldest)
  k.marks = k.marks[cut .. ^1]

proc spanLen(m: CodeModel, a, z: CodePos): int =
  ## The bytes of [a, z) of the model, "\n" included, without copying them. -1
  ## when the positions do not fit.
  if a.line notin 0 ..< m.lineCount or z.line notin a.line ..< m.lineCount or
     a.col < 0 or a.col > m.lineLen(a.line) or z.col < 0 or z.col > m.lineLen(z.line) or
     (a.line == z.line and z.col < a.col):
    return -1
  if a.line == z.line: return z.col - a.col
  result = m.lineLen(a.line) - a.col + 1 + z.col
  for i in a.line + 1 ..< z.line: result += m.lineLen(i) + 1

proc startExcursion(k: BranchKeeper, tip: int) =
  ## An Undo of the newest state just happened: what was there is the tip.
  let m = k.code.model
  var size = 0
  for i in 0 ..< m.lineCount: size += m.lineLen(i) + 1
  # The excursion is tracked even when its tip cannot be kept: a later Undo
  # must not mistake an intermediate state for the tip, and the edit that ends
  # it makes no branch.
  let skipped = Excursion(active: true, tip: tip, skip: true)
  if k.opsLost or size > branchLimits.maxText:
    inc k.skipped
    k.ex = skipped
    return
  var lines = m.codeLines
  for i in countdown(k.ops.high, 0):
    let o = k.ops[i]
    size += o.removed.len - o.repl.len     # the inverse may grow the text: stop at the limit
    if size > branchLimits.maxText or
       not lines.spliceLines(o.a, insertionEnd(o.a, o.repl), o.removed):
      inc k.skipped
      k.ex = skipped
      return
  let text = join(lines)
  if text.len > branchLimits.maxText:
    inc k.skipped
    k.ex = skipped
    return
  k.ex = Excursion(active: true, text: text, tip: tip, saved: not k.modified)

proc commit(k: BranchKeeper, base: int) =
  ## The redo steps of the excursion were discarded by an edit.
  let ex = move k.ex
  k.ex = Excursion()
  if ex.skip: return                        # the tip was not kept: nothing to make a branch of
  if join(k.code.model.codeLines) == ex.text: return   # the same text again: nothing was lost
  var i = 0
  while i < k.list.len:                     # one branch per text
    if k.list[i].text == ex.text:
      k.bytes -= k.list[i].text.len
      k.list.delete i
    else: inc i
  inc k.nextSerial
  var n = 1
  for c in ex.text:
    if c == '\n': inc n
  k.list.add UndoBranch(serial: k.nextSerial, text: ex.text, lineCount: n, stamp: getTime(),
                        base: base, saved: ex.saved,
                        coordinated: k.isCoordinated(base, ex.tip), ancestry: k.ancestryOf(base))
  k.bytes += ex.text.len
  k.prune()

proc changed(k: BranchKeeper) =
  let m = k.code.model
  let u = m.undoTopId
  let r = m.redoTopId
  if not k.spliced:                         # a load: no undo brings anything back
    k.reset()
  elif r != 0 and r == k.prevUndo and u != k.prevUndo:       # step `r` undone
    if not k.ex.active: k.startExcursion(k.prevUndo)
  elif u != 0 and u != k.prevUndo and u <= k.maxSeen:        # step `u` redone
    if r == 0: k.ex = Excursion()            # the newest state again
  elif u != 0 and u > k.maxSeen:                             # a new step
    if k.ex.active: k.commit(k.prevUndo)
    if k.prevUndo < k.maxSeen: k.retire(k.prevUndo, k.maxSeen)
  k.spliced = false
  k.ops.setLen 0
  k.opsBytes = 0
  k.opsLost = false
  k.prevUndo = u
  k.maxSeen = max(k.maxSeen, max(u, r))

proc newBranchKeeper*(code: CodeEdit): BranchKeeper =
  let k = BranchKeeper(code: code, modified: code.modified, lostMark: high(int))
  let m = code.model
  k.prevUndo = m.undoTopId
  k.maxSeen = max(k.prevUndo, m.redoTopId)
  let inner = m.onSplice                   # the editor's own markers keep moving
  m.onSplice = proc(a, z: CodePos, repl: string) =
    k.spliced = true
    if not k.ex.active and not k.opsLost:
      # Count this splice before copying anything of it.
      let n = m.spanLen(a, z)
      if k.ops.len >= branchLimits.maxOps or n < 0 or
         k.opsBytes + n + repl.len > branchLimits.maxText:
        k.opsLost = true
        k.ops.setLen 0
        k.opsBytes = 0
      else:
        let removed = m.textBetween(a, z)
        k.opsBytes += removed.len + repl.len
        k.ops.add Splice(a: a, z: z, repl: repl, removed: removed)
    if inner != nil: inner(a, z, repl)
  discard m.addChangeListener(proc(first, oldN, newN: int) = k.changed())
  k

proc noteModified*(k: BranchKeeper, modified: bool) =
  ## The editor's unsaved state changed (a save, or an edit). Tells the keeper
  ## whether the text an Undo leaves was the saved text.
  k.modified = modified

proc noteCoordinated*(k: BranchKeeper, stepId: int, diskOnly = false, owner: RootRef = nil) =
  ## The editor took part in a coordinated edit: its native step `stepId`, or,
  ## for an edit of closed files only (`diskOnly`), the step it follows. `owner`
  ## names the edit, for the `ancestry` of the branches that leave its history.
  k.marks.add (stepId, diskOnly, owner)
  if k.marks.len > 2 * max(branchLimits.maxMarks, 1): k.dropMarks()

proc retireOwner*(k: BranchKeeper, owner: RootRef) =
  ## The edit `owner` left the history for good (its step was discarded or
  ## forgotten): no later branch has it in its ancestry.
  var kept: seq[Mark]
  for m in k.marks:
    if m.owner != owner: kept.add m
  k.marks = kept

proc cancelExcursion*(k: BranchKeeper) =
  ## The redo steps were dropped without a change (a failed coordinated edit was
  ## rolled back): they are not a branch.
  k.ex = Excursion()

proc find*(k: BranchKeeper, serial: int): UndoBranch =
  for b in k.list:
    if b.serial == serial: return b

proc drop*(k: BranchKeeper, serial: int) =
  for i in 0 ..< k.list.len:
    if k.list[i].serial == serial:
      k.bytes -= k.list[i].text.len
      k.list.delete i
      return
