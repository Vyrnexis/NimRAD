## What follows typing in the IDE: symbols, hints, completion, live marks.
import std/[os, unittest, strutils, tables]
import nimvcl
import ./ideproject
import ide/[mainform, session, uniteditor, ideform, codecmds, codepicker, lspproto]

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

let demo = startIdeProject("typingide", UnitCode, HelperCode)
let ide = demo.ide

suite "Typing in the IDE":
  test "symbol queries use the current buffer before idle, including undo and redo":
    let ed = ide.openUnit("unit1")
    ed.showCode()
    let c = ed.code
    c.text = "proc firstName() = discard"
    check ed.codeSymbols.syms[0].name == "firstName"
    c.replaceRange((0, 5), (0, 10), "second")
    check ed.codeSymbols.syms[0].name == "secondName"
    check c.undo()
    check ed.codeSymbols.syms[0].name == "firstName"
    check c.redo()
    check ed.codeSymbols.syms[0].name == "secondName"

  test "automatic hints and completion follow edits to multiline lexical state":
    let ed = ide.openUnit("unit1")
    ed.showCode()
    let c = ed.code
    ide.activeControl = c
    ide.settings.autoCompleteDelayMs = 0
    c.text = "proc zzWork(x, y: int) = discard\n#[\nzzWork"
    c.insertAt((2, 6), "(")
    check not tipOpen()
    c.replaceRange((1, 0), (1, 2), "discard")
    c.insertAt((2, 7), "1,")
    check tipOpen()
    check "zzWork(x, y: int)" in tipText()
    hideTip()
    c.replaceRange((1, 0), (1, 7), "let s = \"\"\"")
    c.replaceRange((2, 0), (2, 9), "zz")
    c.insertAt((2, 2), "W")
    ide.flushAutoComplete()
    check not codepicker.isOpen()
    c.insertAt((1, c.lineAt(1).len), "\"\"\"")
    c.insertAt((2, 3), "o")
    ide.flushAutoComplete()
    check codepicker.isOpen()
    ide.pressKey(keyEscape)

  test "idle scans use only the final text and caret, preserving live diagnostics":
    let ed = ide.openUnit("unit1")
    ed.showCode()
    let c = ed.code
    c.text = "let shade = hex\"#abc\"\nproc render() =\n  echo shade"
    c.caretPos = (2, 9)
    ide.sync()
    ide.pnlExplorer.show()
    ide.refreshExplorer()
    check c.decorations(OccurrencesLayer).len == 2
    check c.hasMarker(0, MarkerKind.mkUser1)
    check ide.breadcrumbsLabel.caption.endsWith("render")
    ide.lspDiagnostics(lspFileOf(ed), @[
      LspDiag(line: 1, col: 5, endLine: 1, endCol: 11, severity: 1, message: "edited"),
      LspDiag(line: 2, col: 2, endLine: 2, endCol: 6, severity: 2, message: "kept")])
    ide.outlineDelay = 60
    c.replaceRange((1, 5), (1, 11), "paint")
    check c.decorations(LspDecoLayer).len == 1
    check c.decorations(OccurrencesLayer).len == 0
    c.insertAt((0, 0), "#[\n")
    c.insertAt((1, 0), "let hidden = hex\"#fff\"\n]#\n")
    c.replaceRange((3, 17), (3, 20), "123")
    c.caretPos = (5, 9)
    ide.flush()
    ide.flushOutline()
    check ide.bcVersion != c.model.version
    check ide.outlineVersion != c.model.version
    ide.outlineDelay = 0
    ide.flush()
    ide.flushOutline()
    check ide.bcVersion == c.model.version
    check ide.breadcrumbsLabel.caption.endsWith("paint")
    check ide.explorer.items.len == 2
    check ide.explorer.items[1].name == "paint"
    check ide.explorer.items[1].line == 5
    check c.markerLines(MarkerKind.mkUser1) == @[3]
    check ide.colorSwatches[ed][3] == rgb(0x11, 0x22, 0x33)
    check c.decorations(OccurrencesLayer).len == 2
    check c.decorations(LspDecoLayer)[0].startPos == (5, 2)
    check c.decorations(LspDecoLayer)[0].tip == "kept"
    check ide.gotoDefinition()
    check c.caretPos == (3, 4)
    # the server may list a diagnostic twice: it shows once
    let twice = LspDiag(line: 2, col: 2, endLine: 2, endCol: 6, severity: 1, message: "twice")
    ide.lspDiagnostics(lspFileOf(ed), @[twice, twice])
    check c.decorations(LspDecoLayer).len == 1
    check ide.lsp.live[lspFileOf(ed)].len == 1
    ide.lspDiagnostics(lspFileOf(ed), @[])
    when defined(posix):
      # the server may write the path in another way (on Windows: in another case)
      let own = lspFileOf(ed).parentDir
      let alias = own & "-alias"
      createSymlink(own, alias)
      let other = alias / lspFileOf(ed).extractFilename
      ide.lspDiagnostics(other, @[twice])
      check c.decorations(LspDecoLayer).len == 1 and ide.lsp.live.hasKey(lspFileOf(ed))
      ide.lspDiagnostics(other, @[])
      check c.decorations(LspDecoLayer).len == 0 and ide.lsp.live.len == 0
      removeFile alias

  test "reload restores unchanged swatches and closing a pending tab cancels its scans":
    let ed = ide.openUnit("unit1")
    let text = "let shade = hex\"#abc\""
    ed.code.text = text
    ide.sync()
    ed.code.text = text
    ide.outlineDelay = 0
    ide.flush()
    check ed.code.hasMarker(0, MarkerKind.mkUser1)
    ide.outlineDelay = 60
    ed.code.insertAt((0, 0), "#")
    check ide.closeEditor(ed, promptSave = false)
    let next = ide.openUnit("helper")
    next.showCode()
    ide.outlineDelay = 0
    ide.flush()
    check ed notin ide.pendingScans
    check ed notin ide.colorSwatches
    check ide.breadcrumbsLabel.caption.startsWith("helper.nim")

demo.finish()
