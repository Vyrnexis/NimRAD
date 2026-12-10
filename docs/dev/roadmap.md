# NimRAD Roadmap

Planned improvements and known UX rough edges to address.

## Near-term

### 1. Auto-refresh stale `nimvcl` paths in project `nim.cfg`
- **Problem:** New projects write `--path:"...nimvcl-<ver>-..."` into `nim.cfg` once at creation time. After upgrading `nimvcl`, older projects keep pointing `nimlangserver` (and standalone `nim c`) at the old `nimvcl` version in `~/.nimble/pkgs2/`.
- **Goal:** On project open (when `nimvclPath` is empty / auto-detected), detect a stale `nimvcl-*` `--path:` line in `nim.cfg` and update it in place to the active `nimvcl` path without touching user flags or platform blocks.

### 2. Cleaner live LSP diagnostics (`[live]`) while typing
- **Problem:**
  - `LspChangeDelay` (`0.3s`) sends half-typed expressions like `self.` to `nimlangserver`, producing noisy `undeclared field: ''` and `expression '' has no type` errors.
  - Stale `[live]` diagnostics linger while `nimlangserver` is mid-recheck.
  - Unsaved `.nfm` components trigger cascading errors beyond the directly filtered `undeclared field: '<Comp>'` message.
  - `[live]` errors share the **Messages** tab with compiler build output, which can look like a build failure even when Compile/Run succeeds.
- **Goal:** Debounce/gate `didChange` during active completion or trailing `.`, clear stale line diagnostics on edit, broaden `filterFormDiagnostics` for cascading/empty transient errors, and decide whether `[live]` diagnostics belong in a dedicated **Problems** tab or filtered inside **Messages**.
