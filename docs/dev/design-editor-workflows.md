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

## Test explorer (first milestone)

Scope: Nim `std/unittest` suites, plus any other test program judged by its exit code. No debugger, no coverage, no watch mode.

**Discovery** (`testscan`, pure, no UI). Test files are the `.nim` files under the project's `tests/` or `test/` folder (recursive, depth 4, at most 2000 files, never `nimcache`, hidden or output folders) named `t*.nim`, `test*.nim` or `*_test.nim`, so helpers such as `tests/headless.nim` are not listed. A file under 1 MB is scanned line by line for `suite "name":` and `test "name":` with a literal name (the line is kept); loops and templates that make names at run time show up only after a run. A file that does not import `unittest` is one test, passed when it exits with 0. Discovery produces a list of declared files and tests and never touches results.

**Result tree** (`testmodel`, pure). One node per file, suite and test with an id that is never reused or renumbered. Discovery and results are two inputs to the same tree: `applyDiscovery` adds or marks nodes, `applyEvent` records pass, fail, skip and the failed checks. A refresh or rerun keeps every node and its result, so the tree does not jump. A node that disappears from the source and has no result is dropped; one with a result stays until its file runs again. Status of a file or suite is derived from its children. Durations are those of the compile and the run of a file, as `unittest` prints no time per test.

**Running a file.** Compile with the build the active profile describes (`compileArgsFor` with the profile's mode, compiler arguments, project flags and defines), the main file being the test file, into `<profile output>/tests/bin/<relative path>` with its own nimcache (`<profile output>/tests/nimcache`, or `tests` below a custom profile nimcache), so the program's build stamp and cache stay valid. The run uses the profile's working directory and no profile run arguments. Both steps go through `builder` (`compileFile`, `runProject`), which gives the same one-job-at-a-time rule, kill of the whole process tree and delivery on the UI thread as Run. Files are queued one after another (`Run All`), compile errors are parsed like build messages and listed under their file, a failed or cancelled compile stops only that file.

**Output parsing** (`testparse`, pure, streaming). `[Suite] name`, then `[OK]`, `[FAILED]` or `[SKIPPED] name` per test (indented in a suite, not outside one). Lines before a status line belong to that test: `file.nim(line, col): Check failed: expr` and its indented continuation lines are failures with a location (`Unhandled exception` takes the innermost own frame of the trace before it); other lines are test output. A program that dies without a status line (`require`, a crash, a timeout, a stop) leaves its pending lines and exit code on the file node as an aborted run. A trailing ` (0.12s)` is read as the duration. ANSI colours are stripped.

**UI.** A "Tests" tab beside Messages, Output and Search, built on the same pattern as the search results: its own model, its own tree, no clearing by a build, no clearing of build output by a test run. Compile and run output of tests is kept per file in the tree's details pane, never in Messages or Output. Toolbar: Run (selected node, else the file of the active editor), Run All, Rerun Failed, Stop, Refresh, and a summary (`12 passed, 2 failed, 1 skipped`). Tree rows are file > suite > test > failed checks; a double click on a failed check, a test or a file opens the editor at that line. Run > Run Test File, Run All Tests, Rerun Failed Tests and Test Explorer (which opens the Tests page) are actions (so also in the command palette); Stop is Program Reset.

**Rerun.** Failed tests are grouped by file and passed to the program as `Suite::test` filters (`unittest` command line); a file that failed as a whole (compile error, abort, script-style test) runs entirely. A suite or test selected in the tree runs only itself. Rows not run keep their previous result.

**Not in this milestone:** per-test durations, tests in non-`unittest` frameworks, background discovery on a worker, rerun on save, debugging a test.

## Delivery

Finish reviewed rename before integrating replacement. Build native search and Quick Open independently. Verify history compatibility before integrating reload and branching undo. Git, profiles, tests, language server changes and designer preview each get targeted tests and independent review. Full suites, Linux CI and the two repository-wide reviews remain required. Debugger and AI work stay in a later cycle.
