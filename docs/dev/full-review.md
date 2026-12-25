# Full review, December 2026

A review of NimRAD after component stage 6, made together with the one of nimvcl
(`docs/dev/full-review.md` there). Every finding was checked with a program, a test or a
trace through the code. What was wrong is fixed (see the changelog). This page keeps what
is left.

## Decisions to make

These change behaviour, so nothing was done yet.

| # | Now | Recommendation |
|---|---|---|
| 1 | The Anchor Editor keeps the old value without a word when **Space** is not a number | Mark the field and keep the window open |
| 2 | The labels of Project Options, IDE Options, Build Profiles, Find in Files and the Anchor Editor are not tied to their fields, so screen readers do not name the fields | Set `focusControl` on each label; this can also give them `Alt` keys |
| 3 | Find in Files closes when OK is pressed with an empty text | Keep it open, or disable OK |
| 4 | A test file is shown as aborted when one test failed and the program printed something after its last test | Look at the exit code only when the output has a failed check outside a test |
| 5 | `occurrences.nim` and `refactor.nim` each have their own copy of the code that skips strings, characters, numbers and comments | Move it to `nimsource.nim`; a good step before the port |
| 6 | Opening a folder can run programs it names: Git runs the `clean` filters of the repository's own configuration, and the language server runs `config.nims`. This matters for unpacked archives; a clone brings no Git configuration | Ask once per folder whether it is trusted, and start neither before that. Just turning the filters off would show every file of a git-crypt repository as changed |
| 7 | Project Options accepts compiler flags with a stray word (`-d release`), which Build Profiles refuses | Refuse it there too |
| 8 | On Windows and macOS, the paths the language server sends are compared letter by letter, so another case of a drive or folder name would hide its messages. Read in the code only, not seen | Compare with `fileKey` |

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
