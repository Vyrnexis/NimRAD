## Search > Find in Files...: the dialog is the hook `askFindInFiles`, the search
## is `findinfiles`, the result goes to the Messages window (one row per line
## found: file, line, text; a double click or F8 opens the place).

import std/[os, strutils, tables]
import nimvcl
import ./[project, findinfiles, messagespanel, uniteditor, icons, ideform, ideeditors]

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

proc editedText(ide: IdeForm): TextOf =
  ## The text of a unit that has unsaved edits is what is searched, not the file.
  let p = ide.project
  var edited = initTable[string, string]()
  for ed in ide.editors:
    if not ed.modified: continue
    let i = p.findUnit(ed.unitName)
    let path = if i >= 0: p.nimPathOf(p.units[i])
               elif ed.unitName == p.name: p.mainPath
               else: ""
    if path.len > 0:
      let txt = ed.code.text
      edited[normalizedPath(absolutePath(path))] = txt
      try:
        let real = expandFilename(path)
        if real notin edited: edited[real] = txt
      except OSError: discard
  if edited.len == 0: return nil
  result = proc(file: string, text: var string): bool =
    if file.len == 0: return false
    let norm = normalizedPath(absolutePath(file))
    if norm in edited:
      text = edited[norm]
      return true
    try:
      let real = expandFilename(file)
      if real in edited:
        text = edited[real]
        return true
    except OSError: discard

proc findInFilesRun*(ide: IdeForm, o: FindOptions): FindResult =
  ## Searches and lists the lines found in the Search page of Messages.
  if ide.project == nil: return
  let files = ide.project.projectFiles(o.scope)
  result = findInFiles(files, o, ide.editedText)
  let m = ide.messages
  if ide.pnlMessages != nil: ide.showPanel(ide.pnlMessages)
  discard m.beginSearch()
  let what = "'" & o.text & "'"
  if result.error.len > 0:
    m.addSearchNote("Find in Files: bad regular expression: " & result.error, icError)
    ide.say "Find in Files: bad regular expression"
    return
  m.addSearchNote("Find in Files: " & what & " in " & (if o.scope == fsUnits: "the units of " else: "the folder of ") &
            ide.project.name & " (" & $result.scanned & " files)", icInfo)
  m.searchBulk:
    for h in result.hits: m.addMatch(h.file, h.line, h.col, h.text)
  var summary = $result.hits.len & " lines in " & $result.files & " files"
  if result.truncated: summary = "The first " & $MaxHits & " lines (there are more); narrow the search"
  if result.skipped > 0: summary.add "; " & $result.skipped & " files skipped (too big or unreadable)"
  if result.hits.len == 0: summary = "Nothing found for " & what
  m.addSearchNote(summary, if result.hits.len > 0: icSuccess else: icInfo)
  ide.say "Find in Files: " & summary
  if result.hits.len > 0: m.selectSearch 0

proc findInFilesCommand*(ide: IdeForm): bool {.discardable.} =
  ## Search > Find in Files...: asks, then searches. False when cancelled.
  if ide.project == nil or ide.askFindInFiles == nil: return false
  var o = ide.findOptions
  o.text = ide.suggestedText
  if not ide.askFindInFiles(o) or o.text.len == 0: return false
  ide.findOptions = o
  discard ide.findInFilesRun(o)
  true
