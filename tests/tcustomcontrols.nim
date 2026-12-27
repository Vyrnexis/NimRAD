## Component classes of the user's own in the form designer (stand-ins), Lock
## Controls and Show Tab Order.
import std/[unittest, os, strutils, sequtils]
import nimvcl
import nimvcl/dsl/[props, props_std, nfmsyntax, nifform]
import ide/[project, uniteditor, mainform, actions, ideconfig, session]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

let root = expandFilename(getTempDir()) / ("nimrad-custom-" & $getCurrentProcessId())
removeDir root
createDir root

Application.init()
let ide = newIdeForm(settingsFile = root / "settings.json", diskCheckDelay = 0.0)
ide.showWindow(1200, 800)
var errors: seq[string]
ide.showError = proc(text: string) = errors.add text
ide.askSave = proc(unitName: string): SaveChoice = scDiscard

const badgeUnit = """## badge
import nimvcl

type
  Badge* = ref object of Panel
  Badge2* = ref object of Badge
  Pinger* = ref object of Timer
"""

# `level`, `target`, `onLevelUp` and `mode` are only the user's classes'
const form = """(.nif27)
(form :Form1 Form
  (width 640)
  (height 480)
  (caption "Form1")
  (object :Badge1 Badge
    (left 10)
    (top 10)
    (width 80)
    (height 30)
    (level 3)
    (target Label1)
    (onLevelUp Badge1Click))
  (object :Badge2a Badge2
    (left 10)
    (top 60)
    (width 80)
    (height 30)
    (enabled true)
    (mode mFast))
  (object :Label1 Label
    (left 10)
    (top 120)
    (width 80)
    (height 20)
    (caption "Label1"))
  (object :Pinger1 Pinger
    (designLeft 200)
    (designTop 300)
    (every 5))
  (object :Gauge1 Gauge
    (designLeft 260)
    (designTop 300)
    (range 7))
  (object :Spin1 SpinEdit
    (left 200)
    (top 10)
    (width 90)
    (height 28))
  (object :Button1 Button
    (left 200)
    (top 120)
    (width 96)
    (height 32)
    (caption "One")))
"""

proc newBadgeProject(name: string, nfm = form, unit = badgeUnit): string =
  ## The `.nimproj` of a project whose unit1 has the form `nfm`.
  let p = newApplicationProject(root / name, name)
  writeFile(p.dir / "badge.nim", unit)
  discard p.addUnit("badge", "badge.nim")
  p.classImports = @[("Gauge", "gauges")]
  p.save()
  writeFile(p.dir / "unit1.nif", nfm)
  p.filePath

proc node(path, name: string): NfmNode =
  for n in walk(parseFormText(readFile(path), path)):
    if n.name == name: return n

proc said(path, name: string): seq[string] =
  ## Everything the file says of the object `name`, order aside.
  let n = node(path, name)
  result = @[]
  if n == nil: return
  result.add n.className
  for p in n.props: result.add p.name & " " & $p.value.kind & " " & p.value.text & p.value.items.join(",")

proc comp(ed: UnitEditor, name: string): Component =
  for (c, _) in ed.componentTree:
    if c.name == name: return c

proc open(path: string): UnitEditor =
  doAssert ide.openProject(path), errors.join("\n")
  result = ide.openUnit("unit1")
  doAssert result != nil
  ide.sync()

proc set(ed: UnitEditor, name, prop: string, value: PropValue) =
  ed.designer.setProp(Obj(ed.comp(name)), prop, value)

proc reopen(ed: UnitEditor): UnitEditor =
  doAssert ide.closeEditor(ed, promptSave = false)
  result = ide.openUnit("unit1")
  ide.sync()

proc asSet(s: seq[string]): seq[string] =
  result = s
  for i in 1 ..< result.len:            # insertion sort: no import for this
    var j = i
    while j > 0 and result[j] < result[j - 1]:
      swap result[j], result[j - 1]
      dec j

let custom = ["Badge1", "Badge2a", "Pinger1", "Gauge1"]

suite "component classes of the user's own":
  test "the designer shows them, with the base of the declaration":
    let ed = open(newBadgeProject("shows"))
    check ed.loadError == "" and ed.hasDesigner
    for (name, cls, base) in [("Badge1", "Badge", "Panel"), ("Badge2a", "Badge2", "Panel"),
                              ("Pinger1", "Pinger", "Timer"), ("Gauge1", "Gauge", "Notifier")]:
      let ci = classOf(Obj(ed.comp(name)))
      check ci.name == cls and ci.parent.name == base

  test "saving after another change keeps everything they say":
    let proj = newBadgeProject("keeps")
    let dir = proj.parentDir
    let before = custom.mapIt(said(dir / "unit1.nif", it).asSet)
    var ed = open(proj)
    ed.set("Button1", "caption", pvString("Two"))
    ed.save()
    check "(caption \"Two\")" in readFile(dir / "unit1.nif")
    check custom.mapIt(said(dir / "unit1.nif", it).asSet) == before
    let text = readFile(dir / "badge.nim")
    check text == badgeUnit
    check "import badge\n" in ed.code.text and "import gauges\n" in ed.code.text
    # a second round through the designer changes nothing
    let saved = readFile(dir / "unit1.nif")
    ed = ed.reopen()
    ed.set("Button1", "caption", pvString("Three"))
    ed.save()
    check readFile(dir / "unit1.nif") == saved.replace("\"Two\"", "\"Three\"")

  test "a handler that only an event of the user's class names is kept":
    let proj = newBadgeProject("handlers")
    let ed = open(proj)
    let d = ed.designer
    d.onDoubleClick(d, Control(ed.comp("Badge1")))       # onClick Badge1Click, a stub
    d.onDoubleClick(d, Control(ed.comp("Button1")))      # Button1Click, a stub
    check "proc Badge1Click(" in ed.code.text and "proc Button1Click(" in ed.code.text
    ed.save()
    check "proc Badge1Click(" in ed.code.text
    check "proc Button1Click(" notin ed.code.text
    check "(onClick Badge1Click)" in readFile(proj.parentDir / "unit1.nif")

  test "naming another handler leaves the one the user's event names":
    let proj = newBadgeProject("renamehandler")
    let ed = open(proj)
    let d = ed.designer
    d.onDoubleClick(d, Control(ed.comp("Badge1")))
    ed.set("Badge1", "onClick", pvEvent("Other"))
    check "proc Badge1Click(" in ed.code.text and "proc Other(" in ed.code.text

  test "renaming a component follows a property of the user's class, undo too":
    let proj = newBadgeProject("rename")
    let ed = open(proj)
    ed.set("Label1", "name", pvString("Title1"))
    check "(target Title1)" in ed.designNfmText
    check "also in Badge1.target" in ide.status.panels[ord spMessage].text
    check ed.undo()
    check "(target Label1)" in ed.designNfmText
    check ed.redo()
    ed.save()
    check "(target Title1)" in readFile(proj.parentDir / "unit1.nif")

  test "copy and paste keeps the user's properties and drops the events":
    let proj = newBadgeProject("paste")
    let ed = open(proj)
    ed.designer.select(Control(ed.comp("Badge1")))
    check ed.copySelection()
    check ed.paste()
    ed.save()
    var copies: seq[seq[string]]
    for n in walk(parseFormText(readFile(proj.parentDir / "unit1.nif"))):
      if n.className == "Badge" and n.name != "Badge1":
        copies.add n.props.mapIt(it.name)
    check copies.len == 1
    check "level" in copies[0] and "target" in copies[0] and "onLevelUp" notin copies[0]

  test "the form text view builds them too":
    let ed = open(newBadgeProject("textview"))
    check ed.viewFormAsText()
    check ed.viewFormAsForm()
    check ed.hasDesigner and classOf(Obj(ed.comp("Badge1"))).name == "Badge"

  test "a class nothing declares is still an error":
    let ed = open(newBadgeProject("typo", form.replace("Badge1 Badge\n", "Badge1 Bagde\n")))
    check not ed.hasDesigner and "unknown class `Bagde`" in ed.loadError

  test "a changed parent is used the next time":
    let proj = newBadgeProject("parent")
    var ed = open(proj)
    check classOf(Obj(ed.comp("Badge1"))).parent.name == "Panel"
    writeFile(proj.parentDir / "badge.nim",
              badgeUnit.replace("Badge* = ref object of Panel",
                                "Badge* = ref object of nimvcl.GroupBox"))
    ed = ed.reopen()
    check classOf(Obj(ed.comp("Badge1"))).parent.name == "GroupBox"
    check classOf(Obj(ed.comp("Badge2a"))).parent.name == "GroupBox"

  test "another project forgets them":
    discard open(newBadgeProject("first"))
    check classByName("Badge") != nil
    check ide.openProject(newApplicationProject(root / "second", "second").filePath)
    check classByName("Badge") == nil

  test "an inherited form keeps what it and its ancestor say":
    let proj = newBadgeProject("inherit")
    let dir = proj.parentDir
    check ide.openProject(proj)
    let e2 = ide.newInheritedForm("unit1")
    check e2 != nil
    let unit2 = e2.unitName
    let child = dir / unit2 & ".nif"
    check ide.closeEditor(e2, promptSave = false)
    writeFile(child, readFile(child).strip[0 ..< ^1] &
              "\n  (inherited :Badge1 Badge (level 9) (width 90)))\n")
    let parent = readFile(dir / "unit1.nif")
    var ed = ide.openUnit(unit2)
    ide.sync()
    check ed.loadError == "" and ed.hasDesigner
    ed.set("Button1", "caption", pvString("Child"))
    ed.save()
    let own = said(child, "Badge1")
    check "level nvInt 9" in own and "width nvInt 90" in own and own.len == 3
    check said(child, "Badge2a").len == 0        # nothing of it differs
    check readFile(dir / "unit1.nif") == parent
    # Revert to Inherited takes the property out of the file again
    check ed.revertProperty(ed.comp("Badge1"), "width")
    ed.save()
    check "width" notin readFile(child)
    check "(level 9)" in readFile(child)

suite "Lock Controls":
  test "one switch for every designer, remembered, and nothing moves":
    let ed = open(newBadgeProject("lock"))
    let b = Control(ed.comp("Button1"))
    ed.designer.select(@[b, Control(ed.comp("Label1"))])
    ide.sync()
    check ide.acts[aAlignDlg].enabled and ide.acts[aAlignLefts].enabled
    check not ide.acts[aLockControls].checked
    check ide.acts[aLockControls].execute()
    ide.sync()
    check ide.acts[aLockControls].checked and ed.designer.locked
    check ide.status.panels[ord spMessage].text == "Controls are locked"
    check loadSettings(root / "settings.json").lockControls
    for id in [aAlignDlg, aSizeDlg, aAnchorEditor, aAlignLefts, aAlignTops, aCenterH, aCenterV]:
      check not ide.acts[id].enabled
    check ide.acts[aBringToFront].enabled
    let was = b.boundsRect
    ed.designer.nudge(8, 8)
    check b.boundsRect == was
    check ed.reopen().designer.locked                  # a designer opened later
    check ide.acts[aLockControls].execute()
    check not ide.activeEditor.designer.locked

suite "Show Tab Order":
  test "the action follows the designer and ends when it is left":
    let ed = open(newBadgeProject("taborder"))
    ed.showDesigner()
    ide.sync()
    let act = ide.acts[aTabOrderBadges]
    check act.enabled and not act.checked
    check act.execute()
    ide.sync()
    check ed.designer.tabOrderMode and act.checked
    check "Esc ends" in ide.status.panels[ord spMessage].text
    ed.designer.tabOrderMode = false                    # what Esc does
    ide.sync()
    check not act.checked and ide.status.panels[ord spMessage].text == ""
    check act.execute()
    ed.showCode()
    ide.sync()
    check not ed.designer.tabOrderMode and not act.checked and not act.enabled

  test "the Tab Order dialog lists composite controls":
    let ed = open(newBadgeProject("spin"))
    ed.designer.select(Control(ed.comp("Button1")))
    check ed.tabControls.anyIt(it.name == "Spin1")

removeDir root
