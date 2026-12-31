## The Language Server Protocol plumbing NimRAD needs to talk to
## `nimlangserver`, with no UI and no process handling: JSON-RPC 2.0
## framing and message builders, `file://` URIs, UTF-8 byte column <->
## UTF-16 code unit column conversion, and parsers for the server's
## diagnostics, completions, locations, hovers and signature help.
##
## Positions from the server are 0-based lines and 0-based UTF-16 columns.
## The editor works in UTF-8 bytes, so convert with `utf16ColToUtf8` /
## `utf8ColToUtf16` against the text of the line.

import std/[json, sets, strutils, tables]

# ---------------------------------------------------------------------------
# Framing

const MaxMessageLen* = 64 * 1024 * 1024
  ## A larger `Content-Length` is treated as garbage and its header dropped.

const MaxHeaderLen = 64 * 1024
  ## Bytes without the end of a header beyond this are garbage.

type
  FrameReader* = object
    ## Splits a byte stream into JSON-RPC message bodies.
    buf: string
    pos: int

proc encodeMessage*(body: string): string =
  ## Frames `body` with its `Content-Length` header.
  "Content-Length: " & $body.len & "\r\n\r\n" & body

proc feed*(r: var FrameReader, chunk: string) =
  ## Appends bytes read from the server.
  if r.pos > 0 and r.pos * 2 >= r.buf.len:
    r.buf = r.buf.substr(r.pos)
    r.pos = 0
  r.buf.add chunk

proc parseContentLength(header: string): int =
  ## The `Content-Length` of a header block, or -1 when absent or invalid.
  result = -1
  for line in header.split("\r\n"):
    let colon = line.find(':')
    if colon < 0: continue
    if line[0 ..< colon].strip.toLowerAscii == "content-length":
      let v = line[colon + 1 .. ^1].strip
      if v.len == 0 or v.len > 8: return -1
      for c in v:
        if c notin Digits: return -1
      try:
        return parseInt(v)
      except ValueError:
        return -1

proc nextMessage*(r: var FrameReader, msg: var string): bool =
  ## Takes the next complete message body out of the buffer. Returns false
  ## when no complete message is buffered yet. A header block without a
  ## usable `Content-Length` (missing, negative, absurd) is skipped.
  while true:
    let sep = r.buf.find("\r\n\r\n", r.pos)
    if sep < 0:
      if r.buf.len - r.pos > MaxHeaderLen:        # no server: do not collect it for ever
        r.buf.setLen 0
        r.pos = 0
      return false
    let len = parseContentLength(r.buf[r.pos ..< sep])
    let bodyStart = sep + 4
    if len < 0 or len > MaxMessageLen:
      r.pos = bodyStart
      continue
    if r.buf.len - bodyStart < len: return false
    msg = r.buf[bodyStart ..< bodyStart + len]
    r.pos = bodyStart + len
    if r.pos == r.buf.len:
      r.buf.setLen 0
      r.pos = 0
    return true

# ---------------------------------------------------------------------------
# Messages

proc makeRequest*(id: int, meth: string, params: JsonNode): string =
  ## A framed request. A nil `params` is left out.
  var n = %*{"jsonrpc": "2.0", "id": id, "method": meth}
  if params != nil: n["params"] = params
  encodeMessage($n)

proc makeNotification*(meth: string, params: JsonNode): string =
  ## A framed notification. A nil `params` is left out.
  var n = %*{"jsonrpc": "2.0", "method": meth}
  if params != nil: n["params"] = params
  encodeMessage($n)

proc makeResponse*(id: JsonNode, res: JsonNode): string =
  ## A framed response to a server request; `id` is echoed as given (int or
  ## string). A nil `res` becomes `null`.
  let n = %*{"jsonrpc": "2.0",
             "id": (if id == nil: newJNull() else: id),
             "result": (if res == nil: newJNull() else: res)}
  encodeMessage($n)

proc makeCancel*(id: int): string =
  ## A framed `$/cancelRequest` for request `id`.
  makeNotification("$/cancelRequest", %*{"id": id})

# ---------------------------------------------------------------------------
# URIs

const UriSafe = {'A'..'Z', 'a'..'z', '0'..'9', '-', '.', '_', '~', '/', ':'}

proc isDrivePath(p: string): bool =
  p.len >= 2 and p[0] in Letters and p[1] == ':'

proc pathToUri*(path: string): string =
  ## `/a/b c.nim` -> `file:///a/b%20c.nim`, `C:\a\b.nim` -> `file:///C:/a/b.nim`.
  var p = path
  if p.isDrivePath or p.startsWith("\\\\") or defined(windows):
    p = p.replace('\\', '/')
  if not p.startsWith("/"): p = "/" & p
  result = "file://"
  for c in p:
    if c in UriSafe: result.add c
    else: result.add '%' & toHex(ord(c), 2)

proc percentDecode(s: string): string =
  var i = 0
  while i < s.len:
    if s[i] == '%' and i + 2 < s.len and s[i + 1] in HexDigits and s[i + 2] in HexDigits:
      result.add chr(parseHexInt(s[i + 1 .. i + 2]))
      i += 3
    else:
      result.add s[i]
      inc i

proc uriToPathImpl*(uri: string, isWindows: bool): string =
  ## `uriToPath` for the given platform, so both can be tested anywhere.
  var rest = uri
  var host = ""
  if rest.toLowerAscii.startsWith("file://"):
    rest = rest[7 .. ^1]
    let slash = rest.find('/')
    if slash < 0:
      host = rest
      rest = ""
    else:
      host = rest[0 ..< slash]
      rest = rest[slash .. ^1]
  elif rest.toLowerAscii.startsWith("file:"):
    rest = rest[5 .. ^1]
  result = percentDecode(rest)
  if host.len > 0 and host.toLowerAscii != "localhost":
    result = "//" & percentDecode(host) & result # UNC
  if isWindows:
    if result.len >= 3 and result[0] == '/' and result[1 .. ^1].isDrivePath:
      result = result[1 .. ^1]
    result = result.replace('/', '\\')

proc uriToPath*(uri: string): string =
  ## A `file://` URI as a local path; on Windows `/C:/a` becomes `C:\a`.
  uriToPathImpl(uri, defined(windows))

# ---------------------------------------------------------------------------
# UTF-16 columns

proc runeLen(line: string, i: int): int =
  ## Bytes of the UTF-8 sequence starting at `i`, clamped to the line; an
  ## invalid lead byte counts as one byte.
  let b = ord(line[i])
  result =
    if b < 0x80: 1
    elif b >= 0xF0 and b <= 0xF7: 4
    elif b >= 0xE0: 3
    elif b >= 0xC0: 2
    else: 1
  if b > 0xF7: result = 1
  result = min(result, line.len - i)

proc utf16Units(n: int): int {.inline.} =
  if n == 4: 2 else: 1

proc utf8ColToUtf16*(line: string, byteCol: int): int =
  ## The UTF-16 column of byte offset `byteCol`. Clamped to the line; an
  ## offset inside a character maps to that character's start.
  let target = clamp(byteCol, 0, line.len)
  var i = 0
  while i < target:
    let n = runeLen(line, i)
    if i + n > target: break
    result += utf16Units(n)
    i += n

proc utf16ColToUtf8*(line: string, utf16Col: int): int =
  ## The byte offset of UTF-16 column `utf16Col`. Clamped to the line; a
  ## column inside a surrogate pair maps to the character's start.
  var units = 0
  while result < line.len:
    let n = runeLen(line, result)
    let u = utf16Units(n)
    if units + u > utf16Col: break
    units += u
    result += n

# ---------------------------------------------------------------------------
# Server data

type
  LspDiag* = object
    line*, col*, endLine*, endCol*: int ## 0-based; columns in UTF-16 units
    severity*: int                       ## 1 Error, 2 Warning, 3 Info, 4 Hint
    message*, source*: string

  LspCompletion* = object
    label*, detail*, insertText*: string
    kind*: int                           ## LSP CompletionItemKind, 0 if absent

  LspLocation* = object
    file*: string
    line*, col*: int                     ## 0-based; column in UTF-16 units

  LspTextEdit* = object
    line*, col*, endLine*, endCol*: int  ## 0-based lines; 0-based UTF-16 columns
    newText*: string

  LspFileEdits* = object
    file*: string
    edits*: seq[LspTextEdit]
    versioned*: bool
    version*: int

  LspWorkspaceEdit* = object
    incomplete*: bool                    ## unsupported operations or malformed edits
    files*: seq[LspFileEdits]            ## in the order the server sent them

proc intOf(n: JsonNode, key: string, default = 0): int =
  let v = n{key}
  # Protocol integers are signed 32-bit. Positions are converted to
  # one-based coordinates for display and must leave room for that offset.
  if v != nil and v.kind == JInt and v.getBiggestInt() in 0 ..< high(int32):
    return v.getInt()
  result = default

proc strOf(n: JsonNode, key: string): string =
  let v = n{key}
  if v != nil and v.kind == JString: v.getStr else: ""

proc parseDiagnostics*(params: JsonNode, file: var string): seq[LspDiag] =
  ## The diagnostics of a `textDocument/publishDiagnostics` notification;
  ## `file` receives the path they belong to.
  file = ""
  if params == nil or params.kind != JObject: return
  file = uriToPath(params.strOf("uri"))
  let ds = params{"diagnostics"}
  if ds == nil or ds.kind != JArray: return
  for d in ds:
    if d.kind != JObject: continue
    let s = d{"range", "start"}
    let e = d{"range", "end"}
    var x = LspDiag(severity: d.intOf("severity", 1),
                    message: d.strOf("message"), source: d.strOf("source"))
    if s != nil:
      x.line = s.intOf("line"); x.col = s.intOf("character")
    x.endLine = x.line; x.endCol = x.col
    if e != nil:
      x.endLine = e.intOf("line", x.line); x.endCol = e.intOf("character", x.col)
    result.add x

proc parseCompletions*(res: JsonNode): seq[LspCompletion] =
  ## The items of a completion result, a `CompletionList` or a bare array.
  if res == nil: return
  var items = res
  if res.kind == JObject: items = res{"items"}
  if items == nil or items.kind != JArray: return
  for it in items:
    if it.kind != JObject: continue
    var c = LspCompletion(label: it.strOf("label"), detail: it.strOf("detail"),
                          kind: it.intOf("kind"))
    c.insertText = it.strOf("insertText")
    if c.insertText.len == 0:
      let te = it{"textEdit"}
      if te != nil and te.kind == JObject: c.insertText = te.strOf("newText")
    if c.insertText.len == 0: c.insertText = c.label
    result.add c

proc parseLocation(n: JsonNode): (bool, LspLocation) =
  if n == nil or n.kind != JObject: return
  var uri, start: JsonNode
  if n.hasKey("targetUri"):
    uri = n["targetUri"]
    start = n{"targetSelectionRange", "start"}
    if start == nil: start = n{"targetRange", "start"}
  else:
    uri = n{"uri"}
    start = n{"range", "start"}
  if uri == nil or uri.kind != JString: return
  var loc = LspLocation(file: uriToPath(uri.getStr))
  if start != nil:
    loc.line = start.intOf("line"); loc.col = start.intOf("character")
  (true, loc)

proc parseLocations*(res: JsonNode): seq[LspLocation] =
  ## A definition-style result: `Location`, `Location[]` or `LocationLink[]`.
  if res == nil: return
  case res.kind
  of JObject:
    let (ok, l) = parseLocation(res)
    if ok: result.add l
  of JArray:
    for n in res:
      let (ok, l) = parseLocation(n)
      if ok: result.add l
  else: discard

proc parseTextEdit(n: JsonNode): (bool, LspTextEdit) =
  if n == nil or n.kind != JObject: return
  let s = n{"range", "start"}
  let e = n{"range", "end"}
  if s == nil or s.kind != JObject or e == nil or e.kind != JObject: return
  var x = LspTextEdit(newText: n.strOf("newText"))
  x.line = s.intOf("line"); x.col = s.intOf("character")
  x.endLine = e.intOf("line", x.line); x.endCol = e.intOf("character", x.col)
  (true, x)

proc addEdits(we: var LspWorkspaceEdit, uri: string, edits: JsonNode,
              version: JsonNode = nil) =
  ## Preserve usable edits for inspection, but never silently authorize a
  ## partial WorkspaceEdit (e.g. text changes coupled with a file rename).
  if edits == nil or edits.kind != JArray:
    we.incomplete = true
    return
  let file = uriToPath(uri)
  if not uri.toLowerAscii.startsWith("file:") or file.len == 0 or '\0' in file:
    we.incomplete = true
  let versioned = version != nil and version.kind == JInt
  let v = if versioned: version.getInt else: 0
  if version != nil and not versioned and version.kind != JNull: we.incomplete = true
  var parsed: seq[LspTextEdit]
  for n in edits:
    let (ok, x) = parseTextEdit(n)
    if ok: parsed.add x
    if not ok or n{"newText"} == nil or n{"newText"}.kind != JString:
      we.incomplete = true
      continue
    for side in ["start", "end"]:
      let pos = n{"range", side}
      if pos.intOf("line", -1) < 0 or pos.intOf("character", -1) < 0:
        we.incomplete = true
  if parsed.len == 0: return
  for fe in we.files.mitems:
    if fe.file == file:
      if fe.versioned != versioned or fe.version != v: we.incomplete = true
      fe.edits.add parsed
      return
  we.files.add LspFileEdits(file: file, edits: parsed, versioned: versioned, version: v)

proc parseWorkspaceEdit*(res: JsonNode): LspWorkspaceEdit =
  ## Group by file in server order. Prefer documentChanges; if it contains
  ## resource operations we cannot apply, keep the text but flag the result.
  if res == nil or res.kind == JNull: return
  if res.kind != JObject:
    result.incomplete = true
    return
  let dc = res{"documentChanges"}
  if dc != nil and dc.kind == JArray:
    for n in dc:
      let uri = n{"textDocument", "uri"}
      if uri == nil or uri.kind != JString:
        result.incomplete = true
        continue
      result.addEdits(uri.getStr, n{"edits"}, n{"textDocument", "version"})
    if result.files.len > 0: return
  elif dc != nil: result.incomplete = true
  let ch = res{"changes"}
  if ch != nil and ch.kind == JObject:
    for uri, edits in ch: result.addEdits(uri, edits)
  elif ch != nil: result.incomplete = true

proc stripFences(s: string): string =
  ## Markdown code fences (```nim ... ```) out of `s`: the fence lines go,
  ## the code between them stays. Runs of blank lines collapse to one, and
  ## the result is trimmed.
  var lines: seq[string]
  for raw in s.splitLines:
    let l = raw.strip(leading = false)
    if l.strip.startsWith("```"): continue
    if l.len == 0 and (lines.len == 0 or lines[^1].len == 0): continue
    lines.add l
  lines.join("\n").strip

proc markedText(n: JsonNode): string =
  ## A `MarkedString` (a string or `{language, value}`) or a `MarkupContent`
  ## (`{kind, value}`) as text.
  if n == nil: return ""
  case n.kind
  of JString: n.getStr
  of JObject: n.strOf("value")
  else: ""

proc parseHover*(res: JsonNode): string =
  ## The text of a hover result (`Hover`): its `contents` as a `MarkupContent`,
  ## a bare string, a `MarkedString` or an array of them, with the markdown
  ## code fences removed. "" for `null` or nothing to show.
  if res == nil or res.kind != JObject: return ""
  let c = res{"contents"}
  if c == nil: return ""
  var parts: seq[string]
  if c.kind == JArray:
    for it in c:
      let t = stripFences(markedText(it))
      if t.len > 0: parts.add t
  else:
    let t = stripFences(markedText(c))
    if t.len > 0: parts.add t
  parts.join("\n\n")

proc parseSignatureHelp*(res: JsonNode): seq[string] =
  ## The labels of the signatures of a `SignatureHelp` result (empty ones
  ## left out).
  if res == nil or res.kind != JObject: return
  let sigs = res{"signatures"}
  if sigs == nil or sigs.kind != JArray: return
  for s in sigs:
    if s.kind != JObject: continue
    let l = s.strOf("label").strip
    if l.len > 0: result.add l

# ---------------------------------------------------------------------------
# Form diagnostics

proc styleKey(s: string): string =
  ## Nim identifier equality: first character exact, the rest case- and
  ## underscore-insensitive.
  for i, c in s:
    if i == 0: result.add c
    elif c != '_': result.add c.toLowerAscii

proc undeclaredName(msg: string): string =
  ## `X` of an `undeclared field: 'X'` / `undeclared identifier: 'X'` message.
  for prefix in ["undeclared field: '", "undeclared identifier: '"]:
    let i = msg.find(prefix)
    if i >= 0:
      let start = i + prefix.len
      let stop = msg.find('\'', start)
      if stop > start: return msg[start ..< stop]
  ""

proc filterFormDiagnostics*(diags: seq[LspDiag],
                            designerNames: HashSet[string]): seq[LspDiag] =
  ## Drops "undeclared" diagnostics about components that exist in the
  ## designer but not yet in the saved form file, which the server cannot know.
  ## Only those diagnostics go, plus the cascade the missing component causes
  ## further along the same line; any other error on the line stays.
  if designerNames.len == 0: return diags
  var keys = initHashSet[string]()
  for n in designerNames: keys.incl n.styleKey
  var firstCol = initTable[int, int]()      # line -> first column of a dropped diagnostic
  proc dropped(d: LspDiag): bool =
    let name = undeclaredName(d.message)
    name.len > 0 and name.styleKey in keys
  for d in diags:
    if dropped(d):
      firstCol[d.line] = min(firstCol.getOrDefault(d.line, high(int)), d.col)
  if firstCol.len == 0: return diags
  for d in diags:
    if dropped(d): continue
    if d.line in firstCol and d.col >= firstCol[d.line]:
      var cascade = false
      for s in ["has no type", "undeclared field:", "attempting to call",
                "cannot be assigned"]:
        if s in d.message:
          cascade = true
          break
      if cascade: continue
    result.add d

proc filterTransientDiagnostics*(diags: seq[LspDiag], caretLine: int,
                                 suppressIncomplete: bool): seq[LspDiag] =
  ## Drops the artifacts of a half-typed expression (`self.`) on the caret line.
  if not suppressIncomplete: return diags
  for d in diags:
    if d.line == caretLine:
      let m = d.message
      if "undeclared field: ''" in m or "expression '' has no type" in m or
         "identifier expected" in m: continue
    result.add d
