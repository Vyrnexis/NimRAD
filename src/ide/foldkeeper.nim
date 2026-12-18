## The collapsed folds of a code editor through undo and redo of a reload
## (`UnitEditor.reloadCode` with `preserveUndo`).
##
## nimvcl's fold map follows an edit by the range of lines it changed: a
## collapsed header inside that range is forgotten, and an undo or redo of a
## reload that changed lines above and below a folded region is one range that
## covers it. The reload keeps the folds of the lines that survive by collapsing
## them again itself; this keeps what the reload step knew about its lines (the
## hunks of the diff, and of the import sync that joined the step), so that an
## undo or redo of that step puts the folds that were collapsed back, on the
## lines they move to.
##
## Which step an undo or a redo undid is told by the model's step ids
## (`undoTopId` / `redoTopId`), the way `bookmarks` does it. The folds are what
## the editor held just before the change (taken at its first splice), mapped
## through the step's hunks, and a fold whose line the step changed is dropped,
## like on the reload itself. No caret is left in a folded region.

import std/algorithm
import nimvcl
import ./reloaddiff

type
  Stage = object
    ## One edit of a step told in lines: the hunks that turn the lines before
    ## it into those after it.
    hunks: seq[LineHunk]
    oldCount, newCount: int

  StepStages = object
    id: int
    stages: seq[Stage]

  Change = object
    ## What the change just made was: the undo (`redone` false) or redo of the
    ## step `steps[step]`, with the collapsed headers just before it.
    active, redone: bool
    step: int
    before: seq[int]

  FoldKeeper* = ref object
    code: CodeEdit
    steps: seq[StepStages]               ## by ascending id
    prevUndo, maxSeen: int               ## the model's undo top at the last change, the
                                         ## highest step id seen
    pending: seq[int]                    ## the collapsed headers before the first splice of a change
    havePending, spliced: bool
    change: Change

const MaxStepRecords = 10_000            ## nimvcl's default undo depth

proc refold*(code: CodeEdit, lines, visible: openArray[int], replace = false) =
  ## Collapses the regions headed by `lines` (ascending; a line that heads none
  ## is skipped) and expands any that hides one of the lines `visible` (the
  ## carets), with one refresh of the editor: each refresh counts the visible
  ## rows again, a pass over every collapsed region (one per region was
  ## quadratic after Fold All). With `replace` the regions that are collapsed
  ## now are expanded first.
  let f = code.foldMap
  if f == nil or (lines.len == 0 and not replace): return
  let notify = f.onChanged
  f.onChanged = nil
  try:
    if replace: f.expandAll()
    for l in lines: discard f.collapse(l)
    var seen = @visible
    seen.sort()
    for s in f.collapsedLines:               # one walk over the regions, not one per caret
      let k = seen.lowerBound(s + 1)
      if k < seen.len and seen[k] <= f.foldEnd(s): f.expand(s)
  finally:
    f.onChanged = notify
  if notify != nil: notify()

func inverse(st: Stage): Stage =
  result = Stage(oldCount: st.newCount, newCount: st.oldCount)
  for h in st.hunks:
    result.hunks.add LineHunk(oldStart: h.newStart, oldCount: h.newCount,
                              newStart: h.oldStart, newCount: h.oldCount)

func through(lines: openArray[int], stages: openArray[Stage]): seq[int] =
  ## The headers that every stage keeps, where the stages take them.
  for l in lines:
    var at = l
    var kept = true
    for st in stages:
      if not survives(st.hunks, at):
        kept = false
        break
      at = mapLine(st.hunks, at, st.newCount)
    if kept: result.add at

proc find(k: FoldKeeper, id: int): int =
  for j in countdown(k.steps.high, 0):
    if k.steps[j].id == id: return j
    if k.steps[j].id < id: break
  -1

proc record*(k: FoldKeeper, id: int, hunks: seq[LineHunk], oldCount, newCount: int) =
  ## The undo step `id` changed the lines as `hunks` say (the first thing it
  ## did, or a later one: the stages are taken in order). The step is an undo
  ## or redo away from putting the folds back.
  if id == 0 or hunks.len == 0: return
  let st = Stage(hunks: hunks, oldCount: oldCount, newCount: newCount)
  let j = k.find(id)
  if j >= 0: k.steps[j].stages.add st
  else:
    k.steps.add StepStages(id: id, stages: @[st])
    if k.steps.len > 2 * MaxStepRecords:     # older steps are gone from the model
      k.steps = k.steps[k.steps.len - MaxStepRecords .. ^1]

proc apply(k: FoldKeeper) =
  ## After an undo or redo of a recorded step: the folds are the collapsed
  ## headers from before the change, taken through the step.
  if not k.change.active: return
  let c = k.change
  k.change = Change()
  if k.code.foldMap == nil or c.step notin 0 .. k.steps.high: return
  let stages = k.steps[c.step].stages
  var lines: seq[int]
  if c.redone: lines = c.before.through(stages)
  else:
    var back: seq[Stage]
    for i in countdown(stages.high, 0): back.add stages[i].inverse
    lines = c.before.through(back)
  var visible: seq[int]
  for s in k.code.model.selections: visible.add s.caret.line
  k.code.refold(lines, visible, replace = true)

proc newFoldKeeper*(code: CodeEdit): FoldKeeper =
  let k = FoldKeeper(code: code)
  let m = code.model
  k.prevUndo = m.undoTopId
  k.maxSeen = max(k.prevUndo, m.redoTopId)
  let inner = m.onSplice                 # the editor's own markers keep moving
  m.onSplice = proc(a, z: CodePos, repl: string) =
    k.spliced = true
    if not k.havePending and k.steps.len > 0:
      k.havePending = true
      k.pending = if code.foldMap != nil: code.foldMap.collapsedLines else: @[]
    if inner != nil: inner(a, z, repl)
  discard m.addChangeListener(proc(first, oldN, newN: int) =
    let u = m.undoTopId
    let r = m.redoTopId
    k.change = Change()
    if not k.spliced:                    # a load: no undo brings the folds back
      k.steps.setLen 0
    elif r != 0 and r == k.prevUndo and u != k.prevUndo:       # step `r` undone
      let j = k.find(r)
      if j >= 0 and k.havePending:
        k.change = Change(active: true, redone: false, step: j, before: k.pending)
    elif u != 0 and u != k.prevUndo and u <= k.maxSeen:        # step `u` redone
      let j = k.find(u)
      if j >= 0 and k.havePending:
        k.change = Change(active: true, redone: true, step: j, before: k.pending)
    k.spliced = false
    k.havePending = false
    k.pending = @[]
    k.prevUndo = u
    k.maxSeen = max(k.maxSeen, max(u, r)))
  let innerSel = m.onSelection           # told once the undo or redo is complete
  m.onSelection = proc() =
    if innerSel != nil: innerSel()
    k.apply()
  k
