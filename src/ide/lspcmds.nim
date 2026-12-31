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
##   are never touched. `lspShowLineDiag` says the one under the caret. The
##   text gets squiggles under their ranges (decoration layer `LspDecoLayer`,
##   the message as the decoration's `tip`).
## * Hover: `lspHover` (the editor's `onHover`) shows the diagnostics under the
##   mouse at once and asks the server for the hover text of the symbol there;
##   `lspHoverEnd` closes the tip.
##
## Go to Definition is `codecmds.gotoDefinition` (it opens units).

import std/[os, tables, sets, monotimes, strutils, algorithm]
import nimvcl
import ./[lspclient, lspproto, navengine, ideconfig, messages, messagespanel, project, uniteditor, ideform,
          codepicker, nimsource, fileio]
export lspclient

const
  LspChangeDelay* = 0.55    ## seconds without edits before the text goes to the server
  MaxDiagFileSize = 4 * 1024 * 1024
  LspDecoLayer* = "lsp"     ## the decoration layer of the live diagnostics

proc defaultLspAutoStart*(): bool =
  ## Whether a new IDE starts the language server with its projects: not in
  ## the headless test runs (SDL's `offscreen` or `dummy` driver), unless
  ## `NIMRAD_TEST_LSP=1` asks for it.
  not (getEnv("SDL_VIDEO_DRIVER") in ["offscreen", "dummy"] and getEnv("NIMRAD_TEST_LSP") != "1")

proc monoSeconds(): float =
  ## Monotonic clock in seconds (unaffected by wall-clock jumps).
  getMonoTime().ticks.float / 1e9

proc lspFileOf*(ed: UnitEditor): string =
  ## The normalized `.nim` of an editor ("" when unknown). A read-only editor
  ## of a file outside the project (`UnitEditor.isExternal`) is opened in the
  ## server, so hover and Go to Definition work there; it is never changed or
  ## saved, so the server hears nothing more of it. One file is never open in
  ## two editors (an external tab is keyed by its real path and a project unit
  ## opens as that unit), so didOpen/didClose need no per-URI reference count.
  if ed == nil: return ""
  if ed.isExternal:
    return if ed.externalPath.len > 0: normalizedPath(absolutePath(ed.externalPath)) else: ""
  if ed.project == nil: return ""
  let i = ed.project.findUnit(ed.unitName)
  if i >= 0: return normalizedPath(absolutePath(ed.project.nimPathOf(ed.project.units[i])))
  if sameIdent(ed.unitName, ed.project.name):
    return normalizedPath(absolutePath(ed.project.mainPath))
  ""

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

proc caretAfterDot(ed: UnitEditor): bool =
  ## The caret line of `ed` up to the caret ends with `.` (a half-typed `self.`).
  if ed == nil: return false
  let pos = ed.code.caretPos
  if pos.line < 0 or pos.line >= ed.code.lineCount: return false
  let line = ed.code.lineAt(pos.line)
  let col = min(pos.col, line.len)
  col > 0 and line[col - 1] == '.'

proc typingDot(ide: IdeForm, ed: UnitEditor): bool =
  ## `ed` is the active editor with a popup open or a trailing `.` at the caret.
  ed != nil and ed == ide.activeEditor and (codepicker.isOpen() or caretAfterDot(ed))

proc toMessages(ide: IdeForm, file: string, shown: seq[LspDiag]): seq[Message] =
  ## `shown` as Messages rows, columns 1-based in bytes.
  let ed = ide.editorOfFile(file)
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

proc decorationKind(severity: int): DecorationKind =
  case severity
  of 1: dkSquiggleError
  of 2: dkSquiggleWarning
  else: dkSquiggleInfo

proc lspDecorations*(code: CodeEdit, diags: seq[LspDiag]): seq[Decoration] =
  ## `diags` as squiggles in `code`: 0-based UTF-16 ranges become UTF-8
  ## positions against the lines of the text, the message is the tip.
  proc lineText(l: int): string =
    if l >= 0 and l < code.lineCount: code.lineAt(l) else: ""
  for d in diags:
    if d.line < 0 or d.line >= code.lineCount: continue
    let a: CodePos = (d.line, utf16ColToUtf8(lineText(d.line), d.col))
    var b: CodePos = (d.endLine, utf16ColToUtf8(lineText(d.endLine), d.endCol))
    if b.line < a.line or (b.line == a.line and b.col < a.col): b = a
    result.add Decoration(startPos: a, endPos: b, kind: decorationKind(d.severity),
                          tip: d.message.strip)

proc markEditor(ide: IdeForm, ed: UnitEditor, file: string) =
  ## The gutter marks of the live errors and warnings of `file` in `ed`, and
  ## the squiggles of all its live diagnostics.
  ed.code.clearMarkers(MarkerKind.mkUser0)
  for m in ide.lsp.live.getOrDefault(file):
    if m.kind in {MessageKind.mkError, MessageKind.mkWarning}:
      ed.code.addMarker(m.line - 1, MarkerKind.mkUser0)
  let decs = lspDecorations(ed.code, ide.lsp.diags.getOrDefault(file))
  if decs.len == 0: ed.code.clearDecorations(LspDecoLayer)
  else: ed.code.setDecorations(LspDecoLayer, decs)

proc publishLive(ide: IdeForm) =
  ## Messages shows the live diagnostics of every file, by file name.
  var files: seq[string]
  for f in ide.lsp.live.keys: files.add f
  files.sort()
  var all: seq[Message]
  for f in files: all.add ide.lsp.live[f]
  if all.len == 0: ide.messages.clearLiveDiagnostics()
  else: ide.messages.setLiveDiagnostics all

proc unsavedFormNames(ide: IdeForm, ed: UnitEditor): HashSet[string] =
  ## The components that exist in the unsaved designs of `ed`'s own form and of
  ## the forms it inherits from, which the server cannot know yet. Unrelated
  ## units (and forms outside the inheritance chain) contribute nothing.
  result = initHashSet[string]()
  if ed == nil or ed.isExternal or ed.project == nil: return
  var unit = ed.unitName
  var seen: seq[string]
  while unit.len > 0 and unit notin seen:
    seen.add unit
    let e = if unit == ed.unitName: ed else: ide.editorOf(unit)
    if e != nil and e.isForm and e.designModified:
      for (c, _) in e.componentTree:
        if c.name.len > 0: result.incl c.name
    let i = ed.project.findUnit(unit)
    unit = if i >= 0 and ed.project.units[i].isForm: ed.project.units[i].ancestor else: ""

proc namesSignature(names: HashSet[string]): string =
  var l: seq[string]
  for n in names: l.add n
  l.sort()
  l.join(",")

proc showDiagnostics(ide: IdeForm, f: string) =
  ## Filters the server's diagnostics of `f` and puts them on screen.
  let diags = ide.lsp.raw.getOrDefault(f)
  var shown = diags
  if shown.len > 0:
    let names = ide.unsavedFormNames(ide.editorOfFile(f))
    ide.lsp.suppressed[f] = namesSignature(names)
    shown = filterFormDiagnostics(shown, names)
    let act = ide.activeEditor
    if ide.typingDot(act) and lspFileOf(act) == f:
      shown = filterTransientDiagnostics(shown, act.code.caretPos.line, true)
  else:
    ide.lsp.suppressed.del f
  if shown.len == 0:
    ide.lsp.diags.del f
    ide.lsp.live.del f
  else:
    ide.lsp.diags[f] = shown
    ide.lsp.live[f] = ide.toMessages(f, shown)
  let ed = ide.editorOfFile(f)
  if ed != nil: ide.markEditor(ed, f)

proc ownSpelling(ide: IdeForm, file: string): string =
  ## `file` as its editor writes it. A server may write a drive or folder in
  ## another case, or without a link; its messages would find no editor then.
  if ide.editorOfFile(file) != nil: return file
  let key = fileKey(file)
  for e in ide.editors:
    let f = lspFileOf(e)
    if f.len > 0 and fileKey(f) == key: return f
  file

proc lspDiagnostics*(ide: IdeForm, file: string, diags: seq[LspDiag]) =
  ## What the server published for `file` (an empty list clears it). The
  ## original list is kept, so what the unsaved forms hide is worked out again
  ## when they are saved or discarded (`lspRefilter`).
  let f = ide.ownSpelling(normalizedPath(file))
  let opened = ide.editorOfFile(f)
  if opened != nil and opened.isExternal: return   # not part of the project: no rows, no marks
  # nimlangserver can list the same diagnostic twice (it checks the file both
  # on its own and as part of the project): show each one once.
  var unique: seq[LspDiag]
  for d in diags:
    if d notin unique: unique.add d
  if unique.len == 0: ide.lsp.raw.del f
  else: ide.lsp.raw[f] = unique
  ide.showDiagnostics f
  ide.lsp.caretSaid = ""
  ide.publishLive()

proc lspRefilter*(ide: IdeForm) =
  ## Shows the diagnostics again for the files whose set of hidden designer
  ## components changed (a form was saved, discarded or edited).
  var changed = false
  var files: seq[string]
  for f in ide.lsp.raw.keys: files.add f
  for f in files:
    let sig = namesSignature(ide.unsavedFormNames(ide.editorOfFile(f)))
    if sig != ide.lsp.suppressed.getOrDefault(f):
      ide.showDiagnostics f
      changed = true
  if changed:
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
  if ed == nil or not ed.isNimFile or lspState() notin {lsStarting, lsReady}: return
  let file = lspFileOf(ed)
  if file.len == 0: return
  if ide.fileRefused(file): return
  let v = ed.code.model.version
  lspDidOpen(file, ed.code.text, v)
  let d = LspDoc(ed: ed, file: file, sent: v, seen: v, changedAt: monoSeconds())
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
  ed.code.clearDecorations(LspDecoLayer)
  for d in ide.lsp.docs:
    if d.file == file: return             # still open in another editor
  lspDidClose(file)
  if ide.lsp.diags.hasKey(file) or ide.lsp.live.hasKey(file) or ide.lsp.raw.hasKey(file):
    ide.lsp.raw.del file
    ide.lsp.suppressed.del file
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

proc lspOnEditorModified*(ide: IdeForm, ed: UnitEditor, line: int) =
  ## `line` of `ed` is being edited: its stale squiggles go at once, until the
  ## server has checked the new text.
  if ed == nil: return
  let old = ed.code.decorations(LspDecoLayer)
  if old.len == 0: return
  var keep: seq[Decoration]
  for d in old:
    if line < d.startPos.line or line > d.endPos.line: keep.add d
  if keep.len == old.len: return
  if keep.len == 0: ed.code.clearDecorations(LspDecoLayer)
  else: ed.code.setDecorations(LspDecoLayer, keep)

proc lspFlushChanges*(ide: IdeForm) =
  ## The idle hook: the client's timers, and the text of every editor that has
  ## not changed for `LspChangeDelay` seconds since it was last sent.
  lspTick()
  if ide.lsp.raw.len > 0: ide.lspRefilter()
  if ide.lsp.docs.len == 0: return
  let now = monoSeconds()
  let typing = codepicker.isOpen() or caretAfterDot(ide.activeEditor)
  for i in 0 ..< ide.lsp.docs.len:
    if typing and ide.lsp.docs[i].ed == ide.activeEditor: continue
    let v = ide.lsp.docs[i].ed.code.model.version
    if v != ide.lsp.docs[i].seen:
      ide.lsp.docs[i].seen = v               # edits restart the delay
      ide.lsp.docs[i].changedAt = now
    elif v != ide.lsp.docs[i].sent and now - ide.lsp.docs[i].changedAt >= LspChangeDelay:
      ide.syncDoc(i)

proc lspNotifySaved*(ide: IdeForm, ed: UnitEditor) =
  ## After a save: the server checks the unit again (also when only its form file
  ## changed, which its `loadForm` reads).
  let i = ide.docIndex(ed)
  if i < 0: return
  ide.syncDoc(i)
  lspDidSave(ide.lsp.docs[i].file, ed.code.text)

# -------------------------------------------------------------------- hover

proc diagTipsAt(ed: UnitEditor, pos: CodePos, area: HoverArea): string =
  ## The messages of the diagnostics under `pos` (in the gutter: on its line).
  var tips: seq[string]
  let decs = if area == haGutter: ed.code.decorations(LspDecoLayer)
             else: ed.code.decorationsAt(pos)
  for d in decs:
    if area == haGutter and (pos.line < d.startPos.line or pos.line > d.endPos.line): continue
    if d.tip.len > 0 and d.tip notin tips: tips.add d.tip
  tips.join("\n")

proc lspHover*(ide: IdeForm, ed: UnitEditor, pos: CodePos, area: HoverArea) =
  ## The mouse rests on `pos` of `ed`: the diagnostics there show at once; on
  ## an identifier, with the server ready, its hover text joins them when it
  ## comes (if the mouse is still there).
  if ed == nil: return
  let code = ed.code
  let diagText = diagTipsAt(ed, pos, area)
  if diagText.len > 0: showMultiLineTip(ide, code, pos, diagText)
  if area != haText or not ed.isNimFile or pos.line >= code.lineCount: return
  let line = code.lineAt(pos.line)
  if pos.col < 0 or pos.col >= line.len or not isIdentByte(line[pos.col]): return
  let file = lspFileOf(ed)
  if file.len == 0: return
  if not lspReady() or ide.fileRefused(file):
    let text = navHover(ide, ed, file, pos.line, pos.col)
    if text.len > 0:
      let all = if diagText.len > 0: diagText & "\n\n" & text else: text
      showMultiLineTip(ide, code, pos, all)
    return
  ide.lspSyncEditorNow(ed)
  lspRequestHover(file, pos.line, utf8ColToUtf16(line, pos.col),
    proc(text: string) =
      if ide.activeEditor != ed or not ed.codeShown: return
      if not code.isHovering() or code.hoverPos() != pos: return
      let resolved = if text.len > 0: text else: navHover(ide, ed, file, pos.line, pos.col)
      let all = if diagText.len > 0 and resolved.len > 0: diagText & "\n\n" & resolved
                elif resolved.len > 0: resolved
                else: diagText
      if all.len > 0 and (resolved.len > 0 or not hoverTipOpen()):
        showMultiLineTip(ide, code, pos, all))

proc lspHoverEnd*(ide: IdeForm, ed: UnitEditor) =
  ## The hover of `ed` is over: its tip goes.
  closeTip()

# ---------------------------------------------------------------- life cycle

proc clearLspDiagnostics(ide: IdeForm) =
  for e in ide.editors:
    e.code.clearMarkers(MarkerKind.mkUser0)
    e.code.clearDecorations(LspDecoLayer)
  closeTip()
  ide.lsp.raw.clear()
  ide.lsp.suppressed.clear()
  ide.lsp.diags.clear()
  ide.lsp.live.clear()
  ide.lsp.caretSaid = ""
  if ide.messages != nil: ide.messages.clearLiveDiagnostics()

proc stopProjectLsp*(ide: IdeForm) =
  ## Stops the server and removes everything it showed.
  stopLsp()
  ide.clearLspDiagnostics()
  ide.lsp.docs.setLen 0

proc startProjectLsp*(ide: IdeForm): bool {.discardable.} =
  ## (Re)starts the server for the current project and opens the editors in
  ## it. False, quietly, when it is turned off, not installed, not trusted or not wanted
  ## (`IdeForm.lsp.autoStart`).
  ide.stopProjectLsp()
  if ide.project == nil or not ide.settings.lspEnabled or not ide.lsp.autoStart: return false
  if ide.project.isFolder() and not ide.project.hasMainFile(): return false
  if not ide.programsAllowed: return false      # it runs the config.nims of the folder
  setLspCallbacks(
    proc(file: string, diags: seq[LspDiag]) = ide.lspDiagnostics(file, diags),
    proc(msg: string) = ide.say(msg),
    proc(msg: string) = ide.notify(msg, tkWarning))
  let cfg = LspConfig(exe: ide.settings.lspPath, rootDir: ide.project.dir,
                      mainFile: ide.project.mainPath, timeoutMs: ide.settings.lspTimeoutMs,
                      stderrLog: getTempDir() / "nimrad-lsp.log",
                      onReset: proc() = ide.clearLspDiagnostics())
  if not startLsp(cfg): return false
  for e in ide.editors: ide.lspOpenEditor(e)
  true
