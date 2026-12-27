## Visual Anchor Editor (Lazarus-style AnchorSides) for the Form Designer.
## Pure logic (`readAnchorSpec`, `validAnchorTargets`, `applyAnchorSpec`) is
## separated from the modal dialog (`showAnchorEditorDialog`) so tests can
## drive both headlessly.

import std/[math, strutils]
import nimvcl
import nimvcl/dsl/props

type
  AnchorSideEdit* = object
    enabled*: bool
    target*: Control
    side*: AnchorSideRef
    space*: float32

  AnchorEditSpec* = array[Anchor, AnchorSideEdit]

  AnchorEditorDialog* = ref object
    ## Live controls for the modal Anchor Editor dialog, exposed so tests can
    ## exercise individual rows headlessly without blocking on `showModal`.
    form*: Form
    control*: Control
    checks*: array[Anchor, CheckBox]
    targetCombos*: array[Anchor, ComboBox]
    sideCombos*: array[Anchor, ComboBox]
    spaceEdits*: array[Anchor, Edit]
    targetLists*: array[Anchor, seq[Control]]
    origSpace: array[Anchor, float32]
    origSpaceText: array[Anchor, string]
    resetBtn*: Button
    okBtn*: Button
    cancelBtn*: Button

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
    d.layoutAndRecord(c.parent)
  d.refresh()
  true

const
  AnchorSideRefs = [asrTop, asrBottom, asrCenter]

proc formatAnchorSpace(v: float32): string =
  if classify(v) in {fcNormal, fcSubnormal, fcZero, fcNegZero} and
     v == round(v) and abs(v) < 1e7'f32:
    if v == 0'f32: "0" else: $int64(v)
  else:
    $v

proc parseAnchorSpace(text: string, v: var float32): bool =
  ## Whether `text` is a distance; `v` is it then.
  result = false
  try:
    let n = float32(parseFloat(text.strip()))
    if classify(n) in {fcNormal, fcSubnormal, fcZero, fcNegZero}:
      v = n
      result = true
  except ValueError: discard

proc spaceOf(ui: AnchorEditorDialog, k: Anchor, v: var float32): bool =
  ## The distance typed for side `k`. Text nobody changed keeps all its digits.
  v = ui.origSpace[k]
  let text = ui.spaceEdits[k].text.strip()
  text == ui.origSpaceText[k] or text.parseAnchorSpace(v)

proc checkAnchorEditor*(ui: AnchorEditorDialog): bool =
  ## Marks the distances that are not numbers and goes to the first one.
  result = true
  for k in Anchor:
    var v = 0'f32
    let ok = not ui.checks[k].checked or ui.spaceOf(k, v)
    ui.spaceEdits[k].errorText = if ok: "" else: "Type a number, such as 8 or 12.5."
    if not ok and result:
      result = false
      ui.spaceEdits[k].setFocus()

proc syncAnchorEditor*(ui: AnchorEditorDialog, cur: AnchorEditSpec) =
  for k in Anchor:
    ui.checks[k].checked = cur[k].enabled
    var ti = 0
    if cur[k].target != nil:
      for i, ctrl in ui.targetLists[k]:
        if ctrl == cur[k].target:
          ti = i + 1
          break
    ui.targetCombos[k].itemIndex = ti
    var si = 0
    for i, r in AnchorSideRefs:
      if r == cur[k].side:
        si = i
        break
    ui.sideCombos[k].itemIndex = si
    let txt = formatAnchorSpace(cur[k].space)
    ui.origSpace[k] = cur[k].space
    ui.origSpaceText[k] = txt
    ui.spaceEdits[k].text = txt
    ui.spaceEdits[k].errorText = ""
    ui.targetCombos[k].enabled = cur[k].enabled
    ui.sideCombos[k].enabled = cur[k].enabled
    ui.spaceEdits[k].enabled = cur[k].enabled

proc readAnchorEditor*(ui: AnchorEditorDialog): AnchorEditSpec =
  ## A distance that is not a number is the one before; see `checkAnchorEditor`.
  result = default(AnchorEditSpec)
  for k in Anchor:
    var space = 0'f32
    discard ui.spaceOf(k, space)
    let en = ui.checks[k].checked
    let ti = ui.targetCombos[k].itemIndex
    let tgt = if ti > 0 and ti - 1 < ui.targetLists[k].len: ui.targetLists[k][ti - 1] else: nil
    let si = ui.sideCombos[k].itemIndex
    let sd = if si >= 0 and si < AnchorSideRefs.len: AnchorSideRefs[si] else: asrTop
    result[k] = AnchorSideEdit(
      enabled: en,
      target: tgt,
      side: sd,
      space: space)

proc bindAnchorRowToggle(cb: CheckBox, tc, sc: ComboBox, sp: Control) =
  # Helper proc so each checkbox callback captures its own row controls.
  cb.onChange = proc(s: Control) =
    let on = cb.checked
    tc.enabled = on
    sc.enabled = on
    sp.enabled = on

proc newAnchorEditorDialog*(owner: Form, c: Control, spec: AnchorEditSpec): AnchorEditorDialog =
  ## Builds the Anchor Editor modal form without calling `showModal`.
  result = AnchorEditorDialog(control: c)
  let dlg = newForm(owner, 520, 390)
  dlg.caption = "Anchor Editor - " & (if c.name.len > 0: c.name else: "Control")
  dlg.borderStyle = bsSingle
  dlg.position = poScreenCenter
  dlg.padding = spacing(12)
  result.form = dlg

  let titles: array[Anchor, string] = [
    akLeft: "Left Anchor", akTop: "Top Anchor",
    akRight: "Right Anchor", akBottom: "Bottom Anchor"
  ]
  let sideLabels = ["Top / Left", "Bottom / Right", "Center"]

  for idx, k in [akLeft, akTop, akRight, akBottom]:
    let col = idx mod 2
    let row = idx div 2
    let gx = 12'f32 + float32(col) * 250'f32
    let gy = 12'f32 + float32(row) * 155'f32
    let gb = newGroupBox(dlg, titles[k], gx, gy, 240, 145)
    let cb = newCheckBox(gb, "Enabled", false, 10, 22, 100, 22)
    result.checks[k] = cb
    let tc = newComboBox(gb, csDropDownList, 66, 48, 162, 24)
    newLabel(gb, "Target:", 10, 50, 52, 22).focusControl = tc
    result.targetLists[k] = validAnchorTargets(c, k)
    var tItems: seq[string] = @["(None)"]
    for ctrl in result.targetLists[k]:
      if ctrl == Control(c.parent): tItems.add "(Parent)"
      else: tItems.add(if ctrl.name.len > 0: ctrl.name else: "Control")
    tc.items = tItems
    result.targetCombos[k] = tc
    let sc = newComboBox(gb, csDropDownList, 66, 80, 162, 24)
    newLabel(gb, "Side:", 10, 82, 52, 22).focusControl = sc
    sc.items = @sideLabels
    result.sideCombos[k] = sc
    let sp = newEdit(gb, "0", 66, 110, 80, 24)
    newLabel(gb, "Space:", 10, 112, 52, 22).focusControl = sp
    result.spaceEdits[k] = sp
    bindAnchorRowToggle(cb, tc, sc, sp)

  result.syncAnchorEditor(spec)

  let ui = result
  let resetBtn = newButton(dlg, "Reset", 12, 336, 90, 28)
  resetBtn.onClick = proc(s: Control) =
    ui.syncAnchorEditor(defaultAnchorSpec())
  result.resetBtn = resetBtn

  let okBtn = newButton(dlg, "OK", 320, 336, 90, 28)
  okBtn.isDefault = true
  okBtn.onClick = proc(s: Control) =
    if ui.checkAnchorEditor(): dlg.modalResult = mrOk
  result.okBtn = okBtn

  let cancelBtn = newButton(dlg, "Cancel", 418, 336, 90, 28)
  cancelBtn.isCancel = true
  cancelBtn.modalResult = mrCancel
  result.cancelBtn = cancelBtn

proc showAnchorEditorDialog*(owner: Form, c: Control, spec: var AnchorEditSpec): bool =
  ## Modal Anchor Editor dialog for `c`. Updates `spec` and returns `true` on OK.
  if c == nil: return false
  let ui = newAnchorEditorDialog(owner, c, spec)
  result = ui.form.showModal() == mrOk
  if result:
    spec = ui.readAnchorEditor()
  ui.form.free()
