# Editor workflows for NimRAD 0.12.0

The scope expanded on 18 December 2026 after reviewing [Nev](https://github.com/Nimaoth/Nev/tree/2261146e5da4bec568432179019604a95d5638b4). These are acceptance criteria for planned work. Track completion in the [roadmap](roadmap.md). Keep the existing line-based buffer. No search feature requires ripgrep, a shell or a platform-specific package.

## Search and Replace in Files

Run file discovery and scanning on a worker. Capture unsaved text on the UI thread. A newer query, project change or closed window invalidates previous deliveries. Keep native matching and ignore rules across Linux, Windows and macOS. Measure latency until the UI can respond as well as total search time.

The Messages list shows matching lines. Replacement needs every individual span, even after the first hit on a line or beyond the displayed excerpt. Keep source identity and exact offsets. Report skipped files and truncated results explicitly. Never present an incomplete scan as all matches.

Reuse the [review window and transaction](design-review-changes.md). Check matches individually or by file. Show the proposed result for the checked matches and the exact replacement count. Preserve BOM, line endings and unsaved buffers. Revalidate every selected source before writing. Cancel leaves everything untouched. Undo and Redo cover the entire selection. Test duplicate hits, overlapping or zero-length matches, Unicode, changed files and rollback on write failure.

## Navigation and reload

- Preview the Quick Open destination with a highlighted line and nearby code. Prefer unsaved text. Defer disk access until selection settles, bound reads and ignore stale replies. Esc leaves navigation history, recent files, tabs and caret unchanged. Keep command search and small windows compact.
- Reload a clean externally edited code file through a bounded diff. Map bookmarks, collapsed folds and the carets to surviving lines, and keep the folds through undo and redo of the reload. Treat reload as one undo group and mark the new text saved. Undo leaves the previous text unsaved. Keep conflict handling for dirty files. Fall back safely for encoding changes, excessive differences and timeouts.
- Expose alternate undo branches with a bounded history and a preview. Keep the saved version identifiable. Never replay part of a coordinated project edit. Verify branch selection, pruning, reload, save, close and reopening with multiple participants. Keep crash recovery and local history independent.

### Branching undo design

No nimvcl change is needed. A `CodeModel` drops its redo steps when an edit follows an undo, and tells nobody, but it already tells a change listener enough to keep the branch outside the model: every undo step has a unique id (`undoTopId` / `redoTopId`), the way `bookmarks` and `foldkeeper` follow history, and `onSplice` runs before each raw replacement, so the removed text can be recorded.

- **Capture.** A `BranchKeeper` per code editor (`src/ide/undobranches.nim`) recognises, from the step ids, the first Undo away from the newest state (an *excursion*). It records the splices of that undo and applies their inverses to a copy of the lines, which gives the text before the Undo (the tip) without undoing or redoing anything in the editor. Further Undo and Redo keep the excursion; Redo back to the tip ends it. An edit that starts while the excursion holds redo steps discards them: the tip text becomes a branch (text, when, the step where it left the history, whether that text was the saved version, whether it holds a coordinated step). Rolling back a coordinated step that left a discarded redo step in an editor cancels the excursion, so a failed Rename never appears as a branch. A load or reload that clears the history clears the branches.
- **Bounds.** At most 10 branches and 8 MB of text per editor, the oldest first; a text over 4 MB is not kept. Identical texts are one branch. Branches live as long as the tab and are not written anywhere: crash recovery and local history are unaffected, and closing or reopening a file starts with none.
- **Listing and preview.** **Edit > Undo Branches...** lists the branches, newest first, with when they were abandoned, their size, how many lines differ from the editor now and whether that was the saved text. Preview opens the existing side-by-side comparison of the branch against the current text and changes nothing.
- **Restore.** Restore replaces the text with `setCodeText`: the lines that differ are replaced hunk by hunk, so bookmarks and markers follow their lines, and the whole is one ordinary undo step on top of the history, unsaved. Undo returns to the text before, and the redo steps that existed at that moment become a new branch, so nothing is lost by switching. Folds, carets and breakpoints are treated as in any other edit that changes those lines.
- **Coordinated edits.** A restored text is never allowed to replay or drop part of a project-wide step. Restore is refused, with a message, when the branch itself holds a step of a coordinated change (Rename, Replace in Files; that change is undone in the other files and detached from the editor, so it cannot be replayed in this file alone), or when a coordinated step recorded after the branch left the history is still applied (restoring would take away this file's part of it; Undo it first). Preview is always possible. Restoring is itself an edit, so it detaches the same undone coordinated steps any edit does, and the existing guards keep later Undo and Redo of other steps consistent.
- **Out of the first milestone.** Branches of the form text view, the designer and read-only files; branches kept across sessions; pruning by age; choosing a state inside a branch.

## Project tools

- Distinguish staged, unstaged and unsaved changes. Show HEAD versus index, index versus disk and disk versus editor. Allow a file in multiple groups. Stage and unstage selected paths with explicit disk semantics. Cover initial commits, renames, deletions, conflicts, unusual file names and missing Git. Do not silently save an editor. Exclude destructive reset and discard commands.
- Give build and run profiles stable IDs and isolated outputs and caches. Keep structured arguments. Display the executable, allow favourite profiles and rerun the last selection. Handle changed or removed profiles explicitly.
- Keep test discovery separate from result updates. Retain expansion and selection while durations and failures update. Rerun failures and navigate to assertions without losing build output.
- Measure language server bytes and latency before and after incremental sync. Negotiate capabilities, retain batching, and use full sync for servers requesting it. Verify document reconstruction through Unicode edits, paste, undo, redo and reconnect. Preserve existing UTF-16 conversions and validate source positions.

## Delivery

Finish reviewed rename before integrating replacement. Build native search and Quick Open independently. Verify history compatibility before integrating reload and branching undo. Git, profiles, tests, language server changes and designer preview each get targeted tests and independent review. Full suites, Linux CI and the two repository-wide reviews remain required. Debugger and AI work stay in a later cycle.
