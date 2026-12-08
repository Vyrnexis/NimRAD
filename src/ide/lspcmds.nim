## The language server in the IDE: starts `nimlangserver` (`lspclient`) with
## the project, keeps the open editors in sync with it, and shows its live
## diagnostics in Messages (`[live]` rows) and in the editors' gutters.
##
## * Life cycle: `startProjectLsp` when a project is opened or created,
##   `stopProjectLsp` when it is closed and when the IDE quits. Without
##   `nimlangserver`, with `Settings.lspEnabled` off, or in a headless test run
##   (`defaultLspAutoStart`) nothing is started and every proc here is a no-op.
## * Document sync: `lspOpenEditor` / `lspCloseEditor` from the editor tabs;
##   `lspFlushChanges` (the idle hook) sends the text of an editor once it has
##   not changed for `LspChangeDelay` seconds; `lspSyncEditorNow` sends it at
##   once (before a completion or definition request); `lspNotifySaved` after
##   a save, so the server checks the unit (and its `loadForm`) again.
## * Diagnostics: kept as the server sent them (`IdeForm.lsp.diags`) and as
##   shown (`lsp.live`, filtered and converted to 1-based UTF-8 columns). The
##   gutter marks them with `MarkerKind.mkUser0`; the build's `mkError` marks
##   are never touched. `lspShowLineDiag` says the one under the caret.
##
## Go to Definition is `codecmds.gotoDefinition` (it opens units).

import std/[os, tables, sets, times, strutils, algorithm]
import nimvcl
import ./[lspclient, lspproto, messages, messagespanel, project, uniteditor, ideform]
export lspclient

const
  LspChangeDelay* = 0.3     ## seconds without edits before the text goes to the server
  MaxDiagFileSize = 4 * 1024 * 1024

proc defaultLspAutoStart*(): bool =
  ## Whether a new IDE starts the language server with its projects: not in
  ## the headless test runs (SDL's `offscreen` driver), unless
  ## `NIMRAD_TEST_LSP=1` asks for it.
  not (getEnv("SDL_VIDEO_DRIVER") == "offscreen" and getEnv("NIMRAD_TEST_LSP") != "1")

proc lspFileOf*(ed: UnitEditor): string =
  ## The normalized `.nim` of an editor ("" when unknown).
  if ed == nil or ed.project == nil: return ""
  let i = ed.project.findUnit(ed.unitName)
  if i >= 0: normalizedPath(absolutePath(ed.project.nimPathOf(ed.project.units[i]))) else: ""

proc docIndex(ide: IdeForm, ed: UnitEditor): int =
  for i, d in ide.lsp.docs:
    if d.ed == ed: return i
  -1

proc editorOfFile(ide: IdeForm, file: string): UnitEditor =
  for d in ide.lsp.docs:
    if d.file == file: return d.ed
  for e in ide.editors:
    if lspFileOf(e) == file: return e

# ------------------------------------------------------------- diagnostics

proc kindOfSeverity(severity: int): MessageKind =
  case severity
  of 1: MessageKind.mkError
  of 2: MessageKind.mkWarning
  else: MessageKind.mkHint

proc toMessages(ide: IdeForm, file: string, diags: seq[LspDiag]): seq[Message] =
  ## `diags` as Messages rows: without the "undeclared" ones about components
  ## the designer has but the saved `.nfm` not yet, columns 1-based in bytes.
  let ed = ide.editorOfFile(file)
  var shown = diags
  if ed != nil and ed.isForm and ed.designModified:
    var names = initHashSet[string]()
    for (c, _) in ed.componentTree:
      if c.name.len > 0: names.incl c.name
    shown = filterFormDiagnostics(diags, names)
  var fileLines: seq[string]
  var loaded = false
  for d in shown:
    var text = ""
    if ed != nil:
      if d.line >= 0 and d.line < ed.code.lineCount: text = ed.code.lineAt(d.line)
    else:
      if not loaded:
        loaded = true
        try:
          if getFileSize(file) <= MaxDiagFileSize: fileLines = readFile(file).splitLines
        except CatchableError: discard
      if d.line >= 0 and d.line < fileLines.len: text = fileLines[d.line]
    result.add Message(kind: kindOfSeverity(d.severity), file: file, line: d.line + 1,
                       col: utf16ColToUtf8(text, d.col) + 1, text: d.message)

proc markEditor(ide: IdeForm, ed: UnitEditor, file: string) =
  ## The gutter marks of the live errors and warnings of `file` in `ed`.
  ed.code.clearMarkers(MarkerKind.mkUser0)
  for m in ide.lsp.live.getOrDefault(file):
    if m.kind in {MessageKind.mkError, MessageKind.mkWarning}:
      ed.code.addMarker(m.line - 1, MarkerKind.mkUser0)

proc publishLive(ide: IdeForm) =
  ## Messages shows the live diagnostics of every file, by file name.
  var files: seq[string]
  for f in ide.lsp.live.keys: files.add f
  files.sort()
  var all: seq[Message]
  for f in files: all.add ide.lsp.live[f]
  if all.len == 0: ide.messages.clearLiveDiagnostics()
  else: ide.messages.setLiveDiagnostics all

proc lspDiagnostics*(ide: IdeForm, file: string, diags: seq[LspDiag]) =
  ## What the server published for `file` (an empty list clears it).
  let f = normalizedPath(file)
  if diags.len == 0:
    ide.lsp.diags.del f
    ide.lsp.live.del f
  else:
    ide.lsp.diags[f] = diags
    ide.lsp.live[f] = ide.toMessages(f, diags)
  let ed = ide.editorOfFile(f)
  if ed != nil: ide.markEditor(ed, f)
  ide.lsp.caretSaid = ""
  ide.publishLive()

proc lspShowLineDiag*(ide: IdeForm, ed: UnitEditor) =
  ## The caret moved: the live diagnostic of its line (if any) goes to the
  ## status bar, once per line.
  if ed == nil or ide.lsp.live.len == 0: return
  let file = lspFileOf(ed)
  let line = ed.code.caretPos.line + 1
  for m in ide.lsp.live.getOrDefault(file):
    if m.line == line:
      let key = file & ":" & $line
      if key != ide.lsp.caretSaid:
        ide.lsp.caretSaid = key
        let label = case m.kind
                    of MessageKind.mkError: "Error: "
                    of MessageKind.mkWarning: "Warning: "
                    of MessageKind.mkHint: "Hint: "
                    of MessageKind.mkInfo: ""
        let text = m.text.strip
        let nl = text.find('\n')
        ide.say label & (if nl < 0: text else: text[0 ..< nl])
      return
  ide.lsp.caretSaid = ""

# ------------------------------------------------------------ document sync

proc lspOpenEditor*(ide: IdeForm, ed: UnitEditor) =
  ## The editor's unit is open: the server gets its text.
  if ed == nil or lspState() notin {lsStarting, lsReady}: return
  let file = lspFileOf(ed)
  if file.len == 0: return
  let v = ed.code.model.version
  lspDidOpen(file, ed.code.text, v)
  let d = LspDoc(ed: ed, file: file, sent: v, seen: v, changedAt: epochTime())
  let i = ide.docIndex(ed)
  if i >= 0: ide.lsp.docs[i] = d else: ide.lsp.docs.add d
  if ide.lsp.live.hasKey(file): ide.markEditor(ed, file)

proc lspCloseEditor*(ide: IdeForm, ed: UnitEditor) =
  ## The editor is closing: the server forgets the unit and its live
  ## diagnostics go.
  let i = ide.docIndex(ed)
  if i < 0: return
  let file = ide.lsp.docs[i].file
  ide.lsp.docs.delete i
  ed.code.clearMarkers(MarkerKind.mkUser0)
  for d in ide.lsp.docs:
    if d.file == file: return             # still open in another editor
  lspDidClose(file)
  if ide.lsp.diags.hasKey(file) or ide.lsp.live.hasKey(file):
    ide.lsp.diags.del file
    ide.lsp.live.del file
    ide.publishLive()

proc syncDoc(ide: IdeForm, i: int) =
  let ed = ide.lsp.docs[i].ed
  let v = ed.code.model.version
  if v != ide.lsp.docs[i].sent:
    lspDidChange(ide.lsp.docs[i].file, ed.code.text, v)
    ide.lsp.docs[i].sent = v
    ide.lsp.docs[i].seen = v

proc lspSyncEditorNow*(ide: IdeForm, ed: UnitEditor) =
  ## Sends the editor's text now when the server has an older one.
  let i = ide.docIndex(ed)
  if i >= 0: ide.syncDoc(i)
  else: ide.lspOpenEditor(ed)

proc lspFlushChanges*(ide: IdeForm) =
  ## The idle hook: the client's timers, and the text of every editor that has
  ## not changed for `LspChangeDelay` seconds since it was last sent.
  lspTick()
  if ide.lsp.docs.len == 0: return
  let now = epochTime()
  for i in 0 ..< ide.lsp.docs.len:
    let v = ide.lsp.docs[i].ed.code.model.version
    if v != ide.lsp.docs[i].seen:
      ide.lsp.docs[i].seen = v               # edits restart the delay
      ide.lsp.docs[i].changedAt = now
    elif v != ide.lsp.docs[i].sent and now - ide.lsp.docs[i].changedAt >= LspChangeDelay:
      ide.syncDoc(i)

proc lspNotifySaved*(ide: IdeForm, ed: UnitEditor) =
  ## After a save: the server checks the unit again (also when only its `.nfm`
  ## changed, which its `loadForm` reads).
  let i = ide.docIndex(ed)
  if i < 0: return
  ide.syncDoc(i)
  lspDidSave(ide.lsp.docs[i].file, ed.code.text)

# ---------------------------------------------------------------- life cycle

proc stopProjectLsp*(ide: IdeForm) =
  ## Stops the server and removes everything it showed.
  stopLsp()
  for e in ide.editors: e.code.clearMarkers(MarkerKind.mkUser0)
  ide.lsp.docs.setLen 0
  ide.lsp.diags.clear()
  ide.lsp.live.clear()
  ide.lsp.caretSaid = ""
  if ide.messages != nil: ide.messages.clearLiveDiagnostics()

proc startProjectLsp*(ide: IdeForm): bool {.discardable.} =
  ## (Re)starts the server for the current project and opens the editors in
  ## it. False, quietly, when it is turned off, not installed or not wanted
  ## (`IdeForm.lsp.autoStart`).
  ide.stopProjectLsp()
  if ide.project == nil or not ide.settings.lspEnabled or not ide.lsp.autoStart: return false
  setLspCallbacks(
    proc(file: string, diags: seq[LspDiag]) = ide.lspDiagnostics(file, diags),
    proc(msg: string) = ide.say msg)
  let cfg = LspConfig(exe: ide.settings.lspPath, rootDir: ide.project.dir,
                      mainFile: ide.project.mainPath, timeoutMs: ide.settings.lspTimeoutMs,
                      stderrLog: getTempDir() / "nimrad-lsp.log")
  if not startLsp(cfg): return false
  for e in ide.editors: ide.lspOpenEditor(e)
  true
