import std/[unittest, sets, tables]
import nimvcl/graphics/[color, font]
import nimvcl/core/theme
import nimvcl/controls/highlight
import ide/colorschemes

suite "color schemes":
  test "all 14 built-in schemes have unique ids/names, valid colors, and expected flags":
    let schemes = builtinSchemes()
    check schemes.len == 14

    var ids = initHashSet[string]()
    var names = initHashSet[string]()
    for s in schemes:
      check s.id.len > 0
      check s.name.len > 0
      check s.id notin ids
      check s.name notin names
      ids.incl(s.id)
      names.incl(s.name)

      check s.background.a == 255
      for k in TokenKind:
        check s.styles[k].color.a == 255

      if s.id == "default":
        check s.useThemeBg
      else:
        check not s.useThemeBg

    let expectedDark = [
      ("default", false),
      ("one-dark", true),
      ("catppuccin-mocha", true),
      ("catppuccin-macchiato", true),
      ("catppuccin-latte", false),
      ("dracula", true),
      ("nord", true),
      ("tokyo-night", true),
      ("gruvbox-dark", true),
      ("monokai", true),
      ("solarized-dark", true),
      ("solarized-light", false),
      ("delphi-classic", false),
      ("github-light", false)
    ]
    for (id, darkFlag) in expectedDark:
      check id in ids
      let found = findScheme(id)
      check found.id == id
      check found.isDark == darkFlag

  test "findScheme falls back to default for unknown ids":
    check findScheme("nonexistent-theme").id == "default"
    check findScheme("").id == "default"
    check findScheme("  DRACULA ").id == "dracula"

  test "parseHexColor and formatHexColor round-trip and reject invalid input":
    var c: Color
    check parseHexColor("#ff79c6", c)
    check c == rgba(0xff, 0x79, 0xc6, 255)
    check formatHexColor(c) == "#ff79c6"

    check parseHexColor("  #1E2128 ", c)
    check formatHexColor(c) == "#1e2128"

    check parseHexColor("#abc", c)
    check formatHexColor(c) == "#aabbcc"

    check not parseHexColor("", c)
    check not parseHexColor("   ", c)
    check not parseHexColor("not-a-color", c)
    check not parseHexColor("#12345", c)
    check not parseHexColor("#gggggg", c)

  test "token keys and display names cover all editable token kinds":
    for k in EditableTokenKinds:
      check tokenDisplayName(k).len > 0
      let key = tokenKey(k)
      check key.len > 0
      var parsed: TokenKind
      check parseTokenKey(key, parsed)
      check parsed == k
    var dummy: TokenKind
    check not parseTokenKey("unknown_token", dummy)

  test "resolveScheme default follows light and dark themes":
    let emptyOverrides = initTable[string, TokenOverride]()
    let lt = themeLight()
    let dt = themeDark()

    let resLight = resolveScheme("default", lt, emptyOverrides)
    check resLight.useThemeBg
    check resLight.bg == lt.surface
    check resLight.styles[tkText].color == lt.text
    check resLight.styles[tkComment].color == lt.textMuted
    check resLight.styles[tkError].color == lt.danger

    let resDark = resolveScheme("default", dt, emptyOverrides)
    check resDark.useThemeBg
    check resDark.bg == dt.surface
    check resDark.styles[tkText].color == dt.text
    check resDark.styles[tkComment].color == dt.textMuted
    check resDark.styles[tkError].color == dt.danger

  test "resolveScheme named scheme uses custom background and palette":
    let emptyOverrides = initTable[string, TokenOverride]()
    let lt = themeLight()
    let dracula = findScheme("dracula")
    let res = resolveScheme("dracula", lt, emptyOverrides)
    check not res.useThemeBg
    check res.bg == dracula.background
    check res.bg == hex"#282a36"
    check res.styles[tkKeyword].color == hex"#ff79c6"
    check fsBold in res.styles[tkKeyword].style

  test "resolveScheme applies overrides selectively without mutating other tokens":
    let dt = themeDark()
    let base = findScheme("catppuccin-mocha")
    var overrides = initTable[string, TokenOverride]()
    overrides["keyword"] = TokenOverride(
      color: "#ff00aa",
      hasBold: true, bold: false,
      hasItalic: true, italic: true
    )
    overrides["string"] = TokenOverride(
      color: "",
      hasBold: true, bold: true,
      hasItalic: false, italic: false
    )
    overrides["error"] = TokenOverride(
      color: "#ff1122",
      hasBold: false, bold: false,
      hasItalic: false, italic: false
    )
    overrides["invalid_key"] = TokenOverride(color: "#00ff00")
    overrides["number"] = TokenOverride(color: "badhex")

    let res = resolveScheme("catppuccin-mocha", dt, overrides)
    check not res.useThemeBg
    check res.bg == base.background

    # keyword: color changed, bold cleared, italic set
    check res.styles[tkKeyword].color == hex"#ff00aa"
    check fsBold notin res.styles[tkKeyword].style
    check fsItalic in res.styles[tkKeyword].style

    # string: color inherited from base, bold set
    check res.styles[tkString].color == base.styles[tkString].color
    check fsBold in res.styles[tkString].style

    # error: color changed, existing underline preserved
    check res.styles[tkError].color == hex"#ff1122"
    check fsUnderline in res.styles[tkError].style

    # untouched tokens and invalid color override remain equal to base
    check res.styles[tkNumber] == base.styles[tkNumber]
    check res.styles[tkComment] == base.styles[tkComment]
    check res.styles[tkType] == base.styles[tkType]
    check res.styles[tkText] == base.styles[tkText]

  test "ensureReadableContrast keeps readable colors and fixes unreadable ones":
    check ensureReadableContrast(clWhite, clBlack) == clWhite
    for bg in [clBlack, clWhite, hex"#282a36", hex"#fdf6e3", hex"#777777"]:
      for fg in [bg, hex"#ff0000", hex"#0000ff", hex"#ffff00", hex"#808080"]:
        check contrastRatio(ensureReadableContrast(fg, bg), bg) >= 4.5'f32
    check ensureReadableContrast(hex"#11111180", clBlack).a == 0x80
    # a ratio nothing can reach ends at black or white
    check ensureReadableContrast(hex"#ff0000", clBlack, 22'f32) == clWhite

  test "scheme accent and tint are visible and keep text readable":
    for s in builtinSchemes():
      let bg = s.background
      let text = s.styles[tkText].color
      let accent = deriveSchemeAccent(s.styles, bg)
      check contrastRatio(accent, bg) >= 3'f32
      let tint = schemeTint(bg, text, accent)
      check tint != bg
      check contrastRatio(text, tint) >= min(4.5'f32, 0.9'f32 * contrastRatio(text, bg))
    check schemeTint(clBlack, clWhite, hex"#ff0000", 0'f32) == clBlack

