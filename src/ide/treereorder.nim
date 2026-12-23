## Sibling reordering & drop-indicator state model for the Object TreeView and
## Form Designer (`Alt+Up` / `Alt+Down`).

import std/options
import nimvcl

type
  DropPlacement* = enum
    dpBefore, dpAfter

  ReorderPlan* = object
    sourceIndex*, targetIndex*, siblingCount*: int
    placement*: DropPlacement
    statusText*: string

func describeSiblingMove*(name: string, plan: ReorderPlan): string =
  ## Status-bar announcement for a completed sibling reorder.
  let label = if name.len > 0: name else: "Control"
  let dir = if plan.placement == dpBefore: "up" else: "down"
  "Moved " & label & " " & dir & " (position " & $(plan.targetIndex + 1) &
    " of " & $plan.siblingCount & ")"

func planSiblingMove*(index, count, delta: int): Option[ReorderPlan] =
  ## Plans moving the item at 0-based `index` among `count` siblings by `delta`
  ## (`< 0` = earlier / up, `> 0` = later / down). Returns `none` when there
  ## are fewer than two siblings, `index` is out of range, `delta == 0`, or the
  ## item is already at the boundary in that direction.
  if count <= 1 or index < 0 or index >= count or delta == 0:
    return none(ReorderPlan)
  let target = clamp(index + delta, 0, count - 1)
  if target == index:
    return none(ReorderPlan)
  let placement = if target < index: dpBefore else: dpAfter
  var plan = ReorderPlan(
    sourceIndex: index,
    targetIndex: target,
    siblingCount: count,
    placement: placement,
  )
  plan.statusText = describeSiblingMove("", plan)
  some(plan)

func isInternalChild(parent: Container, c: Control): bool =
  ## Embedded scrollbars owned by a `ScrollingControl` are not user siblings.
  parent of ScrollingControl and
    (c == Control(ScrollingControl(parent).hScrollBar) or
     c == Control(ScrollingControl(parent).vScrollBar))

proc reorderControlSibling*(c: Control, delta: int): Option[ReorderPlan] =
  ## Reorders `c` among its parent's movable child controls by `delta` and
  ## returns the applied plan (with `statusText` populated). Cleanly skips
  ## `nil`, root/form controls, detached controls, non-visual tiles, children
  ## inside linked frames, and internal scrollbars.
  if c == nil or c of Form or c of NonVisualTile:
    return none(ReorderPlan)
  let p = c.parent
  if p == nil or isInternalChild(p, c) or enclosingLinkedFrame(Control(p)) != nil:
    return none(ReorderPlan)
  var rawIndices: seq[int]
  var siblingIdx = -1
  for i, ch in p.children:
    if isInternalChild(p, ch): continue
    if ch == c: siblingIdx = rawIndices.len
    rawIndices.add i
  if siblingIdx < 0:
    return none(ReorderPlan)
  let planOpt = planSiblingMove(siblingIdx, rawIndices.len, delta)
  if planOpt.isNone:
    return none(ReorderPlan)
  var plan = planOpt.get()
  p.insertControl(c, rawIndices[plan.targetIndex])
  plan.statusText = describeSiblingMove(c.name, plan)
  some(plan)
