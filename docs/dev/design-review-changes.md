# Review changes before applying

Agreed on 18 December 2026 for roadmap item 6.

## What the user reviews

F2 asks for a new name. A proven local rename in the active editor can go straight
to the buffer as one ordinary undo step. A language server reply touching only
one file is insufficient proof of local scope.

For a project rename, show the number of files and changes. Selecting a file
shows its current and proposed text side by side. F7 and Shift+F7 move between
changes. Selecting a file changes only the preview. A rename must include all
references, so the user can apply the entire set or cancel. Unresolved matches
need a warning and cannot be applied. Esc and closing the window cancel.

## Keeping review and application consistent

Build the proposed text from validated edits against each open buffer or closed
project file. Count duplicate spans once. Refuse conflicting spans. The proposed
text shown in the preview is what Apply must produce. If a target has changed
while the window was open, stop and let the user run F2 again.

Keep open editors unsaved. Write closed units atomically, preserving their
encoding marker and line endings. If a later write fails, restore earlier writes
only where the contents still match what NimRAD wrote. Identify any file that
could not be restored so the user knows where to look.

Undo and Redo must cover the whole rename, including closed files. Check every
target first. A newer edit in another tab or an external disk change must never
be overwritten. Keep ordinary editing and designer undo independent.

## Verification

- Cancel and compare the original buffer text, dirty state, undo history and disk bytes.
- Exercise identical file names in different directories, Unicode before a match,
  a first-line match after a UTF-8 BOM, and CRLF files.
- Change a target during preview and between writes. Inject a second-file failure
  during Apply, Undo and Redo. Check rollback and the diagnostic if rollback fails.
- Try Undo from a second affected editor. Try Ctrl+Shift+Z and Ctrl+Y. Check that
  typing after the rename is undone first and an unrelated editor keeps its history.
- Try two consecutive project renames, reopening a closed unit, switching projects
  and receiving a language server reply after switching tabs.

Replace in Files will reuse the preview. Its selection rules are a separate design.
