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

import std/[os, strutils, sequtils, monotimes, times, tables, algorithm, sets]
import nimvcl
import nimvcl/dsl/props
import ./[ideconfig, nimsource, uniteditor, ideform, ideeditors, codeinsight, codepicker,
          lspproto, lspcmds, project, nimsuggest, fastsyms, findinfiles, actions, quickopen,
          occurrences, refactor, fileio, messagespanel, icons, wordindex]
from ./navhistory import NavLocation, record

proc postSuggestReply(r: sink SuggestReply) {.nimcall, gcsafe.} =
  runOnUi(r, deliverSuggestReply)

setSuggestPoster(postSuggestReply)   # nimsuggest's answers reach the UI thread

proc activeCode(ide: IdeForm): UnitEditor =
  ## The active editor when its code view is showing.
  let ed = ide.activeEditor
  if ed != nil and ed.codeShown: ed else: nil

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
  if c.detail.len > 0: c.text & "   " & c.detail
  elif c.kind == ckWord: c.text & "   [word]"
  else: c.text

func wordAtCaret(line: string, col: int): string =
  ## The full word surrounding `col` in `line` (excluded from fallback).
  let c = clamp(col, 0, line.len)
  var a = c
  while a > 0 and line[a - 1] in WordChars: dec a
  var b = c
  while b < line.len and line[b] in WordChars: inc b
  if b > a: line[a ..< b] else: ""

proc wordFallbackCandidates(ide: IdeForm, ed: UnitEditor, caretLine: int,
                            excludeWord, prefix: string): seq[Candidate] =
  ## Plain-word completion candidates collected from open editors.
  if ed == nil or ed.code == nil: return
  var others: seq[FileWordIndex]
  for other in ide.editors:
    if other != nil and other != ed and other.code != nil:
      others.add other.codeWords
  for w in queryOpenWords(ed.codeWords, others, caretLine, prefix,
                          excludeWord = excludeWord):
    result.add Candidate(text: w, kind: ckWord, detail: "[word]")

func isUnresolved(detail: string): bool =
  ## nimsuggest and nimlangserver offer the half-typed, still undeclared word
  ## itself with the type "Error Type": not a real symbol, so it must not hide
  ## the word fallback.
  detail.strip == "Error Type"

proc appendWordFallback(cands: seq[Candidate], ide: IdeForm, ed: UnitEditor,
                        caretLine: int, excludeWord, prefix: string): seq[Candidate] =
  ## Words from the open files, only when nothing else matched: plain words
  ## never crowd out the unit's own symbols.
  result = cands
  if cands.len > 0: return
  let words = wordFallbackCandidates(ide, ed, caretLine, excludeWord, prefix)
  if words.len == 0: return
  var seen = initHashSet[string]()
  for c in result: seen.incl c.text.styleKey
  for w in words:
    let k = w.text.styleKey
    if k notin seen and result.len < MaxCandidates:
      seen.incl k
      result.add w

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

type
  SymCacheEntry = object
    isModel: bool
    modelPtr: pointer
    version: int
    mtimeNs: int64
    size: int64
    syms: FileSyms

var projSymsCache: Table[string, SymCacheEntry]
  ## the declarations of a project file by its normalized path, and the stamp
  ## of the text they were read from

proc resetAutoComplete*() =
  ## Forgets everything the auto-popup remembers (a project closed), and the
  ## declarations of the project's files.
  cancelAutoComplete()
  shownFor = (nil, 0, 0)
  lastSeen = (nil, 0, 0)
  projSymsCache.clear()

proc cachedDiskSyms(file: string, mtimeNs, size: int64): FileSyms =
  ## The declarations of `file` for `(mtimeNs, size)`: cached, else read from disk.
  projSymsCache.withValue(file, e):
    if not e.isModel and e.mtimeNs == mtimeNs and e.size == size:
      return e.syms
  result = extractNimSyms(readFile(file))
  projSymsCache[file] = SymCacheEntry(isModel: false, mtimeNs: mtimeNs, size: size, syms: result)

proc editorNimFile(ed: UnitEditor): string =
  ## The normalized `.nim` path of `ed`, including the project's main program file.
  if ed == nil: return ""
  result = lspFileOf(ed)
  if result.len == 0 and ed.project != nil and not ed.isExternal and
     sameIdent(ed.unitName, ed.project.name):
    result = normalizedPath(absolutePath(ed.project.mainPath))

proc normAbsPath(path: string): string {.inline.} =
  if path.isAbsolute: path else: normalizedPath(absolutePath(path))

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
  var files = newSeqOfCap[string](p.units.len + 1)
  for u in p.units: files.add normAbsPath(p.nimPathOf(u))
  files.add normAbsPath(p.mainPath)
  result = newSeqOfCap[(string, FileSyms)](files.len)
  for file in files:
    if file == skip: continue
    let ed = openByFile.getOrDefault(file, nil)
    if ed != nil:
      result.add (file, ed.codeSymbols)
    else:
      try:
        let info = getFileInfo(file)
        let mtimeNs = toUnix(info.lastWriteTime) * 1_000_000_000 + info.lastWriteTime.nanosecond
        result.add (file, cachedDiskSyms(file, mtimeNs, info.size))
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
  let infos = componentInfos(ed, w.qualifier)
  let others = ide.otherUnitSyms(ed).symsOnly
  # After a dot the source is unchanged. For a partial word the pool must
  # still be based on the text without that word, so it cannot offer itself.
  var pool = if start == pos: candidatePoolAt(ed.codeSymbols, pos.line, w, infos, others)
             else: candidatePoolAt(withoutRange(c, start, pos), pos.line, w, infos, others)
  var cands = rank(pool, w.prefix)
  shownFor = (ed, start.line, start.col)        # whatever happens, not again by itself
  let hasLsp = lspReady()
  let viaSuggest = not auto and ide.suggestFallback()
  let excludeWord = wordAtCaret(c.lineAt(pos.line), pos.col)
  var useWordFallback = not hasLsp and not viaSuggest
  if useWordFallback:
    cands = appendWordFallback(cands, ide, ed, pos.line, excludeWord, w.prefix)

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
        if useWordFallback:
          let cp = c.caretPos
          let excl = if cp.line < c.lineCount: wordAtCaret(c.lineAt(cp.line), cp.col) else: prefix
          cands = appendWordFallback(cands, ide, ed, cp.line, excl, prefix)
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
          if it.signature.isUnresolved: continue
          extra.add Candidate(text: shortName(it.name), kind: ckLsp, detail: it.signature)
        onDone(extra),
      ide.suggestOptions)

  proc openWordFallback(noMatchMsg: string) =
    if ide.activeEditor != ed or codepicker.isOpen(): return
    let (ok, prefix) = typed()
    if not ok: return
    let cp = c.caretPos
    let excl = if cp.line < c.lineCount: wordAtCaret(c.lineAt(cp.line), cp.col) else: prefix
    useWordFallback = true
    cands = appendWordFallback(@[], ide, ed, cp.line, excl, prefix)
    if cands.len == 0:
      if not auto and noMatchMsg.len > 0: ide.say noMatchMsg
    else:
      discard show()

  if cands.len == 0:
    if hasLsp:
      ide.lspSyncEditorNow(ed)
      let asked = lspRequestCompletion(lspFileOf(ed), pos.line, utf8ColToUtf16(c.lineAt(pos.line), pos.col),
        proc(items: seq[LspCompletion]) =
          if ide.activeEditor != ed or codepicker.isOpen(): return
          let (ok, prefix) = typed()
          if not ok: return
          var extra: seq[Candidate]
          for it in items:
            if it.detail.isUnresolved: continue
            let t = if it.label.len > 0: it.label else: it.insertText
            extra.add Candidate(text: t, kind: ckLsp, detail: it.detail)
          if extra.len > 0:
            pool = mergeLspCandidates(pool, extra)
            cands = rank(pool, prefix)
          if cands.len > 0: discard show()
          else: openWordFallback("No code completion for '" & prefix & "'"))
      if asked: return true
      openWordFallback("No code completion for '" & w.prefix & "'")
      return cands.len > 0
    if viaSuggest:
      # nothing in the unit: the list opens with nimsuggest's answer, if the
      # caret is still in the word and no other list opened meanwhile
      let asked = suggestItems(proc(extra: seq[Candidate]) =
        if ide.activeEditor != ed or codepicker.isOpen(): return
        let (ok, prefix) = typed()
        if not ok: return
        pool = mergeLspCandidates(pool, extra)
        cands = rank(pool, prefix)
        if cands.len == 0:
          openWordFallback(suggestFailed("No code completion for '" & prefix & "'"))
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
  if shown and (hasLsp or viaSuggest):
    # the server's (or nimsuggest's) names join the list when they come, if it
    # is still this list
    let serial = pickerSerial()
    proc merge(extra: seq[Candidate]) =
      if not codepicker.isOpen() or pickerSerial() != serial or
         ide.activeEditor != ed: return
      let (ok, prefix) = typed()
      if not ok: return
      if extra.len > 0:
        pool = mergeLspCandidates(pool, extra)
        cands = rank(pool, prefix)
        updateRows(cands.map(rowOf))
      else:
        let cp = c.caretPos
        let excl = if cp.line < c.lineCount: wordAtCaret(c.lineAt(cp.line), cp.col) else: prefix
        useWordFallback = true
        let updated = appendWordFallback(rank(pool, prefix), ide, ed, cp.line, excl, prefix)
        if updated.len > cands.len:
          cands = updated
          updateRows(cands.map(rowOf))
    if hasLsp:
      ide.lspSyncEditorNow(ed)
      lspRequestCompletion(lspFileOf(ed), pos.line, utf8ColToUtf16(c.lineAt(pos.line), pos.col),
        proc(items: seq[LspCompletion]) =
          var extra: seq[Candidate]
          for it in items:
            if it.detail.isUnresolved: continue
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

proc navLocOf(ed: UnitEditor): NavLocation =
  ## The caret of `ed` as a navigation-history entry (no file: nothing to record).
  let f = editorNimFile(ed)
  if f.len == 0 or ed.code == nil: return
  let p = ed.code.caretPos
  NavLocation(file: f, line: p.line, col: p.col)

proc pushNav(ide: IdeForm, loc: NavLocation) =
  ## Records `loc` for Navigate Back / Forward, unless that is what is jumping.
  if not ide.navSuppress and loc.file.len > 0: ide.navHistory.record(loc)

proc jumpToFile(ide: IdeForm, file: string, line0: int, colOf: proc(text: string): int) =
  ## Opens the unit of `file` with the caret on 0-based `line0`, at the byte
  ## column `colOf` gives for the text of that line; a file outside the
  ## project (nimvcl, the standard library) opens as a read-only tab. Only when
  ## that file is not there or cannot be opened is the place named in the
  ## status bar. The place jumped from and the one landed on are recorded for
  ## Navigate Back / Forward.
  let file = normalizedPath(file)
  let name = ide.unitOfFile(file)
  let origin = navLocOf(ide.activeCode)
  var ed = if name.len > 0: ide.openUnit(name) else: nil
  if ed == nil and name.len == 0 and fileExists(file): ed = ide.openExternalFile(file)
  if ed == nil:
    ide.say "Declared in " & file & " line " & $(line0 + 1)
    return
  let text = if line0 >= 0 and line0 < ed.code.lineCount: ed.code.lineAt(line0) else: ""
  ed.gotoLine(line0 + 1, colOf(text) + 1)
  ide.activeControl = ed.code
  ide.pushNav origin
  ide.pushNav navLocOf(ed)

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
    let loc = findLocalDefinition(file, ed.codeSymbols, line[a ..< b], pos.line,
                                  (if w.dotted: w.qualifier else: ""), ide.otherUnitSyms(ed))
    if not loc.found:
      ide.say "Language server is not ready"
      return false
    if loc.file == file:
      let origin = navLocOf(ed)
      ed.gotoLine(loc.line + 1, loc.col + 1)
      ide.activeControl = ed.code
      ide.pushNav origin
      ide.pushNav navLocOf(ed)
    else:
      ide.jumpToFile(loc.file, loc.line, proc(text: string): int = min(loc.col, text.len))
    return true
  if result: ide.say "Looking for the declaration..."

# ------------------------------------------------- find usages & rename

type LineCache = Table[string, seq[string]]
  ## The lines of files by normalized path (the text of an open editor, else the file).

proc linesOf(ide: IdeForm, cache: var LineCache, file: string): seq[string] =
  ## The lines of `file`: those of an open editor, else of the file on disk
  ## (none when it cannot be read).
  let key = canonicalPath(file)
  if key in cache: return cache[key]
  var text = ""
  var found = false
  for e in ide.editors:
    if e.code != nil:
      let ef = editorNimFile(e)
      if ef.len > 0 and cmpPaths(canonicalPath(ef), key) == 0:
        text = e.code.text
        found = true
        break
  if not found:
    try: text = readFile(file)
    except IOError, OSError: discard
  result = text.splitLines
  cache[key] = result

proc collectProjectFiles(ide: IdeForm): seq[(string, string)] =
  ## `(file, text)` of every `.nim` the project has: the live text of the open
  ## editors, the others from disk (unreadable ones are left out). The active
  ## editor is there even when no project is open.
  var seen = initTable[string, bool]()
  for e in ide.editors:
    if e.isExternal: continue
    let f = editorNimFile(e)
    if f.len > 0 and f notin seen:
      seen[f] = true
      result.add (f, e.code.text)
  let act = ide.activeEditor
  let af = editorNimFile(act)
  if af.len > 0 and af notin seen:
    seen[af] = true
    result.add (af, act.code.text)
  let p = ide.project
  if p == nil: return
  var files: seq[string]
  for u in p.units: files.add normalizedPath(absolutePath(p.nimPathOf(u)))
  files.add normalizedPath(absolutePath(p.mainPath))
  for f in files:
    if f in seen: continue
    seen[f] = true
    try: result.add (f, readFile(f))
    except IOError, OSError: discard

proc showUsagesInMessages(ide: IdeForm, gen: int, name: string, hits: seq[RefHit], sourceLabel: string) =
  ## Lists the usages in the Search page of Messages (a double click or F8 jumps
  ## to one). A reply of an older search (`gen`) is dropped.
  let m = ide.messages
  if not m.isCurrentSearch(gen): return
  if ide.pnlMessages != nil: ide.showPanel(ide.pnlMessages)
  m.showSearchResults()
  m.addSearchNote("Usages of '" & name & "' (" & sourceLabel & ")", icInfo)
  m.searchBulk:
    for h in hits: m.addMatch(h.file, h.line + 1, h.col + 1, h.lineText)
  let summary = if hits.len > 0: $hits.len & " usages found"
                else: "No usages found for '" & name & "'"
  m.addSearchNote(summary, if hits.len > 0: icSuccess else: icInfo)
  if hits.len > 0: m.selectSearch 0
  ide.say "Find Usages: " & summary

proc hitsOfLocations(ide: IdeForm, locs: seq[LspLocation], name: string): seq[RefHit] =
  ## The language server's references as hits (UTF-16 columns made byte columns).
  var cache: LineCache
  for loc in locs:
    let file = normalizedPath(loc.file)
    let lines = ide.linesOf(cache, file)
    let text = if loc.line >= 0 and loc.line < lines.len: lines[loc.line] else: ""
    let col = utf16ColToUtf8(text, loc.col)
    result.add RefHit(file: file, line: loc.line, col: col, endCol: col + name.len, lineText: text)

proc hitsOfSuggestions(ide: IdeForm, items: seq[SuggestItem], name: string): seq[RefHit] =
  ## nimsuggest's usages as hits (1-based line, 0-based byte column).
  var cache: LineCache
  for it in items:
    let file = normalizedPath(it.file)
    let lines = ide.linesOf(cache, file)
    let line0 = it.line - 1
    let text = if line0 >= 0 and line0 < lines.len: lines[line0] else: ""
    result.add RefHit(file: file, line: line0, col: it.col, endCol: it.col + name.len, lineText: text)

proc findUsages*(ide: IdeForm): bool {.discardable.} =
  ## Search > Find Usages (Shift+F7): lists every use of the identifier at the
  ## caret in the Search page of Messages. The language server answers (nimsuggest while it is not
  ## ready); when neither can or has nothing, the identifier's occurrences in
  ## the project's files are listed (a lexer-aware search, at once).
  let ed = ide.activeCode
  if ed == nil: return false
  let c = ed.code
  let pos = c.caretPos
  let id = identAt(c.text, pos.line, pos.col)
  if not id.ok:
    ide.say "Place the caret on an identifier first"
    return false
  let name = id.name
  let file = lspFileOf(ed)
  let gen = ide.messages.requestSearch()     # a reply of an older request is dropped

  proc local(label: string) =
    ide.showUsagesInMessages(gen, name, findProjectReferences(ide.collectProjectFiles(), name), label)

  if lspReady() and file.len > 0:
    ide.lspSyncEditorNow(ed)
    lspRequestReferences(file, pos.line, utf8ColToUtf16(c.lineAt(pos.line), pos.col), true,
      proc(locs: seq[LspLocation]) =
        if locs.len > 0: ide.showUsagesInMessages(gen, name, ide.hitsOfLocations(locs, name), "language server")
        else: local("local"))
    ide.say "Finding usages of '" & name & "'..."
    return true
  if ide.suggestFallback() and file.len > 0:
    let asked = suggestUsages(ide.project.mainPath, file, pos.line + 1, pos.col, dirtyTextOf(ed),
      proc(items: seq[SuggestItem]) =
        if items.len > 0: ide.showUsagesInMessages(gen, name, ide.hitsOfSuggestions(items, name), "nimsuggest")
        else: local("local"),
      ide.suggestOptions)
    if asked:
      ide.say "Finding usages of '" & name & "'..."
      return true
  local("local")
  true

proc editorVersions(ide: IdeForm): Table[string, int] =
  ## The text version of every project editor, by canonical file: what a
  ## language server's rename was planned against.
  for e in ide.editors:
    if e.isExternal: continue
    let f = editorNimFile(e)
    if f.len > 0 and canonicalPath(f) notin result:
      result[canonicalPath(f)] = e.code.model.version

proc applyRenamePlans*(ide: IdeForm, plans: seq[FileRenamePlan], oldName, newName: string,
                       versions = initTable[string, int](),
                       writeClosed: proc(path, text: string) = writeFileAtomic): tuple[files, edits: int] =
  ## Applies the rename edits all or nothing. First every target is checked:
  ## an open editor must be writable and, when `versions` has it, still at
  ## that text version; a closed file must be a unit of the project, readable
  ## and writable; every edit must still cover `oldName` (`prepareRenameEdits`).
  ## One failed check applies nothing. Then the closed files are written
  ## (a failed write restores the ones already written) and last the open
  ## editors are edited, one undo step each. Undo covers the editors only,
  ## and the message says how many files were saved on disk.
  type Target = object
    file: string
    ed: UnitEditor
    src: string
    edits: seq[TextEditSpan]
  var open = initTable[string, UnitEditor]()
  for e in ide.editors:
    if e.isExternal: continue
    let f = editorNimFile(e)
    if f.len > 0 and canonicalPath(f) notin open: open[canonicalPath(f)] = e
  # one target per file (a server may list a file twice)
  var order: seq[string]
  var merged = initTable[string, FileRenamePlan]()
  for plan in plans:
    if plan.edits.len == 0 or plan.file.len == 0: continue
    let key = canonicalPath(plan.file)
    if key notin merged:
      order.add key
      merged[key] = FileRenamePlan(file: plan.file)
    merged[key].edits.add plan.edits

  proc refuse(why: string): tuple[files, edits: int] =
    ide.say "Rename not applied: " & why
    (0, 0)

  var targets: seq[Target]
  for key in order:
    let plan = merged[key]
    let name = extractFilename(plan.file)
    var t = Target(file: key, ed: open.getOrDefault(key, nil))
    if versions.len > 0 and (key in versions) != (t.ed != nil):
      return refuse(name & " was opened or closed since the rename was planned")
    if t.ed != nil:
      if t.ed.code.readOnly: return refuse(name & " is read-only")
      if key in versions and versions[key] != t.ed.code.model.version:
        return refuse(name & " changed since the rename was planned")
      t.src = t.ed.code.text
    elif ide.unitOfFile(plan.file).len > 0:
      try:
        t.src = readFile(plan.file)
        if fpUserWrite notin getFilePermissions(plan.file):
          return refuse(name & " is not writable")
      except IOError, OSError:
        return refuse(name & " cannot be read")
    else:
      return refuse(name & " is not a unit of the project")
    let checked = prepareRenameEdits(t.src, plan.edits, oldName)
    if not checked.ok: return refuse(name & ": " & checked.err)
    t.edits = checked.edits
    targets.add t

  # the closed files first: they are the ones that can fail
  var written: seq[Target]
  var saved = 0
  for t in targets:
    if t.ed != nil: continue
    let updated = applyTextEdits(t.src, t.edits)
    if updated == t.src: continue
    try:
      if readFile(t.file) != t.src:
        raise newException(IOError, "file changed during rename")
      writeClosed(t.file, updated)
      written.add t
      inc saved
      inc result.files
      result.edits += t.edits.len
    except CatchableError:
      var lost: seq[string]
      for i in countdown(written.high, 0):
        try:
          let w = written[i]
          if readFile(w.file) == applyTextEdits(w.src, w.edits):
            writeFileAtomic(w.file, w.src)
          else: lost.add extractFilename(w.file)
        except CatchableError: lost.add extractFilename(written[i].file)
      var msg = "Rename not applied: " & extractFilename(t.file) & " could not be written (" &
                getCurrentExceptionMsg() & ")"
      if lost.len > 0: msg.add "; could not restore " & lost.join(", ") & " - check them on disk"
      elif written.len > 0: msg.add "; the files already written were restored"
      ide.fail msg
      return (0, 0)

  for t in targets:
    if t.ed == nil: continue
    let c = t.ed.code
    c.beginUndoGroup()
    try:
      for e in t.edits:   # last first: earlier positions stay valid
        c.replaceRange((e.line, e.col), (e.endLine, e.endCol), e.newText)
    finally:
      c.endUndoGroup()
    inc result.files
    result.edits += t.edits.len
  ide.actionsDirty = true
  ide.updateTabs()
  var msg = "Renamed '" & oldName & "' to '" & newName & "' (" & $result.edits & " edits in " &
            $result.files & " files)"
  if saved > 0:
    msg.add "; " & $saved & " closed " & (if saved == 1: "file was" else: "files were") &
            " saved on disk and Undo does not revert " & (if saved == 1: "it" else: "them")
  ide.say msg

proc renameSymbol*(ide: IdeForm): bool {.discardable.} =
  ## Edit > Rename Symbol (F2): asks for the new name of the identifier at the
  ## caret and renames it in the project. The language server plans the edits
  ## (applied all or nothing, `applyRenamePlans`). Without it (or when it finds
  ## nothing) only a rename that the text proves is made (`planRenameFallback`:
  ## a local or parameter); otherwise nothing changes
  ## and the usages are listed in Messages to review.
  let ed = ide.activeCode
  if ed == nil or ed.isExternal or ed.code.readOnly: return false
  let c = ed.code
  let pos = c.caretPos
  let id = identAt(c.text, pos.line, pos.col)
  if not id.ok:
    ide.say "Place the caret on an identifier to rename"
    return false
  let oldName = id.name
  var newName = oldName
  if ide.askRename == nil or not ide.askRename(oldName, newName): return false
  newName = newName.strip
  if newName == oldName: return false
  if not isValidNimIdent(newName):
    ide.fail "'" & newName & "' is not a valid Nim identifier"
    return false
  let activeFile = editorNimFile(ed)
  if activeFile.len == 0:
    ide.say "Cannot rename in this file"
    return false
  let version = c.model.version
  let versions = ide.editorVersions()

  proc runFallbackRename(): bool =
    if ide.editors.find(ed) < 0 or c.model.version != version or ide.activeCode != ed:
      ide.say "Rename cancelled: the text changed"
      return false
    if ed.isForm:
      for (comp, _) in ed.componentTree:
        if comp.name.len > 0 and sameIdent(comp.name, oldName):
          ide.say "Rename form components in the Object Inspector"
          return false
    let plan = planRenameFallback(activeFile, c.text, pos.line, pos.col, newName)
    if plan.ambiguous:
      let projectFiles = ide.collectProjectFiles()
      ide.showUsagesInMessages(ide.messages.requestSearch(), oldName,
                               findProjectReferences(projectFiles, oldName), "local; not renamed")
      ide.say "Rename not applied: " & plan.err &
              ". Review the usages in Messages, or rename with the language server"
      return false
    if not plan.ok:
      ide.say plan.err
      return false
    ide.applyRenamePlans(plan.plans, oldName, newName, versions).edits > 0

  let file = lspFileOf(ed)
  if lspReady() and file.len > 0:
    ide.lspSyncEditorNow(ed)
    lspRequestRename(file, pos.line, utf8ColToUtf16(c.lineAt(pos.line), pos.col), newName,
      proc(we: LspWorkspaceEdit) =
        let err = lspLastRenameError()
        if err.len > 0:
          ide.say "Cannot rename '" & oldName & "': " & err
          return
        if ide.editors.find(ed) < 0 or c.model.version != version:
          ide.say "Rename cancelled: the text changed"
          return
        if we.files.len == 0:
          discard runFallbackRename()
          return
        var plans: seq[FileRenamePlan]
        var cache: LineCache
        for fe in we.files:
          let f = normalizedPath(fe.file)
          let lines = ide.linesOf(cache, f)
          proc lineAt(i: int): string = (if i >= 0 and i < lines.len: lines[i] else: "")
          var plan = FileRenamePlan(file: f)
          for e in fe.edits:
            plan.edits.add TextEditSpan(
              line: e.line, col: utf16ColToUtf8(lineAt(e.line), e.col),
              endLine: e.endLine, endCol: utf16ColToUtf8(lineAt(e.endLine), e.endCol),
              newText: e.newText)
          plans.add plan
        discard ide.applyRenamePlans(plans, oldName, newName, versions))
    ide.say "Renaming '" & oldName & "'..."
    return true
  runFallbackRename()

proc applyRefactorPlan(ide: IdeForm, ed: UnitEditor, plan: RefactorPlan): bool =
  if not plan.ok or plan.edits.len == 0:
    if plan.err.len > 0: ide.say plan.err
    return false
  var sorted = plan.edits
  sorted.sort(proc(a, b: TextEditSpan): int =
    result = cmp(b.line, a.line)
    if result == 0: result = cmp(b.col, a.col)
    if result == 0: result = cmp(b.endLine, a.endLine)
    if result == 0: result = cmp(b.endCol, a.endCol))
  let c = ed.code
  c.beginUndoGroup()
  try:
    for e in sorted:
      c.replaceRange((e.line, e.col), (e.endLine, e.endCol), e.newText)
    let cl = clamp(plan.caretLine, 0, max(c.lineCount - 1, 0))
    c.caretPos = (cl, clamp(plan.caretCol, 0, c.lineAt(cl).len))
  finally:
    c.endUndoGroup()
  ide.actionsDirty = true
  ide.updateTabs()
  true

proc introduceVariable*(ide: IdeForm): bool {.discardable.} =
  ## Edit > Introduce Variable (Shift+Ctrl+V): extracts the selected expression
  ## into a local `let` variable in one undo step.
  let ed = ide.activeCode
  if ed == nil or ed.isExternal or ed.code.readOnly: return false
  let c = ed.code
  if not c.hasSelection:
    ide.say "Select an expression to introduce as a variable"
    return false
  let sel = c.selection
  let a = min(sel.anchor, sel.caret)
  let b = max(sel.anchor, sel.caret)
  if a.line != b.line:
    ide.say "Select a single-line expression to introduce as a variable"
    return false
  var name = "value"
  if ide.askText == nil or not ide.askText("Introduce Variable", "Variable name:", name):
    return false
  name = name.strip
  let plan = planIntroduceVariable(c.text, a.line, a.col, b.line, b.col, name)
  if not plan.ok:
    ide.fail plan.err
    return false
  result = ide.applyRefactorPlan(ed, plan)
  if result: ide.say "Introduced variable '" & name & "'"

proc extractProc*(ide: IdeForm): bool {.discardable.} =
  ## Edit > Extract Proc (Shift+Ctrl+M): extracts the selected statements into a
  ## new procedure with inferred parameters in one undo step.
  let ed = ide.activeCode
  if ed == nil or ed.isExternal or ed.code.readOnly: return false
  let c = ed.code
  if not c.hasSelection:
    ide.say "Select one or more statements to extract into a proc"
    return false
  let sel = c.selection
  let a = min(sel.anchor, sel.caret)
  let b = max(sel.anchor, sel.caret)
  var name = "extractedProc"
  if ide.askText == nil or not ide.askText("Extract Proc", "Procedure name:", name):
    return false
  name = name.strip
  let indentUnit = if c.insertSpaces: ' '.repeat(c.tabWidth) else: "\t"
  let plan = planExtractProc(c.text, a.line, a.col, b.line, b.col, name, indentUnit)
  if not plan.ok:
    ide.fail plan.err
    return false
  result = ide.applyRefactorPlan(ed, plan)
  if result: ide.say "Extracted proc '" & name & "'"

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
  let sigs = signaturesOfAt(c.text, name, ed.codeSymbols, ide.otherUnitSyms(ed).symsOnly).mapIt(it.text)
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

proc showsCode(ed: UnitEditor): bool = ed.codeShown
  ## The code view of `ed` is the one showing.

proc inCommentOrString(c: CodeEdit, pos: CodePos): bool =
  let h = c.highlighter
  if h == nil: return inCommentOrString(c.text, pos.line, pos.col)
  h.inCommentOrString(h.stateAtLineStart(pos.line), c.lineAt(pos.line), pos.col)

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
  if col > 0 and line[col - 1] in {'(', ','}:
    cancelAutoComplete()
    if not c.inCommentOrString(pos):
      discard ide.hintsAt(ed, quiet = true)
    return
  let t = autoCompleteTrigger(line, col, ide.settings.autoCompleteMinChars)
  if not t.trigger or (shownFor.ed == ed and shownFor.line == pos.line and shownFor.col == w.start):
    cancelAutoComplete()
    return
  if t.immediate:
    cancelAutoComplete()
    if not c.inCommentOrString(pos):
      discard ide.openCompletion(ed, auto = true)
  else:
    # Check lexical context only if this pending word survives the delay.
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
  if not c.inCommentOrString(p.pos):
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
  var loadedFiles = false
  var loadedSyms = false
  var acts: seq[QuickActionInfo]
  let activeEd = ide.activeEditor
  let activeFile = editorNimFile(activeEd)
  var activeSyms: FileSyms      # the `#` query's declarations, taken when first needed
  var activeSymsLoaded = false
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
    let parsed = parseQuickQuery(q)
    let mode = parsed.mode
    if ide.project != nil:
      if not loadedFiles and mode == qmAll:
        loadedFiles = true
        files = projectFiles(ide.project, fsFolder)
      if not loadedSyms and (mode == qmSymbols or
          (mode == qmAll and parsed.text.len >= 2 and parsed.line == 0)):
        loadedSyms = true
        syms = ide.projectUnitSyms()
    if mode == qmFileSymbols and not activeSymsLoaded:
      activeSymsLoaded = true
      if activeEd != nil and activeFile.len > 0: activeSyms = extractNimSyms(activeEd.code.text)
    queryQuickOpen(q, files, projectDir, syms, acts,
                   activeFile = activeFile, activeSyms = activeSyms))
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
