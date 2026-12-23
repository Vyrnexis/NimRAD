## End-to-end IDE tests for non-visual DataModules (Milestone 4D):
## File > New DataModule, non-visual designer surface, adding Timer/ActionList/
## ImageList tiles, blocking visual controls & Insert Frame & Quick Preview on
## DataModules, inheritance guards, saving, renaming, removing, and full
## compile + --smoke verification.
import std/[unittest, os, strutils, sequtils]
import headless
import nimvcl
import ide/[project, builder, actions, uniteditor, ideform, ideeditors, projectcommands, mainform]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

let root = expandFilename(getTempDir()) / ("nimrad-datamodule-" & $getCurrentProcessId())
removeDir root
createDir root

proc smoke(p: Project): tuple[output: string, exitCode: int] =
  headlessCmd(quoteShell(p.exePath) & " --smoke")

proc build(p: Project): CompileResult =
  result = p.compileProjectSync()
  if not result.ok: echo result.lines.join("\n")

Application.init()

suite "DataModule in IDE":
  test "create, design non-visual components, block visual controls, save, rename, build and smoke":
    let ide = newIdeForm(settingsFile = root / "settings.json")
    var lastMsg = ""
    ide.showError = proc(text: string) = lastMsg = text

    let app = root / "dmapp"
    check ide.newApplication(app, "dmapp")

    ide.refreshActions()
    check ide.acts[aNewDataModule].enabled

    # 1. Create a DataModule unit
    let dmEd = ide.newDataModuleUnit()
    check dmEd != nil and dmEd.unitName == "unit2"
    check dmEd.hasDesigner
    check dmEd.isDataModule

    let u = ide.project.units[1]
    check u.formType == "DataModule2"
    check ide.project.isDataModule(u)
    check not ide.project.isFrame(u)
    check not ide.project.isMainForm(u)
    check ide.project.dataModuleUnits.mapIt(it.name) == @["unit2"]
    check ide.project.formUnits.mapIt(it.name) == @["unit1"]

    # Inheriting from a DataModule is rejected
    expect ProjectError:
      discard ide.project.newInheritedFormUnit("unit2")

    # Quick Preview and Insert Frame are disabled on a DataModule
    ide.refreshActions()
    check not ide.acts[aDesignerPreview].enabled
    check not ide.acts[aInsertFrame].enabled

    # 2. Visual controls are blocked on a DataModule
    dmEd.beginCreate("Button")
    check dmEd.designer.creating.len == 0
    let stray = newButton()
    check not dmEd.designer.insertNew(dmEd.designedForm, stray, "Button")
    stray.free()

    # 3. Non-visual components (Timer, ActionList, ImageList) are added as tiles
    dmEd.beginCreate("Timer")
    dmEd.beginCreate("ActionList")
    dmEd.beginCreate("ImageList")
    check dmEd.designer.nonVisuals.len == 3

    ide.saveEditor(dmEd)
    let dmNif = readFile(ide.project.nfmPathOf(u))
    check "(form :DataModule2 DataModule" in dmNif
    check "(object :Timer1 Timer" in dmNif
    check "(object :ActionList1 ActionList" in dmNif
    check "(object :ImageList1 ImageList" in dmNif

    let dmNim = readFile(ide.project.nimPathOf(u))
    check "import nimvcl/core/datamodule" in dmNim
    check "import nimvcl/core/timer" in dmNim
    check "import nimvcl/controls/actions" in dmNim
    check "import nimvcl/controls/imagelist" in dmNim
    check "loadForm DataModule2, \"unit2.nif\"" in dmNim

    # Main program imports and creates the DataModule
    let mainSrc = readFile(ide.project.mainPath)
    check "import unit2" in mainSrc
    check "newDataModule2()" in mainSrc

    # 4. Compile & --smoke succeeds
    check ide.project.build().ok
    check ide.project.smoke().exitCode == 0

    # 5. Rename DataModule unit and verify compile & --smoke
    ide.project.renameUnit("unit2", "appData")
    check ide.project.findUnit("appData") >= 0
    check ide.project.isDataModule(ide.project.units[ide.project.findUnit("appData")])
    check "import appData" in readFile(ide.project.mainPath)
    check ide.project.build().ok
    check ide.project.smoke().exitCode == 0

    discard ide.closeProject()
    ide.free()

  test "R17 and R23: DataModule validation uses designMode, frees copies, and rejects visual controls cleanly":
    let ide = newIdeForm(settingsFile = root / "settings-r17.json")
    ide.askSave = proc(unitName: string): SaveChoice = scDiscard
    var messages: seq[string] = @[]
    let app = root / "dmr17"
    check ide.newApplication(app, "dmr17")
    let formEd = ide.activeEditor
    let btn = newButton()
    btn.name = "CopyBtn"
    check formEd.designer.insertNew(formEd.designedForm, btn, "Button")
    formEd.selectComponent(btn)
    check formEd.copySelection()

    let dmEd = ide.newDataModuleUnit()
    check dmEd != nil and dmEd.isDataModule
    dmEd.onMessage = proc(e: UnitEditor, msg: string) = messages.add msg

    # R23: dropComponent and paste on DataModule use the nonvisual-only message (not DockSite)
    check not ide.dropComponent("Button")
    let dropMsg = ide.status.panels[ord spMessage].text
    check dropMsg == "DataModules hold non-visual components only."
    check "DockSite" notin dropMsg

    messages.setLen(0)
    check not dmEd.paste()
    check messages.len > 0
    check messages[^1] == "DataModules hold non-visual components only."
    check "DockSite" notin messages[^1]

    # R20/R23: Insert frame copy submenu is hidden on DataModules
    ide.designerMenu.onPopup(ide.designerMenu)
    for it in ide.designerMenu.items:
      if it.caption == "Insert frame copy":
        check not it.visible

    # R17: Repeated text toggles and safe reloads with enabled Timer and ActionList
    let dmUnitIdx = ide.project.findUnit(dmEd.unitName)
    let dmNifPath = ide.project.nfmPathOf(ide.project.units[dmUnitIdx])
    writeFile(dmNifPath, """(.nif27)
(form :DataModule2 DataModule
  (width 320)
  (height 240)
  (object :Timer1 Timer
    (interval 250)
    (enabled (true)))
  (object :ActionList1 ActionList
    (object :Action1 Action
      (caption "Run"))))
""")
    var timerStarts = 0
    let prevStart = startTimerImpl
    startTimerImpl = proc(intervalMs: uint32, tag: int): uint32 =
      inc timerStarts
      prevStart(intervalMs, tag)
    defer: startTimerImpl = prevStart

    for round in 1 .. 3:
      check dmEd.reloadFromDisk(nim = false, nfm = true, safe = true)
      check dmEd.viewFormAsText()
      let updated = dmEd.formText.text.replace("(interval " & $(250 + (round - 1) * 10) & ")",
                                               "(interval " & $(250 + round * 10) & ")")
      dmEd.formText.text = updated
      check dmEd.viewFormAsForm()
      ide.saveEditor(dmEd)
    check timerStarts == 0

    discard ide.closeProject()
    ide.free()

removeSmokeProjects(root)
