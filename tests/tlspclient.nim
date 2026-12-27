import std/[unittest, os, osproc, strutils, times, monotimes, json, sugar, sequtils]
when defined(posix): import std/posix
import nimvcl
import ide/[lspclient, lspproto, lspsync, proctree]

let root = getTempDir() / ("nimrad-lsp-" & $getCurrentProcessId())
removeDir root
createDir root / "src"
let mainNim = root / "src" / "app.nim"
writeFile(mainNim, "echo 1\n")

# A tiny language server speaking JSON-RPC over stdio. Modes:
#   normal    asks for workspace/configuration after `initialized`
#   noconfig  never asks (the client must fall back to its grace timer)
#   cfgfirst  asks for workspace/configuration before replying to `initialize`
#   crash     exits as soon as it gets `initialize`
# Initialization shares the request deadline. On busy Windows workers a new
# process can take longer than 4 s. Keep a non-default value to verify the
# configured timeout is actually sent to the server.
const
  mockTimeoutMs = when defined(windows): 15_123 else: 4321
  waitSeconds = float(mockTimeoutMs) / 1000.0 + 6.0

const mockSrc = """
import std/[json, os, strutils, tables]
import ide/lspproto

var mode = "normal"
var project = ""
var syncMode = "num1"
var statePrefix = ""
var quietDiag = false
for a in commandLineParams():
  if a.startsWith("--mode="): mode = a[7 .. ^1]
  elif a.startsWith("--project="): project = a[10 .. ^1]
  elif a.startsWith("--sync="): syncMode = a[7 .. ^1]
  elif a.startsWith("--state="): statePrefix = a[8 .. ^1]
  elif a == "--quiet": quietDiag = true

proc readMsg(): string =
  var len = -1
  while true:
    var line: string
    if not stdin.readLine(line): quit 0
    if line.len == 0: break
    if line.toLowerAscii.startsWith("content-length:"): len = parseInt(line[15 .. ^1].strip)
  if len < 0: quit 2
  result = newString(len)
  if len > 0 and stdin.readBuffer(addr result[0], len) != len: quit 0

proc send(n: JsonNode) =
  stdout.write encodeMessage($n)
  stdout.flushFile

proc reply(id, res: JsonNode) = send %*{"jsonrpc": "2.0", "id": id, "result": res}
proc notify(meth: string, params: JsonNode) =
  send %*{"jsonrpc": "2.0", "method": meth, "params": params}
proc publish(uri, msg: string) =
  if quietDiag: return
  notify("textDocument/publishDiagnostics", %*{"uri": uri, "diagnostics": [
    {"range": {"start": {"line": 1, "character": 2}, "end": {"line": 1, "character": 5}},
     "severity": 1, "source": "nim", "message": msg}]})

proc lspPosToOffset(doc: string, targetLine, targetChar: int): int =
  var line = 0
  var i = 0
  while line < targetLine and i < doc.len:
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
  i + utf16ColToUtf8(doc[i ..< lineEnd], targetChar)

proc applyChange(doc: string, ch: JsonNode): string =
  if not ch.hasKey("range"):
    return ch["text"].getStr
  let r = ch["range"]
  let s = r["start"]
  let e = r["end"]
  let a = lspPosToOffset(doc, s["line"].getInt, s["character"].getInt)
  let b = lspPosToOffset(doc, e["line"].getInt, e["character"].getInt)
  doc[0 ..< a] & ch["text"].getStr & doc[b .. ^1]

proc initResultFor(kind: string): JsonNode =
  if kind == "nocaps":
    return %*{}
  var caps = %*{"completionProvider": {}, "definitionProvider": true,
                "hoverProvider": true, "signatureHelpProvider": {}}
  case kind
  of "num0": caps["textDocumentSync"] = %0
  of "num1": caps["textDocumentSync"] = %1
  of "num2": caps["textDocumentSync"] = %2
  of "obj0": caps["textDocumentSync"] = %*{"openClose": true, "change": 0}
  of "obj0closed": caps["textDocumentSync"] = %*{"openClose": false, "change": 0}
  of "obj1": caps["textDocumentSync"] = %*{"openClose": true, "change": 1}
  of "obj2": caps["textDocumentSync"] = %*{"openClose": true, "change": 2,
                                           "save": {"includeText": true}}
  of "obj2nooc": caps["textDocumentSync"] = %*{"change": 2}
  of "objomitted": caps["textDocumentSync"] = %*{"openClose": true}
  of "nullsync": caps["textDocumentSync"] = newJNull()
  of "missing": discard
  else: caps["textDocumentSync"] = %1
  %*{"capabilities": caps}

var configured = false
var docs = initTable[string, string]()
var openCount, changeCount, incCount, fullCount, closeCount = 0
var changeWireBytes = 0

while true:
  let rawBody = readMsg()
  let n = parseJson(rawBody)
  let meth = n{"method"}.getStr
  let id = n{"id"}
  let p = n{"params"}
  case meth
  of "initialize":
    if mode == "crash": quit 3
    if mode == "cfgfirst":
      send %*{"jsonrpc": "2.0", "id": "cfg-1", "method": "workspace/configuration",
              "params": {"items": [{"section": "nim"}]}}
    reply(id, initResultFor(syncMode))
  of "initialized":
    send %*{"jsonrpc": "2.0", "id": 900, "method": "window/workDoneProgress/create",
            "params": {"token": "tok"}}
    notify("$/progress", %*{"token": "tok", "value": {"kind": "begin", "title": "Indexing"}})
    if mode != "noconfig" and mode != "cfgfirst":
      send %*{"jsonrpc": "2.0", "id": "cfg-1", "method": "workspace/configuration",
              "params": {"items": [{"section": "nim"}]}}
  of "":
    if id != nil and id.kind == JString and id.getStr == "cfg-1":
      let r = n{"result"}
      let ok = r != nil and r.kind == JArray and r.len == 1 and
               r[0]{"projectMapping"}[0]{"projectFile"}.getStr == project and
               r[0]{"projectMapping"}[0]{"fileRegex"}.getStr == ".*\\.nim$" and
               r[0]{"maxNimsuggestProcesses"}.getInt == 1 and
               r[0]{"timeout"}.getInt == @mockTimeoutMs@
      configured = ok
      notify("window/showMessage", %*{"type": 3,
             "message": (if ok: "config ok" else: "config BAD " & $r)})
  of "textDocument/didOpen":
    let td = p["textDocument"]
    let uri = td["uri"].getStr
    let text = td["text"].getStr
    docs[uri] = text
    inc openCount
    let early = mode == "normal" and not configured
    publish(uri, "open v" & $td["version"].getInt &
            (if early: " EARLY" else: "") & " " & text)
  of "textDocument/didChange":
    let td = p["textDocument"]
    let uri = td["uri"].getStr
    inc changeCount
    changeWireBytes += ("Content-Length: " & $rawBody.len & "\r\n\r\n").len + rawBody.len
    var cur = docs.getOrDefault(uri)
    for ch in p["contentChanges"]:
      if ch.hasKey("range"): inc incCount
      else: inc fullCount
      cur = applyChange(cur, ch)
    docs[uri] = cur
    publish(uri, "change v" & $td["version"].getInt & " " & cur)
  of "textDocument/didClose":
    let uri = p["textDocument"]["uri"].getStr
    inc closeCount
    docs.del uri
  of "textDocument/didSave":
    publish(p["textDocument"]["uri"].getStr, "save " & p{"text"}.getStr)
  of "textDocument/completion":
    let line = p["position"]["line"].getInt
    if line == 98: discard                             # never answers
    else:
      reply(id, %*{"isIncomplete": false, "items": [
        {"label": "alpha@" & $line, "kind": 3, "detail": "proc ()"},
        {"label": "beta", "insertText": "beta()"}]})
  of "textDocument/definition":
    let pos = p["position"]
    if pos["line"].getInt == 97: quit 4                # crash while requests are in flight
    if pos["line"].getInt == 90 and statePrefix.len > 0:
      let uri = p["textDocument"]["uri"].getStr
      writeFile(statePrefix & ".doc", docs.getOrDefault(uri))
      writeFile(statePrefix & ".stats", $(%*{"opens": openCount, "changes": changeCount,
        "inc": incCount, "full": fullCount, "closes": closeCount,
        "changeWireBytes": changeWireBytes}))
    reply(id, %*[{"uri": p["textDocument"]["uri"],
                  "range": {"start": {"line": pos["line"].getInt + 10,
                                      "character": pos["character"].getInt + 1},
                            "end": {"line": 0, "character": 0}}}])
  of "textDocument/hover":
    let pos = p["position"]
    if pos["line"].getInt == 99: reply(id, newJNull())
    elif pos["line"].getInt == 98: discard           # never answers (timeout)
    else:
      reply(id, %*{"contents": {"kind": "markdown", "value":
        "```nim\nproc hovered@" & $pos["line"].getInt & ":" & $pos["character"].getInt &
        "()\n```\nDocs."}})
  of "textDocument/signatureHelp":
    let line = p["position"]["line"].getInt
    if line == 99: reply(id, newJNull())
    elif line == 98: discard                           # never answers
    else:
      reply(id, %*{"signatures": [{"label": "proc sig@" & $line & "(a: int)"},
                                  {"label": "proc sig@" & $line & "(a: string)"}],
                   "activeSignature": 0})
  of "textDocument/references":
    let pos = p["position"]
    let line = pos["line"].getInt
    if line == 98: discard                             # never answers
    elif line == 96:
      send %*{"jsonrpc": "2.0", "id": id, "error": {"code": -32603, "message": "boom"}}
    elif line == 99: reply(id, newJNull())
    else:
      let uri = p["textDocument"]["uri"]
      var arr = %*[{"uri": uri, "range": {"start": {"line": line + 1, "character": pos["character"].getInt},
                                          "end": {"line": line + 1, "character": 9}}},
                   {"uri": "file:///other%20dir/b.nim",
                    "range": {"start": {"line": line + 2, "character": 3},
                              "end": {"line": line + 2, "character": 9}}}]
      if p["context"]["includeDeclaration"].getBool:
        arr.add %*{"uri": uri, "range": {"start": {"line": 0, "character": 0},
                                         "end": {"line": 0, "character": 1}}}
      reply(id, arr)
  of "textDocument/rename":
    let pos = p["position"]
    let line = pos["line"].getInt
    let newName = p["newName"].getStr
    if line == 98: discard                             # never answers
    elif line == 96:
      send %*{"jsonrpc": "2.0", "id": id, "error": {"code": -32803, "message": "cannot rename"}}
    elif line == 99: reply(id, newJNull())
    else:
      var changes = newJObject()
      changes[p["textDocument"]["uri"].getStr] = %*[
        {"range": {"start": {"line": line, "character": 1}, "end": {"line": line, "character": 4}},
         "newText": newName},
        {"range": {"start": {"line": line + 1, "character": 2}, "end": {"line": line + 1, "character": 5}},
         "newText": newName}]
      changes["file:///other%20dir/b.nim"] = %*[
        {"range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 3}},
         "newText": newName}]
      reply(id, %*{"changes": changes})
  of "shutdown": reply(id, newJNull())
  of "exit": quit 0
  else: discard
"""

let mockExe = root / addFileExt("mocklsp", ExeExt)
block buildMock:
  let src = root / "mocklsp.nim"
  writeFile(src, mockSrc.replace("@mockTimeoutMs@", $mockTimeoutMs))
  let srcDir = currentSourcePath().parentDir.parentDir / "src"
  let (output, code) = execCmdEx(quoteShellCommand([getCurrentCompilerExe(), "c",
    "--hints:off", "--warnings:off", "--path:" & srcDir, "--nimcache:" & root / "cache",
    "-o:" & mockExe, src]))
  if code != 0:
    echo output
    quit "cannot build the mock server", 1

var
  diags: seq[(string, seq[LspDiag])]
  statuses: seq[string]
  uiThread = getThreadId()
  offThread = false

proc onDiag(file: string, ds: seq[LspDiag]) =
  if getThreadId() != uiThread: offThread = true
  diags.add (file, ds)
proc onStatus(msg: string) = statuses.add msg

proc pumpUntil(cond: proc(): bool, seconds = waitSeconds): bool =
  let t0 = epochTime()
  while not cond():
    if epochTime() - t0 > seconds:
      if seconds >= 5.0:
        echo "LSP wait expired after ", seconds, " s, state ", lspState(), ", statuses ", statuses
      return false
    Application.processMessages(20)
    lspTick()
  true

proc mockCfg(mode: string, syncMode = "num1", statePrefix = "", quiet = false): LspConfig =
  var args = @["--mode=" & mode, "--project=src/app.nim", "--sync=" & syncMode]
  if statePrefix.len > 0: args.add "--state=" & statePrefix
  if quiet: args.add "--quiet"
  LspConfig(exe: mockExe, args: args,
            rootDir: root, mainFile: mainNim, timeoutMs: mockTimeoutMs,
            stderrLog: root / ("stderr-" & mode & "-" & syncMode & ".log"))

proc syncBarrier(file, statePrefix: string): tuple[doc: string, stats: JsonNode] =
  var done = false
  doAssert lspRequestDefinition(file, 90, 0, proc(ls: seq[LspLocation]) = done = true)
  doAssert pumpUntil(() => done, 10.0)
  (readFile(statePrefix & ".doc"), parseJson(readFile(statePrefix & ".stats")))

proc hasDiag(sub: string): bool =
  for (_, ds) in diags:
    for d in ds:
      if sub in d.message: return true

proc processGone(pid: int): bool =
  when defined(posix): kill(Pid(pid), 0) != 0
  else: true

Application.init()
var problems: seq[string]
setLspCallbacks(onDiag, onStatus, proc(msg: string) = problems.add msg)

suite "lspclient":
  setup:
    diags = @[]
    statuses = @[]
    problems = @[]
    offThread = false

  test "finding the server":
    check findNimLangServer(mockExe) == mockExe
    check findNimLangServer("/no/such/dir/nimlangserver") != "/no/such/dir/nimlangserver"

  test "missing executable is a quiet no-op":
    check not startLsp(LspConfig(exe: "/no/such/dir/nimlangserver-xyz", rootDir: root))
    check lspState() == lsOff
    lspDidOpen(mainNim, "x", 1)          # ignored, no crash
    check not lspRequestCompletion(mainNim, 0, 0, proc(items: seq[LspCompletion]) = discard)
    check not lspRequestHover(mainNim, 0, 0, proc(t: string) = discard)
    check not lspRequestSignatureHelp(mainNim, 0, 0, proc(s: seq[string]) = discard)
    check not lspRequestReferences(mainNim, 0, 0, true, proc(ls: seq[LspLocation]) = discard)
    check not lspRequestRename(mainNim, 0, 0, "x", proc(e: LspWorkspaceEdit) = discard)
    lspTick()
    stopLsp()
    check lspState() == lsOff

  test "handshake holds didOpen until configured, then sync and requests":
    check startLsp(mockCfg("normal"))
    check lspState() == lsStarting
    let pid = lspPid()
    check pid > 0
    lspDidOpen(mainNim, "hello", 1)      # held back: not configured yet
    lspDidChange(mainNim, "hello2", 2)   # updates the held-back text
    check pumpUntil(() => lspReady())
    check pumpUntil(() => hasDiag("open v2"))
    check not hasDiag("EARLY")
    check hasDiag("open v2 hello2")
    check pumpUntil(() => "config ok" in statuses)
    check "Indexing" in statuses
    check "nimlangserver ready" in statuses

    # diagnostics are parsed
    check diags[^1][0] == mainNim
    let d = diags[^1][1][0]
    check d.line == 1 and d.col == 2 and d.endLine == 1 and d.endCol == 5
    check d.severity == 1 and d.source == "nim"

    lspDidChange(mainNim, "edited", 3)
    check pumpUntil(() => hasDiag("change v3 edited"))
    lspDidSave(mainNim, "saved")
    check pumpUntil(() => hasDiag("save saved"))

    # completion: a newer request replaces the first
    var comps: seq[seq[LspCompletion]]
    var compThreadOk = true
    let cb = proc(items: seq[LspCompletion]) =
      if getThreadId() != uiThread: compThreadOk = false
      comps.add items
    check lspRequestCompletion(mainNim, 1, 0, cb)
    check lspRequestCompletion(mainNim, 2, 0, cb)
    check pumpUntil(() => comps.len >= 1)
    discard pumpUntil(() => false, 0.3)  # give a stray first reply time to show up
    check comps.len == 1
    check compThreadOk
    check comps[0].len == 2
    check comps[0][0].label == "alpha@2" and comps[0][0].kind == 3
    check comps[0][0].detail == "proc ()" and comps[0][0].insertText == "alpha@2"
    check comps[0][1].insertText == "beta()"

    var locs: seq[LspLocation]
    var gotDef = false
    check lspRequestDefinition(mainNim, 4, 7, proc(ls: seq[LspLocation]) =
      gotDef = true
      locs = ls)
    check pumpUntil(() => gotDef)
    check locs.len == 1
    check locs[0].file == mainNim and locs[0].line == 14 and locs[0].col == 8

    # hover: a newer request replaces the first; markdown fences are stripped
    var hovers: seq[string]
    var hoverThreadOk = true
    let hcb = proc(t: string) =
      if getThreadId() != uiThread: hoverThreadOk = false
      hovers.add t
    check lspRequestHover(mainNim, 1, 2, hcb)
    check lspRequestHover(mainNim, 3, 4, hcb)
    check pumpUntil(() => hovers.len >= 1)
    discard pumpUntil(() => false, 0.3)
    check hovers == @["proc hovered@3:4()\nDocs."]
    check hoverThreadOk
    hovers.setLen 0
    check lspRequestHover(mainNim, 99, 0, hcb)          # null result
    check pumpUntil(() => hovers.len >= 1)
    check hovers == @[""]

    # signature help: same replacement rule
    var sigs: seq[seq[string]]
    let scb = proc(s: seq[string]) = sigs.add s
    check lspRequestSignatureHelp(mainNim, 5, 0, scb)
    check lspRequestSignatureHelp(mainNim, 6, 0, scb)
    check pumpUntil(() => sigs.len >= 1)
    discard pumpUntil(() => false, 0.3)
    check sigs == @[@["proc sig@6(a: int)", "proc sig@6(a: string)"]]
    sigs.setLen 0
    check lspRequestSignatureHelp(mainNim, 99, 0, scb)
    check pumpUntil(() => sigs.len >= 1)
    check sigs == @[newSeq[string]()]

    # references: a newer request replaces the first (which is cancelled)
    var refs: seq[seq[LspLocation]]
    var refsThreadOk = true
    let rcb = proc(ls: seq[LspLocation]) =
      if getThreadId() != uiThread: refsThreadOk = false
      refs.add ls
    check lspRequestReferences(mainNim, 10, 2, false, rcb)
    check lspRequestReferences(mainNim, 20, 5, false, rcb)
    check pumpUntil(() => refs.len >= 1)
    discard pumpUntil(() => false, 0.3)
    check refs.len == 1
    check refsThreadOk
    check refs[0].len == 2
    check refs[0][0] == LspLocation(file: mainNim, line: 21, col: 5)
    check refs[0][1] == LspLocation(file: uriToPath("file:///other%20dir/b.nim"), line: 22, col: 3)
    refs.setLen 0
    check lspRequestReferences(mainNim, 30, 1, true, rcb)   # includeDeclaration
    check pumpUntil(() => refs.len >= 1)
    check refs[0].len == 3
    check refs[0][2] == LspLocation(file: mainNim, line: 0, col: 0)
    refs.setLen 0
    check lspRequestReferences(mainNim, 99, 0, true, rcb)   # null result
    check pumpUntil(() => refs.len >= 1)
    check refs == @[newSeq[LspLocation]()]
    refs.setLen 0
    check lspRequestReferences(mainNim, 96, 0, true, rcb)   # error response
    check pumpUntil(() => refs.len >= 1)
    check refs == @[newSeq[LspLocation]()]

    # rename: same replacement rule; the edits are grouped per file
    var renames: seq[LspWorkspaceEdit]
    var renameThreadOk = true
    let ncb = proc(e: LspWorkspaceEdit) =
      if getThreadId() != uiThread: renameThreadOk = false
      renames.add e
    check lspRequestRename(mainNim, 10, 2, "first", ncb)
    check lspRequestRename(mainNim, 20, 5, "better", ncb)
    check pumpUntil(() => renames.len >= 1)
    discard pumpUntil(() => false, 0.3)
    check renames.len == 1
    check renameThreadOk
    check renames[0].files.len == 2
    check renames[0].files[0].file == mainNim
    check renames[0].files[0].edits == @[
      LspTextEdit(line: 20, col: 1, endLine: 20, endCol: 4, newText: "better"),
      LspTextEdit(line: 21, col: 2, endLine: 21, endCol: 5, newText: "better")]
    check renames[0].files[1].file == uriToPath("file:///other%20dir/b.nim")
    check renames[0].files[1].edits ==
      @[LspTextEdit(line: 0, col: 0, endLine: 0, endCol: 3, newText: "better")]
    renames.setLen 0
    check lspRequestRename(mainNim, 99, 0, "x", ncb)        # null result
    check pumpUntil(() => renames.len >= 1)
    check renames[0].files.len == 0
    check lspLastRenameError() == ""
    renames.setLen 0
    check lspRequestRename(mainNim, 96, 0, "x", ncb)        # error response
    check pumpUntil(() => renames.len >= 1)
    check renames[0].files.len == 0
    check lspLastRenameError() == "cannot rename"

    lspDidClose(mainNim)
    check not offThread

    let t0 = epochTime()
    stopLsp()
    check epochTime() - t0 < 10
    check lspState() == lsOff
    check lspPid() == 0
    check processGone(pid)

  test "server that never asks for its configuration":
    var cfg = mockCfg("noconfig")
    cfg.configGraceMs = 300
    check startLsp(cfg)
    lspDidOpen(mainNim, "late", 1)
    check pumpUntil(() => lspReady())
    check pumpUntil(() => hasDiag("open v1 late"))
    stopLsp()
    check lspState() == lsOff

  test "a configuration request before the initialize reply does not make it ready":
    var cfg = mockCfg("cfgfirst")
    cfg.configGraceMs = 3000
    check startLsp(cfg)
    lspDidOpen(mainNim, "early", 1)
    check not pumpUntil(() => lspReady(), 1.0)   # capabilities may still change
    check pumpUntil(() => lspReady())       # the grace timer finishes it
    check pumpUntil(() => hasDiag("open v1 early"))
    stopLsp()

  test "a hover that is not answered times out with an empty text":
    check startLsp(mockCfg("normal"))
    check pumpUntil(() => lspReady())
    var got: seq[string]
    check lspRequestHover(mainNim, 98, 0, proc(t: string) = got.add t)
    check pumpUntil(() => got.len >= 1)
    check got == @[""]
    stopLsp()

  test "references and rename that are not answered time out with empty results":
    check startLsp(mockCfg("normal"))
    check pumpUntil(() => lspReady())
    var gotRefs, gotRename = false
    var refLocs = @[LspLocation(file: "stale")]
    var edit = LspWorkspaceEdit(files: @[LspFileEdits(file: "stale")])
    check lspRequestReferences(mainNim, 98, 0, true, proc(ls: seq[LspLocation]) =
      gotRefs = true; refLocs = ls)
    var renameErr = ""
    check lspRequestRename(mainNim, 98, 0, "x", proc(e: LspWorkspaceEdit) =
      gotRename = true; edit = e; renameErr = lspLastRenameError())
    check pumpUntil(() => gotRefs and gotRename)
    check refLocs.len == 0
    check edit.files.len == 0
    check "timed out" in renameErr
    stopLsp()

  test "restarting stops the old server":
    check startLsp(mockCfg("normal"))
    let pid1 = lspPid()
    check pumpUntil(() => lspReady())
    check startLsp(mockCfg("normal"))
    check lspPid() != pid1
    check processGone(pid1)
    check pumpUntil(() => lspReady())
    stopLsp()

  test "pending callbacks drain with empty results and onReset runs on crash":
    var resets = 0
    var cfg = mockCfg("normal")
    cfg.onReset = proc() = inc resets
    defer: stopLsp()
    require startLsp(cfg)
    require pumpUntil(() => lspReady())
    var
      gotComp, gotDef, gotHover, gotSig, gotRefs, gotRename = false
      refLocs: seq[LspLocation] = @[LspLocation(file: "stale")]
      renameEdit = LspWorkspaceEdit(files: @[LspFileEdits(file: "stale")])
      compItems: seq[LspCompletion] = @[LspCompletion(label: "stale")]
      defLocs: seq[LspLocation] = @[LspLocation(file: "stale")]
      hoverText = "stale"
      sigItems: seq[string] = @["stale"]
    check lspRequestCompletion(mainNim, 98, 0, proc(items: seq[LspCompletion]) =
      gotComp = true; compItems = items)
    check lspRequestHover(mainNim, 98, 0, proc(t: string) =
      gotHover = true; hoverText = t)
    check lspRequestSignatureHelp(mainNim, 98, 0, proc(s: seq[string]) =
      gotSig = true; sigItems = s)
    check lspRequestReferences(mainNim, 98, 0, true, proc(ls: seq[LspLocation]) =
      gotRefs = true; refLocs = ls)
    var crashRenameErr = ""
    check lspRequestRename(mainNim, 98, 0, "x", proc(e: LspWorkspaceEdit) =
      gotRename = true; renameEdit = e; crashRenameErr = lspLastRenameError())
    check lspRequestDefinition(mainNim, 97, 0, proc(ls: seq[LspLocation]) =
      gotDef = true; defLocs = ls)
    check pumpUntil(() => gotComp and gotDef and gotHover and gotSig and gotRefs and
                          gotRename and resets >= 1, 5.0)
    check refLocs.len == 0
    check renameEdit.files.len == 0
    check "stopped" in crashRenameErr
    check compItems.len == 0
    check defLocs.len == 0
    check hoverText == ""
    check sigItems.len == 0
    check resets == 1
    check pumpUntil(() => lspReady())
    stopLsp()
    check lspState() == lsOff

  test "a server started while the crash is told is the only one":
    var entered = false
    var pid = 0
    var cfg = mockCfg("crash")
    cfg.onReset = proc() =
      if entered: return
      entered = true
      check startLsp(mockCfg("normal"))
      pid = lspPid()
    check startLsp(cfg)
    check pumpUntil(() => pid != 0)
    check lspPid() == pid
    check pumpUntil(() => lspReady())
    check lspPid() == pid
    stopLsp()

  test "a server that keeps crashing ends in lsFailed":
    check startLsp(mockCfg("crash"))
    check pumpUntil(() => lspState() == lsFailed, waitSeconds * MaxCrashes.float)
    checkpoint("Crash sequence: " & $statuses)
    check statuses.count("nimlangserver stopped unexpectedly; restarting") == MaxCrashes - 1
    check statuses[^1].contains("giving up")
    check problems == @[statuses[^1]]        # a restart is none
    check lspPid() == 0
    check not lspRequestDefinition(mainNim, 0, 0, proc(ls: seq[LspLocation]) = discard)
    stopLsp()
    check lspState() == lsOff

  test "sync capabilities: numeric, object, None, missing/legacy, and reset on replacement":
    # 1. Numeric incremental (2)
    let st1 = root / "st-num2"
    check startLsp(mockCfg("normal", "num2", st1))
    check pumpUntil(() => lspReady())
    check lspSyncKind() == lskIncremental
    check lspSyncCaps() == LspSyncCaps(openClose: true, change: lskIncremental,
                                       save: true, saveIncludeText: true)
    lspDidOpen(mainNim, "hello world\n", 1)
    lspDidChange(mainNim, "hello nim\n", 2)
    let r1 = syncBarrier(mainNim, st1)
    check r1.doc == "hello nim\n"
    check r1.stats["opens"].getInt == 1
    check r1.stats["changes"].getInt == 1
    check r1.stats["inc"].getInt == 1
    check r1.stats["full"].getInt == 0

    # Malformed UTF-8 falls back to full sync so column counts never desync
    lspDidChange(mainNim, "bad \xFF\xFE utf8\n", 3)
    let r1Bad = syncBarrier(mainNim, st1)
    check r1Bad.stats["full"].getInt == 1
    lspDidChange(mainNim, "clean again\n", 4)
    let r1Clean = syncBarrier(mainNim, st1)
    check r1Clean.doc == "clean again\n"
    check r1Clean.stats["full"].getInt == 2

    # 2. Replace server with numeric None (0): capabilities reset before ready, then None
    let st2 = root / "st-num0"
    check startLsp(mockCfg("normal", "num0", st2))
    check lspSyncKind() == lskFull                     # reset on server replacement
    check pumpUntil(() => lspReady())
    check lspSyncKind() == lskNone
    check lspSyncCaps() == LspSyncCaps(openClose: false, change: lskNone)
    lspDidOpen(mainNim, "a", 1)
    lspDidChange(mainNim, "ab", 2)
    lspDidClose(mainNim)
    let r2 = syncBarrier(mainNim, st2)
    check r2.stats["opens"].getInt == 0
    check r2.stats["changes"].getInt == 0
    check r2.stats["closes"].getInt == 0

    # 3. Replace with object None + openClose=true
    let st3 = root / "st-obj0"
    check startLsp(mockCfg("normal", "obj0", st3))
    check pumpUntil(() => lspReady())
    check lspSyncCaps() == LspSyncCaps(openClose: true, change: lskNone)
    lspDidOpen(mainNim, "initial", 1)
    lspDidChange(mainNim, "edited", 2)
    let r3 = syncBarrier(mainNim, st3)
    check r3.doc == "initial"
    check r3.stats["opens"].getInt == 1
    check r3.stats["changes"].getInt == 0
    lspDidClose(mainNim)
    let r3b = syncBarrier(mainNim, st3)
    check r3b.stats["closes"].getInt == 1

    # 4. Object with omitted `change` defaults to None
    let st4 = root / "st-objomitted"
    check startLsp(mockCfg("normal", "objomitted", st4))
    check pumpUntil(() => lspReady())
    check lspSyncCaps() == LspSyncCaps(openClose: true, change: lskNone)
    lspDidOpen(mainNim, "keep", 1)
    lspDidChange(mainNim, "ignored", 2)
    let r4 = syncBarrier(mainNim, st4)
    check r4.doc == "keep"
    check r4.stats["changes"].getInt == 0

    # 5. Object with `change: 2` and omitted `openClose` defaults `openClose` to false
    let st5 = root / "st-obj2nooc"
    check startLsp(mockCfg("normal", "obj2nooc", st5))
    check pumpUntil(() => lspReady())
    check lspSyncCaps() == LspSyncCaps(openClose: false, change: lskIncremental,
                                       save: false, saveIncludeText: false)
    lspDidOpen(mainNim, "foo\n", 1)
    lspDidChange(mainNim, "bar\n", 2)
    lspDidSave(mainNim, "bar\n")
    lspDidClose(mainNim)
    let r5 = syncBarrier(mainNim, st5)
    check r5.stats["opens"].getInt == 0
    check r5.stats["changes"].getInt == 0
    check r5.stats["closes"].getInt == 0

    # 6. Missing / null / legacy capabilities fall back to full sync
    for legacyMode in ["missing", "nullsync", "nocaps", "obj1"]:
      let stL = root / ("st-" & legacyMode)
      check startLsp(mockCfg("normal", legacyMode, stL))
      check pumpUntil(() => lspReady())
      let wantSave = legacyMode != "obj1"
      check lspSyncCaps() == LspSyncCaps(openClose: true, change: lskFull,
                                         save: wantSave, saveIncludeText: wantSave)
      lspDidOpen(mainNim, "one", 1)
      lspDidChange(mainNim, "two", 2)
      let rL = syncBarrier(mainNim, stL)
      check rL.doc == "two"
      check rL.stats["full"].getInt == 1
      check rL.stats["inc"].getInt == 0

    stopLsp()
    check lspSyncKind() == lskFull

  test "incremental reconstruction: emoji, CRLF, paste, undo/redo via CodeEdit without overwriting hooks":
    let st = root / "st-codeedit"
    check startLsp(mockCfg("normal", "obj2", st))
    check pumpUntil(() => lspReady())
    check lspSyncKind() == lskIncremental

    let ed = newCodeEdit()
    var hookCalls = 0
    let myHook = proc(s: Control) = inc hookCalls
    ed.onChange = myHook

    # Start with a CRLF document containing emojis and accented text
    ed.model.setText("proc hi() =\r\n  echo \"😀 café\"\r\n  let x = 1\r\n")
    lspDidOpen(mainNim, ed.text, ed.model.version)
    check syncBarrier(mainNim, st).doc == ed.text

    # 1. Replace emoji in-place (shared leading UTF-8 bytes + UTF-16 surrogate pair)
    let beforeHook = hookCalls
    let line1 = ed.lineAt(1)
    let emojiByte = line1.find("😀")
    doAssert emojiByte >= 0
    ed.replaceRange((1, emojiByte), (1, emojiByte + "😀".len), "😁")
    check hookCalls > beforeHook
    check ed.onChange == myHook
    lspDidChange(mainNim, ed.text, ed.model.version)
    check syncBarrier(mainNim, st).doc == ed.text

    # 2. Multi-line paste with emoji and CRLF/LF lines
    ed.replaceRange((2, 0), (2, 0), "  let pasted = \"🚀 €\"\r\n  let second = \"👨‍👩‍👧‍👦\"\r\n")
    lspDidChange(mainNim, ed.text, ed.model.version)
    check syncBarrier(mainNim, st).doc == ed.text

    # 3. Insert at end of a CRLF line (must preserve CRLF boundaries)
    let line0Len = ed.lineAt(0).len
    ed.insertAt((0, line0Len), " # ok")
    lspDidChange(mainNim, ed.text, ed.model.version)
    check syncBarrier(mainNim, st).doc == ed.text

    # 4. Undo all three edits one by one
    for _ in 0 ..< 3:
      check ed.undo()
      lspDidChange(mainNim, ed.text, ed.model.version)
      check syncBarrier(mainNim, st).doc == ed.text

    # 5. Redo all three edits one by one
    for _ in 0 ..< 3:
      check ed.redo()
      lspDidChange(mainNim, ed.text, ed.model.version)
      check syncBarrier(mainNim, st).doc == ed.text

    # Verify CodeEdit hook was never overwritten and all edits went incrementally
    check ed.onChange == myHook
    let finalRes = syncBarrier(mainNim, st)
    check finalRes.doc == ed.text
    check finalRes.stats["opens"].getInt == 1
    check finalRes.stats["changes"].getInt == 9
    check finalRes.stats["inc"].getInt == 9
    check finalRes.stats["full"].getInt == 0

    # Calling lspDidSave with arbitrary text while ready must not corrupt baseline
    lspDidSave(mainNim, "different-save-text")
    ed.insertAt((0, 0), "# header\r\n")
    lspDidChange(mainNim, ed.text, ed.model.version)
    check syncBarrier(mainNim, st).doc == ed.text

    # Explicit CRLF document reconstruction through incremental didChange
    let crlfFile = root / "src" / "crlf.nim"
    let crlfSteps = @[
      "proc a() =\r\n  echo \"😀\"\r\n  echo 1\r\n",
      "proc a() =\r\n  echo \"😁\"\r\n  echo 1\r\n",
      "proc a() = # end\r\n  echo \"😁\"\r\n  echo 1\r\n",
      "proc a() = # end\r\n\r\n  echo \"😁\"\r\n  echo 1\r\n",
      "proc a() = # end\n\r\n  echo \"😁\"\r\n  echo 1\r\n",
      "proc a() = # end\r\n\r\n  echo \"😁\"\r\n  echo 1\r\n",
      "proc a() = # end\r\n  echo \"🚀 café\"\r\n"
    ]
    lspDidOpen(crlfFile, crlfSteps[0], 1)
    check syncBarrier(crlfFile, st).doc == crlfSteps[0]
    for idx in 1 ..< crlfSteps.len:
      lspDidChange(crlfFile, crlfSteps[idx], idx + 1)
      let res = syncBarrier(crlfFile, st)
      check res.doc == crlfSteps[idx]
      check "\r\n" in res.doc
    let crlfFinal = syncBarrier(crlfFile, st)
    check crlfFinal.stats["full"].getInt == 0
    check crlfFinal.stats["inc"].getInt == 10 + (crlfSteps.len - 1)

    stopLsp()

  test "incremental sync: edits during startup, explicit resync, and crash reconnect":
    let st = root / "st-reconnect"
    check startLsp(mockCfg("normal", "obj2", st))
    check lspState() == lsStarting
    let pid1 = lspPid()

    # Open and edit while starting: held back and delivered as one full didOpen
    lspDidOpen(mainNim, "start\r\n😀\r\n", 1)
    lspDidChange(mainNim, "start\r\n😀 edited-during-startup\r\n", 2)
    check pumpUntil(() => lspReady())
    let rStart = syncBarrier(mainNim, st)
    check rStart.doc == "start\r\n😀 edited-during-startup\r\n"
    check rStart.stats["opens"].getInt == 1
    check rStart.stats["changes"].getInt == 0

    # Incremental edit after ready
    lspDidChange(mainNim, "start\r\n😁 edited-during-startup\r\n", 3)
    let rInc = syncBarrier(mainNim, st)
    check rInc.doc == "start\r\n😁 edited-during-startup\r\n"
    check rInc.stats["inc"].getInt == 1
    check rInc.stats["full"].getInt == 0

    # Explicit full resync via lspDidOpen
    lspDidOpen(mainNim, "resynced\r\n🚀 line\r\n", 4)
    lspDidChange(mainNim, "resynced\r\n🚀 line!\r\n", 5)
    let rResync = syncBarrier(mainNim, st)
    check rResync.doc == "resynced\r\n🚀 line!\r\n"
    check rResync.stats["opens"].getInt == 2
    check rResync.stats["inc"].getInt == 2

    # Trigger server crash; edit while reconnecting; verify full didOpen on reconnect
    var crashDone = false
    check lspRequestDefinition(mainNim, 97, 0, proc(ls: seq[LspLocation]) = crashDone = true)
    check pumpUntil(() => crashDone, 5.0)
    check lspState() == lsStarting
    check lspPid() != pid1

    lspDidChange(mainNim, "resynced\r\n🚀 edited-during-reconnect\r\n", 6)
    check pumpUntil(() => lspReady())
    let rReconn = syncBarrier(mainNim, st)
    check rReconn.doc == "resynced\r\n🚀 edited-during-reconnect\r\n"
    check rReconn.stats["opens"].getInt == 1           # fresh full didOpen on restarted server
    check rReconn.stats["changes"].getInt == 0

    # Incremental edit after reconnect continues cleanly from the full baseline
    lspDidChange(mainNim, "resynced\r\n🚀 edited-after-reconnect\r\n", 7)
    let rAfter = syncBarrier(mainNim, st)
    check rAfter.doc == "resynced\r\n🚀 edited-after-reconnect\r\n"
    check rAfter.stats["inc"].getInt == 1
    check rAfter.stats["full"].getInt == 0

    stopLsp()

  test "benchmark: full vs incremental didChange on 10k-line document (10 small edits)":
    var lines = newSeqOfCap[string](10_000)
    for i in 0 ..< 10_000:
      if i mod 1000 == 0:
        lines.add "proc fn" & $i & "(x: int): int = x + " & $i & " # 😀 café"
      else:
        lines.add "let value_" & $i & " = " & $i & " + 42  # line " & $i
    let initialDoc = lines.join("\n") & "\n"

    # Build 10 small sequential edits scattered across the 10k-line document
    let editLines = [5, 1000, 2500, 4000, 5000, 6500, 7777, 8500, 9500, 9995]
    var versions = @[initialDoc]
    var curLines = lines
    for step, ln in editLines:
      if step == 1:
        curLines[ln] = curLines[ln].replace("😀", "😁")
      elif step == 4:
        curLines[ln] = curLines[ln] & " + 1"
      elif step == 7:
        curLines[ln] = "let renamed_" & $ln & " = 99"
      else:
        curLines[ln] = curLines[ln] & " # e" & $step
      versions.add curLines.join("\n") & "\n"

    # 1. Direct production payload path (range calculation + JSON + framing)
    var fullFramedBytes, incFramedBytes = 0
    let tFullBuild0 = getMonoTime()
    for i in 1 ..< versions.len:
      let msg = makeNotification("textDocument/didChange",
        makeDidChangeParams(mainNim, i + 1, versions[i - 1], versions[i], lskFull))
      fullFramedBytes += msg.len
    let fullBuildMs = (getMonoTime() - tFullBuild0).inMicroseconds.float / 1000.0

    let tIncBuild0 = getMonoTime()
    for i in 1 ..< versions.len:
      let msg = makeNotification("textDocument/didChange",
        makeDidChangeParams(mainNim, i + 1, versions[i - 1], versions[i], lskIncremental))
      incFramedBytes += msg.len
    let incBuildMs = (getMonoTime() - tIncBuild0).inMicroseconds.float / 1000.0

    # 2. End-to-end client -> mock server path (Full vs Incremental)
    let stFull = root / "st-bench-full"
    check startLsp(mockCfg("normal", "num1", stFull, quiet = true))
    check pumpUntil(() => lspReady())
    lspDidOpen(mainNim, versions[0], 1)
    discard syncBarrier(mainNim, stFull)
    let tFullE2e0 = getMonoTime()
    for i in 1 ..< versions.len:
      lspDidChange(mainNim, versions[i], i + 1)
    let fullRes = syncBarrier(mainNim, stFull)
    let fullE2eMs = (getMonoTime() - tFullE2e0).inMicroseconds.float / 1000.0
    stopLsp()

    let stInc = root / "st-bench-inc"
    check startLsp(mockCfg("normal", "num2", stInc, quiet = true))
    check pumpUntil(() => lspReady())
    lspDidOpen(mainNim, versions[0], 1)
    discard syncBarrier(mainNim, stInc)
    let tIncE2e0 = getMonoTime()
    for i in 1 ..< versions.len:
      lspDidChange(mainNim, versions[i], i + 1)
    let incRes = syncBarrier(mainNim, stInc)
    let incE2eMs = (getMonoTime() - tIncE2e0).inMicroseconds.float / 1000.0
    stopLsp()

    check fullRes.doc == versions[^1]
    check incRes.doc == versions[^1]
    check fullRes.stats["full"].getInt == 10
    check fullRes.stats["inc"].getInt == 0
    check incRes.stats["inc"].getInt == 10
    check incRes.stats["full"].getInt == 0

    let fullWire = fullRes.stats["changeWireBytes"].getInt
    let incWire = incRes.stats["changeWireBytes"].getInt
    check fullWire == fullFramedBytes
    check incWire == incFramedBytes
    check incWire * 50 < fullWire

    echo "  [BENCH 10k-line x 10 edits] doc=", initialDoc.len, "B",
         " | full=", fullWire, "B (build ", formatFloat(fullBuildMs, ffDecimal, 2),
         "ms, e2e ", formatFloat(fullE2eMs, ffDecimal, 2), "ms)",
         " | inc=", incWire, "B (build ", formatFloat(incBuildMs, ffDecimal, 2),
         "ms, e2e ", formatFloat(incE2eMs, ffDecimal, 2), "ms)",
         " | reduction=", formatFloat(100.0 * (1.0 - incWire.float / fullWire.float), ffDecimal, 2), "%"

stopLsp()
shutdownProctree()
removeDir root
