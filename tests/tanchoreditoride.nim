## End-to-end IDE tests for the Visual Anchor Editor (Milestone 4E):
## enabling/disabling `aAnchorEditor`, applying sibling & parent AnchorSides,
## filtering cycle-creating targets, undo/redo as one group, NIF persistence,
## and full project compile + --smoke verification.
import std/[unittest, os, strutils]
import headless
import nimvcl
import ide/[project, builder, actions, uniteditor, anchoreditor, designcmds, ideform, ideeditors, projectcommands, mainform]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

let root = expandFilename(getTempDir()) / ("nimrad-anchoreditor-" & $getCurrentProcessId())
removeDir root
createDir root

proc smoke(p: Project): tuple[output: string, exitCode: int] =
  headlessCmd(quoteShell(p.exePath) & " --smoke")

proc build(p: Project): CompileResult =
  result = p.compileProjectSync()
  if not result.ok: echo result.lines.join("\n")

Application.init()

suite "Visual Anchor Editor in IDE":
  test "edit sibling and parent anchors, filter cycles, undo/redo, save, and build":
    let ide = newIdeForm(settingsFile = root / "settings.json")
    let app = root / "anchorapp"
    check ide.newApplication(app, "anchorapp")
    let ed = ide.activeEditor
    check ed != nil and ed.hasDesigner

    # Add a Label and an Edit onto Form1
    let lbl = newLabel()
    lbl.name = "NameLabel"
    lbl.caption = "Name:"
    lbl.setBounds(16, 20, 60, 24)
    check ed.designer.insertNew(ed.designedForm, lbl, "Label")

    let edit = newEdit()
    edit.name = "NameEdit"
    edit.setBounds(90, 20, 120, 24)
    check ed.designer.insertNew(ed.designedForm, edit, "Edit")
    let beforeBounds = edit.boundsRect

    # Form root selected -> aAnchorEditor disabled
    ed.designer.select(Control(ed.designedForm))
    ide.refreshActions()
    check not ide.acts[aAnchorEditor].enabled

    # Single control selected -> aAnchorEditor enabled
    ed.designer.select(edit)
    ide.refreshActions()
    check ide.acts[aAnchorEditor].enabled

    # Drive anchorEditorDialog via askAnchors hook
    ide.askAnchors = proc(c: Control, spec: var AnchorEditSpec): bool =
      check c == edit
      spec[akLeft] = AnchorSideEdit(enabled: true, target: lbl, side: asrBottom, space: 8)
      spec[akTop] = AnchorSideEdit(enabled: true, target: lbl, side: asrCenter, space: 0)
      spec[akRight] = AnchorSideEdit(enabled: true, target: Control(ed.designedForm), side: asrBottom, space: 16)
      spec[akBottom] = AnchorSideEdit(enabled: false)
      true

    check ide.anchorEditorDialog()
    let afterBounds = edit.boundsRect
    check edit.anchors == {akLeft, akTop, akRight}
    check edit.anchorLeftControl == lbl
    check edit.anchorLeftSide == asrBottom
    check edit.anchorLeftSpace == 8'f32
    check edit.anchorRightControl == Control(ed.designedForm)
    check edit.left == 84'f32
    check afterBounds.w == ed.designedForm.width - 16'f32 - 84'f32

    # Cycle detection excludes NameEdit as a horizontal anchor target for NameLabel
    let lblTargets = validAnchorTargets(lbl, akLeft)
    check edit notin lblTargets
    check Control(ed.designedForm) in lblTargets

    # Atomic undo restores previous anchors AND bounds (R19)
    check ed.undo()
    check edit.anchorLeftControl == nil
    check edit.anchors == DefaultAnchors
    check edit.boundsRect == beforeBounds

    # Redo restores sibling & parent anchors AND bounds (R19)
    check ed.redo()
    check edit.anchorLeftControl == lbl
    check edit.anchorRightControl == Control(ed.designedForm)
    check edit.boundsRect == afterBounds

    # Save and verify NIF persistence + compile + --smoke
    ide.saveEditor(ed)
    let nif = readFile(ide.project.nfmPathOf(ide.project.units[0]))
    check "(anchorLeftControl NameLabel)" in nif
    check "(anchorLeftSide asrBottom)" in nif
    check "(anchorLeftSpace 8" in nif
    check ide.project.build().ok
    check ide.project.smoke().exitCode == 0

    discard ide.closeProject()
    ide.free()

  test "R3 & R10: real dialog checkboxes toggle their own row and spacing preserves 2.5 and 1200":
    let host = newForm(nil, 400, 300)
    defer: host.free()
    let lbl = newLabel(host, "L", 10, 10, 50, 20)
    lbl.name = "Lbl"
    let btn = newButton(host, "B", 80, 10, 80, 24)
    btn.name = "Btn"

    var spec = defaultAnchorSpec()
    spec[akLeft] = AnchorSideEdit(enabled: true, target: lbl, side: asrBottom, space: 2.5'f32)
    spec[akTop] = AnchorSideEdit(enabled: true, target: Control(host), side: asrTop, space: 1200'f32)
    spec[akRight] = AnchorSideEdit(enabled: false, target: nil, side: asrTop, space: 0'f32)
    spec[akBottom] = AnchorSideEdit(enabled: false, target: nil, side: asrTop, space: 0'f32)

    let ui = newAnchorEditorDialog(host, btn, spec)
    defer: ui.form.free()

    # Initial enable states match spec
    check ui.targetCombos[akLeft].enabled and ui.sideCombos[akLeft].enabled and ui.spaceEdits[akLeft].enabled
    check ui.targetCombos[akTop].enabled and ui.sideCombos[akTop].enabled and ui.spaceEdits[akTop].enabled
    check not ui.targetCombos[akRight].enabled and not ui.sideCombos[akRight].enabled and not ui.spaceEdits[akRight].enabled
    check not ui.targetCombos[akBottom].enabled and not ui.sideCombos[akBottom].enabled and not ui.spaceEdits[akBottom].enabled

    # R3: toggle each actual checkbox independently and verify only its own row changes
    ui.checks[akRight].checked = true
    check ui.targetCombos[akRight].enabled and ui.sideCombos[akRight].enabled and ui.spaceEdits[akRight].enabled
    check not ui.targetCombos[akBottom].enabled and not ui.sideCombos[akBottom].enabled and not ui.spaceEdits[akBottom].enabled

    ui.checks[akLeft].checked = false
    check not ui.targetCombos[akLeft].enabled and not ui.spaceEdits[akLeft].enabled
    check ui.targetCombos[akTop].enabled and ui.targetCombos[akRight].enabled
    check not ui.targetCombos[akBottom].enabled

    ui.checks[akBottom].checked = true
    check ui.targetCombos[akBottom].enabled and ui.spaceEdits[akBottom].enabled
    ui.checks[akTop].checked = false
    check not ui.targetCombos[akTop].enabled and not ui.spaceEdits[akTop].enabled
    check ui.targetCombos[akBottom].enabled

    # Restore left/top enabled without touching their spacing text, edit right side
    ui.checks[akLeft].checked = true
    ui.checks[akTop].checked = true
    ui.checks[akBottom].checked = false
    ui.spaceEdits[akRight].text = "12.5"

    let outSpec = ui.readAnchorEditor()
    check outSpec[akLeft].space == 2.5'f32
    check outSpec[akTop].space == 1200'f32
    check outSpec[akRight].enabled
    check outSpec[akRight].space == 12.5'f32
    check not outSpec[akBottom].enabled
    ui.spaceEdits[akLeft].text = "1e100"
    check ui.readAnchorEditor()[akLeft].space == 2.5'f32

    # a distance that is not a number keeps the window open and says so
    ui.okBtn.click()
    check ui.form.modalResult == mrNone and ui.spaceEdits[akLeft].errorText.len > 0
    check ui.spaceEdits[akTop].errorText == ""
    for text in ["", "12,5", "wide", "nan"]:
      ui.spaceEdits[akLeft].text = text
      check not ui.checkAnchorEditor()
    ui.checks[akLeft].checked = false              # a side that is off does not count
    check ui.checkAnchorEditor() and ui.spaceEdits[akLeft].errorText == ""
    ui.checks[akLeft].checked = true
    ui.spaceEdits[akLeft].text = " 8 "
    ui.okBtn.click()
    check ui.form.modalResult == mrOk and ui.readAnchorEditor()[akLeft].space == 8'f32

removeSmokeProjects(root)
