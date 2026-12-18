## Search > Find in Files...: the dialog is the hook `askFindInFiles`, the search
## is `findinfiles`, the result goes to the Messages window (one row per line
## found: file, line, text; a double click or F8 opens the place).

import std/strutils
import nimvcl
import nimvcl/controls/codemodel
import ./[project, findinfiles, findjob, messagespanel, uniteditor, icons, ideform, ideeditors]

proc wordAt(line: string, col: int): string =
  proc isIdent(c: char): bool = c in IdentChars
  var a = min(col, line.len)
  var b = a
  while a > 0 and isIdent(line[a - 1]): dec a
  while b < line.len and isIdent(line[b]): inc b
  line[a ..< b]

proc suggestedText(ide: IdeForm): string =
  ## What the dialog starts with: the selection, else the word at the caret,
  ## else what was searched last.
  let ed = ide.activeEditor
  if ed != nil and not (ed.isForm and ed.designerVisible):
    let c = ed.activeCode
    if c.hasSelection:
      let s = c.selectedText
      if s.len > 0 and '\n' notin s and '\r' notin s: return s
    else:
      let p = c.caretPos
      let w = wordAt(c.lineAt(p.line), p.col)
      if w.len > 0: return w
  ide.findOptions.text

proc searchInput*(ide: IdeForm, o: FindOptions, keepMatches = false): SearchInput =
  ## Only editor and project values cross the thread boundary. The worker
  ## resolves aliases, checks existence and enumerates the requested scope.
  let p = ide.project
  result = searchInput(p, o, keepMatches)
  for ed in ide.editors:
    if ed.isExternal: continue
    let i = p.findUnit(ed.unitName)
    if ed.modified and (ed.code.modified or i < 0 or not ed.isForm):
      let path = if i >= 0: p.nimPathOf(p.units[i])
                 elif ed.unitName == p.name: p.mainPath
                 else: ""
      let model = ed.code.model
      if model.offsetOf(model.docEnd) > MaxFileSize:
        result.addOversizedBuffer(path, skCode)
      else:
        result.addBuffer(path, ed.code.text, skCode)
    if o.scope == fsFolder and i >= 0 and p.units[i].isForm and ed.designModified:
      if ed.textPending:
        let model = ed.formText.model
        if model.offsetOf(model.docEnd) > MaxFileSize:
          result.addOversizedBuffer(p.nfmPathOf(p.units[i]), skFormText)
          continue
      let form = ed.pendingFormText
      # Clearing the entire text view must also mask the saved form.
      if ed.textPending or form.len > 0:
        result.addBuffer(p.nfmPathOf(p.units[i]), form,
                         if ed.textPending: skFormText else: skDesign)

proc editedText*(ide: IdeForm): TextOf =
  ## Compatibility callback for synchronous searches.
  ide.searchInput(FindOptions(scope: fsFolder)).editedText()

proc beginFind(ide: IdeForm): int =
  if ide.pnlMessages != nil: ide.showPanel(ide.pnlMessages)
  ide.messages.beginSearch()

proc publish(ide: IdeForm, o: FindOptions, r: FindResult) =
  let m = ide.messages
  m.setSearchCancel(nil)
  m.clearSearchRows()
  let what = "'" & o.text & "'"
  if r.error.len > 0:
    m.addSearchNote("Find in Files: " & r.error, icError)
    ide.say "Find in Files: " & r.error
    return
  m.addSearchNote("Find in Files: " & what & " in " & (if o.scope == fsUnits: "the units of " else: "the folder of ") &
            ide.project.name & " (" & $r.scanned & " files)", icInfo)
  m.searchBulk:
    for h in r.hits: m.addMatch(h.file, h.line, h.col, h.text)
  var summary = $r.hits.len & " lines in " & $r.files & " files"
  if r.hits.len == 0: summary = "Nothing found for " & what
  if r.truncated: summary = "The first " & $MaxHits & " lines (there are more). Narrow the search"
  if r.fileLimit: summary.add ". File limit reached (" & $MaxFiles & "). More files were omitted"
  if r.walkLimit: summary.add ". Folder traversal limit reached. Some folders were omitted"
  if r.skipped > 0: summary.add ". " & $r.skipped & " files skipped (too big, binary or unreadable)"
  if r.skippedDirs > 0: summary.add ". " & $r.skippedDirs & " unreadable folders skipped"
  m.addSearchNote(summary, if r.incomplete: icWarning elif r.hits.len > 0: icSuccess else: icInfo)
  ide.say "Find in Files: " & summary
  if r.hits.len > 0: m.selectSearch 0

proc findInFilesRun*(ide: IdeForm, o: FindOptions): FindResult =
  ## Synchronous entry point for scripts and tests.
  if ide.project == nil: return
  discard ide.beginFind()
  try:
    result = searchProject(ide.searchInput(o))
  except CatchableError as e:
    result.error = e.msg
  ide.publish(o, result)

proc startFindInFiles*(ide: IdeForm, o: FindOptions) =
  if ide.project == nil: return
  let project = ide.project
  let m = ide.messages
  let gen = ide.beginFind()
  m.addSearchNote("Searching for '" & o.text & "'...")
  ide.say "Find in Files: searching..."
  var input: SearchInput
  try:
    input = ide.searchInput(o)
  except CatchableError as e:
    ide.publish(o, FindResult(error: e.msg))
    return
  m.setSearchCancel(proc(userInitiated: bool) =
    cancelFindJob()
    if userInitiated:
      m.clearSearchRows()
      m.addSearchNote("Find in Files: cancelled")
      ide.say "Find in Files: cancelled")
  startFindJob(move input, proc(r: FindResult) =
    if ide.project == project and m.isCurrentSearch(gen):
      ide.publish(o, r))

proc findInFilesCommand*(ide: IdeForm): bool {.discardable.} =
  ## Search > Find in Files...: asks, then searches. False when cancelled.
  if ide.project == nil or ide.askFindInFiles == nil: return false
  var o = ide.findOptions
  o.text = ide.suggestedText
  if not ide.askFindInFiles(o) or o.text.len == 0: return false
  ide.findOptions = o
  ide.startFindInFiles(o)
  true
