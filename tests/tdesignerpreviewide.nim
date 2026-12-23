## Exercise the real command, modal rendering and return to the live designer.
import std/[assertions, os, tempfiles, strutils]
import nimvcl
import nimvcl/dsl/props
import ide/[mainform, project, uniteditor, session, actions, designerpreviewview]

proc find(rows: ListBox, name, detail: string): int =
  for i in 0 ..< rows.count:
    if rows.items[i].startsWith(name & " ") and detail in rows.items[i]: return i
  -1

proc issueRows(f: Form): ListBox =
  for c in f.children:
    if c of ListBox: return ListBox(c)

proc jumpTo(name, detail: string) =
  modalLoopProc = proc(f: Form) =
    let rows = f.issueRows()
    let idx = rows.find(name, detail)
    doAssert idx >= 0, name
    rows.itemIndex = idx
    f.modalResult = mrOk

proc run() =
  let root = createTempDir("nimrad-preview-", "")
  defer: removeDir(root)
  Application.init()
  let ide = newIdeForm(settingsFile = root / "settings.json", diskCheckDelay = 3600)
  ide.showWindow(1200, 800)
  ide.askSave = proc(name: string): SaveChoice = scDiscard
  ide.showError = proc(text: string) = raise newException(ValueError, text)
  defer: ide.close()
  ide.refreshActions()
  doAssert not ide.acts[aDesignerPreview].enabled
  doAssert ide.newApplication(root / "Preview", "Preview")
  let ed = ide.openUnit("unit1")
  let path = ide.project.dir / "unit1.nif"
  let disk = """(.nif27)
(form :Form1 Form (width 1600) (height 1200)
  (object :SaveButton Button (left 20) (top 10) (width 160) (height 40) (caption "Old"))
  (object :NameLabel Label (left 20) (top 64) (caption "&Surname") (focusControl NameEdit))
  (object :NameEdit Edit (left 130) (top 64) (width 160) (height 36))
  (object :NoTarget Label (left 20) (top 120) (caption "&Missing"))
  (object :Hidden Panel (top 180) (visible (false))
    (object :HiddenButton Button (caption "&Save")))
  (object :Group GroupBox (left 1260) (top 960) (width 260) (height 180)
    (object :CancelButton Button (left 12) (top 12) (width 120) (height 44) (caption "&save") (tabStop (false)))
    (object :Blank Button (left 80) (top 20) (width 40) (height 42) (caption " ")))
  (object :Escaped Label (left 20) (top 340) (caption "A && S"))
  (object :Sample Label (left 20) (top 390) (autoSize (false)) (width 100) (height 40) (caption "Sample text"))
  (object :Disabled Edit (left 20) (top 480) (enabled (false)))
  (object . Button (left 20) (top 540) (caption ""))
  (object :DisabledGroup Panel (enabled (false))
    (object :DisabledChild Button (caption "&Save")))
  (object :Pages PageControl (left 380) (width 320) (height 200)
    (object :First TabSheet (caption "First")
      (object :ActiveButton Button (caption "&Save")))
    (object :Second TabSheet (caption "&Second")
      (object :InactiveButton Button (caption "&Save") (tabStop (false)))))
  (object :DisabledButton Button (enabled (false)) (caption "&Save"))
  (object :Nested Panel (object :Inside Button (caption "&Next")))
  (object :Outside Button (caption "&next"))
  (object :Border Bevel (width 200) (height 100))
  (object :Background Image (width 200) (height 100))
  (object :Drawing PaintBox (width 200) (height 100))
  (object :Composite Frame (left 450) (top 380) (width 300) (height 180)
    (object :Scroller ScrollBox (width 120) (height 100)
      (object :Far Button (left 380) (top 360) (caption ""))
      (object :Negative Button (left -15) (top 40) (caption "Reset")))))
"""
  writeFile(path, disk)
  doAssert ed.reloadFromDisk(nim = false, nfm = true)
  doAssert ed.hasDesigner, ed.loadError
  ed.showDesigner()
  discard ide.paintIfDirty()
  let oldLoop = modalLoopProc
  defer: modalLoopProc = oldLoop
  block detachedCopy:
    let preview = ed.newPreviewForm()
    defer: Control(preview).free()
    doAssert preview.owner == nil
    doAssert preview[0] != ed.designedForm[0]
    let toolWidth = ed.designedForm.measure("Export", preview.font).w + 2
    for name in ["TextTool", "IconTool"]:
      let b = newToolButton(preview, "Export")
      b.name = name
      b.autoSize = false
      b.width = toolWidth
      if name == "IconTool": b.glyph = proc(cv: Canvas, r: RectF, color: Color) = discard
    var ctx: RenderContext
    modalLoopProc = proc(f: Form) =
      ctx = preview.ctx
      doAssert ctx != nil and ctx != f.ctx and not ctx.isClosed
      let frames = ctx.frameCount
      f.ui.invalidateAll()
      doAssert f.paintIfDirty() and ctx.frameCount > frames
      let rows = f.issueRows()
      doAssert rows.find("TextTool", "fit") == -1
      doAssert rows.find("IconTool", "fit") >= 0
      doAssert rows.find("Far", "caption") >= 0
      doAssert rows.find("Far", "Outside") == -1
      doAssert rows.find("Negative", "Outside") >= 0
      let original = Application.forceScale
      defer: Application.forceScale = original
      let before = ctx.scale
      Application.forceScale = if before == 1.5: 1'f32 else: 1.5'f32
      doAssert f.ctx.scale != before
      doAssert f.paintIfDirty()
      doAssert ctx.scale == before  # painting must not rebuild layout or rows
      Application.processMessages()
      doAssert ctx.scale == f.ctx.scale
      f.modalResult = mrCancel
    doAssert showDesignerPreview(preview) == ""
    doAssert preview.ctx == nil and ctx.isClosed
  block pristine:
    let key = ed.changeKey
    let nif = ed.designNfmText
    doAssert not ed.designModified and not ed.designer.canUndo
    var shown = false
    modalLoopProc = proc(f: Form) =
      shown = true
      discard f.paintIfDirty()
      f.modalResult = mrCancel
    ide.refreshActions()
    doAssert ide.acts[aDesignerPreview].execute() and shown
    doAssert not ed.designModified and not ed.designer.canUndo
    doAssert ed.changeKey == key and ed.designNfmText == nif
    doAssert readFile(path) == disk
  let save = ed.designedForm[0]
  let target = Container(ed.designedForm[5])[0]
  doAssert target.name == "CancelButton"
  let sample = ed.designedForm[7]
  sample.width = sample.measure("Sample text", sample.font).w + 1
  let pages = PageControl(ed.designedForm[11])
  pages.width = pages.tabRect(1).right + 4
  ed.designer.select(save)
  ed.designer.setProp(Obj(save), "caption", pvString("&Save"))
  ed.designer.nudge(8, 0)
  doAssert ed.designer.undo()
  doAssert ed.designer.canUndo and ed.designer.canRedo and ed.designModified
  let before = ed.designNfmText
  var opened = 0
  modalLoopProc = proc(f: Form) =
    inc opened
    discard f.paintIfDirty()
    var combos: seq[ComboBox]
    var textOnly: CheckBox
    var rows: ListBox
    var picture: PaintBox
    for c in f.children:
      if c of ListBox: rows = ListBox(c)
      if c of Container:
        for child in Container(c).children:
          if child of ComboBox: combos.add ComboBox(child)
          if child of CheckBox: textOnly = CheckBox(child)
          if child of PaintBox: picture = PaintBox(child)
    doAssert picture != nil and combos.len == 3 and rows != nil
    doAssert picture.width == 1600 and picture.height == 1200
    doAssert rows.find("SaveButton", "Alt+s") >= 0
    doAssert rows.find("NameLabel", "Alt+s") >= 0
    doAssert rows.find("NameLabel", "FocusControl") == -1
    doAssert rows.find("NoTarget", "FocusControl") >= 0
    doAssert rows.find("Escaped", "Alt+") == -1
    doAssert rows.find("HiddenButton", "hidden") >= 0
    doAssert rows.find("Disabled", "disabled") >= 0
    doAssert rows.find("Control #13", "caption") >= 0
    doAssert rows.find("Blank", "caption") >= 0
    doAssert rows.find("Blank", "Overlaps") >= 0
    for name in ["Border", "Background", "Drawing"]:
      doAssert rows.find(name, "Overlaps") == -1
    for name in ["CancelButton", "ActiveButton", "Second", "NameLabel"]:
      doAssert rows.find(name, "Alt+s goes to SaveButton first") >= 0, name
    for name in ["HiddenButton", "DisabledChild", "DisabledButton", "InactiveButton"]:
      doAssert rows.find(name, "Alt+") == -1, name
    doAssert rows.find("DisabledChild", "disabled") >= 0
    doAssert rows.find("Outside", "Alt+n goes to Inside first") >= 0
    doAssert rows.find("Sample", "fit") == -1
    doAssert textOnly != nil and not textOnly.checked
    textOnly.checked = true
    combos[0].itemIndex = 3
    doAssert rows.find("Sample", "fit") >= 0
    doAssert picture.width == 1600 and picture.height == 1200
    combos[0].itemIndex = 0
    doAssert rows.find("Sample", "fit") == -1
    textOnly.checked = false
    doAssert rows.find("Pages", "overflow") == -1
    combos[1].itemIndex = 2
    doAssert rows.find("Pages", "overflow") >= 0
    doAssert rows.find("Sample", "fit") >= 0
    for i in 1 .. 3:
      combos[0].itemIndex = i
      discard f.paintIfDirty()
      doAssert picture.width == [1600'f32, 2000, 2400, 3200][i]
    combos[0].itemIndex = 0
    combos[1].itemIndex = 0
    doAssert rows.find("Pages", "overflow") == -1
    doAssert rows.find("Sample", "fit") == -1
    doAssert ed.designNfmText == before and ed.designer.primary == save
    let idx = rows.find("CancelButton", "TabStop")
    doAssert idx >= 0
    rows.itemIndex = idx
    discard f.paintIfDirty()
    doAssert ScrollBox(picture.parent).scrollPosY > 0
    if opened == 1:
      Application.dispatch(PlatformEvent(kind: ekKeyDown, windowId: f.win.id, key: keyEscape))
      doAssert f.modalResult == mrCancel
    else:
      Application.dispatch(PlatformEvent(kind: ekKeyDown, windowId: f.win.id, key: keyEnter))
      doAssert f.modalResult == mrOk

  ed.showCode()
  ide.refreshActions()
  doAssert not ide.acts[aDesignerPreview].enabled
  ed.showDesigner()
  ide.refreshActions()
  doAssert ide.acts[aDesignerPreview].execute()
  doAssert opened == 1 and ed.designer.primary == save
  ide.askQuickOpen = proc(q: string, search: proc(q: string): seq[QuickOpenItem]):
      tuple[ok: bool, item: QuickOpenItem] =
    let hits = search(">Designer Preview")
    doAssert hits.len > 0 and hits[0].actId == ord(aDesignerPreview)
    (true, hits[0])
  doAssert ide.acts[aCommandPalette].execute()
  doAssert opened == 2 and ed.designer.primary == target
  doAssert ed.designerView.scrollPosY > 0 and ed.designerView.scrollPosX > 0
  doAssert ed.designNfmText == before and readFile(path) == disk
  doAssert ed.designModified and ed.designer.canUndo and ed.designer.canRedo
  doAssert ed.designer.redo() and save.left == 28
  doAssert ed.designer.undo() and save.left == 20
  doAssert ed.designer.undo() and save.caption == "Old"

  block inactivePageJump:
    let initial = ed.designNfmText
    let key = ed.changeKey
    doAssert pages.activePageIndex == 0
    jumpTo("InactiveButton", "TabStop")
    doAssert ide.acts[aDesignerPreview].execute()
    doAssert pages.activePageIndex == 1
    doAssert ed.designer.primary.name == "InactiveButton" and ed.designer.primary.isVisible
    doAssert ed.designNfmText == initial and ed.changeKey == key
    doAssert pages.activePageIndex == 1
    ed.selectComponent(save)
    doAssert pages.activePageIndex == 0

  block unnamedJump:
    let unnamed = ed.designedForm[9]
    doAssert unnamed.name.len == 0
    jumpTo("Control #13", "caption")
    doAssert ide.acts[aDesignerPreview].execute()
    doAssert ed.designer.primary == unnamed and unnamed.name.len == 0

  block inheritedForm:
    let unit = ide.project.newInheritedFormUnit("unit1")
    let child = ide.openUnit(unit.name)
    doAssert child.hasDesigner, child.loadError
    child.showDesigner()
    ide.refreshActions()
    jumpTo("Blank", "caption")
    doAssert ide.acts[aDesignerPreview].execute()
    doAssert child.designer.primary.name == "Blank" and child.designer.primary.inherited
    doAssert not child.designModified and not child.designer.canUndo

  block darkLightPreview:
    let prevTheme = Application.theme
    defer: Application.theme = prevTheme
    Application.theme = themeDark()
    let themeDisk = """(.nif27)
(form :Form1 Form (width 640) (height 400)
  (object :RedLabel Label (left 20) (top 20) (caption "Red caption")
    (font (color (rgb 0xcc0000))))
  (object :LightLabel Label (left 20) (top 60) (caption "Light caption")
    (font (color (rgb 0xe6e8ec))))
  (object :ThemedEdit Edit (left 20) (top 100) (width 160) (height 32)
    (font (color (rgb 0x1f2328))))
  (object :AuthoredPanel Panel (left 220) (top 20) (width 220) (height 120)
    (color (rgb 0x2f6f9f))
    (object :PanelRed Label (left 16) (top 16) (caption "On panel")
      (font (color (rgb 0xcc0000))))))
"""
    writeFile(path, themeDisk)
    doAssert ed.reloadFromDisk(nim = false, nfm = true)
    ed.showDesigner()
    let beforeNfm = ed.designNfmText
    let beforeKey = ed.changeKey
    doAssert not ed.designModified and not ed.designer.canUndo and not ed.designer.canRedo
    let preview = ed.newPreviewForm()
    defer: Control(preview).free()
    let previewBefore = preview.ui.theme
    modalLoopProc = proc(f: Form) =
      var combos: seq[ComboBox]
      for c in f.children:
        if c of Container:
          for child in Container(c).children:
            if child of ComboBox: combos.add ComboBox(child)
      doAssert combos.len == 3
      let bgCombo = combos[2]
      let rows = f.issueRows()
      doAssert bgCombo.itemIndex == 1
      doAssert preview.ui.theme.name == "dark"
      doAssert preview.color == themeDark().window
      doAssert rows.find("RedLabel", "Low contrast") >= 0
      doAssert rows.find("LightLabel", "Low contrast") == -1
      doAssert rows.find("ThemedEdit", "Low contrast") >= 0
      discard f.paintIfDirty()
      bgCombo.itemIndex = 0
      doAssert Application.theme.name == "dark" and f.theme.name == "dark"
      doAssert preview.ui.theme.name == "light"
      doAssert preview.color == themeLight().window
      doAssert rows.find("RedLabel", "Low contrast") == -1
      doAssert rows.find("LightLabel", "Low contrast") >= 0
      doAssert rows.find("ThemedEdit", "Low contrast") == -1
      doAssert preview[0].font.color == hex"#cc0000"
      doAssert preview[1].font.color == hex"#e6e8ec"
      doAssert preview[3].color == hex"#2f6f9f"
      discard f.paintIfDirty()
      bgCombo.itemIndex = 1
      doAssert rows.find("RedLabel", "Low contrast") >= 0
      doAssert rows.find("LightLabel", "Low contrast") == -1
      f.modalResult = mrCancel
    doAssert showDesignerPreview(preview) == ""
    doAssert preview.ui.theme == previewBefore
    doAssert ed.designNfmText == beforeNfm and readFile(path) == themeDisk
    doAssert ed.changeKey == beforeKey
    doAssert not ed.designModified and not ed.designer.canUndo and not ed.designer.canRedo

    let authoredDisk = """(.nif27)
(form :Form1 Form (width 400) (height 240) (color (rgb 0x101018))
  (object :RedLabel Label (left 20) (top 20) (caption "Red caption")
    (font (color (rgb 0xcc0000)))))
"""
    writeFile(path, authoredDisk)
    doAssert ed.reloadFromDisk(nim = false, nfm = true)
    ed.showDesigner()
    let authoredBefore = ed.designNfmText
    let authoredPreview = ed.newPreviewForm()
    defer: Control(authoredPreview).free()
    modalLoopProc = proc(f: Form) =
      var combos: seq[ComboBox]
      for c in f.children:
        if c of Container:
          for child in Container(c).children:
            if child of ComboBox: combos.add ComboBox(child)
      let bgCombo = combos[2]
      let rows = f.issueRows()
      bgCombo.itemIndex = 0
      doAssert authoredPreview.color == hex"#101018"
      doAssert rows.find("RedLabel", "Low contrast") >= 0
      bgCombo.itemIndex = 1
      doAssert authoredPreview.color == hex"#101018"
      doAssert rows.find("RedLabel", "Low contrast") >= 0
      f.modalResult = mrCancel
    doAssert showDesignerPreview(authoredPreview) == ""
    doAssert ed.designNfmText == authoredBefore and readFile(path) == authoredDisk
    doAssert not ed.designModified and not ed.designer.canUndo and not ed.designer.canRedo

    # Background-only customization (no explicit font.color) across both themes.
    let bgOnlyDisk = """(.nif27)
(form :Form1 Form (width 480) (height 260)
  (object :GrayBtn Button (left 20) (top 20) (width 120) (height 36)
    (caption "Apply") (color (rgb 0x888888)))
  (object :BgPanel Panel (left 20) (top 80) (width 220) (height 100)
    (color (rgb 0x909090))
    (object :DefaultLbl Label (left 12) (top 12) (caption "Inherited"))))
"""
    writeFile(path, bgOnlyDisk)
    doAssert ed.reloadFromDisk(nim = false, nfm = true)
    ed.showDesigner()
    let bgOnlyPreview = ed.newPreviewForm()
    defer: Control(bgOnlyPreview).free()
    modalLoopProc = proc(f: Form) =
      var combos: seq[ComboBox]
      for c in f.children:
        if c of Container:
          for child in Container(c).children:
            if child of ComboBox: combos.add ComboBox(child)
      let bgCombo = combos[2]
      let rows = f.issueRows()
      # Dark theme: GrayBtn uses contrastText(#888888)=white (3.5:1), DefaultLbl
      # falls back to contrastText(#909090)=white (3.2:1) because dark text is close.
      bgCombo.itemIndex = 1
      doAssert rows.find("GrayBtn", "Low contrast") >= 0
      doAssert rows.find("DefaultLbl", "Low contrast") >= 0
      # Light theme: GrayBtn is still low contrast; DefaultLbl gets dark theme text (~5.0:1).
      bgCombo.itemIndex = 0
      doAssert rows.find("GrayBtn", "Low contrast") >= 0
      doAssert rows.find("DefaultLbl", "Low contrast") == -1
      f.modalResult = mrCancel
    doAssert showDesignerPreview(bgOnlyPreview) == ""
    doAssert not ed.designModified and not ed.designer.canUndo and not ed.designer.canRedo

run()
