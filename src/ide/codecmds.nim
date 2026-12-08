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

import std/[os, strutils, sequtils]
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

proc completeCode*(ide: IdeForm): bool {.discardable.} =
  ## Ctrl+Space: the candidates for the word before the caret. One candidate
  ## other than the word itself is inserted at once, otherwise they are listed (narrowed while typing; Enter or Tab
  ## picks). False when there is nothing to offer.
  let ed = ide.activeCode
  if ed == nil: return false
  let c = ed.code
  let pos = c.caretPos
  let w = wordBefore(c.lineAt(pos.line), pos.col)
  let start: CodePos = (pos.line, w.start)
  let src = withoutRange(c, start, pos)        # the word being typed is not a name of the unit
  let infos = componentInfos(ed, w.qualifier)
  var pool = candidatePool(src, w, infos)       # built once; typing only re-ranks it
  var cands = rank(pool, w.prefix)
  if cands.len == 0:
    ide.say "No code completion for '" & w.prefix & "'"
    return false
  if cands.len == 1 and cands[0].text != w.prefix:
    c.replaceRange(start, pos, cands[0].text)
    return true
  let shown = showPicker(ide, c, start, cands.map(rowOf),
    refilter = proc(prefix: string): seq[string] =
      cands = rank(pool, prefix)
      cands.map(rowOf),
    accept = proc(row: int, a, b: CodePos) =
      if row in 0 ..< cands.len: c.replaceRange(a, b, cands[row].text))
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
  true

proc jumpToLocation(ide: IdeForm, loc: LspLocation) =
  ## Opens the unit of `loc` with the caret there; a place outside the
  ## project is only named in the status bar.
  let file = normalizedPath(loc.file)
  let name = ide.unitOfFile(file)
  let ed = if name.len > 0: ide.openUnit(name) else: nil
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

proc parameterHints*(ide: IdeForm): bool {.discardable.} =
  ## Shift+Ctrl+Space: the parameters of the procedure of the unit that is
  ## called at the caret (the call must be on this line), over the line. It
  ## goes away when the caret leaves the call.
  let ed = ide.activeCode
  if ed == nil: return false
  let c = ed.code
  let pos = c.caretPos
  let (name, _) = callAt(c.lineAt(pos.line), pos.col)
  if name.len == 0:
    hideTip()
    ide.say "No call at the caret"
    return false
  let sigs = signaturesOf(c.text, name)
  if sigs.len == 0:
    hideTip()
    ide.say "No parameter list for '" & name & "' in this unit"
    return false
  showTip(ide, c, pos, sigs.mapIt(it.text).join("    "), name)
