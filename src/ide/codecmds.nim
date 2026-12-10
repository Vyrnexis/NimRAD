## Edit > Complete Code (Ctrl+Space), Insert Template (Ctrl+J) and Parameter
## Hints (Shift+Ctrl+Space) of the code view. What the candidates, templates and
## signatures are is `codeinsight` (pure); the popup is `codepicker`; this module
## feeds them from the active editor, the form's components and the settings.
##
## Without a form (or in a plain unit) the component names are simply missing.
##
## With the language server ready (`lspcmds`), Complete Code shows the local
## candidates at once and adds the server's when they come (the list is
## updated in place), and Search > Go to Definition asks it where the
## identifier at the caret is declared.
##
## Without it (not installed, or not ready yet), the same three commands ask
## an on-demand `nimsuggest` (`nimsuggest` module) when it is available and a
## project is open: Go to Definition (`def`), Ctrl+Space (`sug`; also when
## the unit itself offers nothing, the list then opens with the answer) and
## Shift+Ctrl+Space (`con`). Never for the automatic popups, so typing stays
## snappy, and never while the language server is ready.
##
## Auto-popup (settings `autoComplete`, `autoCompleteDelayMs`,
## `autoCompleteMinChars`): `onCodeEdited` is told of every change of a code
## view; right after `ident.` the list opens at once, after a word of
## `autoCompleteMinChars` it opens when the typing pauses (`flushAutoComplete`,
## from the idle hook), after `(` or `,` the parameter hints show. Never in a
## comment or a string, never on deleting, and once a list was shown for a word
## (picked or dismissed) not again for that word. Such a list inserts nothing
## by itself and does not take the Enter of the line (`codepicker` `autoMode`);
## a miss is silent.
##
## What the units of the project declare (`fastsyms`, cached per file by the
## editor's text version or the file's time and size: `projectUnitSyms`) makes
## completion after `value.`, the parameter hints of another unit's routines
## and, with neither the server nor nimsuggest at hand, Go to Definition
## work at once, without asking anything.

import std/[os, strutils, sequtils, monotimes, times, tables]
import nimvcl
import nimvcl/dsl/props
import ./[ideconfig, nimsource, uniteditor, ideform, ideeditors, codeinsight, codepicker,
          lspproto, lspcmds, project, nimsuggest, fastsyms, findinfiles, actions, quickopen]

proc postSuggestReply(r: sink SuggestReply) {.nimcall, gcsafe.} =
  runOnUi(r, deliverSuggestReply)

setSuggestPoster(postSuggestReply)   # nimsuggest's answers reach the UI thread

proc activeCode(ide: IdeForm): UnitEditor =
  ## The active editor when its code view is showing.
  let ed = ide.activeEditor
  if ed != nil and not (ed.isForm and ed.designerVisible): ed else: nil

proc componentInfos(ed: UnitEditor, qualifier: string): seq[ComponentInfo] =
  ## The components of the form; the properties and events of the one that
  ## `qualifier` names (`self`: the form) are filled in.
  for (c, depth) in ed.componentTree:
    var info = ComponentInfo(name: c.name, isForm: depth == 0)
    let wanted = if info.isForm: qualifier == "self" or qualifier.sameIdent(c.name)
                 else: qualifier.len > 0 and qualifier.sameIdent(c.name)
    if wanted:
      let ci = classOf(Obj(c))
      if ci != nil:
        for p in ci.propsOf:
          if not p.hidden and '.' notin p.name:
            info.members.add (p.name, (if p.kind == pkEvent: "event" else: p.typeName))
    result.add info

func withoutRange(code: CodeEdit, a, b: CodePos): string =
  ## The text without what is between `a` and `b` (same line).
  var lines: seq[string]
  for i in 0 ..< code.lineCount:
    var l = code.lineAt(i)
    if i == a.line: l = l[0 ..< min(a.col, l.len)] & l[min(b.col, l.len) .. ^1]
    lines.add l
  lines.join("\n")

proc rowOf(c: Candidate): string =
  if c.detail.len > 0: c.text & "   " & c.detail else: c.text

# ------------------------------------------------------- nimsuggest fallback

const SuggestFlagPrefixes = ["-d:", "--define:", "-u:", "--undef:", "-p:", "--path:",
                             "--mm:", "--threads:"]

proc suggestOptions(ide: IdeForm): SuggestOptions =
  ## The defaults plus what the project's build passes that changes what the
  ## code means: its defines and paths (and nimvcl's `src`). Output, linker and
  ## hint options are left out. A `nim.cfg` / `config.nims` next to the main
  ## file is read by nimsuggest itself.
  result = defaultSuggestOptions()
  let p = ide.project
  if p == nil: return
  for f in p.nimFlags:
    for pre in SuggestFlagPrefixes:
      if f.startsWith(pre):
        result.args.add f
        break
  for d in p.defines: result.args.add "-d:" & d
  let src = p.nimvclSrc
  if src.len > 0: result.args.add "--path:" & src

proc suggestFallback(ide: IdeForm): bool =
  ## nimsuggest stands in for the language server: it is not ready, a project
  ## is open and nimsuggest is available.
  not lspReady() and ide.project != nil and suggestAvailable()

proc dirtyTextOf(ed: UnitEditor): string =
  ## The unsaved text of the code view ("" when the file on disk is current).
  if ed.modified: ed.code.text else: ""

proc suggestFailed(fallback: string): string =
  let m = lastSuggestMessage()
  if m.len > 0: m.splitLines()[0] else: fallback

type WordKey = tuple[ed: UnitEditor, line, col: int]
  ## A word of an editor: the line and column where it starts.

var
  pending: tuple[ed: UnitEditor, version: int, pos: CodePos, due: MonoTime]
    ## the auto-popup waiting for the typing to pause (`ed` nil: none)
  shownFor: WordKey    ## a list was shown for this word: not again by itself
  lastSeen: tuple[ed: UnitEditor, line, len: int]   ## the caret line at the last change

proc cancelAutoComplete*() =
  ## Forgets a pending auto-popup (tab switch, project closed, Ctrl+Space).
  pending.ed = nil

proc autoCompletePending*(): bool = pending.ed != nil
  ## An auto-popup waits for the typing to pause (for tests).

var projSymsCache: Table[string, tuple[stamp: string, syms: FileSyms]]
  ## the declarations of a project file by its normalized path, and the stamp
  ## of the text they were read from

proc resetAutoComplete*() =
  ## Forgets everything the auto-popup remembers (a project closed), and the
  ## declarations of the project's files.
  cancelAutoComplete()
  shownFor = (nil, 0, 0)
  lastSeen = (nil, 0, 0)
  projSymsCache.clear()

proc cachedDiskSyms(file, stamp: string): FileSyms =
  ## The declarations of `file` for `stamp`: cached, else read from disk.
  projSymsCache.withValue(file, e):
    if e.stamp == stamp: return e.syms
  result = extractNimSyms(readFile(file))
  projSymsCache[file] = (stamp, result)

proc editorNimFile(ed: UnitEditor): string =
  ## The normalized `.nim` path of `ed`, including the project's main program file.
  if ed == nil: return ""
  result = lspFileOf(ed)
  if result.len == 0 and ed.project != nil and not ed.isExternal and
     sameIdent(ed.unitName, ed.project.name):
    result = normalizedPath(absolutePath(ed.project.mainPath))

proc projectUnitSyms*(ide: IdeForm, skip = ""): seq[(string, FileSyms)] =
  ## The declarations of every `.nim` of the project (the units and the
  ## program file; not `skip`), by normalized path: from the text of an open
  ## editor (by its model identity and text version), else from the file (by
  ## its time and size). Cached; a file that cannot be read is left out.
  let p = ide.project
  if p == nil: return
  var openByFile = initTable[string, UnitEditor]()
  for e in ide.editors:
    if not e.isExternal:
      let f = editorNimFile(e)
      if f.len > 0 and f notin openByFile:
        openByFile[f] = e
  var files: seq[string]
  for u in p.units: files.add normalizedPath(absolutePath(p.nimPathOf(u)))
  files.add normalizedPath(absolutePath(p.mainPath))
  for file in files:
    if file == skip: continue
    let ed = openByFile.getOrDefault(file, nil)
    if ed != nil:
      let c = ed.code
      let stamp = "m" & $cast[int](cast[pointer](c.model)) & ":" & $c.model.version
      var hit = false
      projSymsCache.withValue(file, e):
        if e.stamp == stamp:
          result.add (file, e.syms)
          hit = true
      if not hit:
        let syms = extractNimSyms(c.text)
        projSymsCache[file] = (stamp, syms)
        result.add (file, syms)
    else:
      try:
        let info = getFileInfo(file)
        let stamp = $info.lastWriteTime.toUnixFloat & "|" & $info.size
        result.add (file, cachedDiskSyms(file, stamp))
      except IOError, OSError:
        discard

proc otherUnitSyms(ide: IdeForm, ed: UnitEditor): seq[(string, FileSyms)] =
  ## `projectUnitSyms` without the file of `ed`.
  let own = editorNimFile(ed)
  ide.projectUnitSyms(skip = if own.len > 0: own else: "\0")

proc symsOnly(files: seq[(string, FileSyms)]): seq[FileSyms] = files.mapIt(it[1])

proc openCompletion(ide: IdeForm, ed: UnitEditor, auto: bool): bool =
  ## The completion list for the word before the caret. Manual (`auto` false):
  ## one candidate other than the word itself is inserted at once, nothing to
  ## offer is said. Auto: only a list (`autoMode`), silent when there is none
  ## or the word is already the only candidate.
  let c = ed.code
  let pos = c.caretPos
  let w = wordBefore(c.lineAt(pos.line), pos.col)
  let start: CodePos = (pos.line, w.start)
  let src = withoutRange(c, start, pos)        # the word being typed is not a name of the unit
  let infos = componentInfos(ed, w.qualifier)
  var pool = candidatePoolAt(src, pos.line, w, infos,   # built once; typing only re-ranks it
                             ide.otherUnitSyms(ed).symsOnly)
  var cands = rank(pool, w.prefix)
  shownFor = (ed, start.line, start.col)        # whatever happens, not again by itself
  let viaSuggest = not auto and ide.suggestFallback()

  proc typed(): tuple[ok: bool, prefix: string] =
    ## The word from `start` to the caret, while the caret is still in it.
    let cp = c.caretPos
    if cp.line != start.line or cp.col < start.col or cp.line >= c.lineCount: return
    let l = c.lineAt(cp.line)
    (true, l[min(start.col, l.len) ..< min(cp.col, l.len)])

  proc show(): bool =
    showPicker(ide, c, start, cands.map(rowOf),
      refilter = proc(prefix: string): seq[string] =
        cands = rank(pool, prefix)
        cands.map(rowOf),
      accept = proc(row: int, a, b: CodePos) =
        if row in 0 ..< cands.len: c.replaceRange(a, b, cands[row].text),
      autoMode = auto)

  proc suggestItems(onDone: proc(extra: seq[Candidate])): bool =
    ## Asks nimsuggest for the completions at `pos`.
    let file = lspFileOf(ed)
    if file.len == 0: return false
    suggestCompletion(ide.project.mainPath, file, pos.line + 1, pos.col, dirtyTextOf(ed),
      proc(items: seq[SuggestItem]) =
        var extra: seq[Candidate]
        for it in items:
          extra.add Candidate(text: shortName(it.name), kind: ckLsp, detail: it.signature)
        onDone(extra),
      ide.suggestOptions)

  if cands.len == 0:
    if viaSuggest:
      # nothing in the unit: the list opens with nimsuggest's answer, if the
      # caret is still in the word and no other list opened meanwhile
      let asked = suggestItems(proc(extra: seq[Candidate]) =
        if ide.activeEditor != ed or codepicker.isOpen(): return
        let (ok, prefix) = typed()
        if not ok: return
        pool = mergeLspCandidates(pool, extra)
        cands = rank(pool, prefix)
        if cands.len == 0: ide.say suggestFailed("No code completion for '" & prefix & "'")
        else: discard show())
      if asked:
        ide.say "Asking nimsuggest..."
        return true
    if not auto: ide.say "No code completion for '" & w.prefix & "'"
    return false
  # camel-hump matches (after the prefix ones) do not count against inserting
  # the one prefix match at once
  let direct = cands.countIt(it.text.startsWithStyle(w.prefix))
  if not auto and direct == 1 and cands[0].text != w.prefix:
    c.replaceRange(start, pos, cands[0].text)
    return true
  if auto and direct == 1 and w.prefix.len > 0 and cands[0].text.sameIdent(w.prefix):
    return false                                # the word is complete already
  let shown = show()
  if shown and (lspReady() or viaSuggest):
    # the server's (or nimsuggest's) names join the list when they come, if it
    # is still this list
    let serial = pickerSerial()
    proc merge(extra: seq[Candidate]) =
      if extra.len == 0 or not codepicker.isOpen() or pickerSerial() != serial or
         ide.activeEditor != ed: return
      pool = mergeLspCandidates(pool, extra)
      let (ok, prefix) = typed()
      if not ok: return
      cands = rank(pool, prefix)
      updateRows(cands.map(rowOf))
    if lspReady():
      ide.lspSyncEditorNow(ed)
      lspRequestCompletion(lspFileOf(ed), pos.line, utf8ColToUtf16(c.lineAt(pos.line), pos.col),
        proc(items: seq[LspCompletion]) =
          var extra: seq[Candidate]
          for it in items:
            let t = if it.label.len > 0: it.label else: it.insertText
            extra.add Candidate(text: t, kind: ckLsp, detail: it.detail)
          merge(extra))
    else:
      discard suggestItems(merge)
  if auto: shown else: true

proc completeCode*(ide: IdeForm): bool {.discardable.} =
  ## Ctrl+Space: the candidates for the word before the caret. One candidate
  ## other than the word itself is inserted at once, otherwise they are listed (narrowed while typing; Enter or Tab
  ## picks). False when there is nothing to offer.
  cancelAutoComplete()
  let ed = ide.activeCode
  if ed == nil: return false
  ide.openCompletion(ed, auto = false)

proc jumpToFile(ide: IdeForm, file: string, line0: int, colOf: proc(text: string): int) =
  ## Opens the unit of `file` with the caret on 0-based `line0`, at the byte
  ## column `colOf` gives for the text of that line; a file outside the
  ## project (nimvcl, the standard library) opens as a read-only tab. Only when
  ## that file is not there or cannot be opened is the place named in the
  ## status bar.
  let file = normalizedPath(file)
  let name = ide.unitOfFile(file)
  var ed = if name.len > 0: ide.openUnit(name) else: nil
  if ed == nil and name.len == 0 and fileExists(file): ed = ide.openExternalFile(file)
  if ed == nil:
    ide.say "Declared in " & file & " line " & $(line0 + 1)
    return
  let text = if line0 >= 0 and line0 < ed.code.lineCount: ed.code.lineAt(line0) else: ""
  ed.gotoLine(line0 + 1, colOf(text) + 1)
  ide.activeControl = ed.code

proc jumpToLocation*(ide: IdeForm, loc: LspLocation) =
  ## Opens the unit of `loc` (a language server answer: 0-based line, UTF-16
  ## column) with the caret there; see `jumpToFile`.
  ide.jumpToFile(loc.file, loc.line,
                 proc(text: string): int = utf16ColToUtf8(text, loc.col))

proc jumpToSuggestion*(ide: IdeForm, it: SuggestItem) =
  ## Opens the unit of a nimsuggest answer (1-based line, 0-based byte
  ## column) with the caret there; see `jumpToFile`.
  ide.jumpToFile(it.file, it.line - 1, proc(text: string): int = min(max(it.col, 0), text.len))

proc gotoDefinition*(ide: IdeForm): bool {.discardable.} =
  ## Search > Go to Definition: asks the language server (or, while it is not
  ## ready, nimsuggest) where the identifier at the caret is declared and jumps
  ## there when it answers. False (and said) when there is no code view or
  ## neither can be asked.
  let ed = ide.activeCode
  if ed == nil: return false
  let c = ed.code
  let pos = c.caretPos
  if lspReady():
    ide.lspSyncEditorNow(ed)
    result = lspRequestDefinition(lspFileOf(ed), pos.line,
      utf8ColToUtf16(c.lineAt(pos.line), pos.col),
      proc(locs: seq[LspLocation]) =
        if locs.len == 0: ide.say "No declaration found"
        else: ide.jumpToLocation(locs[0]))
  elif ide.suggestFallback():
    let file = lspFileOf(ed)
    if file.len > 0:
      result = suggestDefinition(ide.project.mainPath, file, pos.line + 1, pos.col,
        dirtyTextOf(ed),
        proc(locs: seq[SuggestItem]) =
          if locs.len == 0: ide.say suggestFailed("No declaration found")
          else: ide.jumpToSuggestion(locs[0]),
        ide.suggestOptions)
    if not result:
      ide.say suggestFailed("Cannot ask nimsuggest for this file")
      return false
  else:
    # neither can be asked: what the units of the project declare
    let line = c.lineAt(pos.line)
    var a = min(pos.col, line.len)
    var b = a
    while a > 0 and isIdentByte(line[a - 1]): dec a
    while b < line.len and isIdentByte(line[b]): inc b
    let w = wordBefore(line, b)
    let file = lspFileOf(ed)
    let loc = findLocalDefinition(file, extractNimSyms(c.text), line[a ..< b], pos.line,
                                  (if w.dotted: w.qualifier else: ""), ide.otherUnitSyms(ed))
    if not loc.found:
      ide.say "Language server is not ready"
      return false
    if loc.file == file:
      ed.gotoLine(loc.line + 1, loc.col + 1)
      ide.activeControl = ed.code
    else:
      ide.jumpToFile(loc.file, loc.line, proc(text: string): int = min(loc.col, text.len))
    return true
  if result: ide.say "Looking for the declaration..."

proc userTemplates(ide: IdeForm): seq[CodeTemplate] =
  mergeTemplates(ide.settings.codeTemplates.mapIt(
    CodeTemplate(name: it.name, description: it.description, code: it.code)))

proc expandTemplate*(c: CodeEdit, t: CodeTemplate, a, b: CodePos) =
  ## Puts the template where the word from `a` to `b` is, indented like its
  ## line, the caret at the template's mark. One undo step.
  let unit = if c.insertSpaces: ' '.repeat(c.tabWidth) else: "\t"
  let e = t.expand(leadingBlank(c.lineAt(a.line)), unit)
  c.beginUndoGroup()
  c.replaceRange(a, b, e.text)
  c.caretPos = (a.line + e.caretLine, if e.caretLine == 0: a.col + e.caretCol else: e.caretCol)
  c.endUndoGroup()

proc insertTemplate*(ide: IdeForm): bool {.discardable.} =
  ## Ctrl+J: the word before the caret is a template's name: expand it. Else the
  ## templates that start with the word are listed (all of them when none does).
  let ed = ide.activeCode
  if ed == nil: return false
  let c = ed.code
  let pos = c.caretPos
  let all = ide.userTemplates
  let w = wordBefore(c.lineAt(pos.line), pos.col)
  var start: CodePos = (pos.line, w.start)
  var prefix = w.prefix
  let i = all.exact(prefix)
  if i >= 0:
    expandTemplate(c, all[i], start, pos)
    return true
  var shown = all.matching(prefix)
  if shown.len == 0:
    start = pos
    prefix = ""
    shown = all
  if shown.len == 1:
    expandTemplate(c, shown[0], start, pos)
    return true
  proc row(t: CodeTemplate): string = t.name & "   " & t.description
  discard showPicker(ide, c, start, shown.map(row),
    refilter = proc(p: string): seq[string] =
      shown = all.matching(p)
      shown.map(row),
    accept = proc(r: int, a, b: CodePos) =
      if r in 0 ..< shown.len: expandTemplate(c, shown[r], a, b))
  true

proc showSignatures(ide: IdeForm, c: CodeEdit, pos: CodePos, sigs: seq[string], name: string) =
  ## One signature (or a few short ones) on one line; more, one per line.
  let line = sigs.join("    ")
  if sigs.len <= 1 or (sigs.len <= 3 and line.len <= 100):
    showTip(ide, c, pos, line, name)
  else:
    showMultiLineTip(ide, c, pos, sigs.join("\n"), name)

proc hintsAt(ide: IdeForm, ed: UnitEditor, quiet: bool): bool =
  ## The parameter hints at the caret of `ed`; `quiet` (shown by itself after
  ## `(` or `,`): a miss is not said and leaves the tip as it is. The language
  ## server's signatures join (or replace) the unit's when they come; while it
  ## is not ready, nimsuggest's do, but only when asked (not `quiet`).
  let c = ed.code
  let pos = c.caretPos
  let (name, _) = callAt(c.lineAt(pos.line), pos.col)
  if name.len == 0:
    if quiet: return false
    hideTip()
    ide.say "No call at the caret"
    return false
  let sigs = signaturesOfAt(c.text, name, ide.otherUnitSyms(ed).symsOnly).mapIt(it.text)
  let remote = lspReady() or (not quiet and ide.suggestFallback())
  if sigs.len > 0:
    ide.showSignatures(c, pos, sigs, name)
  else:
    if not (quiet and tipOpen() and tipKey() == name): hideTip()
    if not remote:
      if not quiet: ide.say "No parameter list for '" & name & "' in this unit"
      return false
  if not remote: return true
  let file = lspFileOf(ed)
  if file.len == 0: return sigs.len > 0
  let shownLocal = sigs.len > 0
  proc onLabels(labels: seq[string]) =
    if ide.activeCode != ed: return
    let cp = c.caretPos
    if cp.line != pos.line or cp.line >= c.lineCount or
       callAt(c.lineAt(cp.line), cp.col).name != name: return
    if labels.len == 0:
      if not shownLocal and not quiet:
        ide.say suggestFailed("No parameter list for '" & name & "'")
      return
    if shownLocal and not (tipOpen() and tipKey() == name): return   # closed meanwhile
    var uniq: seq[string]
    for l in labels:
      if l notin uniq: uniq.add l
    ide.showSignatures(c, pos, uniq, name)
  if lspReady():
    ide.lspSyncEditorNow(ed)
    lspRequestSignatureHelp(file, pos.line, utf8ColToUtf16(c.lineAt(pos.line), pos.col),
                            onLabels)
  elif not suggestContext(ide.project.mainPath, file, pos.line + 1, pos.col, dirtyTextOf(ed),
      proc(items: seq[SuggestItem]) = onLabels(items.mapIt(it.heading)),
      ide.suggestOptions):
    return sigs.len > 0
  true

proc parameterHints*(ide: IdeForm): bool {.discardable.} =
  ## Shift+Ctrl+Space: the parameters of the procedure that is called at the
  ## caret (the call must be on this line), over the line: at once those
  ## declared in the unit, then (with the language server ready) the server's,
  ## which also knows the procedures of nimvcl, the standard library and the
  ## other units. It goes away when the caret leaves the call.
  let ed = ide.activeCode
  if ed == nil: return false
  ide.hintsAt(ed, quiet = false)

# ------------------------------------------------------------ auto-popup

proc showsCode(ed: UnitEditor): bool = not (ed.isForm and ed.designerVisible)
  ## The code view of `ed` is the one showing.

proc onCodeEdited*(ide: IdeForm, ed: UnitEditor) =
  ## The text of the code view of `ed` changed (typing). Arms, opens or
  ## cancels the auto-popup and shows the parameter hints after `(` or `,`.
  if ed == nil: return
  let c = ed.code
  let pos = c.caretPos
  if pos.line < 0 or pos.line >= c.lineCount:
    cancelAutoComplete()
    return
  ide.lspOnEditorModified(ed, pos.line)
  let line = c.lineAt(pos.line)
  let deleted = lastSeen.ed == ed and lastSeen.line == pos.line and line.len < lastSeen.len
  lastSeen = (ed, pos.line, line.len)
  if not ide.settings.autoComplete or codepicker.isOpen() or not ed.showsCode or
     ide.activeEditor != ed:
    return
  let col = min(pos.col, line.len)
  let w = wordBefore(line, col)
  if shownFor.ed == ed and (shownFor.line != pos.line or shownFor.col != w.start or w.prefix.len == 0):
    shownFor = (nil, 0, 0)                        # another word now
  if deleted:
    cancelAutoComplete()
    return
  var src = ""
  for i in 0 .. pos.line:
    if i > 0: src.add '\n'
    src.add c.lineAt(i)
  if inCommentOrString(src, pos.line, col):
    cancelAutoComplete()
    return
  if col > 0 and line[col - 1] in {'(', ','}:
    cancelAutoComplete()
    discard ide.hintsAt(ed, quiet = true)
    return
  let t = autoCompleteTrigger(line, col, ide.settings.autoCompleteMinChars)
  if not t.trigger or (shownFor.ed == ed and shownFor.line == pos.line and shownFor.col == w.start):
    cancelAutoComplete()
    return
  if t.immediate:
    cancelAutoComplete()
    discard ide.openCompletion(ed, auto = true)
  else:
    pending = (ed, c.model.version, pos,
               getMonoTime() + initDuration(milliseconds = ide.settings.autoCompleteDelayMs))

proc flushAutoComplete*(ide: IdeForm) =
  ## From the idle hook: opens the pending auto-popup once its delay is over,
  ## if the same editor is still active with the same text and caret.
  if pending.ed == nil or getMonoTime() < pending.due: return
  let p = pending
  cancelAutoComplete()
  let ed = ide.activeCode
  if ed == nil or ed != p.ed or not ide.settings.autoComplete or codepicker.isOpen(): return
  let c = ed.code
  if c.model.version != p.version or c.caretPos != p.pos or not Control(c).focused: return
  discard ide.openCompletion(ed, auto = true)

# ------------------------------------------------------- quick open & palette

proc openQuickOpen*(ide: IdeForm, initialQuery = ""): bool {.discardable.} =
  ## Ctrl+P (Quick Open) / Shift+Ctrl+P (Command Palette, `initialQuery = ">"`):
  ## opens the quick-open dialog over the project's files, top-level symbols
  ## and enabled IDE actions, and jumps to or runs the chosen item.
  if ide.askQuickOpen == nil: return false
  ide.refreshActions()
  var files: seq[string]
  let projectDir = if ide.project != nil: ide.project.dir else: ""
  var syms: seq[(string, FileSyms)]
  var loadedProject = false
  var acts: seq[QuickActionInfo]
  for id, act in ide.acts:
    if id in {aQuickOpen, aCommandPalette}: continue
    acts.add QuickActionInfo(
      id: ord(id),
      caption: act.caption,
      hint: act.hint,
      shortcut: if act.shortcut.isSet: $act.shortcut else: "",
      enabled: act.enabled
    )
  let picked = ide.askQuickOpen(initialQuery, proc(q: string): seq[QuickOpenItem] =
    if not loadedProject and ide.project != nil and parseQuickQuery(q).mode != qmActions:
      loadedProject = true
      files = projectFiles(ide.project, fsFolder)
      syms = ide.projectUnitSyms()
    queryQuickOpen(q, files, projectDir, syms, acts))
  if not picked.ok: return false
  let item = picked.item
  case item.kind
  of qkFile:
    result = ide.jumpTo(item.file, max(item.line, 1), 1)
  of qkSymbol:
    result = ide.jumpTo(item.file, item.line + 1, item.col + 1)
  of qkAction:
    if item.actId >= ord(low(ActId)) and item.actId <= ord(high(ActId)):
      result = ide.acts[ActId(item.actId)].execute()
