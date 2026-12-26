## Procedurally drawn icons of the IDE: no image files. Every icon is drawn in
## a "duotone soft-fill" style: two layers of "inside" tests on a unit square
## (`proc(u, v: float): bool`), a rounded ~1.8 px outline in an accent colour
## over a ~25% tint of the same colour, rasterised at 2x with 3x3
## supersampling into an `ImageList`.
##
## * `makeIdeIcons()`: command, message and project-tree icons (`ic*` constants).
## * `makePaletteIcons()`: one icon per component class of the palette.
##
## Both take `dark`: the bright accents read on a dark toolbar, deeper ones on a
## light toolbar (`ideui.setDark` swaps the images when the theme changes).

import std/[math, tables]
import nimvcl

type
  IconShape* = proc(u, v: float): bool
    ## An "inside" test on the unit square (y down).

  Accent = enum
    acSky, acEmerald, acCoral, acAmber, acIndigo, acError, acWarning, acInfo,
    acSuccess, acViolet, acPink, acNeutral

  IconDef = tuple[stroke, fill: IconShape, accent: Accent]

const
  icNewApp* = 0
  icNewForm* = 1
  icOpen* = 2
  icSave* = 3
  icSaveAll* = 4
  icUndo* = 5
  icRedo* = 6
  icCut* = 7
  icCopy* = 8
  icPaste* = 9
  icDelete* = 10
  icFind* = 11
  icCompile* = 12
  icRun* = 13
  icReset* = 14
  icToggle* = 15
  icProjectMgr* = 16
  icInspectorIc* = 17
  icMessagesIc* = 18
  icError* = 19
  icWarning* = 20
  icHint* = 21
  icInfo* = 22
  icSuccess* = 23
  icPointer* = 24
  icAdd* = 25
  icRemove* = 26
  icOptions* = 27
  icUnit* = 28
  icFormUnit* = 29
  icProject* = 30
  icTreeIc* = 31
  icClose* = 32
  icExit* = 33
  icHelp* = 34
  icPalette* = 35
  icFindFiles* = 36
  icCheck* = 37
  icTheme* = 38
  icFormat* = 39
  icRerun* = 40
  icCount* = 41

  StrokePx = 1.85        ## outline width in display pixels
  FillAlphaDark = 0.28   ## tint of the interior on a dark background
  FillAlphaLight = 0.22  ## ... and on a light one

  Bright: array[Accent, Color] = [
    rgb(0x60, 0xa5, 0xfa),   # sky: folders, windows, forms
    rgb(0x34, 0xd3, 0x99),   # emerald: run, add
    rgb(0xf8, 0x71, 0x71),   # coral: stop, delete, remove
    rgb(0xf5, 0x9e, 0x0b),   # amber: compile / build
    rgb(0x81, 0x8c, 0xf8),   # indigo: save
    rgb(0xef, 0x44, 0x44),   # error
    rgb(0xf5, 0x9e, 0x0b),   # warning
    rgb(0x38, 0xbd, 0xf8),   # info
    rgb(0x22, 0xc5, 0x5e),   # success
    rgb(0xa7, 0x8b, 0xfa),   # violet: data views
    rgb(0xf4, 0x72, 0xb6),   # pink: graphics
    rgb(0x94, 0xa3, 0xb8)]   # neutral slate: edit, view, panels

var gW = StrokePx / 16     ## outline width in unit-square coordinates (per icon size)

proc accentColor(a: Accent, dark: bool): Color =
  ## The bright accents on a dark background; deeper tones of the same hues on
  ## a light one, so both keep their contrast.
  if dark: return Bright[a]
  if a == acNeutral: return rgb(0x64, 0x74, 0x8b)
  mix(Bright[a], rgb(0, 0, 0), 0.24)

# ------------------------------------------------------------------ primitives

proc rc(u, v, x0, y0, x1, y1: float): bool = u >= x0 and u <= x1 and v >= y0 and v <= y1

proc rrect(u, v, x0, y0, x1, y1, r: float): bool =
  ## Inside a rounded rectangle.
  if u < x0 or u > x1 or v < y0 or v > y1: return false
  let r = max(min(r, min(x1 - x0, y1 - y0) / 2), 0)
  let cx = clamp(u, x0 + r, x1 - r)
  let cy = clamp(v, y0 + r, y1 - r)
  (u - cx) * (u - cx) + (v - cy) * (v - cy) <= r * r

proc box(u, v, x0, y0, x1, y1: float, r = 0.12): bool =
  ## The outline of a rounded rectangle (centred on its edge).
  let h = gW / 2
  rrect(u, v, x0 - h, y0 - h, x1 + h, y1 + h, r + h) and
    not rrect(u, v, x0 + h, y0 + h, x1 - h, y1 - h, max(r - h, 0))

proc disc(u, v, cx, cy, r: float): bool = (u - cx) * (u - cx) + (v - cy) * (v - cy) <= r * r

proc circ(u, v, cx, cy, r: float): bool =
  ## The outline of a circle (centred on its edge).
  abs(sqrt((u - cx) * (u - cx) + (v - cy) * (v - cy)) - r) <= gW / 2

proc seg(u, v, x1, y1, x2, y2, w: float): bool =
  ## A line of width `w` with round caps.
  let dx = x2 - x1
  let dy = y2 - y1
  let l2 = dx * dx + dy * dy
  let t = if l2 == 0: 0.0 else: clamp(((u - x1) * dx + (v - y1) * dy) / l2, 0.0, 1.0)
  let px = x1 + t * dx
  let py = y1 + t * dy
  (u - px) * (u - px) + (v - py) * (v - py) <= (w / 2) * (w / 2)

proc ln(u, v, x1, y1, x2, y2: float, k = 1.0): bool = seg(u, v, x1, y1, x2, y2, gW * k)

proc path(u, v: float, pts: openArray[(float, float)], closed = false, k = 1.0): bool =
  ## A stroked polyline (round joins).
  for i in 0 ..< pts.len - 1:
    if seg(u, v, pts[i][0], pts[i][1], pts[i + 1][0], pts[i + 1][1], gW * k): return true
  closed and pts.len > 2 and
    seg(u, v, pts[^1][0], pts[^1][1], pts[0][0], pts[0][1], gW * k)

proc poly(u, v: float, pts: openArray[(float, float)]): bool =
  ## Even-odd point in polygon.
  var j = pts.len - 1
  for i in 0 ..< pts.len:
    let (xi, yi) = pts[i]
    let (xj, yj) = pts[j]
    if (yi > v) != (yj > v) and u < (xj - xi) * (v - yi) / (yj - yi) + xi:
      result = not result
    j = i

proc arc(u, v, cx, cy, r, a0, a1: float): bool =
  ## A stroked arc from angle `a0` to `a1` (degrees, clockwise on screen:
  ## 0 = right, 90 = down), `a1` > `a0`, with round caps.
  if abs(sqrt((u - cx) * (u - cx) + (v - cy) * (v - cy)) - r) <= gW / 2:
    var a = radToDeg(arctan2(v - cy, u - cx))
    while a < a0: a += 360
    if a <= a1: return true
  for t in [a0, a1]:
    if disc(u, v, cx + r * cos(degToRad(t)), cy + r * sin(degToRad(t)), gW / 2): return true

proc scaled(f: IconShape, u, v, ox, oy, s: float): bool =
  ## `f` shrunk by `s` and moved to (`ox`, `oy`), its outline kept as wide.
  let w = gW
  gW = w / s
  result = f((u - ox) / s, (v - oy) / s)
  gW = w

# ------------------------------------------------------------------ rendering

proc makeDuotoneIcon*(size: int, strokeColor, fillColor: Color,
                      strokeShape: IconShape, fillShape: IconShape = nil,
                      fillAlpha = FillAlphaDark): Image =
  ## Renders a two-layer icon at 2x `size`: `strokeShape` opaque in
  ## `strokeColor` over `fillShape` in `fillColor` at `fillAlpha`. Each of the
  ## 3x3 samples of a pixel is outline, fill or empty; the pixel is their mean.
  let n = size * 2
  result = newImage(n, n)
  for y in 0 ..< n:
    for x in 0 ..< n:
      var hs, hf = 0
      for sy in 0 .. 2:
        for sx in 0 .. 2:
          let u = (x.float + (sx.float + 0.5) / 3) / n.float
          let v = (y.float + (sy.float + 0.5) / 3) / n.float
          if strokeShape != nil and strokeShape(u, v): inc hs
          elif fillShape != nil and fillShape(u, v): inc hf
      if hs + hf == 0: continue
      let wS = hs.float / 9
      let wF = hf.float / 9 * fillAlpha
      let a = wS + wF
      template ch(f: untyped): int =
        int(round((strokeColor.f.float * wS + fillColor.f.float * wF) / a))
      result.setPixel(x, y, rgba(ch(r), ch(g), ch(b), int(round(a * 255))))

proc render(size: int, d: IconDef, dark: bool): Image =
  let c = accentColor(d.accent, dark)
  makeDuotoneIcon(size, c, c, d.stroke, d.fill,
                  if dark: FillAlphaDark else: FillAlphaLight)

proc def(stroke, fill: IconShape, accent: Accent): IconDef = (stroke, fill, accent)

# ------------------------------------------------------------------ IDE shapes

const
  folderPts = [(0.1, 0.22), (0.38, 0.22), (0.47, 0.32), (0.9, 0.32), (0.9, 0.8), (0.1, 0.8)]
  floppyPts = [(0.14, 0.14), (0.7, 0.14), (0.86, 0.3), (0.86, 0.86), (0.14, 0.86)]
  trashPts = [(0.22, 0.28), (0.27, 0.88), (0.73, 0.88), (0.78, 0.28)]
  runPts = [(0.3, 0.17), (0.83, 0.5), (0.3, 0.83)]
  warnPts = [(0.5, 0.12), (0.9, 0.84), (0.1, 0.84)]
  pointerPts = [(0.24, 0.08), (0.24, 0.8), (0.42, 0.64), (0.54, 0.9), (0.66, 0.85),
                (0.54, 0.6), (0.78, 0.58)]
  docPts = [(0.2, 0.08), (0.58, 0.08), (0.82, 0.32), (0.82, 0.92), (0.2, 0.92)]

proc winS(u, v: float): bool = box(u, v, 0.1, 0.16, 0.9, 0.84, 0.12) or ln(u, v, 0.1, 0.36, 0.9, 0.36)
proc winF(u, v: float): bool = rrect(u, v, 0.1, 0.16, 0.9, 0.84, 0.12)
proc newAppS(u, v: float): bool =
  winS(u, v) or ln(u, v, 0.5, 0.47, 0.5, 0.73) or ln(u, v, 0.37, 0.6, 0.63, 0.6)
proc formS(u, v: float): bool =
  winS(u, v) or ln(u, v, 0.26, 0.52, 0.56, 0.52) or ln(u, v, 0.26, 0.68, 0.74, 0.68)
proc folderS(u, v: float): bool = path(u, v, folderPts, closed = true)
proc folderF(u, v: float): bool = poly(u, v, folderPts)
proc floppyS(u, v: float): bool =
  path(u, v, floppyPts, closed = true) or
    path(u, v, [(0.32, 0.14), (0.32, 0.34), (0.62, 0.34), (0.62, 0.14)]) or
    path(u, v, [(0.3, 0.86), (0.3, 0.6), (0.7, 0.6), (0.7, 0.86)])
proc floppyF(u, v: float): bool = poly(u, v, floppyPts)
proc saveAllS(u, v: float): bool =
  scaled(floppyS, u, v, 0.22, 0.22, 0.76) or
    (scaled(floppyS, u, v, 0.0, 0.0, 0.76) and not rc(u, v, 0.326 - gW, 0.326 - gW, 1, 1))
proc saveAllF(u, v: float): bool = scaled(floppyF, u, v, 0.22, 0.22, 0.76)
proc undoS(u, v: float): bool =
  ln(u, v, 0.26, 0.32, 0.6, 0.32) or arc(u, v, 0.6, 0.56, 0.24, -90, 90) or
    ln(u, v, 0.6, 0.8, 0.36, 0.8) or path(u, v, [(0.4, 0.16), (0.22, 0.32), (0.4, 0.48)])
proc undoF(u, v: float): bool =
  rc(u, v, 0.4, 0.32, 0.6, 0.8) or (u >= 0.6 and disc(u, v, 0.6, 0.56, 0.24))
proc redoS(u, v: float): bool = undoS(1 - u, v)
proc redoF(u, v: float): bool = undoF(1 - u, v)
proc cutS(u, v: float): bool =
  ln(u, v, 0.3, 0.1, 0.63, 0.61) or ln(u, v, 0.7, 0.1, 0.37, 0.61) or
    circ(u, v, 0.3, 0.74, 0.14) or circ(u, v, 0.7, 0.74, 0.14)
proc cutF(u, v: float): bool = disc(u, v, 0.3, 0.74, 0.14) or disc(u, v, 0.7, 0.74, 0.14)
proc copyS(u, v: float): bool =
  box(u, v, 0.34, 0.3, 0.86, 0.88, 0.1) or
    (box(u, v, 0.14, 0.12, 0.66, 0.7, 0.1) and not rc(u, v, 0.34 - gW, 0.3 - gW, 1, 1))
proc copyF(u, v: float): bool = rrect(u, v, 0.34, 0.3, 0.86, 0.88, 0.1)
proc pasteS(u, v: float): bool =
  (box(u, v, 0.16, 0.18, 0.84, 0.9, 0.1) and not rc(u, v, 0.34, 0.08, 0.66, 0.26)) or
    box(u, v, 0.34, 0.1, 0.66, 0.26, 0.05) or ln(u, v, 0.32, 0.5, 0.68, 0.5) or
    ln(u, v, 0.32, 0.68, 0.58, 0.68)
proc pasteF(u, v: float): bool = rrect(u, v, 0.16, 0.18, 0.84, 0.9, 0.1)
proc trashS(u, v: float): bool =
  ln(u, v, 0.14, 0.28, 0.86, 0.28) or
    path(u, v, [(0.38, 0.28), (0.4, 0.12), (0.6, 0.12), (0.62, 0.28)]) or
    path(u, v, trashPts) or ln(u, v, 0.5, 0.44, 0.5, 0.72)
proc trashF(u, v: float): bool = poly(u, v, trashPts)
proc findS(u, v: float): bool = circ(u, v, 0.42, 0.42, 0.27) or ln(u, v, 0.63, 0.63, 0.86, 0.86, 1.35)
proc findF(u, v: float): bool = disc(u, v, 0.42, 0.42, 0.27)
proc gearS(u, v: float): bool =
  if circ(u, v, 0.5, 0.5, 0.25): return true
  for k in 0 .. 5:
    let a = degToRad(k.float * 60 - 90)
    if ln(u, v, 0.5 + 0.28 * cos(a), 0.5 + 0.28 * sin(a), 0.5 + 0.38 * cos(a),
          0.5 + 0.38 * sin(a), 1.5): return true
proc gearF(u, v: float): bool = disc(u, v, 0.5, 0.5, 0.25)
proc runS(u, v: float): bool = path(u, v, runPts, closed = true)
proc runF(u, v: float): bool = poly(u, v, runPts)
proc stopS(u, v: float): bool = box(u, v, 0.22, 0.22, 0.78, 0.78, 0.12)
proc stopF(u, v: float): bool = rrect(u, v, 0.22, 0.22, 0.78, 0.78, 0.12)
proc toggleS(u, v: float): bool =
  ln(u, v, 0.14, 0.32, 0.82, 0.32) or path(u, v, [(0.66, 0.16), (0.84, 0.32), (0.66, 0.48)]) or
    ln(u, v, 0.86, 0.68, 0.18, 0.68) or path(u, v, [(0.34, 0.52), (0.16, 0.68), (0.34, 0.84)])
proc treeS(u, v: float): bool =
  box(u, v, 0.08, 0.08, 0.42, 0.32, 0.06) or box(u, v, 0.5, 0.38, 0.92, 0.6, 0.06) or
    box(u, v, 0.5, 0.7, 0.92, 0.92, 0.06) or
    path(u, v, [(0.22, 0.32), (0.22, 0.81), (0.5, 0.81)]) or ln(u, v, 0.22, 0.49, 0.5, 0.49)
proc treeF(u, v: float): bool =
  rrect(u, v, 0.08, 0.08, 0.42, 0.32, 0.06) or rrect(u, v, 0.5, 0.38, 0.92, 0.6, 0.06) or
    rrect(u, v, 0.5, 0.7, 0.92, 0.92, 0.06)
proc slidersS(u, v: float): bool =
  ln(u, v, 0.1, 0.22, 0.9, 0.22) or ln(u, v, 0.1, 0.5, 0.9, 0.5) or ln(u, v, 0.1, 0.78, 0.9, 0.78) or
    disc(u, v, 0.66, 0.22, 0.11) or disc(u, v, 0.34, 0.5, 0.11) or disc(u, v, 0.58, 0.78, 0.11)
proc slidersF(u, v: float): bool =
  disc(u, v, 0.66, 0.22, 0.17) or disc(u, v, 0.34, 0.5, 0.17) or disc(u, v, 0.58, 0.78, 0.17)
proc bubbleS(u, v: float): bool =
  (box(u, v, 0.1, 0.14, 0.9, 0.68, 0.14) and not rc(u, v, 0.3 + gW / 2, 0.6, 0.48 - gW / 2, 0.76)) or
    path(u, v, [(0.3, 0.68), (0.26, 0.88), (0.48, 0.68)]) or
    ln(u, v, 0.28, 0.36, 0.72, 0.36) or ln(u, v, 0.28, 0.5, 0.56, 0.5)
proc bubbleF(u, v: float): bool =
  rrect(u, v, 0.1, 0.14, 0.9, 0.68, 0.14) or poly(u, v, [(0.3, 0.68), (0.26, 0.88), (0.48, 0.68)])
proc roundF(u, v: float): bool = disc(u, v, 0.5, 0.5, 0.38)
proc errorS(u, v: float): bool =
  circ(u, v, 0.5, 0.5, 0.38) or ln(u, v, 0.37, 0.37, 0.63, 0.63) or ln(u, v, 0.63, 0.37, 0.37, 0.63)
proc warnS(u, v: float): bool =
  path(u, v, warnPts, closed = true) or ln(u, v, 0.5, 0.4, 0.5, 0.58) or disc(u, v, 0.5, 0.71, gW * 0.65)
proc warnF(u, v: float): bool = poly(u, v, warnPts)
proc hintS(u, v: float): bool =
  arc(u, v, 0.5, 0.4, 0.27, 135, 405) or ln(u, v, 0.309, 0.591, 0.38, 0.7) or
    ln(u, v, 0.691, 0.591, 0.62, 0.7) or ln(u, v, 0.38, 0.72, 0.62, 0.72) or
    ln(u, v, 0.43, 0.88, 0.57, 0.88)
proc hintF(u, v: float): bool =
  disc(u, v, 0.5, 0.4, 0.27) or poly(u, v, [(0.309, 0.591), (0.691, 0.591), (0.62, 0.72), (0.38, 0.72)])
proc infoS(u, v: float): bool =
  circ(u, v, 0.5, 0.5, 0.38) or ln(u, v, 0.5, 0.47, 0.5, 0.68) or disc(u, v, 0.5, 0.32, gW * 0.65)
proc successS(u, v: float): bool =
  circ(u, v, 0.5, 0.5, 0.38) or path(u, v, [(0.33, 0.52), (0.45, 0.64), (0.68, 0.38)])
proc pointerS(u, v: float): bool = path(u, v, pointerPts, closed = true)
proc pointerF(u, v: float): bool = poly(u, v, pointerPts)
proc addS(u, v: float): bool =
  circ(u, v, 0.5, 0.5, 0.38) or ln(u, v, 0.5, 0.33, 0.5, 0.67) or ln(u, v, 0.33, 0.5, 0.67, 0.5)
proc removeS(u, v: float): bool = circ(u, v, 0.5, 0.5, 0.38) or ln(u, v, 0.33, 0.5, 0.67, 0.5)
proc docS(u, v: float): bool =
  path(u, v, docPts, closed = true) or path(u, v, [(0.58, 0.08), (0.58, 0.32), (0.82, 0.32)])
proc docF(u, v: float): bool = poly(u, v, docPts)
proc unitS(u, v: float): bool =
  docS(u, v) or ln(u, v, 0.34, 0.56, 0.68, 0.56) or ln(u, v, 0.34, 0.74, 0.68, 0.74)
proc closeS(u, v: float): bool =
  box(u, v, 0.12, 0.12, 0.88, 0.88, 0.14) or ln(u, v, 0.37, 0.37, 0.63, 0.63) or
    ln(u, v, 0.63, 0.37, 0.37, 0.63)
proc closeF(u, v: float): bool = rrect(u, v, 0.12, 0.12, 0.88, 0.88, 0.14)
proc exitS(u, v: float): bool =
  path(u, v, [(0.5, 0.14), (0.16, 0.14), (0.16, 0.86), (0.5, 0.86)]) or
    ln(u, v, 0.38, 0.5, 0.86, 0.5) or path(u, v, [(0.7, 0.32), (0.88, 0.5), (0.7, 0.68)])
proc exitF(u, v: float): bool = rc(u, v, 0.16, 0.14, 0.5, 0.86)
proc helpS(u, v: float): bool =
  circ(u, v, 0.5, 0.5, 0.4) or arc(u, v, 0.5, 0.39, 0.13, 180, 450) or
    ln(u, v, 0.5, 0.52, 0.5, 0.58) or disc(u, v, 0.5, 0.73, gW * 0.65)
proc helpF(u, v: float): bool = disc(u, v, 0.5, 0.5, 0.4)
proc paletteS(u, v: float): bool =
  box(u, v, 0.1, 0.1, 0.45, 0.45, 0.08) or box(u, v, 0.55, 0.1, 0.9, 0.45, 0.08) or
    box(u, v, 0.1, 0.55, 0.45, 0.9, 0.08) or box(u, v, 0.55, 0.55, 0.9, 0.9, 0.08)
proc paletteF(u, v: float): bool =
  rrect(u, v, 0.1, 0.1, 0.45, 0.45, 0.08) or rrect(u, v, 0.55, 0.1, 0.9, 0.45, 0.08) or
    rrect(u, v, 0.1, 0.55, 0.45, 0.9, 0.08) or rrect(u, v, 0.55, 0.55, 0.9, 0.9, 0.08)
proc findFilesS(u, v: float): bool =
  box(u, v, 0.1, 0.08, 0.56, 0.6, 0.08) or ln(u, v, 0.22, 0.26, 0.44, 0.26) or
    ln(u, v, 0.22, 0.42, 0.36, 0.42) or circ(u, v, 0.62, 0.62, 0.2) or
    ln(u, v, 0.76, 0.76, 0.9, 0.9, 1.35)
proc findFilesF(u, v: float): bool = disc(u, v, 0.62, 0.62, 0.2)
proc checkS(u, v: float): bool =
  box(u, v, 0.12, 0.12, 0.88, 0.88, 0.16) or path(u, v, [(0.3, 0.5), (0.44, 0.64), (0.7, 0.36)])
proc checkF(u, v: float): bool = rrect(u, v, 0.12, 0.12, 0.88, 0.88, 0.16)
proc themeS(u, v: float): bool = circ(u, v, 0.5, 0.5, 0.36) or ln(u, v, 0.5, 0.14, 0.5, 0.86)
proc themeF(u, v: float): bool = disc(u, v, 0.5, 0.5, 0.36) and u >= 0.5
proc formatS(u, v: float): bool =
  # lines of code at tidy indents, and a sparkle for "made neat"
  ln(u, v, 0.1, 0.2, 0.62, 0.2) or ln(u, v, 0.26, 0.4, 0.7, 0.4) or
    ln(u, v, 0.26, 0.6, 0.52, 0.6) or ln(u, v, 0.1, 0.8, 0.5, 0.8) or
    ln(u, v, 0.8, 0.56, 0.8, 0.92) or ln(u, v, 0.62, 0.74, 0.98, 0.74)
proc formatF(u, v: float): bool = disc(u, v, 0.8, 0.74, 0.13)
proc rerunS(u, v: float): bool =
  # circular replay arrow around a small play triangle
  arc(u, v, 0.5, 0.5, 0.36, -60, 225) or
    path(u, v, [(0.62, 0.08), (0.76, 0.24), (0.56, 0.28)]) or
    path(u, v, [(0.42, 0.36), (0.64, 0.5), (0.42, 0.64)], closed = true)
proc rerunF(u, v: float): bool =
  poly(u, v, [(0.42, 0.36), (0.64, 0.5), (0.42, 0.64)])

proc makeIdeIcons*(size = 16, dark = false): ImageList =
  ## Icons in the order of the `ic*` constants; `dark` picks the accents for a
  ## dark background.
  gW = StrokePx / size.float
  result = newImageList(size.float32, size.float32)
  let defs: array[icCount, IconDef] = [
    def(newAppS, winF, acSky),            # icNewApp
    def(formS, winF, acSky),              # icNewForm
    def(folderS, folderF, acSky),         # icOpen
    def(floppyS, floppyF, acIndigo),      # icSave
    def(saveAllS, saveAllF, acIndigo),    # icSaveAll
    def(undoS, undoF, acNeutral),         # icUndo
    def(redoS, redoF, acNeutral),         # icRedo
    def(cutS, cutF, acNeutral),           # icCut
    def(copyS, copyF, acNeutral),         # icCopy
    def(pasteS, pasteF, acNeutral),       # icPaste
    def(trashS, trashF, acCoral),         # icDelete
    def(findS, findF, acNeutral),         # icFind
    def(gearS, gearF, acAmber),           # icCompile
    def(runS, runF, acEmerald),           # icRun
    def(stopS, stopF, acCoral),           # icReset
    def(toggleS, nil, acNeutral),         # icToggle
    def(treeS, treeF, acNeutral),         # icProjectMgr
    def(slidersS, slidersF, acNeutral),   # icInspectorIc
    def(bubbleS, bubbleF, acNeutral),     # icMessagesIc
    def(errorS, roundF, acError),         # icError
    def(warnS, warnF, acWarning),         # icWarning
    def(hintS, hintF, acIndigo),          # icHint
    def(infoS, roundF, acInfo),           # icInfo
    def(successS, roundF, acSuccess),     # icSuccess
    def(pointerS, pointerF, acNeutral),   # icPointer
    def(addS, roundF, acEmerald),         # icAdd
    def(removeS, roundF, acCoral),        # icRemove
    def(slidersS, slidersF, acNeutral),   # icOptions
    def(unitS, docF, acNeutral),          # icUnit
    def(formS, winF, acSky),              # icFormUnit
    def(folderS, folderF, acSky),         # icProject
    def(treeS, treeF, acNeutral),         # icTreeIc
    def(closeS, closeF, acNeutral),       # icClose
    def(exitS, exitF, acNeutral),         # icExit
    def(helpS, helpF, acSky),             # icHelp
    def(paletteS, paletteF, acViolet),    # icPalette
    def(findFilesS, findFilesF, acSky),   # icFindFiles
    def(checkS, checkF, acSuccess),       # icCheck
    def(themeS, themeF, acIndigo),        # icTheme
    def(formatS, formatF, acAmber),       # icFormat
    def(rerunS, rerunF, acEmerald)]       # icRerun
  for d in defs: result.add render(size, d, dark)

# ------------------------------------------------------------------ palette

const
  pagesPts = [(0.08, 0.9), (0.08, 0.12), (0.44, 0.12), (0.44, 0.32), (0.92, 0.32), (0.92, 0.9)]
  pencilPts = [(0.72, 0.12), (0.88, 0.28), (0.34, 0.82), (0.12, 0.88), (0.18, 0.66)]
  mountainPts = [(0.12, 0.82), (0.36, 0.52), (0.56, 0.72), (0.68, 0.6), (0.88, 0.82)]
  boltPts = [(0.6, 0.06), (0.2, 0.56), (0.46, 0.56), (0.38, 0.94), (0.8, 0.42), (0.54, 0.42)]

proc pLabelS(u, v: float): bool =
  path(u, v, [(0.2, 0.86), (0.5, 0.14), (0.8, 0.86)]) or ln(u, v, 0.32, 0.6, 0.68, 0.6)
proc pLabelF(u, v: float): bool = poly(u, v, [(0.5, 0.14), (0.31, 0.6), (0.69, 0.6)])
proc fieldF(u, v: float): bool = rrect(u, v, 0.08, 0.28, 0.92, 0.72, 0.1)
proc pEditS(u, v: float): bool = box(u, v, 0.08, 0.28, 0.92, 0.72, 0.1) or ln(u, v, 0.26, 0.4, 0.26, 0.6)
proc sheetF(u, v: float): bool = rrect(u, v, 0.1, 0.1, 0.9, 0.9, 0.1)
proc pMemoS(u, v: float): bool =
  box(u, v, 0.1, 0.1, 0.9, 0.9, 0.1) or ln(u, v, 0.26, 0.32, 0.74, 0.32) or
    ln(u, v, 0.26, 0.5, 0.74, 0.5) or ln(u, v, 0.26, 0.68, 0.56, 0.68)
proc pButtonS(u, v: float): bool = box(u, v, 0.08, 0.28, 0.92, 0.72, 0.2) or ln(u, v, 0.34, 0.5, 0.66, 0.5)
proc pButtonF(u, v: float): bool = rrect(u, v, 0.08, 0.28, 0.92, 0.72, 0.2)
proc pCheckS(u, v: float): bool =
  box(u, v, 0.14, 0.14, 0.86, 0.86, 0.14) or path(u, v, [(0.3, 0.5), (0.44, 0.64), (0.7, 0.36)])
proc pCheckF(u, v: float): bool = rrect(u, v, 0.14, 0.14, 0.86, 0.86, 0.14)
proc pRadioS(u, v: float): bool = circ(u, v, 0.5, 0.5, 0.36) or disc(u, v, 0.5, 0.5, 0.15)
proc pRadioF(u, v: float): bool = disc(u, v, 0.5, 0.5, 0.36)
proc pToggleS(u, v: float): bool = box(u, v, 0.08, 0.28, 0.92, 0.72, 0.22) or disc(u, v, 0.7, 0.5, 0.13)
proc pToggleF(u, v: float): bool = rrect(u, v, 0.08, 0.28, 0.92, 0.72, 0.22)
proc pSegmentedS(u, v: float): bool =
  box(u, v, 0.06, 0.28, 0.94, 0.72, 0.12) or ln(u, v, 0.36, 0.28, 0.36, 0.72) or
    ln(u, v, 0.64, 0.28, 0.64, 0.72)
proc pSegmentedF(u, v: float): bool = rc(u, v, 0.36, 0.28, 0.64, 0.72)
proc pListBoxS(u, v: float): bool =
  box(u, v, 0.1, 0.08, 0.9, 0.92, 0.1) or ln(u, v, 0.28, 0.26, 0.72, 0.26) or
    ln(u, v, 0.28, 0.5, 0.72, 0.5) or ln(u, v, 0.28, 0.74, 0.72, 0.74)
proc pListBoxF(u, v: float): bool = rrect(u, v, 0.2, 0.39, 0.8, 0.61, 0.05)
proc pComboS(u, v: float): bool =
  box(u, v, 0.06, 0.28, 0.94, 0.72, 0.1) or ln(u, v, 0.64, 0.28, 0.64, 0.72) or
    path(u, v, [(0.72, 0.45), (0.79, 0.55), (0.86, 0.45)])
proc pComboF(u, v: float): bool = rrect(u, v, 0.06, 0.28, 0.94, 0.72, 0.1)
proc pScrollBarS(u, v: float): bool =
  box(u, v, 0.3, 0.06, 0.7, 0.94, 0.2) or rrect(u, v, 0.42, 0.26, 0.58, 0.56, 0.08)
proc pScrollBarF(u, v: float): bool = rrect(u, v, 0.3, 0.06, 0.7, 0.94, 0.2)
proc pGroupBoxS(u, v: float): bool =
  (box(u, v, 0.08, 0.3, 0.92, 0.9, 0.1) and not rc(u, v, 0.16, 0.1, 0.56, 0.45)) or
    ln(u, v, 0.28, 0.3, 0.44, 0.3)
proc pGroupBoxF(u, v: float): bool = rrect(u, v, 0.08, 0.3, 0.92, 0.9, 0.1)
proc pPanelS(u, v: float): bool =
  box(u, v, 0.08, 0.18, 0.92, 0.82, 0.1) or ln(u, v, 0.26, 0.64, 0.74, 0.64)
proc pPanelF(u, v: float): bool = rrect(u, v, 0.08, 0.18, 0.92, 0.82, 0.1)
proc pMainMenuS(u, v: float): bool =
  box(u, v, 0.08, 0.12, 0.92, 0.88, 0.1) or ln(u, v, 0.08, 0.38, 0.92, 0.38) or
    ln(u, v, 0.24, 0.25, 0.36, 0.25) or ln(u, v, 0.52, 0.25, 0.64, 0.25)
proc pMainMenuF(u, v: float): bool = rrect(u, v, 0.08, 0.12, 0.92, 0.88, 0.1) and v <= 0.38
proc pPopupS(u, v: float): bool =
  box(u, v, 0.2, 0.08, 0.8, 0.92, 0.1) or ln(u, v, 0.34, 0.28, 0.66, 0.28) or
    ln(u, v, 0.34, 0.5, 0.66, 0.5) or ln(u, v, 0.34, 0.72, 0.56, 0.72)
proc pPopupF(u, v: float): bool = rrect(u, v, 0.2, 0.08, 0.8, 0.92, 0.1)
proc pLinkLabelS(u, v: float): bool =   # the label's A, underlined
  pLabelS(u, v * 1.25) or ln(u, v, 0.1, 0.9, 0.9, 0.9)
proc pLinkLabelF(u, v: float): bool = pLabelF(u, v * 1.25)
proc pBevelS(u, v: float): bool = ln(u, v, 0.08, 0.36, 0.92, 0.36) or ln(u, v, 0.08, 0.64, 0.92, 0.64)
proc pBevelF(u, v: float): bool = rc(u, v, 0.08, 0.36, 0.92, 0.64)
proc pImageS(u, v: float): bool =
  box(u, v, 0.08, 0.14, 0.92, 0.86, 0.1) or
    path(u, v, [(0.12, 0.78), (0.36, 0.52), (0.56, 0.72), (0.68, 0.6), (0.88, 0.8)]) or
    disc(u, v, 0.66, 0.36, 0.08)
proc pImageF(u, v: float): bool = poly(u, v, mountainPts) and v <= 0.86
proc pPaintBoxS(u, v: float): bool =
  path(u, v, pencilPts, closed = true) or ln(u, v, 0.62, 0.22, 0.78, 0.38)
proc pPaintBoxF(u, v: float): bool = poly(u, v, pencilPts)
proc pSpinS(u, v: float): bool =
  box(u, v, 0.06, 0.24, 0.94, 0.76, 0.1) or ln(u, v, 0.66, 0.24, 0.66, 0.76) or
    path(u, v, [(0.73, 0.44), (0.8, 0.36), (0.87, 0.44)]) or
    path(u, v, [(0.73, 0.56), (0.8, 0.64), (0.87, 0.56)]) or ln(u, v, 0.2, 0.5, 0.46, 0.5)
proc pSpinF(u, v: float): bool = rrect(u, v, 0.06, 0.24, 0.94, 0.76, 0.1)
proc pTrackS(u, v: float): bool =
  (ln(u, v, 0.08, 0.5, 0.92, 0.5) and not disc(u, v, 0.6, 0.5, 0.17 + gW / 2)) or
    circ(u, v, 0.6, 0.5, 0.17)
proc pTrackF(u, v: float): bool = disc(u, v, 0.6, 0.5, 0.17)
proc pProgressS(u, v: float): bool =
  box(u, v, 0.06, 0.32, 0.94, 0.68, 0.16) or rrect(u, v, 0.17, 0.44, 0.58, 0.56, 0.06)
proc pProgressF(u, v: float): bool = rrect(u, v, 0.06, 0.32, 0.94, 0.68, 0.16)
proc pScrollBoxS(u, v: float): bool =
  box(u, v, 0.08, 0.08, 0.92, 0.92, 0.1) or ln(u, v, 0.76, 0.22, 0.76, 0.5) or
    ln(u, v, 0.22, 0.76, 0.5, 0.76)
proc pSplitterS(u, v: float): bool =
  ln(u, v, 0.5, 0.08, 0.5, 0.92) or path(u, v, [(0.32, 0.32), (0.14, 0.5), (0.32, 0.68)]) or
    path(u, v, [(0.68, 0.32), (0.86, 0.5), (0.68, 0.68)])
proc pSplitterF(u, v: float): bool = rc(u, v, 0.4, 0.1, 0.6, 0.9)
proc pStatusS(u, v: float): bool =
  box(u, v, 0.06, 0.14, 0.94, 0.86, 0.1) or ln(u, v, 0.06, 0.64, 0.94, 0.64) or
    ln(u, v, 0.5, 0.64, 0.5, 0.86)
proc pStatusF(u, v: float): bool = rrect(u, v, 0.06, 0.14, 0.94, 0.86, 0.1) and v >= 0.64
proc pToolBarS(u, v: float): bool =
  box(u, v, 0.06, 0.28, 0.94, 0.72, 0.12) or rrect(u, v, 0.18, 0.42, 0.32, 0.58, 0.03) or
    rrect(u, v, 0.43, 0.42, 0.57, 0.58, 0.03) or rrect(u, v, 0.68, 0.42, 0.82, 0.58, 0.03)
proc pToolBarF(u, v: float): bool = rrect(u, v, 0.06, 0.28, 0.94, 0.72, 0.12)
proc pPagesS(u, v: float): bool =
  path(u, v, pagesPts, closed = true) or path(u, v, [(0.44, 0.18), (0.72, 0.18), (0.72, 0.32)])
proc pPagesF(u, v: float): bool = poly(u, v, pagesPts)
proc pGridS(u, v: float): bool =
  box(u, v, 0.08, 0.1, 0.92, 0.9, 0.08) or ln(u, v, 0.08, 0.37, 0.92, 0.37) or
    ln(u, v, 0.08, 0.63, 0.92, 0.63) or ln(u, v, 0.36, 0.1, 0.36, 0.9) or ln(u, v, 0.64, 0.1, 0.64, 0.9)
proc pGridF(u, v: float): bool = rrect(u, v, 0.08, 0.1, 0.92, 0.9, 0.08) and v <= 0.37
proc pDrawGridF(u, v: float): bool = rc(u, v, 0.36, 0.37, 0.64, 0.63)
proc pListViewS(u, v: float): bool =
  for i in 0 .. 2:
    let y = 0.12 + i.float * 0.28
    if rrect(u, v, 0.1, y, 0.28, y + 0.18, 0.04) or ln(u, v, 0.42, y + 0.09, 0.9, y + 0.09): return true
proc pListViewF(u, v: float): bool = rrect(u, v, 0.04, 0.38, 0.96, 0.62, 0.06)
proc pCodeS(u, v: float): bool =
  path(u, v, [(0.34, 0.26), (0.12, 0.5), (0.34, 0.74)]) or
    path(u, v, [(0.66, 0.26), (0.88, 0.5), (0.66, 0.74)]) or ln(u, v, 0.57, 0.2, 0.43, 0.8)
proc pRichViewS(u, v: float): bool =
  docS(u, v) or ln(u, v, 0.32, 0.36, 0.5, 0.36, 1.3) or ln(u, v, 0.32, 0.56, 0.7, 0.56) or
    ln(u, v, 0.32, 0.74, 0.7, 0.74)
proc pTimerS(u, v: float): bool =
  circ(u, v, 0.5, 0.54, 0.34) or path(u, v, [(0.5, 0.36), (0.5, 0.54), (0.64, 0.62)]) or
    ln(u, v, 0.42, 0.1, 0.58, 0.1)
proc pTimerF(u, v: float): bool = disc(u, v, 0.5, 0.54, 0.34)
proc pImageListS(u, v: float): bool =
  (box(u, v, 0.08, 0.08, 0.6, 0.6, 0.08) and not rc(u, v, 0.34 - gW, 0.34 - gW, 1, 1)) or
    box(u, v, 0.34, 0.34, 0.92, 0.92, 0.08) or
    path(u, v, [(0.4, 0.84), (0.56, 0.66), (0.68, 0.78), (0.86, 0.6)])
proc pImageListF(u, v: float): bool = rrect(u, v, 0.34, 0.34, 0.92, 0.92, 0.08)
proc pActionListS(u, v: float): bool = path(u, v, boltPts, closed = true)
proc pActionListF(u, v: float): bool = poly(u, v, boltPts)
proc pDataModuleS(u, v: float): bool =
  box(u, v, 0.14, 0.12, 0.86, 0.34, 0.1) or box(u, v, 0.14, 0.4, 0.86, 0.62, 0.1) or
    box(u, v, 0.14, 0.68, 0.86, 0.9, 0.1)
proc pDataModuleF(u, v: float): bool =
  rrect(u, v, 0.14, 0.12, 0.86, 0.34, 0.1) or rrect(u, v, 0.14, 0.4, 0.86, 0.62, 0.1) or
    rrect(u, v, 0.14, 0.68, 0.86, 0.9, 0.1)
proc pCheckListS(u, v: float): bool =
  if box(u, v, 0.1, 0.08, 0.9, 0.92, 0.1): return true
  for i in 0 .. 2:
    let y = 0.28 + i.float * 0.22
    if box(u, v, 0.22, y - 0.06, 0.34, y + 0.06, 0.02) or ln(u, v, 0.46, y, 0.78, y): return true
  false
proc pCheckListF(u, v: float): bool =
  rrect(u, v, 0.22, 0.22, 0.34, 0.34, 0.02) or rrect(u, v, 0.22, 0.66, 0.34, 0.78, 0.02)
proc pRadioGroupS(u, v: float): bool =
  pGroupBoxS(u, v) or circ(u, v, 0.3, 0.5, 0.075) or disc(u, v, 0.3, 0.5, 0.03) or
    ln(u, v, 0.48, 0.5, 0.76, 0.5) or circ(u, v, 0.3, 0.72, 0.075) or
    ln(u, v, 0.48, 0.72, 0.72, 0.72)
proc pCheckGroupS(u, v: float): bool =
  pGroupBoxS(u, v) or box(u, v, 0.23, 0.43, 0.37, 0.57, 0.02) or
    ln(u, v, 0.48, 0.5, 0.76, 0.5) or box(u, v, 0.23, 0.65, 0.37, 0.79, 0.02) or
    ln(u, v, 0.48, 0.72, 0.72, 0.72)
proc pFileEditS(u, v: float): bool =
  box(u, v, 0.06, 0.26, 0.94, 0.74, 0.1) or ln(u, v, 0.64, 0.26, 0.64, 0.74) or
    ln(u, v, 0.18, 0.5, 0.5, 0.5) or disc(u, v, 0.74, 0.5, gW * 0.45) or
    disc(u, v, 0.85, 0.5, gW * 0.45)
proc pFileEditF(u, v: float): bool = rrect(u, v, 0.06, 0.26, 0.94, 0.74, 0.1)
proc pDirEditS(u, v: float): bool =
  box(u, v, 0.06, 0.26, 0.94, 0.74, 0.1) or ln(u, v, 0.58, 0.26, 0.58, 0.74) or
    ln(u, v, 0.18, 0.5, 0.46, 0.5) or scaled(folderS, u, v, 0.62, 0.34, 0.32)
proc pDirEditF(u, v: float): bool = rrect(u, v, 0.58, 0.26, 0.94, 0.74, 0.1)
proc pFloatSpinS(u, v: float): bool =
  box(u, v, 0.06, 0.24, 0.94, 0.76, 0.1) or ln(u, v, 0.66, 0.24, 0.66, 0.76) or
    path(u, v, [(0.73, 0.44), (0.8, 0.36), (0.87, 0.44)]) or
    path(u, v, [(0.73, 0.56), (0.8, 0.64), (0.87, 0.56)]) or
    ln(u, v, 0.18, 0.5, 0.3, 0.5) or disc(u, v, 0.39, 0.58, gW * 0.55) or
    ln(u, v, 0.48, 0.5, 0.56, 0.5)
proc pCalendarS(u, v: float): bool =
  if box(u, v, 0.1, 0.18, 0.9, 0.9, 0.1) or ln(u, v, 0.1, 0.38, 0.9, 0.38) or
      ln(u, v, 0.32, 0.08, 0.32, 0.24) or ln(u, v, 0.68, 0.08, 0.68, 0.24):
    return true
  for r in 0 .. 1:
    for c in 0 .. 2:
      if disc(u, v, 0.28 + c.float * 0.22, 0.54 + r.float * 0.18, gW * 0.45):
        return true
  false
proc pCalendarF(u, v: float): bool = rrect(u, v, 0.1, 0.18, 0.9, 0.9, 0.1) and v <= 0.38
proc pDateEditS(u, v: float): bool =
  box(u, v, 0.06, 0.26, 0.94, 0.74, 0.1) or ln(u, v, 0.58, 0.26, 0.58, 0.74) or
    ln(u, v, 0.16, 0.5, 0.28, 0.5) or ln(u, v, 0.38, 0.5, 0.48, 0.5) or
    box(u, v, 0.67, 0.38, 0.86, 0.64, 0.03) or ln(u, v, 0.67, 0.47, 0.86, 0.47)
proc pCollapsibleS(u, v: float): bool =
  box(u, v, 0.08, 0.12, 0.92, 0.88, 0.1) or ln(u, v, 0.08, 0.4, 0.92, 0.4) or
    path(u, v, [(0.2, 0.23), (0.27, 0.3), (0.34, 0.23)]) or ln(u, v, 0.46, 0.26, 0.78, 0.26)
proc pCollapsibleF(u, v: float): bool = rrect(u, v, 0.08, 0.12, 0.92, 0.88, 0.1) and v <= 0.4
proc pAccordionS(u, v: float): bool =
  box(u, v, 0.08, 0.1, 0.92, 0.28, 0.06) or box(u, v, 0.08, 0.34, 0.92, 0.66, 0.06) or
    box(u, v, 0.08, 0.72, 0.92, 0.9, 0.06) or ln(u, v, 0.22, 0.48, 0.64, 0.48)
proc pAccordionF(u, v: float): bool = rrect(u, v, 0.08, 0.34, 0.92, 0.66, 0.06)
proc pBusyS(u, v: float): bool =
  arc(u, v, 0.5, 0.5, 0.34, -90, 175) or disc(u, v, 0.2, 0.34, gW * 0.48) or
    disc(u, v, 0.33, 0.2, gW * 0.42)
proc pBusyF(u, v: float): bool = disc(u, v, 0.5, 0.5, 0.2)
proc pToastS(u, v: float): bool =
  box(u, v, 0.08, 0.22, 0.92, 0.78, 0.16) or disc(u, v, 0.25, 0.5, 0.065) or
    ln(u, v, 0.42, 0.42, 0.78, 0.42) or ln(u, v, 0.42, 0.58, 0.66, 0.58)
proc pToastF(u, v: float): bool = rrect(u, v, 0.08, 0.22, 0.92, 0.78, 0.16)
proc pShapeS(u, v: float): bool =
  box(u, v, 0.12, 0.36, 0.62, 0.86, 0.06) or circ(u, v, 0.62, 0.38, 0.26)
proc pShapeF(u, v: float): bool =
  disc(u, v, 0.62, 0.38, 0.26) or rrect(u, v, 0.12, 0.36, 0.62, 0.86, 0.06)
proc pChartS(u, v: float): bool =
  path(u, v, [(0.12, 0.14), (0.12, 0.86), (0.9, 0.86)]) or
    box(u, v, 0.24, 0.58, 0.38, 0.86, 0.02) or
    box(u, v, 0.48, 0.38, 0.62, 0.86, 0.02) or
    box(u, v, 0.72, 0.2, 0.86, 0.86, 0.02)
proc pChartF(u, v: float): bool =
  rc(u, v, 0.24, 0.58, 0.38, 0.86) or rc(u, v, 0.48, 0.38, 0.62, 0.86) or
    rc(u, v, 0.72, 0.2, 0.86, 0.86)

proc pMaskS(u, v: float): bool =        # a field with blanks to fill in
  box(u, v, 0.06, 0.26, 0.94, 0.74, 0.1) or ln(u, v, 0.18, 0.6, 0.32, 0.6) or
    ln(u, v, 0.43, 0.6, 0.57, 0.6) or ln(u, v, 0.68, 0.6, 0.82, 0.6)
proc pMaskF(u, v: float): bool = rrect(u, v, 0.06, 0.26, 0.94, 0.74, 0.1)
proc pSearchEditS(u, v: float): bool =
  box(u, v, 0.06, 0.24, 0.94, 0.76, 0.1) or circ(u, v, 0.27, 0.46, 0.09) or
    ln(u, v, 0.34, 0.53, 0.41, 0.61) or ln(u, v, 0.56, 0.5, 0.82, 0.5)
proc pSearchEditF(u, v: float): bool = disc(u, v, 0.27, 0.46, 0.09)
proc pShortcutS(u, v: float): bool =    # two keys, one behind the other
  box(u, v, 0.08, 0.36, 0.56, 0.84, 0.08) or path(u, v, [(0.24, 0.62), (0.32, 0.54), (0.4, 0.62)]) or
    path(u, v, [(0.36, 0.24), (0.42, 0.16), (0.86, 0.16), (0.92, 0.22), (0.92, 0.58),
                (0.86, 0.66), (0.7, 0.66)])
proc pShortcutF(u, v: float): bool = rrect(u, v, 0.08, 0.36, 0.56, 0.84, 0.08)
proc pTimeEditS(u, v: float): bool =
  box(u, v, 0.06, 0.24, 0.94, 0.76, 0.1) or circ(u, v, 0.68, 0.5, 0.15) or
    path(u, v, [(0.68, 0.41), (0.68, 0.5), (0.75, 0.53)]) or ln(u, v, 0.18, 0.5, 0.38, 0.5)
proc pTimeEditF(u, v: float): bool = disc(u, v, 0.68, 0.5, 0.15)
proc pRangeS(u, v: float): bool =
  ln(u, v, 0.06, 0.5, 0.2, 0.5) or circ(u, v, 0.32, 0.5, 0.12) or
    ln(u, v, 0.44, 0.5, 0.56, 0.5) or circ(u, v, 0.68, 0.5, 0.12) or ln(u, v, 0.8, 0.5, 0.94, 0.5)
proc pRangeF(u, v: float): bool = disc(u, v, 0.32, 0.5, 0.12) or disc(u, v, 0.68, 0.5, 0.12)
proc pValueListS(u, v: float): bool =
  box(u, v, 0.08, 0.12, 0.92, 0.88, 0.08) or ln(u, v, 0.42, 0.12, 0.42, 0.88) or
    ln(u, v, 0.54, 0.32, 0.8, 0.32) or ln(u, v, 0.54, 0.5, 0.7, 0.5) or
    ln(u, v, 0.54, 0.68, 0.8, 0.68)
proc pValueListF(u, v: float): bool = rrect(u, v, 0.08, 0.12, 0.92, 0.88, 0.08) and u <= 0.42
proc pDataSourceS(u, v: float): bool =  # stacked records with an arrow out
  box(u, v, 0.08, 0.12, 0.62, 0.3, 0.05) or box(u, v, 0.08, 0.41, 0.62, 0.59, 0.05) or
    box(u, v, 0.08, 0.7, 0.62, 0.88, 0.05) or ln(u, v, 0.7, 0.5, 0.94, 0.5) or
    path(u, v, [(0.84, 0.4), (0.94, 0.5), (0.84, 0.6)])
proc pDataSourceF(u, v: float): bool = rrect(u, v, 0.08, 0.41, 0.62, 0.59, 0.05)
proc pValidatorS(u, v: float): bool =   # a shield with a tick
  path(u, v, [(0.5, 0.08), (0.86, 0.2), (0.86, 0.52), (0.72, 0.76), (0.5, 0.92), (0.28, 0.76),
              (0.14, 0.52), (0.14, 0.2), (0.5, 0.08)]) or
    path(u, v, [(0.34, 0.48), (0.46, 0.6), (0.67, 0.36)])
proc pValidatorF(u, v: float): bool =
  poly(u, v, [(0.5, 0.08), (0.86, 0.2), (0.86, 0.52), (0.72, 0.76), (0.5, 0.92), (0.28, 0.76),
              (0.14, 0.52), (0.14, 0.2)])

proc pTaskDialogS(u, v: float): bool =  # a dialog with two buttons and a tick
  box(u, v, 0.06, 0.12, 0.94, 0.88, 0.08) or path(u, v, [(0.18, 0.36), (0.26, 0.44), (0.4, 0.26)]) or
    ln(u, v, 0.52, 0.34, 0.82, 0.34) or box(u, v, 0.18, 0.6, 0.46, 0.76, 0.04) or
    box(u, v, 0.56, 0.6, 0.84, 0.76, 0.04)
proc pTaskDialogF(u, v: float): bool = rrect(u, v, 0.56, 0.6, 0.84, 0.76, 0.04)
proc pFormStorageS(u, v: float): bool = # a window with an arrow into a tray
  box(u, v, 0.14, 0.08, 0.86, 0.5, 0.06) or ln(u, v, 0.14, 0.2, 0.86, 0.2) or
    ln(u, v, 0.5, 0.32, 0.5, 0.74) or path(u, v, [(0.38, 0.62), (0.5, 0.74), (0.62, 0.62)]) or
    path(u, v, [(0.1, 0.7), (0.1, 0.92), (0.9, 0.92), (0.9, 0.7)])
proc pFormStorageF(u, v: float): bool = rrect(u, v, 0.14, 0.08, 0.86, 0.2, 0.06)
proc pNotifierS(u, v: float): bool =    # a bell
  path(u, v, [(0.14, 0.72), (0.26, 0.58), (0.28, 0.36), (0.38, 0.2), (0.5, 0.15), (0.62, 0.2),
              (0.72, 0.36), (0.74, 0.58), (0.86, 0.72), (0.14, 0.72)]) or
    path(u, v, [(0.42, 0.82), (0.5, 0.89), (0.58, 0.82)])
proc pNotifierF(u, v: float): bool =
  poly(u, v, [(0.14, 0.72), (0.26, 0.58), (0.28, 0.36), (0.38, 0.2), (0.5, 0.15), (0.62, 0.2),
              (0.72, 0.36), (0.74, 0.58), (0.86, 0.72)])
proc pPrintDialogS(u, v: float): bool = # a printer
  path(u, v, [(0.28, 0.4), (0.28, 0.1), (0.72, 0.1), (0.72, 0.4)]) or
    path(u, v, [(0.28, 0.72), (0.08, 0.72), (0.08, 0.4), (0.92, 0.4), (0.92, 0.72), (0.72, 0.72)]) or
    box(u, v, 0.28, 0.58, 0.72, 0.9, 0.04)
proc pPrintDialogF(u, v: float): bool = rrect(u, v, 0.08, 0.4, 0.92, 0.58, 0.04)
proc pShellTreeS(u, v: float): bool =  # a folder with two more below it
  scaled(folderS, u, v, 0.02, 0.0, 0.46) or scaled(folderS, u, v, 0.52, 0.3, 0.4) or
    scaled(folderS, u, v, 0.52, 0.62, 0.4) or
    path(u, v, [(0.22, 0.46), (0.22, 0.84), (0.46, 0.84)]) or ln(u, v, 0.22, 0.54, 0.46, 0.54)
proc pShellTreeF(u, v: float): bool = rrect(u, v, 0.08, 0.14, 0.42, 0.38, 0.04)
proc pShellListS(u, v: float): bool =  # a folder over the lines of a list
  scaled(folderS, u, v, 0.02, 0.02, 0.5) or ln(u, v, 0.62, 0.22, 0.92, 0.22) or
    ln(u, v, 0.62, 0.4, 0.92, 0.4) or ln(u, v, 0.1, 0.64, 0.92, 0.64) or
    ln(u, v, 0.1, 0.86, 0.92, 0.86)
proc pShellListF(u, v: float): bool = rrect(u, v, 0.08, 0.16, 0.46, 0.42, 0.04)

proc makePaletteIcons*(size = 16, dark = false): tuple[images: ImageList, index: Table[string, int]] =
  ## One icon per palette class, plus "Form" (the form itself); `index` maps a
  ## class name to its image index (-1 is returned by `iconOf` for unknown names).
  gW = StrokePx / size.float
  result.images = newImageList(size.float32, size.float32)
  let defs: seq[(string, IconDef)] = @[
    ("LinkLabel", def(pLinkLabelS, pLinkLabelF, acSky)),
    ("MaskEdit", def(pMaskS, pMaskF, acSky)),
    ("SearchEdit", def(pSearchEditS, pSearchEditF, acSky)),
    ("ShortcutEdit", def(pShortcutS, pShortcutF, acNeutral)),
    ("TimeEdit", def(pTimeEditS, pTimeEditF, acSky)),
    ("RangeSlider", def(pRangeS, pRangeF, acEmerald)),
    ("ValueListEditor", def(pValueListS, pValueListF, acViolet)),
    ("DataSource", def(pDataSourceS, pDataSourceF, acIndigo)),
    ("Validator", def(pValidatorS, pValidatorF, acEmerald)),
    ("TaskDialog", def(pTaskDialogS, pTaskDialogF, acIndigo)),
    ("PrintDialog", def(pPrintDialogS, pPrintDialogF, acIndigo)),
    ("ShellTreeView", def(pShellTreeS, pShellTreeF, acAmber)),
    ("ShellListView", def(pShellListS, pShellListF, acAmber)),
    ("FormStorage", def(pFormStorageS, pFormStorageF, acViolet)),
    ("Notifier", def(pNotifierS, pNotifierF, acIndigo)),
    ("Label", def(pLabelS, pLabelF, acSky)), ("Edit", def(pEditS, fieldF, acSky)),
    ("Memo", def(pMemoS, sheetF, acSky)), ("Button", def(pButtonS, pButtonF, acEmerald)),
    ("CheckBox", def(pCheckS, pCheckF, acEmerald)), ("RadioButton", def(pRadioS, pRadioF, acEmerald)),
    ("ToggleSwitch", def(pToggleS, pToggleF, acEmerald)),
    ("SegmentedControl", def(pSegmentedS, pSegmentedF, acEmerald)),
    ("ListBox", def(pListBoxS, pListBoxF, acSky)), ("ComboBox", def(pComboS, pComboF, acSky)),
    ("ScrollBar", def(pScrollBarS, pScrollBarF, acNeutral)),
    ("GroupBox", def(pGroupBoxS, pGroupBoxF, acAmber)), ("Panel", def(pPanelS, pPanelF, acAmber)),
    ("MainMenu", def(pMainMenuS, pMainMenuF, acIndigo)), ("PopupMenu", def(pPopupS, pPopupF, acIndigo)),
    ("Bevel", def(pBevelS, pBevelF, acNeutral)), ("Image", def(pImageS, pImageF, acPink)),
    ("PaintBox", def(pPaintBoxS, pPaintBoxF, acPink)), ("SpinEdit", def(pSpinS, pSpinF, acSky)),
    ("TrackBar", def(pTrackS, pTrackF, acEmerald)),
    ("ProgressBar", def(pProgressS, pProgressF, acEmerald)),
    ("ScrollBox", def(pScrollBoxS, sheetF, acAmber)),
    ("Splitter", def(pSplitterS, pSplitterF, acNeutral)),
    ("StatusBar", def(pStatusS, pStatusF, acIndigo)), ("ToolBar", def(pToolBarS, pToolBarF, acIndigo)),
    ("PageControl", def(pPagesS, pPagesF, acAmber)), ("StringGrid", def(pGridS, pGridF, acViolet)),
    ("DrawGrid", def(pGridS, pDrawGridF, acViolet)), ("TreeView", def(treeS, treeF, acViolet)),
    ("ListView", def(pListViewS, pListViewF, acViolet)), ("CodeEdit", def(pCodeS, nil, acViolet)),
    ("RichView", def(pRichViewS, docF, acViolet)), ("Timer", def(pTimerS, pTimerF, acNeutral)),
    ("ImageList", def(pImageListS, pImageListF, acPink)),
    ("ColorPicker", def(paletteS, paletteF, acPink)),
    ("ColorSwatchGrid", def(pGridS, pDrawGridF, acPink)),
    ("TabControl", def(pPagesS, pPagesF, acIndigo)),
    ("FlowPanel", def(pToolBarS, pToolBarF, acAmber)),
    ("GridPanel", def(pGridS, pGridF, acAmber)), ("Frame", def(formS, winF, acAmber)),
    ("OpenDialog", def(folderS, folderF, acSky)), ("SaveDialog", def(saveAllS, saveAllF, acSky)),
    ("SelectFolderDialog", def(folderS, folderF, acAmber)),
    ("ColorDialog", def(paletteS, paletteF, acViolet)), ("FontDialog", def(pLabelS, pLabelF, acViolet)),
    ("DiffView", def(pSplitterS, pSplitterF, acViolet)), ("FindBar", def(findS, nil, acSky)),
    ("ObjectInspector", def(pListViewS, pListViewF, acIndigo)),
    ("DockSite", def(formS, winF, acIndigo)), ("DockPanel", def(pPanelS, pPanelF, acIndigo)),
    ("TrayIcon", def(pImageS, pImageF, acEmerald)),
    ("ActionList", def(pActionListS, pActionListF, acAmber)), ("Form", def(formS, winF, acSky)),
    ("DataModule", def(pDataModuleS, pDataModuleF, acIndigo)),
    ("CheckListBox", def(pCheckListS, pCheckListF, acEmerald)),
    ("RadioGroup", def(pRadioGroupS, pGroupBoxF, acEmerald)),
    ("CheckGroup", def(pCheckGroupS, pGroupBoxF, acEmerald)),
    ("FileNameEdit", def(pFileEditS, pFileEditF, acSky)),
    ("DirectoryEdit", def(pDirEditS, pDirEditF, acAmber)),
    ("FloatSpinEdit", def(pFloatSpinS, pSpinF, acSky)),
    ("CalendarView", def(pCalendarS, pCalendarF, acSky)),
    ("DateEdit", def(pDateEditS, pFileEditF, acSky)),
    ("CollapsiblePanel", def(pCollapsibleS, pCollapsibleF, acAmber)),
    ("Accordion", def(pAccordionS, pAccordionF, acAmber)),
    ("BusyIndicator", def(pBusyS, pBusyF, acEmerald)),
    ("Toast", def(pToastS, pToastF, acInfo)),
    ("Shape", def(pShapeS, pShapeF, acPink)),
    ("SimpleChart", def(pChartS, pChartF, acViolet))]
  for (name, d) in defs:
    result.index[name] = result.images.count
    result.images.add render(size, d, dark)

proc iconOf*(index: Table[string, int], className: string): int =
  index.getOrDefault(className, -1)
