## Project search commands share cancellation and worker delivery. Find posts
## matching lines to Messages. Replace reviews individual matches first.

import std/strutils
import nimvcl
import nimvcl/controls/codemodel
import ./[changebatch, lspcmds, replaceinfiles, project, findinfiles, findjob, messagespanel, uniteditor, icons, ideform, ideeditors]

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

proc searchInput*(ide: IdeForm, o: FindOptions, keepMatches = false,
                  snapshot: ReplaceSnapshot = nil): SearchInput =
  ## Only editor and project values cross the thread boundary. The worker
  ## resolves aliases, checks existence and enumerates the requested scope.
  let p = ide.project
  result = searchInput(p, o, keepMatches)
  for ed in ide.editors:
    if snapshot != nil and (ed.isExternal or (ed.project != p and not ide.isMainEditor(ed))):
      snapshot.skipReadOnly(lspFileOf(ed))
    if ed.isExternal: continue
    let i = p.findUnit(ed.unitName)
    let dirty = ed.modified and (ed.code.modified or i < 0 or not ed.isForm)
    if snapshot != nil or dirty:
      let path = if i >= 0: p.nimPathOf(p.units[i])
                 elif ed.unitName == p.name: p.mainPath
                 else: ""
      if snapshot != nil: snapshot.remember(path, ed)
      let model = ed.code.model
      if not dirty:
        result.addUnmodifiedBuffer(path, skCode)
      elif model.offsetOf(model.docEnd) > MaxFileSize:
        result.addOversizedBuffer(path, skCode)
      else:
        result.addBuffer(path, ed.code.text, skCode)
    if o.scope == fsFolder and i >= 0 and p.units[i].isForm:
      let path = p.nfmPathOf(p.units[i])
      if snapshot != nil: snapshot.remember(path, ed, form = true)
      if ed.textPending or (snapshot != nil and ed.textViewVisible):
        let model = ed.formText.model
        if model.offsetOf(model.docEnd) > MaxFileSize:
          result.addOversizedBuffer(path, skFormText)
        else:
          result.addBuffer(path, ed.formText.text, skFormText)
      elif ed.designModified:
        let form = ed.pendingFormText
        if form.len > 0: result.addBuffer(path, form, skDesign)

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
  if r.longLines > 0:
    summary.add ". " & $r.longLines & " files skipped (a line too long for a regular expression)"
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

proc reviewMatches(ide: IdeForm, o: FindOptions, r: FindResult,
                   snapshot: ReplaceSnapshot, gen: int) =
  let m = ide.messages
  m.setSearchCancel(nil)
  m.clearSearchRows()
  proc report(msg: string, icon = icInfo) =
    let text = "Replace in Files: " & msg
    m.addSearchNote(text, icon)
    ide.say text
  if r.error.len > 0:
    report(r.error, icError)
    return
  var plan: ReplacementPlan
  try:
    plan = prepareReplacements(ide.project, r, snapshot, o.scope)
  except CatchableError as e:
    report(e.msg, icError)
    return
  let review = plan.review
  if review.notice.len > 0: report(review.notice, icWarning)
  if review.files.len == 0:
    report("No changes for '" & o.text & "'.")
    return
  let approved = ide.reviewChanges != nil and ide.reviewChanges(review)
  if not m.isCurrentSearch(gen): return
  if not approved or not review.canApply:
    report("cancelled")
    return
  let batch = plan.selectedBatch()
  if ide.applyBatch(batch):
    report("Applied " & $batch.count & " changes in " & $batch.targets.len & " files.", icSuccess)
  else:
    m.addSearchNote("Replace in Files failed", icError)

proc startSearch(ide: IdeForm, o: FindOptions, replacing: bool, replacement: string) =
  if ide.project == nil: return
  let project = ide.project
  let m = ide.messages
  let gen = ide.beginFind()
  let name = if replacing: "Replace in Files" else: "Find in Files"
  m.addSearchNote("Searching for '" & o.text & "'...")
  ide.say name & ": searching..."
  let snapshot = if replacing: ReplaceSnapshot() else: nil
  proc deliver(r: FindResult) =
    if ide.project != project or not m.isCurrentSearch(gen): return
    if replacing and ide.historyDialogs > 0:
      # Review after the history dialog: applying now would change its step.
      ide.whenHistoryIdle(proc() = deliver(r))
    elif replacing: ide.reviewMatches(o, r, snapshot, gen)
    else: ide.publish(o, r)
  var input: SearchInput
  try:
    input = ide.searchInput(o, keepMatches = replacing, snapshot = snapshot)
    if replacing: input.replaceWith(replacement)
  except CatchableError as e:
    deliver(FindResult(error: e.msg))
    return
  m.setSearchCancel(proc(userInitiated: bool) =
    cancelFindJob()
    if userInitiated:
      m.clearSearchRows()
      m.addSearchNote(name & ": cancelled")
      ide.say name & ": cancelled")
  startFindJob(move input, deliver)

proc startFindInFiles*(ide: IdeForm, o: FindOptions) =
  ide.startSearch(o, false, "")

proc startReplaceInFiles*(ide: IdeForm, o: FindOptions, replacement: string) =
  ide.startSearch(o, true, replacement)

proc findInFilesCommand*(ide: IdeForm): bool {.discardable.} =
  ## Search > Find in Files...: asks, then searches. False when cancelled.
  if ide.project == nil or ide.askFindInFiles == nil: return false
  var o = ide.findOptions
  o.text = ide.suggestedText
  if not ide.askFindInFiles(o) or o.text.len == 0: return false
  ide.findOptions = o
  ide.startFindInFiles(o)
  true

proc replaceInFilesCommand*(ide: IdeForm): bool {.discardable.} =
  if ide.project == nil or ide.askReplaceInFiles == nil: return false
  var o = ide.findOptions
  o.text = ide.suggestedText
  var replacement = ide.lastReplacement
  if not ide.askReplaceInFiles(o, replacement) or o.text.len == 0: return false
  ide.findOptions = o
  ide.lastReplacement = replacement
  ide.startReplaceInFiles(o, replacement)
  true
