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

import std/[os, strutils, tables, times, monotimes]
from nimvcl/dsl/props import hash   # of an editor (a `ref RootObj`), for the tables
import nimvcl
import ./[ideform, ideconfig, uniteditor, recovery, localhistory, project]

const
  TickInterval = 0.25       ## seconds between two looks of the idle hook
  WakeMs = 500              ## the timer that wakes the idle loop while a copy is due

proc monoNow(): float = getMonoTime().ticks.float / 1e9

proc storageBase*(ide: IdeForm): string =
  ## Where recovery copies and history go: the folder of the settings file
  ## (so tests that pass their own settings file never touch the real one).
  if ide.settingsFile.len > 0: ide.settingsFile.parentDir else: settingsDir()

proc projectRecoveryDir*(ide: IdeForm): string =
  if ide.project == nil: "" else: recoveryDir(ide.storageBase, ide.project.dir)

proc projectHistoryRoot*(ide: IdeForm): string =
  if ide.project == nil: "" else: historyRoot(ide.storageBase, ide.project.dir)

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

proc recoveryForget*(ide: IdeForm, ed: UnitEditor) =
  ## The editor was saved, discarded or closed: its copy goes.
  if ed == nil or ed.isExternal: return
  ## Only a copy this editor answers for (one it wrote, or one it was restored
  ## from): a copy left by an earlier run that the user kept stays.
  if not ide.recovery.docs.hasKey(ed): return
  let had = ide.recovery.docs[ed].hasCopy
  ide.recovery.docs.del ed
  if had and ide.project != nil: removeRecovery(ide.projectRecoveryDir, ed.unitName)

proc refreshBase(d: var RecoveryDoc, ed: UnitEditor) =
  ## The disk state the copy is compared with later: the files as this editor
  ## read (or last wrote) them, hashed while they are still that way.
  let st = ed.diskStamps
  if d.baseStamps == st and (d.nimBase.stamp.len > 0 or st.nim.len == 0): return
  d.baseStamps = st
  d.nimBase = diskState(ed.nimFileOf, st.nim)
  let ff = ed.formFileOf
  d.formBase = if ff.len > 0: diskState(ff, st.nfm) else: DiskState()

proc writeCopy(ide: IdeForm, ed: UnitEditor, d: var RecoveryDoc): bool =
  ## False only when the copy could not be written (said once).
  let hasCode = ed.code.modified
  let form = if ed.isForm and ed.designModified: ed.pendingFormText else: ""
  if not hasCode and form.len == 0: return true     # nothing a copy could hold
  d.refreshBase(ed)
  let m = RecoveryManifest(unit: ed.unitName, nimFile: ed.nimFileOf, formFile: ed.formFileOf,
                           time: epochTime(), hasCode: hasCode, hasForm: form.len > 0,
                           nimDisk: d.nimBase, formDisk: d.formBase)
  try:
    writeRecovery(ide.projectRecoveryDir, m, if hasCode: ed.code.text else: "", form)
    ide.recovery.lastError = ""
    true
  except CatchableError as e:
    if ide.recovery.lastError != e.msg:      # said once, not every tick
      ide.recovery.lastError = e.msg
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

proc recoveryTick*(ide: IdeForm, now: float) =
  ## One look at the open editors (`now`: monotonic seconds). Writes the copy
  ## of at most one editor whose unsaved text changed since its last copy and
  ## has rested for `pauseDelay` (or changed for `maxDelay`); deletes the copy
  ## of an editor that is no longer modified (undone to the saved text).
  if not ide.settings.recoveryEnabled or ide.project == nil or ide.recovery.quitting:
    ide.setWake(false)
    return
  ide.recovery.lastTick = now
  var pending = false
  var wrote = false
  for ed in ide.editors:
    if ed.isExternal: continue           # read-only tabs are never recovered
    if not ed.modified:
      if ide.recovery.docs.hasKey(ed):
        if ide.recovery.docs[ed].hasCopy:
          removeRecovery(ide.projectRecoveryDir, ed.unitName)
        ide.recovery.docs.del ed
      continue
    let k = ed.changeKey
    var d = ide.recovery.docs.getOrDefault(ed)
    if not d.known or k != d.seen:
      d.known = true
      d.seen = k
      d.changedAt = now
      if d.dirtySince == 0: d.dirtySince = now
    if d.hasCopy and k == d.written:
      ide.recovery.docs[ed] = d
      continue
    if not wrote and (now - d.changedAt >= ide.recovery.pauseDelay or
                      now - d.dirtySince >= ide.recovery.maxDelay):
      wrote = true
      if ide.writeCopy(ed, d):
        d.hasCopy = true
        d.written = k
        d.dirtySince = 0
      else:
        d.dirtySince = now              # try again later, not every tick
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

proc recoveryFlush*(ide: IdeForm) =
  ## Writes the copy of every modified editor now (tests, and before a risky
  ## operation), whatever the delays.
  if not ide.settings.recoveryEnabled or ide.project == nil: return
  for ed in ide.editors:
    if ed.isExternal or not ed.modified: continue
    var d = ide.recovery.docs.getOrDefault(ed)
    let k = ed.changeKey
    if d.hasCopy and d.known and k == d.written: continue
    if ide.writeCopy(ed, d):
      d.known = true
      d.seen = k
      d.hasCopy = true
      d.written = k
      d.dirtySince = 0
    ide.recovery.docs[ed] = d

proc recoveryQuit*(ide: IdeForm) =
  ## A normal quit (every unit was saved or discarded): the copies of the open
  ## editors go, and no more are written.
  ide.recovery.quitting = true
  ide.setWake(false)
  for ed in ide.editors: ide.recoveryForget ed
  ide.recovery.docs.clear()

proc recoveryAdopt*(ide: IdeForm, ed: UnitEditor) =
  ## `ed` now holds the text of a leftover copy (Restore): the copy is this
  ## editor's, so a save or discard deletes it, and the next tick writes it anew.
  var d = ide.recovery.docs.getOrDefault(ed)
  d.hasCopy = true
  d.known = false
  d.written = (-1, -1, -1, -1, -1)
  ide.recovery.docs[ed] = d

proc savedIntact*(ed: UnitEditor): string =
  ## After a save: "" when every file it wrote is on disk with the size
  ## written, else what is wrong. Until then the recovery copy stays and no
  ## history version is kept.
  for (f, content) in ed.savedFiles:
    var size = -1'i64
    try: size = getFileSize(f)
    except OSError: discard
    if size != content.len:
      return f.extractFilename & " on disk is not what was saved (" & $size & " of " &
             $content.len & " bytes)"

proc recoveryReset*(ide: IdeForm) =
  ## The project closed (its editors are gone): forget their state.
  ide.recovery.docs.clear()
  ide.setWake(false)

# ----------------------------------------------------------------- history

proc recordHistory*(ide: IdeForm, ed: UnitEditor) =
  ## After a successful save: the files it wrote become the newest versions of
  ## the unit (skipped when equal to the newest kept one). A failure is said in
  ## the status bar; the save itself stands.
  if not ide.settings.historyEnabled or ide.project == nil or ed == nil or ed.isExternal: return
  if ed.savedFiles.len == 0: return
  let root = ide.projectHistoryRoot
  for (f, content) in ed.savedFiles:
    let ext = if f.toLowerAscii.endsWith(".nim"): ".nim" else: ".nif"
    try:
      if addVersion(root, ed.unitName, ext, content).len > 0:
        discard pruneUnit(root, ed.unitName, ext, ide.settings.historyMaxVersions)
    except CatchableError as e:
      ide.say "Saved, but not kept in the local history: " & e.msg

proc startHistoryCleanup*(ide: IdeForm): bool {.discardable.} =
  ## Applies the retention limits to the project's history on a worker thread
  ## (when a project opens). Nothing without history or with it off.
  if not ide.settings.historyEnabled or ide.project == nil: return false
  startRetention(ide.projectHistoryRoot, ide.retentionLimits)

proc clearProjectHistory*(ide: IdeForm): int =
  ## Deletes the local history of the open project; gives how many versions went.
  if ide.project == nil: return 0
  discard waitRetention(2_000)          # a cleanup must not walk what goes now
  clearHistory(ide.projectHistoryRoot)
