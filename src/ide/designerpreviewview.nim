## Read-only modal preview. The detached form has its own text/layout context
## but no window or input route. Only the dialog receives keyboard and mouse.
import std/[tables, unicode]
import nimvcl
import nimvcl/dsl/props
import ./designerpreview

const
  Scales = [1'f32, 1.25, 1.5, 2]
  Expansion = [0, 30, 50]

iterator visualChildren(parent: Container): Control =
  # Registry children exclude implementation details such as a SpinEdit's
  # inner Edit, the scroll bars of a ScrollBox and a ListView's columns.
  for child in kidsOf(Obj(parent)):
    if child of Control and not (child of MainMenu):
      yield Control(child)

proc hasCaption(c: Control): bool =
  if c of ToolButton:
    return ToolButton(c).showCaption and ToolButton(c).kind in {tbsButton, tbsCheck}
  c of ClickableControl or c of Label or c of GroupBox or c of Panel or c of TabSheet

proc captionArea(c: Control): SizeF =
  ## Mirror the stock controls' text rectangles, including their indicators.
  let gap = c.theme.spacing
  var r = c.clientRect
  if c of Button:
    r = r.inflate(2 - gap)
    let b = Button(c)
    if b.images != nil and b.images.image(b.imageIndex) != nil:
      if b.imageAlignment in {iaLeft, iaRight}: r.w -= b.images.width + 6
      else: r.h -= b.images.height + 6
  elif c of ToolButton:
    # ToolButton.paint centres icon + gap + text as one unit.
    let b = ToolButton(c)
    if b.glyph != nil or b.image != nil:
      r.w -= 16 + 5
    elif b.parent of ToolBar:
      let images = ToolBar(b.parent).images
      if images != nil and images.image(b.imageIndex) != nil:
        r.w -= images.width + 5
  elif c of CheckBox or c of RadioButton:
    r = c.indicatorCaptionRect(c.theme)
  elif c of ToggleSwitch:
    r.w -= SwitchTrackW + gap
  elif c of GroupBox:
    r.w -= 2 * (gap + 4)
    r.h = min(r.h, GroupBox(c).captionHeight)
  elif c of Panel:
    r = r.inflate(-gap)
  sizeF(max(r.w, 0), max(r.h, 0))

proc acceptsFocus(c: Control): bool =
  # canFocus alone returns false for disabled or hidden controls, including
  # those whose only problem is an ancestor. Recognise stock inputs there.
  let target = c.focusTarget
  if target.isVisible and target.isEnabled: return target.canFocus
  target of Edit or target of Memo or
    target of ComboBox or target of ListBox or target of ListView or
    target of TrackBar or target of TreeView or target of DrawGrid or
    target of CodeEdit or target of SegmentedControl or
    (target of TabBase and TabBase(target).showTabs) or
    (target of ClickableControl and not (target of ToolButton))

proc hidden(c: Control): bool =
  # An inactive sheet is reachable from its tab. Treat only a hidden tab as
  # hiding its children, and don't mistake the windowless form for hidden.
  var p = c
  while p != nil and not (p of Form):
    if p of TabSheet:
      if not TabSheet(p).tabVisible or
          (not p.visible and p.parent of PageControl and not PageControl(p.parent).showTabs):
        return true
    elif not p.visible: return true
    p = p.parent

proc hasVisibleText(c: Control): bool =
  if c of TabSheet: return false
  if c.hasCaption: return displayText(c.caption).strip.len > 0
  c of Edit or c of Memo or c of ComboBox or c of ListBox or
    c of ListView or c of TreeView or c of SpinEdit or c of DrawGrid

proc effectiveBackdrop(c: Control): Color =
  let t = c.theme
  if c of Button:
    let b = Button(c)
    if b.ownColor: b.color
    elif b.isDefault: t.accent
    elif b.flat: (if b.parent != nil: b.parent.color else: t.window)
    else: t.surface
  elif c of ToolButton:
    if c.parent != nil and c.parent.ownColor: c.parent.color else: t.surface
  elif c of Edit or c of Memo or c of ComboBox or c of ListBox or
      c of ListView or c of TreeView or c of SpinEdit or c of DrawGrid:
    c.fieldFill(t, true)
  else:
    c.color

proc hasCustomBackdrop(c: Control): bool =
  if c of Button: return Button(c).ownColor
  if c of ToolButton: return c.parent != nil and c.parent.hasCustomBackdrop()
  if c of Edit or c of Memo or c of ComboBox or c of ListBox or
      c of ListView or c of TreeView or c of SpinEdit or c of DrawGrid:
    return c.ownColor
  var cur = c
  while cur != nil and not (cur of Form):
    if cur.ownColor: return true
    if not cur.parentColor: return false
    cur = cur.parent
  cur != nil and cur of Form and cur.ownColor

proc effectiveForeground(c: Control, bg: Color): Color =
  let t = c.theme
  if c of Button:
    let b = Button(c)
    if b.hasFontColor: b.font.color
    elif b.ownColor: contrastText(b.color)
    elif b.isDefault: t.accentText
    else: t.text
  elif c of Label:
    c.ink(t, bg, true, t.resolve(Label(c).textRole))
  elif c of Panel:
    c.ink(t, bg, true, t.resolve(Panel(c).textRole))
  else:
    c.ink(t, bg, true)

proc snapshot(c: Control): PreviewItem =
  result.name = c.name
  result.bounds = c.boundsRect
  let p = c.parent
  result.client = p.clientRect
  if p of GroupBox: result.client = GroupBox(p).clientArea
  elif p of ScrollBox and c.align == alNone:
    result.client.w = max(p.width, ScrollBox(p).contentW)
    result.client.h = max(p.height, ScrollBox(p).contentH)
  result.decorative = c of Bevel or c of ImageControl or c of PaintBox or c of TabSheet
  when declared(Shape):
    if c of Shape: result.decorative = true
  result.hidden = c.hidden
  result.disabled = not c.isEnabled
  result.focusable = c.acceptsFocus
  result.tabStop = c.focusTarget.tabStop
  result.tabOrder = c.tabOrder
  if not result.hidden and not result.disabled and c.hasVisibleText:
    let customFg = c.hasFontColor
    let customBg = c.hasCustomBackdrop()
    if customFg or customBg:
      result.hasCustomFg = customFg
      result.hasCustomBg = customBg
      result.bg = c.effectiveBackdrop()
      result.fg = c.effectiveForeground(result.bg)
  if not c.hasCaption: return
  let parsed = parseMnemonic(c.caption)
  if not (c of Panel): result.mnemonic = parsed.ch
  # ToolButton paints literal text, including ampersands.
  result.caption = if c of ToolButton: c.caption else: parsed.text
  result.button = c of Button
  result.label = c of Label
  if result.label:
    let dest = Label(c).focusControl
    result.hasFocusTarget = dest != nil and not dest.hidden and dest.isEnabled and
                            dest.acceptsFocus
  if c of TabSheet:
    # Pages intentionally occupy the same client area. Their captions are
    # measured and scrolled by the tab strip, not the body of each page.
    result.bounds = RectF()
  elif result.caption.len > 0:
    result.textArea = c.captionArea
    result.wordWrap = result.label and Label(c).wordWrap
    result.textSize = c.measure(result.caption, c.font, if result.wordWrap: result.textArea.w else: 0)

proc collectChecks*(root: Container, issues: var seq[PreviewIssue]) =
  ## Append findings from a laid-out preview with an attached rendering context.
  var claimants: seq[PreviewItem]
  proc visit(parent: Container, issues: var seq[PreviewIssue]) =
    var siblings: seq[PreviewItem]
    for c in parent.visualChildren:
      let item = snapshot(c)
      siblings.add item
      if c of Splitter and (parent of FlowPanel or parent of GridPanel or
                            Splitter(c).neighbour == nil):
        issues.add PreviewIssue(component: c.name, check: pcLayout,
          message: "Place the splitter after a visible sibling with matching edge alignment")
      if parent of GridPanel:
        let grid = GridPanel(parent)
        let rows = max(grid.rows.len, 1)
        let columns = max(grid.columns.len, 1)
        if c.gridRowSpan > rows - max(c.gridRow, 0) or
           c.gridColumnSpan > columns - max(c.gridColumn, 0):
          issues.add PreviewIssue(component: c.name, check: pcLayout,
            message: "The requested cell or span extends beyond the grid")
      if c of TabBase and not item.hidden and TabBase(c).showTabs and TabBase(c).overflowing:
        issues.add PreviewIssue(component: c.name, check: pcClipped,
                               message: "Tab captions overflow the strip and require scrolling")
      # Match activateMnemonic without invoking it. Inactive page bodies
      # still get layout checks, but only the active body gets key events.
      if c.isVisible and c.isEnabled:
        if c of TabBase and TabBase(c).showTabs:
          if c of PageControl:
            for sheet in PageControl(c).sheets:
              if sheet.tabVisible and sheet.enabled:
                claimants.add PreviewItem(name: sheet.name, mnemonic: mnemonicOf(sheet.caption))
          elif c of TabControl:
            for text in TabControl(c).tabs:
              claimants.add PreviewItem(name: c.name, mnemonic: mnemonicOf(text))
        elif c of ClickableControl:
          claimants.add PreviewItem(name: c.name, mnemonic: mnemonicOf(c.caption))
        elif c of Label:
          let dest = Label(c).focusControl
          if dest != nil and dest.isVisible and dest.isEnabled: claimants.add item
        elif c of GroupBox and item.mnemonic != Rune(0) and tabStops(GroupBox(c)).len > 0:
          claimants.add item
      if c of Container: visit(Container(c), issues)
    issues.add checkSiblings(siblings)
  visit(root, issues)
  issues.add checkMnemonics(claimants)

proc indexControls*(root: Container): Table[string, Control] =
  ## NIF also permits unnamed controls. Give these a stable display key by
  ## tree position, outside the space of valid component identifiers.
  var controls: Table[string, Control]
  proc visit(parent: Container) =
    for c in parent.visualChildren:
      let key = if c.name.len > 0: c.name else: "Control #" & $(controls.len + 1)
      controls[key] = c
      if c of Container: visit(Container(c))
  visit(root)
  controls

proc showDesignerPreview*(preview: Form): string =
  ## Returns the component name only on explicit activation.
  let d = newForm(nil, 900, 690)
  d.caption = "Designer Preview and Accessibility — " & preview.name
  d.position = poScreenCenter
  d.constraints = constraints(minWidth = 656, minHeight = 400)
  let bar = newPanel(d)
  bar.align = alTop
  bar.height = 52
  bar.borderStyle = pbNone
  let scale = newComboBox(bar, csDropDownList, 62, 10, 84, 32)
  scale.items = ["100%", "125%", "150%", "200%"]
  scale.itemIndex = 0
  newLabel(bar, "&Scale", 12, 10, 46, 32).focusControl = scale
  let textOnly = newCheckBox(bar, "&Text only", false, 156, 10, 96, 32)
  let expansion = newComboBox(bar, csDropDownList, 332, 10, 104, 32)
  expansion.items = ["Original", "+30%", "+50%"]
  expansion.itemIndex = 0
  newLabel(bar, "&Captions", 260, 10, 68, 32).focusControl = expansion
  let bg = newComboBox(bar, csDropDownList, 540, 10, 88, 32)
  bg.items = ["Light", "Dark"]
  bg.itemIndex = if relativeLuminance(d.theme.surface) < 0.5'f32: 1 else: 0
  newLabel(bar, "&Background", 448, 10, 88, 32).focusControl = bg
  let lightTheme = themeLight()
  let darkTheme = themeDark()
  let prevTheme = preview.ui.theme
  let footer = newPanel(d)
  footer.align = alBottom
  footer.height = 56
  footer.borderStyle = pbNone
  footer.padding = spacing(12, 10, 12, 10)
  let close = newButton(footer, "Close", 0, 0, 88, 34)
  close.align = alRight
  close.modalResult = mrCancel
  close.isCancel = true
  let jump = newButton(footer, "&Go to Component", 0, 0, 176, 34)
  jump.align = alRight
  jump.margins = spacing(0, 0, 8, 0)
  jump.modalResult = mrOk
  jump.isDefault = true
  let summary = newLabel(footer, "", 0, 0, 240, 34)
  summary.align = alClient
  let rows = newListBox(d)
  rows.tabOrder = 1
  footer.tabOrder = 2
  rows.align = alBottom
  rows.height = 154
  let scroll = newScrollBox(d)
  scroll.align = alClient
  scroll.color = d.theme.surfaceAlt
  let picture = newPaintBox(scroll, 12, 12)
  let controls = indexControls(preview)
  var captions: seq[(Control, string)]
  var tabLists: seq[(TabControl, seq[string])]
  # Scale each font source once. Descendants inherit the scaled size.
  var fonts = @[(Control(preview), preview.font)]
  for key, c in controls:
    if c.name.len == 0: c.name = key   # the preview copy only
    if c.hasCaption: captions.add (c, c.caption)
    if c of TabControl: tabLists.add (TabControl(c), TabControl(c).tabs)
    if not c.parentFont: fonts.add (c, c.font)
  var issues: seq[PreviewIssue]
  var selected: Control
  var zoom = 1'f32
  var ctx: RenderContext
  var displayScale: float32
  var idleId: string

  proc selectRow() =
    selected = nil
    let i = rows.itemIndex
    if i in 0 ..< issues.len:
      selected = controls.getOrDefault(issues[i].component)
    jump.enabled = selected != nil
    if selected != nil and selected.isVisible:
      var parent = selected.parent
      while parent != nil and parent != preview:
        parent.revealControl(selected)
        parent = parent.parent
      let r = preview.rectInAncestor(selected)
      scroll.scrollIntoView(rectF(picture.left + r.x * zoom, picture.top + r.y * zoom,
                                  r.w * zoom, r.h * zoom))
    picture.invalidate()

  proc refresh() =
    if ctx == nil or scale.itemIndex < 0 or expansion.itemIndex < 0 or bg.itemIndex < 0: return
    preview.ui.theme = if bg.itemIndex == 1: darkTheme else: lightTheme
    let factor = Scales[scale.itemIndex]
    zoom = if textOnly.checked: 1'f32 else: factor
    for (c, original) in fonts:
      var spec = original
      if textOnly.checked: spec.size *= factor
      c.font = spec
    displayScale = d.ctx.scale
    ctx.setScale(displayScale * zoom)
    let extra = Expansion[expansion.itemIndex]
    for (c, original) in captions:
      let text = expandedCaption(original, displayText(original), extra)
      # The typed setter also invalidates the owning strip's cached widths.
      if c of TabSheet: TabSheet(c).caption = text
      else: c.caption = text
    for (tabs, originals) in tabLists:
      var labels: seq[string]
      for text in originals: labels.add expandedCaption(text, displayText(text), extra)
      tabs.tabs = labels
    preview.relayoutAll()
    preview.layout()
    picture.setBounds(12, 12, preview.width * zoom, preview.height * zoom)
    let previous = if rows.itemIndex in 0 ..< issues.len: issues[rows.itemIndex]
                   else: PreviewIssue()
    let hadPrevious = rows.itemIndex in 0 ..< issues.len
    issues.setLen(0)
    collectChecks(preview, issues)
    scroll.layoutIfNeeded()
    rows.beginUpdate()
    rows.clear()
    for issue in issues: rows.add issue.component & "    " & issue.message
    if issues.len > 0:
      # keep the selected issue (same component and check, the exact message
      # first: sizes in it change with the scale) instead of returning to row 0
      var keep = 0
      if hadPrevious:
        var loose = -1
        for i, it in issues:
          if it.component == previous.component and it.check == previous.check:
            if it.message == previous.message: (keep = i; loose = -2; break)
            if loose < 0: loose = i
        if loose >= 0: keep = loose
      rows.itemIndex = keep
    rows.endUpdate()
    summary.caption = case issues.len
      of 0: "No issues found"
      of 1: "1 issue"
      else: $issues.len & " issues"
    selectRow()

  picture.onPaint = proc(s: Control, canvas: Canvas) =
    if ctx == nil: return
    # The nested canvas borrows the dialog renderer. Carry over the current
    # dirty/scroll clip and origin in preview units. endFrame restores SDL state.
    let ratio = canvas.scale / ctx.scale
    let clip = canvas.currentClip
    let origin = s.formOrigin
    let cv = ctx.beginFrame()
    defer: cv.endFrame()
    cv.pushTranslate(origin.x * ratio, origin.y * ratio)
    cv.pushClip(rectF(clip.x * ratio, clip.y * ratio, clip.w * ratio, clip.h * ratio))
    cv.fillRect(preview.clientRect, preview.color)
    preview.paintTree(cv)
    if selected != nil and selected.isVisible:
      cv.frameRect(preview.rectInAncestor(selected), d.theme.danger, 2)
    cv.frameRect(preview.clientRect, d.theme.borderStrong)
  rows.onChange = proc(s: Control) = selectRow()
  rows.onDblClick = proc(s: Control) =
    if jump.enabled: d.modalResult = mrOk
  scale.onChange = proc(s: Control) = refresh()
  textOnly.onChange = proc(s: Control) = refresh()
  expansion.onChange = proc(s: Control) = refresh()
  bg.onChange = proc(s: Control) = refresh()
  d.onShow = proc(s: Control) =
    ctx = newRenderContext(d.ctx.renderer)
    preview.ui.ctx = ctx
    idleId = "designer-preview-" & $d.win.id
    Application.addIdleHook(idleId, proc() =
      if d.ctx != nil and displayScale != d.ctx.scale: refresh())
    refresh()
    d.activeControl = if issues.len > 0: Control(rows) else: Control(scale)
  try:
    if d.showModal() == mrOk and selected != nil: result = selected.name
  finally:
    if idleId.len > 0: Application.removeIdleHook(idleId)
    preview.ui.theme = prevTheme
    preview.ui.ctx = nil
    if ctx != nil: ctx.close()
    d.freeWindow()
