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
    check edit.anchors == {akLeft, akTop, akRight}
    check edit.anchorLeftControl == lbl
    check edit.anchorLeftSide == asrBottom
    check edit.anchorLeftSpace == 8'f32
    check edit.anchorRightControl == Control(ed.designedForm)
    check edit.left == 84'f32

    # Cycle detection excludes NameEdit as a horizontal anchor target for NameLabel
    let lblTargets = validAnchorTargets(lbl, akLeft)
    check edit notin lblTargets
    check Control(ed.designedForm) in lblTargets

    # Atomic undo restores previous anchors
    check ed.undo()
    check edit.anchorLeftControl == nil
    check edit.anchors == DefaultAnchors

    # Redo restores sibling & parent anchors
    check ed.redo()
    check edit.anchorLeftControl == lbl
    check edit.anchorRightControl == Control(ed.designedForm)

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

removeSmokeProjects(root)
