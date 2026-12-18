## Read-only Quick Open preview pane (`QuickPreviewPane` + `QuickPreviewView`)
## and compact/wide layout policy helpers.

import std/[os, strutils, tables]
import nimvcl
import nimvcl/controls/textutil
import ./[quickopen, quickpreview, colorschemes]

const
  QuickOpenCompactW* = 560'f32
  QuickOpenCompactH* = 380'f32
  QuickOpenPreviewW* = 940'f32
  QuickOpenPreviewH* = 460'f32
  QuickOpenPreviewMinW* = 700'f32
    ## Dialog width below which the preview pane hides and the list expands.
  QuickOpenHostMinW* = 780'f32
    ## Owner/host width below which Quick Open starts directly in compact mode.
  QuickOpenMinW* = 420'f32
  QuickOpenMinH* = 280'f32
  QuickOpenListRatio* = 0.42'f32
  QuickOpenMinListW* = 220'f32
  QuickOpenMinPreviewW* = 260'f32

  PreviewHeaderH = 28'f32
  DefaultPreviewTabWidth = 2

# --------------------------------------------------------------- layout policy

func shouldStartWithPreview*(initialQuery: string, hostWidth = 0'f32): bool =
  ## Command Palette (`>`) and narrow host windows start in compact mode.
  if parseQuickQuery(initialQuery).mode == qmActions: return false
  if hostWidth > 0 and hostWidth < QuickOpenHostMinW: return false
  true

func shouldShowPreview*(query: string, dialogWidth: float32): bool =
  ## Commands (`>`) and narrow dialog widths stay compact without a preview pane.
  if parseQuickQuery(query).mode == qmActions: return false
  dialogWidth >= QuickOpenPreviewMinW

func quickOpenInitialSize*(initialQuery: string, hostWidth = 0'f32,
                           hostHeight = 0'f32): tuple[w, h: float32, showPreview: bool] =
  ## Initial dialog dimensions and whether the preview pane starts visible.
  let wantPreview = shouldStartWithPreview(initialQuery, hostWidth)
  var w = if wantPreview: QuickOpenPreviewW else: QuickOpenCompactW
  var h = if wantPreview: QuickOpenPreviewH else: QuickOpenCompactH
  if hostWidth > 0:
    let maxW = max(QuickOpenMinW, hostWidth - 40'f32)
    if w > maxW: w = maxW
  if hostHeight > 0:
    let maxH = max(QuickOpenMinH, hostHeight - 40'f32)
    if h > maxH: h = maxH
  let show = wantPreview and w >= QuickOpenPreviewMinW
  if not show and wantPreview:
    w = min(w, QuickOpenCompactW)
    h = min(h, QuickOpenCompactH)
  (w, h, show)

# ------------------------------------------------------------ read-only viewer

type
  QuickPreviewView* = ref object of ScrollingControl
    fExcerpt: QuickPreviewExcerpt
    fNimLexer: Highlighter
    fActiveLexer: Highlighter
    fTokens: seq[seq[Token]]
    fMonoFont: FontSpec
    fHasFont: bool
    fSchemeId: string
    fOverrides: Table[string, TokenOverride]
    fTabWidth: int
    fCell, fRowH, fGutterW: float32
    fMaxCols: int
    fPendingScroll: bool

  QuickPreviewPane* = ref object of Panel
    header*: PaintBox
    codeView*: QuickPreviewView

func excerpt*(v: QuickPreviewView): lent QuickPreviewExcerpt = v.fExcerpt
func excerpt*(p: QuickPreviewPane): lent QuickPreviewExcerpt = p.codeView.fExcerpt

method canFocus*(v: QuickPreviewView): bool = false
method scrollLineSize*(v: QuickPreviewView): SizeF =
  sizeF(max(2 * v.fCell, 16'f32), max(v.fRowH, 18'f32))

proc monoFontOf(v: QuickPreviewView): FontSpec =
  if v.fHasFont: v.fMonoFont else: v.theme.monoFont

proc refreshMetrics(v: QuickPreviewView) =
  let f = v.monoFontOf()
  const probe = repeat("M", 64)
  v.fCell = if v.canMeasure:
              v.renderCtx.measureWidthDevice(probe, f) / probe.len.float32 / v.renderCtx.scale
            else:
              f.size * 0.6'f32
  v.fCell = max(v.fCell, 1'f32)
  v.fRowH = max(v.textHeight(f) + 4'f32, 18'f32)
  let lastNum =
    if v.fExcerpt.status == psReady and v.fExcerpt.lines.len > 0:
      v.fExcerpt.firstLine + v.fExcerpt.lines.len - 1
    else:
      1
  let digits = max(($lastNum).len, 3)
  v.fGutterW = float32(digits) * v.fCell + 18'f32
  if v.fExcerpt.status == psReady and v.fExcerpt.lines.len > 0:
    let contentW = float64(v.fGutterW) + float64(v.fMaxCols + 3) * float64(v.fCell) + 12.0
    let contentH = float64(v.fExcerpt.lines.len) * float64(v.fRowH) + 8.0
    v.setContentSize(contentW, contentH)
  else:
    v.setContentSize(0, 0)

proc scrollTargetIntoView*(v: QuickPreviewView) =
  ## Positions the highlighted target line near the upper-third of the viewport
  ## so context lines both above and below are visible.
  if v.fExcerpt.status != psReady or v.fExcerpt.targetLine <= 0:
    v.fPendingScroll = false
    v.scrollTo(0, 0)
    return
  let idx = v.fExcerpt.targetLine - v.fExcerpt.firstLine
  if idx < 0 or idx >= v.fExcerpt.lines.len:
    v.fPendingScroll = false
    v.scrollTo(0, 0)
    return
  let vpH = v.viewport.h
  if vpH <= 0:
    v.fPendingScroll = true
    return
  let desiredY = max(0.0, float64(idx) * float64(v.fRowH) - float64(vpH) * 0.35)
  v.scrollTo(0, desiredY)
  v.fPendingScroll = false

method beforeLayout*(v: QuickPreviewView) =
  v.refreshMetrics()
  procCall beforeLayout(ScrollingControl(v))
  let pageH = max(v.viewport.h - v.fRowH, v.fRowH)
  v.vScrollBar.largeChange = pageH
  if v.fPendingScroll and v.viewport.h > 0:
    v.scrollTargetIntoView()

proc isNimExt(path: string): bool =
  let ext = path.splitFile.ext.toLowerAscii
  ext in [".nim", ".nims", ".nimble"]

proc setExcerpt*(v: QuickPreviewView, ex: QuickPreviewExcerpt) =
  v.fExcerpt = ex
  v.fTokens.setLen(0)
  v.fMaxCols = 0
  if ex.status == psReady and ex.lines.len > 0:
    let useNim = isNimExt(ex.path)
    if useNim and v.fNimLexer == nil:
      v.fNimLexer = newNimHighlighter()
    v.fActiveLexer = if useNim: v.fNimLexer else: nil
    var state: LexState = 0
    if v.fActiveLexer != nil:
      var scratch: seq[Token]
      for pre in ex.lexPrefixLines:
        scratch.setLen(0)
        state = v.fActiveLexer.lexLine(pre, state, scratch)
    v.fTokens = newSeq[seq[Token]](ex.lines.len)
    for i, line in ex.lines:
      v.fMaxCols = max(v.fMaxCols, visualWidth(line, v.fTabWidth))
      if v.fActiveLexer != nil:
        state = v.fActiveLexer.lexLine(line, state, v.fTokens[i])
  else:
    v.fActiveLexer = nil
  v.refreshMetrics()
  v.fPendingScroll = true
  v.scrollTargetIntoView()
  v.invalidate()

proc applyAppearance*(v: QuickPreviewView, monoFont: FontSpec, hasFont: bool,
                      tabWidth: int, schemeId: string,
                      overrides: Table[string, TokenOverride]) =
  v.fMonoFont = monoFont
  v.fHasFont = hasFont
  v.fTabWidth = clamp(if tabWidth > 0: tabWidth else: DefaultPreviewTabWidth, 1, 16)
  v.fSchemeId = schemeId
  v.fOverrides = overrides
  v.refreshMetrics()
  v.invalidate()

proc fontForToken(base: FontSpec, st: set[FontStyle]): FontSpec {.inline.} =
  result = base
  if fsBold in st: result.style.incl fsBold
  if fsItalic in st: result.style.incl fsItalic

proc drawCodeLine(v: QuickPreviewView, c: Canvas, box: RectF, line: string,
                  tokens: seq[Token], styles: SyntaxStyles, baseFont: FontSpec) =
  if line.len == 0 or box.w <= 0: return
  let offset = float32(v.scrollPosX)
  let tw = v.fTabWidth
  var i = colAtVisual(line, max(0, int(offset / v.fCell)), tw)
  var col = visualCol(line, i, tw)
  var tokIdx = 0
  c.pushClip(box)
  while i < line.len:
    let x = box.x + float32(col) * v.fCell - offset
    if x >= box.right: break
    while tokIdx < tokens.len and tokens[tokIdx].stop <= i:
      inc tokIdx
    let stop = if tokIdx < tokens.len: tokens[tokIdx].stop else: line.len
    let start = i
    let firstCol = col
    if line[i] == '\t':
      col = (col div tw + 1) * tw
      inc i
    else:
      while i < stop and line[i] != '\t' and col - firstCol < 128:
        i = nextBoundary(line, i)
        inc col
    if line[start] != '\t':
      let kind = if tokIdx < tokens.len and tokens[tokIdx].start <= start:
                   tokens[tokIdx].kind
                 else:
                   tkText
      let ts = styles[kind]
      let f = fontForToken(baseFont, ts.style)
      let run = line[start ..< i]
      c.drawText(if '\0' in run: run.replace("\0", "␀") else: run,
                 f, x, box.y + 2'f32, ts.color)
  c.popClip()

method paint*(v: QuickPreviewView, c: Canvas) =
  let t = v.theme
  let scheme = resolveScheme(v.fSchemeId, t, v.fOverrides)
  let bg = if scheme.useThemeBg: t.surface else: scheme.bg
  let isDarkBg = (bg.r.int * 299 + bg.g.int * 587 + bg.b.int * 114) < 128_000
  let gutterBg = if scheme.useThemeBg: t.surfaceAlt
                 else: mix(bg, if isDarkBg: clWhite else: clBlack, 0.05)
  let gutterFg = if scheme.useThemeBg: t.textMuted
                 else: mix(scheme.styles[tkText].color, bg, 0.45)

  c.fillRect(v.clientRect, bg)
  let vp = v.viewport
  if vp.w <= 0 or vp.h <= 0:
    procCall paint(Control(v), c)
    return

  if v.fExcerpt.status != psReady or v.fExcerpt.lines.len == 0:
    let msg = if v.fExcerpt.message.len > 0: v.fExcerpt.message
              else: "Select a file or symbol to preview"
    c.textRect(msg, t.font, vp.inflate(-16'f32), gutterFg, taCenter, vaCenter)
    procCall paint(Control(v), c)
    return

  let mono = v.monoFontOf()
  let monoBold = mono.bold
  let hiBg = mix(bg, t.accent, if isDarkBg: 0.24 else: 0.14)
  let hiGutterBg = mix(gutterBg, t.accent, if isDarkBg: 0.22 else: 0.12)

  c.pushClip(vp)
  # Gutter background + subtle right border
  let gw = min(v.fGutterW, vp.w)
  c.fillRect(rectF(vp.x, vp.y, gw, vp.h), gutterBg)
  if gw < vp.w:
    c.fillRect(rectF(vp.x + gw - 1'f32, vp.y, 1'f32, vp.h), t.border)

  let padTop = 4'f32
  let first = max(0, int((v.scrollPosY - padTop) / float64(v.fRowH)))
  let last = min(v.fExcerpt.lines.high, first + int(vp.h / v.fRowH) + 2)
  let textLeft = vp.x + gw + 8'f32
  let textW = max(0'f32, vp.right - textLeft - 4'f32)

  for k in first .. last:
    let y = vp.y + padTop + float32(float64(k) * float64(v.fRowH) - v.scrollPosY)
    if y + v.fRowH < vp.y or y > vp.bottom: continue
    let lineNum = v.fExcerpt.firstLine + k
    let isTarget = v.fExcerpt.targetLine > 0 and lineNum == v.fExcerpt.targetLine
    if isTarget:
      c.fillRect(rectF(vp.x, y, gw - 1'f32, v.fRowH), hiGutterBg)
      if gw < vp.w:
        c.fillRect(rectF(vp.x + gw, y, vp.w - gw, v.fRowH), hiBg)
      c.fillRect(rectF(vp.x, y, 3'f32, v.fRowH), t.accent)

    let numStr = $lineNum
    let numRect = rectF(vp.x + 4'f32, y, max(0'f32, gw - 11'f32), v.fRowH)
    c.textRect(numStr, if isTarget: monoBold else: mono, numRect,
               if isTarget: t.accent else: gutterFg, taRight, vaCenter)

    if textW > 0:
      let toks = if k < v.fTokens.len: v.fTokens[k] else: @[]
      v.drawCodeLine(c, rectF(textLeft, y, textW, v.fRowH),
                     v.fExcerpt.lines[k], toks, scheme.styles, mono)
  c.popClip()
  procCall paint(Control(v), c)

proc initQuickPreviewView*(v: QuickPreviewView, owner: Component = nil) =
  v.initScrollingControl(owner)
  v.tabStop = false
  v.fTabWidth = DefaultPreviewTabWidth
  v.fSchemeId = "default"
  v.fCell = 8'f32
  v.fRowH = 18'f32
  v.fGutterW = 42'f32
  v.setBounds(0, 0, 420, 320)

proc newQuickPreviewView*(parent: Container = nil, left = 0'f32, top = 0'f32,
                          width = -1'f32, height = -1'f32): QuickPreviewView {.discardable.} =
  new result
  result.initQuickPreviewView(parent)
  result.placeControl(parent, left, top, width, height)

# ---------------------------------------------------------------- preview pane

proc headerTitleText*(ex: QuickPreviewExcerpt): string =
  ## Title shown in the preview header (`rel/path.nim:42 · symbolName`).
  if ex.displayPath.len == 0: return ""
  result = ex.displayPath
  if ex.targetLine > 0:
    result.add ":" & $ex.targetLine
  if ex.symbolName.len > 0:
    result.add "  ·  " & ex.symbolName

proc headerBadgeText*(ex: QuickPreviewExcerpt): string =
  ## Compact right-hand status badge in the preview header.
  if ex.fromUnsaved:
    return "Unsaved"
  case ex.status
  of psReady:
    if ex.lines.len > 0:
      let lastLn = ex.firstLine + ex.lines.len - 1
      if ex.truncatedAbove or ex.truncatedBelow:
        "L" & $ex.firstLine & "–" & $lastLn & " / " & $ex.totalLines
      elif ex.totalLines == 1:
        "1 line"
      else:
        $ex.totalLines & " lines"
    else:
      ""
  of psLoading: "Loading..."
  of psBinary: "Binary"
  of psTooLarge: "Large file"
  of psEmpty:
    if ex.path.len > 0: "Empty" else: ""
  of psMissing: "Missing"
  of psUnreadable: "Unavailable"

proc setExcerpt*(p: QuickPreviewPane, ex: QuickPreviewExcerpt) =
  p.codeView.setExcerpt(ex)
  p.header.invalidate()

proc applyAppearance*(p: QuickPreviewPane, monoFont: FontSpec, hasFont: bool,
                      tabWidth: int, schemeId: string,
                      overrides: Table[string, TokenOverride]) =
  p.codeView.applyAppearance(monoFont, hasFont, tabWidth, schemeId, overrides)
  p.header.invalidate()

proc newQuickPreviewPane*(parent: Container): QuickPreviewPane =
  new result
  result.initPanel(parent)
  result.borderStyle = pbSingle
  result.padding = spacing(0, 0, 0, 0)
  let pane = result

  pane.header = newPaintBox(pane)
  pane.header.align = alTop
  pane.header.height = PreviewHeaderH
  pane.header.onPaint = proc(s: Control, c: Canvas) =
    let t = s.theme
    let r = s.clientRect
    c.fillRect(r, t.surfaceAlt)
    c.fillRect(rectF(r.x, r.bottom - 1'f32, r.w, 1'f32), t.border)
    let ex = pane.codeView.excerpt
    let badge = headerBadgeText(ex)
    var rightReserve = 10'f32
    if badge.len > 0:
      let badgeFont = if ex.fromUnsaved: t.font.bold else: t.font
      let bw = if s.canMeasure: s.textWidth(badge, badgeFont) else: float32(badge.len) * 7'f32
      let pillW = bw + (if ex.fromUnsaved: 14'f32 else: 4'f32)
      let pillX = max(r.x + 8'f32, r.right - pillW - 8'f32)
      if ex.fromUnsaved:
        let pillR = rectF(pillX, r.y + 4'f32, pillW, max(16'f32, r.h - 9'f32))
        c.fillRoundRect(pillR, 4'f32, mix(t.surfaceAlt, t.accent, 0.20))
        c.textRect(badge, badgeFont, pillR, t.accent, taCenter, vaCenter)
      else:
        c.textRect(badge, badgeFont,
                   rectF(pillX, r.y, pillW, r.h - 1'f32),
                   t.textMuted, taRight, vaCenter)
      rightReserve = (r.right - pillX) + 8'f32

    let title = headerTitleText(ex)
    if title.len > 0:
      let titleW = max(0'f32, r.w - 10'f32 - rightReserve)
      if titleW > 0:
        c.textRect(title, t.font.bold, rectF(r.x + 10'f32, r.y, titleW, r.h - 1'f32),
                   t.text, taLeft, vaCenter)

  pane.codeView = newQuickPreviewView(pane)
  pane.codeView.align = alClient
  pane.placeControl(parent, 0, 0, -1, -1)
