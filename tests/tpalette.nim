## The Tool Palette: the dock panel with its category tree, the filter edit,
## the keyboard (Down / Up / Enter / Esc, the shortcut) and the drop onto the
## form.
import std/[unittest, os, strutils, json, exitprocs]
import nimvcl
import nimvcl/dsl/props
import nimvcl/controls/inspector
import ide/unitimports
import ide/[mainform, session, palette, actions, uniteditor, project]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

let root = getTempDir() / ("nimrad-palette-" & $getCurrentProcessId())
removeDir root
createDir root
addExitProc(proc() = removeDir root)   # also when a check fails or the run aborts

Application.init()
let ide = newIdeForm(settingsFile = root / "settings.json")
ide.showWindow(1360, 860)
let pal = ide.palette

proc filterWith(text: string) =
  pal.filter.text = text
  pal.applyFilter()
  ide.settle

proc topNames(): seq[string] =
  for i in 0 ..< pal.tree.items.topCount: result.add pal.tree.items.top(i).text

suite "tool palette":
  test "it is a dock panel on the right, below the Project Manager":
    check ide.pnlPalette != nil
    check ide.pnlPalette.state != dpHidden
    check ide.pnlPalette.group != nil
    check ide.pnlPalette.group != ide.pnlEditors.group
    check ide.acts[aViewPalette].checked
    ide.acts[aViewPalette].execute()
    check ide.pnlPalette.state == dpHidden
    ide.sync
    check not ide.acts[aViewPalette].checked
    ide.acts[aViewPalette].execute()
    check ide.pnlPalette.state != dpHidden

  test "the whole tree is shown without a filter":
    check not pal.filtering
    check topNames() == @["Standard", "Additional", "Containers", "Dialogs", "Views", "Docking", "System"]
    check pal.tree.items.top(0).expanded
    check pal.matches == pal.classes
    check "Button" in pal.matches
    check pal.tree.items.top(0).child(0).text == "Label"
    check pal.tree.items.top(0).child(0).imageIndex >= 0     # the class icon

  test "every standalone registered component is offered and importable":
    for ci in allClasses():
      if ci.abstract or ci.name in ["Form", "DataModule", "ListColumn", "TreeColumn", "StatusPanel", "MenuItem",
                                    "TabSheet", "ToolButton", "Action"]: continue
      let name = if ci.name == "ImageControl": "Image" else: ci.name
      checkpoint name
      check name in pal.classes
      check moduleOf(name).len > 0
    for tab in paletteTabs:
      for name in tab.classes:
        check name in pal.classes
    for i in 0 ..< pal.tree.items.topCount:
      let cat = pal.tree.items.top(i)
      for j in 0 ..< cat.childCount:
        let leaf = cat.child(j)
        checkpoint leaf.text
        check leaf.imageIndex >= 0

  test "typing filters across all categories, case-insensitive":
    filterWith "BUT"
    check pal.filtering
    check topNames() == @["Standard"]
    check pal.tree.selected.text == "Button"                 # the first match is selected
    check pal.matches == @["Button", "RadioButton"]
    filterWith "grid"
    check pal.matches == @["GridPanel", "StringGrid", "DrawGrid", "ColorSwatchGrid"]
    filterWith "timer"
    check pal.matches == @["Timer"]                        # from the System tab
    filterWith "zzz"
    check pal.matches.len == 0
    check pal.highlighted == ""
    check topNames() == @["No matches"]
    check pal.clearSearch.visible
    pal.clearSearch.doClick()
    ide.settle
    check not pal.clearSearch.visible
    check pal.matches == pal.classes
    check pal.filter.focused

  test "a word that is not in the class name finds the class":
    filterWith "tabs"
    check pal.matches == @["PageControl", "TabControl"]
    filterWith "multiline"
    check pal.matches == @["Memo"]
    filterWith "interval"
    check pal.matches == @["Timer"]
    filterWith "text box"
    check pal.matches == @["Edit", "Memo"]
    pal.clearFilter()

  test "No matches is not a class":
    filterWith "zzzz"
    var dropped: seq[string]
    let prev = pal.onDrop
    pal.onDrop = proc(cls: string) = dropped.add cls
    pal.tree.selected = pal.tree.items.top(0)
    var key = keyEnter
    pal.filter.onKeyDown(pal.filter, key, {})
    pal.onDrop = prev
    check pal.highlighted == "" and dropped.len == 0
    pal.clearFilter()

  test "camel-hump queries match component classes and rank cleanly":
    filterWith "sg"
    check pal.matches == @["StringGrid", "ColorSwatchGrid"]
    filterWith "lv"
    check pal.matches == @["ListView", "ShellListView"]
    filterWith "cb"
    check pal.matches == @["CheckBox", "ComboBox", "CheckListBox"]
    filterWith "box"
    check pal.matches[0] == "CheckBox"         # substring in name ranks above keyword alias ("Edit")
    pal.clearFilter()

  test "clearing brings the whole tree back":
    filterWith "label"
    check pal.matches == @["Label", "LinkLabel"]
    check topNames() == @["Standard"]
    pal.clearFilter()
    ide.settle
    check not pal.filtering
    check topNames().len == paletteTabs.len
    check pal.matches == pal.classes
    check pal.tree.items.top(1).expanded

  test "the highlight moves with Down and Up and wraps":
    filterWith "but"
    check pal.highlighted == "Button"
    check pal.tree.selected.text == "Button"
    ide.activeControl = pal.filter
    ide.pressKey(keyDown)
    check pal.highlighted == "RadioButton"
    ide.pressKey(keyDown)
    check pal.highlighted == "Button"
    ide.pressKey(keyUp)
    check pal.highlighted == "RadioButton"
    pal.clearFilter()

  test "the shortcut focuses the filter; Esc clears it and leaves":
    check ide.acts[aFindComponent].shortcut == shortcut("Ctrl+Alt+C")
    ide.activeControl = nil
    ide.pressKey(Key(ord('c')), {ssCtrl, ssAlt})
    check ide.activeControl == Control(pal.filter)
    ide.typeText "mem"
    check pal.matches == @["Memo"]
    ide.pressKey(keyEscape)
    check pal.filter.text == ""
    check not pal.filtering
    check topNames().len == paletteTabs.len
    check ide.activeControl == nil

  test "Enter drops the highlighted component onto the form; the form file has it":
    check ide.newApplication(root / "Project1", "Project1")
    let ed = ide.activeEditor
    check ed.designedForm.children.len == 0
    ide.pressKey(Key(ord('c')), {ssCtrl, ssAlt})
    ide.typeText "button"
    ide.pressKey(keyEnter)
    check ed.designedForm.children.len == 1
    check ed.designedForm.children[0].name == "Button1"
    check ed.selection.len == 1
    check pal.filter.text == ""
    check not pal.filtering
    check pal.picked == ""
    ide.saveAll()
    check "(object :Button1 Button" in readFile(ide.project.dir / "unit1.nif")

  test "the shortcut shows a hidden palette and focuses its filter":
    ide.pnlPalette.hide()
    ide.activeControl = nil
    ide.pressKey(Key(ord('c')), {ssCtrl, ssAlt})
    check ide.pnlPalette.state != dpHidden
    check ide.activeControl == Control(pal.filter)
    ide.pressKey(keyEscape)

  test "a layout saved before the palette existed keeps it on the right":
    let f = root / "old-layout.json"
    let layout = ide.site.saveLayout().replace("\"palette\"", "\"zz-gone\"")
    writeFile(f, $(%*{"layout": layout}))
    let other = newIdeForm(settingsFile = f)
    check other.pnlPalette.state != dpHidden
    check other.pnlPalette.group != other.pnlEditors.group
    check other.pnlPalette.group != other.pnlTree.group

  test "a click on a class picks it, a second one goes back to the pointer":
    let ed = ide.activeEditor
    ide.settle
    let r = pal.buttonRect("Label")
    check r.w > 0
    ide.click r.center
    check pal.picked == "Label"
    check ed.designer.creating == "Label"
    ide.click r.center
    check pal.picked == ""
    check ed.designer.creating.len == 0

  test "a category row is no class":
    ide.settle
    let n = pal.tree.items.top(0)
    pal.tree.selected = n
    ide.activeControl = pal.tree
    ide.pressKey(keyEnter)
    check pal.picked == ""

  test "a selected container receives the component":
    let ed = ide.activeEditor
    check ide.dropComponent("Panel")          # selected after the drop
    let panel = Container(ed.designedForm.children[1])
    check panel.name == "Panel1"
    check ide.dropComponent("Label")
    check panel.children.len == 1
    check panel.children[0].name == "Label1"
    ed.designer.select(ed.designedForm.children[0])   # Button1, in the form
    check ide.dropComponent("CheckBox")
    check panel.children.len == 1
    check ed.designedForm.children.len == 3

  test "a non-visual class becomes a tile":
    check ide.dropComponent("Timer")
    ide.saveAll()
    check "(object :Timer1 Timer" in readFile(ide.project.dir / "unit1.nif")

  test "new palette components are saved with their imports and preview together":
    let ed = ide.activeEditor
    let names = ["OpenDialog", "SaveDialog", "SelectFolderDialog", "ColorDialog",
                 "FontDialog", "TrayIcon", "ColorPicker", "ColorSwatchGrid",
                 "TabControl", "FlowPanel", "GridPanel", "Frame", "DiffView",
                 "FindBar", "ObjectInspector", "DockSite", "DockPanel"]
    for name in names:
      if name != "DockPanel": ed.designer.select(ed.designedForm.children[0])
      check ide.dropComponent(name)
    ide.saveAll()
    let text = readFile(ide.project.dir / "unit1.nif")
    let code = readFile(ide.project.dir / "unit1.nim")
    for name in names:
      checkpoint name
      check "(object :" & name & "1 " & name in text
      check moduleOf(name) in code
    let preview = ed.newPreviewForm()
    check preview.children[^1] of DockSite
    check DockSite(preview.children[^1]).panels.len == 1
    preview.free()

  test "keyboard placement respects docking and active pages":
    let ed = ide.activeEditor
    ed.designer.select(ed.designedForm.children[0])
    check not ide.dropComponent("DockPanel")
    check ide.dropComponent("PageControl")
    let pages = PageControl(ed.selection[0])
    check not ide.dropComponent("Button")
    let first = newTabSheet(pages, "First")
    first.name = "FirstPage"
    let second = newTabSheet(pages, "Second")
    second.name = "SecondPage"
    pages.activePage = second
    check ide.dropComponent("Button")
    check Control(ed.selection[0]).parent == second

  test "inspector follows a reference in both directions":
    let ed = ide.activeEditor
    let button = Button(ed.selection[0])
    check ide.dropComponent("ImageList")
    let icons = ImageList(ed.selection[0])
    button.images = icons
    ed.selectComponent(button)
    let pm = ide.inspector.popupMenu
    ide.inspector.onContextMenu(ide.inspector, "images", pointF(0, 0))
    pm.onPopup(pm)
    check pm.items[2].visible
    pm.items[2].click()
    check ed.selection[0] == icons
    pm.onPopup(pm)
    check pm.items[3].visible
    pm.items[3][0].click()
    check ed.selection[0] == button

  test "insert a frame copy keeps internal links and uses fresh names":
    let ed = ide.activeEditor
    ed.designer.select(ed.designedForm.children[0])
    check ide.dropComponent("Frame")
    let original = Frame(ed.selection[0])
    check ide.dropComponent("Edit")
    let field = Edit(ed.selection[0])
    check ide.dropComponent("Label")
    Label(ed.selection[0]).focusControl = field
    ed.designer.select(ed.designedForm.children[0])
    check ed.insertFrameCopy(ed, original)
    let copied = Frame(ed.selection[0])
    check copied != original and copied.name != original.name
    check copied.children.len == 2
    check Label(copied.children[1]).focusControl == copied.children[0]
    check ed.designer.undo()
    check copied.parent == nil

  test "toolbar context menu adds a linked button from an action":
    let ed = ide.activeEditor
    check ide.dropComponent("ActionList")
    let actions = ActionList(ed.selection[0])
    let save = newAction(actions, "&Save")
    save.name = "SaveCommand"
    ed.designer.select(ed.designedForm.children[0])
    check ide.dropComponent("ToolBar")
    let bar = ToolBar(ed.selection[0])
    let menu = ide.designerMenu
    menu.onPopup(menu)
    var found = false
    for entry in menu.items:
      if entry.caption == "Add button from action":
        check entry.visible
        for item in entry:
          if item.caption == save.name:
            item.click()
            found = true
            break
    check found
    check ed.selection[0] of ToolButton
    let button = ToolButton(ed.selection[0])
    check button.parent == bar and button.action == save
    check button.caption == "Save"
    check "(action SaveCommand)" in ed.designNfmText
