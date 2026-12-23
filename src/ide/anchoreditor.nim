## Visual Anchor Editor (Lazarus-style AnchorSides) for the Form Designer.
## Pure logic (`readAnchorSpec`, `validAnchorTargets`, `applyAnchorSpec`) is
## separated from the modal dialog (`showAnchorEditorDialog`) so tests can
## drive both headlessly.

import nimvcl
import nimvcl/dsl/props

type
  AnchorSideEdit* = object
    enabled*: bool
    target*: Control
    side*: AnchorSideRef
    space*: float32

  AnchorEditSpec* = array[Anchor, AnchorSideEdit]

proc readAnchorSpec*(c: Control): AnchorEditSpec =
  ## Snapshots `c`'s current `anchors` and `AnchorSides`.
  result = default(AnchorEditSpec)
  if c == nil: return
  for k in Anchor:
    let s = c.anchorSide(k)
    result[k] = AnchorSideEdit(
      enabled: k in c.anchors,
      target: s.control,
      side: s.side,
      space: s.space)

proc defaultAnchorSpec*(): AnchorEditSpec =
  ## Standard VCL default: `{akLeft, akTop}` with no sibling targets.
  result = default(AnchorEditSpec)
  result[akLeft].enabled = true
  result[akTop].enabled = true

proc validAnchorTargets*(c: Control, kind: Anchor): seq[Control] =
  ## Controls that `c`'s `kind` edge may legally anchor to without creating a
  ## cycle: its parent container first, followed by non-tile siblings.
  result = @[]
  if c == nil or c.parent == nil: return
  result.add Control(c.parent)
  for sib in c.parent.children:
    if sib == c or sib of NonVisualTile: continue
    if not c.wouldCreateAnchorCycle(kind, sib):
      result.add sib

const
  AnchorControlProps: array[Anchor, string] = [
    akLeft: "anchorLeftControl",
    akTop: "anchorTopControl",
    akRight: "anchorRightControl",
    akBottom: "anchorBottomControl"
  ]
  AnchorSideProps: array[Anchor, string] = [
    akLeft: "anchorLeftSide",
    akTop: "anchorTopSide",
    akRight: "anchorRightSide",
    akBottom: "anchorBottomSide"
  ]
  AnchorSpaceProps: array[Anchor, string] = [
    akLeft: "anchorLeftSpace",
    akTop: "anchorTopSpace",
    akRight: "anchorRightSpace",
    akBottom: "anchorBottomSpace"
  ]

proc applyAnchorSpec*(d: FormDesigner, c: Control, spec: AnchorEditSpec): bool {.discardable.} =
  ## Applies `spec` to `c` through `d` as one undoable group and relayouts `c`'s
  ## parent. Returns `false` without mutating if any enabled side would create a
  ## dependency cycle.
  if d == nil or c == nil: return false
  for k in Anchor:
    if spec[k].enabled and spec[k].target != nil and
       c.wouldCreateAnchorCycle(k, spec[k].target):
      return false
  var anchorBits = 0'i64
  for k in Anchor:
    if spec[k].enabled: anchorBits = anchorBits or (1'i64 shl ord(k))
  d.beginGroup()
  defer: d.endGroup()
  d.setProp(Obj(c), "anchors", pvSet(anchorBits))
  for k in Anchor:
    let tgt = if spec[k].enabled: spec[k].target else: nil
    let sd = if spec[k].enabled: spec[k].side else: asrTop
    let sp = if spec[k].enabled: spec[k].space else: 0'f32
    d.setProp(Obj(c), AnchorControlProps[k], pvObject(Obj(tgt)))
    d.setProp(Obj(c), AnchorSideProps[k], pvEnum(ord(sd)))
    d.setProp(Obj(c), AnchorSpaceProps[k], pvFloat(sp))
  if c.parent != nil:
    c.parent.layout()
  d.refresh()
  true

proc showAnchorEditorDialog*(owner: Form, c: Control, spec: var AnchorEditSpec): bool =
  ## Modal Anchor Editor dialog for `c`. Updates `spec` and returns `true` on OK.
  if c == nil: return false
  let dlg = newForm(owner, 520, 390)
  dlg.caption = "Anchor Editor - " & (if c.name.len > 0: c.name else: "Control")
  dlg.borderStyle = bsSingle
  dlg.position = poScreenCenter
  dlg.padding = spacing(12)

  var checks: array[Anchor, CheckBox] = [nil, nil, nil, nil]
  var targetCombos: array[Anchor, ComboBox] = [nil, nil, nil, nil]
  var sideCombos: array[Anchor, ComboBox] = [nil, nil, nil, nil]
  var spaceEdits: array[Anchor, SpinEdit] = [nil, nil, nil, nil]
  var targetLists: array[Anchor, seq[Control]] = [@[], @[], @[], @[]]

  let titles: array[Anchor, string] = [
    akLeft: "Left Anchor", akTop: "Top Anchor",
    akRight: "Right Anchor", akBottom: "Bottom Anchor"
  ]
  let sideLabels = ["Top / Left", "Bottom / Right", "Center"]
  let sideRefs = [asrTop, asrBottom, asrCenter]

  proc syncUi(cur: AnchorEditSpec) =
    for k in Anchor:
      checks[k].checked = cur[k].enabled
      var ti = 0
      if cur[k].target != nil:
        for i, ctrl in targetLists[k]:
          if ctrl == cur[k].target:
            ti = i + 1
            break
      targetCombos[k].itemIndex = ti
      var si = 0
      for i, r in sideRefs:
        if r == cur[k].side:
          si = i
          break
      sideCombos[k].itemIndex = si
      spaceEdits[k].value = int(cur[k].space)
      targetCombos[k].enabled = cur[k].enabled
      sideCombos[k].enabled = cur[k].enabled
      spaceEdits[k].enabled = cur[k].enabled

  for idx, k in [akLeft, akTop, akRight, akBottom]:
    let col = idx mod 2
    let row = idx div 2
    let gx = 12'f32 + float32(col) * 250'f32
    let gy = 12'f32 + float32(row) * 155'f32
    let gb = newGroupBox(dlg, titles[k], gx, gy, 240, 145)
    let cb = newCheckBox(gb, "Enabled", false, 10, 22, 100, 22)
    checks[k] = cb
    discard newLabel(gb, "Target:", 10, 50, 52, 22)
    let tc = newComboBox(gb, csDropDownList, 66, 48, 162, 24)
    targetLists[k] = validAnchorTargets(c, k)
    var tItems: seq[string] = @["(None)"]
    for ctrl in targetLists[k]:
      if ctrl == Control(c.parent): tItems.add "(Parent)"
      else: tItems.add(if ctrl.name.len > 0: ctrl.name else: "Control")
    tc.items = tItems
    targetCombos[k] = tc
    discard newLabel(gb, "Side:", 10, 82, 52, 22)
    let sc = newComboBox(gb, csDropDownList, 66, 80, 162, 24)
    sc.items = @sideLabels
    sideCombos[k] = sc
    discard newLabel(gb, "Space:", 10, 112, 52, 22)
    let sp = newSpinEdit(gb, 0, 66, 110, 80, 24)
    sp.minValue = -1000
    sp.maxValue = 1000
    spaceEdits[k] = sp
    let kindCapture = k
    cb.onChange = proc(s: Control) =
      let on = checks[kindCapture].checked
      targetCombos[kindCapture].enabled = on
      sideCombos[kindCapture].enabled = on
      spaceEdits[kindCapture].enabled = on

  syncUi(spec)

  let resetBtn = newButton(dlg, "Reset", 12, 336, 90, 28)
  resetBtn.onClick = proc(s: Control) =
    syncUi(defaultAnchorSpec())

  let okBtn = newButton(dlg, "OK", 320, 336, 90, 28)
  okBtn.isDefault = true
  okBtn.modalResult = mrOk

  let cancelBtn = newButton(dlg, "Cancel", 418, 336, 90, 28)
  cancelBtn.isCancel = true
  cancelBtn.modalResult = mrCancel

  result = dlg.showModal() == mrOk
  if result:
    for k in Anchor:
      let en = checks[k].checked
      let ti = targetCombos[k].itemIndex
      let tgt = if ti > 0 and ti - 1 < targetLists[k].len: targetLists[k][ti - 1] else: nil
      let si = sideCombos[k].itemIndex
      let sd = if si >= 0 and si < sideRefs.len: sideRefs[si] else: asrTop
      spec[k] = AnchorSideEdit(
        enabled: en,
        target: tgt,
        side: sd,
        space: float32(spaceEdits[k].value))
  dlg.free()
