## End-to-end IDE tests for live-linked reusable Frames (Milestone 4C):
## creating & designing Frame units, Designer Quick Preview on Frames,
## inserting live-linked Frame instances, automatic host unit imports,
## per-instance property overrides & reverting, blocking local children/child
## deletion while allowing instance deletion, live-reloading host forms when a
## Frame unit is saved, Open Source Frame navigation, renaming a Frame unit,
## and full compile + --smoke verification.
import std/[unittest, os, strutils]
import headless
import nimvcl
import nimvcl/dsl/props
import ide/[project, builder, actions, uniteditor, ideform, ideeditors, projectcommands, mainform]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

let root = expandFilename(getTempDir()) / ("nimrad-linkedframes-" & $getCurrentProcessId())
removeDir root
createDir root

proc smoke(p: Project): tuple[output: string, exitCode: int] =
  headlessCmd(quoteShell(p.exePath) & " --smoke")

proc build(p: Project): CompileResult =
  result = p.compileProjectSync()
  if not result.ok: echo result.lines.join("\n")

proc findLinkedFrames(ed: UnitEditor): seq[Frame] =
  result = @[]
  if ed == nil or not ed.hasDesigner: return
  for (comp, _) in ed.componentTree:
    if comp of Frame and Frame(comp).isLinked:
      result.add Frame(comp)

proc findChildByName(parent: Container, name: string): Control =
  for ch in parent.children:
    if ch.name == name: return ch
    if ch of Container:
      let sub = findChildByName(Container(ch), name)
      if sub != nil: return sub
  nil

Application.init()

suite "linked frames in IDE":
  test "create, design, preview, insert, override, revert, live-reload, navigate, rename, and build":
    let ide = newIdeForm(settingsFile = root / "settings.json")
    var lastMsg = ""
    ide.showError = proc(text: string) = lastMsg = text

    let app = root / "app"
    check ide.newApplication(app, "app")
    let formEd = ide.activeEditor
    check formEd != nil and formEd.unitName == "unit1"

    # Before any frame unit exists, aInsertFrame is disabled
    ide.refreshActions()
    check ide.acts[aNewFrame].enabled
    check not ide.acts[aInsertFrame].enabled
    check not ide.acts[aOpenSourceFrame].enabled

    # 1. Create a Frame unit and design it visually
    let frameEd = ide.newFrameUnit()
    check frameEd != nil and frameEd.unitName == "unit2"
    check frameEd.hasDesigner

    let lbl = newLabel()
    lbl.name = "TitleLabel"
    lbl.caption = "Source Title"
    check frameEd.designer.insertNew(frameEd.designedForm, lbl, "Label")
    let btn = newButton()
    btn.name = "ApplyButton"
    btn.caption = "Apply"
    check frameEd.designer.insertNew(frameEd.designedForm, btn, "Button")

    # Quick Preview works on a Frame unit
    let prev = frameEd.newPreviewForm()
    check prev != nil
    check prev.children.len == 1 and prev.children[0] of Frame
    prev.free()

    # Save the Frame unit
    ide.saveEditor(frameEd)
    let frameNif = readFile(ide.project.nfmPathOf(ide.project.units[1]))
    check "(form :Frame2 Frame" in frameNif
    check "(object :TitleLabel Label" in frameNif
    check "(object :ApplyButton Button" in frameNif

    # 2. Switch back to Form1 and insert two live-linked Frame instances
    discard ide.openUnit("unit1")
    ide.refreshActions()
    check ide.acts[aInsertFrame].enabled
    check ide.insertFrame("unit2")
    check ide.insertFrame("unit2")

    let frames = findLinkedFrames(formEd)
    check frames.len == 2
    let firstFrame = frames[0]
    let secondFrame = frames[1]
    check firstFrame.isLinked and firstFrame.sourceNif == "unit2.nif"
    check secondFrame.isLinked and secondFrame.sourceNif == "unit2.nif"

    # Cannot drop new controls into a linked Frame instance
    check not formEd.designer.canAcceptClass(firstFrame, "Button")
    let stray = newButton()
    check not formEd.designer.insertNew(firstFrame, stray, "Button")
    stray.free()

    # Host unit automatically imports unit2
    ide.saveEditor(formEd)
    let formNim = readFile(ide.project.nimPathOf(ide.project.units[0]))
    check "import unit2" in formNim
    let formNif0 = readFile(ide.project.nfmPathOf(ide.project.units[0]))
    check formNif0.count("(frameSource \"unit2.nif\")") == 2
    check "(override " notin formNif0

    # 3. Override a child property inside FirstFrame, verify bold/revert, and build+smoke
    let firstTitle = Label(findChildByName(firstFrame, "TitleLabel"))
    check firstTitle != nil
    check firstTitle.inherited
    check firstTitle.caption == "Source Title"

    # Deleting a child inside a linked Frame is blocked
    formEd.selectComponent(firstTitle)
    check not formEd.deleteSelection()

    # Open Source Frame works when selecting a linked frame child
    ide.refreshActions()
    check ide.acts[aOpenSourceFrame].enabled
    let opened = ide.openSourceFrame()
    check opened == frameEd
    discard ide.openUnit("unit1")

    # Edit caption on FirstFrame's TitleLabel
    formEd.selectComponent(firstTitle)
    check not formEd.canRevert(firstTitle, "caption")
    check not formEd.overridden("caption")
    formEd.designer.setProp(Obj(firstTitle), "caption", pvString("Custom Title"))
    check formEd.canRevert(firstTitle, "caption")
    check formEd.overridden("caption")
    check formEd.canRevertComponent(firstTitle)

    # Save Form1 and verify override is written cleanly
    ide.saveEditor(formEd)
    let formNif1 = readFile(ide.project.nfmPathOf(ide.project.units[0]))
    check "(override :TitleLabel Label" in formNif1
    check "(caption \"Custom Title\")" in formNif1
    check "(override :ApplyButton" notin formNif1

    # Compile and --smoke the project with linked frames + overrides
    check ide.project.build().ok
    check ide.project.smoke().exitCode == 0

    # 4. Live-reload: edit Source Title in unit2 and save -> unit1 updates automatically!
    discard ide.openUnit("unit2")
    let srcTitle = Label(findChildByName(frameEd.designedForm, "TitleLabel"))
    check srcTitle != nil
    frameEd.designer.setProp(Obj(srcTitle), "caption", pvString("Updated Source"))
    ide.saveEditor(frameEd)

    let reloadedFrames = findLinkedFrames(formEd)
    check reloadedFrames.len == 2
    let firstAfter = Label(findChildByName(reloadedFrames[0], "TitleLabel"))
    let secondAfter = Label(findChildByName(reloadedFrames[1], "TitleLabel"))
    check firstAfter.caption == "Custom Title"
    check secondAfter.caption == "Updated Source"

    # 5. Revert property and revert component on linked frame child
    discard ide.openUnit("unit1")
    formEd.selectComponent(firstAfter)
    check ide.canRevertProperty("caption")
    check ide.revertProperty("caption")
    check firstAfter.caption == "Updated Source"
    check not ide.canRevertProperty("caption")

    formEd.designer.setProp(Obj(firstAfter), "caption", pvString("Temp Override"))
    check ide.canRevertComponent()
    check ide.revertComponent()
    check firstAfter.caption == "Updated Source"

    # 6. Deleting a linked Frame instance itself IS allowed
    formEd.selectComponent(reloadedFrames[1])
    check formEd.deleteSelection()
    check findLinkedFrames(formEd).len == 1
    ide.saveEditor(formEd)

    # 7. Renaming the Frame unit updates (frameSource ...) in host NIF and compiles
    ide.project.renameUnit("unit2", "cardFrame")
    let formNifRenamed = readFile(ide.project.nfmPathOf(ide.project.units[0]))
    check "(frameSource \"cardFrame.nif\")" in formNifRenamed
    check "(frameSource \"unit2.nif\")" notin formNifRenamed
    let formNimRenamed = readFile(ide.project.nimPathOf(ide.project.units[0]))
    check "import cardFrame" in formNimRenamed
    check ide.project.build().ok
    check ide.project.smoke().exitCode == 0

    discard ide.closeProject()
    ide.free()

removeSmokeProjects(root)
