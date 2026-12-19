## Edit > Undo Branches: the alternate undo branches of the active editor, kept
## by `undobranches`. See "Branching undo design" in
## docs/dev/design-editor-workflows.md. The window is a hook (`showBranches`;
## `idedialogs` has the real one), so tests drive the same code.

import nimvcl
import ./[ideform, uniteditor, changebatch]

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
