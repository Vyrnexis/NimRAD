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
import nimvcl/controls/inspector
import nimvcl/dsl/[props, nifform]
import ide/[project, builder, actions, formfile, uniteditor, ideform, ideeditors, projectcommands, mainform]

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

  test "R14: linked frame non-visual components do not escape to host tiles or host NIF":
    let ide = newIdeForm(settingsFile = root / "settings-r14.json")
    ide.askSave = proc(unitName: string): SaveChoice = scDiscard
    let app = root / "r14app"
    check ide.newApplication(app, "r14app")
    let formEd = ide.activeEditor
    let frameEd = ide.newFrameUnit()
    check frameEd != nil

    frameEd.beginCreate("Timer")
    frameEd.beginCreate("ActionList")
    check frameEd.designer.nonVisuals.len == 2
    ide.saveEditor(frameEd)

    discard ide.openUnit("unit1")
    check ide.insertFrame("unit2")
    check ide.insertFrame("unit2")
    check formEd.designer.nonVisuals.len == 0

    ide.saveEditor(formEd)
    let formNifPath = ide.project.nfmPathOf(ide.project.units[0])
    let nif1 = readFile(formNifPath)
    check "(object :Timer1" notin nif1
    check "(object :ActionList1" notin nif1

    # Reload and save twice more to verify no tiles or duplicate host components appear
    check formEd.reloadFromDisk(nim = false, nfm = true)
    check formEd.designer.nonVisuals.len == 0
    formEd.designer.setProp(Obj(findLinkedFrames(formEd)[0]), "left", pvFloat(24))
    ide.saveEditor(formEd)
    check formEd.reloadFromDisk(nim = false, nfm = true)
    check formEd.designer.nonVisuals.len == 0
    let nif2 = readFile(formNifPath)
    check "(object :Timer1" notin nif2
    check "(object :ActionList1" notin nif2
    check nif2.count("(frameSource \"unit2.nif\")") == 2

    discard ide.closeProject()
    ide.free()

  test "R15: nested linked frame descendants are read-only and keep source text across save/reopen":
    let ide = newIdeForm(settingsFile = root / "settings-r15.json")
    ide.askSave = proc(unitName: string): SaveChoice = scDiscard
    let app = root / "r15app"
    check ide.newApplication(app, "r15app")
    let formEd = ide.activeEditor

    let innerEd = ide.newFrameUnit()
    let innerLbl = newLabel()
    innerLbl.name = "InnerLabel"
    innerLbl.caption = "Inner Original"
    check innerEd.designer.insertNew(innerEd.designedForm, innerLbl, "Label")
    ide.saveEditor(innerEd)

    let outerEd = ide.newFrameUnit()
    let outerLbl = newLabel()
    outerLbl.name = "OuterLabel"
    outerLbl.caption = "Outer Original"
    check outerEd.designer.insertNew(outerEd.designedForm, outerLbl, "Label")
    check ide.insertFrame(innerEd.unitName)
    ide.saveEditor(outerEd)

    discard ide.openUnit("unit1")
    check ide.insertFrame(outerEd.unitName)
    ide.saveEditor(formEd)

    let outerInst = findLinkedFrames(formEd)[0]
    let outerChildLbl = findChildByName(outerInst, "OuterLabel")
    var innerInst: Frame = nil
    for ch in outerInst.children:
      if ch of Frame and Frame(ch).isLinked: innerInst = Frame(ch)
    check innerInst != nil
    let nestedLbl = findChildByName(innerInst, "InnerLabel")
    check outerChildLbl != nil and nestedLbl != nil

    check not isNestedLinkedDescendant(outerInst)
    check not isNestedLinkedDescendant(outerChildLbl)
    check not isNestedLinkedDescendant(innerInst)
    check isNestedLinkedDescendant(nestedLbl)

    # Inspector refuses edits to nested linked descendant and reports read-only
    formEd.selectComponent(nestedLbl)
    ide.sync()
    check not formEd.canRevert(nestedLbl, "caption")
    check not formEd.overridden("caption")
    check not formEd.canRevertComponent(nestedLbl)
    check not ide.inspector.setValue("caption", pvString("Lost Edit"))
    check "read-only" in ide.inspector.lastError.toLowerAscii
    check Label(nestedLbl).caption == "Inner Original"
    check ide.inspector.onCreateHandler(ide.inspector, Obj(nestedLbl), "onClick") == ""

    # Double-clicking nested descendant does not create a handler
    let codeBefore = formEd.code.text
    formEd.designer.onDoubleClick(formEd.designer, nestedLbl)
    check formEd.code.text == codeBefore

    # Direct outer child remains editable and persists across save & reopen
    formEd.selectComponent(outerChildLbl)
    ide.sync()
    check ide.inspector.setValue("caption", pvString("Outer Changed"))
    ide.saveEditor(formEd)
    let hostNif = readFile(ide.project.nfmPathOf(ide.project.units[0]))
    check "Outer Changed" in hostNif
    check "Lost Edit" notin hostNif

    check formEd.reloadFromDisk(nim = false, nfm = true)
    let reloadedOuter = findLinkedFrames(formEd)[0]
    check Label(findChildByName(reloadedOuter, "OuterLabel")).caption == "Outer Changed"
    check Label(findChildByName(reloadedOuter, "InnerLabel")).caption == "Inner Original"

    discard ide.closeProject()
    ide.free()

  test "R16 and R22: inherited parent anchors, body transfer, copy/revert, and inspector choices":
    let ide = newIdeForm(settingsFile = root / "settings-r16.json")
    ide.askSave = proc(unitName: string): SaveChoice = scDiscard
    let app = root / "r16app"
    check ide.newApplication(app, "r16app")
    let baseEd = ide.activeEditor
    let baseNifPath = ide.project.nfmPathOf(ide.project.units[0])
    writeFile(baseNifPath, """(.nif27)
(form :Form1 Form
  (width 400)
  (height 300)
  (object :Button1 Button
    (left 16)
    (top 16)
    (width 96)
    (height 28)
    (anchors (set akLeft akTop akRight))
    (anchorRightControl Form1)
    (anchorRightSide asrBottom)
    (anchorRightSpace 12))
  (object :Button2 Button
    (left 124)
    (top 16)
    (width 96)
    (height 28)
    (anchorLeftControl Button1)
    (anchorLeftSide asrBottom)
    (anchorLeftSpace 8))
  (object :Panel1 Panel
    (left 16)
    (top 64)
    (width 240)
    (height 120)
    (object :InnerEdit Edit
      (left 8)
      (top 8)
      (width 120)
      (height 24))))
""")
    check baseEd.reloadFromDisk(nim = false, nfm = true)
    let b1 = findChildByName(baseEd.designedForm, "Button1")
    let b2 = findChildByName(baseEd.designedForm, "Button2")
    let pnl = findChildByName(baseEd.designedForm, "Panel1")
    let innerEdt = findChildByName(baseEd.designedForm, "InnerEdit")
    check b1 != nil and b2 != nil and pnl != nil and innerEdt != nil

    # Body transfer preserved BOTH parent anchor and sibling anchor
    check b1.anchorRightControl == Control(baseEd.designedForm)
    check b1.anchorRightSide == asrBottom
    check b1.anchorRightSpace == 12'f32
    check b2.anchorLeftControl == b1
    check baseEd.designedForm.name == "Parent"

    # R22: Inspector anchor choices filter by parent, sibling, and axis cycles
    baseEd.selectComponent(b1)
    ide.sync()
    let leftChoices = ide.inspector.objectChoices("anchorLeftControl")
    check Obj(baseEd.designedForm) in leftChoices
    check Obj(pnl) in leftChoices
    check Obj(b1) notin leftChoices
    check Obj(b2) notin leftChoices          # b2 already anchored horizontally to b1 -> cycle
    check Obj(innerEdt) notin leftChoices    # child of unrelated Panel1
    check ide.inspector.valueTextOf("anchorRightControl") == "Parent"
    let topChoices = ide.inspector.objectChoices("anchorTopControl")
    check Obj(b2) in topChoices              # vertical axis has no cycle

    baseEd.selectComponent(innerEdt)
    ide.sync()
    let innerChoices = ide.inspector.objectChoices("anchorLeftControl")
    check Obj(pnl) in innerChoices
    check Obj(baseEd.designedForm) notin innerChoices
    check Obj(b1) notin innerChoices

    baseEd.selectComponent(baseEd.componentTree[0][0])
    ide.sync()
    check ide.inspector.objectChoices("anchorLeftControl").len == 0

    # R16 copy+paste maps body to logical root and preserves parent + sibling anchors
    baseEd.designer.select(@[b1, b2])
    check baseEd.copySelection()
    check "(anchorRightControl nvclipboard)" in Application.clipboard
    check "(anchorRightControl Form1)" notin Application.clipboard
    check "(anchorRightControl nil)" notin Application.clipboard
    check baseEd.paste()
    let pastedSel = baseEd.designer.selection
    check pastedSel.len == 2
    check pastedSel[0].anchorRightControl == Control(baseEd.designedForm)
    check pastedSel[1].anchorLeftControl == pastedSel[0]
    discard baseEd.undo()

    # R16 inherited form diffing and reverting
    let childEd = ide.newInheritedForm("unit1")
    check childEd != nil
    let childNifPath = ide.project.nfmPathOf(ide.project.units[ide.project.findUnit(childEd.unitName)])
    let inhB1 = findChildByName(childEd.designedForm, "Button1")
    let inhB2 = findChildByName(childEd.designedForm, "Button2")
    check inhB1 != nil and inhB2 != nil
    check inhB1.anchorRightControl == Control(childEd.designedForm)
    check inhB2.anchorLeftControl == inhB1
    check not childEd.canRevert(inhB1, "anchorRightControl")

    # Save untouched inherited form: no spurious nil or duplicate anchorRightControl
    childEd.designer.setProp(Obj(inhB1), "caption", pvString("ChildBtn"))
    ide.saveEditor(childEd)
    let childNif1 = readFile(childNifPath)
    check "(anchorRightControl nil)" notin childNif1
    check childNif1.count("anchorRightControl") == 0

    # Clear parent anchor on inhB1, save (single nil), then revert back to Parent
    childEd.designer.setProp(Obj(inhB1), "anchorRightControl", pvObject(nil))
    check childEd.canRevert(inhB1, "anchorRightControl")
    ide.saveEditor(childEd)
    let childNif2 = readFile(childNifPath)
    check childNif2.count("anchorRightControl") == 1
    check "(anchorRightControl nil)" in childNif2
    check childEd.revertProperty(inhB1, "anchorRightControl")
    check inhB1.anchorRightControl == Control(childEd.designedForm)
    check not childEd.canRevert(inhB1, "anchorRightControl")

    # Add a new parent anchor override on inhB2 (which had nil in Form1): exactly one assignment
    childEd.designer.setProp(Obj(inhB2), "anchorRightControl", pvObject(Obj(childEd.designedForm)))
    ide.saveEditor(childEd)
    let childNif3 = readFile(childNifPath)
    check childNif3.count("anchorRightControl") == 1
    check "(anchorRightControl Form2)" in childNif3
    check "(anchorRightControl nil)" notin childNif3
    check childEd.reloadFromDisk(nim = false, nfm = true)
    check findChildByName(childEd.designedForm, "Button2").anchorRightControl == Control(childEd.designedForm)

    # Cross-form paste into a differently named form keeps parent + sibling anchors
    let otherEd = ide.newForm()
    check otherEd != nil
    baseEd.designer.select(@[b1, b2])
    check baseEd.copySelection()
    check otherEd.paste()
    let otherSel = otherEd.designer.selection
    check otherSel.len == 2
    check otherSel[0].anchorRightControl == Control(otherEd.designedForm)
    check otherSel[1].anchorLeftControl == otherSel[0]

    discard ide.closeProject()
    ide.free()

  test "R18: closing editor clears detached undo and redo linked frames and action lists":
    let ide = newIdeForm(settingsFile = root / "settings-r18.json")
    ide.askSave = proc(unitName: string): SaveChoice = scDiscard
    let app = root / "r18app"
    check ide.newApplication(app, "r18app")
    let frameEd = ide.newFrameUnit()
    frameEd.beginCreate("ActionList")
    let srcList = ActionList(frameEd.designer.nonVisuals[0].component)
    let act = newAction(srcList, "DoIt")
    act.name = "Action1"
    ide.saveEditor(frameEd)

    let formEd = ide.openUnit("unit1")
    check ide.insertFrame("unit2")
    let deletedFrame = findLinkedFrames(formEd)[0]
    check deletedFrame.sourceDefaults != nil
    var ownedList: ActionList = nil
    for comp in deletedFrame.components:
      if comp of ActionList: ownedList = ActionList(comp)
    check ownedList != nil and ownedList.count == 1

    # Delete frame -> sits detached in undo stack
    formEd.selectComponent(deletedFrame)
    check formEd.deleteSelection()
    check deletedFrame.sourceDefaults != nil

    # Insert second frame and undo -> sits detached in redo stack
    check ide.insertFrame("unit2")
    let undoneFrame = findLinkedFrames(formEd)[0]
    check undoneFrame.sourceDefaults != nil
    check formEd.undo()
    check undoneFrame.sourceDefaults != nil

    # Closing the editor clears undo and redo, releasing snapshots and ActionLists
    check ide.closeEditor(formEd, promptSave = false)
    check deletedFrame.sourceDefaults == nil
    check deletedFrame.sourceChildren.len == 0
    check ownedList.count == 0
    check undoneFrame.sourceDefaults == nil
    check undoneFrame.sourceChildren.len == 0

    discard ide.closeProject()
    ide.free()

  test "R20 and R21: insertFrameCopy detaches root and linked frames; override events visited and stripped on duplicate":
    let ide = newIdeForm(settingsFile = root / "settings-r20.json")
    ide.askSave = proc(unitName: string): SaveChoice = scDiscard
    let app = root / "r20app"
    check ide.newApplication(app, "r20app")
    let formEd = ide.activeEditor
    let frameEd = ide.newFrameUnit()
    let lbl = newLabel()
    lbl.name = "TitleLabel"
    lbl.caption = "Root Title"
    check frameEd.designer.insertNew(frameEd.designedForm, lbl, "Label")
    let btn = newButton()
    btn.name = "ApplyButton"
    btn.caption = "Apply"
    check frameEd.designer.insertNew(frameEd.designedForm, btn, "Button")
    ide.saveEditor(frameEd)

    # Designer menu on Frame unit itself excludes its own root from Insert frame copy
    ide.designerMenu.onPopup(ide.designerMenu)
    var frameMenu: MenuItem = nil
    for it in ide.designerMenu.items:
      if it.caption == "Insert frame copy": frameMenu = it
    check frameMenu != nil
    check frameMenu.count == 0

    # On Form1, menu offers unit2.Frame2 and insertFrameCopy succeeds for open frame root
    discard ide.openUnit("unit1")
    ide.designerMenu.onPopup(ide.designerMenu)
    var foundRootEntry = false
    for it in frameMenu:
      if it.caption == "unit2.Frame2": foundRootEntry = true
    check foundRootEntry
    check formEd.insertFrameCopy(frameEd, Frame(frameEd.componentTree[0][0]))
    var copiedFromRoot: Frame = nil
    for ch in formEd.designedForm.children:
      if ch of Frame: copiedFromRoot = Frame(ch)
    check copiedFromRoot != nil
    check not copiedFromRoot.isLinked
    check copiedFromRoot.sourceDefaults == nil
    let rootCopyLbl = findChildByName(copiedFromRoot, "TitleLabel")
    check rootCopyLbl != nil and not rootCopyLbl.inherited
    check Label(rootCopyLbl).caption == "Root Title"

    # Insert a live linked instance, override caption and event handler
    check ide.insertFrame("unit2")
    let linkedInst = findLinkedFrames(formEd)[0]
    let linkedTitle = findChildByName(linkedInst, "TitleLabel")
    let linkedBtn = findChildByName(linkedInst, "ApplyButton")
    formEd.designer.setProp(Obj(linkedTitle), "caption", pvString("Linked Override"))
    formEd.designer.setProp(Obj(linkedBtn), "onClick", pvEvent("LinkedApplyClick"))
    ide.saveEditor(formEd)

    # R21: formfile.boundHandlers visits override nodes
    let savedHostNif = readFile(ide.project.nfmPathOf(ide.project.units[0]))
    var handlers: seq[string] = @[]
    parseFormText(savedHostNif).boundHandlers(handlers)
    check "LinkedApplyClick" in handlers

    # R20: insertFrameCopy on linked instance materializes a detached copy with independent children
    check formEd.insertFrameCopy(formEd, linkedInst)
    let detachedCopy = Frame(formEd.designer.primary)
    check detachedCopy != nil and detachedCopy != linkedInst
    check not detachedCopy.isLinked
    check detachedCopy.sourceNif == ""
    check detachedCopy.sourceDefaults == nil
    var detachedTitle: Label = nil
    for ch in detachedCopy.children:
      if ch of Label: detachedTitle = Label(ch)
    check detachedTitle != nil and not detachedTitle.inherited
    check detachedTitle.caption == "Linked Override"
    for ch in detachedCopy.children:
      check handlerNameOf(Obj(ch), "onClick") == ""

    # R21: duplicating linked instance via copy/paste strips override event handlers while keeping local names
    formEd.selectComponent(linkedInst)
    check formEd.copySelection()
    check formEd.paste()
    let dupLinked = Frame(formEd.designer.primary)
    check dupLinked != nil and dupLinked != linkedInst
    check dupLinked.isLinked
    let dupTitle = findChildByName(dupLinked, "TitleLabel")
    let dupBtn = findChildByName(dupLinked, "ApplyButton")
    check dupTitle != nil and dupBtn != nil
    check Label(dupTitle).caption == "Linked Override"
    check handlerNameOf(Obj(dupBtn), "onClick") == ""
    check handlerNameOf(Obj(linkedBtn), "onClick") == "LinkedApplyClick"

    discard ide.closeProject()
    ide.free()

removeSmokeProjects(root)
