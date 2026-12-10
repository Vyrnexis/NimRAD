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
## Auto-popup (settings `autoComplete`, `autoCompleteDelayMs`,
## `autoCompleteMinChars`): `onCodeEdited` is told of every change of a code
## view; right after `ident.` the list opens at once, after a word of
## `autoCompleteMinChars` it opens when the typing pauses (`flushAutoComplete`,
## from the idle hook), after `(` or `,` the parameter hints show. Never in a
## comment or a string, never on deleting, and once a list was shown for a word
## (picked or dismissed) not again for that word. Such a list inserts nothing
## by itself and does not take the Enter of the line (`codepicker` `autoMode`);
## a miss is silent.

import std/[os, strutils, sequtils, monotimes, times]
import nimvcl
import nimvcl/dsl/props
import ./[ideconfig, nimsource, uniteditor, ideform, ideeditors, codeinsight, codepicker,
          lspproto, lspcmds]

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

proc resetAutoComplete*() =
  ## Forgets everything the auto-popup remembers (a project closed).
  cancelAutoComplete()
  shownFor = (nil, 0, 0)
  lastSeen = (nil, 0, 0)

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
  var pool = candidatePool(src, w, infos)       # built once; typing only re-ranks it
  var cands = rank(pool, w.prefix)
  shownFor = (ed, start.line, start.col)        # whatever happens, not again by itself
  if cands.len == 0:
    if not auto: ide.say "No code completion for '" & w.prefix & "'"
    return false
  if not auto and cands.len == 1 and cands[0].text != w.prefix:
    c.replaceRange(start, pos, cands[0].text)
    return true
  if auto and cands.len == 1 and w.prefix.len > 0 and cands[0].text.sameIdent(w.prefix):
    return false                                # the word is complete already
  let shown = showPicker(ide, c, start, cands.map(rowOf),
    refilter = proc(prefix: string): seq[string] =
      cands = rank(pool, prefix)
      cands.map(rowOf),
    accept = proc(row: int, a, b: CodePos) =
      if row in 0 ..< cands.len: c.replaceRange(a, b, cands[row].text),
    autoMode = auto)
  if shown and lspReady():
    # the server's names join the list when they come, if it is still this list
    let serial = pickerSerial()
    ide.lspSyncEditorNow(ed)
    lspRequestCompletion(lspFileOf(ed), pos.line, utf8ColToUtf16(c.lineAt(pos.line), pos.col),
      proc(items: seq[LspCompletion]) =
        if items.len == 0 or not codepicker.isOpen() or pickerSerial() != serial or
           ide.activeEditor != ed: return
        var extra: seq[Candidate]
        for it in items:
          let t = if it.label.len > 0: it.label else: it.insertText
          extra.add Candidate(text: t, kind: ckLsp, detail: it.detail)
        pool = mergeLspCandidates(pool, extra)
        let cp = c.caretPos
        if cp.line != start.line or cp.col < start.col: return
        let l = c.lineAt(cp.line)
        cands = rank(pool, l[min(start.col, l.len) ..< min(cp.col, l.len)])
        updateRows(cands.map(rowOf)))
  if auto: shown else: true

proc completeCode*(ide: IdeForm): bool {.discardable.} =
  ## Ctrl+Space: the candidates for the word before the caret. One candidate
  ## other than the word itself is inserted at once, otherwise they are listed (narrowed while typing; Enter or Tab
  ## picks). False when there is nothing to offer.
  cancelAutoComplete()
  let ed = ide.activeCode
  if ed == nil: return false
  ide.openCompletion(ed, auto = false)

proc jumpToLocation*(ide: IdeForm, loc: LspLocation) =
  ## Opens the unit of `loc` with the caret there; a file outside the project
  ## (nimvcl, the standard library) opens as a read-only tab. Only when that
  ## file is not there or cannot be opened is the place named in the status bar.
  let file = normalizedPath(loc.file)
  let name = ide.unitOfFile(file)
  var ed = if name.len > 0: ide.openUnit(name) else: nil
  if ed == nil and name.len == 0 and fileExists(file): ed = ide.openExternalFile(file)
  if ed == nil:
    ide.say "Declared in " & file & " line " & $(loc.line + 1)
    return
  let text = if loc.line >= 0 and loc.line < ed.code.lineCount: ed.code.lineAt(loc.line) else: ""
  ed.gotoLine(loc.line + 1, utf16ColToUtf8(text, loc.col) + 1)
  ide.activeControl = ed.code

proc gotoDefinition*(ide: IdeForm): bool {.discardable.} =
  ## Search > Go to Definition: asks the language server where the identifier
  ## at the caret is declared and jumps there when it answers. False (and said)
  ## when there is no code view or the server is not ready.
  let ed = ide.activeCode
  if ed == nil: return false
  if not lspReady():
    ide.say "Language server is not ready"
    return false
  ide.lspSyncEditorNow(ed)
  let c = ed.code
  let pos = c.caretPos
  result = lspRequestDefinition(lspFileOf(ed), pos.line,
    utf8ColToUtf16(c.lineAt(pos.line), pos.col),
    proc(locs: seq[LspLocation]) =
      if locs.len == 0: ide.say "No declaration found"
      else: ide.jumpToLocation(locs[0]))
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
  ## `(` or `,`): a miss is not said and leaves the tip as it is.
  let c = ed.code
  let pos = c.caretPos
  let (name, _) = callAt(c.lineAt(pos.line), pos.col)
  if name.len == 0:
    if quiet: return false
    hideTip()
    ide.say "No call at the caret"
    return false
  let sigs = signaturesOf(c.text, name).mapIt(it.text)
  if sigs.len > 0:
    ide.showSignatures(c, pos, sigs, name)
  else:
    if not (quiet and tipOpen() and tipKey() == name): hideTip()
    if not lspReady():
      if not quiet: ide.say "No parameter list for '" & name & "' in this unit"
      return false
  if lspReady():
    let file = lspFileOf(ed)
    if file.len == 0: return sigs.len > 0
    ide.lspSyncEditorNow(ed)
    let shownLocal = sigs.len > 0
    lspRequestSignatureHelp(file, pos.line, utf8ColToUtf16(c.lineAt(pos.line), pos.col),
      proc(labels: seq[string]) =
        if ide.activeCode != ed: return
        let cp = c.caretPos
        if cp.line != pos.line or cp.line >= c.lineCount or
           callAt(c.lineAt(cp.line), cp.col).name != name: return
        if labels.len == 0:
          if not shownLocal and not quiet: ide.say "No parameter list for '" & name & "'"
          return
        if shownLocal and not (tipOpen() and tipKey() == name): return   # closed meanwhile
        var uniq: seq[string]
        for l in labels:
          if l notin uniq: uniq.add l
        ide.showSignatures(c, pos, uniq, name))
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
