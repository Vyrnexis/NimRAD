## Makes the pictures of README.md, docs/user-guide.md and docs/tutorial.md.
##
##     SDL_VIDEO_DRIVER=offscreen SDL_RENDER_DRIVER=software \
##       nim c -r scripts/docshots.nim docs/images
##
## The IDE is driven headless through simulated mouse and keyboard events (the
## helpers of `src/ide/session.nim`); nothing opens a window.

import std/[os, strutils]
import nimvcl
import nimvcl/dsl/props
import nimvcl/controls/inspector
import ../src/ide/[mainform, session, uniteditor, palette, messagespanel]

proc compName(ed: UnitEditor, cls: string): Component =
  for (c, _) in ed.componentTree:
    if c.name == cls: return c

proc placeIn(ide: IdeForm, ed: UnitEditor, parent: Container, cls: string, x, y: float) =
  ide.palette.clearFilter()
  ide.palette.focusFilter()
  ide.typeText cls
  ide.click ide.palette.buttonRect(cls).center
  ide.click parent.clientToForm(pointF(x, y))
  ide.palette.clearFilter()

proc place(ide: IdeForm, ed: UnitEditor, cls: string, x, y: float) =
  ide.placeIn(ed, ed.designedForm, cls, x, y)

proc pick(ide: IdeForm, ed: UnitEditor, name: string) =
  ed.designer.select(Control(ed.compName(name)))
  ide.settle

proc setp(ide: IdeForm, prop: string, v: PropValue) =
  doAssert ide.inspector.setValue(prop, v), "cannot set " & prop
  ide.settle

proc shot(ide: IdeForm, dir, name: string) =
  ide.shoot(dir / (name & ".png"))
  echo "wrote ", dir / (name & ".png")

proc main() =
  let dir = if paramCount() >= 1: paramStr(1) else: "docs/images"
  createDir dir
  let work = getTempDir() / ("nimrad-docshots-" & $getCurrentProcessId())
  removeDir work
  createDir work
  putEnv("XDG_CONFIG_HOME", work)       # locks and histories: not among the user's own
  Application.init()
  let ide = newIdeForm(settingsFile = work / "settings.json")
  ide.showWindow(1360, 860)
  ide.settings.editorFontSize = 15

  # ------------------------------------------------------------ tutorial (Quick Notes)
  doAssert ide.newApplication(work / "QuickNotes", "QuickNotes")
  var ed = ide.activeEditor
  ed.designer.select(ed.designedForm)
  ide.settle
  ide.setp "caption", pvString("Quick Notes")
  ide.setp "width", pvInt(640)
  ide.setp "height", pvInt(440)

  ide.place ed, "Panel", 20, 20
  ide.pick ed, "Panel1"
  ide.setp "align", pvEnum(ord(alTop))
  ide.setp "height", pvInt(44)
  ide.setp "caption", pvString("")

  let topBar = Container(ed.compName("Panel1"))
  ide.placeIn ed, topBar, "Edit", 8, 8
  ide.pick ed, "Edit1"
  ide.setp "left", pvInt(8)
  ide.setp "top", pvInt(8)
  ide.setp "width", pvInt(240)
  ide.setp "text", pvString("")

  ide.placeIn ed, topBar, "Button", 256, 8
  ide.pick ed, "Button1"
  ide.setp "left", pvInt(256)
  ide.setp "top", pvInt(8)
  ide.setp "width", pvInt(96)
  ide.setp "height", pvInt(28)
  ide.setp "caption", pvString("&Add Note")

  ide.placeIn ed, topBar, "Button", 360, 8
  ide.pick ed, "Button2"
  ide.setp "left", pvInt(360)
  ide.setp "top", pvInt(8)
  ide.setp "width", pvInt(80)
  ide.setp "height", pvInt(28)
  ide.setp "caption", pvString("&Delete")

  ide.placeIn ed, topBar, "ToggleSwitch", 520, 10
  ide.pick ed, "ToggleSwitch1"
  ide.setp "left", pvInt(540)
  ide.setp "top", pvInt(10)
  ide.setp "caption", pvString("Dark")

  ide.place ed, "StatusBar", 20, 400
  ide.pick ed, "StatusBar1"
  ide.setp "simpleText", pvString("0 notes")

  ide.place ed, "ListBox", 20, 100
  ide.pick ed, "ListBox1"
  ide.setp "align", pvEnum(ord(alLeft))
  ide.setp "width", pvInt(180)

  ide.place ed, "Splitter", 210, 100
  ide.pick ed, "Splitter1"
  ide.setp "align", pvEnum(ord(alLeft))

  ide.place ed, "Memo", 260, 100
  ide.pick ed, "Memo1"
  ide.setp "align", pvEnum(ord(alClient))

  ide.pick ed, "Button1"
  ide.shot dir, "tutorial-1-properties"

  # Wire handlers and write the Quick Notes logic
  ide.doubleClick Control(ed.compName("Button1")).controlCenter
  ed.showDesigner()
  ide.doubleClick Control(ed.compName("Button2")).controlCenter
  ed.showDesigner()
  ide.doubleClick Control(ed.compName("ListBox1")).controlCenter
  ed.showDesigner()
  ide.doubleClick Control(ed.compName("Memo1")).controlCenter
  ed.showDesigner()
  ide.doubleClick Control(ed.compName("ToggleSwitch1")).controlCenter

  ed.showCode()
  ed.code.text = """{.push warning[UnusedImport]: off.}
import std/strutils
import nimvcl/prelude
import nimvcl/dsl/formload
# nimrad: imports begin
import nimvcl/controls/panel
import nimvcl/controls/edit
import nimvcl/controls/button
import nimvcl/controls/toggleswitch
import nimvcl/controls/statusbar
import nimvcl/controls/listbox
import nimvcl/controls/splitter
import nimvcl/controls/memo
# nimrad: imports end
{.pop.}

loadForm Form1, "unit1.nif"

var noteBodies: seq[string]

proc updateStatus(self: Form1) =
  let n = noteBodies.len
  self.StatusBar1.simpleText = $n & (if n == 1: " note" else: " notes")

proc Button1Click(self: Form1, sender: Control) =
  let title = self.Edit1.text.strip()
  if title.len == 0: return
  self.ListBox1.add(title)
  noteBodies.add ""
  self.ListBox1.itemIndex = noteBodies.high
  self.Memo1.text = ""
  self.Edit1.text = ""
  self.updateStatus()

proc Button2Click(self: Form1, sender: Control) =
  let i = self.ListBox1.itemIndex
  if i < 0 or i >= noteBodies.len: return
  self.ListBox1.delete(i)
  noteBodies.delete(i)
  self.Memo1.text = if self.ListBox1.itemIndex >= 0: noteBodies[self.ListBox1.itemIndex] else: ""
  self.updateStatus()

proc ListBox1Change(self: Form1, sender: Control) =
  let i = self.ListBox1.itemIndex
  self.Memo1.text = if i >= 0 and i < noteBodies.len: noteBodies[i] else: ""

proc Memo1Change(self: Form1, sender: Control) =
  let i = self.ListBox1.itemIndex
  if i >= 0 and i < noteBodies.len:
    noteBodies[i] = self.Memo1.text

proc ToggleSwitch1Change(self: Form1, sender: Control) =
  Application.theme = if self.ToggleSwitch1.checked: themeDark() else: themeLight()
"""
  ed.code.modified = true
  ed.code.gotoLine(18, 0)
  ide.settle

  # Compile Quick Notes and verify it builds cleanly
  doAssert ide.compile() and ide.waitIdle(180) and ide.lastBuildOk,
    "QuickNotes failed to compile:\n" & ide.messages.output.text
  ide.shot dir, "tutorial-3-built"

  # Code editor screenshots with popular syntax themes (Catppuccin Mocha & One Dark)
  ide.setDark(true)
  ide.settings.colorScheme = "catppuccin-mocha"
  ide.applyEditorOptions(ed)
  ide.shot dir, "ide-code-catppuccin"
  ide.shot dir, "tutorial-2-code"

  ide.settings.colorScheme = "one-dark"
  ide.applyEditorOptions(ed)
  ide.shot dir, "ide-code-onedark"

  ide.settings.colorScheme = "default"
  ide.setDark(false)
  ide.applyEditorOptions(ed)

  # The running Quick Notes program in its own window
  let app = newForm(nil, 640, 440)
  app.caption = "Quick Notes"
  app.position = poScreenCenter
  let bar = newPanel(app, "", 0, 0, 640, 44)
  bar.align = alTop
  let titleEdit = newEdit(bar, "", 8, 8, 240, 28)
  titleEdit.text = "Meeting notes"
  discard newButton(bar, "&Add Note", 256, 8, 96, 28)
  discard newButton(bar, "&Delete", 360, 8, 80, 28)
  discard newToggleSwitch(bar, "Dark", false, 540, 10)
  let sb = newStatusBar(app, "3 notes")
  discard sb
  let lb = newListBox(app, 0, 0, 180, 300)
  lb.align = alLeft
  lb.add("Welcome to NimRAD")
  lb.add("Release checklist")
  lb.add("Weekend ideas")
  lb.itemIndex = 0
  let sp = newSplitter(app)
  sp.align = alLeft
  let memo = newMemo(app, "", 0, 0, 300, 300)
  memo.align = alClient
  memo.text = "Quick Notes built with NimRAD + nimvcl!\n\n" &
              "- Resizable split layout (Panel, ListBox, Splitter, Memo, StatusBar)\n" &
              "- Zero layout code: driven by align properties\n" &
              "- Toggle Dark mode live with the switch above"
  app.show()
  app.syncMetrics()
  discard app.paintIfDirty()
  Application.paintForms()
  doAssert screenshotWithPopups(app, dir / "tutorial-4-running.png")
  echo "wrote ", dir / "tutorial-4-running.png"
  app.freeWindow()

  # ------------------------------------------------------------ README
  doAssert ide.newApplication(work / "Colours", "Colours")
  ed = ide.activeEditor
  ide.place ed, "Panel", 24, 24
  ide.pick ed, "Panel1"
  ide.setp "width", pvInt(330)
  ide.setp "height", pvInt(150)
  ide.setp "color", pvColor(hex"#2f6f9f")
  ide.place ed, "Label", 400, 30
  ide.place ed, "Label", 400, 70
  ide.place ed, "Edit", 400, 110
  ide.place ed, "Button", 400, 160
  ide.pick ed, "Label1"
  ide.setp "caption", pvString("Red caption")
  ide.inspector.setExpanded("font", true)
  ide.setp "font.color", pvColor(hex"#c0392b")
  ide.pick ed, "Label2"
  ide.setp "caption", pvString("Green caption")
  ide.setp "font.color", pvColor(hex"#1e8449")
  ide.pick ed, "Button1"
  ide.setp "caption", pvString("OK")
  ide.setp "color", pvColor(hex"#f5b041")
  ide.pick ed, "Panel1"
  ide.shot dir, "ide-designer"

  ide.setDark(true)
  ide.shot dir, "ide-dark"
  ide.setDark(false)

  # palette search
  ide.palette.focusFilter()
  ide.typeText "grid"
  ide.shot dir, "ide-palette-search"
  ide.palette.clearFilter()

  # an inherited form
  ide.saveAll()
  doAssert ide.newInheritedForm("unit1") != nil
  ed = ide.activeEditor
  ide.place ed, "CheckBox", 400, 220
  ide.pick ed, "Button1"
  ide.shot dir, "ide-inherited"

  # code and a successful build
  ed = ide.openUnit("unit1")
  ide.pick ed, "Button1"
  ide.doubleClick Control(ed.compName("Button1")).controlCenter
  ide.activeControl = ed.code
  let ln = ed.code.caretPos.line
  let ll = ed.code.lineAt(ln)
  ed.code.select((ln, ll.len - ll.strip(trailing = false).len), (ln, ll.len))
  ide.typeText "self.Label1.caption = \"Clicked\""
  doAssert ide.compile() and ide.waitIdle(180) and ide.lastBuildOk
  ide.shot dir, "ide-code-build"

  # a compile error and the jump to it
  ed.showCode()
  ide.activeControl = ed.code
  ed.code.caretPos = (ed.code.lineCount - 1, 0)
  ide.typeText "\nlet broken: int = \"oops\"\n"
  doAssert ide.compile() and ide.waitIdle(180)
  ide.shot dir, "ide-compile-error"

  Application.shutdown()
  removeDir work

main()
