# Module layout

Developer notes: where things live under `src/`. The comment at the top of each
module is the detailed reference; this page is the map.

`src/nimrad.nim` is the program (`nimrad`, `nimrad --project FILE`,
`nimrad PATH` for a project, folder or source file, `nimrad --nimvcl-path`;
`ide/cliipc` hands a path to a running window). Everything else is in `src/ide/`. The scripted session
that makes the documentation pictures (`src/ide/session.nim`, used by
`scripts/docshots.nim` and `tests/tide.nim`) is not part of the program.

## The window

`mainform` builds the window and re-exports the parts. Everything the user can
do is a proc on `IdeForm`, so the menu, the scripted session and the tests drive
the same code. The modal dialogs are hooks in `ideform` (`askSave`, `askOverwrite`, `askLocked`, `showError`,
`askText`, `pickFile`, `pickFolder`, `pickItem`, `askAlign`, `askSize`, `askOrder`, `askEditorOptions`, `askFindInFiles`, `askQuickOpen`, `askRename`, `askColor`, `askMissing`, `askTrash`, `askClearAllHistory`, `askForgetStep`, `askConvertForms`, `askBuildProfiles`, `askOutsideFolders`, `askTrust`, `askReplaceInFiles`, `reviewChanges`, `askAnchors`, `askRecover`, `pickSavePath`) that tests replace; `revealPath` is the hook for opening the OS file manager.

| Module | Holds |
|---|---|
| `ideform` | The `IdeForm` object and the helpers every part shares |
| `ideaccessibility` | Optional AT-SPI publishing, workspace names and exclusions for private history and drafts |
| `ideeditors` | Editor tabs (including read-only external tabs via `openExternalFile`), idle disk-change auto-reload (`checkDiskChanges`), the Object TreeView, the state of the actions, `sync`, the Edit and Search commands that go to the active editor, Revert to Inherited, and revealing files in the OS file manager (`revealActiveFile`, `revealProjectSelection`) |
| `designcmds` | Edit > Align..., Size..., Tab Order... and Anchor Editor...: the dialog hooks (`askAlign`, `askSize`, `askOrder`, `askAnchors`) and the work on the designer |
| `anchoreditor` | Visual Anchor Editor (Lazarus-style `AnchorSides`): pure logic (`readAnchorSpec`, `defaultAnchorSpec`, `validAnchorTargets`, `applyAnchorSpec` as one undoable group) and the modal dialog (`showAnchorEditorDialog`) |
| `projectcommands` | Opening, creating and changing projects and units; single-instance project locking (`projlock`); fonts; options; rename |
| `buildcontroller` | Compile, Run and Stop as one state machine (`BuildPhase`: idle, compiling, compiling for run, retrying after an automatic import, checking, running; Build is a compile with `buildForce`) |
| `trustcmds` | Folder trust: asking (`askAboutTrust`, `offerTrust` before a build), Project > Folder Trust, and starting or stopping what depends on it (`followTrust` when the window becomes active, as another NimRAD window may have got an answer). The answers are in `ideconfig` (`trustOf`, `setTrust`). **Anything new that starts a program in the user's folder must check `folderTrusted`, `fileTrusted` or `programsAllowed` (`ideform`) first.** Tests are built with `-d:nimradTrustAll`, which turns the question off |
| `bookmarks` | The numbered bookmarks of a code editor: slot to line, follow nimvcl's markers (they carry no number): moved with the edits, dropped with a deleted line, carried by Alt+Up/Down, back with an undo |
| `testcmds`, `testpanel` | Test explorer: the commands (discover, run a file, suite or test, run all, rerun failed, stop) and the Tests page of Messages (a tree that keeps its rows, expansion and selection while results arrive); files compile with `builder.compileFile` and the profile's flags |
| `testscan`, `testparse`, `testmodel` | Test explorer without UI: finding test files, suites and tests (`tests/`, `test/`), reading `std/unittest` output as events with the failed checks and their places, and the result tree with stable ids, derived states and rerun selectors |
| `findcmds`, `findinfiles` | Search > Find in Files: the command (dialog hook, results into Messages) and the search itself (files to read, `.gitignore` filtering via `gitignore`, nimvcl's `Searcher`, limits) |
| `fuzzy`, `fastsyms` | Pure-Nim IntelliJ-style camel-hump / path fuzzy matcher (`fuzzy`) and fast lexer-based Nim symbol extractor (`fastsyms`: scoped locals and parameters, object fields, `object of Base` inheritance, enum members, UFCS receivers, multi-line signatures, `##` doc comments, `resolveReceiverType`, `membersOfType`) |
| `wordindex` | Words of the open files, the last fallback of completion |
| `quickopen` | Pure query parsing, fuzzy ranking and row formatting for Quick Open (`Ctrl+P`: files, `file:line`, `@symbol`), Current-File Symbol Jump (`Shift+Ctrl+O`: `#symbol`), and Command Palette (`Shift+Ctrl+P`: `>command`) |
| `navhistory` | Pure bounded `(file, line, col)` jump-history stack for Navigate Back / Forward (`Alt+Left` / `Alt+Right`) |
| `recentfiles` | Pure bounded MRU file list for Recent Files Switcher (`Ctrl+E`) |
| `breadcrumbs` | Pure `file › enclosing symbol` trail computation (`fastsyms`) for the editor breadcrumbs bar |
| `occurrences` | Pure lexer-aware identifier occurrence finder (Highlight Occurrences Under Caret), project-wide fallback references, scoped local/project rename planner (`fastsyms`), and reverse-order text edit applicator |
| `refactor` | Pure lexer- and `fastsyms`-backed refactoring planners for **Introduce Variable** (`Shift+Ctrl+V`) and **Extract Proc** (`Shift+Ctrl+M`) with parameter inference and control-flow/scope safety checks |
| `colorswatch` | Pure comment/string-aware scanner for `hex"#rgb"` / `hex"#rrggbb"` / `hex"#rrggbbaa"` literals driving gutter color swatches |
| `gitdiff` | Pure `git diff --unified=0` hunk parser and lightweight background worker for gutter diff stripes and current branch in the status bar; `runGit` runs every Git command of the IDE |
| `codeinsight`, `codepicker`, `codecmds` | Edit > Complete Code, Insert Template, Parameter Hints, Rename Symbol (`F2`), Search > Go to Definition, Find Usages (`Shift+F7`/`Alt+F7`), Quick Open / File Symbols / Command Palette: Tier-1 candidates and camel-hump ranking (pure: scoped locals, UFCS/inherited members via `fastsyms`, components, cached cross-unit exports, LSP items, nimvcl names, keywords), cross-unit signatures, instant local Go to Definition, the pick list popup (`updateRows` for async LSP merging) and single/multi-line tooltips, and the commands that feed them from the active editor, the form, the language server (or `nimsuggest`) and the settings (`codeTemplates`); templates expand with the line's indent |
| `lspproto`, `lspclient`, `lspcmds` | Optional `nimlangserver` (LSP) integration: pure JSON-RPC 2.0 framing, URI and UTF-8/UTF-16 column conversion and response parsers (`lspproto`); background reader/writer threads, `workspace/configuration` `projectMapping` handshake gating, crash backoff and request cancellation (`lspclient`); and IDE wiring for project lifecycle, debounced document sync, live diagnostic squiggles/markers/Messages rows, unsaved-form diagnostic filtering, and mouse-hover tooltips (`lspcmds`) |
| `nimsuggest` | On-demand `nimsuggest` fallback for Go to Definition (`def`), Ctrl+Space (`sug`) and Shift+Ctrl+Space (`con`) while `nimlangserver` is not ready: one `nimsuggest --stdin` process (`proctree.startChildPiped`, resolved with `toolchain.toolExe`) owned by one thread, started by an explicit question and stopped after 5 min idle, on a timeout, past 500 MB resident or by `stopSuggest` (Close Project, IDE exit); pure wire-format parsing, dirty files in `<temp>/nimrad-suggest-<pid>/`, a sync API for tests and an async one whose answers `codecmds` posts to the UI thread with `runOnUi`. Off in headless tests unless an `exe` is set |
| `todoscan`, `todopanel`, `outlinecmds` | View > To-Do List (and the idle hook `flushOutline` of both windows): the marked comments of a unit (lexer based, pure), the docked list (a tab of Messages, closed in the default layout) and the commands that scan the units (editors' unsaved text first) and refresh the list on its button, when shown and after a save (idle hook `flushOutline`) |
| `codeoutline`, `codeexplorer` | View > Code Explorer: the top-level declarations of a unit (lexer based, pure) and the docked tree; `outlinecmds` also feeds it from the active editor, debounced by `IdeForm.outlineDelay` through the model's version counter |
| `quickfixes` | Quick Fix and Find Unit applied to the editors or the files |
| `hints`, `hintscmds` | Search > Keyboard Hints (`Ctrl+F6`): the labels and what there is to jump to in a line of text (pure), and the transparent layer over the focused view that draws the labels and holds the keyboard until a label, another key, a click or a change of the view ends it |
| `ideui` | Menus, toolbars, docking and the wiring of the actions |
| `idedialogs` | The real dialogs behind the hooks |
| `actions` | The action table: captions, hints, shortcuts, icons, `defaultBindings`, `shortcutLabel` |
| `keybindings` | Per-user shortcut profile lifecycle (`keybindingsPath`, `applyKeybindings`, `saveKeybindings`, `reloadKeybindings`): parses JSON overrides, validates against `resolveShortcuts` and editor-reserved keys, atomically saves only when unchanged on disk, and keeps the last valid bindings on failure |
| `uniteditor` | The editor of one unit: form designer and code view, inheritance, rebuild of descendants, read-only external files (`newExternalEditor`, `externalPath`), and disk-change detection/reloading (`diskChanged`, `reloadCleanFromDisk`) |
| `reloaddiff`, `foldkeeper` | Taking an outside edit into an open editor as one undo step, with its folds |
| `designerpreview`, `designerpreviewview` | Layout and contrast checks of a form, and the modal preview that shows them |
| `treereorder` | Moving a component among its siblings (Object TreeView, `Alt+Up` / `Alt+Down`) |
| `palette`, `projecttree`, `messagespanel`, `terminalpanel`, `icons` | dockable vertical Tool Palette with camel-hump & keyword search, Project Manager, Messages and Output windows (with All/Errors/Warnings/Live + text filter bar), lightweight dockable Terminal command runner (`proctree`), procedurally drawn icons |
| `ansi`, `pty`, `terminal` | The interactive terminal: VT screen, pseudo terminal (POSIX) and the control |
| `clippanel` | The Clipboard History window |
| `colorschemes` | 14 built-in syntax highlighting color schemes (One Dark, Catppuccin Mocha/Macchiato/Latte, Dracula, Nord, Tokyo Night, Gruvbox Dark, Monokai, Solarized Dark/Light, Delphi Classic, GitHub Light, Default) and per-token overrides (`resolveScheme`) |
| `formatter` | Cross-platform Nim source formatting via `nimpretty` / `nph` (`proctree.startChild`, timeout-guarded) |
| `session` | The scripted session |
| `cliipc` | `nimrad FILE:LINE:COL` in a running window: command line positions, the loopback server of each window (`<config>/nimrad/cli/<pid>.json` with port and token) and its client |

## Building and running

| Module | Holds |
|---|---|
| `buildprofiles` | Named compiler and run settings, isolated output and cache paths, flag validation |
| `builder` | `nim c` on a worker thread and the child process of the program; output and the end of a build reach the UI thread through `runOnUi`. The compiler is asked for `-d:nimBetterRun` and uses the profile cache path, defaulting to `<profile output>/nimcache` |
| `proctree` | Child processes that lead a process group (posix) or a job object (Windows, with `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`), so `killTree` also ends the C compiler and anything the program started: `startChild` (merged stdout/stderr, stdin `/dev/null`) for builds/runs, and `startChildPiped` (`PipedChild`, separate stdin/stdout/stderr) for `nimlangserver` |
| `configscan` | `nim.cfg`, `config.nims` and friends that change a build behind a profile's back |
| `buildcheck` | The up-to-date check behind Run: a snapshot of the project folder before the compiler starts, a stamp (`nimrad-build.json`) after a successful build, and `isUpToDate`. Any doubt builds. Limits: 4000 files, 4 MB per hashed file, 64 MB hashed per check |
| `sdllink` | The SDL link flags for macOS, one definition shared by `config.nims` (the IDE), `builder` (the projects) and the `nim.cfg` of new projects |
| `toolchain` | Resolving real Nim executables (`toolExe`) and stdlib path via cached `nim dump`, bypassing choosenim proxy shims and spawning via `proctree` |
| `healthcheck` | The checks behind the health report: compiler, nimvcl, SDL3, formatter, language server |
| `nimvclpath` | Finding nimvcl's `src` folder: `$NIMVCL_SRC`, the folder the IDE was compiled against, `nimble path nimvcl` |
| `messages` | Parsing compiler output (`MessageParser`) and the tracebacks of the running program (`RuntimeParser`) into messages |
| `cmdargs` | Splitting and quoting command line text (compiler flags, run parameters) |

## The project and its sources

| Module | Holds |
|---|---|
| `project` | The model: the `.nimproj` file (format in the module comment, `formatVersion`, `classImports`), units, fonts, rename, add and remove |
| `folderproject` | Folders opened without a `.nimproj`: scanning, containment in the workspace, the main file, paired forms and nimvcl use (no UI) |
| `mainfile` | Edits of the program file between the `# nimrad:` markers (the old `# nimvcl-ide:` markers are still recognised) |
| `unitimports` | The managed import block of a form unit, custom class imports, the "import all" tag |
| `codegen` | Edits of a unit's source text: handler stubs, renames, imports. Line based, uses nimvcl's lexer to skip strings and comments |
| `nimsource` | What the IDE needs to know about Nim source text in one place: valid identifiers, keywords, the modules a file imports (comments recognised with the lexer) |
| `fileio` | Atomic writes (a temporary file, then a rename) |
| `formfile` | Form file extensions, detection of old `.nfm` files, handler names of a form |
| `sha1hex` | SHA-1 as hex, for storage names, stamps and disk digests |
| `gitignore` | Pure-Nim `gitignore(5)` matcher for workspace search (reads `.gitignore` and `.git/info/exclude` without git subprocesses) |
| `projlock` | OS-level single-instance project lock (`flock` on POSIX, non-shared `CreateFileW` on Windows) stored under `<configDir>/nimrad/locks/`; `ideconfig` takes one too while it saves the settings |
| `osshell` | Cross-platform OS shell integration: detached `revealInFileManager` (Explorer, Finder, D-Bus `FileManager1` + `xdg-open`) and safe `moveToTrash` (Recycle Bin, `NSFileManager`, FreeDesktop Trash 1.0) |
| `ideconfig` | `settings.json` in the user config folder, including the open units per project (`sessions`) and the one-time move from `nimvcl-ide`. NimRAD windows share the file: a save merges the folder trust with what is on disk (`mergeTrust`) and fails rather than guess when the file cannot be read or locked |
| `quickfix`, `symbols`, `symbolindex`, `symbolscan` | Quick fix rules (pure), the symbol to module lookup, and the generated table of nimvcl symbols (`nimble genindex`; the test `tsymbolindex` fails when it is stale) |

The designer and the Object Inspector are nimvcl's (`FormDesigner`,
`ObjectInspector`, the property editor dialogs); see the nimvcl
[documentation](https://github.com/Vyrnexis/nimvcl/blob/main/docs/README.md).

## Stripped Linux release build

`scripts/release_strip.sh [outdir] [extra nim flags...]` compiles `src/nimrad.nim`
with `-d:release`, extracts debug symbols into `<outdir>/nimrad.debug` via
`objcopy --only-keep-debug`, strips the executable with `strip --strip-unneeded`,
and links the separate symbol file back via `objcopy --add-gnu-debuglink=nimrad.debug`
(reducing the Linux release binary from ~11.8 MB to ~9.7 MB, ~17% smaller, while
preserving crash-report symbol resolution when `nimrad.debug` is kept alongside it).

## Background work and persistent state

- `buildcontroller` manages the current build. `testworker` discovers tests,
  and `testcmds` continues a pending run on the UI thread after discovery.
  Stop and project close invalidate the callback before the worker finishes.
  `findjob` runs project searches and `formatjob` runs formatters. `filewatch`
  signals disk changes. `lspsync` tracks language server document updates.
- `gitchangesworker` collects repository state for `gitchanges`.
  `gitchangescmds` connects commands to `gitchangespanel`. `quickpreview` and
  `quickpreviewview` separate file loading from preview presentation.
- `recovery` stores unsaved work. `recoverycmds` and `restorecmds` connect
  snapshots and restore choices to editors. `localhistory` retains saved
  versions. `undobranches` and `branchcmds` handle alternate edit histories.
- `replaceinfiles` prepares edits for `changebatch`, which checks file contents
  before publishing or rolling back changes. `comparecmds` opens comparisons.
- During IDE exit, stop workers and the language server before
  `shutdownBuilder()` joins the process cleanup thread.
