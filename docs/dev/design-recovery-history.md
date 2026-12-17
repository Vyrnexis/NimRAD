# Design: recovery and local history

Agreed with the user on 2026-12-17. Roadmap item "Recovery and local history" (0.12.0, Phase B).

Today NimRAD keeps no copy of unsaved work: a crash, kill or power loss loses it. Saves are already atomic (`fileio.writeFileAtomic`), and the save conflicts R1, R2 and R19 are fixed.

## A. Recovery of unsaved work

- **When:** a code or form editor with unsaved changes writes a recovery copy shortly after typing pauses (about 2 s idle), and at least every 30 s while typing continues. A copy is written only when the text changed since the last copy (track a text version per editor). Writing happens from the IDE's idle hook and must never stall typing: skip the write while the IDE is busy painting or lexing large files, and keep work per tick small.
- **What:** the code text (`.nim`) and, for a modified form, its form text (`.nif` as the designer would save it). Each copy has a small JSON manifest: unit name, original file path, time of the copy, and the size, mtime and SHA-1 of the file on disk when editing began (so the dialog can tell whether the disk changed since).
- **Where:** `<settings dir>/recovery/<sha1 of the canonical .nimproj path>/` (folders 0700, files 0600, links refused). Nothing is written into the project folder.
- **Sessions (as built):** every IDE window that opens the project is a session with a random id and a `<session>.session` marker naming its process (pid and, on Linux, its start time). A copy is `<session>.<unit>.json` (the manifest, published atomically last) naming immutable payloads `<session>.<unit>.<gen>.nim|.nif` with their size and SHA-1. The generation before the published one stays; older ones are deleted only after the folder is synced (a failed sync deletes nothing; where the system has no folder sync, the kept generation is what a lost folder update falls back to). Restored copies go only after the window's own copy of the text was published with a sync that worked. A window deletes only its own copies and the ones restored into it; copies of sessions whose process is gone are offered on open, and their stray files are swept: generations older than the published one (only when the published copy's payloads are there as written; otherwise the copy and all it has are put aside) and temporary files older than a day are deleted, anything else that may hold text is put aside.
- **Restored, not yet copied again (as built):** when the window a copy was restored into cannot write its own copy, the crashed copy stays and gets a `<session>.<unit>.adopted` mark naming the window and its process; while that window runs, other windows neither offer, restore nor discard the copy.
- **Save Project As (as built):** nothing is moved or copied. Before anything is renamed, the new key's folder gets `<old key>.former` (the program unit's old and new name); when it cannot be written, or the store goes through a link, the project is not renamed. The redirects are kept for good and followed back through every rename, each key once (a rename back is no loop). Copies under every earlier key are offered, swept and restored from where they are, also those a window still on the old name writes later. A unit's history is read from the project's key and every earlier one, newest first: the program unit under the name it had there, any other unit under its own name except where that name was the program's (a unit later given the program's earlier name is another unit). Clear, the cleanup at opening and a unit's removal cover all of them; a unit's rename moves its versions from earlier keys into the project's history under the new name. New versions go to the current key only, published under a name no file has (the next millisecond when another process took it).
- **Saves are verified:** after a save, every file written is compared byte for byte with what was written (in chunks, any size); a file that differs stays unsaved.
- **New files' permissions:** a file the IDE creates gets what a file made at that moment in that folder gets (a probe file is made with 0666 and removed), so the current umask and default ACLs apply; the temporary file is 0600 until it is written.
- **Deleted:** when the editor is saved, when the user chooses Discard on close, when an editor closes without changes, and on a normal quit. Anything left behind means NimRAD stopped unexpectedly.
- **On opening a project** with leftover copies, a **Recover unsaved changes** dialog lists each file with its time and a disk status: "file unchanged since" or "file changed on disk since". Per row:
  - **Restore:** opens the unit and puts the recovered text in the editor as unsaved changes (one undo step back to the disk text). The file on disk is not touched.
  - **Save as copy...:** writes the recovered text beside the original (default name `<unit>.recovered.nim` / `.nif`), leaving editor and original alone.
  - **Discard:** deletes that recovery copy.
  - Later, when side-by-side diff exists: **Compare**.
  Closing the dialog without choosing keeps the copies for next time.
- External read-only tabs are never recovered.

## B. Local history of saved versions

- **What:** every successful save also stores the saved content under `<settings dir>/history/<project key>/<unit>/<UTC timestamp>.nim` (or `.nif`). A save identical to the newest kept version (SHA-1) is skipped.
- **Retention:** last 50 versions per file, nothing older than 30 days, at most 50 MB per project; oldest go first. Cleanup runs off the UI thread when a project opens.
- **UI:** **File > Local History...** and the editor tab context menu. It lists the versions of the active file with time and size. Actions: **Open** (read-only tab), **Restore** (replaces the editor text as one undo step, not saved), **Save as copy...**, later **Compare**.
- **Settings (Editor Options):** recovery on/off, history on/off, the three limits, and "Clear history for this project".

## Known limitations

- **Two IDE processes on one project's history.** The newest version of each file is cached per process; a save is skipped as identical only after the folder is listed again, so a version the other process kept is never taken for this one, and a version never replaces one the other kept in the same millisecond. The rest is not coordinated across processes: retention and Clear in one process do not wait for saves in the other (each deletion is of one version, never of a folder with what is in it), and the version order between two processes follows their clocks.
- **Hard links.** A version is published with a hard link (no replacing); on a file system without hard links it is a rename after a look, which two processes in the same millisecond could still race.
- **Process liveness.** A session counts as running while a process with its id exists, unless its start time is known to differ (Linux `/proc`). Elsewhere (macOS, other systems) a crashed session whose process id was reused by a running program is offered only once that program ends. On Windows only "no such process" ends a session; access denied counts as running.
- **Quarantine.** A manifest the IDE cannot read (or found under another copy's name), its payloads, payloads never published and generations newer than the published one go to `recovery/<key>/quarantine/` (not shown in any dialog) and are deleted 30 days after they were put there.
- **Restore when the store fails.** If the adopted mark cannot be written either (the store is failing), another window may still offer the crashed copy; the restoring window says so.
- **Save Project As with a window still on the old name.** That window keeps writing its copies and history under the old key; its copies are offered under the new name after it ends, and its versions show in the new name's history.
- **A new project at a former path.** Keys are paths: a project created later at a path the project had before shares that key, so its copies and versions also show in the renamed project (and its Clear covers them).
- **A store through a link blocks Save Project As.** With a link inside the recovery or history store, the project cannot be renamed (the copies under the old name could not be found afterwards); the error says so.
- **A unit's rename while another window is on the old project name.** The versions that window keeps of the unit under the old key after the rename stay under the unit's old name there.
- **Retention per key.** The size limit applies to each key's history on its own, so a renamed project can keep up to the limit under each name it had.
- **Restore** into an editor with other unsaved changes is refused (both versions are kept); save or discard first, or use Save as Copy.

## Build plan

One branch, atomic commits: recovery store and idle snapshots; recovery dialog; history store and retention; history window; settings. Tests for each part (crash simulated by leaving copies and reopening; retention limits; disk-changed status; no writes for external tabs; no recovery files after a clean quit).
