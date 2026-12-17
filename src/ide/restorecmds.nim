## What the Recover unsaved changes dialog does: the rows it shows and the
## actions of its buttons. The dialog itself is a hook (`askRecover`,
## `pickSavePath`; `idedialogs` has the real ones), so tests drive the same code.

import std/[os, strutils, tables]
import nimvcl
import ./[ideform, ideeditors, uniteditor, recovery, recoverycmds, fileio, project]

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
