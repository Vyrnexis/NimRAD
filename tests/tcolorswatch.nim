import std/[unittest, tables]
import nimvcl/graphics/color
import ide/colorswatch

suite "colorswatch":
  test "parseHexColor valid formats":
    check parseHexColor("#ff00aa") == (true, (255'u8, 0'u8, 170'u8))
    check parseHexColor("FF00AA") == (true, (255'u8, 0'u8, 170'u8))
    check parseHexColor("#f0a") == (true, (255'u8, 0'u8, 170'u8))
    check parseHexColor("f0A") == (true, (255'u8, 0'u8, 170'u8))
    check parseHexColor("#11223380") == (true, (0x11'u8, 0x22'u8, 0x33'u8))
    check parseHexColor("112233ff") == (true, (0x11'u8, 0x22'u8, 0x33'u8))

  test "parseHexColor invalid inputs":
    check not parseHexColor("").ok
    check not parseHexColor("#").ok
    check not parseHexColor("#12").ok
    check not parseHexColor("#1234").ok
    check not parseHexColor("#12345").ok
    check not parseHexColor("#1234567").ok
    check not parseHexColor("#123456789").ok
    check not parseHexColor("##112233").ok
    check not parseHexColor("#gggggg").ok
    check not parseHexColor("#112233zz").ok
    check not parseHexColor(" #112233").ok

  test "scanColorSwatches basic lines and columns":
    let src = "let a = hex\"#112233\"\r\n  let b = hex\"#f0a\"  # trailing\nlet c = hex\"#44556677\"\n"
    let sw = scanColorSwatches(src)
    check sw.len == 3
    check sw[0] == LineSwatch(line: 0, col: 8, rgb: (0x11'u8, 0x22'u8, 0x33'u8), raw: "#112233")
    check sw[1] == LineSwatch(line: 1, col: 10, rgb: (255'u8, 0'u8, 170'u8), raw: "#f0a")
    check sw[2] == LineSwatch(line: 2, col: 8, rgb: (0x44'u8, 0x55'u8, 0x66'u8), raw: "#44556677")

  test "ignores comments, nested block comments, strings, raw strings, triple strings, char literals":
    let tq = "\"\"\""
    let src =
      "# hex\"#111111\"\n" &
      "#[ hex\"#222222\"\n" &
      "#[ nested hex\"#333333\" ]#\n" &
      "still in outer comment hex\"#444444\"\n" &
      "]#\n" &
      "##[ doc comment hex\"#555555\" ]# still doc hex\"#666666\" ]##\n" &
      "let s1 = \"hex\\\"#777777\\\"\"\n" &
      "let s2 = r\"hex\"\"#888888\"\"\"\n" &
      "let s3 = " & tq & "\n" &
      "multi-line hex\"#999999\"\n" &
      tq & "\"\n" &
      "let s4 = r" & tq & "raw multi hex\"#aaaaaa\" " & tq & "\n" &
      "let ch = '\"'\n" &
      "let n = 255'u8\n" &
      "let real = hex\"#abcdef\"\n"
    let sw = scanColorSwatches(src)
    check sw.len == 1
    check sw[0].raw == "#abcdef"
    check sw[0].rgb == (0xab'u8, 0xcd'u8, 0xef'u8)

  test "does not match identifier prefixes or spaces before quote":
    let src = """
let x1 = myhex"#112233"
let x2 = _hex"#112233"
let x3 = hex "#112233"
let x4 = hex"badcolor"
let x5 = hex"#010203"
"""
    let sw = scanColorSwatches(src)
    check sw.len == 1
    check sw[0].line == 4
    check sw[0].col == 9
    check sw[0].rgb == (1'u8, 2'u8, 3'u8)

  test "multiple swatches on one line and lineColorMap keeps first":
    let src = "let pair = (hex\"#110000\", hex\"#002200\")\nlet second = hex\"#000033\"\n"
    let sw = scanColorSwatches(src)
    check sw.len == 3
    check sw[0].line == 0 and sw[0].col == 12
    check sw[1].line == 0 and sw[1].col == 26
    check sw[2].line == 1 and sw[2].col == 13

    let m = lineColorMap(src)
    check m.len == 2
    check m[0] == (0x11'u8, 0'u8, 0'u8)
    check m[1] == (0'u8, 0'u8, 0x33'u8)

  test "adjacent comments, escaped backslashes in strings and chars, and 0hex":
    let src =
      "#[c]#hex\"#112233\"\n" &
      "let s = \"abc\\\\\"; let c = hex\"#445566\"\n" &
      "let ch = '\\\\'; let d = hex\"#778899\"\n" &
      "let bad = 0hex\"#abcdef\"\n"
    let sw = scanColorSwatches(src)
    check sw.len == 3
    check sw[0] == LineSwatch(line: 0, col: 5, rgb: (0x11'u8, 0x22'u8, 0x33'u8), raw: "#112233")
    check sw[1] == LineSwatch(line: 1, col: 25, rgb: (0x44'u8, 0x55'u8, 0x66'u8), raw: "#445566")
    check sw[2] == LineSwatch(line: 2, col: 23, rgb: (0x77'u8, 0x88'u8, 0x99'u8), raw: "#778899")

  test "swatchOutline stays visible on dark and light backgrounds":
    let fills: seq[SwatchRgb] = @[
      (0'u8, 0'u8, 0'u8), (255'u8, 255'u8, 255'u8), (0x28'u8, 0x2c'u8, 0x34'u8),
      (0xfd'u8, 0xf6'u8, 0xe3'u8), (0x80'u8, 0x80'u8, 0x80'u8),
      (255'u8, 0'u8, 0'u8), (0'u8, 0'u8, 255'u8), (255'u8, 255'u8, 0'u8)]
    for bg in [clBlack, clWhite, hex"#282c34", hex"#fdf6e3", hex"#777777"]:
      for f in fills:
        check contrastRatio(swatchOutline(f, bg), bg) >= SwatchEdgeContrast
    # a fill that already stands out is its own outline
    check swatchOutline((255'u8, 255'u8, 255'u8), clBlack) == clWhite

  test "swatchIndicator contrasts with the fill":
    check swatchIndicator((0'u8, 0'u8, 0'u8)) == clWhite
    check swatchIndicator((255'u8, 255'u8, 255'u8)) == clBlack
    check swatchIndicator((255'u8, 255'u8, 0'u8)) == clBlack
    check swatchIndicator((0'u8, 0'u8, 0x80'u8)) == clWhite
    check (0x11'u8, 0x22'u8, 0x33'u8).SwatchRgb.toColor == hex"#112233"

