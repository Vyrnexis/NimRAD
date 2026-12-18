import std/[unittest, json, unicode]
import ide/[lspproto, lspsync]

proc lspPosToByteOffset(doc: string, pos: LspPos): int =
  ## Reference LSP server position mapper: 0-based lines (`\r\n`, `\n`, `\r`)
  ## and 0-based UTF-16 code unit columns, clamped to line end.
  var line = 0
  var i = 0
  while line < pos.line and i < doc.len:
    if doc[i] == '\r':
      if i + 1 < doc.len and doc[i + 1] == '\n': i += 2
      else: inc i
      inc line
    elif doc[i] == '\n':
      inc i
      inc line
    else:
      inc i
  var lineEnd = i
  while lineEnd < doc.len and doc[lineEnd] notin {'\r', '\n'}:
    inc lineEnd
  let lineText = doc[i ..< lineEnd]
  i + utf16ColToUtf8(lineText, pos.character)

proc applyChange(doc: string, ch: LspIncrementalChange): string =
  let a = lspPosToByteOffset(doc, ch.range.startPos)
  let b = lspPosToByteOffset(doc, ch.range.endPos)
  doAssert a <= b and a >= 0 and b <= doc.len
  doc[0 ..< a] & ch.text & doc[b .. ^1]

proc applyChangeJson(doc: string, changeNode: JsonNode): string =
  if not changeNode.hasKey("range"):
    return changeNode["text"].getStr
  let r = changeNode["range"]
  let s = r["start"]
  let e = r["end"]
  let ch = LspIncrementalChange(
    range: LspRange(
      startPos: LspPos(line: s["line"].getInt, character: s["character"].getInt),
      endPos: LspPos(line: e["line"].getInt, character: e["character"].getInt)),
    text: changeNode["text"].getStr)
  applyChange(doc, ch)

suite "parseSyncCaps":
  test "missing or legacy capabilities default to full with openClose and save":
    let def = LspSyncCaps(openClose: true, change: lskFull, save: true, saveIncludeText: true)
    check parseSyncCaps(nil) == def
    check parseSyncCaps(newJNull()) == def
    check parseSyncCaps(%*{}) == def
    check parseSyncCaps(%*{"capabilities": {}}) == def
    check parseSyncCaps(%*{"capabilities": {"textDocumentSync": nil}}) == def
    check parseSyncCaps(%*{"capabilities": {"textDocumentSync": "bad"}}) == def

  test "numeric TextDocumentSyncKind declarations":
    check parseSyncCaps(%*{"capabilities": {"textDocumentSync": 0}}) ==
      LspSyncCaps(openClose: false, change: lskNone, save: false, saveIncludeText: false)
    check parseSyncCaps(%*{"capabilities": {"textDocumentSync": 1}}) ==
      LspSyncCaps(openClose: true, change: lskFull, save: true, saveIncludeText: true)
    check parseSyncCaps(%*{"capabilities": {"textDocumentSync": 2}}) ==
      LspSyncCaps(openClose: true, change: lskIncremental, save: true, saveIncludeText: true)
    check parseSyncCaps(%*{"capabilities": {"textDocumentSync": 99}}) ==
      LspSyncCaps(openClose: true, change: lskFull, save: true, saveIncludeText: true)

  test "object TextDocumentSyncOptions declarations":
    check parseSyncCaps(%*{"capabilities": {"textDocumentSync": {}}}) ==
      LspSyncCaps(openClose: false, change: lskNone, save: false, saveIncludeText: false)
    check parseSyncCaps(%*{"capabilities": {"textDocumentSync": {"openClose": true}}}) ==
      LspSyncCaps(openClose: true, change: lskNone, save: false, saveIncludeText: false)
    check parseSyncCaps(%*{"capabilities": {"textDocumentSync": {"openClose": true, "change": 0}}}) ==
      LspSyncCaps(openClose: true, change: lskNone, save: false, saveIncludeText: false)
    check parseSyncCaps(%*{"capabilities": {"textDocumentSync": {"openClose": false, "change": 0}}}) ==
      LspSyncCaps(openClose: false, change: lskNone, save: false, saveIncludeText: false)
    check parseSyncCaps(%*{"capabilities": {"textDocumentSync": {"openClose": true, "change": 1}}}) ==
      LspSyncCaps(openClose: true, change: lskFull, save: false, saveIncludeText: false)
    check parseSyncCaps(%*{"capabilities": {"textDocumentSync": {"openClose": true, "change": 2}}}) ==
      LspSyncCaps(openClose: true, change: lskIncremental, save: false, saveIncludeText: false)
    check parseSyncCaps(%*{"capabilities": {"textDocumentSync": {
      "openClose": true, "change": 2, "save": true}}}) ==
      LspSyncCaps(openClose: true, change: lskIncremental, save: true, saveIncludeText: false)
    check parseSyncCaps(%*{"capabilities": {"textDocumentSync": {
      "openClose": true, "change": 2, "save": {"includeText": true}}}}) ==
      LspSyncCaps(openClose: true, change: lskIncremental, save: true, saveIncludeText: true)
    check parseSyncCaps(%*{"capabilities": {"textDocumentSync": {"change": 1}}}) ==
      LspSyncCaps(openClose: false, change: lskFull, save: false, saveIncludeText: false)
    check parseSyncCaps(%*{"capabilities": {"textDocumentSync": {"change": 2}}}) ==
      LspSyncCaps(openClose: false, change: lskIncremental, save: false, saveIncludeText: false)
    check parseSyncCaps(%*{"capabilities": {"textDocumentSync": {"openClose": false, "change": 2}}}) ==
      LspSyncCaps(openClose: false, change: lskIncremental, save: false, saveIncludeText: false)

suite "computeIncrementalChange":
  test "identical and empty edge cases":
    let same = computeIncrementalChange("hello\nworld", "hello\nworld")
    check same == LspIncrementalChange(
      range: LspRange(startPos: LspPos(line: 0, character: 0),
                      endPos: LspPos(line: 0, character: 0)),
      text: "")
    check applyChange("hello\nworld", same) == "hello\nworld"

    let ins = computeIncrementalChange("", "abc\r\ndef")
    check ins.range == LspRange(startPos: LspPos(line: 0, character: 0),
                                endPos: LspPos(line: 0, character: 0))
    check ins.text == "abc\r\ndef"
    check applyChange("", ins) == "abc\r\ndef"

    let del = computeIncrementalChange("abc\r\ndef", "")
    check del.range == LspRange(startPos: LspPos(line: 0, character: 0),
                                endPos: LspPos(line: 1, character: 3))
    check del.text == ""
    check applyChange("abc\r\ndef", del) == ""

  test "minimal ASCII insertions, deletions, and replacements":
    let c1 = computeIncrementalChange("let x = 1\nlet y = 2\n", "let x = 10\nlet y = 2\n")
    check c1.range == LspRange(startPos: LspPos(line: 0, character: 9),
                               endPos: LspPos(line: 0, character: 9))
    check c1.text == "0"
    check applyChange("let x = 1\nlet y = 2\n", c1) == "let x = 10\nlet y = 2\n"

    # "alpha" and "beta" share the trailing "a", so the minimal edit replaces "alph" with "bet"
    let c2 = computeIncrementalChange("let alpha = 1\n", "let beta = 1\n")
    check c2.range == LspRange(startPos: LspPos(line: 0, character: 4),
                               endPos: LspPos(line: 0, character: 8))
    check c2.text == "bet"
    check applyChange("let alpha = 1\n", c2) == "let beta = 1\n"

    let c3 = computeIncrementalChange("a\nb\nc\nd\n", "a\nd\n")
    check c3.range == LspRange(startPos: LspPos(line: 1, character: 0),
                               endPos: LspPos(line: 3, character: 0))
    check c3.text == ""
    check applyChange("a\nb\nc\nd\n", c3) == "a\nd\n"

  test "UTF-8 boundaries and UTF-16 surrogate pairs (emoji, accented, shared bytes)":
    # Emoji sharing first 3 UTF-8 bytes: 😀 (F0 9F 98 80) -> 😁 (F0 9F 98 81)
    let e1 = computeIncrementalChange("a😀b", "a😁b")
    check e1.range == LspRange(startPos: LspPos(line: 0, character: 1),
                               endPos: LspPos(line: 0, character: 3))
    check e1.text == "😁"
    check validateUtf8(e1.text) == -1
    check applyChange("a😀b", e1) == "a😁b"

    # Two-byte UTF-8 sharing trailing continuation byte: À (C3 80) -> Ā (C4 80)
    let e2 = computeIncrementalChange("xÀy", "xĀy")
    check e2.range == LspRange(startPos: LspPos(line: 0, character: 1),
                               endPos: LspPos(line: 0, character: 2))
    check e2.text == "Ā"
    check validateUtf8(e2.text) == -1
    check applyChange("xÀy", e2) == "xĀy"

    # Edit after astral emoji on line 1 (emoji occupies 2 UTF-16 code units)
    let oldDoc = "top\n😀é€tail\nend"
    let newDoc = "top\n😀é€TAIL\nend"
    let e3 = computeIncrementalChange(oldDoc, newDoc)
    check e3.range == LspRange(startPos: LspPos(line: 1, character: 4),
                               endPos: LspPos(line: 1, character: 8))
    check e3.text == "TAIL"
    check applyChange(oldDoc, e3) == newDoc

    # ZWJ family emoji replacement keeps valid UTF-8 and UTF-16 boundaries
    let zwjOld = "hi 👨‍👩‍👧‍👦 ok"
    let zwjNew = "hi 👨‍👩‍👦 ok"
    let e4 = computeIncrementalChange(zwjOld, zwjNew)
    check validateUtf8(e4.text) == -1
    check applyChange(zwjOld, e4) == zwjNew

  test "CRLF boundary preservation":
    # Convert CRLF -> LF (must not split \r and \n)
    let c1 = computeIncrementalChange("abc\r\ndef", "abc\ndef")
    check c1.range == LspRange(startPos: LspPos(line: 0, character: 3),
                               endPos: LspPos(line: 1, character: 0))
    check c1.text == "\n"
    check applyChange("abc\r\ndef", c1) == "abc\ndef"

    # Convert LF -> CRLF (must not emit bare \r before \n)
    let c2 = computeIncrementalChange("abc\ndef", "abc\r\ndef")
    check c2.range == LspRange(startPos: LspPos(line: 0, character: 3),
                               endPos: LspPos(line: 1, character: 0))
    check c2.text == "\r\n"
    check applyChange("abc\ndef", c2) == "abc\r\ndef"

    # Delete \n from \r\n (prefix must back up before \r)
    let c3 = computeIncrementalChange("abc\r\ndef", "abc\rdef")
    check c3.range == LspRange(startPos: LspPos(line: 0, character: 3),
                               endPos: LspPos(line: 1, character: 0))
    check c3.text == "\r"
    check applyChange("abc\r\ndef", c3) == "abc\rdef"

    # Append \n after \r (prefix must back up before \r)
    let c4 = computeIncrementalChange("abc\rdef", "abc\r\ndef")
    check c4.range == LspRange(startPos: LspPos(line: 0, character: 3),
                               endPos: LspPos(line: 1, character: 0))
    check c4.text == "\r\n"
    check applyChange("abc\rdef", c4) == "abc\r\ndef"

    # Insert blank CRLF line
    let c5 = computeIncrementalChange("line1\r\nline2\r\n", "line1\r\n\r\nline2\r\n")
    check c5.range == LspRange(startPos: LspPos(line: 1, character: 0),
                               endPos: LspPos(line: 1, character: 0))
    check c5.text == "\r\n"
    check applyChange("line1\r\nline2\r\n", c5) == "line1\r\n\r\nline2\r\n"

    # Insert text at end of CRLF line
    let c6 = computeIncrementalChange("line1\r\nline2\r\n", "line1!\r\nline2\r\n")
    check c6.range == LspRange(startPos: LspPos(line: 0, character: 5),
                               endPos: LspPos(line: 0, character: 5))
    check c6.text == "!"
    check applyChange("line1\r\nline2\r\n", c6) == "line1!\r\nline2\r\n"

    # Prepend \r before leading \n
    let c7 = computeIncrementalChange("\n", "\r\n")
    check c7.range == LspRange(startPos: LspPos(line: 0, character: 0),
                               endPos: LspPos(line: 1, character: 0))
    check c7.text == "\r\n"
    check applyChange("\n", c7) == "\r\n"

  test "exhaustive pairwise reconstruction across Unicode and line-ending corpus":
    let corpus = @[
      "",
      "a",
      "abc",
      "\n",
      "\r",
      "\r\n",
      "\r\n\r\n",
      "a\r\nb",
      "a\nb",
      "a\rb",
      "a\r\r\nb",
      "a\r\nb\r\n",
      "😀",
      "😁",
      "🚀",
      "😀🚀",
      "😀😁😂",
      "😀😃😂",
      "é",
      "è",
      "À",
      "Ā",
      "a😀\r\né€\r\n👨‍👩‍👧‍👦z",
      "a😁\nè€\r👨‍👩‍👦z",
      "line0\r\n  😀 + 1\r\nline2",
      "line0\r\n  😀 + 22\r\n\r\nline2"
    ]
    for a in corpus:
      for b in corpus:
        let ch = computeIncrementalChange(a, b)
        check validateUtf8(ch.text) == -1
        check applyChange(a, ch) == b

  test "malformed UTF-8 does not crash":
    let bad1 = "a\xC3x\nb"
    let bad2 = "a\xC3y\nb"
    let ch = computeIncrementalChange(bad1, bad2)
    check ch.range.startPos.line == 0
    check ch.text.len >= 1

  test "makeDidChangeParams builds capability-appropriate JSON":
    let f = "/tmp/a.nim"
    check makeDidChangeParams(f, 2, "abc", "abXc", lskNone) == nil

    let full = makeDidChangeParams(f, 2, "abc", "abXc", lskFull)
    check full["textDocument"]["version"].getInt == 2
    check full["contentChanges"].len == 1
    check not full["contentChanges"][0].hasKey("range")
    check applyChangeJson("abc", full["contentChanges"][0]) == "abXc"

    let inc = makeDidChangeParams(f, 3, "a😀c\r\n", "a😁c\r\n", lskIncremental)
    check inc["textDocument"]["version"].getInt == 3
    check inc["contentChanges"].len == 1
    check inc["contentChanges"][0].hasKey("range")
    check applyChangeJson("a😀c\r\n", inc["contentChanges"][0]) == "a😁c\r\n"
