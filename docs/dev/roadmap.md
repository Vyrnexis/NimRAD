# NimRAD Roadmap

Planned work for NimRAD. Finished work is in the [changelog](../../CHANGELOG.md).

Items marked **↔** depend on companion work in `nimvcl` (see `../nimvcl/docs/dev/roadmap.md`) and ship after `nimvcl` releases its part.

**Licensing note:** Code from [drift](https://github.com/drift-editor/drift) (AGPL-3.0) and standalone [Kosmo](https://github.com/elcritch/kosmo) (GPL-3.0 as of 1.0.0) must not be copied into NimRAD or nimvcl (both MIT); use them for ideas only. [Araq/focim](https://github.com/Araq/focim) (MIT), [nimui](https://github.com/ghazalialshafi/nimui) (MIT, HaxeUI port), [ACPort](https://github.com/elcritch/ACPort) (MIT), [Merenda](https://github.com/elcritch/merenda) (BSD-3-Clause), and [terminex](https://github.com/elcritch/terminex) (BSD-3-Clause) may be ported with attribution and preserved copyright notices.

---

## Editor, Terminal & Workbench Polish

| Priority | Feature | Scope and notes | Effort |
|---|---|---|---|
| Later | Single-click file preview | One click in the Files panel shows a file in a single temporary tab (italic name); editing it, a double click or Enter keeps it. Preview tabs are not saved in the session, arrow keys do not open files, and a setting turns it off. | Medium |

## Project & Delivery Workflows

| Priority | Feature | Scope and notes | Effort |
|---|---|---|---|
| Next | Project & Form Templates (Object Repository) | Wizards for common starting points (Dialog with OK/Cancel, Tabbed App, Frame, DataModule, Console/Library) and saving custom forms/projects as reusable templates. | Medium |
| Next | App Metadata & Bundling | Project Options for application icon and version metadata, plus a **Publish / Bundle** action to package the binary with SDL3 libraries and assets. | Medium |
| Next | Portable Windows `.zip` & Desktop Integration | Publish a portable Windows `.zip` on GitHub Releases (`nimrad.exe` built with `--app:gui`, `AttachConsole` fallback for CLI flags like `--help`/`--nimvcl-path`, embedded `assets/nimrad.ico` Win32 resource, and the 3 official SDL3 DLLs), plus an optional Linux `.desktop` launcher helper. | Small–medium |
| Later | Release debug symbols & `libbacktrace` | Opt-in (`-d:`) `libbacktrace` stack traces in release builds with `--stacktrace:off` and separate `.debug`/`.dSYM` symbol archives so default builds keep minimal dependencies (idea from Kosmo). | Small–medium |
| Later | i18n / `.po` extraction | Extract form captions and translatable strings into `.po` files for multi-language desktop apps. | Medium |
| Later | NIF-only forms | Retire the legacy `.nfm` converter and conversion prompts separately from AI integration. Document migration for existing users before removal. | Small–medium |

## Debugger & AI Assistant

| Priority | Feature | Scope and notes | Effort |
|---|---|---|---|
| Later | Debugger integration | Start with a Linux Debug Adapter Protocol session supporting breakpoints, stepping, call stack and locals. Verify Stop and restart with child processes before adding watches and evaluate/modify. Design reference: drift's `dap_thread.nim` thread and request split (ideas only, AGPL). | Large |
| Later | [Opt-in AI assistant](design-ai.md) | Review native NIF form changes and Nim code together. See the [phased roadmap](roadmap-ai.md). | Large |

### AI assistant

**Off by default**, including on upgrade. Only the user can enable AI. Keep
an AI-free build available. Start with offline tests and a native chat panel,
then add project tools, reviewable changes and designer integration. Route
routine work directly to a suitable model. Delegation is optional.

The [AI design](design-ai.md) covers permissions, providers, task routing and
NIF scope. All eleven [development phases](roadmap-ai.md) stay on a dedicated
integration branch. Merge the complete feature into `main` once, after all
[final checks](roadmap-ai.md#branch-and-merge-policy) pass.

---

## Deferred Follow-ups

Checks that need a real desktop rather than headless CI:

- Manual verification on a real macOS host (PTY terminal, dmon file watching, process-exit checks, native dialogs/HiDPI) and remaining Windows desktop checks (ConPTY/terminal, tray, clipboard history).
- Live screen reader session on Linux (Orca with `NIMRAD_ATSPI=1`), including keyboard-only use of the panels.
