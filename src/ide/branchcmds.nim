## Edit > Undo Branches: the alternate undo branches of the active editor, kept
## by `undobranches`. See "Branching undo design" in
## docs/dev/design-editor-workflows.md. The window is a hook (`showBranches`;
## `idedialogs` has the real one), so tests drive the same code.

import std/[strutils, times]
import nimvcl
import ./[ideform, uniteditor, changebatch, comparecmds, reloaddiff]

proc restoreBranch*(ide: IdeForm, ed: UnitEditor, serial: int): ActResult =
  ## The code of `ed` becomes the text of the branch as one undo step (unsaved).
  ## The branch is not lost by that: Undo brings the text before back, and the
  ## redo steps that existed are a branch of their own.
  if ed == nil or ed.branches == nil or ed.isExternal: return (false, "No undo branches here")
  let b = ed.branches.find(serial)
  if b == nil: return (false, "The branch is gone")
  if ed.code.readOnly: return (false, "The editor is read-only")
  let why = ide.branchRestoreBlock(ed, b)
  if why.len > 0: return (false, why)
  if not ed.restoreBranchText(b.text):
    return (false, "The editor holds this text already")
  ed.branches.drop serial
  ide.actionsDirty = true
  result = (true, "Restored undo branch " & $serial & " of " & ed.unitName)
  ide.say result.msg

proc changeText(cur: seq[string], b: UndoBranch): string =
  ## What restoring `b` does to the lines `cur`: "+3 -2 lines", or "same text".
  var lim = reloadLimits
  lim.timeoutMs = 100
  let d = diffLines(cur, b.text.split('\n'), lim)
  if d.reason != frNone: return "many lines"
  var added, removed: int
  for h in d.hunks:
    added += h.newCount
    removed += h.oldCount
  if d.hunks.len == 0: "same text"
  else: "+" & $added & " -" & $removed & " lines"

proc noteOf(ide: IdeForm, ed: UnitEditor, b: UndoBranch): string =
  var parts: seq[string]
  if b.saved: parts.add "saved version"
  if ide.branchRestoreBlock(ed, b).len > 0: parts.add "preview only: project-wide change"
  parts.join(", ")

proc undoBranchRows*(ide: IdeForm, ed: UnitEditor, bs: seq[UndoBranch]): seq[BranchRow] =
  var cur = newSeqOfCap[string](ed.code.lineCount)
  for i in 0 ..< ed.code.lineCount: cur.add ed.code.lineAt(i)
  for b in bs:
    result.add BranchRow(time: b.stamp.local.format("yyyy-MM-dd HH:mm:ss"),
                         lines: $b.lineCount, change: changeText(cur, b),
                         note: ide.noteOf(ed, b))

proc undoBranchAct*(ide: IdeForm, ed: UnitEditor, b: UndoBranch, a: UndoBranchAction): ActResult =
  if ed.branches == nil or ed.branches.find(b.serial) == nil: return (false, "The branch is gone")
  case a
  of ubPreview:
    result = ide.compareVersion(ed, false, b.text, "Undo branch " & $b.serial)
  of ubRestore:
    result = ide.restoreBranch(ed, b.serial)

proc showUndoBranches*(ide: IdeForm, ed: UnitEditor = nil): bool {.discardable.} =
  ## Edit > Undo Branches: the branches of the active editor, to preview or
  ## restore.
  let e = if ed != nil: ed else: ide.activeEditor
  if e == nil or e.isExternal or e.branches == nil:
    ide.say "Undo Branches: open a unit of the project first"
    return false
  let bs = e.branches.branches
  if bs.len == 0:
    ide.say "No undo branches in " & e.unitName & " yet: one appears when you edit after Undo"
    return false
  if ide.showBranches == nil: return false
  ide.showBranches("Undo Branches - " & e.unitName, ide.undoBranchRows(e, bs),
    proc(i: int, a: UndoBranchAction): ActResult =
      if i < 0 or i >= bs.len: return (false, "")
      ide.undoBranchAct(e, bs[i], a))
  true
