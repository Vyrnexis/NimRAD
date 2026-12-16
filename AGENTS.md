# Agent Guidelines (NimRAD)

## Working Mode: Conductor

- Act as a **conductor** for multi-step work: plan first, delegate well-scoped tasks to subagents, and review results via `git diff` and test output.
- **Small jobs** (a quick fix, single-file edit, or pure question): do them directly—delegating costs more than it saves.
- **Model & thinking selection:** Use subagents across **Claude** (`Sonnet`, `Opus`) and **Antigravity** (`Hydrogen`, `Neon`) via `delegate_task`, choosing the right model and thinking level for each task's complexity (lighter models/effort for search and routine edits; stronger models/higher effort for architecture, tricky bugs, and deep reviews).
- **Parallel subagents:** Either assign disjoint files and let the conductor make the commits, or use `isolation: "worktree"` so each builder produces clean, non-conflicting changes.
- Fix small review findings directly rather than spawning a new delegate.
- Keep replies concise.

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
