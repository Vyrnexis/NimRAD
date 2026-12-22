# Agent Guidelines (NimRAD)

## Working Mode: Conductor

- Act as a **conductor** for multi-step work: plan first, delegate well-scoped tasks to subagents, and review results via `git diff` and test output.
- **Small jobs** (a quick fix, single-file edit, or pure question): do them directly—delegating costs more than it saves.
- **Model & thinking selection:** Default subagents to **Gemini Helium** (`Low` for search/exploration, `Medium`/`High` for scoped edits/tests; `delegate_task` `gemini-helium` for worktrees), use **Gemini Neon** (`Medium`/`High`) or `Orchestrator (Neon)` for planning and primary diff reviews, and reserve partner **Claude 5.5** (`claude-opus-5-5` / `claude-sonnet-5-5` at `medium` via Antigravity) for bounded, high-value cross-family reviews or surgical tasks. Never let subagents silently inherit Neon or Opus.
- **Parallel subagents:** Either assign disjoint files and let the conductor make the commits, or use `isolation: "worktree"` so each builder produces clean, non-conflicting changes.
- Fix small review findings directly rather than spawning a new delegate.
- Keep replies concise.

## Nim 2.4 & Tooling

- **Dialect target:** Nim 2.4 (`nim` 2.4.x). Use the Nim 2.x skills (`nim-style-guide`, `nim-error-handling`, `nim-ownership-hooks`, `nim-testing`, etc.); reserve `nimony-lang` and `nimonyplugins` for Nimony porting/spikes.
- **MCP tools first:** Use the `nim` MCP server (`nimCheckFile`, `nimCheckProject`, `nimFindSymbols`, `nimFindReferences`, `nimFindTypeDefinition`, `nimListSymbols`) for Nim diagnostics and symbol/type lookup before grepping.
- **Nimony-ready habits:** Keep exact identifier casing, call zero-arg procs with `()`, use labeled `break` for `block`, initialize `result` explicitly, and verify new/edited modules with `--styleCheck:usages --experimental:strictDefs --experimental:strictEffects`.

## Architecture Map

- `src/nimrad.nim`: CLI entry point and app startup.
- `src/ide/mainform.nim`, `ideform.nim`, `ideui.nim`, `actions.nim`: main IDE shell, menus, docking, and command dispatch.
- `src/ide/ideeditors.nim`, `uniteditor.nim`, `codecmds.nim`, `codegen.nim`, `formatter.nim`, `refactor.nim`: code editor tabs, unit/form sync, formatting, and refactoring.
- `src/ide/formfile.nim`, `designcmds.nim`, `designerpreview*.nim`, `palette.nim`: visual form designer, NIF `.nfm` I/O, and component palette.
- `src/ide/lsp*.nim`, `nimsuggest.nim`, `codeinsight.nim`, `symbol*.nim`, `quickfix*.nim`, `codeoutline.nim`: LSP/nimsuggest integration, diagnostics, symbols, and quick fixes.
- `src/ide/project*.nim`, `build*.nim`, `test*.nim`, `toolchain.nim`, `terminal*.nim`, `pty.nim`: project management, build/run/test runners, and embedded terminal.
- `src/ide/git*.nim`, `find*.nim`, `replaceinfiles.nim`, `localhistory.nim`, `recovery*.nim`, `session.nim`: git panel/diff, project search, history/recovery, and sessions.
- `tests/`: `t*.nim` test suites; `config.nims` automatically prefers sibling `../nimvcl/src` when present.

## Commits

- **One fix or feature per commit** (atomic commits).
- Follow the existing Conventional Commits style (`feat(scope): ...`, `fix(scope): ...`, `refactor(scope): ...`, `docs: ...`, `chore(release): bump version to X.Y.Z`).
- **No trailing `Co-Authored-By:`** or other AI trailers in commit messages.

## Testing

- **During implementation:** Run only targeted tests for the code you added or changed so we don't waste tokens or time mid-flight:
  ```sh
  SDL_VIDEO_DRIVER=offscreen SDL_RENDER_DRIVER=software nim c -r tests/t<name>.nim
  ```
- **At the very end** (before pushing/finalizing): Run the full test suite:
  ```sh
  scripts/test.sh
  ```
- Always set `SDL_VIDEO_DRIVER=offscreen SDL_RENDER_DRIVER=software` when running SDL3 tests headlessly.
- When developing locally, `config.nims` picks up the sibling `../nimvcl` checkout; CI builds against the `nimvcl` version pinned in `nimrad.nimble`.

## Branching, CI & Releases

- **Cross-repo order:** If changes depend on `nimvcl`, ship `nimvcl` **first** (branch → Linux CI green → merge to `main` → tag `vX.Y.Z`) before pushing `NimRAD`, so CI can resolve the new `nimvcl` release.
- Do all code work on a **feature/fix branch**—never commit source changes directly to `main`.
- **Documentation-only changes** (`*.md`, `docs/**`, `LICENSE`, `NOTICE`) go straight to `main`: no branch, no CI wait. CI skips them.
- **Release bump on the branch:** Update `nimrad.nimble` (including the `nimvcl` version requirement when applicable), `CHANGELOG.md`, and the status line in `README.md` on the branch before merging so CI validates the release metadata.
- Push the branch and wait for **Linux CI** to pass (Windows and macOS CI jobs are experimental / allowed to fail).
- Merge into `main` using a **regular merge or rebase + fast-forward** (never squash-merge, so 1-fix-per-commit history is preserved), then create and push the `vX.Y.Z` tag.
- Never force-push `main`.
