# Review changes before applying

How a project-wide rename or replacement is reviewed, applied and undone. Built in 0.12.0.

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

## Coordinated history

A change to several files is one shared step. In each open editor that takes
part it sits at that editor's own native undo step. A Replace in Files that
changes only closed files is anchored right after the native step that was on
top in the active editor; with no active editor it belongs to the editor-less
history. Applying one drops only the undone disk-only steps of the same
anchor; the redo of other editors stays. Native step ids only grow, so they
order native and shared steps.

- Undo and Redo in an editor take native steps only while those are newer than
  every shared step in that editor. The nearest shared step is a boundary that
  native history never crosses, whatever happens to it.
- A shared step reached from one editor must also be the next shared step in
  every other open editor that takes part (a disk-only step counts in its
  anchor editor). Otherwise nothing changes and the step that must go first is
  reported; it is not offered to be forgotten.
- A shared step runs only for all of its files or not at all. Each target is
  checked against what the step recorded: closed files must still be closed and
  hold the exact bytes, open files must still be the same editor and buffer.
  Whether a hidden form text view would be offered for a new replacement does
  not matter here.
- A conflict that can be resolved (a file opened or closed, changed on disk, or
  an editor changed) keeps the step. Nothing changes and the reason is shown.
  Closing the file or reverting the change lets the same step run again.
- A step that can never run again (a participant closed or lost its history,
  or the editor no longer holds the step where it was recorded) is reported the
  same way.
- In both cases the user can choose "Undo (Redo) Only This File". This forgets
  the shared step for every file and then steps this editor natively if no
  other shared step is next. The other files stay as they are and keep their
  own history. Cancel, the default, keeps the step. Nothing is ever forgotten
  without that choice; the next shared step is never run by the same command.
- Shared steps in one editor are ordered by their place in its history (the
  native step id; a disk-only step right after its anchor), not by when they
  were recorded: a disk-only step applied after Undo is redone first.
- A form text target is also refused while the designer holds changes made
  after the text view was last loaded from or built into the form: stepping the
  text would bring back the old text and lose them on save.
- Ctrl+Z and Ctrl+Y after Ctrl+K end the chord and step the shared history too.
- While that question is open, a Replace in Files search that finishes waits:
  its review opens after the answer, and a rename reply is dropped. The answer
  applies only if the step is still in the history and still next in this
  editor; otherwise nothing is forgotten.
- Two paths are one file when the file system says so: an existing file is
  identified by device and file id (inode, or volume and file index on
  Windows), so links and differently spelled names agree. A path that does not
  exist yet falls back to its canonical text, compared exactly, with case
  folded only on Windows; no Unicode normalisation is guessed (on macOS such
  names stay distinct until file ids say otherwise). One helper (`fileKey`, and `isInside` for folders) decides this
  for exclusions, the output folder, project membership, editor lookup and step
  participants alike.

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

Replace in Files uses the same review window, with matches chosen one by one or by file.
