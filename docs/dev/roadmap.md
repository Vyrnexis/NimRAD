# NimRAD Roadmap

Planned improvements and known UX rough edges to address.

## Completed

- **Auto-refresh stale `nimvcl` paths in project `nim.cfg`:** `project.syncNimCfg` updates stale `nimvcl-*` `--path:` lines automatically on project open before starting `nimlangserver`.
- **Cleaner live `[live]` LSP diagnostics while typing:** gated `didChange` during active completion / trailing `.`, cleared stale squiggles on edited lines immediately, and broadened `filterFormDiagnostics` for cascading unsaved-`.nfm` errors.
