## Headless tests for View > Swap Split Panes:
## physical layout & divider x preservation at non-half widths (accounting for
## splitter width), working drag in both orientations, switching twice, focus
## and unsaved state preservation, multiple split tabs, persistence across
## restarts for new and restored split tabs, and command availability.

import std/[unittest, os, strutils]
import nimvcl
import nimvcl/dsl/props
import nimvcl/controls/inspector
import ide/[mainform, session, ideconfig, actions, uniteditor, project, fileio]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

let root = canonicalPath(getTempDir()) / ("nimrad-swapsplit-" & $getCurrentProcessId())
removeDir root
createDir root

Application.init()

proc settle(ide: IdeForm) =
  ide.layout()
  Application.processMessages()
  ide.layout()

proc findViewMenuAction(ide: IdeForm, target: Action): bool =
  if ide.menu == nil: return false
  for top in ide.menu.items:
    if top.caption.replace("&", "") == "View":
      for item in top.items:
        if item.action == target: return true
  false

proc assertDesignerLeft(ed: UnitEditor, expectedDividerX: float32) =
  let viewW = ed.view.width - Container(ed.view).padding.horizontal
  let splitW = ed.splitter.width
  check not ed.splitCodeLeft
  check ed.splitView
  check ed.designerView.align == alLeft
  check ed.splitter.align == alLeft
  check ed.code.align == alClient
  check ed.splitter.neighbour == Control(ed.designerView)
  check ed.designerView.left == 0'f32
  check ed.designerView.width == expectedDividerX
  check ed.splitter.left == expectedDividerX
  check ed.code.left == expectedDividerX + splitW
  check ed.code.width == viewW - expectedDividerX - splitW

proc assertCodeLeft(ed: UnitEditor, expectedDividerX: float32) =
  let viewW = ed.view.width - Container(ed.view).padding.horizontal
  let splitW = ed.splitter.width
  check ed.splitCodeLeft
  check ed.splitView
  check ed.designerView.align == alRight
  check ed.splitter.align == alRight
  check ed.code.align == alClient
  check ed.splitter.neighbour == Control(ed.designerView)
  check ed.code.left == 0'f32
  check ed.code.width == expectedDividerX
  check ed.splitter.left == expectedDividerX
  check ed.designerView.left == expectedDividerX + splitW
  check ed.designerView.width == viewW - expectedDividerX - splitW

suite "settings persistence for split pane orientation":
  test "defaults to designer left, round-trips, and falls back on bad type":
    let path = root / "cfg_only.json"
    var s = defaultSettings()
    check not s.splitCodeLeft
    s.splitCodeLeft = true
    check saveSettings(s, path)
    check loadSettings(path).splitCodeLeft

    s.splitCodeLeft = false
    check saveSettings(s, path)
    check not loadSettings(path).splitCodeLeft

    writeFile(path, """{"splitCodeLeft": "yes"}""")
    check not loadSettings(path).splitCodeLeft

suite "View > Swap Split Panes":
  let settingsFile = root / "settings.json"
  let ide = newIdeForm(settingsFile = settingsFile)
  ide.showWindow(1360, 860)
  ide.askSave = proc(unitName: string): SaveChoice = scDiscard
  ide.settle()

  let projDir = root / "SwapProj"
  doAssert ide.newApplication(projDir, "SwapProj")
  doAssert ide.newForm() != nil   # unit2
  doAssert ide.newForm() != nil   # unit3
  let helperPath = projDir / "helper.nim"
  writeFile(helperPath, "proc helperProc*(): int = 42\n")
  doAssert ide.addToProject(helperPath)
  let extPath = root / "external_ro.nim"
  writeFile(extPath, "let extVal* = 1\n")

  test "command is in View menu and only enabled in split view":
    check findViewMenuAction(ide, ide.acts[aSwapSplitPanes])

    let ed1 = ide.openUnit("unit1")
    doAssert ed1 != nil
    ed1.showDesigner()
    ide.refreshActions()
    check not ide.acts[aSwapSplitPanes].enabled
    check not ide.swapSplitPanes()

    ed1.showCode()
    ide.refreshActions()
    check not ide.acts[aSwapSplitPanes].enabled
    check not ide.swapSplitPanes()

    ide.toggleFormText()
    ide.refreshActions()
    check not ide.acts[aSwapSplitPanes].enabled
    ide.toggleFormText()

    let helper = ide.openUnit("helper")
    doAssert helper != nil
    ide.refreshActions()
    check not ide.acts[aSwapSplitPanes].enabled
    check not ide.swapSplitPanes()

    let ext = ide.openExternalFile(extPath)
    doAssert ext != nil
    ide.refreshActions()
    check not ide.acts[aSwapSplitPanes].enabled
    check not ide.swapSplitPanes()

    discard ide.openUnit("unit1")
    check ide.toggleSplitView()
    ide.refreshActions()
    check ide.acts[aSwapSplitPanes].enabled

  test "default layout, non-half divider x preservation, drag in both modes, and switching twice":
    let ed1 = ide.openUnit("unit1")
    doAssert ed1 != nil
    if not ed1.splitView: check ed1.showSplitView()
    ide.settle()

    # Default: designer left, code right
    check not ide.settings.splitCodeLeft
    let splitW = ed1.splitter.width
    check splitW > 0'f32
    check ed1.designerView.align == alLeft
    check ed1.splitter.align == alLeft
    check ed1.code.align == alClient
    check ed1.designerView.left < ed1.splitter.left
    check ed1.splitter.left < ed1.code.left

    # Set a clearly non-half divider position
    let nonHalfX = 280'f32
    ed1.splitter.resizeTo(nonHalfX)
    ide.settle()
    assertDesignerLeft(ed1, nonHalfX)

    # Swap 1: code left, designer right — divider stays at exact physical x
    ide.refreshActions()
    check ide.acts[aSwapSplitPanes].enabled
    discard ide.acts[aSwapSplitPanes].execute()
    ide.settle()
    check ide.settings.splitCodeLeft
    assertCodeLeft(ed1, nonHalfX)

    # Drag splitter right by +60px in alRight mode
    let s = ed1.splitter
    s.doMouseDown(mbLeft, {ssLeft}, 3'f32, 20'f32)
    s.doMouseMove({ssLeft}, 63'f32, 20'f32)
    s.doMouseUp(mbLeft, {}, 63'f32, 20'f32)
    ide.settle()
    assertCodeLeft(ed1, nonHalfX + 60'f32)

    # Drag splitter left by -90px in alRight mode
    s.doMouseDown(mbLeft, {ssLeft}, 3'f32, 20'f32)
    s.doMouseMove({ssLeft}, 3'f32 - 90'f32, 20'f32)
    s.doMouseUp(mbLeft, {}, 3'f32 - 90'f32, 20'f32)
    ide.settle()
    let draggedX = nonHalfX + 60'f32 - 90'f32
    assertCodeLeft(ed1, draggedX)

    # Swap 2 (switching twice): back to designer left, code right at exact draggedX
    discard ide.acts[aSwapSplitPanes].execute()
    ide.settle()
    check not ide.settings.splitCodeLeft
    assertDesignerLeft(ed1, draggedX)

    # Drag splitter right by +40px in alLeft mode
    s.doMouseDown(mbLeft, {ssLeft}, 3'f32, 20'f32)
    s.doMouseMove({ssLeft}, 43'f32, 20'f32)
    s.doMouseUp(mbLeft, {}, 43'f32, 20'f32)
    ide.settle()
    assertDesignerLeft(ed1, draggedX + 40'f32)

  test "preserves keyboard focus and unsaved code and designer state":
    let ed1 = ide.openUnit("unit1")
    doAssert ed1 != nil
    if not ed1.splitView: check ed1.showSplitView()
    ide.settle()

    # Make unsaved edits in both code and designer
    let origCode = ed1.code.text
    check ed1.editCode(proc(src: string): string = src & "\n# unsaved_swap_marker\n")
    let editedCode = ed1.code.text
    check ed1.code.modified
    check ide.inspector.setValue("caption", pvString("UnsavedFormCaption"))
    check ed1.modified

    # Focus code editor and swap
    ed1.code.setFocus()
    check Control(ed1.code).focused
    check not ed1.designerVisible
    check ide.swapSplitPanes()
    ide.settle()
    check Control(ed1.code).focused
    check not ed1.designerVisible
    check ed1.code.text == editedCode
    check ed1.code.modified
    check ed1.modified

    # Focusing a dock panel preserves code as the last focused split pane
    ide.inspector.setFocus()
    check Control(ide.inspector).focused
    check not Control(ed1.code).focused
    check not ed1.designerVisible
    check ide.swapSplitPanes()
    ide.settle()
    check Control(ide.inspector).focused
    check not Control(ed1.code).focused
    check not ed1.designerVisible

    # Focus the designer pane explicitly and swap back
    ed1.focusDesigner()
    check not Control(ed1.code).focused
    check ed1.designerVisible
    check ide.swapSplitPanes()
    ide.settle()
    check not Control(ed1.code).focused
    check ed1.designerVisible
    check ed1.code.text == editedCode
    check ed1.code.modified
    check ed1.modified

    # Undo still works on the unsaved code edit
    ed1.code.undo()
    check ed1.code.text == origCode

  test "swaps instantly across multiple split tabs preserving each divider x":
    let ed1 = ide.openUnit("unit1")
    let ed2 = ide.openUnit("unit2")
    let ed3 = ide.openUnit("unit3")
    doAssert ed1 != nil and ed2 != nil and ed3 != nil

    # Start from default orientation (designer left)
    if ide.settings.splitCodeLeft:
      discard ide.openUnit("unit1")
      if not ed1.splitView: check ed1.showSplitView()
      check ide.swapSplitPanes()
      ide.settle()

    # Tab 1 in split view at 240px
    discard ide.openUnit("unit1")
    check ed1.showSplitView()
    ide.settle()
    ed1.splitter.resizeTo(240'f32)
    ide.settle()
    assertDesignerLeft(ed1, 240'f32)

    # Tab 3 stays in Design-only view
    discard ide.openUnit("unit3")
    ed3.showDesigner()
    ide.settle()

    # Tab 2 in split view at 600px (different non-half position)
    discard ide.openUnit("unit2")
    check ed2.showSplitView()
    ide.settle()
    ed2.splitter.resizeTo(600'f32)
    ide.settle()
    assertDesignerLeft(ed2, 600'f32)

    # Resize only the active tab before swapping. Tab 1 still has its old width.
    ide.toggleMaximizeEditor()
    ide.settle()
    # Swap while Tab 2 is active
    check ide.swapSplitPanes()
    ide.settle()

    # Tab 2 swapped immediately at 600px
    assertCodeLeft(ed2, 600'f32)
    # Tab 1 (background tab) also swapped immediately at its own 240px
    assertCodeLeft(ed1, 240'f32)
    # Tab 3 did not enter split view, but inherits the new global orientation
    check not ed3.splitView
    check ed3.splitCodeLeft

    # Switching back to Tab 1 keeps its 240px divider in swapped orientation
    discard ide.openUnit("unit1")
    ide.settle()
    assertCodeLeft(ed1, 240'f32)

    # Put the divider near the right edge, then restore the side panels.
    ed1.splitter.resizeTo(80)
    ide.settle()
    let wide = ed1.view.width
    ide.toggleMaximizeEditor()
    ide.settle()
    check ed1.view.width < wide
    check ed1.code.width >= ed1.splitter.minSize
    check ed1.designerView.width >= ed1.splitter.minSize
    check ed1.splitter.left + ed1.splitter.width < ed1.view.width

    # Entering split view on Tab 3 opens directly in code-left orientation
    discard ide.openUnit("unit3")
    check ed3.showSplitView()
    ide.settle()
    check ed3.splitCodeLeft
    check ed3.code.left == 0'f32
    check ed3.splitter.left == ed3.code.width
    check ed3.designerView.left == ed3.splitter.left + ed3.splitter.width

  test "persists global orientation across restarts for restored and new split tabs":
    # Currently splitCodeLeft == true and unit1, unit2, unit3 are open in split view
    check ide.settings.splitCodeLeft
    let projFile = ide.project.filePath
    check ide.closeProject()
    check loadSettings(settingsFile).splitCodeLeft

    # Simulate restart with a fresh IdeForm using the same settings file
    let ide2 = newIdeForm(settingsFile = settingsFile)
    ide2.showWindow(1360, 860)
    ide2.askSave = proc(unitName: string): SaveChoice = scDiscard
    ide2.settle()
    check ide2.settings.splitCodeLeft
    check ide2.openProject(projFile)
    ide2.settle()

    # Restored split tabs come back in code-left orientation
    let r1 = ide2.editorOf("unit1")
    let r2 = ide2.editorOf("unit2")
    doAssert r1 != nil and r2 != nil
    check r1.splitView and r1.splitCodeLeft
    check r2.splitView and r2.splitCodeLeft

    discard ide2.openUnit("unit1")
    ide2.settle()
    check r1.code.left == 0'f32
    check r1.splitter.align == alRight
    check r1.designerView.align == alRight
    check r1.code.left < r1.splitter.left and r1.splitter.left < r1.designerView.left

    # Brand-new form tab also opens split view in persisted code-left orientation
    let r4 = ide2.newForm()
    doAssert r4 != nil
    check r4.showSplitView()
    ide2.settle()
    check r4.splitCodeLeft
    check r4.code.left == 0'f32
    check r4.splitter.align == alRight
    check r4.designerView.align == alRight
    check r4.code.left < r4.splitter.left and r4.splitter.left < r4.designerView.left

    ide2.close()

  ide.close()

removeDir root
