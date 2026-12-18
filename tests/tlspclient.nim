import std/[unittest, os, osproc, strutils, times, sugar, sequtils]
when defined(posix): import std/posix
import nimvcl
import ide/[lspclient, lspproto, proctree]

let root = getTempDir() / ("nimrad-lsp-" & $getCurrentProcessId())
removeDir root
createDir root / "src"
let mainNim = root / "src" / "app.nim"
writeFile(mainNim, "echo 1\n")

# A tiny language server speaking JSON-RPC over stdio. Modes:
#   normal    asks for workspace/configuration after `initialized`
#   noconfig  never asks (the client must fall back to its grace timer)
#   crash     exits as soon as it gets `initialize`
const mockSrc = """
import std/[json, os, strutils]
import ide/lspproto

var mode = "normal"
var project = ""
for a in commandLineParams():
  if a.startsWith("--mode="): mode = a[7 .. ^1]
  elif a.startsWith("--project="): project = a[10 .. ^1]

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
  notify("textDocument/publishDiagnostics", %*{"uri": uri, "diagnostics": [
    {"range": {"start": {"line": 1, "character": 2}, "end": {"line": 1, "character": 5}},
     "severity": 1, "source": "nim", "message": msg}]})

var configured = false
while true:
  let n = parseJson(readMsg())
  let meth = n{"method"}.getStr
  let id = n{"id"}
  let p = n{"params"}
  case meth
  of "initialize":
    if mode == "crash": quit 3
    reply(id, %*{"capabilities": {"textDocumentSync": 1, "completionProvider": {},
                                  "definitionProvider": true, "hoverProvider": true,
                                  "signatureHelpProvider": {}}})
  of "initialized":
    send %*{"jsonrpc": "2.0", "id": 900, "method": "window/workDoneProgress/create",
            "params": {"token": "tok"}}
    notify("$/progress", %*{"token": "tok", "value": {"kind": "begin", "title": "Indexing"}})
    if mode != "noconfig":
      send %*{"jsonrpc": "2.0", "id": "cfg-1", "method": "workspace/configuration",
              "params": {"items": [{"section": "nim"}]}}
  of "":
    if id != nil and id.kind == JString and id.getStr == "cfg-1":
      let r = n{"result"}
      let ok = r != nil and r.kind == JArray and r.len == 1 and
               r[0]{"projectMapping"}[0]{"projectFile"}.getStr == project and
               r[0]{"projectMapping"}[0]{"fileRegex"}.getStr == ".*\\.nim$" and
               r[0]{"maxNimsuggestProcesses"}.getInt == 1 and
               r[0]{"timeout"}.getInt == 4321
      configured = ok
      notify("window/showMessage", %*{"type": 3,
             "message": (if ok: "config ok" else: "config BAD " & $r)})
  of "textDocument/didOpen":
    let td = p["textDocument"]
    let early = mode == "normal" and not configured
    publish(td["uri"].getStr, "open v" & $td["version"].getInt &
            (if early: " EARLY" else: "") & " " & td["text"].getStr)
  of "textDocument/didChange":
    let td = p["textDocument"]
    publish(td["uri"].getStr, "change v" & $td["version"].getInt & " " &
            p["contentChanges"][0]["text"].getStr)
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
  writeFile(src, mockSrc)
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

proc pumpUntil(cond: proc(): bool, seconds = 10.0): bool =
  let t0 = epochTime()
  while not cond():
    if epochTime() - t0 > seconds: return false
    Application.processMessages(20)
    lspTick()
  true

proc mockCfg(mode: string): LspConfig =
  LspConfig(exe: mockExe, args: @["--mode=" & mode, "--project=src/app.nim"],
            rootDir: root, mainFile: mainNim, timeoutMs: 4321,
            stderrLog: root / ("stderr-" & mode & ".log"))

proc hasDiag(sub: string): bool =
  for (_, ds) in diags:
    for d in ds:
      if sub in d.message: return true

proc processGone(pid: int): bool =
  when defined(posix): kill(Pid(pid), 0) != 0
  else: true

Application.init()
setLspCallbacks(onDiag, onStatus)

suite "lspclient":
  setup:
    diags = @[]
    statuses = @[]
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
    check epochTime() - t0 < 2.0
    check lspState() == lsOff
    check lspPid() == 0
    check processGone(pid)

  test "server that never asks for its configuration":
    var cfg = mockCfg("noconfig")
    cfg.configGraceMs = 300
    check startLsp(cfg)
    lspDidOpen(mainNim, "late", 1)
    check pumpUntil(() => lspReady(), 5.0)
    check pumpUntil(() => hasDiag("open v1 late"))
    stopLsp()
    check lspState() == lsOff

  test "a hover that is not answered times out with an empty text":
    var cfg = mockCfg("normal")
    cfg.timeoutMs = 300
    check startLsp(cfg)
    check pumpUntil(() => lspReady())
    var got: seq[string]
    check lspRequestHover(mainNim, 98, 0, proc(t: string) = got.add t)
    check pumpUntil(() => got.len >= 1, 5.0)
    check got == @[""]
    stopLsp()

  test "references and rename that are not answered time out with empty results":
    var cfg = mockCfg("normal")
    cfg.timeoutMs = 300
    check startLsp(cfg)
    check pumpUntil(() => lspReady())
    var gotRefs, gotRename = false
    var refLocs = @[LspLocation(file: "stale")]
    var edit = LspWorkspaceEdit(files: @[LspFileEdits(file: "stale")])
    check lspRequestReferences(mainNim, 98, 0, true, proc(ls: seq[LspLocation]) =
      gotRefs = true; refLocs = ls)
    var renameErr = ""
    check lspRequestRename(mainNim, 98, 0, "x", proc(e: LspWorkspaceEdit) =
      gotRename = true; edit = e; renameErr = lspLastRenameError())
    check pumpUntil(() => gotRefs and gotRename, 5.0)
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
    check startLsp(cfg)
    check pumpUntil(() => lspReady())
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
    check pumpUntil(() => lspReady(), 5.0)
    stopLsp()
    check lspState() == lsOff

  test "a server that keeps crashing ends in lsFailed":
    check startLsp(mockCfg("crash"))
    check pumpUntil(() => lspState() == lsFailed)
    check statuses.count("nimlangserver stopped unexpectedly; restarting") == MaxCrashes - 1
    check statuses[^1].contains("giving up")
    check lspPid() == 0
    check not lspRequestDefinition(mainNim, 0, 0, proc(ls: seq[LspLocation]) = discard)
    stopLsp()
    check lspState() == lsOff

stopLsp()
shutdownProctree()
removeDir root
