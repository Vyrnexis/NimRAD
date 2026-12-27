## The form designer commands behind Edit > Align..., Size... and Tab Order...:
## each is a dialog hook of `IdeForm` (`askAlign`, `askSize`, `askOrder`) and a
## proc that does the work on the designer, so tests drive both.
##
## Size and Tab Order use the designer's `sizeSelection` and `setTabOrder`:
## each is one undo step.

import std/[sequtils, tables]
import nimvcl
import ./[ideform, uniteditor, anchoreditor, designerpreviewview]

proc freeControls(d: FormDesigner): seq[Control] =
  ## The selected controls that can be resized: not tiles, not aligned ones.
  d.selection.filterIt(not (it of NonVisualTile) and it.parent != nil and it.align == alNone)

proc applyAlign*(d: FormDesigner, o: AlignOptions) =
  case o.horizontal
  of haNoChange: discard
  of haLeftSides: d.alignSelection(aeLefts)
  of haCenters: d.alignSelection(aeHCenters)
  of haRightSides: d.alignSelection(aeRights)
  of haSpaceEqually: d.spaceEvenly(true)
  of haCenterInWindow: d.centerInParent(true, false)
  case o.vertical
  of vaNoChange: discard
  of vaTops: d.alignSelection(aeTops)
  of vaCenters: d.alignSelection(aeVCenters)
  of vaBottoms: d.alignSelection(aeBottoms)
  of vaSpaceEqually: d.spaceEvenly(false)
  of vaCenterInWindow: d.centerInParent(false, true)

proc applySize*(d: FormDesigner, o: SizeOptions) =
  ## The free controls of the selection get the smallest or largest extent, or
  ## the exact size, as one undo step (`sizeSelection`).
  let before = d.selection
  let free = d.freeControls
  if free.len == 0: return
  proc extent(width, grow: bool): float32 =
    result = if width: free[0].width else: free[0].height
    for c in free:
      let v = if width: c.width else: c.height
      if (grow and v > result) or (not grow and v < result): result = v
  proc pick(mode: SizeMode, exact: int, width: bool): float32 =
    case mode
    of smNoChange: -1'f32
    of smShrinkToSmallest: (if free.len < 2: -1'f32 else: extent(width, false))
    of smGrowToLargest: (if free.len < 2: -1'f32 else: extent(width, true))
    of smExact: exact.float32
  let w = pick(o.widthMode, o.width, true)
  let h = pick(o.heightMode, o.height, false)
  if w < 0 and h < 0: return
  d.select(free)
  d.sizeSelection(w, h)
  d.select(before)

proc hasDesignSelection*(ide: IdeForm): bool =
  let ed = ide.activeEditor
  ed != nil and ed.isForm and ed.designerVisible and ed.designer.selection.len > 0

proc alignDialog*(ide: IdeForm): bool {.discardable.} =
  ## Edit > Align...: asks, then aligns the selection. False when cancelled.
  if not ide.hasDesignSelection or ide.askAlign == nil: return false
  var o = AlignOptions()
  if not ide.askAlign(o): return false
  ide.activeEditor.designer.applyAlign(o)
  true

proc sizeDialog*(ide: IdeForm): bool {.discardable.} =
  ## Edit > Size...: asks, then resizes the selection. False when cancelled.
  if not ide.hasDesignSelection or ide.askSize == nil: return false
  let ed = ide.activeEditor
  var o = SizeOptions()
  let c = ed.designer.primary
  if c != nil and not (c of NonVisualTile):
    o.width = c.width.int
    o.height = c.height.int
  if not ide.askSize(o): return false
  ed.designer.applySize(o)
  true

proc tabOrderDialog*(ide: IdeForm): bool {.discardable.} =
  ## Edit > Tab Order...: the controls of the selected control's parent in tab
  ## order; the new order is applied through the editor. False when cancelled
  ## or when there is nothing to order.
  if not ide.hasDesignSelection or ide.askOrder == nil: return false
  let ed = ide.activeEditor
  let comps = ed.tabControls
  if comps.len < 2:
    ide.say "Fewer than two controls to put in order here"
    return false
  let order = ide.askOrder("Tab Order", comps.mapIt(it.name))
  if order.len != comps.len: return false
  ed.designer.setTabOrder(order.mapIt(comps[it]).filterIt(it of Control).mapIt(Control(it)))
  true

proc toggleTabOrderBadges*(ide: IdeForm) =
  ## Edit > Show Tab Order: numbers on the form, and clicks set the order.
  let ed = ide.activeEditor
  if ed == nil or not ed.designerVisible or ed.isDataModule: return
  ed.designer.tabOrderMode = not ed.designer.tabOrderMode

proc setLockControls*(ide: IdeForm, on: bool) =
  ## Edit > Lock Controls: one switch for every form designer, remembered.
  ide.settings.lockControls = on
  for ed in ide.editors: ed.controlsLocked = on
  ide.saveSettings()
  ide.say(if on: "Controls are locked" else: "Controls are unlocked")

proc anchorEditorDialog*(ide: IdeForm): bool {.discardable.} =
  ## Edit > Anchor Editor...: configures Lazarus-style side-to-side anchoring
  ## for the single selected control. False when cancelled or nothing selected.
  if not ide.hasDesignSelection or ide.settings.lockControls: return false
  let ed = ide.activeEditor
  if ed.isDataModule or ed.designer.selection.len != 1: return false
  let c = ed.designer.primary
  if c == nil or c == Control(ed.designedForm) or c of NonVisualTile: return false
  var spec = readAnchorSpec(c)
  let ok = if ide.askAnchors != nil: ide.askAnchors(c, spec)
           else: showAnchorEditorDialog(ide, c, spec)
  if not ok: return false
  if not ed.designer.applyAnchorSpec(c, spec):
    ide.say "Cannot apply anchors: circular dependency detected."
    return false
  true

proc designerPreviewDialog*(ide: IdeForm) =
  let ed = ide.activeEditor
  if ed == nil or not ed.designerVisible: return
  let before = ed.changeKey
  var name: string
  try:
    let preview = ed.newPreviewForm()
    defer: Control(preview).free()
    name = showDesignerPreview(preview)
  except CatchableError as ex:
    ide.fail("Cannot preview this form. " & ex.msg)
    return
  if name.len == 0 or ide.activeEditor != ed or ed.changeKey != before: return
  let target = indexControls(ed.designedForm).getOrDefault(name)
  if target == nil: return
  ed.selectComponent(target)
  ed.revealPreviewPages(target)
  var parent = target.parent
  while parent != nil and parent != ed.designerView:
    parent.revealControl(target)
    parent = parent.parent
  # ScrollBox.revealControl ignores hidden descendants. Reveal their design
  # position too, without changing their Visible property.
  let view = ed.designerView
  let pos = view.scrollPos
  view.scrollIntoView(view.rectInAncestor(target).offset(pos.x, pos.y))
