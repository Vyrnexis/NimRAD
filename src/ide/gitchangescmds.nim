## IDE commands and wiring for the Git Changes panel:
##
## * Collects open unsaved editor buffers (`.nim` code and `.nif`/`.nfm` form
##   buffers) without ever saving or switching views.
## * Refreshes the `GitChangesPanel` snapshot (Staged, Unstaged, Unsaved).
## * Opens side-by-side diffs via NimRAD's `DiffView` (`showDiffPair`) for
##   HEAD vs Index, Index vs Disk, and Disk vs Editor.
## * Executes non-destructive Stage (`git add --`) and Unstage
##   (`git reset HEAD --` / `git rm --cached -f --` on unborn HEAD) operations
##   with explicit on-disk semantics and explicit unsaved-editor warnings.

import std/[os, sets]
import nimvcl
import ./[gitchanges, gitchangespanel, project, uniteditor, ideform, ideeditors]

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

proc refreshGitChanges*(ide: IdeForm, gitExe = "git", keepNotice = false) =
  ## Re-queries Git status and open unsaved buffers and updates the panel.
  if ide == nil or ide.gitChanges == nil: return
  ide.gitChangesDirty = false
  let snap = buildGitStatusSnapshot(ide.gitChangesDir(), ide.collectUnsavedBuffers(),
                                    gitExe = gitExe)
  ide.gitChanges.setSnapshot(snap, keepNotice = keepNotice)
  if snap.state == grsReady:
    ide.gitBranch = snap.branch
    ide.setPart(spGit, if snap.branch.len > 0: "git: " & snap.branch else: "")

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
  let targetKey = pathKey(entry.absPath)
  for ub in ide.collectUnsavedBuffers():
    if pathKey(ub.absPath) == targetKey:
      result.editorText = ub.text
      return

proc compareGitChange*(ide: IdeForm, entry: GitChangeEntry,
                       gitExe = "git"): ActResult {.discardable.} =
  ## Opens NimRAD's `DiffView` modal for `entry`:
  ## * Staged -> HEAD vs Index
  ## * Unstaged -> Index vs Disk
  ## * Unsaved -> Disk vs Editor
  if ide == nil or ide.gitChanges == nil:
    return (false, "Git Changes panel is unavailable")
  inc ide.compareGeneration
  let live = ide.liveEntryForDiff(entry)
  let sides = loadChangeDiffSync(ide.gitChanges.snapshot, live, gitExe = gitExe)
  if not sides.ok:
    ide.gitChanges.setNotice(sides.error, isWarning = true)
    ide.say sides.error
    return (false, sides.error)
  if sides.noChanges:
    let msg =
      if entry.kind == gckRenamed:
        "No content changes (renamed " & entry.displayPath & ")"
      else:
        "No changes"
    ide.gitChanges.setNotice(msg, isWarning = false)
    ide.say msg
    return (false, msg)
  var diff = lineDiff(sides.leftText, sides.rightText)
  if diff.changes.len == 0:
    ide.gitChanges.setNotice("No changes", isWarning = false)
    ide.say "No changes"
    return (false, "No changes")
  if ide.showDiffPair != nil:
    ide.showDiffPair(sides.title, sides.leftCaption, sides.rightCaption,
                     sides.fileName, move(diff))
  elif ide.showDiff != nil:
    ide.showDiff(sides.fileName, sides.leftCaption, move(diff))
  result = (true, "Compared " & sides.title)
  ide.say result.msg

proc stageGitChanges*(ide: IdeForm, entries: openArray[GitChangeEntry],
                      gitExe = "git"): GitOpResult {.discardable.} =
  ## Stages selected unstaged entries from disk (`git add -- <paths>`).
  ## Never silently saves open editors; surfaces an explicit warning when any
  ## staged file has unsaved changes in an open editor.
  if ide == nil or ide.gitChanges == nil:
    result.message = "Git Changes panel is unavailable"
    return
  var unsavedKeys = initHashSet[string]()
  for ub in ide.collectUnsavedBuffers():
    unsavedKeys.incl pathKey(ub.absPath)

  result = stageEntriesSync(ide.gitChanges.snapshot, entries,
                            unsavedKeys = unsavedKeys, gitExe = gitExe)
  if result.ok:
    ide.refreshGitChanges(gitExe = gitExe, keepNotice = true)
    for ed in ide.editors:
      ide.refreshGitDiff(ed)
    if result.warning.len > 0:
      ide.gitChanges.setNotice(result.warning, isWarning = true)
      ide.say result.warning
    else:
      ide.gitChanges.setNotice(result.message, isWarning = false)
      ide.say result.message
  else:
    ide.gitChanges.setNotice(result.message, isWarning = true)
    ide.say result.message

proc unstageGitChanges*(ide: IdeForm, entries: openArray[GitChangeEntry],
                        gitExe = "git"): GitOpResult {.discardable.} =
  ## Unstages selected staged entries from the index only (never touches disk
  ## or open editors).
  if ide == nil or ide.gitChanges == nil:
    result.message = "Git Changes panel is unavailable"
    return
  result = unstageEntriesSync(ide.gitChanges.snapshot, entries, gitExe = gitExe)
  if result.ok:
    ide.refreshGitChanges(gitExe = gitExe, keepNotice = true)
    for ed in ide.editors:
      ide.refreshGitDiff(ed)
    ide.gitChanges.setNotice(result.message, isWarning = false)
    ide.say result.message
  else:
    ide.gitChanges.setNotice(result.message, isWarning = true)
    ide.say result.message

proc openGitChangeFile*(ide: IdeForm, entry: GitChangeEntry): bool {.discardable.} =
  ## Opens the file backing `entry` in an editor tab when available.
  if ide == nil or entry.absPath.len == 0: return false
  if entry.kind == gckDeleted and not fileExists(entry.absPath):
    ide.say "Cannot open deleted file " & entry.displayPath
    return false
  ide.jumpTo(entry.absPath, 1, 1)
