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

## Project tools

- Distinguish staged, unstaged and unsaved changes. Show HEAD versus index, index versus disk and disk versus editor. Allow a file in multiple groups. Stage and unstage selected paths with explicit disk semantics. Cover initial commits, renames, deletions, conflicts, unusual file names and missing Git. Do not silently save an editor. Exclude destructive reset and discard commands.
- Give build and run profiles stable IDs and isolated outputs and caches. Keep structured arguments. Display the executable, allow favourite profiles and rerun the last selection. Handle changed or removed profiles explicitly.
- Keep test discovery separate from result updates. Retain expansion and selection while durations and failures update. Rerun failures and navigate to assertions without losing build output.
- Measure language server bytes and latency before and after incremental sync. Negotiate capabilities, retain batching, and use full sync for servers requesting it. Verify document reconstruction through Unicode edits, paste, undo, redo and reconnect. Preserve existing UTF-16 conversions and validate source positions.

## Delivery

Finish reviewed rename before integrating replacement. Build native search and Quick Open independently. Verify history compatibility before integrating reload and branching undo. Git, profiles, tests, language server changes and designer preview each get targeted tests and independent review. Full suites, Linux CI and the two repository-wide reviews remain required. Debugger and AI work stay in a later cycle.
