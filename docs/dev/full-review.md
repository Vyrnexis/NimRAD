# Full review, December 2026

A review of NimRAD after component stage 6, made together with the one of nimvcl
(`docs/dev/full-review.md` there). Every finding was checked with a program, a test or a
trace through the code. What was wrong is fixed and the open decisions
are settled (see the changelogs of 0.14.0 and 0.14.1). This page keeps the counts for the
port.

## For the Nimony port

Counts for `src/ide`.

| What | Where | What it means |
|---|---|---|
| Exceptions with a message | `raise` about 220 times in 22 files, `except X as e` 125 in 33, `try` 363 in 67 | The largest part. `project.nim` tells the user what is wrong with the text of the exception |
| Threads | 17 workers in 15 files, `{.cast(gcsafe).}` 30 times in 13 | Each has the same shape (request, cancel flag, `runOnUi`). One shared helper would leave a single thing to port |
| JSON | 11 files | Settings, project files, recovery copies and the language server. Depends on what Nimony offers |
| `osproc` | 2 files | Everything else goes through `proctree.nim`, which calls the system itself |
| C calls | 46 in 7 files | `proctree`, `pty`, `fileio`, `osshell`, `filewatch`: plain functions, little work |
| Catching Defects | `quickpreview.nim`, `mainform.nim` | An index error ends a Nimony program |
| nil | about 1,300 checks in 79 files | Nimony wants `nil ref` in the type |
| Global variables | 37 blocks in 27 files | The state of the workers; guarded by locks today |
| Code templates | `templates/`, `codegen.nim`, `unitimports.nim` | The programs NimRAD writes use `loadForm` and `{.push.}`; they change with nimvcl |

There are no macros, no `strformat` and no regular expressions from the standard library, and only 21 methods.
