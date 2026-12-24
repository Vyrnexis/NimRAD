## What the editor marks in the code: occurrences, colour swatches (and the
## colour picker behind them) and git changes.
import std/[unittest, strutils, tables]
import nimvcl
import ./ideproject
import ide/[mainform, uniteditor, gitdiff, ideform]

const HelperCode = """proc greetUser*(name: string): string =
  let prefix = "Hello, "
  result = prefix & name

proc otherProc*() =
  let prefix = "Ignored"
  discard prefix
"""

const UnitCode = """import helper

const
  AccentCol = hex"#ff5500"
  # CommentCol = hex"#112233"

proc computeTotal*(a, b: int): int =
  let val = a + b
  # val in comment
  let msg = "val in string"
  discard msg
  result = val + val

proc runDemo*() =
  let s = greetUser("world")
  let t = computeTotal(1, 2)
  discard s
  discard t
"""

let demo = startIdeProject("codemarks", UnitCode, HelperCode)
let ide = demo.ide

suite "Highlight Occurrences Under Caret":
  test "highlights code occurrences and skips comments/strings":
    let e1 = ide.openUnit("unit1")
    e1.showCode()
    # Line 7 (0-based): "  let val = a + b" -> caret on `val` (col 6)
    e1.code.caretPos = (7, 6)
    ide.refreshOccurrences(e1)
    let decs = e1.code.decorations(OccurrencesLayer)
    # `val` appears 3 times in code (line 7, and twice on line 11), NOT on line 8 comment or line 9 string
    check decs.len == 3
    for d in decs:
      check d.kind == dkBackground
      check d.startPos.line in [7, 11]

    # Moving caret onto keyword `let` clears occurrences
    e1.code.caretPos = (7, 3)
    ide.refreshOccurrences(e1)
    check e1.code.decorations(OccurrencesLayer).len == 0

suite "Inline hex\"#rrggbb\" Color Swatches":
  test "marks only code color literals with mkUser1 and coexists with bookmarks":
    let e1 = ide.openUnit("unit1")
    e1.showCode()
    ide.refreshColorSwatches(e1)
    # Line 3 (0-based): `  AccentCol = hex"#ff5500"`, line 4 is a comment
    check e1.code.hasMarker(3, MarkerKind.mkUser1)
    check not e1.code.hasMarker(4, MarkerKind.mkUser1)
    check ide.colorSwatches.hasKey(e1)
    check ide.colorSwatches[e1].hasKey(3)
    let c = ide.colorSwatches[e1][3]
    check c.r == 0xff'u8 and c.g == 0x55'u8 and c.b == 0x00'u8
    # Coexists with bookmark on same line
    e1.code.caretPos = (3, 0)
    check ide.toggleBookmark(1)
    check e1.code.hasMarker(3, MarkerKind.mkBookmark)
    check e1.code.hasMarker(3, MarkerKind.mkUser1)

suite "Git Gutter Diffs & Branch in Status Bar":
  test "gracefully silent outside a git repo and applies diff markers":
    ide.clearGitState()
    check ide.gitBranch == ""
    check ide.status.panels[ord spGit].text == ""
    let e1 = ide.openUnit("unit1")
    e1.showCode()
    var diffs = initTable[int, GitLineKind]()
    diffs[0] = glAdded
    diffs[2] = glModified
    diffs[5] = glDeleted
    ide.applyGitDiffs(e1, diffs)
    check e1.code.hasMarker(0, MarkerKind.mkUser2)
    check e1.code.hasMarker(2, MarkerKind.mkUser2)
    check e1.code.hasMarker(5, MarkerKind.mkUser2)
    check not e1.code.hasMarker(1, MarkerKind.mkUser2)
    ide.clearGitState()
    check not e1.code.hasMarker(0, MarkerKind.mkUser2)

const SwatchCode = """import helper

const
  Accent = hex"#ff5500"
  Translucent = hex"#ff550088"

proc computeTotal*(a, b: int): int =
  let s = a + b
  result = helperWork(s)
"""

suite "Clickable hex\"#rrggbb\" Color Swatches":
  ide.writeUnit1(SwatchCode)

  test "pickColorSwatchAt replaces hex literal in one undo step":
    let e1 = ide.openUnit("unit1")
    e1.showCode()
    let before = e1.code.text
    ide.askColor = proc(initial: Color, chosen: var Color): bool =
      check initial.r == 0xff'u8 and initial.g == 0x55'u8 and initial.b == 0x00'u8
      chosen = rgb(0x00, 0xaa, 0x88)
      true
    check ide.pickColorSwatchAt(e1, 3)
    check "Accent = hex\"#00aa88\"" in e1.code.text
    check ide.colorSwatches[e1][3] == rgb(0x00, 0xaa, 0x88)
    e1.code.undo()
    check e1.code.text == before

  test "preserves alpha on 8-digit hex literal and skips unchanged color":
    let e1 = ide.openUnit("unit1")
    e1.showCode()
    let before = e1.code.text
    ide.askColor = proc(initial: Color, chosen: var Color): bool =
      chosen = rgba(0x00, 0xaa, 0x88, 0x44)
      true
    check ide.pickColorSwatchAt(e1, 4)
    check "Translucent = hex\"#00aa8888\"" in e1.code.text
    e1.code.undo()
    check e1.code.text == before

    # Unchanged color does not modify the buffer
    ide.askColor = proc(initial: Color, chosen: var Color): bool =
      chosen = initial
      true
    check not ide.pickColorSwatchAt(e1, 3)

  test "cancelling color picker leaves code unchanged":
    let e1 = ide.openUnit("unit1")
    e1.showCode()
    let before = e1.code.text
    ide.askColor = proc(initial: Color, chosen: var Color): bool = false
    check not ide.pickColorSwatchAt(e1, 3)
    check e1.code.text == before

demo.finish()
