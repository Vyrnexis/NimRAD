# NimRAD Roadmap

Active roadmap for NimRAD (after 0.12.1). Completed milestones from 0.10.1–0.12.0 are archived in [roadmap-0.10-0.12.md](archive/roadmap-0.10-0.12.md).

Items marked **↔** depend on companion work in `nimvcl` (see `../nimvcl/docs/dev/roadmap.md`) and ship after `nimvcl` releases its part.

**Licensing note:** Code from [drift](https://github.com/drift-editor/drift) is AGPL-3.0 and must not be copied into NimRAD or nimvcl (both MIT); use it for ideas only. [Araq/focim](https://github.com/Araq/focim) (MIT) and [Merenda](https://github.com/elcritch/merenda) / Kosmo (BSD-3-Clause) may be ported with attribution and preserved copyright notices.

---

## Designer & RAD Workflows

| Priority | Feature | Scope and notes | Effort |
|---|---|---|---|
| Next | Custom controls in the designer | Render forms that use user-defined component subclasses via their `nimvcl` base class or a typed placeholder box instead of forcing the whole form into code-only view, keeping property editing for inherited properties. | Medium |
| Next | ↔ Live Frame designer & insertion | **File > New Frame**, embed live `.nif`-backed `Frame` instances onto forms (instead of one-time copying), and edit or revert overridden child properties. | Medium–large |
| Next | ↔ DataModule support | **File > New DataModule** for shared non-visual components (`ActionList`, `ImageList`, `Timer`, app services) and cross-unit component reference pickers in the Object Inspector. | Medium |
| Next | ↔ Visual Anchor Editor | Lazarus-style dialog for editing sibling anchors (`AnchorSides`) and border spacing. | Medium |
| Next | Designer polish | **Lock Controls** toggle (prevent accidental drags/resizes) and an **on-form Tab Order overlay** (clickable `0, 1, 2...` badges directly on the form). | Small–medium |
| Ongoing | Palette wiring for new `nimvcl` controls | Add new input and visual controls (`DateTimePicker`, `Calendar`, `FloatSpinEdit`, `MaskEdit`, `CheckListBox`, `RadioGroup`, `CheckGroup`, `FileNameEdit`, `DirectoryEdit`, `Chart`, `Shape`) to the Tool Palette, icons, and property editors as they land in `nimvcl`. | Small per control |

## Project & Delivery Workflows

| Priority | Feature | Scope and notes | Effort |
|---|---|---|---|
| Next | Project & Form Templates (Object Repository) | Wizards for common starting points (Dialog with OK/Cancel, Tabbed App, Frame, DataModule, Console/Library) and saving custom forms/projects as reusable templates. | Medium |
| Next | App Metadata & Bundling | Project Options for application icon and version metadata, plus a **Publish / Bundle** action to package the binary with SDL3 libraries and assets. | Medium |
| Later | i18n / `.po` extraction | Extract form captions and translatable strings into `.po` files for multi-language desktop apps. | Medium |

## Debugger & AI Assistant

| Priority | Feature | Scope and notes | Effort |
|---|---|---|---|
| Later | Debugger integration | Start with a Linux Debug Adapter Protocol session supporting breakpoints, stepping, call stack and locals. Verify Stop and restart with child processes before adding watches and evaluate/modify. Design reference: drift's `dap_thread.nim` thread and request split (ideas only, AGPL). | Large |
| Later | AI assistant | Describe a form or program in a chat panel and get a checked NIF form and Nim code, applied as one undo step. Works with Anthropic, OpenAI and Google models, by subscription or API key. Phased plan below. | Large |

### AI assistant

Goal: describe a form or a program in plain words, and NimRAD produces the NIF form and the Nim code behind it. It must work with all three big providers (Anthropic, OpenAI, Google), for users with a subscription and for users with an API key. Design references: drift's `ai_thread.nim` and `builtin_ai.nim` (ideas only, AGPL), and Kosmo's `kosmo/claudeviewer.nim`, which lists a project's Claude Code prompts and the edits each made (BSD-3).

Principles:

- **NimRAD stays fast.** With the feature off nothing is loaded, no thread starts and nothing touches the network. All AI traffic runs on a worker thread and reaches the UI through a channel, as the language server client does. Streamed text is added at most once per frame. The chat panel uses plain nimvcl controls, with no embedded browser.
- **Whole changes, not animation.** The AI returns a complete form or a list of changes in one reply. NimRAD parses and checks it off the UI thread and sends errors back to the AI. A valid result is applied as one undo step. Code changes arrive as search-and-replace edits shown as one diff to accept or reject.
- **Few round trips.** Each request carries the current form, a cached summary of nimvcl components and the relevant symbols from the symbol index, so a simple form needs one request. The tool set stays small.
- **No subscription credentials in NimRAD.** Subscription users run the provider's own agent, which signs in by itself. API keys live in the OS keychain or environment variables, never in project or session files.
- **No model IDs in code.** Models are chosen in settings, with defaults, so users can pick a fast model for forms and a stronger one for code.

Two backends behind one `AgentBackend` interface (prompt, cancel, and events for text, tool calls, edits and completion), sharing one tool set:

| Backend | For | Covers |
|---|---|---|
| ACP client | Subscriptions: Claude Code, Codex and Gemini/Antigravity CLI through their ACP adapters, plus a custom command | All three providers with one implementation |
| Direct API | API keys: Anthropic Messages, OpenAI and Gemini formats | All three, plus OpenAI-compatible servers such as Ollama, LM Studio and OpenRouter |

The NimRAD tools (`apply_form`, `get_form`, `component_schema`, `read_symbol`, `edit_code`, `build`, `render_form`) are defined once. ACP agents receive them as an MCP server and the direct API receives them as tool definitions.

Phases:

- [ ] **A1 · Tools without AI.** `apply_form` checks a whole NIF form or change list (components, properties and events exist, names are unique, handlers resolve) and applies it as one designer undo step. Add `component_schema`, `get_form` and `build`. Decide which parts belong in nimvcl. Test headlessly with no AI involved.
- [ ] **A2 · Backend interface and panel.** Add the `AgentBackend` interface, a fake backend that replays scripted replies for tests, and a minimal dockable AI panel. Measure that the panel costs nothing while idle and drops no frames while streaming.
- [ ] **A3 · ACP client.** Launch an ACP agent, pass the NimRAD tools as an MCP server, keep file access inside the project and ask before running commands. Detect which agents are installed and show how each is billed. This is where all three subscriptions start to work.
- [ ] **A4 · Direct API.** OpenAI-compatible format first (also covers Gemini's OpenAI-compatible endpoint and local models), then Anthropic Messages, then Gemini's own format if needed. Map streaming, tool calls and prompt caching onto the shared events. Test each format against recorded responses so CI needs no keys.
- [ ] **A5 · Code and fixes.** Fill event handler bodies, build, and feed compiler messages back until the build passes or the user stops it. Add "Fix" on messages in the Messages panel.
- [ ] **A6 · Quick commands and extras.** Ctrl+K in the designer and editor for one-off changes, `render_form` screenshots so the AI can check its own layout, sketch or screenshot to form, and Delphi/Lazarus `.dfm`/`.lfm` import.

---

## Deferred Follow-ups

Small items carried forward from the 0.10–0.12 reviews:

- Move test discovery off the UI thread (currently bounded to 32 MB).
- Rename or warn on `loadForm` paths inside triple-quoted strings.
- Keep session, local history and recovery copies connected if a hand-edited project has a unit named identically to the project and that unit is renamed or removed.
- Manual verification on real Windows and macOS hosts (PTY/ConPTY terminal, dmon file watching, process-exit checks, Windows junction containment, native dialogs/HiDPI).
