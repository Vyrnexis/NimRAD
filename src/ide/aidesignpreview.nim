## A5 review of a proposed native NIF form: deterministic design checks and a
## side-by-side preview dialog. Both work on detached copies built from the
## given text; the designer, the editors and the disk are never touched.
##
## Proposals are untrusted, so only a standalone form is built: stock controls,
## no ancestor, linked frame, picture or font file, hence no file is read.

when defined(nimradNoAi):
  {.error: "AI-free builds must not import aidesignpreview".}

import std/[sets, strutils, tables]
from std/unicode import validateUtf8
from sdl3 import createSoftwareRenderer, destroyRenderer, flushRenderer
import nimvcl
import nimvcl/dsl/[nfm, nifform, props]
from nimvcl/platform/events import ensureTtf
import ./[designerpreview, fastsyms, nimsource]
from ./designerpreviewview import collectChecks, indexControls

const
  MaxDesignNifBytes* = 256 * 1024
  MaxDesignCodeBytes* = 1024 * 1024
  MaxDesignComponents* = 512
  MaxDesignDepth = 32
  MaxDesignSide = 4096'f32
  # An allowlist: classes that browse the file system, persist state or talk to
  # the desktop (shell views, FormStorage, TrayIcon, dialogs) and project
  # classes must not be instantiated from a proposal.
  SafeClasses = [
    "Form", "Frame", "Panel", "GroupBox", "ScrollBox", "FlowPanel", "GridPanel",
    "Splitter", "Label", "LinkLabel", "Button", "CheckBox", "RadioButton",
    "ToggleSwitch", "SegmentedControl", "RadioGroup", "CheckGroup",
    "FileNameEdit", "DirectoryEdit", "FloatSpinEdit", "CalendarView", "DateEdit",
    "TimeEdit", "CollapsiblePanel", "Accordion", "BusyIndicator", "Shape",
    "SimpleChart", "Bevel", "PaintBox", "ImageControl", "StatusBar",
    "StatusPanel", "ToolBar", "ToolButton", "TabControl", "PageControl",
    "TabSheet", "Edit", "SearchEdit", "ShortcutEdit", "MaskEdit", "Memo",
    "SpinEdit", "ComboBox", "ListBox", "CheckListBox", "TrackBar", "RangeSlider",
    "ProgressBar", "ScrollBar", "TreeView", "TreeColumn", "ListView",
    "ListColumn", "DrawGrid", "StringGrid", "ValueListEditor", "CodeEdit",
    "TextView", "RichView", "ColorPicker", "ColorSwatchGrid", "DockSite",
    "DockPanel", "Timer", "Validator", "DataSource", "ImageList", "MainMenu",
    "PopupMenu", "MenuItem", "ActionList", "Action"]
  # Without a picture of their own. A form that has them can still be changed: the
  # copies leave them out, and a proposal cannot add one.
  HiddenClasses = ["ColorDialog", "FontDialog", "OpenDialog", "SaveDialog",
    "SelectFolderDialog", "TaskDialog", "PrintDialog", "FormStorage", "TrayIcon", "Notifier"]

func formClasses*(): string = SafeClasses.join(", ")
  ## What a proposed form may contain.

type
  DesignFinding* = tuple[component, message: string]
    ## `message` starts with its category in brackets, e.g. `[layout] ...`.

# --------------------------------------------------------------- validation

proc checkText(text, what: string, limit: int) =
  if text.len > limit:
    raise newException(ValueError, what & " is larger than " & $limit & " bytes")
  if '\0' in text or validateUtf8(text) != -1:
    raise newException(ValueError, what & " is not valid UTF-8 text")

proc checkNode(n: NfmNode, depth: int, count: var int) =
  template bad(why: string) =
    raise newException(ValueError,
      (if n.name.len > 0: n.name else: n.className) & ": " & why)
  inc count
  if count > MaxDesignComponents: bad("too many components")
  if depth > MaxDesignDepth: bad("components are nested too deeply")
  if n.inherited or n.ancestor.len > 0: bad("inherited forms are not supported here")
  if n.frameSource.len > 0 or n.overrides.len > 0: bad("linked frames are not supported here")
  if n.className notin SafeClasses: bad("class " & n.className & " cannot be previewed")
  let info = classByName(n.className)
  if info == nil: bad("unknown class " & n.className)
  for p in n.props:
    # Bound sizes and counts before setters can allocate grids, caches or surfaces.
    if p.value.kind in {nvInt, nvFloat}:
      let value = parseFloat(p.value.text)
      if not (value >= -16384 and value <= 16384): bad(p.name & " exceeds preview limits")
      if p.name in ["rowCount", "colCount", "font.size"] and value > 256:
        bad(p.name & " exceeds preview limits")
    let prop = info.findProp(p.name)
    if prop != nil and prop.kind in {pkImage, pkImages} and
        (p.value.text.len > 0 or p.value.items.len > 0):
      bad(p.name & " would load an external file")
    if p.name.startsWith("font.") and p.value.kind == nvString and
        (p.value.text.contains('/') or p.value.text.contains('\\')):
      bad(p.name & " must be a font name, not a path")
  for c in n.children: checkNode(c, depth + 1, count)

type HiddenNode = tuple[node: NfmNode, after: string]   # `after` names the one before it

proc hiddenNames(nif: string): seq[string] =
  result = @[]
  if nif.len == 0: return
  checkText(nif, "The form", MaxDesignNifBytes)
  for c in parseFormText(nif).children:
    if c.className in HiddenClasses and c.name.len > 0: result.add(c.className & " " & c.name)

proc checkUnused(n: NfmNode, hidden: seq[HiddenNode]) =
  for p in n.props:
    for item in hidden:
      if p.value.kind == nvIdent and p.value.text == item.node.name:
        raise newException(ValueError, n.name & ": " & p.name & " uses " & item.node.name &
          ", which cannot be previewed")
  for c in n.children: checkUnused(c, hidden)

proc parseDesign(nif, before: string, hidden: var seq[HiddenNode]): NfmNode =
  ## Moves the `HiddenClasses` that `before` has as well to `hidden`.
  ## Raises `ValueError` or `NfmError`.
  checkText(nif, "The form", MaxDesignNifBytes)
  result = parseFormText(nif)
  if result.className notin ["Form", "Frame"]:
    raise newException(ValueError, "The root object must be a Form or a Frame")
  let known = hiddenNames(before)
  var shown: seq[NfmNode] = @[]
  var last = ""
  for c in result.children:
    if c.className & " " & c.name in known: hidden.add((c, last))
    else: shown.add(c)
    last = c.name
  result.children = shown
  checkUnused(result, hidden)
  var count = hidden.len
  checkNode(result, 0, count)

proc parseDesign(nif, before: string): NfmNode =
  var hidden: seq[HiddenNode] = @[]
  result = parseDesign(nif, before, hidden)

proc withHidden(nif: string, hidden: seq[HiddenNode]): string =
  ## Puts them back where they were.
  if hidden.len == 0: return nif
  let root = parseFormText(nif)
  for item in hidden:
    var at = root.children.len
    for i, c in root.children:
      if item.after.len > 0 and c.name == item.after: at = i + 1
    root.children.insert(item.node, at)
  result = writeNifForm(root)

proc buildDetached(root: NfmNode): Form =
  ## A window-less copy with inert timers and unbound events. The caller frees it.
  let owner = newComponent()
  let options = newNfmOptions()
  options.designMode = true
  let built = buildNfm(root, owner, options)
  result = nil
  if built of Form:
    result = Form(built)
    owner.removeComponent(result)
  else:
    let frame = Frame(built)
    owner.removeComponent(frame)
    result = newForm(nil, max(frame.width, 120'f32), max(frame.height, 80'f32))
    result.insertControl(frame)
    frame.setBounds(0, 0, result.width, result.height)
  # NaN fails both comparisons, so it is rejected too
  if not (result.width >= 1 and result.width <= MaxDesignSide and
          result.height >= 1 and result.height <= MaxDesignSide):
    Control(result).free()
    raise newException(ValueError, "The form size must be between 1 and 4096")

# ------------------------------------------------------------------- checks

proc category(check: PreviewCheck): string =
  case check
  of pcClipped, pcOutside, pcOverlap, pcOverlapLimit, pcLayout: "layout"
  of pcKeyboard, pcTabOrder, pcMnemonic, pcLabelTarget, pcCaption, pcContrast:
    "accessibility"

proc layoutIssues(form: Form, width, height: float32): seq[PreviewIssue] =
  form.width = width
  form.height = height
  form.relayoutAll()
  form.layout()
  result = @[]
  collectChecks(form, result)

proc checkGeometry(form: Form, found: var seq[DesignFinding]) =
  var controls = indexControls(form)
  for key, c in controls:
    if c.name.len == 0: c.name = key     # the detached copy only
  var seen = initHashSet[(string, PreviewCheck)]()
  let width = form.width
  let height = form.height
  let resizable = form.borderStyle == bsSizeable
  let limits = form.constraints
  for (theme, themeName) in [(themeLight(), "light"), (themeDark(), "dark")]:
    form.ui.theme = theme
    for factor in [1.0'f32, 0.8, 1.5]:
      if factor != 1 and not resizable: continue
      var w = max(width * factor, limits.minWidth)
      var h = max(height * factor, limits.minHeight)
      if limits.maxWidth > 0: w = min(w, limits.maxWidth)
      if limits.maxHeight > 0: h = min(h, limits.maxHeight)
      for issue in layoutIssues(form, w, h):
        # one finding per component and check: the design size comes first
        if seen.containsOrIncl((issue.component, issue.check)): continue
        let kind = if factor == 1: category(issue.check) else: "resizing"
        let where = if factor != 1: "at " & $w.int & "×" & $h.int & ": "
                    elif issue.check == pcContrast: themeName & " theme: "
                    else: ""
        found.add (issue.component, "[" & kind & "] " & where & issue.message)
    # anchors keep their distances from the design size: restore it
    discard layoutIssues(form, width, height)

proc checkLabels(form: Form, found: var seq[DesignFinding]) =
  var labelled = initHashSet[Control]()
  let controls = indexControls(form)
  for c in controls.values:
    if c of Label and Label(c).focusControl != nil: labelled.incl Label(c).focusControl
  for key, c in controls:
    # inner parts of composite editors are not listed by indexControls
    if (c of Edit or c of Memo or c of ComboBox or c of ListBox or c of SpinEdit) and
        c notin labelled:
      found.add (key, "[accessibility] No Label has this control as its FocusControl")

proc checkNames(n: NfmNode, routines: HashSet[string], isRoot: bool,
                found: var seq[DesignFinding]) =
  let name = if n.name.len > 0: n.name else: n.className
  if not isRoot:
    var digits = n.name.len
    while digits > 0 and n.name[digits - 1] in Digits: dec digits
    if n.name.len == 0:
      found.add (name, "[naming] Component has no name")
    elif digits < n.name.len and cmpIgnoreStyle(n.name[0 ..< digits], n.className) == 0:
      found.add (name, "[naming] Default name: say what the component is for")
  for p in n.props:
    if p.name.startsWith("on") and p.value.kind == nvIdent and p.value.text != "nil" and
        styleKey(p.value.text) notin routines:
      found.add (name, "[handlers] " & p.name & " is bound to `" & p.value.text &
                 "`, which the code does not declare")
  var buttonHeight = ""
  for c in n.children:
    if c.className == "Button":
      for p in c.props:
        if p.name == "height":
          if buttonHeight.len > 0 and p.value.text != buttonHeight:
            found.add (c.name, "[consistency] Check the different heights of sibling buttons")
          else: buttonHeight = p.value.text
    if c.className == "Timer":
      var tick = false
      var enabled = false
      for p in c.props:
        if p.name == "onTimer": tick = true
        if p.name == "enabled": enabled = p.value.text == "true"
      if enabled and not tick:
        found.add (c.name, "[runtime] Enabled timer has no onTimer handler")
    checkNames(c, routines, false, found)

proc reviewDesign*(nif, code: string, canonical: var string, before = ""): seq[DesignFinding] =
  ## Deterministic findings for the proposed form `nif` with its unit source
  ## `code`: layout, accessibility, resizing (80% and 150% of a sizeable form),
  ## contrast in both themes, naming and handlers. Input that cannot be checked
  ## gives a single `[validation]` finding. `before` is the form that it changes.
  ## UI thread only; needs SDL_ttf.
  result = @[]
  var root: NfmNode = nil
  var form: Form = nil
  var hidden: seq[HiddenNode] = @[]
  try:
    checkText(code, "The code", MaxDesignCodeBytes)
    root = parseDesign(nif, before, hidden)
    form = buildDetached(root)
  except CatchableError as e:
    return @[("", "[validation] " & e.msg)]
  defer: Control(form).free()

  # A software renderer measures text without opening a window.
  ensureTtf()
  let image = newImage(1, 1)
  let renderer = createSoftwareRenderer(image.surface)
  if renderer == nil: raise newException(IOError, "cannot create a renderer for the checks")
  defer: destroyRenderer(renderer)
  let ctx = newRenderContext(renderer)
  defer: ctx.close()
  form.ui.ctx = ctx
  defer: form.ui.ctx = nil

  var routines = initHashSet[string]()
  for s in extractNimSyms(code).syms:
    if isRoutine(s.kind): routines.incl s.norm
  # Setters can normalize defaults and property ordering. Review and commit
  # exactly the representation the designer will serialize.
  canonical = if root.className == "Form": withHidden(formToNfm(form), hidden) else: nif
  checkNames(root, routines, true, result)
  checkGeometry(form, result)
  checkLabels(form, result)

proc reviewDesign*(nif, code: string, before = ""): seq[DesignFinding] =
  ## Run local review without retaining the normalized preview.
  var canonical = ""
  result = reviewDesign(nif, code, canonical, before)

proc renderDesign*(nif: string): Image =
  ## The form at its design size, painted without a window from a detached copy. A
  ## very large form is scaled down. UI thread only. Raises like `previewDesign`.
  let form = buildDetached(parseDesign(nif, nif))
  defer: Control(form).free()
  ensureTtf()
  let scale = min(1'f32, 1568 / max(form.width, form.height))
  result = newImage(max(int(form.width * scale), 1), max(int(form.height * scale), 1))
  let renderer = createSoftwareRenderer(result.surface)
  if renderer == nil: raise newException(IOError, "cannot create a renderer for the picture")
  defer: destroyRenderer(renderer)
  let ctx = newRenderContext(renderer, scale)
  defer: ctx.close()
  form.ui.ctx = ctx
  defer: form.ui.ctx = nil
  form.relayoutAll()
  form.layout()
  let cv = ctx.beginFrame()
  cv.fillRect(form.clientRect, form.color)
  form.paintTree(cv)
  cv.endFrame()
  discard flushRenderer(renderer)

# ------------------------------------------------------------------- dialog

type
  Side = ref object
    form: Form                   ## nil when there is no form to show
    picture: PaintBox
    ctx: RenderContext

proc newSide(dialog: Form, parent: Container, title, nif, before: string): Side =
  result = Side()
  let head = newLabel(parent, title, 0, 0, 200, 24)
  head.align = alTop
  let scroll = newScrollBox(parent)
  scroll.align = alClient
  scroll.color = dialog.theme.surfaceAlt
  if nif.len == 0:
    discard newLabel(scroll, "No current form", 12, 12, 200, 24)
    return
  result.form = buildDetached(parseDesign(nif, before))
  result.picture = newPaintBox(scroll, 12, 12)
  let side = result
  side.picture.onPaint = proc(s: Control, canvas: Canvas) =
    if side.ctx == nil: return
    side.ctx.setScale(dialog.ctx.scale)
    # as in the designer preview: borrow the dialog's clip and origin
    let ratio = canvas.scale / side.ctx.scale
    let clip = canvas.currentClip
    let origin = s.formOrigin
    let cv = side.ctx.beginFrame()
    defer: cv.endFrame()
    cv.pushTranslate(origin.x * ratio, origin.y * ratio)
    cv.pushClip(rectF(clip.x * ratio, clip.y * ratio, clip.w * ratio, clip.h * ratio))
    cv.fillRect(side.form.clientRect, side.form.color)
    side.form.paintTree(cv)
    cv.frameRect(side.form.clientRect, dialog.theme.borderStrong)

proc previewDesign*(before, after, summary, codeDiff: string): string =
  ## Shows the current and the proposed form side by side with the summary and
  ## the code diff. Returns "accept", "refine" or "reject" (also on close).
  ## `before` may be empty for a new form. Raises `ValueError` or `NfmError`,
  ## before any window is shown, for input that cannot be previewed.
  checkText(summary, "The summary", MaxDesignCodeBytes)
  checkText(codeDiff, "The code diff", MaxDesignCodeBytes)
  if after.len == 0: raise newException(ValueError, "There is no proposed form")

  let d = newForm(nil, 1000, 720)
  d.caption = "Review Proposed Design"
  d.position = poScreenCenter
  d.constraints = constraints(minWidth = 640, minHeight = 480)
  var sides: array[2, Side] = [nil, nil]
  defer:
    for side in sides:
      if side != nil and side.form != nil:
        side.form.ui.ctx = nil
        Control(side.form).free()
      if side != nil and side.ctx != nil: side.ctx.close()
    d.freeWindow()

  let bar = newPanel(d)
  bar.align = alTop
  bar.height = 52
  bar.borderStyle = pbNone
  let size = newComboBox(bar, csDropDownList, 56, 10, 120, 32)
  size.items = ["Design", "Compact 80%", "Large 150%"]
  size.itemIndex = 0
  newLabel(bar, "&Size", 12, 10, 40, 32).focusControl = size
  let theme = newComboBox(bar, csDropDownList, 260, 10, 96, 32)
  theme.items = ["Light", "Dark"]
  theme.itemIndex = if relativeLuminance(d.theme.surface) < 0.5'f32: 1 else: 0
  newLabel(bar, "T&heme", 196, 10, 60, 32).focusControl = theme

  let footer = newPanel(d)
  footer.align = alBottom
  footer.height = 56
  footer.borderStyle = pbNone
  footer.padding = spacing(12, 10, 12, 10)
  # No default button: Enter alone must not accept a proposal.
  proc answer(caption: string, choice: ModalResult): Button =
    let b = newButton(footer, caption, 0, 0, 96, 34)
    b.align = alRight
    b.margins = spacing(8, 0, 0, 0)
    b.modalResult = choice
    b
  answer("Re&ject", mrCancel).isCancel = true
  discard answer("Re&fine", mrRetry)
  discard answer("&Accept", mrOk)

  let details = newPageControl(d)
  details.align = alBottom
  details.height = 200
  for (title, text) in [("Summary", summary), ("Code diff", codeDiff)]:
    let memo = newMemo(details.newTabSheet(title))
    memo.align = alClient
    memo.readOnly = true
    memo.text = text

  let views = newPanel(d)
  views.align = alClient
  views.borderStyle = pbNone
  let left = newPanel(views)
  left.align = alLeft
  left.width = 500
  left.borderStyle = pbNone
  let right = newPanel(views)
  right.align = alClient
  right.borderStyle = pbNone
  views.onResize = proc(s: Control) = left.width = views.width / 2
  sides[0] = newSide(d, left, "Current", before, before)
  sides[1] = newSide(d, right, "Proposed", after, before)
  var designSizes: array[2, SizeF]
  for i, side in sides:
    if side.form != nil: designSizes[i] = sizeF(side.form.width, side.form.height)

  proc refresh() =
    if size.itemIndex < 0 or theme.itemIndex < 0: return
    let factor = [1'f32, 0.8, 1.5][size.itemIndex]
    let palette = if theme.itemIndex == 1: themeDark() else: themeLight()
    for i, side in sides:
      if side.form == nil or side.ctx == nil: continue
      side.form.ui.theme = palette
      side.form.width = designSizes[i].w * factor
      side.form.height = designSizes[i].h * factor
      side.form.relayoutAll()
      side.form.layout()
      side.picture.setBounds(12, 12, side.form.width, side.form.height)
      side.picture.invalidate()

  size.onChange = proc(s: Control) = refresh()
  theme.onChange = proc(s: Control) = refresh()
  d.onShow = proc(s: Control) =
    for side in sides:
      if side.form != nil:
        if side.ctx != nil: side.ctx.close()     # shown again
        side.ctx = newRenderContext(d.ctx.renderer, d.ctx.scale)
        side.form.ui.ctx = side.ctx
    refresh()
    d.activeControl = size

  result = case d.showModal()
    of mrOk: "accept"
    of mrRetry: "refine"
    else: "reject"
