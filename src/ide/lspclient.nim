## A client for `nimlangserver`: starts the server as a child process, keeps
## the documents the IDE has open in sync with it, and delivers diagnostics,
## completions, definitions, hovers and signature help on the UI thread.
##
## * All the exported procs must be called from the UI thread. Two background
##   threads per server do the I/O: a writer that takes framed messages from a
##   channel and writes them to the server's stdin, and a reader that splits
##   its stdout into messages (`FrameReader`) and hands each to the UI thread
##   with nimvcl's `runOnUi`. Every message carries the generation of the
##   server it came from; a message of an older server (after a stop or a
##   restart) is dropped, as in `builder`.
## * Handshake: `initialize`, then `initialized`. The server is only *ready*
##   once it asked for `workspace/configuration` (and got our project mapping)
##   or, when it never asks, `configGraceMs` after the `initialize` answer.
##   `nimlangserver` picks its project file from that configuration, so a
##   `didOpen` sent earlier would be checked against the wrong project:
##   documents opened while starting are held back and sent once ready.
## * `lspTick` (call it from the IDE's idle hook) runs the timers: the
##   handshake fallback, the `initialize` timeout and the request timeouts.
## * A server that ends on its own is restarted, at most `MaxCrashes` times a
##   minute; after that the state stays `lsFailed` until `startLsp` again.
##
## Without `nimlangserver` installed `startLsp` returns false and the state
## stays `lsOff`: the IDE simply works without it.

import std/[os, json, tables, monotimes, times, atomics, strutils, unicode]
import nimvcl
import ./[proctree, lspproto, lspsync, toolchain]
export findNimLangServer, LspSyncKind, LspSyncCaps

type
  LspState* = enum lsOff, lsStarting, lsReady, lsFailed

  LspConfig* = object
    exe*: string            ## the server; "" = `findNimLangServer()`
    args*: seq[string]      ## "" = `--clientProcessId=<our pid>` (tests pass their own)
    rootDir*: string        ## the project directory (workspace root)
    mainFile*: string       ## the project's main `.nim` (absolute or relative to `rootDir`)
    timeoutMs*: int = 15000 ## nimsuggest timeout sent to the server; also our request timeout
    configGraceMs*: int = 2000
      ## ready this long after `initialize` when the server never asks for its configuration
    stderrLog*: string      ## file for the server's stderr; "" = discarded
    onReset*: proc()        ## called when the server crashes or fails and its state is cleared

  DiagProc* = proc(file: string, diags: seq[LspDiag])
  StatusProc* = proc(msg: string)
  CompletionProc* = proc(items: seq[LspCompletion])
  DefinitionProc* = proc(locs: seq[LspLocation])
  HoverProc* = proc(text: string)
  SignatureProc* = proc(sigs: seq[string])
  ReferencesProc* = proc(locs: seq[LspLocation])
  RenameProc* = proc(edit: LspWorkspaceEdit)

const
  MaxCrashes* = 3          ## unexpected ends within `CrashWindowSec` before giving up
  CrashWindowSec = 60
  StopGraceMs = 150         ## how long `stopLsp` lets the server end by itself

# ----------------------------------------------------------------- threads

type
  ReaderArgs = object
    gen: int
    child: ptr PipedChild

  InMsg = object
    gen: int
    body: string
    eof: bool              ## the server's stdout reached its end

var
  outbox: Channel[string]  # framed messages for the writer; "" ends it
  gChild: PipedChild       # touched by the threads only through the pointer they get
  readerThread: Thread[ReaderArgs]
  writerThread: Thread[ptr PipedChild]
  readerDone: Atomic[bool]

proc deliver(m: InMsg) {.gcsafe.}

proc readerLoop(a: ReaderArgs) {.thread.} =
  var fr: FrameReader
  var buf = newString(65536)
  var msg: string
  while true:
    let n = a.child[].readSome(buf)
    if n <= 0: break
    fr.feed buf[0 ..< n]
    while fr.nextMessage(msg):
      runOnUi(InMsg(gen: a.gen, body: msg), deliver)
  readerDone.store true
  runOnUi(InMsg(gen: a.gen, eof: true), deliver)

proc writerLoop(c: ptr PipedChild) {.thread.} =
  var ok = true
  while true:
    var m: string
    {.cast(gcsafe).}:
      m = outbox.recv()
    if m.len == 0: break
    if ok: ok = c[].writeAll(m)        # a broken pipe: keep draining until told to end
  c[].closeStdin()                     # the server sees the end of its input

# ---------------------------------------------------------------- UI state

type
  ReqKind = enum rkInitialize, rkShutdown, rkCompletion, rkDefinition, rkHover, rkSignature,
                 rkReferences, rkRename

  Pending = object
    kind: ReqKind
    at: MonoTime
    onCompletion: CompletionProc
    onDefinition: DefinitionProc
    onHover: HoverProc
    onSignature: SignatureProc
    onReferences: ReferencesProc
    onRename: RenameProc

  Doc = object
    text: string
    version: int
    synced: bool             ## true once the live server received `text` via didOpen/didChange

const
  RequestKinds = {rkCompletion, rkDefinition, rkHover, rkSignature, rkReferences, rkRename}
    ## the requests that time out and drain with an empty result

var
  running = false          # threads and child exist
  curGen = 0               # generation of the live server; older messages are dropped
  gState = lsOff
  gCfg: LspConfig
  gExe: string
  gRoot: string
  nextId = 0
  pending: Table[int, Pending]
  compId = -1              # the completion request in flight (-1 none)
  defId = -1
  hoverId = -1
  sigId = -1
  refsId = -1
  renameId = -1
  docs: OrderedTable[string, Doc]  # open documents: held back while starting, sent once ready
  gSyncCaps = defaultSyncCaps()    # negotiated textDocumentSync capabilities of the live server
  startedAt, initAt: MonoTime
  gotInit = false
  crashTimes: seq[MonoTime]
  progressTitles: Table[string, string]
  gOnDiag: DiagProc
  gOnStatus, gOnProblem: StatusProc
  gLastRenameError: string

proc lspState*(): LspState = gState
proc lspReady*(): bool = gState == lsReady
proc lspSyncKind*(): LspSyncKind = gSyncCaps.change
proc lspSyncCaps*(): LspSyncCaps = gSyncCaps
proc lspLastRenameError*(): string = gLastRenameError
proc lspPid*(): int =
  ## The pid of the running server (0 when none); for diagnostics and tests.
  if running: gChild.pid else: 0

proc setLspCallbacks*(onDiag: DiagProc, onStatus: StatusProc = nil, onProblem: StatusProc = nil) =
  ## `onDiag(file, diags)` gets every `publishDiagnostics` (an empty list
  ## clears the file); `onStatus` gets short progress and server messages,
  ## `onProblem` those that mean there is no server any more (after `onStatus`).
  gOnDiag = onDiag
  gOnStatus = onStatus
  gOnProblem = onProblem

proc status(msg: string) =
  if gOnStatus != nil and msg.len > 0: gOnStatus(msg)

proc problem(msg: string) =
  status(msg)
  if gOnProblem != nil and msg.len > 0: gOnProblem(msg)

proc send(s: string) =
  if running: outbox.send s

proc newId(): int =
  inc nextId
  nextId

proc docUri(file: string): JsonNode = %*{"uri": pathToUri(file)}

proc openParams(file: string, d: Doc): JsonNode =
  %*{"textDocument": {"uri": pathToUri(file), "languageId": "nim",
                      "version": d.version, "text": d.text}}

proc posParams(file: string, line0, utf16Col: int): JsonNode =
  %*{"textDocument": docUri(file), "position": {"line": line0, "character": utf16Col}}

proc projectFile(): string =
  ## `nimlangserver` joins the mapping's `projectFile` to the workspace root,
  ## so a main file inside the project goes relative.
  result = gCfg.mainFile
  if result.isAbsolute and gRoot.len > 0:
    let rel = relativePath(result, gRoot, '/')
    if not rel.startsWith(".."): result = rel

proc configJson(): JsonNode =
  %*{"projectMapping": [{"projectFile": projectFile(), "fileRegex": ".*\\.nim$"}],
     "maxNimsuggestProcesses": 1, "autoCheckFile": true, "checkOnSave": true,
     "timeout": gCfg.timeoutMs}

proc initializeParams(): JsonNode =
  let caps = %*{
    "workspace": {"configuration": true},
    "textDocument": {
      "synchronization": {"dynamicRegistration": false, "didSave": true,
                          "willSave": false, "willSaveWaitUntil": false},
      "completion": {"dynamicRegistration": false,
                     "completionItem": {"snippetSupport": false}},
      "definition": {"dynamicRegistration": false, "linkSupport": true},
      "hover": {"dynamicRegistration": false, "contentFormat": ["markdown", "plaintext"]},
      "signatureHelp": {"dynamicRegistration": false,
                        "signatureInformation": {"documentationFormat": ["plaintext"]}},
      "references": {"dynamicRegistration": false},
      "rename": {"dynamicRegistration": false, "prepareSupport": false},
      "publishDiagnostics": {"relatedInformation": false}},
    "window": {"workDoneProgress": true, "showMessage": {}}}
  %*{"processId": getCurrentProcessId(), "clientInfo": {"name": "NimRAD"},
     "rootUri": pathToUri(gRoot), "rootPath": gRoot,
     "workspaceFolders": [{"uri": pathToUri(gRoot), "name": lastPathPart(gRoot)}],
     "capabilities": caps, "trace": "off"}

# ------------------------------------------------------------- life cycle

proc invokeEmpty(p: Pending, reason = "") =
  case p.kind
  of rkCompletion:
    if p.onCompletion != nil: p.onCompletion(@[])
  of rkDefinition:
    if p.onDefinition != nil: p.onDefinition(@[])
  of rkHover:
    if p.onHover != nil: p.onHover("")
  of rkSignature:
    if p.onSignature != nil: p.onSignature(@[])
  of rkReferences:
    if p.onReferences != nil: p.onReferences(@[])
  of rkRename:
    gLastRenameError = reason
    if p.onRename != nil: p.onRename(LspWorkspaceEdit())
  else: discard

proc teardown(graceful: bool, collectPending = false): seq[Pending] =
  ## Ends the server and its threads. `graceful` asks it to shut down first
  ## and gives it `StopGraceMs` to do so. Blocks only briefly: the tree is
  ## killed (SIGKILL after proctree's grace) whatever the server does.
  if not running: return
  inc curGen                           # whatever the old server still says is dropped
  if graceful:
    outbox.send makeRequest(newId(), "shutdown", nil)
    outbox.send makeNotification("exit", nil)
  outbox.send ""                       # the writer closes stdin and ends
  if graceful:
    let t0 = getMonoTime()
    while not readerDone.load and getMonoTime() - t0 < initDuration(milliseconds = StopGraceMs):
      sleep 5
  killTree(gChild)                     # also helpers (nimsuggest) left behind
  joinThread writerThread
  joinThread readerThread
  discard waitChild(gChild)
  outbox.close()
  running = false
  if collectPending:
    for _, p in pending:
      if p.kind in RequestKinds:
        result.add p
  pending.clear()
  progressTitles.clear()
  compId = -1
  defId = -1
  hoverId = -1
  sigId = -1
  refsId = -1
  renameId = -1
  gotInit = false
  gSyncCaps = defaultSyncCaps()
  for d in docs.mvalues: d.synced = false

proc launch(): bool =
  ## Starts the server of `gCfg`/`gExe`; the open documents stay and are sent
  ## once it is ready.
  let args = if gCfg.args.len > 0: gCfg.args
             else: @["--clientProcessId=" & $getCurrentProcessId()]
  try:
    gChild = startChildPiped(gExe, args, gRoot, gCfg.stderrLog)
  except CatchableError as e:
    gState = lsFailed
    problem("cannot start nimlangserver: " & e.msg)
    return false
  inc curGen
  outbox.open()
  readerDone.store false
  try:
    createThread(writerThread, writerLoop, addr gChild)
    try:
      createThread(readerThread, readerLoop, ReaderArgs(gen: curGen, child: addr gChild))
    except CatchableError:
      outbox.send ""
      joinThread writerThread
      raise
  except CatchableError as e:
    killTree(gChild)
    discard waitChild(gChild)
    outbox.close()
    gState = lsFailed
    problem("cannot start nimlangserver: " & e.msg)
    return false
  running = true
  gState = lsStarting
  gotInit = false
  gSyncCaps = defaultSyncCaps()
  for d in docs.mvalues: d.synced = false
  startedAt = getMonoTime()
  let id = newId()
  pending[id] = Pending(kind: rkInitialize, at: startedAt)
  send makeRequest(id, "initialize", initializeParams())
  true

proc fail(msg: string) =
  let drained = teardown(graceful = false, collectPending = true)
  gState = lsFailed
  if gCfg.onReset != nil: gCfg.onReset()
  let reason = if msg.len > 0: msg else: "language server failed"
  for p in drained: invokeEmpty(p, reason)
  problem(msg)

proc becomeReady() =
  if gState != lsStarting: return
  gState = lsReady
  for file, d in docs.mpairs:
    if gSyncCaps.openClose:
      send makeNotification("textDocument/didOpen", openParams(file, d))
      d.synced = true
    else:
      d.synced = false
  status("nimlangserver ready")

proc stopLsp*() =
  ## Shuts the server down (politely, then by force), joins its threads and
  ## forgets the open documents and requests in flight. The state is `lsOff`.
  discard teardown(graceful = gState in {lsStarting, lsReady})
  docs.clear()
  gLastRenameError = ""
  gSyncCaps = defaultSyncCaps()
  gState = lsOff

proc startLsp*(cfg: LspConfig): bool =
  ## Stops any running server, then starts the one of `cfg`. False when there
  ## is no server to run (state `lsOff`) or it cannot be started (`lsFailed`).
  ## Open documents with `lspDidOpen` afterwards (they wait for the handshake).
  stopLsp()
  crashTimes.setLen 0
  gCfg = cfg
  if gCfg.timeoutMs <= 0: gCfg.timeoutMs = 15000
  if gCfg.configGraceMs <= 0: gCfg.configGraceMs = 2000
  gExe = findNimLangServer(cfg.exe, fallback = false)
  if gExe.len == 0:
    gState = lsOff
    return false
  gRoot = if cfg.rootDir.len > 0: absolutePath(cfg.rootDir) else: getCurrentDir()
  launch()

proc serverEnded() =
  ## The server's output ended without `stopLsp`: restart it, unless it keeps
  ## doing that.
  let wasActive = gState in {lsStarting, lsReady}
  let drained = teardown(graceful = false, collectPending = wasActive)
  if not wasActive: return
  let now = getMonoTime()
  var recent: seq[MonoTime]
  for t in crashTimes:
    if now - t < initDuration(seconds = CrashWindowSec): recent.add t
  recent.add now
  crashTimes = recent
  if crashTimes.len >= MaxCrashes:
    gState = lsFailed
    if gCfg.onReset != nil: gCfg.onReset()
    for p in drained: invokeEmpty(p, "language server stopped unexpectedly")
    problem("nimlangserver stopped unexpectedly " & $crashTimes.len & " times; giving up")
  else:
    gState = lsStarting
    let gen = curGen
    if gCfg.onReset != nil: gCfg.onReset()
    for p in drained: invokeEmpty(p, "language server stopped unexpectedly")
    status("nimlangserver stopped unexpectedly; restarting")
    if gState == lsStarting and curGen == gen:     # a callback may have started one itself
      discard launch()

# ---------------------------------------------------------------- messages

proc handleResponse(id: int, n: JsonNode) =
  var p: Pending
  if not pending.pop(id, p): return      # superseded, timed out or unknown
  let res = n{"result"}
  case p.kind
  of rkInitialize:
    if n.hasKey("error"):
      fail("nimlangserver: initialize failed: " & n{"error", "message"}.getStr)
      return
    gSyncCaps = parseSyncCaps(res)
    send makeNotification("initialized", newJObject())
    gotInit = true
    initAt = getMonoTime()
  of rkShutdown: discard
  of rkCompletion:
    if id == compId: compId = -1
    if p.onCompletion != nil: p.onCompletion(parseCompletions(res))
  of rkDefinition:
    if id == defId: defId = -1
    if p.onDefinition != nil: p.onDefinition(parseLocations(res))
  of rkHover:
    if id == hoverId: hoverId = -1
    if p.onHover != nil: p.onHover(parseHover(res))
  of rkSignature:
    if id == sigId: sigId = -1
    if p.onSignature != nil: p.onSignature(parseSignatureHelp(res))
  of rkReferences:
    if id == refsId: refsId = -1
    if p.onReferences != nil:
      p.onReferences(if n.hasKey("error"): @[] else: parseLocations(res))
  of rkRename:
    if id == renameId: renameId = -1
    if n.hasKey("error"):
      let msg = n{"error", "message"}.getStr.strip
      gLastRenameError = if msg.len > 0: msg else: "server rejected rename"
      if p.onRename != nil: p.onRename(LspWorkspaceEdit())
    else:
      gLastRenameError = ""
      if p.onRename != nil: p.onRename(parseWorkspaceEdit(res))

proc handleServerRequest(id: JsonNode, meth: string, params: JsonNode) =
  if meth == "workspace/configuration":
    let items = params{"items"}
    let count = if items != nil and items.kind == JArray: items.len else: 1
    var arr = newJArray()
    for _ in 0 ..< count: arr.add configJson()
    send makeResponse(id, arr)
    if gotInit: becomeReady()   # before the initialize reply the caps are unknown
  else:
    # window/workDoneProgress/create, client/registerCapability, ...
    send makeResponse(id, newJNull())

proc progressText(params: JsonNode): string =
  let token = $params{"token"}
  let v = params{"value"}
  if v == nil or v.kind != JObject: return
  let kind = v{"kind"}.getStr
  if kind == "begin": progressTitles[token] = v{"title"}.getStr
  let title = progressTitles.getOrDefault(token)
  let msg = v{"message"}.getStr
  if kind == "end": progressTitles.del token
  result = if title.len > 0 and msg.len > 0: title & ": " & msg
           elif msg.len > 0: msg
           else: title

proc handleNotification(meth: string, params: JsonNode) =
  case meth
  of "textDocument/publishDiagnostics":
    var file: string
    let ds = parseDiagnostics(params, file)
    if gOnDiag != nil and file.len > 0: gOnDiag(file, ds)
  of "$/progress":
    if params != nil and params.kind == JObject: status(progressText(params))
  of "window/showMessage":
    status(params{"message"}.getStr)
  else: discard

proc handleMessage(body: string) =
  var n: JsonNode
  try: n = parseJson(body)
  except CatchableError: return
  if n.kind != JObject: return
  let meth = n{"method"}
  let id = n{"id"}
  if meth != nil and meth.kind == JString:
    if id != nil and id.kind in {JInt, JString}:
      handleServerRequest(id, meth.getStr, n{"params"})
    else:
      handleNotification(meth.getStr, n{"params"})
  elif id != nil and id.kind == JInt:
    handleResponse(id.getInt, n)

proc deliver(m: InMsg) =
  {.cast(gcsafe).}:
    if m.gen != curGen or not running: return
    if m.eof: serverEnded()
    else: handleMessage(m.body)

proc lspTick*() =
  ## The timers; call it regularly (the IDE's idle hook). Finishes the
  ## handshake of a server that never asks for its configuration, gives up on
  ## one that does not answer `initialize`, and ends requests that took longer
  ## than `timeoutMs` (their callback gets an empty result).
  if not running: return
  let now = getMonoTime()
  if gState == lsStarting:
    if gotInit:
      if now - initAt >= initDuration(milliseconds = gCfg.configGraceMs): becomeReady()
    elif now - startedAt >= initDuration(milliseconds = gCfg.timeoutMs):
      fail("nimlangserver did not answer in " & $gCfg.timeoutMs & " ms")
      return
  var expired: seq[int]
  for id, p in pending:
    if p.kind in RequestKinds and
       now - p.at >= initDuration(milliseconds = gCfg.timeoutMs):
      expired.add id
  for id in expired:
    var p: Pending
    if not pending.pop(id, p): continue
    send makeCancel(id)
    if id == compId: compId = -1
    if id == defId: defId = -1
    if id == hoverId: hoverId = -1
    if id == sigId: sigId = -1
    if id == refsId: refsId = -1
    if id == renameId: renameId = -1
    invokeEmpty(p, "language server timed out")

# ------------------------------------------------------------ document sync

proc lspDidOpen*(file, text: string, version: int) =
  ## The editor opened `file`. Sent now when the server is ready, else held
  ## back until it is. Ignored while no server runs.
  if gState notin {lsStarting, lsReady}: return
  var d = Doc(text: text, version: version, synced: false)
  if gState == lsReady and gSyncCaps.openClose:
    send makeNotification("textDocument/didOpen", openParams(file, d))
    d.synced = true
  docs[file] = d

proc lspDidChange*(file, text: string, version: int) =
  ## Sends the document change for `file` using the server's negotiated sync
  ## capability (incremental, full, or none). Startup, resync, and reconnect
  ## still send full documents.
  if gState notin {lsStarting, lsReady}: return
  if gState != lsReady:
    docs[file] = Doc(text: text, version: version, synced: false)
    return
  if not gSyncCaps.openClose:
    docs[file] = Doc(text: text, version: version, synced: false)
    return
  if file notin docs:
    var d = Doc(text: text, version: version, synced: false)
    send makeNotification("textDocument/didOpen", openParams(file, d))
    d.synced = true
    docs[file] = d
    return
  let p = addr docs[file]
  case gSyncCaps.change
  of lskNone:
    p[].text = text
    p[].version = version
  of lskFull:
    p[].text = text
    p[].version = version
    p[].synced = true
    send makeNotification("textDocument/didChange", makeFullChangeParams(file, version, text))
  of lskIncremental:
    let params =
      if p[].synced and validateUtf8(p[].text) == -1 and validateUtf8(text) == -1:
        makeDidChangeParams(file, version, p[].text, text, lskIncremental)
      else:
        makeFullChangeParams(file, version, text)
    p[].text = text
    p[].version = version
    p[].synced = true
    send makeNotification("textDocument/didChange", params)

proc lspDidSave*(file, text: string) =
  ## `file` was saved with `text` (the server checks it again).
  if gState notin {lsStarting, lsReady}: return
  if gState == lsStarting and file in docs: docs[file].text = text
  if gState == lsReady and gSyncCaps.save and file in docs and docs[file].synced:
    let params =
      if gSyncCaps.saveIncludeText:
        %*{"textDocument": docUri(file), "text": text}
      else:
        %*{"textDocument": docUri(file)}
    send makeNotification("textDocument/didSave", params)

proc lspDidClose*(file: string) =
  ## The editor closed `file`.
  if file notin docs: return
  docs.del file
  if gState == lsReady and gSyncCaps.openClose:
    send makeNotification("textDocument/didClose", %*{"textDocument": docUri(file)})

# ---------------------------------------------------------------- requests

proc sendSlotRequest(slot: var int, meth: string, params: JsonNode,
                     entry: Pending): bool =
  if gState != lsReady: return false
  if slot >= 0 and pending.hasKey(slot):
    pending.del slot
    send makeCancel(slot)
  let id = newId()
  var p = entry
  p.at = getMonoTime()
  pending[id] = p
  slot = id
  send makeRequest(id, meth, params)
  true

proc sendPosRequest(slot: var int, meth, file: string, line0, utf16Col: int,
                    entry: Pending): bool =
  sendSlotRequest(slot, meth, posParams(file, line0, utf16Col), entry)

proc lspRequestCompletion*(file: string, line0, utf16Col: int,
                           cb: CompletionProc): bool {.discardable.} =
  ## Asks for completions at a 0-based line and UTF-16 column. `cb` runs on
  ## the UI thread with the items; it is never called when a newer completion
  ## request replaces this one (that one is cancelled). False (and nothing
  ## sent) while the server is not ready.
  sendPosRequest(compId, "textDocument/completion", file, line0, utf16Col,
                 Pending(kind: rkCompletion, onCompletion: cb))

proc lspRequestDefinition*(file: string, line0, utf16Col: int,
                           cb: DefinitionProc): bool {.discardable.} =
  ## Asks where the symbol at a 0-based line and UTF-16 column is defined;
  ## like `lspRequestCompletion`, a newer request replaces this one.
  sendPosRequest(defId, "textDocument/definition", file, line0, utf16Col,
                 Pending(kind: rkDefinition, onDefinition: cb))

proc lspRequestHover*(file: string, line0, utf16Col: int,
                      cb: HoverProc): bool {.discardable.} =
  ## Asks for the hover text (type, signature, docs) of the symbol at a 0-based
  ## line and UTF-16 column. `cb` gets it as plain text ("" when there is
  ## none or the request timed out); a newer hover request replaces this one.
  sendPosRequest(hoverId, "textDocument/hover", file, line0, utf16Col,
                 Pending(kind: rkHover, onHover: cb))

proc lspRequestSignatureHelp*(file: string, line0, utf16Col: int,
                              cb: SignatureProc): bool {.discardable.} =
  ## Asks for the signatures of the call at a 0-based line and UTF-16 column.
  ## `cb` gets their labels (empty when there are none or on a timeout); a
  ## newer request replaces this one.
  sendPosRequest(sigId, "textDocument/signatureHelp", file, line0, utf16Col,
                 Pending(kind: rkSignature, onSignature: cb))

proc lspRequestReferences*(file: string, line0, utf16Col: int,
                           includeDeclaration: bool,
                           cb: ReferencesProc): bool {.discardable.} =
  ## Asks for every reference to the symbol at a 0-based line and UTF-16
  ## column. `cb` gets the locations (empty when there are none, on an error
  ## or on a timeout); a newer references request replaces this one.
  var params = posParams(file, line0, utf16Col)
  params["context"] = %*{"includeDeclaration": includeDeclaration}
  sendSlotRequest(refsId, "textDocument/references", params,
                  Pending(kind: rkReferences, onReferences: cb))

proc lspRequestRename*(file: string, line0, utf16Col: int, newName: string,
                       cb: RenameProc): bool {.discardable.} =
  ## Asks for the edits that rename the symbol at a 0-based line and UTF-16
  ## column to `newName`. `cb` gets them (no files on an error, `null` or a
  ## timeout); a newer rename request replaces this one. Nothing is applied.
  gLastRenameError = ""
  var params = posParams(file, line0, utf16Col)
  params["newName"] = %newName
  sendSlotRequest(renameId, "textDocument/rename", params,
                  Pending(kind: rkRename, onRename: cb))
