import std/[unittest, json, sets, strutils]
import ide/lspproto

proc drain(r: var FrameReader): seq[string] =
  var m: string
  while r.nextMessage(m): result.add m

suite "framing":
  test "encodeMessage":
    check encodeMessage("{}") == "Content-Length: 2\r\n\r\n{}"
    check encodeMessage("") == "Content-Length: 0\r\n\r\n"

  test "one message, several in one chunk":
    var r: FrameReader
    r.feed encodeMessage("{\"a\":1}") & encodeMessage("[]") & encodeMessage("")
    check r.drain == @["{\"a\":1}", "[]", ""]
    var m: string
    check not r.nextMessage(m)

  test "split byte by byte across headers and body":
    var r: FrameReader
    let s = encodeMessage("héllo") & encodeMessage("x")
    var got: seq[string]
    for c in s:
      r.feed $c
      got.add r.drain
    check got == @["héllo", "x"]

  test "partial body waits":
    var r: FrameReader
    r.feed "Content-Length: 5\r\n\r\nab"
    var m: string
    check not r.nextMessage(m)
    r.feed "cdeContent-Len"
    check r.nextMessage(m) and m == "abcde"
    check not r.nextMessage(m)
    r.feed "gth: 1\r\n\r\nZ"
    check r.nextMessage(m) and m == "Z"

  test "case-insensitive header, other headers ignored":
    var r: FrameReader
    r.feed "content-type: application/vscode-jsonrpc; charset=utf-8\r\n" &
           "CONTENT-LENGTH:   3 \r\n\r\nabc"
    r.feed "Content-Length: 2\r\nContent-Type: x\r\n\r\nhi"
    check r.drain == @["abc", "hi"]

  test "bad lengths are skipped":
    var r: FrameReader
    r.feed "Content-Length: -5\r\n\r\n"
    r.feed "Content-Length: 99999999999999\r\n\r\n"
    r.feed "Content-Length: 1000000000\r\n\r\n"
    r.feed "Content-Length: abc\r\n\r\n"
    r.feed "Content-Type: x\r\n\r\n"
    r.feed encodeMessage("ok")
    check r.drain == @["ok"]

  test "oversized and malformed Content-Length headers are safely rejected":
    check ($MaxMessageLen).len == 8
    var r: FrameReader
    r.feed "Content-Length: \r\n\r\n"
    r.feed "Content-Length: +5\r\n\r\n"
    r.feed "Content-Length: 100000000\r\n\r\n"      # 9 digits (> 8)
    r.feed "Content-Length: 2147483648\r\n\r\n"     # 10 digits (overflows int32)
    r.feed "Content-Length: 9999999999\r\n\r\n"     # 10 digits
    r.feed "Content-Length: 000000001\r\n\r\n"      # 9 digits with leading zeros
    r.feed "Content-Length: " & $(MaxMessageLen + 1) & "\r\n\r\n"
    r.feed encodeMessage("after-bad")
    check r.drain == @["after-bad"]

  test "buffer compaction keeps working over many messages":
    var r: FrameReader
    var got: seq[string]
    for i in 0 ..< 200:
      let s = encodeMessage($i)
      r.feed s[0 ..< 5]
      got.add r.drain
      r.feed s[5 .. ^1] & encodeMessage("b" & $i)[0 ..< 3]
      got.add r.drain
      r.feed encodeMessage("b" & $i)[3 .. ^1]
      got.add r.drain
    check got.len == 400
    check got[0] == "0" and got[1] == "b0" and got[^2] == "199" and got[^1] == "b199"

suite "messages":
  proc body(s: string): JsonNode =
    var r: FrameReader
    r.feed s
    var m: string
    doAssert r.nextMessage(m)
    parseJson(m)

  test "request":
    let j = body makeRequest(7, "textDocument/hover", %*{"x": 1})
    check j["jsonrpc"].getStr == "2.0"
    check j["id"].getInt == 7
    check j["method"].getStr == "textDocument/hover"
    check j["params"]["x"].getInt == 1
    check not body(makeRequest(1, "shutdown", nil)).hasKey("params")

  test "notification":
    let j = body makeNotification("initialized", newJObject())
    check j["method"].getStr == "initialized"
    check not j.hasKey("id")
    check j["params"].kind == JObject
    check not body(makeNotification("exit", nil)).hasKey("params")

  test "response echoes int and string ids":
    let a = body makeResponse(%3, newJNull())
    check a["id"].getInt == 3 and a["result"].kind == JNull
    let b = body makeResponse(%"abc-1", %*[{"k": 1}])
    check b["id"].getStr == "abc-1" and b["result"][0]["k"].getInt == 1
    check body(makeResponse(%1, nil))["result"].kind == JNull
    check not b.hasKey("method")

  test "cancel":
    let j = body makeCancel(42)
    check j["method"].getStr == "$/cancelRequest"
    check j["params"]["id"].getInt == 42
    check not j.hasKey("id")

suite "uris":
  when not defined(windows):
    test "a literal backslash in a POSIX path is part of the file name":
      let path = "/tmp/a\\b.nim"
      check pathToUri(path) == "file:///tmp/a%5Cb.nim"
      check uriToPath(pathToUri(path)) == path

  test "pathToUri":
    check pathToUri("/a/b c.nim") == "file:///a/b%20c.nim"
    check pathToUri("/home/x/my_file-1.~nim") == "file:///home/x/my_file-1.~nim"
    check pathToUri("/a/100%#?.nim") == "file:///a/100%25%23%3F.nim"
    check pathToUri("/ü.nim") == "file:///%C3%BC.nim"
    check pathToUri("C:\\a\\b.nim") == "file:///C:/a/b.nim"
    check pathToUri("c:\\My Dir\\b.nim") == "file:///c:/My%20Dir/b.nim"
    check pathToUri("C:/a/b.nim") == "file:///C:/a/b.nim"

  test "uriToPath posix":
    check uriToPathImpl("file:///a/b%20c.nim", false) == "/a/b c.nim"
    check uriToPathImpl("file:///%C3%BC.nim", false) == "/ü.nim"
    check uriToPathImpl("file://localhost/a.nim", false) == "/a.nim"
    check uriToPathImpl("file:///a/100%25.nim", false) == "/a/100%.nim"
    check uriToPathImpl("file:///bad%zz%", false) == "/bad%zz%"
    check uriToPathImpl("/plain/path", false) == "/plain/path"

  test "uriToPath windows":
    check uriToPathImpl("file:///C:/a/b.nim", true) == "C:\\a\\b.nim"
    check uriToPathImpl("file:///c%3A/My%20Dir/b.nim", true) == "c:\\My Dir\\b.nim"
    check uriToPathImpl("file://server/share/x.nim", true) == "\\\\server\\share\\x.nim"

  test "round trip":
    for p in ["/a/b c.nim", "/x/ü€😀.nim", "/a/%41.nim"]:
      check uriToPathImpl(pathToUri(p), false) == p
    for p in ["C:\\a\\b c.nim", "D:\\x\\y.nim"]:
      check uriToPathImpl(pathToUri(p), true) == p
    when not defined(windows):
      check uriToPath(pathToUri("/a/b c.nim")) == "/a/b c.nim"

suite "utf16 columns":
  test "ascii":
    check utf8ColToUtf16("hello", 3) == 3
    check utf16ColToUtf8("hello", 3) == 3
    check utf8ColToUtf16("hello", 5) == 5
    check utf16ColToUtf8("", 0) == 0

  test "2- and 3-byte runes are one unit":
    let s = "aé€b"       # a(1) é(2) €(3) b(1)
    check utf8ColToUtf16(s, 1) == 1
    check utf8ColToUtf16(s, 3) == 2
    check utf8ColToUtf16(s, 6) == 3
    check utf8ColToUtf16(s, 7) == 4
    check utf16ColToUtf8(s, 2) == 3
    check utf16ColToUtf8(s, 3) == 6
    check utf16ColToUtf8(s, 4) == 7

  test "astral runes are two units":
    let s = "a😀b"       # a(1) 😀(4) b(1)
    check utf8ColToUtf16(s, 1) == 1
    check utf8ColToUtf16(s, 5) == 3
    check utf8ColToUtf16(s, 6) == 4
    check utf16ColToUtf8(s, 1) == 1
    check utf16ColToUtf8(s, 2) == 1    # inside the surrogate pair
    check utf16ColToUtf8(s, 3) == 5
    check utf16ColToUtf8(s, 4) == 6

  test "inside a rune maps to its start":
    check utf8ColToUtf16("a😀b", 3) == 1
    check utf8ColToUtf16("é", 1) == 0

  test "clamping":
    check utf8ColToUtf16("abc", -4) == 0
    check utf8ColToUtf16("abc", 99) == 3
    check utf8ColToUtf16("a😀", 99) == 3
    check utf16ColToUtf8("abc", -1) == 0
    check utf16ColToUtf8("abc", 99) == 3
    check utf16ColToUtf8("a😀", 99) == 5

  test "invalid and truncated utf-8 does not crash":
    let bad = "a\xFFb\xC3"
    check utf8ColToUtf16(bad, bad.len) == 4
    check utf16ColToUtf8(bad, 4) == 4
    let trunc = "x\xF0\x9F"
    check utf16ColToUtf8(trunc, 99) == trunc.len

  test "round trip at every rune boundary":
    let s = "x = \"é€😀\" # 𝄞z"
    var i = 0
    while i <= s.len:
      check utf16ColToUtf8(s, utf8ColToUtf16(s, i)) <= i
      inc i
    for u in 0 .. 20:
      let b = utf16ColToUtf8(s, u)
      check utf8ColToUtf16(s, b) <= u

suite "parsers":
  test "diagnostics":
    let p = %*{"uri": "file:///p/unit1.nim", "diagnostics": [
      {"range": {"start": {"line": 3, "character": 4},
                 "end": {"line": 3, "character": 9}},
       "severity": 2, "message": "unused", "source": "nim"},
      {"range": {"start": {"line": 0, "character": 0},
                 "end": {"line": 1, "character": 2}},
       "message": "no severity"},
      "junk"]}
    var f: string
    let ds = parseDiagnostics(p, f)
    when not defined(windows): check f == "/p/unit1.nim"
    check ds.len == 2
    check ds[0] == LspDiag(line: 3, col: 4, endLine: 3, endCol: 9, severity: 2,
                           message: "unused", source: "nim")
    check ds[1].severity == 1 and ds[1].endLine == 1 and ds[1].source == ""

  test "diagnostics: empty and malformed":
    var f = "old"
    check parseDiagnostics(%*{"uri": "file:///a.nim", "diagnostics": []}, f).len == 0
    check parseDiagnostics(nil, f).len == 0 and f == ""
    check parseDiagnostics(%*[1], f).len == 0
    check parseDiagnostics(%*{"uri": "file:///a.nim"}, f).len == 0

  test "completions: CompletionList and array":
    let list = %*{"isIncomplete": false, "items": [
      {"label": "add", "kind": 3, "detail": "proc (x: var seq[T]; y: T)"},
      {"label": "len", "insertText": "len()"},
      {"label": "foo", "textEdit": {"newText": "fooBar",
                                    "range": {}}}]}
    let cs = parseCompletions(list)
    check cs.len == 3
    check cs[0] == LspCompletion(label: "add", detail: "proc (x: var seq[T]; y: T)",
                                 insertText: "add", kind: 3)
    check cs[1].insertText == "len()" and cs[1].kind == 0
    check cs[2].insertText == "fooBar"
    let arr = parseCompletions(%*[{"label": "x", "kind": 6}])
    check arr.len == 1 and arr[0].label == "x" and arr[0].kind == 6
    check parseCompletions(nil).len == 0
    check parseCompletions(newJNull()).len == 0
    check parseCompletions(%*{"items": nil}).len == 0

  test "locations: single, array, links":
    let one = %*{"uri": "file:///a/x.nim",
                 "range": {"start": {"line": 5, "character": 2},
                           "end": {"line": 5, "character": 6}}}
    var ls = parseLocations(one)
    check ls.len == 1 and ls[0].line == 5 and ls[0].col == 2
    when not defined(windows): check ls[0].file == "/a/x.nim"
    ls = parseLocations(%*[one, one])
    check ls.len == 2
    let link = %*[{"targetUri": "file:///b/y%20z.nim",
                   "targetRange": {"start": {"line": 1, "character": 0}},
                   "targetSelectionRange": {"start": {"line": 2, "character": 7}}},
                  {"targetUri": "file:///c.nim",
                   "targetRange": {"start": {"line": 9, "character": 1}}}]
    ls = parseLocations(link)
    check ls.len == 2
    check ls[0].line == 2 and ls[0].col == 7
    check ls[1].line == 9 and ls[1].col == 1
    when not defined(windows): check ls[0].file == "/b/y z.nim"
    check parseLocations(nil).len == 0
    check parseLocations(newJNull()).len == 0
    check parseLocations(%*[]).len == 0
    check parseLocations(%*[{"nouri": 1}, 3]).len == 0

  test "hover: MarkupContent with code fences":
    let h = %*{"contents": {"kind": "markdown",
      "value": "```nim\nproc add(a, b: int): int\n```\n\n\n\nAdds `a` and `b`.\n  "}}
    check parseHover(h) == "proc add(a, b: int): int\n\nAdds `a` and `b`."

  test "hover: string, MarkedString, array":
    check parseHover(%*{"contents": "  plain text \n"}) == "plain text"
    check parseHover(%*{"contents": {"language": "nim", "value": "var x: int"}}) == "var x: int"
    let arr = %*{"contents": [{"language": "nim", "value": "proc f()"}, "",
                              "```nim\nlet y = 1\n```", "docs"]}
    check parseHover(arr) == "proc f()\n\nlet y = 1\n\ndocs"
    check parseHover(%*{"contents": {"kind": "plaintext", "value": "a\nb"}}) == "a\nb"

  test "hover: null and malformed":
    check parseHover(nil) == ""
    check parseHover(newJNull()) == ""
    check parseHover(%*{"contents": nil}) == ""
    check parseHover(%*{"contents": 3}) == ""
    check parseHover(%*{"contents": {"kind": "markdown", "value": "```\n```"}}) == ""
    check parseHover(%*[1]) == ""

  test "signature help":
    let sh = %*{"signatures": [
      {"label": "proc add(a, b: int): int", "parameters": []},
      {"label": ""}, "junk",
      {"label": "proc add(a, b: float): float"}],
      "activeSignature": 0}
    check parseSignatureHelp(sh) == @["proc add(a, b: int): int", "proc add(a, b: float): float"]
    check parseSignatureHelp(nil).len == 0
    check parseSignatureHelp(newJNull()).len == 0
    check parseSignatureHelp(%*{"signatures": nil}).len == 0

suite "workspace edit":
  proc te(l, c, el, ec: int, t: string): LspTextEdit =
    LspTextEdit(line: l, col: c, endLine: el, endCol: ec, newText: t)

  test "changes: several files and edits, in order":
    let we = parseWorkspaceEdit(%*{"changes": {
      "file:///p/b.nim": [
        {"range": {"start": {"line": 1, "character": 2}, "end": {"line": 1, "character": 5}},
         "newText": "foo"},
        {"range": {"start": {"line": 7, "character": 0}, "end": {"line": 8, "character": 3}},
         "newText": ""}],
      "file:///p/a.nim": [
        {"range": {"start": {"line": 0, "character": 4}, "end": {"line": 0, "character": 6}},
         "newText": "foo"}]}})
    check we.files.len == 2
    when not defined(windows):
      check we.files[0].file == "/p/b.nim"
      check we.files[1].file == "/p/a.nim"
    check we.files[0].edits == @[te(1, 2, 1, 5, "foo"), te(7, 0, 8, 3, "")]
    check we.files[1].edits == @[te(0, 4, 0, 6, "foo")]

  test "changes: percent-encoded URIs":
    let we = parseWorkspaceEdit(%*{"changes": {
      "file:///my%20dir/%C3%BC.nim": [
        {"range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 1}},
         "newText": "x"}]}})
    check we.files.len == 1
    when not defined(windows): check we.files[0].file == "/my dir/ü.nim"

  test "documentChanges: edits kept, resource operations skipped":
    let we = parseWorkspaceEdit(%*{"documentChanges": [
      {"kind": "create", "uri": "file:///p/new.nim"},
      {"textDocument": {"uri": "file:///p/a%20b.nim", "version": 3}, "edits": [
        {"range": {"start": {"line": 2, "character": 1}, "end": {"line": 2, "character": 4}},
         "newText": "bar"},
        {"range": {"start": {"line": 3, "character": 0}, "end": {"line": 3, "character": 0}},
         "newText": "baz"}]},
      {"kind": "rename", "oldUri": "file:///p/a.nim", "newUri": "file:///p/c.nim"},
      {"kind": "delete", "uri": "file:///p/old.nim"},
      "junk",
      {"textDocument": {"uri": "file:///p/z.nim", "version": nil}, "edits": [
        {"range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 2}},
         "newText": "q"}]}]})
    check we.files.len == 2
    when not defined(windows):
      check we.files[0].file == "/p/a b.nim"
      check we.files[1].file == "/p/z.nim"
    check we.incomplete
    check we.files[0].versioned and we.files[0].version == 3
    check not we.files[1].versioned
    check we.files[0].edits == @[te(2, 1, 2, 4, "bar"), te(3, 0, 3, 0, "baz")]
    check we.files[1].edits == @[te(0, 0, 0, 2, "q")]

  test "documentChanges wins over changes; repeated files merge":
    let we = parseWorkspaceEdit(%*{
      "changes": {"file:///p/other.nim": [
        {"range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 1}},
         "newText": "no"}]},
      "documentChanges": [
        {"textDocument": {"uri": "file:///p/a.nim"}, "edits": [
          {"range": {"start": {"line": 1, "character": 0}, "end": {"line": 1, "character": 1}},
           "newText": "x"}]},
        {"textDocument": {"uri": "file:///p/a.nim"}, "edits": [
          {"range": {"start": {"line": 2, "character": 0}, "end": {"line": 2, "character": 1}},
           "newText": "y"}]}]})
    check we.files.len == 1
    check we.files[0].edits == @[te(1, 0, 1, 1, "x"), te(2, 0, 2, 1, "y")]
    # no usable documentChanges: fall back to changes
    let fb = parseWorkspaceEdit(%*{"documentChanges": [{"kind": "create", "uri": "file:///n"}],
      "changes": {"file:///p/c.nim": [
        {"range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 1}},
         "newText": "z"}]}})
    check fb.files.len == 1 and fb.files[0].edits == @[te(0, 0, 0, 1, "z")]

  test "null, empty and malformed":
    check parseWorkspaceEdit(nil).files.len == 0
    check parseWorkspaceEdit(newJNull()).files.len == 0
    check parseWorkspaceEdit(%*[1]).files.len == 0
    check parseWorkspaceEdit(%*"x").files.len == 0
    check parseWorkspaceEdit(%*{}).files.len == 0
    check parseWorkspaceEdit(%*{"changes": {}}).files.len == 0
    check parseWorkspaceEdit(%*{"changes": []}).files.len == 0
    check parseWorkspaceEdit(%*{"changes": {"file:///a.nim": []}}).files.len == 0
    check parseWorkspaceEdit(%*{"changes": {"file:///a.nim": 3}}).files.len == 0
    check parseWorkspaceEdit(%*{"changes": {"file:///a.nim": [3, {"newText": "x"},
                                {"range": {}, "newText": "x"}]}}).files.len == 0
    check parseWorkspaceEdit(%*{"documentChanges": {}}).files.len == 0
    check parseWorkspaceEdit(%*{"documentChanges": [{"textDocument": {}, "edits": []}]}).files.len == 0

  test "a malformed sibling prevents applying only the usable edits":
    let valid = %*{"range": {"start": {"line": 0, "character": 0},
                            "end": {"line": 0, "character": 2}}, "newText": "x"}
    check not parseWorkspaceEdit(%*{"changes": {"file:///a.nim": [valid]}}).incomplete
    let we = parseWorkspaceEdit(%*{"changes": {"file:///a.nim": [valid, {}]}})
    check we.incomplete and we.files.len == 1 and we.files[0].edits.len == 1

  test "out-of-range server coordinates cannot be used to edit a file":
    let pos = %*{"line": high(int64), "character": 0}
    let edit = %*{"range": {"start": pos, "end": pos}, "newText": "x"}
    check parseWorkspaceEdit(%*{"changes": {"file:///a.nim": [edit]}}).incomplete
    var file = ""
    let ds = parseDiagnostics(%*{"diagnostics": [{"range": {"start": pos}}]}, file)
    check ds[0].line == 0

  test "edit without end keeps a zero-width range":
    let we = parseWorkspaceEdit(%*{"changes": {"file:///a.nim": [
      {"range": {"start": {"line": 4, "character": 2}, "end": {"line": 4}}, "newText": "i"}]}})
    check we.files[0].edits == @[te(4, 2, 4, 2, "i")]

suite "filterFormDiagnostics":
  proc d(msg: string, line = 0): LspDiag = LspDiag(message: msg, severity: 1, line: line)

  let diags = @[
    d("undeclared field: 'Button1' for type unit1.TForm1 [type declared in unit1.nim(5, 3)]", 0),
    d("undeclared identifier: 'edit_Name'", 1),
    d("undeclared identifier: 'other'", 2),
    d("undeclared field: 'label1' for type unit1.TForm1", 3),
    d("type mismatch: got 'Button1'", 4),
    d("undeclared field: ''", 5)]

  test "drops undeclared designer components, keeps the rest":
    let names = toHashSet(["Button1", "editName", "Label1"])
    let kept = filterFormDiagnostics(diags, names)
    check kept.len == 4
    check kept[0].message == "undeclared identifier: 'other'"
    check kept[1].message == "undeclared field: 'label1' for type unit1.TForm1"
    check kept[2].message == "type mismatch: got 'Button1'"
    check kept[3].message == "undeclared field: ''"

  test "style-insensitive except for the first letter":
    let kept = filterFormDiagnostics(@[d"undeclared field: 'BUTTON_1'"],
                                     toHashSet(["Button1"]))
    check kept.len == 0

  test "no designer names keeps everything":
    check filterFormDiagnostics(diags, initHashSet[string]()) == diags
    check filterFormDiagnostics(@[], toHashSet(["x"])).len == 0

  test "cascading errors on the same line go too":
    let ds = @[d("undeclared field: 'Edit1'", 3), d("expression '' has no type", 3),
               d("undeclared field: 'text'", 3), d("undeclared identifier: 'zzz'", 7),
               d("type mismatch: got 'int'", 9)]
    let kept = filterFormDiagnostics(ds, toHashSet(["Edit1"]))
    check kept.len == 2
    check kept[0].message == "undeclared identifier: 'zzz'"
    check kept[1].message == "type mismatch: got 'int'"

suite "filterFormDiagnostics scope":
  proc d(msg: string, line = 0, col = 0): LspDiag =
    LspDiag(message: msg, severity: 1, line: line, col: col)

  test "other errors on the same line are kept":
    let ds = @[d("undeclared field: 'Button1'", 3, 5),
               d("type mismatch: got 'int' but expected 'string'", 3, 20),
               d("undeclared identifier: 'zzz'", 3, 30),
               d("type mismatch: got 'int'", 3, 0)]
    let kept = filterFormDiagnostics(ds, toHashSet(["Button1"]))
    check kept.len == 3
    check kept[0].message.startsWith("type mismatch")
    check kept[1].message == "undeclared identifier: 'zzz'"
    check kept[2].col == 0

  test "only a cascade after the dropped diagnostic goes":
    let ds = @[d("undeclared field: 'Edit1'", 1, 8), d("expression '' has no type", 1, 8),
               d("expression '' has no type", 1, 2)]
    let kept = filterFormDiagnostics(ds, toHashSet(["Edit1"]))
    check kept.len == 1 and kept[0].col == 2

suite "filterTransientDiagnostics":
  proc d(msg: string, line: int): LspDiag = LspDiag(message: msg, severity: 1, line: line)

  let ds = @[d("undeclared field: ''", 2), d("expression '' has no type", 2),
             d("identifier expected", 2), d("undeclared identifier: 'x'", 2),
             d("identifier expected", 5)]

  test "drops incomplete-expression artifacts on the caret line":
    let kept = filterTransientDiagnostics(ds, 2, true)
    check kept.len == 2
    check kept[0].message == "undeclared identifier: 'x'"
    check kept[1].line == 5

  test "keeps everything when not suppressing or on other lines":
    check filterTransientDiagnostics(ds, 2, false) == ds
    check filterTransientDiagnostics(ds, 9, true) == ds

suite "a server that never ends its header":
  test "what it writes is not collected":
    var r: FrameReader
    var msg = ""
    for i in 0 ..< 3:
      r.feed(repeat('A', 100_000))
      check not r.nextMessage(msg)
    r.feed(encodeMessage("{}"))
    check r.nextMessage(msg) and msg == "{}"
