## What the Recover unsaved changes dialog and the Local History window do:
## the rows they show and the actions of their buttons. The dialogs themselves
## are hooks (`askRecover`, `showHistory`, `pickSavePath`; `idedialogs` has
## the real ones), so tests drive the same code.

import std/[os, strutils, tables]
import nimvcl
import ./[ideform, ideeditors, uniteditor, recovery, localhistory, recoverycmds, fileio, project]

func normEol(s: string): string = s.replace("\r\n", "\n")

proc askPath(ide: IdeForm, title, suggested: string): string =
  if ide.pickSavePath == nil: suggested else: ide.pickSavePath(title, suggested)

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
  if ide.project == nil: return
  for m in listRecovery(ide.projectRecoveryDir):
    var mine = false
    for ed, d in ide.recovery.docs:
      if d.hasCopy and ed.unitName == m.unit: mine = true
    if not mine: result.add m

proc recoverRows*(ide: IdeForm, ms: seq[RecoveryManifest]): seq[RecoverRow] =
  for m in ms:
    var files: seq[string]
    if m.hasCode or m.formFile.len == 0: files.add ide.projectRel(m.nimFile)
    if m.hasForm and m.formFile.len > 0: files.add ide.projectRel(m.formFile)
    let st = statusOf(m)
    result.add RecoverRow(unit: m.unit, file: files.join(", "), time: formatLocalTime(m.time),
                          status: statusText(st), changed: st != dsUnchanged)

proc recoverAct*(ide: IdeForm, m: RecoveryManifest, a: RecoverAction): ActResult =
  ## One button of the Recover dialog for the copy `m`.
  let dir = ide.projectRecoveryDir
  case a
  of raRestore:
    let ed = ide.openUnit(m.unit)
    if ed == nil: return (false, "Cannot open " & m.unit)
    var done: seq[string]
    if m.hasCode:
      if ed.code.putText(readRecoveredCode(dir, m.unit).normEol): done.add "code"
    if m.hasForm:
      if ed.isForm and ed.viewFormAsText():
        if ed.formText.putText(readRecoveredForm(dir, m.unit).normEol): done.add "form"
      else:
        return (false, "Cannot show the form of " & m.unit & " as text; use Save as Copy")
    ide.recoveryAdopt ed
    ide.updateTabs()
    ide.updateStatus()
    ide.actionsDirty = true
    let what = if done.len > 0: done.join(" and ") else: "nothing (the text is the same)"
    let msg = "Restored the " & what & " of " & m.unit & " (unsaved; Undo goes back to the file)"
    ide.say msg
    (true, msg)
  of raSaveCopy:
    let first = if m.hasCode: m.nimFile else: m.formFile
    let path = ide.askPath("Save Recovered Copy", recoveredCopyPath(first))
    if path.len == 0: return (false, "")
    var written: seq[string]
    try:
      if m.hasCode:
        writeFileAtomic(path, readRecoveredCode(dir, m.unit))
        written.add path.extractFilename
      if m.hasForm:
        let fp = if m.hasCode: path.changeFileExt(m.formFile.splitFile.ext) else: path
        writeFileAtomic(fp, readRecoveredForm(dir, m.unit))
        written.add fp.extractFilename
    except CatchableError as e:
      return (false, "Cannot save the copy: " & e.msg)
    let msg = "Saved " & written.join(" and ")
    ide.say msg
    (true, msg)
  of raDiscard:
    removeRecovery(dir, m.unit)
    (true, "Discarded the recovered changes of " & m.unit)

proc offerRecovery*(ide: IdeForm): int {.discardable.} =
  ## When a project opens: the copies an earlier run left behind are offered
  ## in the Recover dialog (`askRecover`). Gives how many there were.
  if not ide.settings.recoveryEnabled or ide.project == nil: return
  let ms = ide.leftoverCopies
  result = ms.len
  if ms.len == 0 or ide.askRecover == nil: return
  ide.askRecover(ide.recoverRows(ms), proc(i: int, a: RecoverAction): ActResult =
    if i < 0 or i >= ms.len: return (false, "")
    ide.recoverAct(ms[i], a))

# ------------------------------------------------------------------ history

proc sizeText*(n: int64): string =
  if n < 1024: $n & " B"
  elif n < 1024 * 1024: formatFloat(n.float / 1024, ffDecimal, 1) & " KB"
  else: formatFloat(n.float / (1024 * 1024), ffDecimal, 1) & " MB"

proc historyOf*(ide: IdeForm, ed: UnitEditor): seq[HistoryVersion] =
  ## The kept versions of the unit of `ed`, newest first.
  if ide.project == nil or ed == nil or ed.isExternal: return
  listVersions(ide.projectHistoryRoot, ed.unitName)

proc historyRows*(ide: IdeForm, ed: UnitEditor, vs: seq[HistoryVersion]): seq[HistoryRow] =
  for v in vs:
    let file = if v.ext == ".nim": ed.watchedFiles[0] else:
               (if ed.watchedFiles.len > 1: ed.watchedFiles[1] else: ed.unitName & v.ext)
    result.add HistoryRow(time: formatLocalTime(v.time), file: file.extractFilename,
                          size: sizeText(v.size))

proc historyAct*(ide: IdeForm, ed: UnitEditor, v: HistoryVersion, a: HistoryAction): ActResult =
  ## One button of the Local History window for the version `v` of `ed`'s unit.
  let files = ed.watchedFiles
  let original = if v.ext == ".nim" or files.len < 2: files[0] else: files[1]
  let name = original.extractFilename
  case a
  of haOpen:
    let tab = ide.openExternalFile(v.path, name & " @ " & formatLocalTime(v.time) & " [RO]")
    if tab == nil: return (false, "Cannot open the version")
    (true, "Opened " & name & " of " & formatLocalTime(v.time))
  of haRestore:
    var cur = ed
    if ide.editors.find(cur) < 0:
      cur = ide.openUnit(ed.unitName)
      if cur == nil: return (false, "Cannot open " & ed.unitName)
    else: discard ide.openUnit(cur.unitName)
    let text = try: readFile(v.path).normEol except CatchableError: ""
    var changed: bool
    if v.ext == ".nim":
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
    let path = ide.askPath("Save Version As", copyName(original, v.time))
    if path.len == 0: return (false, "")
    try:
      writeFileAtomic(path, readFile(v.path))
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
