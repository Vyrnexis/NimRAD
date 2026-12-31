## Headless tests for W2.2: Form Designer right-click context menu (`ide.designerMenu`).
import std/[unittest, os, strutils]
import nimvcl
import nimvcl/dsl/props
import ide/[mainform, project, uniteditor, actions, session]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

let root = expandFilename(getTempDir()) / ("nimrad-designermenu-" & $getCurrentProcessId())
removeDir root
createDir root

Application.init()
let ide = newIdeForm(settingsFile = root / "settings.json", diskCheckDelay = 0.0)
ide.showWindow(1200, 800)

var errors: seq[string]
ide.showError = proc(text: string) = errors.add text
ide.askSave = proc(unitName: string): SaveChoice = scDiscard

proc menuItemFor(pm: PopupMenu, act: Action): MenuItem =
  for it in pm.items:
    if it.action == act: return it

proc rightClick(f: Form, p: PointF) =
  discard f.paintIfDirty()
  Application.dispatch(PlatformEvent(kind: ekMouseDown, windowId: f.win.id,
                                     x: p.x, y: p.y, button: mbRight, clicks: 1))
  Application.dispatch(PlatformEvent(kind: ekMouseUp, windowId: f.win.id,
                                     x: p.x, y: p.y, button: mbRight, clicks: 1))

proc centerInForm(c: Control): PointF =
  let o = c.formOrigin
  pointF(o.x + c.width / 2, o.y + c.height / 2)

suite "form designer context menu":
  test "designerMenu is built with expected actions, separators and icons":
    check ide.designerMenu != nil
    check ide.designerMenu.images == ide.ideIcons
    let expected = [
      (false, aCut), (false, aCopy), (false, aPaste), (false, aDelete),
      (true, aCut),
      (false, aBringToFront), (false, aSendToBack),
      (true, aCut),
      (false, aAlignDlg), (false, aSizeDlg), (false, aTabOrder), (false, aTabOrderBadges),
      (false, aLockControls), (false, aAnchorEditor), (false, aDesignerPreview),
      (true, aCut),
      (false, aRevertComponent), (false, aInsertFrame), (false, aOpenSourceFrame),
      (true, aCut),
      (false, aToggleView), (false, aViewFormAsText),
    ]
    check ide.designerMenu.items.count == expected.len + 3
    for i, e in expected:
      let it = ide.designerMenu.items[i]
      if e[0]:
        check it.isSeparator
      else:
        check not it.isSeparator
        check it.action == ide.acts[e[1]]
    check ide.designerMenu.items[expected.len].isSeparator
    check ide.designerMenu.items[expected.len + 1].caption == "Insert frame copy"
    check ide.designerMenu.items[expected.len + 2].caption == "Add button from action"

  test "attached to open form designedForm and survives a form file reload":
    check ide.newApplication(root / "Proj", "Proj")
    let ed = ide.openUnit("unit1")
    check ed != nil and ed.isForm and ed.hasDesigner
    check ed.designedForm != nil
    check ed.designedForm.popupMenu == ide.designerMenu
    let oldBody = ed.designedForm
    let oldGen = ed.designGen

    # Modify the form file on disk and reload
    let nfmPath = ide.project.nfmPathOf(ide.project.units[ide.project.findUnit("unit1")])
    let nfm = readFile(nfmPath)
    let at = nfm.rfind(")")
    check at > 0
    writeFile(nfmPath, nfm[0 ..< at] &
              "\n  (object :Button1 Button (left 24) (top 24) (width 96) (height 32) (caption \"One\"))" &
              "\n  (object :Button2 Button (left 180) (top 24) (width 96) (height 32) (caption \"Two\"))" &
              nfm[at .. ^1])
    check ed.reloadFromDisk(nim = false, nfm = true)
    check ed.designGen > oldGen
    check ed.designedForm != oldBody
    check ed.designedForm.popupMenu == ide.designerMenu
    check oldBody.popupMenu == nil

  test "onPopup updates action states for form-only, single, and multi-selection":
    let ed = ide.openUnit("unit1")
    ed.showDesigner()
    var b1, b2: Control
    for c in ed.designedForm.children:
      if c.name == "Button1": b1 = c
      elif c.name == "Button2": b2 = c
    check b1 != nil and b2 != nil

    # 1. Form-only selection
    ed.designer.select(Control(ed.designedForm))
    ide.designerMenu.onPopup(ide.designerMenu)
    for id in [aCut, aCopy, aDelete, aBringToFront, aSendToBack, aAlignDlg, aSizeDlg, aRevertComponent]:
      check not ide.acts[id].enabled
      check not menuItemFor(ide.designerMenu, ide.acts[id]).enabled
    for id in [aPaste, aTabOrder, aDesignerPreview, aToggleView]:
      check ide.acts[id].enabled
      check menuItemFor(ide.designerMenu, ide.acts[id]).enabled

    # 2. Single-component selection
    ed.designer.select(b1)
    ide.designerMenu.onPopup(ide.designerMenu)
    for id in [aCut, aCopy, aPaste, aDelete, aBringToFront, aSendToBack, aAlignDlg, aSizeDlg, aTabOrder, aDesignerPreview, aToggleView]:
      check ide.acts[id].enabled
      check menuItemFor(ide.designerMenu, ide.acts[id]).enabled
    check not ide.acts[aRevertComponent].enabled

    # 3. Multi-selection
    ed.designer.select(@[b1, b2])
    ide.designerMenu.onPopup(ide.designerMenu)
    for id in [aCut, aCopy, aPaste, aDelete, aBringToFront, aSendToBack, aAlignDlg, aSizeDlg, aTabOrder, aDesignerPreview, aToggleView]:
      check ide.acts[id].enabled
      check menuItemFor(ide.designerMenu, ide.acts[id]).enabled
    check not ide.acts[aRevertComponent].enabled

  test "inherited form keeps designerMenu across rebase and enables aRevertComponent":
    let baseEd = ide.openUnit("unit1")
    baseEd.save()
    ide.pickItem = proc(title: string, items: seq[string], selected: int): int = 0
    let inh = ide.newInheritedForm()
    check inh != nil and inh.isForm and inh.isInherited
    check inh.designedForm.popupMenu == ide.designerMenu

    # Rebase on ancestor still keeps designerMenu attached
    let genBefore = inh.designGen
    check inh.rebaseOnAncestor()
    check inh.designGen > genBefore
    check inh.designedForm.popupMenu == ide.designerMenu

    var inhB1, inhB2: Control
    for c in inh.designedForm.children:
      if c.name == "Button1": inhB1 = c
      elif c.name == "Button2": inhB2 = c
    check inhB1 != nil and inhB2 != nil

    # Override a property on inherited Button1 -> aRevertComponent enabled for single sel, disabled for multi-sel
    setProp(Obj(inhB1), "caption", pvString("Changed"))
    inh.designer.select(inhB1)
    ide.designerMenu.onPopup(ide.designerMenu)
    check ide.acts[aRevertComponent].enabled
    check menuItemFor(ide.designerMenu, ide.acts[aRevertComponent]).enabled

    inh.designer.select(@[inhB1, inhB2])
    ide.designerMenu.onPopup(ide.designerMenu)
    check not ide.acts[aRevertComponent].enabled

    check ide.closeEditor(inh, promptSave = false)

  test "right-click opens designerMenu and clicking items works end-to-end":
    let ed = ide.openUnit("unit1")
    ed.showDesigner()
    discard ide.paintIfDirty()
    var b1, b2: Control
    for c in ed.designedForm.children:
      if c.name == "Button1": b1 = c
      elif c.name == "Button2": b2 = c
    check b1 != nil and b2 != nil

    # Start with form selected, then right-click Button1
    ed.designer.select(Control(ed.designedForm))
    ide.rightClick(b1.centerInForm)
    check ed.designer.selection == @[b1]
    check ide.acts[aBringToFront].enabled
    check ide.acts[aDelete].enabled
    ide.designerMenu.close()

    # Click Bring to Front -> Button1 becomes the last (topmost) child
    check ed.designedForm.children[^1] == b2
    menuItemFor(ide.designerMenu, ide.acts[aBringToFront]).click()
    check ed.designedForm.children[^1] == b1

    # Click Send to Back -> Button1 becomes the first (bottommost) child
    menuItemFor(ide.designerMenu, ide.acts[aSendToBack]).click()
    check ed.designedForm.children[0] == b1

    # Click Delete -> Button1 is removed
    let countBefore = ed.designedForm.children.len
    menuItemFor(ide.designerMenu, ide.acts[aDelete]).click()
    check ed.designedForm.children.len == countBefore - 1
    var found = false
    for c in ed.designedForm.children:
      if c == b1: found = true
    check not found

    # Click Toggle Form/Unit -> switches to Code view and back
    check ed.designerVisible
    menuItemFor(ide.designerMenu, ide.acts[aToggleView]).click()
    check not ed.designerVisible
    check ed.code.visible
    menuItemFor(ide.designerMenu, ide.acts[aToggleView]).click()
    check ed.designerVisible
    check errors.len == 0

  test "designer keys after a click copy, paste, cut and undo":
    check ide.newApplication(root / "Keys", "Keys")
    let ed = ide.openUnit("unit1")
    check ide.dropComponent("Button")
    ide.settle()
    let b = ed.designedForm.children[0]
    ide.click b.controlCenter
    Application.clipboard = "sentinel"
    ide.pressKey(key('c'), {ssCtrl})
    check "Button1" in Application.clipboard
    ide.pressKey(key('v'), {ssCtrl})
    check ed.designedForm.children.len == 2
    Application.clipboard = "sentinel"
    ide.pressKey(key('x'), {ssCtrl})
    check "Button2" in Application.clipboard
    check ed.designedForm.children.len == 1
    ide.pressKey(key('z'), {ssCtrl})
    check ed.designedForm.children.len == 2

  test "a tile that cannot be copied survives keyboard Cut":
    let ed = ide.activeEditor
    check ide.dropComponent("Timer")
    ide.settle()
    let tile = ed.designer.nonVisuals[0]
    let o = ed.designedForm.formOrigin
    ide.click pointF(o.x + tile.left + tile.width/2, o.y + tile.top + tile.height/2)
    check ed.designer.primary == Control(tile)
    ide.refreshActions()
    check not ide.acts[aCut].enabled
    check not ide.acts[aCopy].enabled
    check ide.acts[aDelete].enabled
    # Mixed selection with a visual control and a tile also disables Cut/Copy
    if ed.designedForm.children.len > 0:
      ed.designer.select(@[ed.designedForm.children[0], Control(tile)])
      ide.refreshActions()
      check not ide.acts[aCut].enabled
      check not ide.acts[aCopy].enabled
      check ide.acts[aDelete].enabled
      ed.designer.select(ed.designedForm.children[0])
      ide.refreshActions()
      check ide.acts[aCut].enabled
      check ide.acts[aCopy].enabled
      check ide.acts[aDelete].enabled
      ed.designer.select(Control(tile))
      ide.refreshActions()
    Application.clipboard = "sentinel"
    ide.pressKey(key('x'), {ssCtrl})
    check Application.clipboard == "sentinel"
    check ed.designer.nonVisuals.len == 1
    ide.pressKey(keyDelete)
    check ed.designer.nonVisuals.len == 0

  test "keyboard Delete respects the same descendant checks as the menu":
    let ed = ide.activeEditor
    check ide.saveAll()
    let child = ide.newInheritedForm("unit1")
    check child != nil
    child.editCode(proc(src: string): string =
      src & "\nproc useButton(self: Form2) = echo self.Button1.caption\n")
    check ide.saveAll()
    discard ide.openUnit("unit1")
    ide.settle()
    var b: Control
    for c in ed.designedForm.children:
      if c.name == "Button1": b = c
    require b != nil
    ide.click b.controlCenter
    ed.designer.select(b)
    ide.pressKey(keyDelete)
    check b in ed.designedForm.children
    ide.pressKey(key('x'), {ssCtrl})
    check b in ed.designedForm.children

removeDir root
