## Headless unit + integration tests for Object TreeView / Form Designer
## sibling reordering (`src/ide/treereorder.nim` and `Alt+Up` / `Alt+Down` on `ide.objTree`).

import std/[unittest, options, os, strutils]
import nimvcl
import ide/[treereorder, mainform, project, uniteditor, ideform, ideeditors, projectcommands, session]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

Application.init()

proc childNames(c: Container): seq[string] =
  for ch in c.children:
    result.add ch.name

proc treeNodeNames(ide: IdeForm): seq[string] =
  for c in ide.treeComps:
    result.add c.name

proc selectTreeComp(ide: IdeForm, comp: Component) =
  let idx = ide.treeComps.find(comp)
  doAssert idx >= 0 and idx < ide.treeNodes.len, "component not in objTree: " & comp.name
  ide.objTree.selected = ide.treeNodes[idx]

proc sendKey(f: Form, key: Key, shift: ShiftState = {}) =
  Application.dispatch(PlatformEvent(kind: ekKeyDown, windowId: f.win.id,
                                     key: key, shift: shift))

suite "treereorder pure planning":
  test "planSiblingMove rejects empty, single, invalid index, zero delta, and boundaries":
    check planSiblingMove(0, 0, -1).isNone
    check planSiblingMove(0, 0, 1).isNone
    check planSiblingMove(0, -2, 1).isNone
    check planSiblingMove(0, 1, -1).isNone
    check planSiblingMove(0, 1, 1).isNone
    check planSiblingMove(-1, 3, 1).isNone
    check planSiblingMove(3, 3, -1).isNone
    check planSiblingMove(1, 3, 0).isNone
    # boundaries
    check planSiblingMove(0, 3, -1).isNone
    check planSiblingMove(2, 3, 1).isNone

  test "planSiblingMove plans up (dpBefore) and down (dpAfter) moves":
    let up = planSiblingMove(1, 3, -1)
    check up.isSome
    check up.get.sourceIndex == 1
    check up.get.targetIndex == 0
    check up.get.siblingCount == 3
    check up.get.placement == dpBefore
    check up.get.statusText.len > 0

    let down = planSiblingMove(1, 3, 1)
    check down.isSome
    check down.get.sourceIndex == 1
    check down.get.targetIndex == 2
    check down.get.siblingCount == 3
    check down.get.placement == dpAfter
    check down.get.statusText.len > 0

    # clamped multi-step moves
    let toTop = planSiblingMove(2, 3, -10)
    check toTop.isSome
    check toTop.get.targetIndex == 0
    check toTop.get.placement == dpBefore

    let toBottom = planSiblingMove(0, 3, 10)
    check toBottom.isSome
    check toBottom.get.targetIndex == 2
    check toBottom.get.placement == dpAfter

  test "describeSiblingMove formats name, direction, and 1-based position":
    let up = planSiblingMove(1, 3, -1).get
    check describeSiblingMove("Button2", up) == "Moved Button2 up (position 1 of 3)"

    let down = planSiblingMove(1, 3, 1).get
    check describeSiblingMove("Button2", down) == "Moved Button2 down (position 3 of 3)"

    check describeSiblingMove("", up) == "Moved Control up (position 1 of 3)"

suite "reorderControlSibling on headless Form":
  test "skips nil, Form root, detached controls, NonVisualTile, and single children":
    check reorderControlSibling(nil, -1).isNone

    let f = newForm(nil, 320, 240)
    f.name = "TestForm"
    check reorderControlSibling(f, -1).isNone
    check reorderControlSibling(f, 1).isNone

    let detached = newButton(nil, "Detached")
    detached.name = "DetachedBtn"
    check reorderControlSibling(detached, 1).isNone

    let tile = NonVisualTile()
    tile.initControl()
    tile.name = "TimerTile"
    check reorderControlSibling(tile, -1).isNone

    let solo = newButton(f, "Solo")
    solo.name = "SoloBtn"
    check reorderControlSibling(solo, -1).isNone
    check reorderControlSibling(solo, 1).isNone

    detached.free()
    tile.free()
    f.free()

  test "reorders siblings in a Form and nested Panel accurately":
    let f = newForm(nil, 400, 300)
    f.name = "HostForm"
    let b1 = newButton(f, "One")
    b1.name = "Button1"
    let b2 = newButton(f, "Two")
    b2.name = "Button2"
    let b3 = newButton(f, "Three")
    b3.name = "Button3"

    check f.childNames == @["Button1", "Button2", "Button3"]
    check reorderControlSibling(b1, -1).isNone
    check reorderControlSibling(b3, 1).isNone

    let up = reorderControlSibling(b2, -1)
    check up.isSome
    check up.get.sourceIndex == 1
    check up.get.targetIndex == 0
    check up.get.placement == dpBefore
    check up.get.statusText == "Moved Button2 up (position 1 of 3)"
    check f.childNames == @["Button2", "Button1", "Button3"]

    let down = reorderControlSibling(b2, 1)
    check down.isSome
    check down.get.sourceIndex == 0
    check down.get.targetIndex == 1
    check down.get.placement == dpAfter
    check down.get.statusText == "Moved Button2 down (position 2 of 3)"
    check f.childNames == @["Button1", "Button2", "Button3"]

    # Nested container reorders only within its own children
    let pnl = newPanel(f)
    pnl.name = "Panel1"
    let l1 = newLabel(pnl, "A")
    l1.name = "Label1"
    let l2 = newLabel(pnl, "B")
    l2.name = "Label2"

    check pnl.childNames == @["Label1", "Label2"]
    let nested = reorderControlSibling(l2, -1)
    check nested.isSome
    check nested.get.targetIndex == 0
    check pnl.childNames == @["Label2", "Label1"]
    check f.childNames == @["Button1", "Button2", "Button3", "Panel1"]

    # ScrollBox ignores internal scrollbars when computing sibling indices
    let sb = newScrollBox(f)
    sb.name = "ScrollBox1"
    let s1 = newButton(sb, "S1")
    s1.name = "ScrollBtn1"
    let s2 = newButton(sb, "S2")
    s2.name = "ScrollBtn2"
    check reorderControlSibling(s1, -1).isNone
    check reorderControlSibling(sb.hScrollBar, 1).isNone
    check reorderControlSibling(sb.vScrollBar, -1).isNone
    let sbMove = reorderControlSibling(s2, -1)
    check sbMove.isSome
    check sbMove.get.sourceIndex == 1
    check sbMove.get.targetIndex == 0
    check sbMove.get.siblingCount == 2
    let idxS2 = sb.children.find(Control(s2))
    let idxS1 = sb.children.find(Control(s1))
    check idxS2 >= 0 and idxS1 >= 0 and idxS2 < idxS1

    # Children inside a linked Frame cannot be reordered, while the Frame instance itself can
    let lf = newFrame(f)
    lf.name = "LinkedCard1"
    lf.sourceNif = "card.nif"
    let lc1 = newButton(lf, "LC1")
    lc1.name = "LinkedChild1"
    let lc2 = newButton(lf, "LC2")
    lc2.name = "LinkedChild2"
    let nestedPnl = newPanel(lf)
    nestedPnl.name = "NestedPanel"
    let ns1 = newLabel(nestedPnl, "NS1")
    ns1.name = "NestedSub1"
    let ns2 = newLabel(nestedPnl, "NS2")
    ns2.name = "NestedSub2"

    check reorderControlSibling(lc2, -1).isNone
    check reorderControlSibling(lc1, 1).isNone
    check lf.childNames == @["LinkedChild1", "LinkedChild2", "NestedPanel"]
    check reorderControlSibling(ns2, -1).isNone
    check nestedPnl.childNames == @["NestedSub1", "NestedSub2"]

    let moveFrame = reorderControlSibling(lf, -1)
    check moveFrame.isSome
    check f.childNames[^2] == "LinkedCard1"

    f.free()

suite "IDE Object TreeView Alt+Up / Alt+Down integration":
  test "Alt+Up and Alt+Down reorder controls, sync objTree/designer, mark dirty, and update status":
    let root = expandFilename(getTempDir()) / ("nimrad-treereorder-" & $getCurrentProcessId())
    removeDir root
    createDir root
    defer: removeDir root

    let ide = newIdeForm(settingsFile = root / "settings.json", diskCheckDelay = 0.0)
    ide.showWindow(1200, 800)
    var errors: seq[string]
    ide.showError = proc(text: string) = errors.add text
    ide.askSave = proc(unitName: string): SaveChoice = scDiscard

    check ide.newApplication(root / "Proj", "Proj")
    let ed = ide.openUnit("unit1")
    check ed != nil and ed.isForm and ed.hasDesigner

    # Populate form with three top-level buttons, a nested panel with two children, and a Timer
    let nfmPath = ide.project.nfmPathOf(ide.project.units[ide.project.findUnit("unit1")])
    let nfm = readFile(nfmPath)
    let at = nfm.rfind(")")
    check at > 0
    writeFile(nfmPath, nfm[0 ..< at] &
              "\n  (object :Button1 Button (left 16) (top 16) (width 96) (height 32) (caption \"One\"))" &
              "\n  (object :Button2 Button (left 16) (top 56) (width 96) (height 32) (caption \"Two\"))" &
              "\n  (object :Button3 Button (left 16) (top 96) (width 96) (height 32) (caption \"Three\"))" &
              "\n  (object :Panel1 Panel (left 140) (top 16) (width 180) (height 120)" &
              "\n    (object :Label1 Label (left 8) (top 8) (width 60) (height 20) (caption \"L1\"))" &
              "\n    (object :Edit1 Edit (left 8) (top 36) (width 100) (height 24) (text \"E1\")))" &
              "\n  (object :Timer1 Timer (interval 1000))" &
              nfm[at .. ^1])
    check ed.reloadFromDisk(nim = false, nfm = true)
    ed.showDesigner()
    ide.sync()
    check not ed.designModified

    var b1, b2, b3, pnl, lbl, edt: Control
    var tmr: Component
    for (comp, _) in ed.componentTree:
      case comp.name
      of "Button1": b1 = Control(comp)
      of "Button2": b2 = Control(comp)
      of "Button3": b3 = Control(comp)
      of "Panel1": pnl = Control(comp)
      of "Label1": lbl = Control(comp)
      of "Edit1": edt = Control(comp)
      of "Timer1": tmr = comp
      else: discard
    check b1 != nil and b2 != nil and b3 != nil and pnl != nil and lbl != nil and edt != nil and tmr != nil

    check ed.designedForm.childNames == @["Button1", "Button2", "Button3", "Panel1"]
    check ide.treeNodeNames == @["Form1", "Button1", "Button2", "Button3", "Panel1", "Label1", "Edit1", "Timer1"]

    # Focus objTree and select Button2, then dispatch Alt+Up
    ide.activeControl = ide.objTree
    ide.selectTreeComp(Component(b2))
    check ed.designer.primary == b2

    ide.sendKey(keyUp, {ssAlt})
    check ed.designedForm.childNames == @["Button2", "Button1", "Button3", "Panel1"]
    check ide.treeNodeNames == @["Form1", "Button2", "Button1", "Button3", "Panel1", "Label1", "Edit1", "Timer1"]
    check ed.designModified
    check ed.modified
    check ed.designer.primary == b2
    check ide.objTree.selected != nil
    check ide.treeComps[ide.objTree.selected.tag] == Component(b2)
    check ide.status.panels[ord spMessage].text == "Moved Button2 up (position 1 of 4)"

    # Pressing Alt+Up at index 0 is a clean no-op
    ide.sendKey(keyUp, {ssAlt})
    check ed.designedForm.childNames == @["Button2", "Button1", "Button3", "Panel1"]
    check ide.treeComps[ide.objTree.selected.tag] == Component(b2)

    # Pressing Alt+Down moves Button2 back down
    ide.sendKey(keyDown, {ssAlt})
    check ed.designedForm.childNames == @["Button1", "Button2", "Button3", "Panel1"]
    check ide.treeNodeNames == @["Form1", "Button1", "Button2", "Button3", "Panel1", "Label1", "Edit1", "Timer1"]
    check ed.designer.primary == b2
    check ide.treeComps[ide.objTree.selected.tag] == Component(b2)
    check ide.status.panels[ord spMessage].text == "Moved Button2 down (position 2 of 4)"

    # Nested child Edit1 inside Panel1 moves before Label1 via Alt+Up
    ide.selectTreeComp(Component(edt))
    ide.sendKey(keyUp, {ssAlt})
    check Container(pnl).childNames == @["Edit1", "Label1"]
    check ide.treeNodeNames == @["Form1", "Button1", "Button2", "Button3", "Panel1", "Edit1", "Label1", "Timer1"]
    check ed.designer.primary == edt
    check ide.treeComps[ide.objTree.selected.tag] == Component(edt)
    check ide.status.panels[ord spMessage].text == "Moved Edit1 up (position 1 of 2)"

    # Form root and non-visual Timer are skipped cleanly
    let orderBefore = ed.designedForm.childNames
    ide.selectTreeComp(ide.treeComps[0]) # Form1
    ide.sendKey(keyDown, {ssAlt})
    check ed.designedForm.childNames == orderBefore

    ide.selectTreeComp(tmr)
    ide.sendKey(keyUp, {ssAlt})
    check ed.designedForm.childNames == orderBefore

    # Plain Down/Up navigation without Alt still works normally in objTree
    ide.selectTreeComp(Component(b1))
    ide.sendKey(keyDown, {})
    check ide.treeComps[ide.objTree.selected.tag] == Component(b2)

    # Move Button2 to top and save; verify persisted NIF has Button2 before Button1
    ide.selectTreeComp(Component(b2))
    ide.sendKey(keyUp, {ssAlt})
    ed.save()
    let savedNfm = readFile(nfmPath)
    check savedNfm.find(":Button2") < savedNfm.find(":Button1")
    check savedNfm.find(":Edit1") < savedNfm.find(":Label1")

    # Linked frame children in Object TreeView refuse Alt+Up / Alt+Down and leave form clean
    let frEd = ide.newFrameUnit()
    let fl1 = newLabel()
    fl1.name = "FrameLbl1"
    let fl2 = newLabel()
    fl2.name = "FrameLbl2"
    check frEd.designer.insertNew(frEd.designedForm, fl1, "Label")
    check frEd.designer.insertNew(frEd.designedForm, fl2, "Label")
    frEd.save()

    discard ide.openUnit("unit1")
    check ide.insertFrame("unit2")
    ed.save()
    ide.sync()
    check not ed.designModified

    var linkedFr: Frame = nil
    var linkedCh2: Control = nil
    for (comp, _) in ed.componentTree:
      if comp of Frame and Frame(comp).isLinked:
        linkedFr = Frame(comp)
      elif comp.name == "FrameLbl2":
        linkedCh2 = Control(comp)
    check linkedFr != nil and linkedCh2 != nil

    ide.activeControl = ide.objTree
    ide.selectTreeComp(Component(linkedCh2))
    ide.sendKey(keyUp, {ssAlt})
    check linkedFr.childNames == @["FrameLbl1", "FrameLbl2"]
    check not ed.designModified

    # The linked frame instance itself can still be reordered among host siblings
    ide.selectTreeComp(Component(linkedFr))
    ide.sendKey(keyUp, {ssAlt})
    check ed.designModified
    check ed.designedForm.childNames[^2] == linkedFr.name

    check errors.len == 0
    ide.close()
