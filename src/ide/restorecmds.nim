## What the Recover unsaved changes dialog and the Local History window do:
## the rows they show and the actions of their buttons. The dialogs themselves
## are hooks (`askRecover`, `showHistory`, `pickSavePath`; `idedialogs` has
## the real ones), so tests drive the same code.

import std/[os, strutils, algorithm]
import nimvcl
import ./[ideform, ideeditors, uniteditor, recovery, localhistory, recoverycmds, fileio, project, folderproject, comparecmds]


proc askPath(ide: IdeForm, title, suggested: string): string =
  if ide.pickSavePath == nil: suggested else: ide.pickSavePath(title, suggested)

proc absPath(ide: IdeForm, path: string): string =
  ## A path the user typed, relative to the project folder unless absolute.
  if path.len == 0 or path.isAbsolute or ide.project == nil: path
  else: ide.project.dir / path

proc projectRel(ide: IdeForm, path: string): string =
  if path.len == 0 or ide.project == nil: return path.extractFilename
  try: relPosix(path, ide.project.dir) except CatchableError: path.extractFilename

proc putText(code: CodeEdit, text: string): bool =
  ## The whole text of `code` becomes `text`: one undo step back.
  replaceAllCode(code, text)

# ------------------------------------------------------------------ recovery

proc statusOf*(m: RecoveryManifest): DiskStatus =
  ## The worst state of the files the copy belongs to.
  result = dsUnchanged
  if m.hasCode or m.formFile.len == 0:
    result = max(result, diskStatus(m.nimDisk, m.nimFile))
  if m.hasForm and m.formFile.len > 0:
    result = max(result, diskStatus(m.formDisk, m.formFile))

proc statusText*(s: DiskStatus): string =
  case s
  of dsUnchanged: "file unchanged since"
  of dsChanged: "file changed on disk since"
  of dsMissing: "file missing on disk"

proc leftoverCopies*(ide: IdeForm): seq[RecoveryManifest] =
  ## The recovery copies of the project that no open editor answers for: what
  ## an earlier run left behind.
  ## Copies of a window still running (this one or another) are not.
  if ide.project == nil: return
  for dir in projectDirs(ide.projectRecoveryDir):   # and under the names it had
    for m in listRecovery(dir):
      if not ide.recoveryAdopted(m): result.add m

proc recoverRows*(ide: IdeForm, ms: seq[RecoveryManifest]): seq[RecoverRow] =
  for m in ms:
    var files: seq[string]
    if m.hasCode or m.formFile.len == 0: files.add ide.projectRel(m.nimFile)
    if m.hasForm and m.formFile.len > 0: files.add ide.projectRel(m.formFile)
    let st = statusOf(m)
    let displayUnit = if m.relPath.len > 0: m.relPath else: m.unit
    result.add RecoverRow(unit: displayUnit, file: files.join(", "), time: formatLocalTime(m.time),
                          status: statusText(st), changed: st != dsUnchanged)

proc readCopy(dir: string, m: RecoveryManifest, code, form: var string): string =
  ## Both texts of the copy, checked; "" or what is wrong.
  if m.hasCode:
    let err = readPayload(dir, m.code, code)
    if err.len > 0: return "The recovered code of " & m.unit & " cannot be used: " & err
  if m.hasForm:
    let err = readPayload(dir, m.form, form)
    if err.len > 0: return "The recovered form of " & m.unit & " cannot be used: " & err

proc sameFile(a, b: string): bool =
  if a.len == 0 or b.len == 0: return a.len == b.len
  when defined(windows) or defined(macosx):
    canonicalPath(a).toLowerAscii == canonicalPath(b).toLowerAscii
  else:
    canonicalPath(a) == canonicalPath(b)

proc checkDestinations(ide: IdeForm, dests: var seq[string], originals: seq[string]): string =
  ## Save as Copy: "" when the copy may be written to `dests`, else why not;
  ## `dests` become the files the system will write (`osPath`: a link or a
  ## `..` cannot lead elsewhere than checked). None may be one of
  ## `originals` (the files the copy is of) or a file of an open editor (by
  ## path and, when it exists, by identity), two may not be the same file,
  ## and the folder must be there. A file that exists is replaced only when
  ## the user says so.
  var existing: seq[string]
  proc same(a, b: string): bool =
    if a.len == 0 or b.len == 0: return false
    if sameFile(a, b): return true
    try: result = (fileExists(a) or symlinkExists(a)) and fileExists(b) and os.sameFile(a, b)
    except OSError: discard
  for i in 0 ..< dests.len:
    let d = dests[i]
    if d.len == 0 or not d.isAbsolute: return "Choose a full path for the copy"
    var real: string
    try: real = osPath(d)
    except OSError: return "There is no folder for " & d
    if dirExists(real): return d & " is a folder"
    dests[i] = real
    for o in originals:
      if same(real, o): return "The copy cannot replace " & o.extractFilename & " itself"
    for ed in ide.editors:
      for f in ed.watchedFiles:
        if same(real, f): return f.extractFilename & " is open in the editor; choose another name"
    for j in 0 ..< i:
      if same(real, dests[j]): return "The code and the form cannot go to the same file"
    if fileExists(real) or symlinkExists(real): existing.add real.extractFilename
  if existing.len > 0:
    let q = existing.join(" and ") & (if existing.len > 1: " exist" else: " exists") &
            " already. Replace?"
    if ide.askOverwrite == nil or not ide.askOverwrite(q): return "Not saved"

proc unitFiles(ide: IdeForm, unit: string): tuple[nim, form: string] =
  ## The files the unit `unit` of the open project has now ("" when there is
  ## no such unit).
  let p = ide.project
  let i = p.findUnit(unit)
  if i >= 0: return (p.nimPathOf(p.units[i]), p.nfmPathOf(p.units[i]))
  if not p.isFolder() and p.hasMainFile() and unit == p.mainEditorName:
    return (p.mainPath(), "")

proc copyFits(ide: IdeForm, m: RecoveryManifest): string =
  ## "" when the copy was taken of the files the unit `m.unit` has now, else
  ## why it cannot be restored into it.
  if ide.project.isFolder():
    let rel = if m.relPath.len > 0: m.relPath else: m.unit
    let resolved = resolveContainedPath(ide.project.rootDir, m.nimFile)
    if resolved.len == 0:
      return rel & " is missing or outside the workspace; use Save as Copy"
    if m.hasForm:
      let form = resolveContainedPath(ide.project.rootDir, m.formFile)
      if form.len == 0:
        return "The form of " & rel & " is missing or outside the workspace; use Save as Copy"
      # what opening it will pair it with (it may not be a unit yet)
      let paired = findPairedForm(ide.project.rootDir, m.nimFile)
      if paired.len == 0 or not sameFile(form, ide.project.resolve(paired)):
        return rel & " loads another form now; use Save as Copy"
    let expected = resolveContainedPath(ide.project.rootDir, rel)
    if expected.len == 0 or not sameFile(resolved, expected):
      return rel & " was moved or renamed; use Save as Copy"
    return ""
  let (nim, form) = ide.unitFiles(m.unit)
  if nim.len == 0:
    return m.unit & " is no longer a unit of the project; use Save as Copy"
  if not sameFile(nim, m.nimFile) or (m.hasForm and not sameFile(form, m.formFile)):
    return "The copy of " & m.unit & " was taken of " &
           (if m.hasForm and not m.hasCode: m.formFile else: m.nimFile) &
           ", not of the unit's file now; use Save as Copy"

proc recoverAct*(ide: IdeForm, m: RecoveryManifest, a: RecoverAction): ActResult =
  ## One button of the Recover dialog for the copy `m`. The texts of the copy
  ## are read and checked before anything else is done with them.
  let dir = ide.copyDir(m)
  let holder = adoptedBy(dir, m.session, m.storageUnit, m.isFolder)
  if holder.len > 0 and holder != ide.recovery.adopter and a != raSaveCopy:
    return (false, "The copy of " & m.unit & " was restored in another window, which keeps it")
  case a
  of raRestore:
    let fits = ide.copyFits(m)
    if fits.len > 0: return (false, fits)
    var code, form: string
    let err = readCopy(dir, m, code, form)
    if err.len > 0: return (false, err)
    let ed = if ide.project.isFolder(): ide.openWorkspaceFile(m.nimFile)
             else: ide.openUnit(m.unit)
    let displayUnit = if m.relPath.len > 0: m.relPath else: m.unit
    if ed == nil: return (false, "Cannot open " & displayUnit)
    # opening may lead to another file: a form edited as text whose unit came since
    if not sameFile(ed.watchedFiles[0], m.nimFile):
      return (false, displayUnit & " opens as part of " & ed.unitName & " now; use Save as Copy")
    if ed.modified:                   # both stay: the editor's changes and the copy
      return (false, displayUnit & " has unsaved changes: save or discard them first, or use Save as Copy")
    if m.hasForm and not (ed.isForm and ed.viewFormAsText()):
      return (false, "Cannot show the form of " & displayUnit & " as text; use Save as Copy")
    var done: seq[string]
    # Check before changing anything, and the result after: the copy is adopted
    # (and its files may go) only when the editor holds exactly its texts.
    if m.hasCode and ed.code.text != code and ed.code.readOnly:
      return (false, "The code of " & displayUnit & " is read-only; use Save as Copy")
    if m.hasForm and ed.formText.text != form and ed.formText.readOnly:
      return (false, "The form of " & displayUnit & " is read-only; use Save as Copy")
    # a copy is the editor's text as it was (not file bytes): put back as is,
    # a U+FEFF it starts with included
    if m.hasCode:
      if ed.code.putText(code): done.add "code"
      if ed.code.text != code:
        return (false, "Cannot restore the code of " & displayUnit &
                "; the recovered copy is kept (use Save as Copy)")
    if m.hasForm:
      if ed.formText.putText(form): done.add "form"
      if ed.formText.text != form:
        return (false, "Cannot restore the form of " & displayUnit &
                "; the recovered copy is kept (use Save as Copy)")
    ide.recoveryAdopt(ed, m)
    # the window's own copy of the restored text first; only then does the
    # crashed session's copy go (kept when this copy cannot be written)
    # kept too when the copy is written but its folder sync failed
    let published = ide.recoveryPublish(ed) and not ide.holdsAdopted(ed, m)
    var marked = true
    if not published:                 # another window must not discard it meanwhile
      try: markAdopted(dir, m.session, m.storageUnit, ide.adopterId, m.isFolder)
      except CatchableError: marked = false
    ide.updateTabs()
    ide.updateStatus()
    ide.actionsDirty = true
    let what = if done.len > 0: done.join(" and ") else: "nothing (the text is the same)"
    var msg = "Restored the " & what & " of " & displayUnit & " (unsaved; Undo goes back to the file)"
    if not published:
      msg.add "; the recovered copy is kept until it can be copied again"
      if not marked: msg.add " (another window may still offer it)"
    ide.say msg
    (true, msg)
  of raSaveCopy:
    var code, form: string
    let err = readCopy(dir, m, code, form)
    if err.len > 0: return (false, err)
    var first = if m.hasCode: m.nimFile else: m.formFile
    if not dirExists(first.parentDir):          # the folder is gone: beside the project
      first = ide.project.dir / first.extractFilename
    let formExt = if m.hasCode and m.hasForm: m.formFile.splitFile.ext else: ""
    let path = ide.absPath(ide.askPath("Save Recovered Copy", recoveredCopyPath(first, formExt)))
    if path.len == 0: return (false, "")
    var dests: seq[string]
    if m.hasCode: dests.add path
    if m.hasForm: dests.add(if m.hasCode: path.changeFileExt(formExt) else: path)
    let (nowNim, nowForm) = ide.unitFiles(m.unit)
    let bad = ide.checkDestinations(dests, @[m.nimFile, m.formFile, nowNim, nowForm])
    if bad.len > 0: return (false, bad)
    var written: seq[string]
    try:
      if m.hasCode:
        writeFileAtomic(dests[0], code)
        written.add dests[0].extractFilename
      if m.hasForm:
        writeFileAtomic(dests[^1], form)
        written.add dests[^1].extractFilename
    except CatchableError as e:
      return (false, "Cannot save the copy: " & e.msg)
    let msg = "Saved " & written.join(" and ")
    ide.say msg
    (true, msg)
  of raDiscard:
    if not removeRecovery(dir, m):
      return (false, "Cannot delete the recovered changes of " & m.unit)
    (true, "Discarded the recovered changes of " & m.unit)

proc offerRecovery*(ide: IdeForm): int {.discardable.} =
  ## When a project opens: the copies an earlier run left behind are offered
  ## in the Recover dialog (`askRecover`). Gives how many there were. Nothing
  ## here may stop the project from opening: an error is said and the copies
  ## stay for next time.
  if not ide.settings.recoveryEnabled or ide.project == nil: return
  if not ide.storeUsable: return
  try:
    for dir in projectDirs(ide.projectRecoveryDir): discard sweepDeadSessions(dir)
    let ms = ide.leftoverCopies
    result = ms.len
    if ms.len == 0 or ide.askRecover == nil: return
    ide.askRecover(ide.recoverRows(ms), proc(i: int, a: RecoverAction): ActResult =
      if i < 0 or i >= ms.len: return (false, "")
      try: ide.recoverAct(ms[i], a)
      except CatchableError as e: (false, "Cannot do that: " & e.msg))
  except CatchableError as e:
    ide.say "Cannot look for recovered changes: " & e.msg

# ------------------------------------------------------------------ history

proc sizeText*(n: int64): string =
  if n < 1024: $n & " B"
  elif n < 1024 * 1024: formatFloat(n.float / 1024, ffDecimal, 1) & " KB"
  else: formatFloat(n.float / (1024 * 1024), ffDecimal, 1) & " MB"

proc historyOf*(ide: IdeForm, ed: UnitEditor): seq[HistoryVersion] =
  ## The kept versions of the unit of `ed`, newest first.
  if ide.project == nil or ed == nil or ed.isExternal: return
  let folder = ide.project.isFolder()
  for (root, unit) in ide.historySources(ed.unitName):   # also from before a Save Project As
    result.add listVersions(root, unit, isFolder = folder)
  result.sort(proc(a, b: HistoryVersion): int =
    result = cmp(b.time, a.time)
    if result == 0: result = cmp(b.path, a.path))

proc historyRows*(ide: IdeForm, ed: UnitEditor, vs: seq[HistoryVersion]): seq[HistoryRow] =
  for v in vs:
    let file = if not v.isForm: ed.watchedFiles[0] else:
               (if ed.watchedFiles.len > 1: ed.watchedFiles[1] else: ed.unitName & v.ext)
    result.add HistoryRow(time: formatLocalTime(v.time), file: file.extractFilename,
                          size: sizeText(v.size))

proc historyAct*(ide: IdeForm, ed: UnitEditor, v: HistoryVersion, a: HistoryAction): ActResult =
  ## One button of the Local History window for the version `v` of `ed`'s unit.
  let files = ed.watchedFiles
  let original = if not v.isForm or files.len < 2: files[0] else: files[1]
  let name = original.extractFilename
  case a
  of haOpen:
    var text: string
    let err = readVersion(v, text)
    if err.len > 0: return (false, err)
    let tab = ide.openExternalFile(v.path, name & " @ " & formatLocalTime(v.time) & " [RO]",
                                   text, preloaded = true)   # the bytes just checked
    if tab == nil: return (false, "Cannot open the version")
    tab.code.language = languageForFile(original)     # not that of the kept `.txt`
    (true, "Opened " & name & " of " & formatLocalTime(v.time))
  of haCompare:
    var text: string
    let err = readVersion(v, text)
    if err.len > 0: return (false, err)
    if ed notin ide.editors: return (false, "The editor is closed")
    try:
      ide.compareVersion(ed, v.isForm, text, "History " & formatLocalTime(v.time))
    except CatchableError as e:
      (false, "Cannot compare this version: " & e.msg)
  of haRestore:
    var text: string
    let err = readVersion(v, text)          # before the editor is touched
    if err.len > 0: return (false, err)
    text = decodeFileText(text)             # as a file is loaded: no BOM, "\n" line ends
    var cur = ed
    if ide.editors.find(cur) < 0:
      cur = ide.openUnit(ed.unitName)
      if cur == nil: return (false, "Cannot open " & ed.unitName)
    else: discard ide.openUnit(cur.unitName)
    var changed: bool
    if not v.isForm:
      if cur.isForm and not cur.codeShown: cur.showCode()
      changed = cur.code.putText(text)
    else:
      if not (cur.isForm and cur.viewFormAsText()):
        return (false, "Cannot show the form of " & cur.unitName & " as text")
      changed = cur.formText.putText(text)
    ide.updateTabs()
    ide.updateStatus()
    ide.actionsDirty = true
    let msg = if changed: "Restored " & name & " of " & formatLocalTime(v.time) &
                          " (unsaved; Undo goes back)"
              else: name & " is already that version"
    ide.say msg
    (changed, msg)
  of haSaveCopy:
    var text: string
    let err = readVersion(v, text)
    if err.len > 0: return (false, err)
    let path = ide.absPath(ide.askPath("Save Version As", copyName(original, v.time)))
    if path.len == 0: return (false, "")
    var dests = @[path]
    let bad = ide.checkDestinations(dests, files)
    if bad.len > 0: return (false, bad)
    try:
      writeFileAtomic(dests[0], text)
    except CatchableError as e:
      return (false, "Cannot save the copy: " & e.msg)
    let msg = "Saved " & path.extractFilename
    ide.say msg
    (true, msg)

proc showLocalHistory*(ide: IdeForm, ed: UnitEditor = nil): bool {.discardable.} =
  ## File > Local History: the versions of the active unit (or `ed`'s).
  let e = if ed != nil: ed else: ide.activeEditor
  if e == nil or e.isExternal or ide.project == nil:
    ide.say "Local History: open a unit of the project first"
    return false
  let vs = ide.historyOf(e)
  if vs.len == 0:
    ide.say(if ide.settings.historyEnabled: "No saved versions of " & e.unitName & " yet"
            else: "Local history is off (Tools > Options > Recovery & History)")
    return false
  if ide.showHistory == nil: return false
  ide.showHistory("Local History - " & e.unitName, ide.historyRows(e, vs),
    proc(i: int, a: HistoryAction): ActResult =
      if i < 0 or i >= vs.len: return (false, "")
      ide.historyAct(e, vs[i], a))
  true
