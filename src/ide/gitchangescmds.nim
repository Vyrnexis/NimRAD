## IDE commands and wiring for the Git Changes panel:
##
## * Collects open unsaved editor buffers (`.nim` code and `.nif`/`.nfm` form
##   buffers) without ever saving or switching views.
## * Refreshes the `GitChangesPanel` snapshot (Staged, Unstaged, Unsaved).
## * Opens side-by-side diffs via NimRAD's `DiffView` (`showDiffPair`) for
##   HEAD vs Index, Index vs Disk, and Disk vs Editor.
## * Executes non-destructive Stage (`git add --`) and Unstage
##   (`git reset -q HEAD --` / `git rm --cached -q --` on unborn HEAD; no `-f`,
##   so Git itself refuses staged content that differs from the file) operations
##   with explicit on-disk semantics and explicit unsaved-editor warnings.
##
## Every Git invocation runs on the serialized `gitchangesworker` thread; the
## UI thread only snapshots value inputs and applies replies. Replies belonging
## to an older request, an earlier project (`gitChangesGen`) or a closed IDE
## are discarded.

import std/[os, sets, monotimes]
import nimvcl
import ./[gitchanges, gitchangespanel, gitchangesworker, project, uniteditor,
          ideform, ideeditors, fileio]

proc collectUnsavedBuffers*(ide: IdeForm): seq[UnsavedBuffer] =
  ## Snapshots all open dirty editor buffers (both `.nim` code and `.nif`/`.nfm`
  ## form views) in memory without writing to disk or changing editor views.
  if ide == nil: return
  for ed in ide.editors:
    let files = ed.watchedFiles
    if files.len >= 1 and files[0].len > 0 and ed.code.modified:
      result.add UnsavedBuffer(absPath: files[0], text: ed.code.text, isForm: false)
    if files.len >= 2 and files[1].len > 0 and ed.designModified:
      result.add UnsavedBuffer(absPath: files[1], text: ed.pendingFormText, isForm: true)

proc gitChangesDir*(ide: IdeForm): string =
  ## Directory to query for Git status: the open project's folder, or the
  ## active editor's folder when no project is open.
  if ide == nil: return ""
  if ide.project != nil and ide.project.dir.len > 0:
    return ide.project.dir
  let ed = ide.activeEditor
  if ed != nil:
    let f = ide.editorFilePath(ed)
    if f.len > 0: return parentDir(f)
  ""

proc gitExeFor(ide: IdeForm, gitExe: string): string =
  if gitExe.len > 0: gitExe
  elif ide.gitChangesExe.len > 0: ide.gitChangesExe
  else: "git"

proc pendingPaths(ide: IdeForm, isStage: bool): HashSet[string] =
  for op in ide.gitChangesPendingOps:
    if op.isStage == isStage:
      for p in op.paths: result.incl p

proc syncGitBusy(ide: IdeForm) =
  ide.gitChanges.setBusyState(ide.gitChangesStatusInFlight,
                              ide.pendingPaths(true), ide.pendingPaths(false),
                              ide.gitChangesOpsInFlight)

proc gitChangesIdle*(ide: IdeForm): bool =
  ## True when no asynchronous Git Changes request of `ide` is outstanding.
  ide == nil or not (ide.gitChangesStatusInFlight or ide.gitChangesDiffInFlight or
                     ide.gitChangesOpsInFlight > 0)

proc applyGitStatus(ide: IdeForm, dir: string, snap: sink GitStatusSnapshot,
                    keepNotice: bool) =
  mergeUnsaved(snap, dir, ide.collectUnsavedBuffers())
  # A missing branch (no repository, error, unborn or detached without a name)
  # clears the label instead of leaving the previous project's branch behind.
  let branch = if snap.state == grsReady: snap.branch else: ""
  ide.gitChanges.setSnapshot(snap, keepNotice = keepNotice)
  ide.showGitBranch(branch)
  # Remember the index of the repository Git actually found (it may be a parent
  # of the project folder, outside the folder watcher). The worker took the
  # stamp before running status, so a change made meanwhile is still noticed.
  ide.gitIndexPath = if snap.state == grsReady: snap.indexPath else: ""
  ide.gitIndexStamp = if ide.gitIndexPath.len == 0: "" else: snap.indexStamp

proc pollGitIndex*(ide: IdeForm, force = false): bool {.discardable.} =
  ## Idle hook while the panel is shown: notices a changed `.git/index` of the
  ## discovered repository root (for example `git add` in a terminal when the
  ## project lies inside a larger repository, where the project folder watcher
  ## never sees it) and marks the panel out of date. Throttled to about 1 s.
  if ide == nil or ide.gitIndexPath.len == 0: return false
  let now = float(getMonoTime().ticks) / 1e9
  if not force and ide.gitIndexPolledAt > 0 and now - ide.gitIndexPolledAt < 1.0:
    return false
  ide.gitIndexPolledAt = now
  let stamp = fileStamp(ide.gitIndexPath)
  if stamp == ide.gitIndexStamp: return false
  ide.gitIndexStamp = stamp
  ide.gitChangesDirty = true
  true

proc refreshGitChanges*(ide: IdeForm, gitExe = "", keepNotice = false,
                        manual = false) =
  ## Re-queries Git status on the worker thread and open unsaved buffers, then
  ## updates the panel when the reply arrives (latest request wins). An
  ## automatic refresh (`manual = false`) never drops a warning banner such as
  ## the unsaved-editor staging warning; only the Refresh command or a newer
  ## operation replaces it.
  if ide == nil or ide.gitChanges == nil or ide.gitChangesClosed: return
  ide.gitChangesDirty = false
  let keepNotice = keepNotice or
    (not manual and ide.gitChanges.noticeIsWarning and ide.gitChanges.noticeText.len > 0)
  let dir = ide.gitChangesDir()
  if dir.len > 0 and not ide.folderTrusted(dir):
    ide.applyGitStatus(dir, GitStatusSnapshot(state: grsError,
      error: "Git is off: this folder is not trusted (Project > Folder Trust)"), keepNotice)
    return
  let exe = ide.gitExeFor(gitExe)
  let gen = ide.gitChangesGen
  let id = requestGitChangesStatus(dir, proc(reqId: int, d: string, snap: GitStatusSnapshot) =
      if ide.gitChangesClosed or gen != ide.gitChangesGen or
          reqId != ide.gitChangesStatusReqId: return
      ide.gitChangesStatusInFlight = false
      ide.applyGitStatus(dir, snap, keepNotice)
      ide.syncGitBusy(),
    timeoutMs = ide.gitChangesTimeoutMs, gitExe = exe)
  if id == 0:
    # No worker available (no poster installed): fall back to a direct query.
    ide.applyGitStatus(dir, buildGitStatusSnapshot(dir, @[], gitExe = exe), keepNotice)
    return
  ide.gitChangesStatusReqId = id
  ide.gitChangesStatusInFlight = true
  ide.syncGitBusy()

proc toggleGitChanges*(ide: IdeForm) =
  ## View > Git Changes: shows the panel with a fresh snapshot, or hides it.
  if ide == nil or ide.pnlGitChanges == nil: return
  if ide.pnlGitChanges.state == dpHidden:
    ide.refreshGitChanges()
    ide.pnlGitChanges.show()
  else:
    ide.pnlGitChanges.hide()
  ide.actionsDirty = true

proc showGitChanges*(ide: IdeForm) =
  ## Reveals and refreshes the Git Changes panel.
  if ide == nil or ide.pnlGitChanges == nil: return
  ide.refreshGitChanges()
  ide.pnlGitChanges.show()
  ide.actionsDirty = true

proc liveEntryForDiff(ide: IdeForm, entry: GitChangeEntry): GitChangeEntry =
  ## For an unsaved entry, fetches the latest in-memory buffer text so edits
  ## made after the last panel refresh are reflected immediately.
  result = entry
  if entry.group != gcgUnsaved or ide == nil: return
  let targetKey = gitPathKey(entry.absPath)
  for ub in ide.collectUnsavedBuffers():
    if gitPathKey(ub.absPath) == targetKey:
      result.editorText = ub.text
      return

proc showGitSides(ide: IdeForm, entry: GitChangeEntry, sides: GitDiffSides) =
  if not sides.ok:
    ide.gitChanges.setNotice(sides.error, isWarning = true)
    ide.say sides.error
    return
  if sides.noChanges:
    let msg =
      if entry.kind == gckRenamed:
        "No content changes (renamed " & entry.displayPath & ")"
      else:
        "No changes"
    ide.gitChanges.setNotice(msg, isWarning = false)
    ide.say msg
    return
  # The worker aligned large comparisons already; only the synchronous
  # fallback still computes the alignment here.
  var diff = if sides.aligned: sides.diff else: lineDiff(sides.leftText, sides.rightText)
  if diff.changes.len == 0:
    ide.gitChanges.setNotice("No changes", isWarning = false)
    ide.say "No changes"
    return
  if ide.showDiffPair != nil:
    ide.showDiffPair(sides.title, sides.leftCaption, sides.rightCaption,
                     sides.fileName, move(diff))
  elif ide.showDiff != nil:
    ide.showDiff(sides.fileName, sides.leftCaption, move(diff))
  ide.say "Compared " & sides.title

proc compareGitChange*(ide: IdeForm, entry: GitChangeEntry,
                       gitExe = ""): ActResult {.discardable.} =
  ## Loads `entry`'s two sides on the worker thread and then opens NimRAD's
  ## `DiffView` modal (the latest request wins):
  ## * Staged -> HEAD vs Index
  ## * Unstaged -> Index vs Disk
  ## * Unsaved -> Disk vs Editor
  if ide == nil or ide.gitChanges == nil or ide.gitChangesClosed:
    return (false, "Git Changes panel is unavailable")
  if entry.group != gcgUnsaved and not ide.folderTrusted(ide.gitChangesDir()):
    return (false, "Git is off: this folder is not trusted")
  inc ide.compareGeneration
  let compareGen = ide.compareGeneration
  let gen = ide.gitChangesGen
  let live = ide.liveEntryForDiff(entry)
  let exe = ide.gitExeFor(gitExe)
  let dir = ide.gitChangesDir()
  let id = requestGitChangesDiff(dir, ide.gitChanges.snapshot, live,
    proc(reqId: int, d: string, e: GitChangeEntry, sides: GitDiffSides) =
      if ide.gitChangesClosed or gen != ide.gitChangesGen or
          reqId != ide.gitChangesDiffReqId: return
      ide.gitChangesDiffInFlight = false
      if compareGen != ide.compareGeneration or modalForm() != nil: return
      ide.showGitSides(entry, sides),
    timeoutMs = ide.gitChangesTimeoutMs, gitExe = exe)
  if id == 0:
    let sides = loadChangeDiffSync(ide.gitChanges.snapshot, live, gitExe = exe)
    ide.showGitSides(entry, sides)
    return (sides.ok, if sides.ok: "Compared " & sides.title else: sides.error)
  ide.gitChangesDiffReqId = id
  ide.gitChangesDiffInFlight = true
  (true, "Loading " & entry.displayPath & "...")

proc finishMutation(ide: IdeForm, isStage: bool, reqId: int, res: GitOpResult) =
  var idx = -1
  for i, op in ide.gitChangesPendingOps:
    if op.opId == reqId: idx = i
  if idx >= 0: ide.gitChangesPendingOps.delete(idx)
  ide.gitChangesOpsInFlight = max(ide.gitChangesOpsInFlight - 1, 0)
  if ide.gitChangesOpsInFlight == 0:
    ide.gitChangesBatchUnsaved.setLen(0)
  if res.ok:
    var warning = ""
    if isStage and res.warning.len > 0:
      var fresh: seq[string]
      for p in res.unsavedPaths:
        if p notin ide.gitChangesBatchUnsaved:
          fresh.add p
      if fresh.len > 0:
        warning = res.warning
        ide.gitChangesBatchUnsaved.add fresh
    if warning.len > 0:
      ide.gitChanges.setNotice(warning, isWarning = true)
      ide.say warning
    else:
      ide.gitChanges.setNotice(res.message, isWarning = false)
      ide.say res.message
  else:
    ide.gitChanges.setNotice(res.message, isWarning = true)
    ide.say res.message
  ide.syncGitBusy()
  # Re-read status after every mutation, success or not: the index may have
  # changed even when Git reported a late failure.
  ide.refreshGitChanges(keepNotice = true)
  if res.ok:
    for ed in ide.editors:
      ide.refreshGitDiff(ed)

proc entryAllPathsPending(e: GitChangeEntry, pending: HashSet[string]): bool =
  var any = false
  if e.repoPath.len > 0:
    any = true
    if e.repoPath notin pending: return false
  if e.kind == gckRenamed and e.origPath.len > 0:
    any = true
    if e.origPath notin pending: return false
  any

proc queueGitMutation(ide: IdeForm, isStage: bool, entries: openArray[GitChangeEntry],
                      gitExe: string): GitOpResult =
  if ide == nil or ide.gitChanges == nil or ide.gitChangesClosed:
    result.message = "Git Changes panel is unavailable"
    return
  let snap = ide.gitChanges.snapshot
  if not ide.gitChanges.hasSnapshot or snap.state != grsReady:
    result.message =
      if ide.gitChanges.hasSnapshot and snap.error.len > 0: snap.error
      elif ide.gitChanges.hasSnapshot: "Git repository is unavailable"
      else: "Git status is still loading"
  else:
    let sel = if isStage: stagePathsForEntries(entries) else: unstagePathsForEntries(entries)
    if sel.paths.len == 0:
      result.message = sel.message
    else:
      let pending = ide.pendingPaths(isStage)
      var todo: seq[GitChangeEntry]
      for e in entries:
        if not entryAllPathsPending(e, pending): todo.add e
      if todo.len == 0:
        result.message = if isStage: "Staging of the selected files is already in progress"
                         else: "Unstaging of the selected files is already in progress"
      else:
        let todoSel = if isStage: stagePathsForEntries(todo) else: unstagePathsForEntries(todo)
        if todoSel.paths.len == 0:
          result.message = todoSel.message
        else:
          let exe = ide.gitExeFor(gitExe)
          let gen = ide.gitChangesGen
          let cb = proc(reqId: int, kind: GitChangesJobKind, d: string, res: GitOpResult) =
            if ide.gitChangesClosed or gen != ide.gitChangesGen: return
            ide.finishMutation(kind == gcjStage, reqId, res)
          var id = 0
          if isStage:
            var unsavedKeys = initHashSet[string]()
            for ub in ide.collectUnsavedBuffers():
              unsavedKeys.incl gitPathKey(ub.absPath)
            id = requestGitChangesStage(snap.repoRoot, snap, todo, unsavedKeys, cb,
                                        timeoutMs = ide.gitChangesTimeoutMs, gitExe = exe)
          else:
            id = requestGitChangesUnstage(snap.repoRoot, snap, todo, cb,
                                          timeoutMs = ide.gitChangesTimeoutMs, gitExe = exe)
          if id == 0:
            result.message = "Git worker is unavailable"
          else:
            ide.gitChangesPendingOps.add GitChangesPendingOp(
              opId: id, isStage: isStage, repoRoot: snap.repoRoot, paths: todoSel.paths)
            inc ide.gitChangesOpsInFlight
            ide.syncGitBusy()
            let noun = if todoSel.paths.len == 1: " path" else: " paths"
            result.ok = true
            result.message = (if isStage: "Staging " else: "Unstaging ") &
                             $todoSel.paths.len & noun & "..."
            result.affectedPaths = todoSel.paths
            return
  ide.gitChanges.setNotice(result.message, isWarning = true)
  ide.say result.message

proc stageGitChanges*(ide: IdeForm, entries: openArray[GitChangeEntry],
                      gitExe = ""): GitOpResult {.discardable.} =
  ## Queues staging of the selected unstaged entries from disk (`git add --`) on
  ## the worker thread. Never silently saves open editors; the completion
  ## notice warns explicitly when a staged file has unsaved editor changes.
  ## The result reports whether the request was accepted (`ok`) or why not.
  ide.queueGitMutation(true, entries, gitExe)

proc unstageGitChanges*(ide: IdeForm, entries: openArray[GitChangeEntry],
                        gitExe = ""): GitOpResult {.discardable.} =
  ## Queues unstaging of the selected staged entries from the index only (never
  ## touches disk or open editors) on the worker thread.
  ide.queueGitMutation(false, entries, gitExe)

proc openGitChangeFile*(ide: IdeForm, entry: GitChangeEntry): bool {.discardable.} =
  ## Opens the file backing `entry` in an editor tab when available.
  if ide == nil or entry.absPath.len == 0: return false
  if entry.kind == gckDeleted and not fileExists(entry.absPath):
    ide.say "Cannot open deleted file " & entry.displayPath
    return false
  ide.jumpTo(entry.absPath, 1, 1)
