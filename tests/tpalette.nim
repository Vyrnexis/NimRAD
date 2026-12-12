## The Tool Palette: the dock panel with its category tree, the filter edit,
## the keyboard (Down / Up / Enter / Esc, the shortcut) and the drop onto the
## form.
import std/[unittest, os, strutils, json, exitprocs]
import nimvcl
import ide/[mainform, session, palette, actions, uniteditor, project]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

let root = getTempDir() / ("nimrad-palette-" & $getCurrentProcessId())
removeDir root
createDir root
addExitProc(proc() = removeDir root)   # also when a check fails or the run aborts

Application.init()
let ide = newIdeForm(settingsFile = root / "settings.json")
ide.settings.newFormFormat = "nfm"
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
    check topNames() == @["Standard", "Additional", "Views", "System"]
    check pal.tree.items.top(0).expanded
    check pal.matches == pal.classes
    check "Button" in pal.matches
    check pal.tree.items.top(0).child(0).text == "Label"
    check pal.tree.items.top(0).child(0).imageIndex >= 0     # the class icon

  test "typing filters across all categories, case-insensitive":
    filterWith "BUT"
    check pal.filtering
    check topNames() == @["Standard"]
    check pal.tree.selected.text == "Button"                 # the first match is selected
    check pal.matches == @["Button", "RadioButton"]
    filterWith "grid"
    check pal.matches == @["StringGrid", "DrawGrid"]       # from the Additional tab
    filterWith "timer"
    check pal.matches == @["Timer"]                        # from the System tab
    filterWith "zzz"
    check pal.matches.len == 0

  test "a word that is not in the class name finds the class":
    filterWith "tabs"
    check pal.matches == @["PageControl"]
    filterWith "multiline"
    check pal.matches == @["Memo"]
    filterWith "interval"
    check pal.matches == @["Timer"]
    filterWith "text box"
    check pal.matches == @["Edit", "Memo"]
    pal.clearFilter()

  test "camel-hump queries match component classes and rank cleanly":
    filterWith "sg"
    check pal.matches == @["StringGrid"]
    filterWith "lv"
    check pal.matches == @["ListView"]
    filterWith "cb"
    check pal.matches == @["CheckBox", "ComboBox"]
    filterWith "box"
    check pal.matches[0] == "CheckBox"         # substring in name ranks above keyword alias ("Edit")
    pal.clearFilter()

  test "clearing brings the whole tree back":
    filterWith "label"
    check pal.matches == @["Label"]
    check topNames() == @["Standard"]
    pal.clearFilter()
    ide.settle
    check not pal.filtering
    check topNames().len == 4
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
    check topNames().len == 4
    check ide.activeControl == nil

  test "Enter drops the highlighted component onto the form; the .nfm has it":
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
    check "object Button1: Button" in readFile(ide.project.dir / "unit1.nfm")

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
    other.settings.newFormFormat = "nfm"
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
    check "object Timer1: Timer" in readFile(ide.project.dir / "unit1.nfm")
