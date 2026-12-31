## The IDE side of recovery copies and the local history: idle snapshots of
## unsaved editors, their deletion on save / close / quit, and a history
## version for every save. The dialogs are in `restorecmds`.
##
## Performance: nothing happens per keystroke. The idle hook (`recoveryIdle`)
## only compares a few integers per open editor (`UnitEditor.changeKey`), at
## most every `TickInterval` seconds, and writes at most one copy per tick: an
## editor's text is written once it has not changed for `pauseDelay` seconds
## (2 s), or after `maxDelay` seconds (30 s) while typing goes on, and only
## when it changed since its last copy. A timer wakes the idle loop while a
## copy is due and is off otherwise. With recovery and history both off,
## nothing is written and no thread is started.

import std/[os, tables, times, monotimes]
from nimvcl/dsl/props import hash   # of an editor (a `ref RootObj`), for the tables
import nimvcl
import ./[ideform, ideconfig, uniteditor, recovery, localhistory, project, fileio]

const
  TickInterval = 0.25       ## seconds between two looks of the idle hook
  WakeMs = 500              ## the timer that wakes the idle loop while a copy is due
  MaxBackoff = 60.0         ## the longest wait before a failed copy is tried again
  BigLines = 20_000         ## an editor this long (about 1 MB) is copied only in a pause...
  BigMaxDelayFactor = 4.0   ## ...or after this many times `maxDelay` of typing

proc monoNow(): float = getMonoTime().ticks.float / 1e9

proc storageBase*(ide: IdeForm): string =
  ## Where recovery copies and history go: the folder of the settings file
  ## (so tests that pass their own settings file never touch the real one).
  if ide.settingsFile.len > 0: ide.settingsFile.parentDir else: settingsDir()

proc projectRecoveryDir*(ide: IdeForm): string =
  if ide.project == nil: "" else: recoveryDir(ide.storageBase, ide.project.projectKeyPath())

proc projectHistoryRoot*(ide: IdeForm): string =
  if ide.project == nil: "" else: historyRoot(ide.storageBase, ide.project.projectKeyPath())

proc storeUsable*(ide: IdeForm): bool =
  ## The project's recovery and history folders have no link on the way from
  ## the settings folder: otherwise they are not used (said once).
  if ide.project == nil: return false
  for (dir, what) in [(ide.projectRecoveryDir, "recovery"), (ide.projectHistoryRoot, "history")]:
    if not linkFree(dir, 2):
      if not ide.recovery.storeWarned:
        ide.recovery.storeWarned = true
        ide.say "The " & what & " store of this project goes through a link (" & dir &
                "); recovery and history leave it alone"
      return false
  true

proc retentionLimits*(ide: IdeForm): RetentionLimits =
  let s = ide.settings
  RetentionLimits(maxVersions: s.historyMaxVersions, maxDays: s.historyMaxDays,
                  maxBytes: s.historyMaxMB.int64 * 1024 * 1024)

proc now(ide: IdeForm): float =
  if ide.recovery.clock != nil: ide.recovery.clock() else: monoNow()

proc initRecovery*(ide: IdeForm) =
  ## The defaults (called by `newIdeForm`).
  ide.recovery.pauseDelay = 2.0
  ide.recovery.maxDelay = 30.0

# ------------------------------------------------------------------ recovery

proc formFileOf(ed: UnitEditor): string =
  let files = ed.watchedFiles
  if files.len > 1: files[1] else: ""

proc nimFileOf(ed: UnitEditor): string =
  let files = ed.watchedFiles
  if files.len > 0: files[0] else: ""

proc copyDir*(ide: IdeForm, m: RecoveryManifest): string =
  ## The folder the copy `m` is in (one of the project's, see `projectDirs`).
  if m.dir.len > 0: m.dir else: ide.projectRecoveryDir

proc dropAdopted(ide: IdeForm, d: var RecoveryDoc) =
  for a in d.adopted: removeRecovery(ide.copyDir(a), a)
  d.adopted.setLen 0

proc dropCopies(ide: IdeForm, d: RecoveryDoc) =
  ## Deletes the copy the editor wrote and the copies restored into it.
  # After Save Project As the project already has its new name. The session
  # still owns the copies in its original directory.
  let dir = ide.recovery.sessionDir
  if d.hasCopy and ide.recovery.session.len > 0:
    removeSessionCopy(dir, ide.recovery.session, d.unit, d.isFolder)
  if ide.recovery.session.len > 0:
    for u in d.retired: removeSessionCopy(dir, ide.recovery.session, u, d.isFolder)
  for m in d.adopted: removeRecovery(ide.copyDir(m), m)

proc recoveryForget*(ide: IdeForm, ed: UnitEditor) =
  ## The editor was saved, discarded or closed: its copy goes. Only copies
  ## this window answers for (the ones it wrote, and the ones restored into
  ## the editor): a copy left by an earlier run that the user kept stays, and
  ## so do the copies of another window on the same project.
  if ed == nil or ed.isExternal: return
  if not ide.recovery.docs.hasKey(ed): return
  let d = ide.recovery.docs[ed]
  ide.recovery.docs.del ed
  ide.dropCopies d

proc ensureSession(ide: IdeForm) =
  ## The session marker, written before the first copy of the window.
  ## The id is the window's only once its marker is on disk: a marker that
  ## could not be written is tried again with the next copy (whose failure
  ## waits longer each time, see `writeCopy`).
  let dir = ide.projectRecoveryDir
  if ide.recovery.session.len > 0 and ide.recovery.sessionDir == dir: return
  let session = newSessionId()
  startSession(dir, session)              # raises: nothing is committed
  ide.recovery.session = session
  ide.recovery.sessionDir = dir

proc adopterId*(ide: IdeForm): string =
  ## The window's id in adopted marks (`markAdopted`).
  if ide.recovery.adopter.len == 0: ide.recovery.adopter = newSessionId()
  ide.recovery.adopter

proc endRecoverySession(ide: IdeForm) =
  if ide.recovery.adopter.len > 0: releaseAdopter(ide.recovery.adopter)
  if ide.recovery.session.len > 0:
    endSession(ide.recovery.sessionDir, ide.recovery.session)
    removeEmptyDir ide.recovery.sessionDir
  ide.recovery.session = ""
  ide.recovery.sessionDir = ""

proc refreshBase(d: var RecoveryDoc, ed: UnitEditor) =
  ## The disk state the copy is compared with later: the files as this editor
  ## read (or last wrote) them, with the SHA-1 taken then (not now: the file
  ## may have changed since without its size and time showing it).
  let st = ed.diskStamps
  if d.baseStamps == st and (d.nimBase.stamp.len > 0 or st.nim.len == 0): return
  d.baseStamps = st
  let dg = ed.diskDigests
  d.nimBase = diskState(ed.nimFileOf, st.nim, hash = false)
  d.nimBase.sha1 = dg.nim
  let ff = ed.formFileOf
  d.formBase = if ff.len > 0: diskState(ff, st.nfm, hash = false) else: DiskState()
  if ff.len > 0: d.formBase.sha1 = dg.nfm

proc writeCopy(ide: IdeForm, ed: UnitEditor, d: var RecoveryDoc): bool =
  ## False only when the copy could not be written (said once).
  let hasCode = ed.code.modified
  let hasForm = ed.isForm and ed.designModified    # an empty form text is a copy too
  if not hasCode and not hasForm: return true      # nothing a copy could hold
  d.refreshBase(ed)
  try:
    ide.ensureSession()
    let dir = ide.projectRecoveryDir
    # A renamed unit keeps the copy under its old name until the new one is on
    # disk for sure: a failed or unsynced write must not leave nothing.
    if d.hasCopy and d.unit != ed.unitName and d.unit notin d.retired: d.retired.add d.unit
    var keep: seq[string]              # (renamed back: that name is the live copy again)
    for u in d.retired:
      if u != ed.unitName: keep.add u
    d.retired = keep
    inc ide.recovery.nextGen
    let folder = ide.project.isFolder()
    var m = RecoveryManifest(session: ide.recovery.session, unit: ed.unitName,
                             relPath: (if folder: toPosixPath(ed.unitName) else: ""),
                             isFolder: folder,
                             gen: ide.recovery.nextGen, nimFile: ed.nimFileOf,
                             formFile: ed.formFileOf, time: epochTime(),
                             code: Payload(present: hasCode), form: Payload(present: hasForm),
                             nimDisk: d.nimBase, formDisk: d.formBase)
    let durable = writeRecovery(dir, m, if hasCode: ed.code.text else: "",
                  if hasForm: ed.pendingFormText else: "")
    d.unit = ed.unitName
    d.isFolder = folder
    # the restored copies (and the ones under an earlier name) are in this one
    # now; they go once it is on disk
    if durable:
      for u in d.retired: removeSessionCopy(dir, ide.recovery.session, u, folder)
      d.retired.setLen 0
      ide.dropAdopted(d)
    ide.recovery.lastError = ""
    if d.reported: ide.say "The recovery copy of " & ed.unitName & " is written again"
    d.failures = 0
    d.retryAt = 0
    d.reported = false
    true
  except CatchableError as e:
    # tried again later, waiting longer each time; said once per editor
    inc d.failures
    d.retryAt = ide.now + min(MaxBackoff, 2.0 * float(1 shl min(d.failures - 1, 6)))
    ide.recovery.lastError = e.msg
    if not d.reported:
      d.reported = true
      ide.say "Cannot write the recovery copy of " & ed.unitName & ": " & e.msg
    false

proc setWake(ide: IdeForm, on: bool) =
  if on:
    if ide.recovery.timer == nil:
      ide.recovery.timer = newTimer(nil, WakeMs)
      ide.recovery.timer.onTimer = proc(t: Timer) = discard   # the idle hook runs after it
      ide.recovery.timer.enabled = false
    if not ide.recovery.timer.enabled:
      try: ide.recovery.timer.enabled = true
      except CatchableError: discard
  elif ide.recovery.timer != nil and ide.recovery.timer.enabled:
    ide.recovery.timer.enabled = false

proc isBig(ed: UnitEditor): bool =
  ## Long enough that building its text for a copy is felt while typing.
  var n = ed.code.lineCount
  if ed.formText != nil: n += ed.formText.lineCount
  n > BigLines

proc recoveryTick*(ide: IdeForm, now: float) =
  ## One look at the open editors (`now`: monotonic seconds). Writes the copy
  ## of at most one editor whose unsaved text changed since its last copy and
  ## has rested for `pauseDelay` (or changed for `maxDelay`; a very long one
  ## only in a pause, or after `BigMaxDelayFactor` times that); deletes the
  ## copy of an editor that is no longer modified (undone to the saved text).
  ## The editors take turns (the look starts after the last one written), so
  ## one whose copy keeps failing (and waits longer each time) does not hold
  ## up the others.
  if not ide.settings.recoveryEnabled or ide.project == nil or ide.recovery.quitting:
    ide.setWake(false)
    return
  ide.recovery.lastTick = now
  var pending = false
  var wrote = false
  let eds = ide.editors
  let n = eds.len
  let start = if n > 0: ide.recovery.cursor mod n else: 0
  for step in 0 ..< n:
    let i = (start + step) mod n
    let ed = eds[i]
    if ed.isExternal: continue           # read-only tabs are never recovered
    if not ed.modified:
      ide.recoveryForget ed
      continue
    let k = ed.changeKey
    var d = ide.recovery.docs.getOrDefault(ed)
    if not d.known or k != d.seen:
      d.known = true
      d.seen = k
      d.changedAt = now
      if d.dirtySince == 0: d.dirtySince = now
    if d.hasCopy and k == d.written and d.unit == ed.unitName:
      ide.recovery.docs[ed] = d
      continue
    let paused = now - d.changedAt >= ide.recovery.pauseDelay
    let maxDelay = if ed.isBig: ide.recovery.maxDelay * BigMaxDelayFactor
                   else: ide.recovery.maxDelay
    let due = (paused or now - d.dirtySince >= maxDelay) and now >= d.retryAt
    if not wrote and due:
      wrote = true
      ide.recovery.cursor = i + 1
      if ide.writeCopy(ed, d):
        d.hasCopy = true
        d.written = k
        d.dirtySince = 0
      else:
        pending = true
    else:
      pending = true
    ide.recovery.docs[ed] = d
  ide.setWake(pending)

proc recoveryIdle*(ide: IdeForm) =
  ## The idle hook: `recoveryTick` at most every `TickInterval` seconds.
  if not ide.settings.recoveryEnabled:
    if ide.recovery.timer != nil and ide.recovery.timer.enabled: ide.setWake(false)
    return
  let t = ide.now
  if t - ide.recovery.lastTick < TickInterval: return
  ide.recoveryTick(t)

proc recoveryPublish*(ide: IdeForm, ed: UnitEditor): bool =
  ## Writes the copy of `ed` now, whatever the delays (false when it could
  ## not be written). The copies restored into it are deleted only once
  ## this one holds their text (or the editor has nothing unsaved).
  if not ide.settings.recoveryEnabled or ide.project == nil or ed.isExternal: return false
  var d = ide.recovery.docs.getOrDefault(ed)
  if not ed.modified:
    ide.dropAdopted(d)
    ide.recovery.docs[ed] = d
    return true
  let k = ed.changeKey
  if d.hasCopy and d.known and k == d.written and d.unit == ed.unitName: return true
  if ide.writeCopy(ed, d):
    d.known = true
    d.seen = k
    d.hasCopy = true
    d.written = k
    d.dirtySince = 0
    result = true
  ide.recovery.docs[ed] = d

proc recoveryFlush*(ide: IdeForm) =
  ## Writes the copy of every modified editor now (tests, and before a risky
  ## operation), whatever the delays.
  if not ide.settings.recoveryEnabled or ide.project == nil: return
  for ed in ide.editors:
    if ed.isExternal or not ed.modified: continue
    discard ide.recoveryPublish(ed)

proc recoveryQuit*(ide: IdeForm) =
  ## A normal quit (every unit was saved or discarded): the copies of the open
  ## editors go, and no more are written.
  ide.recovery.quitting = true
  ide.setWake(false)
  for ed in ide.editors: ide.recoveryForget ed
  ide.recovery.docs.clear()
  ide.endRecoverySession()

proc recoveryAdopt*(ide: IdeForm, ed: UnitEditor, m: RecoveryManifest) =
  ## `ed` now holds the text of the leftover copy `m` (Restore): the copy is
  ## this editor's, so a save or discard deletes it, and it goes once the
  ## editor's own copy has its text (`recoveryPublish`, right after Restore).
  var d = ide.recovery.docs.getOrDefault(ed)
  d.adopted.add m
  d.known = false
  d.written = (-1, -1, -1, -1, -1)
  ide.recovery.docs[ed] = d

proc savedIntact*(ed: UnitEditor): string =
  ## After a save: "" when every file it wrote is on disk with exactly the
  ## bytes written (compared in full, whatever the size), else what is
  ## wrong. A file that is not stays unsaved, with the content written
  ## (`keepUnsaved`), so its recovery copy keeps it and no history version
  ## is kept.
  for (f, content) in ed.savedFiles:
    if not fileHolds(f, content):
      var size = -1'i64
      try: size = getFileSize(f)
      except OSError: discard
      ed.keepUnsaved(f, content)
      if result.len > 0: result.add "; "
      result.add f.extractFilename & " on disk is not what was saved" &
                 (if size != content.len: " (" & $size & " of " & $content.len & " bytes)" else: "")

proc recoveryReset*(ide: IdeForm) =
  ## The project closed (its editors are gone): forget their state; the
  ## window's session on the project ends.
  for ed, d in ide.recovery.docs: ide.dropCopies d
  ide.recovery.docs.clear()
  ide.endRecoverySession()
  ide.setWake(false)

proc holdsAdopted*(ide: IdeForm, ed: UnitEditor, m: RecoveryManifest): bool =
  ## The editor `ed` still answers for the restored copy `m` (its own copy
  ## of the text is not on disk for sure yet).
  for a in ide.recovery.docs.getOrDefault(ed).adopted:
    if a.session == m.session and a.unit == m.unit: return true

proc recoveryAdopted*(ide: IdeForm, m: RecoveryManifest): bool =
  ## An open editor answers for the leftover copy `m` (it was restored).
  for ed, d in ide.recovery.docs:
    for a in d.adopted:
      if a.session == m.session and a.unit == m.unit: return true

# ----------------------------------------------------------------- history

proc historyRootOf(recoveryDir: string): string =
  ## The history folder of the key whose recovery folder is `recoveryDir`.
  recoveryDir.parentDir.parentDir / "history" / recoveryDir.extractFilename

proc historySources*(ide: IdeForm, unit: string): seq[tuple[root, unit: string]] =
  ## Where the versions of `unit` are kept: the project's history, then that
  ## of every key the project had before (Save Project As, followed back,
  ## each key once). The program unit is looked up under the name it had
  ## there; any other unit under its own name, but not where that name was
  ## the program's (a unit given a name the program had before is another
  ## unit than that program).
  if ide.project == nil: return
  let program = unit == ide.project.mainEditorName
  var seen: seq[string]
  var todo = @[(ide.projectRecoveryDir, unit)]
  while todo.len > 0 and seen.len < 64:
    let (dir, u) = todo[0]
    todo.delete 0
    if dir in seen: continue
    seen.add dir
    result.add (historyRootOf(dir), u)
    for f in formers(dir):
      if program: todo.add (f.dir, if u == f.newName: f.oldName else: u)
      elif u != f.oldName: todo.add (f.dir, u)

proc recordHistory*(ide: IdeForm, ed: UnitEditor) =
  ## After a successful save: the files it wrote become the newest versions of
  ## the unit (skipped when equal to the newest kept one). A failure is said in
  ## the status bar; the save itself stands.
  if not ide.settings.historyEnabled or ide.project == nil or ed == nil or ed.isExternal: return
  if ed.savedFiles.len == 0: return
  let root = ide.projectHistoryRoot
  let folder = ide.project.isFolder()
  let files = ed.watchedFiles
  for (f, content) in ed.savedFiles:
    let ext = versionExt(f, isForm = files.len > 1 and f == files[1])
    try:
      if addVersion(root, ed.unitName, ext, content, isFolder = folder).len > 0:
        discard pruneUnit(root, ed.unitName, ext, ide.settings.historyMaxVersions, isFolder = folder)
    except CatchableError as e:
      ide.say "Saved, but not kept in the local history: " & e.msg

proc historyUnitRenamed*(ide: IdeForm, oldName, newName: string) =
  ## A unit was renamed: its local history goes with it, also the versions
  ## from before a Save Project As (moved to the project's history, where
  ## the new name cannot be the program's of an earlier key). What an
  ## earlier unit called `newName` left is moved aside first.
  if ide.project == nil: return
  let cur = ide.projectHistoryRoot
  let folder = ide.project.isFolder()
  try:
    let sources = ide.historySources(oldName)
    for (root, _) in ide.historySources(newName):   # an earlier unit of that name
      if root != cur: discard retireUnitHistory(root, newName, isFolder = folder)
    discard renameUnitHistory(cur, oldName, newName, isFolder = folder)
    for (root, unit) in sources:
      if root != cur: discard mergeUnitHistory(root, unit, cur, newName, isFolder = folder)
  except CatchableError as e:
    ide.say "Renamed, but the local history of " & oldName & " stays under that name: " & e.msg

proc prepareProjectRename*(ide: IdeForm, newFile: string): string =
  ## Before Save Project As renames the `.nimproj` to `newFile`: the new key
  ## records the old one (`addFormer`, kept for good), so the copies under
  ## the old key (also those a window still on the old name writes later)
  ## and its history stay the project's; nothing is moved or copied. What
  ## an earlier project of that file left in the history is moved aside
  ## (unless it is this project's own, from before a rename back). "" when
  ## done, else why not (also when the store goes through a link): the
  ## rename must not go on.
  if ide.project == nil: return ""
  # unusable, its copies could not be found under the new name: no rename
  if not ide.storeUsable: return "the recovery or history store goes through a link"
  let base = ide.storageBase
  let oldDir = ide.projectRecoveryDir
  let newDir = recoveryDir(base, newFile)
  if oldDir == newDir: return ""
  try:
    if newDir notin projectDirs(oldDir):
      discard retireProjectHistory(historyRoot(base, newFile))
    addFormer(newDir, oldDir, ide.project.mainEditorName, newFile.splitFile.name)
  except CatchableError as e:
    return e.msg

proc storeProjectRenamed*(ide: IdeForm, oldFile, oldName: string) =
  ## Save Project As renamed the `.nimproj` (and the program file), see
  ## `prepareProjectRename`: the window's session on the old key ends.
  if ide.project == nil: return
  for ed, d in ide.recovery.docs: ide.dropCopies d
  ide.recovery.docs.clear()
  ide.endRecoverySession()

proc historyUnitRemoved*(ide: IdeForm, name: string) =
  ## A unit left the project: a unit made later with its name starts afresh.
  if ide.project == nil: return
  let folder = ide.project.isFolder()
  try:
    for (root, unit) in ide.historySources(name): discard retireUnitHistory(root, unit, isFolder = folder)
  except CatchableError: discard

proc startHistoryCleanup*(ide: IdeForm): bool {.discardable.} =
  ## Applies the retention limits to the project's history on a worker thread
  ## (when a project opens). Nothing without history or with it off.
  if not ide.settings.historyEnabled or ide.project == nil: return false
  if not ide.storeUsable: return false
  for (root, _) in ide.historySources(ide.project.name):   # also from before a Save Project As
    if startRetention(root, ide.retentionLimits): result = true

proc clearProjectHistory*(ide: IdeForm, waitMs = 2_000): tuple[deleted: int, msg: string] =
  ## Deletes the local history of the open project. A cleanup still running
  ## is stopped first; when it does not stop within `waitMs`, nothing is
  ## deleted (`deleted` is -1). `msg` says what happened.
  if ide.project == nil: return (0, "No project is open")
  cancelRetention()
  if not waitRetention(waitMs):
    return (-1, "The history cleanup is still running; try again in a moment")
  var n, left = 0
  for (root, _) in ide.historySources(ide.project.name):   # also from before a Save Project As
    let (d, l) = clearHistory(root)
    n += d
    left += l
  var msg = "Deleted " & $n & (if n == 1: " saved version" else: " saved versions") &
            " of " & ide.project.name
  if left > 0: msg.add "; " & $left & " could not be deleted"
  (n, msg)
