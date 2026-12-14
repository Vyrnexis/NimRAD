## Popular syntax color schemes and per-token style override resolution.
## Pure Nim (no SDL, no std/re or std/nre).

import std/[strutils, tables]
import nimvcl/graphics/[color, font]
import nimvcl/core/theme
import nimvcl/controls/highlight

type
  ColorScheme* = object
    id*: string
    name*: string
    isDark*: bool
    useThemeBg*: bool
    background*: Color
    styles*: SyntaxStyles

  TokenOverride* = object
    color*: string
    hasBold*: bool
    bold*: bool
    hasItalic*: bool
    italic*: bool

const
  EditableTokenKinds* = [
    tkText, tkKeyword, tkType, tkNumber, tkString, tkChar, tkComment,
    tkDocComment, tkPragma, tkOperator, tkPunct, tkPreproc, tkError
  ]

proc tokenDisplayName*(k: TokenKind): string =
  ## Human-readable label for a token kind in settings UI.
  case k
  of tkText: "Plain Text"
  of tkKeyword: "Keyword"
  of tkIdent: "Identifier"
  of tkType: "Type"
  of tkNumber: "Number"
  of tkString: "String"
  of tkChar: "Character"
  of tkComment: "Comment"
  of tkDocComment: "Doc Comment"
  of tkPragma: "Pragma"
  of tkOperator: "Operator"
  of tkPunct: "Punctuation"
  of tkPreproc: "Preprocessor"
  of tkError: "Error"
  of tkUser0: "Custom 0"
  of tkUser1: "Custom 1"
  of tkUser2: "Custom 2"
  of tkUser3: "Custom 3"
  of tkUser4: "Custom 4"
  of tkUser5: "Custom 5"
  of tkUser6: "Custom 6"
  of tkUser7: "Custom 7"

proc tokenKey*(k: TokenKind): string =
  ## Stable serialization key for a token kind.
  case k
  of tkText: "text"
  of tkKeyword: "keyword"
  of tkIdent: "ident"
  of tkType: "type"
  of tkNumber: "number"
  of tkString: "string"
  of tkChar: "char"
  of tkComment: "comment"
  of tkDocComment: "docComment"
  of tkPragma: "pragma"
  of tkOperator: "operator"
  of tkPunct: "punct"
  of tkPreproc: "preproc"
  of tkError: "error"
  of tkUser0: "user0"
  of tkUser1: "user1"
  of tkUser2: "user2"
  of tkUser3: "user3"
  of tkUser4: "user4"
  of tkUser5: "user5"
  of tkUser6: "user6"
  of tkUser7: "user7"

proc parseTokenKey*(s: string, k: var TokenKind): bool =
  ## Parses a token key (case-insensitive, accepts snake_case or camelCase).
  case s.strip().toLowerAscii()
  of "text", "tktext": k = tkText; true
  of "keyword", "tkkeyword": k = tkKeyword; true
  of "ident", "tkident": k = tkIdent; true
  of "type", "tktype": k = tkType; true
  of "number", "tknumber": k = tkNumber; true
  of "string", "tkstring": k = tkString; true
  of "char", "tkchar": k = tkChar; true
  of "comment", "tkcomment": k = tkComment; true
  of "doccomment", "doc_comment", "doc-comment", "tkdoccomment":
    k = tkDocComment; true
  of "pragma", "tkpragma": k = tkPragma; true
  of "operator", "tkoperator": k = tkOperator; true
  of "punct", "tkpunct": k = tkPunct; true
  of "preproc", "tkpreproc": k = tkPreproc; true
  of "error", "tkerror": k = tkError; true
  of "user0", "tkuser0": k = tkUser0; true
  of "user1", "tkuser1": k = tkUser1; true
  of "user2", "tkuser2": k = tkUser2; true
  of "user3", "tkuser3": k = tkUser3; true
  of "user4", "tkuser4": k = tkUser4; true
  of "user5", "tkuser5": k = tkUser5; true
  of "user6", "tkuser6": k = tkUser6; true
  of "user7", "tkuser7": k = tkUser7; true
  else: false

proc parseHexColor*(s: string, c: var Color): bool =
  ## Parses `#rgb`, `#rgba`, `#rrggbb`, or `#rrggbbaa` (leading `#` optional).
  let trimmed = s.strip()
  if trimmed.len == 0:
    return false
  try:
    c = parseColor(trimmed)
    result = true
  except ValueError:
    result = false

proc formatHexColor*(c: Color): string =
  ## Formats `c` as lowercase `#rrggbb`.
  "#" & toHex(c.r.int, 2).toLowerAscii() &
        toHex(c.g.int, 2).toLowerAscii() &
        toHex(c.b.int, 2).toLowerAscii()

func ts(c: Color, st: set[FontStyle] = {}): TokenStyle =
  TokenStyle(color: c, style: st)

func buildStyles(
    text: Color,
    keyword, typ, number, str, chr, comment, docComment, pragma,
    op, punct, preproc, err: TokenStyle
): SyntaxStyles =
  let base = ts(text)
  for k in TokenKind:
    result.table[k] = base
  result[tkText] = base
  result[tkIdent] = base
  result[tkKeyword] = keyword
  result[tkType] = typ
  result[tkNumber] = number
  result[tkString] = str
  result[tkChar] = chr
  result[tkComment] = comment
  result[tkDocComment] = docComment
  result[tkPragma] = pragma
  result[tkOperator] = op
  result[tkPunct] = punct
  result[tkPreproc] = preproc
  result[tkError] = err

let BuiltinList = @[
  ColorScheme(
    id: "default",
    name: "Default (Follow Theme)",
    isDark: false,
    useThemeBg: true,
    background: hex"#ffffff",
    styles: lightSyntaxStyles()
  ),
  ColorScheme(
    id: "one-dark",
    name: "One Dark",
    isDark: true,
    useThemeBg: false,
    background: hex"#282c34",
    styles: buildStyles(
      text = hex"#abb2bf",
      keyword = ts(hex"#c678dd", {fsBold}),
      typ = ts(hex"#e5c07b"),
      number = ts(hex"#d19a66"),
      str = ts(hex"#98c379"),
      chr = ts(hex"#56b6c2"),
      comment = ts(hex"#7f848e", {fsItalic}),
      docComment = ts(hex"#828997", {fsItalic}),
      pragma = ts(hex"#e5c07b"),
      op = ts(hex"#56b6c2"),
      punct = ts(hex"#abb2bf"),
      preproc = ts(hex"#c678dd"),
      err = ts(hex"#e06c75", {fsUnderline})
    )
  ),
  ColorScheme(
    id: "catppuccin-mocha",
    name: "Catppuccin Mocha",
    isDark: true,
    useThemeBg: false,
    background: hex"#1e1e2e",
    styles: buildStyles(
      text = hex"#cdd6f4",
      keyword = ts(hex"#cba6f7", {fsBold}),
      typ = ts(hex"#f9e2af"),
      number = ts(hex"#fab387"),
      str = ts(hex"#a6e3a1"),
      chr = ts(hex"#94e2d5"),
      comment = ts(hex"#6c7086", {fsItalic}),
      docComment = ts(hex"#9399b2", {fsItalic}),
      pragma = ts(hex"#f5c2e7"),
      op = ts(hex"#89dceb"),
      punct = ts(hex"#9399b2"),
      preproc = ts(hex"#b4befe"),
      err = ts(hex"#f38ba8", {fsUnderline})
    )
  ),
  ColorScheme(
    id: "catppuccin-macchiato",
    name: "Catppuccin Macchiato",
    isDark: true,
    useThemeBg: false,
    background: hex"#24273a",
    styles: buildStyles(
      text = hex"#cad3f5",
      keyword = ts(hex"#c6a0f6", {fsBold}),
      typ = ts(hex"#eed49f"),
      number = ts(hex"#f5a97f"),
      str = ts(hex"#a6da95"),
      chr = ts(hex"#8bd5ca"),
      comment = ts(hex"#6e738d", {fsItalic}),
      docComment = ts(hex"#939ab7", {fsItalic}),
      pragma = ts(hex"#f5bde6"),
      op = ts(hex"#91d7e3"),
      punct = ts(hex"#939ab7"),
      preproc = ts(hex"#b7bdf8"),
      err = ts(hex"#ed8796", {fsUnderline})
    )
  ),
  ColorScheme(
    id: "catppuccin-latte",
    name: "Catppuccin Latte",
    isDark: false,
    useThemeBg: false,
    background: hex"#eff1f5",
    styles: buildStyles(
      text = hex"#4c4f69",
      keyword = ts(hex"#8839ef", {fsBold}),
      typ = ts(hex"#df8e1d"),
      number = ts(hex"#fe640b"),
      str = ts(hex"#40a02b"),
      chr = ts(hex"#179299"),
      comment = ts(hex"#7c7f93", {fsItalic}),
      docComment = ts(hex"#6c6f85", {fsItalic}),
      pragma = ts(hex"#ea76cb"),
      op = ts(hex"#04a5e5"),
      punct = ts(hex"#6c6f85"),
      preproc = ts(hex"#7287fd"),
      err = ts(hex"#d20f39", {fsUnderline})
    )
  ),
  ColorScheme(
    id: "dracula",
    name: "Dracula",
    isDark: true,
    useThemeBg: false,
    background: hex"#282a36",
    styles: buildStyles(
      text = hex"#f8f8f2",
      keyword = ts(hex"#ff79c6", {fsBold}),
      typ = ts(hex"#8be9fd", {fsItalic}),
      number = ts(hex"#bd93f9"),
      str = ts(hex"#f1fa8c"),
      chr = ts(hex"#f1fa8c"),
      comment = ts(hex"#6272a4", {fsItalic}),
      docComment = ts(hex"#7a88b8", {fsItalic}),
      pragma = ts(hex"#50fa7b"),
      op = ts(hex"#ff79c6"),
      punct = ts(hex"#f8f8f2"),
      preproc = ts(hex"#ffb86c"),
      err = ts(hex"#ff5555", {fsUnderline})
    )
  ),
  ColorScheme(
    id: "nord",
    name: "Nord",
    isDark: true,
    useThemeBg: false,
    background: hex"#2e3440",
    styles: buildStyles(
      text = hex"#d8dee9",
      keyword = ts(hex"#81a1c1", {fsBold}),
      typ = ts(hex"#8fbcbb"),
      number = ts(hex"#b48ead"),
      str = ts(hex"#a3be8c"),
      chr = ts(hex"#a3be8c"),
      comment = ts(hex"#616e88", {fsItalic}),
      docComment = ts(hex"#7b88a1", {fsItalic}),
      pragma = ts(hex"#d08770"),
      op = ts(hex"#81a1c1"),
      punct = ts(hex"#eceff4"),
      preproc = ts(hex"#5e81ac"),
      err = ts(hex"#bf616a", {fsUnderline})
    )
  ),
  ColorScheme(
    id: "tokyo-night",
    name: "Tokyo Night",
    isDark: true,
    useThemeBg: false,
    background: hex"#1a1b26",
    styles: buildStyles(
      text = hex"#c0caf5",
      keyword = ts(hex"#9d7cd8", {fsBold}),
      typ = ts(hex"#2ac3de"),
      number = ts(hex"#ff9e64"),
      str = ts(hex"#9ece6a"),
      chr = ts(hex"#73daca"),
      comment = ts(hex"#565f89", {fsItalic}),
      docComment = ts(hex"#6c75a0", {fsItalic}),
      pragma = ts(hex"#7dcfff"),
      op = ts(hex"#89ddff"),
      punct = ts(hex"#9abdf5"),
      preproc = ts(hex"#7aa2f7"),
      err = ts(hex"#f7768e", {fsUnderline})
    )
  ),
  ColorScheme(
    id: "gruvbox-dark",
    name: "Gruvbox Dark",
    isDark: true,
    useThemeBg: false,
    background: hex"#282828",
    styles: buildStyles(
      text = hex"#ebdbb2",
      keyword = ts(hex"#fb4934", {fsBold}),
      typ = ts(hex"#fabd2f"),
      number = ts(hex"#d3869b"),
      str = ts(hex"#b8bb26"),
      chr = ts(hex"#8ec07c"),
      comment = ts(hex"#928374", {fsItalic}),
      docComment = ts(hex"#a89984", {fsItalic}),
      pragma = ts(hex"#8ec07c"),
      op = ts(hex"#fe8019"),
      punct = ts(hex"#d5c4a1"),
      preproc = ts(hex"#83a598"),
      err = ts(hex"#fb4934", {fsUnderline})
    )
  ),
  ColorScheme(
    id: "monokai",
    name: "Monokai",
    isDark: true,
    useThemeBg: false,
    background: hex"#272822",
    styles: buildStyles(
      text = hex"#f8f8f2",
      keyword = ts(hex"#f92672", {fsBold}),
      typ = ts(hex"#66d9ef", {fsItalic}),
      number = ts(hex"#ae81ff"),
      str = ts(hex"#e6db74"),
      chr = ts(hex"#e6db74"),
      comment = ts(hex"#75715e", {fsItalic}),
      docComment = ts(hex"#908c78", {fsItalic}),
      pragma = ts(hex"#a6e22e"),
      op = ts(hex"#f92672"),
      punct = ts(hex"#f8f8f2"),
      preproc = ts(hex"#fd971f"),
      err = ts(hex"#ff5555", {fsUnderline})
    )
  ),
  ColorScheme(
    id: "solarized-dark",
    name: "Solarized Dark",
    isDark: true,
    useThemeBg: false,
    background: hex"#002b36",
    styles: buildStyles(
      text = hex"#839496",
      keyword = ts(hex"#859900", {fsBold}),
      typ = ts(hex"#b58900"),
      number = ts(hex"#2aa198"),
      str = ts(hex"#2aa198"),
      chr = ts(hex"#6c71c4"),
      comment = ts(hex"#586e75", {fsItalic}),
      docComment = ts(hex"#657b83", {fsItalic}),
      pragma = ts(hex"#cb4b16"),
      op = ts(hex"#859900"),
      punct = ts(hex"#93a1a1"),
      preproc = ts(hex"#d33682"),
      err = ts(hex"#dc322f", {fsUnderline})
    )
  ),
  ColorScheme(
    id: "solarized-light",
    name: "Solarized Light",
    isDark: false,
    useThemeBg: false,
    background: hex"#fdf6e3",
    styles: buildStyles(
      text = hex"#657b83",
      keyword = ts(hex"#859900", {fsBold}),
      typ = ts(hex"#b58900"),
      number = ts(hex"#2aa198"),
      str = ts(hex"#2aa198"),
      chr = ts(hex"#6c71c4"),
      comment = ts(hex"#93a1a1", {fsItalic}),
      docComment = ts(hex"#839496", {fsItalic}),
      pragma = ts(hex"#cb4b16"),
      op = ts(hex"#859900"),
      punct = ts(hex"#586e75"),
      preproc = ts(hex"#d33682"),
      err = ts(hex"#dc322f", {fsUnderline})
    )
  ),
  ColorScheme(
    id: "delphi-classic",
    name: "Delphi Classic",
    isDark: false,
    useThemeBg: false,
    background: hex"#ffffff",
    styles: buildStyles(
      text = hex"#000000",
      keyword = ts(hex"#000080", {fsBold}),
      typ = ts(hex"#000080"),
      number = ts(hex"#0000ff"),
      str = ts(hex"#0000ff"),
      chr = ts(hex"#0000ff"),
      comment = ts(hex"#008000", {fsItalic}),
      docComment = ts(hex"#008080", {fsItalic}),
      pragma = ts(hex"#008080"),
      op = ts(hex"#000000"),
      punct = ts(hex"#000000"),
      preproc = ts(hex"#008080"),
      err = ts(hex"#ff0000", {fsUnderline})
    )
  ),
  ColorScheme(
    id: "github-light",
    name: "GitHub Light",
    isDark: false,
    useThemeBg: false,
    background: hex"#ffffff",
    styles: buildStyles(
      text = hex"#1f2328",
      keyword = ts(hex"#cf222e", {fsBold}),
      typ = ts(hex"#953800"),
      number = ts(hex"#0550ae"),
      str = ts(hex"#0a3069"),
      chr = ts(hex"#0a3069"),
      comment = ts(hex"#6e7781", {fsItalic}),
      docComment = ts(hex"#57606a", {fsItalic}),
      pragma = ts(hex"#8250df"),
      op = ts(hex"#cf222e"),
      punct = ts(hex"#1f2328"),
      preproc = ts(hex"#8250df"),
      err = ts(hex"#d1242f", {fsUnderline})
    )
  )
]

proc builtinSchemes*(): seq[ColorScheme] =
  ## Returns all built-in syntax color schemes.
  BuiltinList

proc findScheme*(id: string): ColorScheme =
  ## Finds a built-in scheme by id, falling back to `"default"` when unknown.
  let needle = id.strip().toLowerAscii()
  for s in BuiltinList:
    if s.id == needle:
      return s
  BuiltinList[0]

func ensureReadableContrast*(fg, bg: Color, minRatio = 4.5'f32): Color =
  ## `fg` if its WCAG contrast on `bg` is at least `minRatio`, else `fg` with
  ## its OKLCH lightness moved away from `bg` until it is. Falls back to black
  ## or white when `minRatio` cannot be met that way. Keeps the alpha of `fg`.
  let limit = bestContrast(bg)
  let step = if limit == clWhite: 0.02'f32 else: -0.02'f32
  result = fg
  for i in 1 .. 50:
    if contrastRatio(result, bg) >= minRatio: return
    result = adjustLightness(fg, step * i.float32)
  if contrastRatio(result, bg) < minRatio:
    result = limit.withAlpha(fg.a.int)

func deriveSchemeAccent*(styles: SyntaxStyles, bg: Color): Color =
  ## The accent of a scheme: its keyword color, visible on `bg` (3:1).
  ensureReadableContrast(styles[tkKeyword].color, bg, 3.0'f32)

func schemeTint*(bg, text, accent: Color, strength = 0.25'f32): Color =
  ## Opaque background tint (selection, occurrence, diagnostic): `bg` mixed
  ## with `accent` in OKLCH. The strength is reduced where needed so `text`
  ## stays at 4.5:1; schemes whose text is below that on `bg` may lose at most
  ## a tenth of their contrast, so that the tint does not vanish.
  let floor = min(4.5'f32, 0.9'f32 * contrastRatio(text, bg))
  var t = clamp(strength, 0'f32, 1'f32)
  for _ in 1 .. 8:
    result = mixOklch(bg, accent, t)
    if contrastRatio(text, result) >= floor: return
    t *= 0.75'f32
  result = bg

proc resolveScheme*(
    id: string,
    theme: Theme,
    overrides: Table[string, TokenOverride]
): tuple[styles: SyntaxStyles, bg: Color, useThemeBg: bool] =
  ## Resolves the base scheme (following `theme` for `"default"`) and merges
  ## any valid per-token `overrides` on top.
  let scheme = findScheme(id)
  if scheme.useThemeBg:
    result.styles = if theme != nil: syntaxStylesFor(theme) else: lightSyntaxStyles()
    result.bg = if theme != nil: theme.surface else: scheme.background
    result.useThemeBg = true
  else:
    result.styles = scheme.styles
    result.bg = scheme.background
    result.useThemeBg = false

  for key, ov in overrides:
    var kind: TokenKind
    if not parseTokenKey(key, kind):
      continue
    if ov.color.len > 0:
      var col: Color
      if parseHexColor(ov.color, col):
        result.styles.table[kind].color = col
    if ov.hasBold:
      if ov.bold:
        result.styles.table[kind].style.incl(fsBold)
      else:
        result.styles.table[kind].style.excl(fsBold)
    if ov.hasItalic:
      if ov.italic:
        result.styles.table[kind].style.incl(fsItalic)
      else:
        result.styles.table[kind].style.excl(fsItalic)
  if overrides.hasKey("text") and not overrides.hasKey("ident"):
    result.styles.table[tkIdent] = result.styles.table[tkText]
