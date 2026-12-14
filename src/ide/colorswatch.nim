## Pure scanner for `hex"#rrggbb"` (and `#rgb` / `#rrggbbaa`) color literals
## in Nim source code, skipping comments, strings, and char literals, plus the
## contrast colors for drawing a swatch of such a literal.

import std/[strutils, tables]
import nimvcl/graphics/color

type
  SwatchRgb* = tuple[r, g, b: uint8]

  LineSwatch* = object
    line*: int       ## 0-based line number
    col*: int        ## 0-based column where `hex"` starts
    rgb*: SwatchRgb
    raw*: string     ## Raw color string inside `hex"..."`

const
  SwatchEdgeContrast* = 3.0'f32  ## WCAG 2.1 minimum for graphical objects
  IdentChars = {'A'..'Z', 'a'..'z', '0'..'9', '_'}
  IdentStartChars = {'A'..'Z', 'a'..'z', '_'}
  NumBodyChars = {'0'..'9', 'A'..'Z', 'a'..'z', '_', '.'}

func hexDigit(c: char): int {.inline.} =
  case c
  of '0'..'9': ord(c) - ord('0')
  of 'a'..'f': ord(c) - ord('a') + 10
  of 'A'..'F': ord(c) - ord('A') + 10
  else: -1

func parseHexByte(a, b: char): int {.inline.} =
  let hi = hexDigit(a)
  let lo = hexDigit(b)
  if hi < 0 or lo < 0: -1 else: (hi shl 4) or lo

func parseHexColor*(s: string): tuple[ok: bool, rgb: SwatchRgb] =
  ## Parses `#rgb`, `#rrggbb`, or `#rrggbbaa` (with or without leading `#`,
  ## case-insensitive hex digits).
  if s.len == 0:
    return (false, (0'u8, 0'u8, 0'u8))
  let start = if s[0] == '#': 1 else: 0
  let n = s.len - start
  case n
  of 3:
    let r = hexDigit(s[start])
    let g = hexDigit(s[start + 1])
    let b = hexDigit(s[start + 2])
    if r < 0 or g < 0 or b < 0:
      return (false, (0'u8, 0'u8, 0'u8))
    (true, (uint8(r * 17), uint8(g * 17), uint8(b * 17)))
  of 6, 8:
    let r = parseHexByte(s[start], s[start + 1])
    let g = parseHexByte(s[start + 2], s[start + 3])
    let b = parseHexByte(s[start + 4], s[start + 5])
    if r < 0 or g < 0 or b < 0:
      return (false, (0'u8, 0'u8, 0'u8))
    if n == 8:
      let a = parseHexByte(s[start + 6], s[start + 7])
      if a < 0:
        return (false, (0'u8, 0'u8, 0'u8))
    (true, (uint8(r), uint8(g), uint8(b)))
  else:
    (false, (0'u8, 0'u8, 0'u8))

func matchAt(s: string, i: int, pat: string): bool {.inline.} =
  if i + pat.len > s.len:
    return false
  for k in 0 ..< pat.len:
    if s[i + k] != pat[k]:
      return false
  true

func isTripleQuote(s: string, i: int): bool {.inline.} =
  i + 2 < s.len and s[i] == '"' and s[i + 1] == '"' and s[i + 2] == '"'

proc scanRawStringEnd(line: string, contentStart: int): tuple[closed: bool, closeIdx: int] =
  ## Scans a raw/generalized string body where `""` is an escaped quote.
  var j = contentStart
  while j < line.len:
    if line[j] == '"':
      if j + 1 < line.len and line[j + 1] == '"':
        j += 2
      else:
        return (true, j)
    else:
      inc j
  (false, line.len)

proc scanNormalStringEnd(line: string, contentStart: int): int =
  ## Scans a standard `"..."` string with backslash escapes; returns index after closing `"`.
  var j = contentStart
  while j < line.len:
    if line[j] == '\\':
      j += 2
    elif line[j] == '"':
      return j + 1
    else:
      inc j
  line.len

proc scanCharLiteralEnd(line: string, quoteIdx: int): int =
  ## Scans `'...'` with backslash escapes; returns index after closing `'` or `quoteIdx + 1` if unclosed.
  var j = quoteIdx + 1
  while j < line.len:
    if line[j] == '\\':
      j += 2
    elif line[j] == '\'':
      return j + 1
    else:
      inc j
  quoteIdx + 1

proc scanColorSwatches*(src: string): seq[LineSwatch] =
  ## Scans Nim source for valid `hex"..."` literals in code, ignoring comments,
  ## normal strings, raw strings, triple-quoted strings, and char literals.
  var commentStack: seq[bool]  # true = doc block comment (`##[`), false = (`#[`)
  var inTripleString = false
  var lineIdx = 0

  for line in splitLines(src):
    var i = 0
    while i < line.len:
      if commentStack.len > 0:
        if matchAt(line, i, "##["):
          commentStack.add(true)
          i += 3
        elif matchAt(line, i, "#["):
          commentStack.add(false)
          i += 2
        elif commentStack[^1] and matchAt(line, i, "]##"):
          discard commentStack.pop()
          i += 3
        elif (not commentStack[^1]) and matchAt(line, i, "]#"):
          discard commentStack.pop()
          i += 2
        else:
          inc i
        continue

      if inTripleString:
        if isTripleQuote(line, i):
          while i + 3 < line.len and line[i + 3] == '"':
            inc i
          inTripleString = false
          i += 3
        else:
          inc i
        continue

      # Normal code state
      if matchAt(line, i, "##["):
        commentStack.add(true)
        i += 3
      elif matchAt(line, i, "#["):
        commentStack.add(false)
        i += 2
      elif line[i] == '#':
        break  # single-line comment consumes rest of line
      elif isTripleQuote(line, i):
        inTripleString = true
        i += 3
      elif line[i] == '"':
        i = scanNormalStringEnd(line, i + 1)
      elif line[i] == '\'':
        i = scanCharLiteralEnd(line, i)
      elif line[i] in {'0'..'9'}:
        # Consume numeric literal (including type suffix like `255'u8`) so `'` is not misread as char literal.
        while i < line.len and line[i] in NumBodyChars:
          inc i
        if i < line.len and line[i] == '\'':
          inc i
          while i < line.len and line[i] in IdentChars:
            inc i
      elif line[i] in IdentStartChars:
        let identStart = i
        while i < line.len and line[i] in IdentChars:
          inc i
        if isTripleQuote(line, i):
          inTripleString = true
          i += 3
        elif i < line.len and line[i] == '"':
          let (closed, closeIdx) = scanRawStringEnd(line, i + 1)
          if closed and line[identStart ..< i] == "hex":
            let rawText = line[i + 1 ..< closeIdx]
            let (ok, rgb) = parseHexColor(rawText)
            if ok:
              result.add(LineSwatch(line: lineIdx, col: identStart, rgb: rgb, raw: rawText))
          i = if closed: closeIdx + 1 else: line.len
      else:
        inc i

    inc lineIdx

proc lineColorMap*(src: string): Table[int, SwatchRgb] =
  ## Maps 0-based line numbers to the first valid `hex"..."` swatch on each line.
  for sw in scanColorSwatches(src):
    if sw.line notin result:
      result[sw.line] = sw.rgb

func toColor*(rgb: SwatchRgb): Color =
  ## The opaque fill color of a swatch.
  Color(r: rgb.r, g: rgb.g, b: rgb.b, a: 255)

func swatchOutline*(rgb: SwatchRgb, background: Color): Color =
  ## Border color for a swatch drawn on `background`: the fill, lightened or
  ## darkened (OKLCH) until its contrast with `background` reaches
  ## `SwatchEdgeContrast`. A fill that already stands out is returned unchanged.
  let limit = bestContrast(background)
  let step = if limit == clWhite: 0.04'f32 else: -0.04'f32
  let fill = rgb.toColor
  result = fill
  for i in 1 .. 25:
    if contrastRatio(result, background) >= SwatchEdgeContrast: return
    result = adjustLightness(fill, step * i.float32)
  result = limit

func swatchIndicator*(rgb: SwatchRgb): Color =
  ## Black or white, whichever reads better for a mark drawn on top of the swatch.
  bestContrast(rgb.toColor)
