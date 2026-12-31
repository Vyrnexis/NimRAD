# Changelog

## 0.15.1 - 2026-12-31

- **`nimnav` engine fixes.** Rebuild platform and project defines on every
  toolchain reconfiguration (fixing `when defined(linux)`/`posix`/`windows`
  branch resolution, `key=val` defines, and cross-project define leakage) and
  invalidate cached files when defines or Nimony mode change. Stop
  `findReferences` cleanly with `truncated = true` when the time budget expires
  instead of returning unverified lexical matches, normalize Windows path keys
  in declaration/dedup sets, and fix the style-insensitive prefilter so
  underscored Nim spellings (e.g. `run_counter` for `runCounter`) are found.
- **IDE navigation polish.** Use monotonic per-editor buffer IDs in `navengine`
  buffer stamps and clear `nimnav`'s file cache on project reset so closing,
  externally modifying, and reopening a file never serves stale symbols. Cache
  open-editor lookups and project config keys to avoid repeated filesystem scans
  on the UI thread, preserve case-sensitive completion labels in Nimony mode,
  fall back to `nimnav` when LSP or `nimsuggest` returns no definition, and
  label partial `nimnav` reference searches in Messages.
- **AI secret redaction & portability.** Expand `redactContext` to cover
  `*_TOKEN` / `*Token` and `*_PASS` / `*Pass` assignments (without masking
  ordinary code like `nextToken = lexer.next`), single-component URL userinfo
  tokens (`https://<token>@host/...`), and escaped JSON pairs inside Nim
  strings. Prefer `PATHEXT` executables over extensionless scripts in
  `findLaunchExe` on Windows.
- **Documentation.** Document the built-in `nimnav` Nim & Nimony navigation
  engine across `README.md`, `docs/user-guide.md`, and `NOTICE`.

## 0.15.0 - 2026-12-31

- **Built-in Nim & Nimony navigation engine (`nimnav`).** Extracted `foxoman/ned`'s
  navigation engine into a standalone MIT-licensed sub-package (`packages/nimnav/`)
  and wired it into Go to Definition, Find Usages, Hover, Code Completion, and
  Parameter Hints—giving accurate cross-unit, UFCS, and Nimony (Nim 3) navigation
  in-process without requiring an external language server.

- **AI Chat** opens settings from Connect and keeps your draft. Code and design
  commands can replace automatic context. A **+N** button shows attachments
  that do not fit in the panel.
- AI Chat processes fragmented replies faster, keeps parallel tool calls separate,
  and retains the budget reservation when usage or cost is unavailable. Context
  redaction now covers prefixed Nim strings and passwords containing an @ in URLs.
- **Save As** keeps split view. Moving focus to a dock panel remembers which
  pane you were using. **View Units** lists the folder entry point once.
- Undo protects existing empty files and avoids overwriting a concurrent save.
  Project renames clean up recovery copies in their original directory.
- On Linux and macOS, pressing Enter as a terminal command finishes runs the
  next command once the last output arrives, provided the input is unchanged.

- **Optional AI integration.** Everything below about AI is off until you turn on
  **Tools > Options > AI > Enable AI integration**, and `-d:nimradNoAi` builds without it.

- Undo or redo in the form designer no longer crashes after **Replace in Files** changed
  only files that were not open.

- **View Form as Text** keeps its undo history when you return to it and the form has not
  changed since. Before, opening it again always started a new history.

- AI Chat attaches the open form and its unit, or the open file, by itself, so you can ask
  for a change at once. The approval names what is sent.

- The settings of AI Chat are on the **AI** page of **Tools > Options**. The spending limit is
  remembered, and only shown for services that are billed by use. With a Claude plan, the chat
  shows how much of the 5-hour and weekly limits is used.

- AI Chat works with the keyboard alone, every control has a name for screen readers, and
  requests end with NimRAD even when it crashes (on Linux, for direct API requests and Claude Code).

- Choose **Plan** in AI Chat to decide first what to do. The AI asks what it must know, with
  recommended answers, or questions you thoroughly with **Grill me**. Edit the plan, save it to
  the project, then let the AI build it in Edit, one reviewed step at a time and with any model.
  Go back to Plan at any point. A plan is saved with its conversation. If it needs an external
  package or a change to nimvcl, NimRAD asks separately.

- The AI can create Nim files, forms and Markdown files. You review them together, existing
  files are never replaced, and one Undo removes them and their project entries.

- Attach a mockup, sketch, screenshot or a picture of your form with **+ Context**. NimRAD
  shows the exact picture first, removes its hidden details and sends it only to a model
  that accepts pictures.

- AI can suggest the next lines at the caret. Choose a small model with
  `/route inline light`, then press `Ctrl+K`, `Ctrl+I`. `Tab` inserts the suggestion as one
  undo step. Suggestions while typing are off until you approve them separately, with
  limits on rate, size and spending. `Ctrl+K`, `Ctrl+K` in the code and `Ctrl+K` in the
  designer list AI commands for the selection.

- AI Chat can send each kind of work to the model you chose for it. With
  `/route version-bump light`, a version bump goes straight to that profile. The
  approval shows the route, model and billing source, and NimRAD never switches to
  another one by itself.

- **Orchestrated** lets your coordinator model split a larger request between your
  other profiles within fixed limits. Inspect, pause, stop or reassign each agent,
  then review all edits together. **Check…** builds and tests them in a separate
  Git worktree first.

- AI features take less space in optimised builds, and masking secrets in
  attached text is faster.

- **+ Context > Explore project** lets the AI search a trusted project, read its Nim
  sources and NIF forms, and propose changes to them without attaching files. It works
  with Antigravity, Claude Code plans and direct APIs. Each read is visible in chat,
  every change is reviewed first, and the choice is remembered per project.

- AI Chat has three modes. **Ask** answers and never changes anything. **Plan** works out the steps with you. **Edit** answers
  questions and proposes code or form changes that you review. If a message in Ask wants a
  change, **Do it in Edit** or **Plan it first** sends it again without retyping. Each mode
  gives the AI its own instructions, and you can add yours in `ai/modes` beside the settings.
  On Antigravity or a Claude Code plan, **Allow chat** skips repeat send
  dialogs while the conversation, settings and shared context stay the same.

- Save and load AI provider profiles, prices and budgets. Review project
  instructions, skills and reusable Markdown commands before a single request.

- AI Chat saves completed conversations per project. Search offline, resume,
  fork, export or delete a chat and review a summary before sending it.
  Save explicit notes as Markdown. `/private` skips NimRAD history and memory.
  Claude Code and Antigravity still keep their own copies.

- AI Chat can use your own signed-in Claude Code, billed to your Claude plan. It
  remembers the conversation and works in all modes. It runs without tools,
  so changes still come to you for review.

- On Linux, AI Chat can use your Google account through your own Antigravity. You
  sign in once in the browser. Antigravity runs in a sandbox that cannot see your
  project, and it needs the `bubblewrap` package.

- AI Chat has a new layout. It opens with three ways to connect (a model on this
  computer, an API key, or Claude Code in a terminal) and then gives the space to
  the conversation. The modes share one menu, **+ Context** offers
  a list to pick from, and Undo, Build, Run tests and Retry appear after a change.
  Approval dialogs are shorter, with
  the rest under **Details**.

- AI Chat can use a local model server such as Ollama or LM Studio, or call
  OpenAI-compatible, Anthropic and Gemini services directly. Every request shows
  its destination, billing source and highest estimated cost before you approve
  it. Remote requests need a session budget, which starts at $0. Keys stay in
  the system credential store or environment variables. Optional read tools let
  the model look up more project context.

- **Edit** can propose changes to an open form and its unit. Compare the current and
  proposed forms side by side, in both themes and three sizes, then accept,
  refine or reject. One Undo restores the unsaved form and code together.
  **AI Design** in the designer's right-click menu has commands for the selected controls and a local
  form review that lists findings in Messages.

- **Edit** can propose edits to inspected Nim files. Review files and
  hunks before applying. Undo a batch
  without Git, draft a fix from Messages and approve builds and tests separately.

- AI Chat can preview and attach project context, including unsaved code and
  forms. Linux users can separately approve one local read-only MCP connection.
  Sensitive paths and `.aiignore` exclusions apply to both.

- Added **View > AI Chat** for opted-in users, with streaming Markdown, Ask
  and Plan, model-specific reasoning choices and Stop. Offline ACP launches
  require a trusted project, confirmation and a supported Linux sandbox.

- Added the default-off **Enable AI integration** preference under **Tools >
  Options > AI** and an offline request test harness. Compile with
  `-d:nimradNoAi` to exclude the backend and its settings UI.

## 0.14.1 - 2026-12-27

Requires nimvcl 0.11.4 or later in the 0.11 series. With it, printing on Windows stops
with a message when the printer driver refuses the settings, instead of printing with
others.

- **Your own component classes show in the form designer.** A form with a class your project declares (`Badge* = ref object of Panel`) or lists in `classImports` no longer opens in the code view only. The designer shows it as the nimvcl class it is made of, labelled with its name, and keeps every property and event of yours in the form file.
- **Edit > Lock Controls** (also in the designer's right-click menu) stops controls from being moved or resized by accident.
- **Edit > Show Tab Order** numbers the controls on the form; click them in the order Tab should visit them. **Tab Order...** now lists `SpinEdit` and drop-down `ComboBox` controls too.
- **Keyboard hints** (`Ctrl+F6`, Search menu): short labels appear over the file positions, links, Git hashes, words and list rows you can see in the focused view (editor, Terminal, Output, Messages, Search). Type a label to jump there, open the link or copy the hash; with `Shift` the text is copied.
- **Terminal**: **All Keys Go to the Program** (right-click menu) gives a running program every key, also `Alt` combinations and IDE shortcuts, with `F6` and `Shift+F6` as the way out. **Send Next Key to the Program** (`Shift+Ctrl+Q`) does the same for one key.
- **`nimrad FILE` uses the window that is already open.** When a running NimRAD has the project or folder (or one that holds the file), it opens the file there and comes to the front instead of starting a second program. `--new-window` starts one anyway.
- **Command line**: `nimrad file.nim:12:5` (or `file.nim(12, 5)`) puts the caret there, `--version` prints the version, and an unknown option or a path that does not exist now ends with a message instead of starting the IDE.
- **Files panel and Git Changes** stay scrolled where you left them when their lists are refreshed, for instance after files were added or removed outside NimRAD; before, they jumped to the top or to the selected row.
- **Folders** in the Files panel of an opened folder: **New Folder...**, **Rename...** (open tabs stay, with their unsaved edits and local history; `import` lines are not changed) and **Delete...** (to the Trash, saying how many files are inside).
- **Editor tabs** in an opened folder show the file name (`gui.nim` instead of `src/gui.nim`), with only as many folders as it takes to tell two open files with the same name apart. The tip of a tab shows the whole path.
- **Pop-ups** above the status bar tell how a build ended, that a file was not saved because it changed on disk, and that the language server gave up. They go away by themselves; **Tools > Options > Toolchain & Lint** turns them off.
- **Tests**: a run with a failed test is no longer shown as aborted because the program printed something after its last test.
- **Project Options** refuses a stray word among the compiler flags (`-d release`), as Build Profiles does.
- **Find in Files** and **Replace in Files**: OK is disabled while there is no text to find.
- **Anchor Editor**: a distance that is not a number is marked and the window stays open; the old value was kept without a word.
- The messages of the language server show up on Windows and macOS also when it writes a path in another case than NimRAD.

## 0.14.0 - 2026-12-26

Requires nimvcl 0.11.0 or later in the 0.11 series, whose changelog lists the new
properties and events of the Object Inspector.

- **Object Inspector**: the line between names and values is easier to grab and the mouse pointer shows it. A double click on it fits the longest name, and the width is remembered.
- **Tool Palette**: `LinkLabel`, `MaskEdit`, `SearchEdit`, `TimeEdit`, `ShortcutEdit`, `RangeSlider`, `ValueListEditor`, `DataSource`, `Validator`, `TaskDialog`, `PrintDialog`, `ShellTreeView`, `ShellListView`, `FormStorage` and `Notifier`. A `TreeView` can have columns, edited like those of a `ListView`.
- **Examples**: `contact-book` shows data binding, validation and the other new components in one small project.
- **Markdown preview**: text can be selected and copied, and Page Up, Page Down, Home and End scroll it.
- Text fields and the code editor have a right-click menu with Undo, Cut, Copy, Paste and Select All where there was none.
- **Keyboard shortcuts**: changes can be saved again when the settings folder or `keybindings.json` is a symbolic link (common with dotfile managers); it failed with "file changed during write".
- **F6 / Shift+F6** also reach the Terminal, To-Do List, Git Changes, Code Explorer and Clipboard History.
- **Edit > Delete** leaves a picture or files on the clipboard alone and adds nothing to the Clipboard History.
- **Clipboard History**: the list keeps the width you gave it after the panel was narrow for a while.
- Hover tips no longer cut a wide character in two.
- **Parameter hints** count the arguments right when a string or character before the caret has a comma, quote or bracket in it.
- **Introduce Variable** keeps the spaces around the selection and refuses half an expression (`foo(x)` of `a.foo(x)`); **Extract Proc** refuses to move the declaration of a routine into the new one.
- **Dialogs**: screen readers name the fields of Options, Project Options, Build Profiles, Find and Replace in Files, Rename and the Anchor Editor, and a click on a label goes to its field.
- **Quick Open** and **Review Changes**: the line between the list and the preview can be moved with the keyboard: `Tab` to it, then `Left` and `Right`.
- **Quick Open**: the list opens at 42% of the dialog, as intended, instead of its smallest width.
- **Folder trust**: NimRAD asks once whether you trust a folder that it did not create, because its `config.nims` or Git configuration can run commands. Until you do, reading and editing work, but the language server, Git and builds do not start. One answer can cover a parent folder; **Project > Folder Trust...** changes it. What was in **File > Reopen** already counts as trusted, and with several NimRAD windows the last answer counts for all.
- **Terminal**: pasted text cannot pretend that the paste is over and run a command.
- **Enter** opens the selected row of the Messages and Search lists and of the Tests panel, like a double click.
- **Open Folder**: on Windows and macOS a file can be renamed to the same name in another case (`Utils.nim` to `utils.nim`).
- **Git** marks beside the line numbers are left out when the difference is too long to read whole; some of them were shown.
- **Find in Files** is no longer slow in deep folders with a `.gitignore` pattern with many `**`.
- Pasting controls twice no longer fails, or changes a value, when a control has the name of a setting such as `taRight`.
- Without a language server, **Rename** accepts variables whose text has an escaped quote.
- The language server starts also when its log in the temporary folder belongs to another user.
- On Linux and macOS, other users of the computer can no longer read the unsaved text NimRAD hands to nimsuggest or the language server's log in the temporary folder.
- **Recovery copies and local history on Windows**: files in deeply nested folders of a folder project got none when the path became longer than Windows allows. The names are shorter now; copies and versions kept by earlier releases are still found.

## 0.13.1 - 2026-12-24

Requires nimvcl 0.10.1 or later in the 0.10 series, which fixes many controls and
gives the built-in dialogs the main form's icon.

- **Open Folder & plain Nim projects**: **File > Open Folder...** (and `nimrad /path/to/folder` or `nimrad .`) opens any existing Nim repository or legacy console application without creating a `.nimproj` or modifying `nim.cfg`.
  - **Files** panel: in a folder the Project Manager moves to the left as a file tree, with the Code Explorer below it. The source folder starts unfolded, the selection follows the active tab, and the panel sizes are remembered apart from the designer layout.
  - **File > Open...** (was Open Project) also takes a single `.nim`, `.nims` or `.nimble` file, as does `nimrad file.nim`: the file opens together with the NimRAD project, Nimble package, git checkout or folder it belongs to.
  - Hierarchical tree with file-watch refresh and folder context actions (**New File...**, **Rename...**, **Delete...**, **Set as Main File**, **Clear Main File**, **Refresh**, **Reveal**).
  - Automatic main-file target resolution (user override → static `.nimble` `srcDir`/`bin` → `<srcDir>/<package>.nim` → `src/<folder>.nim` → `<folder>.nim` → `src/main.nim` / `main.nim` → active `.nim` tab) and plain `nim c` builds without injecting `nimvcl` or SDL flags unless the project explicitly uses `nimvcl`.
  - Automatic Code Layout in folder workspaces (Tool Palette and Object Inspector hide while editing code and appear when viewing a recognized paired `.nim`/`.nif` form) without overwriting the user's saved layout.
  - Per-folder preferences (chosen main file, build profiles, run arguments, open tabs) stored in user settings, with collision-resistant recovery and local history for nested duplicate filenames.
  - Renames never replace another file, symbolic links are left alone, and files that vanish can be made again with **Recreate**.
- **Text that is not UTF-8 opens read-only.** Saving such a file used to replace the characters the editor could not read.
- **Git commands ignore `core.fsmonitor` and textconv programs** named in a repository's configuration, so opening an unpacked archive does not start them.
- **Windows:** closing a project while its files were changing could corrupt memory and crash the IDE, mostly at exit.

## 0.13.0 - 2026-12-23

Requires nimvcl 0.10.0 or later in the 0.10 series.

- The installed IDE includes the tutorial and linked guides. Rendered Markdown
  refreshes after external edits and participates in keyboard panel navigation.
- Frame dependency checks cover closed hosts and unsaved edits. Anchor edits
  preserve untouched spacing and undo restores the previous positions.
- Reassigned shortcuts override editor aliases. Designer Preview also checks
  contrast when only the background has been customized.

- Live-linked reusable `Frame`s: **File > New Frame**, insert live `.nif`-backed
  `Frame` instances onto forms, jump to source frame, and edit or revert
  overridden child properties.
- Non-visual `DataModule` support: **File > New DataModule** with a dedicated
  non-visual designer for shared `ActionList`, `ImageList`, `Timer`, and
  components.
- Visual Anchor Editor: edit Lazarus-style sibling/parent `AnchorSides` and
  border spacing directly from the Form Designer context menu with cycle
  prevention.
- Expanded Tool Palette with 14 new `nimvcl` controls (`CheckListBox`,
  `RadioGroup`, `CheckGroup`, `FileNameEdit`, `DirectoryEdit`, `FloatSpinEdit`,
  `CalendarView`, `DateEdit`, `CollapsiblePanel`, `Accordion`, `BusyIndicator`,
  `Toast`, `Shape`, `SimpleChart`), complete with procedural duotone icons and
  unit import mappings.
- Markdown support: external Markdown files (including the first-run **Tutorial**
  and `.md` files opened via Quick Open) open rendered in `RichView` with a
  **View Source / View Rendered** toggle, syntax highlighting, and clickable
  relative `.md` link navigation.
- Quick Open previews and opens JSON, XML, HTML, CSS, and Markdown with syntax highlighting.

- Edit, reload and reset user shortcuts in Help > Keyboard Shortcuts.
  The IDE validates alternatives and conflicts before changing any bindings.

- Linux CI checks strict compiler warnings and recursive file watching.
  Weekly and manual runs also test release builds.

- The first project shows its location, Open, Tutorial and Focus Mode.
  Compact windows temporarily hide idle Messages to make room for the form.
- View offers a reversible Code Layout and temporary Focus Split View.
  Each open split tab retains its divider position.
- Project and object trees reveal clipped names on hover and keyboard focus.
- Designer Preview switches between light and dark backgrounds independently
  of the IDE and warns about low contrast for custom text colors.

- F6 and Shift+F6 move between visible workspace panels.
- Options lists all six categories, wraps help text and supports keyboard
  navigation at enlarged font sizes.
- Messages shows a compact build error/warning summary, adapts column widths,
  and reveals full multiline diagnostics and paths in a collapsible details
  pane on selection.
- Linux users can opt into the AT-SPI preview with `NIMRAD_ATSPI=1`.

- Test Explorer makes room for the tree in compact layouts and hides empty
  details. It distinguishes discovery, empty results and scan failures.
- Test runs wait for discovery in the background. Stop, Program Reset and
  project close cancel a pending run. Duplicate commands no longer replace it.

## 0.12.3 - 2026-12-22

Requires nimvcl 0.9.4 or later in the 0.9 series.

- Narrow toolbars hide the executable path before the view switch.
- The Tool Palette shows **No matches** and a clear button for empty searches.
- Terminal drafts stay with their project. **Run** and **Enter** now clear the
  input on successful submission and the panel shows the working folder.
- Terminal history uses owner-only permissions on POSIX. Clearing all histories
  counts the active project and reports deletion failures.
- Settings migration preserves the destination if another launch wins the race.
- The IDE stops the language server before final process cleanup.

## 0.12.2 - 2026-12-21

Requires nimvcl 0.9.3 or later in the 0.9 series.

- **Background test discovery.** Test Explorer discovery now runs on a background worker thread with cancellation, stale-result rejection, and clean shutdown joining so large projects never block the UI thread.
- **Triple-quoted `loadForm` paths.** Save As and unit renames now update `loadForm` form paths written in plain or raw triple-quoted string literals while leaving unrelated triple-quoted constants and comments untouched.
- **Legacy project/unit name collisions.** Persist the program editor's `mainAlias` in `.nimproj` so renaming or removing a unit that shared the project name keeps the program's session, local history, and recovery copies connected after reopening.
- **Windows test suite ergonomics & nimvcl 0.9.3.** Skip Windows symlink subtests when `ERROR_PRIVILEGE_NOT_HELD` (1314) is raised without Developer Mode, regenerate the symbol index for nimvcl 0.9.3 (which fixes Windows native file dialog crashes and HiDPI window clamping).

## 0.12.1 - 2026-12-21

Requires nimvcl 0.9.2 or later in the 0.9 series.

- **Expanded Tool Palette.** Added 17 nimvcl components across Containers, Dialogs, Docking, System, Views and Additional, including `ColorPicker`, `ColorSwatchGrid`, `OpenDialog`, `SaveDialog`, `SelectFolderDialog`, `ColorDialog`, `FontDialog`, `FlowPanel`, `GridPanel`, `Frame`, `TabControl`, `TrayIcon`, `DiffView`, `FindBar`, `ObjectInspector`, `DockSite` and `DockPanel`.
- **Component relationships and designer workflow.** Copying and pasting controls preserves links to `ImageList`, `PopupMenu` and other components, deleting a referenced component clears incoming links in the same undo step, and reordering or deleting `ImageList` entries updates linked `imageIndex` values with undo support. The Object Inspector adds **Go to <component>** and **Used by** navigation; the Form Designer context menu adds **Insert frame copy** and **Add button from action**; keyboard placement respects active pages and `DockSite` rules; Designer Preview checks splitter placement and `GridPanel` spans; and built-in code templates cover dialogs, progress, pages, diffs and rich text.

## 0.12.0 - 2026-12-20

Requires nimvcl 0.9.0 (`>= 0.9.0 & < 0.10.0`), nim-lang/sdl3 1.2 and Nim 2.4 or newer.

- **Test explorer.** The new **Tests** page of Messages (**Run > Test Explorer**) lists the test files under `tests/` and `test/`, their `std/unittest` suites and tests, and the result of each. **Run Test File**, **Run All Tests**, **Rerun Failed Tests** (only the failed tests, as `Suite::test` filters) and Run on a selected suite or test compile with the active build profile's flags into their own folder and nimcache (`build/<profile>/tests/`), in the background, and **Stop** ends them. Failed checks and compile errors are listed under their rows; double click one to open the file at the assertion. Test output stays with its row and never clears the build messages or Output, and rows, expansion and selection stay put while results arrive.
- **Branching undo.** An edit after Undo no longer loses the text you had undone: **Edit > Undo Branches...** lists those alternate branches (up to 10 and 8 MB per editor), previews one against the editor in the side-by-side comparison and restores it as one undo step, so Undo and Redo switch back and nothing is lost. Bookmarks follow their lines, the saved version stays marked, and a branch that holds a project-wide step (a rename or Replace in Files that was undone in the other files) can be previewed but not restored in one file, nor while a later project-wide change is still applied. Branches are kept in memory per tab only; recovery copies and local history are unaffected.
- **Reload with undo.** An unmodified code file changed by another program or a branch switch is reloaded as one undo step: Undo brings the previous text back unsaved, earlier undo steps stay, and the caret, secondary carets, collapsed folds and numbered bookmarks follow the surviving lines (a bookmark on a removed line returns, on its own number, with Undo; the folds come back with Undo and Redo); when a form file changed too, the import lines it needs join the same undo step. A changed BOM or line ending style, invalid UTF-8, a file that is too large or too different, hunks that would shift too many lines, or a comparison that takes too long loads the file as a whole, as before. Files with unsaved edits keep them.
- **Build profiles.** Every project has **Debug** and **Release** profiles and any number of your own, each with its own flags, program arguments, working folder and, optionally, output and nimcache folders. Profiles build into separate folders (`build/<profile>/`) so switching never overwrites another program or cache. Pick the profile in the toolbar (the exact program shows beside Run) or **Run > Build Profile**, pin favourites, manage them in **Project > Build Profiles...**, and use **Run > Rerun Last** (`Shift+Ctrl+F9`) to repeat the last profile you ran. The active profile and the last run are kept in your settings; the profile definitions are shared in the `.nimproj`. Profile IDs are permanent and never reused; folders are compared after links (and Windows junctions) are followed and must lie inside the project unless you approve a folder outside it, once, for yourself (kept in your settings, asked again if the folder resolves elsewhere); a project with unusable profiles is reported when it opens and its builds are refused until fixed.
- **Upgrading from an earlier build.** The program moves from `build/<name>` to `build/debug/<name>` (Debug) or `build/release/<name>` (Release); the old file stays where it was and can be deleted. Build-mode flags and defines in the project settings (`-d:release`, `-d:danger`, `-d:debug`) move to the matching profile, and a project that built in release mode starts on Release for everyone who opens it (saved in the `.nimproj` as `defaultProfile`, until they pick a profile of their own), so Run builds as before and Debug builds in debug mode. `--opt:...` moves too but stays an optimisation setting: it does not select Release or add `-d:release`.
- **Find in Files** leaves out the output folders and nimcaches of every profile.
- **Git Changes.** **View > Git Changes** shows the project's changes in three groups: Staged (HEAD against the index), Unstaged (index against the files on disk) and Unsaved (open editor text against the file). Open a side-by-side diff for any entry, and stage or unstage the selected files without leaving the IDE. Staging uses the file on disk and never saves your editors; unsaved changes are reported, not staged. Git runs in the background, so the IDE stays responsive. NimRAD refuses a change that could lose work: unstaging a staged new file that is missing on disk, files that became folders (or the reverse), submodules, and a repository that changed since the last refresh.
- **Replace in Files.** **Search > Replace in Files...** (`Shift+Ctrl+H`) searches like Find in Files, expands the replacement natively (`$1` or `\1` for groups, `\n` for a line break that keeps each line's own ending) and opens **Review Changes**. Tick or untick single matches, a file or everything while the diff updates; Apply writes the closed files and edits the open editors in place, so unsaved text and each editor's history stay intact. Undo and Redo in an editor that took part reverse the whole replacement, closed files included, with rollback if a write fails. Forms open only in the designer and files in read-only editors are skipped with a notice.
- **Designer preview and accessibility checks.** Preview the current form at 100–200% scale with longer captions. Jump from a layout or keyboard warning to the affected control without changing the form or its undo history.

- **Review project renames.** Inspect proposed edits by file before applying a rename with F2. Coordinated Undo and Redo include closed files while the participating editors and their history remain available.
- **Quick Open previews.** Preview a file or symbol before jumping to it, including unsaved code.
- **Background Find in Files.** Search the project while continuing to edit. Cancel a running search from Messages. No external search program is required.
- **Incremental language server updates.** NimRAD sends changed ranges to servers that support them and retains full document updates for servers that request them.

- **Swap split panes.** Use **View > Swap Split Panes** (or the editor tab menu / Command Palette) in split view to swap the Form Designer and Code Editor between left and right across all open split tabs. Each tab keeps its divider position, keyboard focus, and unsaved edits, and the chosen orientation is remembered in settings for new and restored split tabs (default: designer left, code right).

- **Colour and font pickers.** In the Object Inspector, click the `...` button or press Ctrl+Enter on a colour or font row to preview changes. Inline colour editing and expandable font properties remain available. The editor’s colour swatches use the same colour picker.

- **Custom form fields.** Add typed `var` declarations under `loadForm` in a form unit. Each instance gets its own fields. NimRAD inserts generated handlers after the field block and preserves it when saving or renaming a unit.

- **Side-by-side comparison.** From **File** or the editor tab menu, use **Compare with Saved** or **Compare with Git HEAD** to review the current code or form as text. F7 and Shift+F7 move between changes. Comparing leaves the editor and files untouched.

- **Recovery of unsaved work.** Units with unsaved changes are copied a moment after you stop typing (and at least every 30 seconds), outside the project folder. After a crash, opening the project offers **Recover Unsaved Changes**: per file the time of the copy and whether the file changed on disk since, with Restore (as unsaved changes, one undo back to the file), Save as Copy and Discard. Saving, discarding and a normal quit delete the copies. Copies are kept per project file and per window, readable by you only, and checked (size and SHA-1) before they are used.
- **Local history.** Every save also keeps the saved version (identical saves are skipped). **File > Local History...** and the tab menu list the versions of the current unit to Open read-only, Compare with the current buffer, Restore (one undo step) or Save as Copy. At most 50 versions per file, 30 days and 50 MB per project, cleaned up in the background. Both features have a page in **Tools > Options** (on by default, Clear History for This Project).
- **Project Health Check.** **Tools > Project Health Check...** (and Command Palette) reports the active Nim compiler, nimvcl source and version, SDL3 / SDL3_ttf / SDL3_image runtime versions, formatter, language server and IDE version, links directly to the matching Settings page, and copies or saves a Markdown report that carries only version numbers, fixed descriptions, and file names (project-relative paths for files in the project).
- **Split view stays open.** In split view (form and code side by side), placing a component, double-clicking a component or creating a handler in the Object Inspector, and jumping to a line (errors, search results, bookmarks, Go to Definition) no longer switch to the form or the code alone. Only the Design/Code switch, F12, Ctrl+\\ and Alt+F12 leave split view.
- **Forms reopen in their view.** Each open form remembers whether it was shown as the form, the code or split view, and reopening the project shows it the same way (kept with the open units in the settings, not in the `.nimproj`).
- **Fixes from the pre-release review.**
  - **Saving:** before a save replaces a file, the editor checks its bytes, not only its size and time, and the overwrite prompt approves exactly the version it showed. A form that failed to reload no longer becomes the version saves are compared with, a file that was missing is created rather than replaced, and a file in a Windows drive root saves to that root.
  - **Recovery and history:** Restore keeps the recovery copy unless the editor really holds the recovered text; a renamed unit's old copy goes only once the new one is safe; local history never overwrites a version another save published at the same moment.
  - **Project operations:** rollback after a failed operation restores only files the operation wrote, and only while they still hold its output, so edits saved meanwhile survive. Adding a unit or font is one step that rolls back on failure. The program file can no longer be added as a unit or deleted through Delete Unit, and a unit can no longer take the project's name. Remove Font deletes only from a real project `fonts` folder. Opening a project updates only NimRAD's own nimvcl path in `nim.cfg` and keeps comments.
  - **Git Changes:** Unstage refuses when a missing file's staged contents differ from HEAD, since unstaging would lose them; very large diffs are skipped in the gutter.
  - **Tests:** discovery skips special files and bounds how much it reads; each test file is checked again just before compiling and must still lie inside the project; a stopped rerun keeps the earlier failures; failure output is bounded.
  - **Security:** a bare program name (`git`, `nim`) is looked up in PATH only, never in the working directory; formatting uses a private temporary folder.
  - **Replace in Files** refuses to apply when a regular expression gave up on a very long line, naming the files and lines.
  - **Smaller fixes:** Rename's fallback refuses a new name already used in scope; malformed build metadata is a cache miss instead of a crash; the language server is not marked ready before it answers `initialize`; Quick Open preview finds open files reached through links; renaming a form updates `loadForm` paths written as raw or escaped strings; the designer preview keeps the selected issue when the scale changes.

## 0.11.1 - 2026-12-16

Requires nimvcl 0.8.4 (`>= 0.8.4 & < 0.9.0`), nim-lang/sdl3 1.2 and Nim 2.4 or newer. nimvcl 0.8.4 uses the `sdl3_image` module of sdl3 1.2 (on Linux that loads `libSDL3_image.so`, from the development package, like SDL3 and SDL3_ttf).

- **Builds on Nim 2.4.0 to 2.4.2.** Since 0.10.1 a build from the IDE could start `nim` processes without end until the system ran out ("execution of codegen failed: Resource temporarily unavailable"). It hit Homebrew's Nim 2.4.2 on macOS; 2.4.4 was not affected. Fixed with `--spawnCodegen:off`.
- **Keys lost after focus moved by itself.** On Wayland with an input method, Enter, Backspace and the arrows stopped working once focus moved without a click (for example to the terminal's command line when a command ended), until you clicked. Fixed in nimvcl 0.8.3.
- **Terminal.** Text and editing keys typed into the output once a command has ended go to the command line, and a plain `cd` (no `;`, `&&` or pipes) changes the folder of the next commands; `cd` alone returns to the project folder.
- **File watching on Windows.** The dmon watcher now runs on Windows too: freeing a watch no longer races its pending directory read, which had crashed the process. `-d:nimradNoDmon` turns the watcher off on any platform.
- **Word completion.** A half-typed, undeclared word that the language server or nimsuggest offers as itself no longer hides the `[word]` suggestions.
- **Live diagnostics.** A diagnostic the language server lists twice shows once in Messages.
- **Quick Open.** Files in the project folder no longer show their name twice.
- **CI.** macOS passes again. `scripts/test.sh` stops a hung test after a time limit (`TEST_TIMEOUT`) and shows the processes; the tests also run on macOS.

## 0.11.0 - 2026-12-16

Requires nimvcl 0.8.2 (`>= 0.8.2 & < 0.9.0`) and Nim 2.4 or newer. nimvcl 0.8.2 brings 21 fixes from a full review (timers, popups and menus, IME, list and tree selection, inspector input, docking, NIF loading).

- **Full terminal.** On Linux and macOS each command runs in a pseudo-terminal with colours, cursor control, the alternate screen and resizing, so REPLs, prompts and full-screen tools such as `less`, Vim and `htop` work. Keys and paste go to the program. Windows keeps the plain output view. Ported from Araq/focim (see `NOTICE`).
- **Instant file watching.** Changes to project files (another editor, `git checkout`, a coding agent) are noticed at once instead of on the next poll; deleted files reach Recreate, Locate or Close straight away. Polling remains the fallback, and Windows uses polling for now. Uses dmon (BSD-2-Clause).
- **Word completion fallback.** When the unit, the language server and nimsuggest have nothing to offer, completion lists words from the open files, marked `[word]`.
- **Faster typing.** Edits in a 15,001-line file now take about 0.1 ms at the 95th percentile (was 34 ms): completion triggers are checked first, symbols are shared per text version and expensive scans wait for a pause.
- **Format Unit and toolchain off the UI thread.** Formatting and the search for the Nim toolchain run in the background; Format on Save gives up after 3 seconds and saves the text as typed. The status bar says when Format Unit waits for the toolchain.
- **Quick Open.** First results show about five times faster on a cold, large project.
- **Privacy.** Terminal and clipboard histories can stop recording without hiding their lists. Commands typed with a leading space and clipboard texts above a size limit are never recorded. New commands: Tools > Clear Terminal History, Clear Terminal History of All Projects, and Clear Clipboard History.
- **Check on save during a build.** Saving while a build runs now checks the latest saved version once the IDE is idle.
- **Auto-import retry.** When the retry cannot start the compiler, the original errors, error count and F8 navigation stay.
- **Housekeeping.** No more deprecated `std/sha1`; `scripts/test.sh` cleans up on Ctrl+C; CI cancels superseded runs; `scripts/release_strip.sh` makes a smaller Linux build with separate debug symbols; refreshed screenshots.

## 0.10.2 - 2026-12-15

Requires nimvcl 0.8.1 (`>= 0.8.1 & < 0.9.0`) and Nim 2.4 or newer.

- **Build with older sdl3 copies.** nimvcl 0.8.1 no longer needs the `sdl3_image` module, which some sdl3 1.1 installs lack ("cannot open file: sdl3_image").
- **Files deleted outside NimRAD.** Save, Save All and F9 no longer recreate a unit whose files vanished (for example after a branch switch). Choose Recreate, Locate or Close.
- **Closing a project.** Every save prompt is answered before any tab closes. Cancel or a failed save keeps all tabs, edits and undo history.
- **New Form, Remove and import mode.** A failure at any step restores the files, project and tabs, and reports anything that could not be put back.
- **Inherited forms.** Rename and Delete check unsaved code and form text in open descendants, and stop when a descendant cannot be read. Reverting an inherited Timer restores its place. Reverting a colour or font follows the parent again.
- **Search.** Find in Files and Find Usages use a separate Search page, so build errors, output and quick fixes stay. Search reveals a hidden Messages dock, includes unsaved form text and reports skipped files when nothing is found.
- **Live diagnostics.** An unsaved form only hides errors in its own unit and its descendants, and other errors on the same line stay visible.
- **Introduce Variable.** Selections whose evaluation is conditional (after `and`/`or`, in an inline `if`) or order-sensitive are refused.
- **Run and terminal.** A background process that keeps the output open no longer keeps Run or a terminal command busy.

## 0.10.1 - 2026-12-15

Requires nimvcl 0.8.0 (`>= 0.8.0 & < 0.9.0`) and Nim 2.4 or newer.

- **Save and close.** Check for outside changes to project metadata and to source files that a designer edit may update. The tab menu now uses the same conflict checks as Ctrl+S. Close and reopen a project to keep changes made outside NimRAD.
- **Form text and event handlers.** Apply pending NIF edits before cleaning up bindings. Save preserves handwritten and exported procedures. Cancelling an overwrite leaves the form text and code intact.
- **Rename.** Without a language-server result, F2 only changes unambiguous locals and parameters. Other matches are listed for review. Resolved renames check targets first and restore earlier writes on failure. Component renames check receiver types within each routine.
- **Designer shortcuts.** Copy, Paste, Cut and Delete now use the designer's clipboard and dependency checks. Cut leaves unsupported controls in place.
- **Move Unit to Trash.** Choose whether to save unsaved edits before moving a unit. If a file move fails, the tab stays open for recovery and the message lists remaining files.
- **Build and Run.** Run uses the executable path captured when compilation starts, even if the output folder changes during the build. Use **Project > Options > Output folder** instead of compiler flags that redirect the program or disable linking. F9 saves only once before a rebuild.
- **User guide.** Corrected the upgrade command and the Design, Split and Code toolbar options.

## 0.10.0 - 2026-12-14

Requires nimvcl 0.8.0 (`>= 0.8.0 & < 0.9.0`) and Nim 2.4 or newer.

- **OKLCH contrast & shade helpers for swatches and color schemes (`ide/colorswatch`, `ide/colorschemes`):** gutter `hex"#rrggbb"` color swatches now use perceptually contrasting outlines (`swatchOutline`) against the editor gutter background, plus `swatchIndicator`, `ensureReadableContrast`, `deriveSchemeAccent`, and `schemeTint` powered by `nimvcl` 0.8.0's OKLCH/WCAG color API.
- **Keyboard sibling reordering in Object TreeView (`Alt+Up` / `Alt+Down`, `ide/treereorder`):** reorder a selected control earlier or later among its parent's siblings directly from the Object TreeView, updating Z-order, marking the form dirty, syncing the designer and tree selection, and announcing the move in the status bar.
- **Headless IDE benchmark script (`scripts/bench_ide.nim`):** measures large `.nif` form loading (200 controls), `ObjectInspector` binding/refresh, 5,000-line `CodeEdit` highlighting, and `ide/fuzzy` quick-open search with optional `--check` budget verification.
- **Updated `symbolindex.nim`:** regenerated for `nimvcl` 0.8.0 (`Oklch`, `VirtualExtentIndex`, `RasterSurface`, accessibility APIs).

## 0.9.1 - 2026-12-13

Requires nimvcl 0.7.1 (`>= 0.7.1`) and Nim 2.4 or newer.

- **Breaking: `.nfm` form files are no longer supported.** NIF (`.nif`) is the only form file format. When you open a project that still has `.nfm` forms NimRAD asks at once whether to convert them to NIF (the `.nfm` files go to the Trash). Decline and the project opens, but those forms cannot load (their editors show the error; the code view works, nothing is overwritten) until **Project > Convert Forms to NIF...** is run. A unit with a `.nfm` form cannot be renamed until it is converted.

- **NIF form files:** forms are saved as `.nif` ([NIF](https://github.com/nim-lang/nifspec/blob/master/doc/nif-spec.md), the format of the Nimony compiler), the only form file format. **File > New Application / New Form / New Inherited Form** create `unitN.nif` and `loadForm FormN, "unitN.nif"`. The designer clipboard (and Clipboard History's `[2 controls] Button1, Edit1`) uses NIF text. Find in Files, Quick Open, Add to Project, Save As (rename), disk-change reload and inherited-form rebasing work with `.nif` only. A saved `newFormFormat` setting is ignored.
- **Project > Convert Forms to NIF...** converts every `.nfm` form of an older project in one go (it is also what the open question runs): confirms, saves modified units, checks that each converted form reads back identically, writes the `.nif` files, updates the `loadForm` lines and the project file, moves the `.nfm` files to the Trash and reopens the project. All or nothing; errors are listed in Messages. Every string literal in the units that names a converted form file is rewritten in the user's spelling (`"./unit1.nfm"`, backslash paths), and the conversion fails (changing nothing) if one would still name a `.nfm`. A form whose ancestor is a `.nfm` outside the project is converted too but cannot load until that ancestor is converted; Messages and the status line warn about it.

- **View Form as Text (`Alt+F12`):** a third view of a form unit shows the text of its form file (`.nif`; an inherited form shows its own file) in an editor. View > Toggle Form/Text, the designer's right-click menu and `Alt+F12` switch to it and back; going back rebuilds the form from the edited text (checked first, so a text that does not build keeps the text view open with the caret at the error and the message in the status line) and marks it modified. `F12` from the text goes to the code, Split view and Save apply the text first; Save of text that does not build writes it to the form file as it is (and drops the designer, so it cannot overwrite it later). Unapplied text makes the unit modified, counts as an unsaved form for disk-change conflicts, and an unedited text follows a reload from disk. A compiler error in a form file now opens its text view at the line and column. A form that failed to load can be repaired in it. Applying the text rebuilds the form and Save writes the form's canonical text, so only the content typed in the text view is kept, not its formatting, layout or `#...#` comments. While the text view is shown the Object Inspector and Object TreeView are empty, and Bookmarks and Quick Fix do nothing (they belong to the code).

- **Code insight no longer offers nimvcl internals:** the symbol index skips nimvcl's private modules (`nimvcl/private/...`), so Find Unit, auto-import and completion do not suggest them.

## 0.8.1 - 2026-12-12

Requires nimvcl 0.6.6 (`>= 0.6.6`).

- **Clipboard History preview:** the panel now has a read-only preview of the selected row on the right (the editor font and colour scheme, Nim highlighting; designer clips unhighlighted), with a splitter between the list and the preview. The preview hides itself when the panel is narrower than 420 px. **Behaviour change:** a single click (or the arrow keys) only selects and previews a row; **double-click** or `Enter` pastes it (right-click > Paste and `Alt+1`..`Alt+9` are unchanged). When a new text arrives, the selection stays on the same entry, so the preview does not jump while you read it.
- **Terminal history list is hidden by default** (new installs; a saved `"terminalHistory": true` is kept) but easier to find: the **History** button shows the number of commands (`History (12)`) and has a hint, the input line says `Up/Down: history`, and **View > Terminal History** shows or hides the list (it also shows the Terminal). A click on a history row while a command runs now still puts the command into the input line.

## 0.8.0 - 2026-12-12

Requires nimvcl 0.6.6 (`>= 0.6.6`).

- **Clipboard History panel:** **View > Clipboard History** (a tab of Messages, hidden at first) keeps the last 30 texts that entered the clipboard, newest first (the clipboard holds one text; copy a second before pasting the first and the first is not lost). A repeated text moves to the top. Click a row, press `Enter`, or use right-click > Paste to insert it where Paste would (code or designer) in one undo step, without changing the system clipboard; `Alt+1`..`Alt+9` paste rows 1-9 while the panel is shown. `Delete` / right-click > Remove forgets a row, **Copy** puts it back on the clipboard, **Clear All** empties the list. Copied designer controls show as `[2 controls] Button1, Edit1`. The list lives in memory only and is never written to disk (clipboards carry passwords).
- **Terminal command history list:** the Terminal panel has a **History** button that shows or hides a list of recent commands (newest first, remembered in the settings). Click a row to put it into the input line, double-click or `Enter` to run it, `Delete` or the right-click menu (Run / Copy / Remove / Clear History) to forget it. Running a command again moves it to the top instead of duplicating it, up to 100 are kept, and the history is saved per project under `<config>/nimrad/history/` (never in the project folder).

## 0.7.1 - 2026-12-11

Requires nimvcl 0.6.5 (`>= 0.6.5`).

- **Fixed typing while the completion list is open (Wayland):** after `self.Edit1.` the popup took the keyboard focus and got key presses but no text from the input method, so further typing was swallowed (only Backspace worked). The list now opens without taking focus (nimvcl 0.6.5 `takesFocus = false`); together with the 0.7.0 change that keeps it open on printable keys, typed characters go to the editor and narrow the list.

## 0.7.0 - 2026-12-11

Requires nimvcl 0.6.4 (`>= 0.6.4`).

- **Multi-cursor editing & optional minimap (`nimvcl`):** `CodeEdit` now supports Sublime-style multi-cursor editing (`Ctrl+D` select next occurrence, `Shift+Ctrl+L` split selection into lines, `Alt+Click` add/remove caret, `Esc` collapse; duplicate line moved to `Ctrl+Shift+D`) and an optional right-edge minimap (**Tools > Options > Editor > Show minimap**).
- **Split Form & Code View (`Ctrl+\` & 3-way toolbar switch):** **View > Split Form & Code** (and the new **Design | Split | Code** segmented switch on the toolbar) displays a form unit's designer and `.nim` code side by side with a resizable splitter, routing commands and shortcuts to whichever side has focus.
- **Integrated Terminal panel (`Shift+Alt+T`):** **View > Terminal** opens a lightweight dockable command runner panel (tabbed with Messages, hidden by default) backed by `proctree` with command history (`Up`/`Down`), live streaming output, Stop, and Clear.
- **Introduce Variable (`Shift+Ctrl+V`) & Extract Proc (`Shift+Ctrl+M`):** pure lexer- and `fastsyms`-backed refactorings (**Edit > Introduce Variable...**, **Edit > Extract Proc...**) with automatic parameter inference (`var T` for mutated locals, safety checks for control flow and leaked locals) applied in a single undo step.
- **Right-click context menus across the workbench:** added context-aware popup menus to the **Code Editor**, **Editor Tabs** (Close / Close Others / Close Saved / Close All / Save / Copy Path / Toggle / Split), **Object TreeView** (View Default Event, clipboard, Z-order, Revert), **Project Manager** (Open, New Form, Add to Project, Copy Path, Reveal, Delete), **Messages**, **Output**, **Terminal**, **To-Do List**, and **Code Explorer**.
- **Commercial editor polish & Keyboard Shortcuts dialog:** added **`Ctrl+Click` Go to Definition** (with `Ctrl+Hover` hand cursor), **clickable Status Bar** (`Ln:Col` → Go to Line, Git branch → refresh), **steady Breadcrumbs Bar** (`unit.nfm › Form1 › Button1` in Design view — click to switch to Code, eliminating the 24px layout jump), and **Help > Keyboard Shortcuts...** (searchable shortcut reference).
- **Clickable `hex"#rrggbb"` color swatches:** clicking a gutter color swatch opens a compact color picker dialog (RGB channels, `#rrggbb` input, preset swatches, live preview; replaceable `askColor` hook) and replaces the literal in one undo step (preserving alpha on 8-digit `#rrggbbaa` literals).
- **Recent Files Switcher (`Ctrl+E`):** MRU file switcher (`recentfiles.nim`, **Search > Recent Files...**) showing previously visited files first with fuzzy path filtering and caret preservation on open tabs.
- **Messages / Problems Filter Bar:** compact **All | Errors | Warnings | Live** segmented filter + case-insensitive text filter at the top of the Messages tab (`messagespanel.nim`).
- **UX & stability fixes:** fixed completion popup swallowing the first printable character, stripped event bindings when duplicating controls via copy-paste (preserving bindings on cut-paste), fixed color picker preset swatch closure capture, improved Form Designer full-edge resizing & `DockSplit` cursor reset (via nimvcl 0.6.4), snapshotted `DockSite` layout in Focus Mode (`Shift+Ctrl+F12`), promoted **Reset Layout** to the Command Palette, and added pure-Nim `hasGitDir` check for Windows CI.

## 0.6.0 - 2026-12-11

Requires nimvcl 0.6.3 (`>= 0.6.3`).

- **Navigate Back / Forward (`Alt+Left` / `Alt+Right`):** added a bounded jump-history stack (`navhistory.nim`, **Search > Navigate Back / Forward**) recorded on Go to Definition, Quick Open, File Symbols, Next Message, Bookmarks, Code Explorer, Go to Line, and tab switches.
- **Highlight Occurrences Under Caret:** softly highlights all lexer-aware occurrences of the identifier under the caret in the active code view (`occurrences.nim` + `CodeEdit.setDecorations("occurrences", ..., dkBackground)`), skipping comments, strings, and keywords.
- **Find Usages / References (`Shift+F7` / `Alt+F7`):** project-wide references via `nimlangserver` (`textDocument/references`) or `nimsuggest use`, with instant lexer-aware local fallback (`occurrences.nim`), listed in **Messages** for one-click / `F8` jumping.
- **Rename Symbol (`F2`):** renames locals, procs, and types across open editors and project units via `nimlangserver` (`textDocument/rename`) or scoped `fastsyms` + lexer-aware fallback (single undo step per open editor, atomic writes via `writeFileAtomic` for closed project files, replaceable `askRename` hook on `IdeForm`).
- **Inline `hex"#rrggbb"` Color Swatches in the Gutter:** draws color swatches in the `CodeEdit` gutter (`colorswatch.nim` + `CodeEdit.markerPainter` on `mkUser1`) for `hex"#rgb"` / `hex"#rrggbb"` / `hex"#rrggbbaa"` literals in code, coexisting cleanly with bookmarks, errors, and live diagnostics.
- **Maximize Editor / Focus Mode (`Shift+Ctrl+F12`):** **View > Maximize Editor** hides all visible docked side/bottom panels and restores the exact prior panel visibility on second press (and before saving layout on exit).
- **Current-File Symbol Jump (`#` in Quick Open / `Shift+Ctrl+O`):** **Search > Go to Symbol in File...** opens Quick Open in `#` mode (`qmFileSymbols`) for instant fuzzy outline jumping within the active file.
- **Lightweight Git Gutter Diffs & Branch in Status Bar:** asynchronous `git diff --unified=0 --no-color --no-ext-diff HEAD` and `git rev-parse --abbrev-ref HEAD` via `proctree.runChildCapture` (`gitdiff.nim`, zero `libgit2`) showing added/modified/deleted gutter stripes (`mkUser2`) and the active branch in the status bar (silently inactive outside git repos or when `git` is absent).

## 0.5.2 - 2026-12-11

Requires nimvcl 0.6.3 (`>= 0.6.3`).

- **Auto-refresh stale `nimvcl` paths in `nim.cfg`:** opening a project now updates stale `nimvcl-*` `--path:` entries automatically before starting `nimlangserver` (preserving unrelated user `--path:` flags and `@if macosx` blocks).
- **Cleaner live `[live]` LSP diagnostics:** gated `didChange` during active completion and trailing `.`, cleared stale line squiggles on edit, broadened `filterFormDiagnostics` to drop cascading unsaved-`.nfm` errors, fixed `lspFileOf` for the main program file, guarded `Content-Length`, and drained in-flight callbacks on LSP crash.
- **Dialog focus & layout polish:** auto-focused search inputs on show for Quick Open (`Ctrl+P`), Command Palette (`Shift+Ctrl+P`), and Find in Files (`Shift+Ctrl+F`), fixed GroupBox title overlaps in Options, Align, Size, and Find in Files dialogs, and escaped `&&` in Options tab titles.
- **Cross-OS, process & safety hardening:** unified Windows `proctree` onto `CreateProcessW(CREATE_SUSPENDED)` + Job Objects + spawn lock + `PeekNamedPipe`, fixed POSIX reap race and unbounded kill escalation, added shared `runChildCapture` timeouts for `formatter` and `toolchain` (with `choosenim` mtime tracking), made `nimsuggest.stopSuggest` deadlock-free, hardened Windows/macOS/Linux `osshell` and case-only `renameProject`, and fixed window-close/paste/outline/quickfix/symbolscan edge cases.
- **Performance & refactoring:** moved `buildcheck` hashing off the UI thread, cached `projectUnitSyms` by `(model, version)`, made Command Palette lazy, unified `fastsyms` identifier collection into one pass, reduced UI/Messages/tree churn, consolidated shared helpers, and removed dead code.

## 0.5.1 - 2026-12-10

Requires nimvcl 0.6.2 (`>= 0.6.2`, now installed from the official Nimble package list).

- **Camel-hump fuzzy matching & Tool Palette search:** added an IntelliJ-style camel-hump / word-start fuzzy matcher (`fuzzy.nim`) and upgraded Tool Palette filtering (`palette.nim`) so queries like `SG` or `cb` find `StringGrid`, `CheckBox`, and `ComboBox` ranked cleanly by prefix, substring, camel-hump, and keyword alias.
- **Fast scoped & UFCS Tier-1 Code Insight:** added `fastsyms.nim` (scoped locals/parameters, object fields, `object of Base` inheritance, enum members, UFCS receivers, multi-line signatures, and `##` doc comments) and upgraded `codeinsight.nim` / `codecmds.nim` for instant 0 ms local completion (with camel-hump matching, scoped locals, UFCS dot-completion, and cached cross-unit exports), cross-unit parameter hints, and instant local Go to Definition (`Ctrl+Alt+G`) before falling back to LSP / `nimsuggest`.
- **Quick Open (`Ctrl+P`) & Command Palette (`Shift+Ctrl+P`):** added a unified Quick Open dialog (`quickopen.nim`, **Search > Quick Open...**, **Tools > Command Palette...**) supporting fuzzy file jumping, `file:line`, `@symbol` across project units, and `>command` for all enabled IDE actions.

## 0.5.0 - 2026-12-10

Requires nimvcl 0.6.2 (`>= 0.6.2`).

- **Delphi 2010+ dockable Tool Palette & clean toolbar:** moved the Component Palette into a movable vertical `DockPanel` (`Tool Palette`, docked below Project Manager on the right by default, with live category tree filtering and `View > Tool Palette`), freeing a clean full-width single-row toolbar with Find, Find in Files, Syntax Check, Format Unit, Theme, and Options buttons.
- **Form Designer right-click context menu:** right-clicking on a form or component opens Cut/Copy/Paste/Delete, Bring to Front/Send to Back, Align/Size/Tab Order, Revert to Inherited, and View Code (`F12`).
- **Tabbed `Tools > Options...` dialog & 14 popular syntax color schemes:** added a 4-tab Options dialog (**Editor**, **Syntax Colors** with live Nim preview and per-token color/Bold/Italic overrides, **Code Insight & LSP**, **Toolchain & Lint**) with 14 built-in schemes (*One Dark*, *Catppuccin Mocha / Macchiato / Latte*, *Dracula*, *Nord*, *Tokyo Night*, *Gruvbox Dark*, *Monokai*, *Solarized Dark / Light*, *Delphi Classic*, *GitHub Light*, *Default*) and full `CodeEdit` display flags.
- **Format Unit (`Shift+Alt+F`) & style linting:** added `nimpretty` / `nph` formatting (with format-on-save and timeout guard), `--styleCheck:hint` support, and optional `nim check` on save when LSP is off.
- **On-demand `nimsuggest` fallback:** when `nimlangserver` is not installed or disabled, Go to Definition (`Ctrl+Alt+G`), explicit `Ctrl+Space` completion, and `Shift+Ctrl+Space` parameter hints fall back to an on-demand `nimsuggest` process (resolved from the Nim toolchain, auto-stopped on idle, 500 MB RSS cap, project close, or IDE exit).
- **Read-only external file tabs (`[RO]`):** Go to Definition and compiler/traceback jumps into `nimvcl` or Nim's standard library now open the source file directly in a read-only tab (deduplicated by canonical path, excluded from saves and sessions).
- **Idle disk-change auto-reload:** open files are checked every 2 seconds on idle; unmodified `.nim`, `.nfm` (with safe pre-parse and inherited descendant rebasing), and `[RO]` tabs reload automatically while preserving caret, scroll, and numbered bookmarks, while modified tabs keep unsaved edits and notify once.
- **Single-instance project locking:** opening a project acquires an OS-released lock under `<config>/nimrad/locks/` (no `.lock` files in project repos) and warns with the owner PID if another NimRAD window already has the project open.
- **OS file manager integration:** added **Reveal in File Manager** (File menu and Project Manager right-click menu) and **Move Unit to Trash...** (Project menu and Project Manager right-click menu, using the OS Recycle Bin / macOS Trash / FreeDesktop Trash 1.0).
- **`.gitignore`-aware Find in Files:** folder-scope Find in Files now respects `.gitignore`, `.git/info/exclude`, and nested repositories in pure Nim without invoking `git`.
- **Toolchain shim resolution:** bypasses `choosenim` proxy shims via cached `nim dump --dump.format:json` (auto-refreshing when the shim path or mtime changes).

## 0.4.2 - 2026-12-08

Requires nimvcl 0.6.1 (`>= 0.6.1`).

- **Duotone Soft-Fill icons & unified single-row toolbar:**
  - Upgraded `icons.nim` to a 2-layer duotone procedural renderer (rounded stroke + soft tinted fill) for all 35 IDE icons and 36 palette icons, adapting automatically when toggling light/dark themes.
  - Replaced the 2-row toolbar with a single unified toolbar featuring labeled **Compile** and **Run** buttons, a **Stop** button, and a **`Design | Code`** `SegmentedControl` toggle synced with `F12` and active-unit state.
- **Auto-popup code completion & parameter hints:**
  - Automatically opens code completion right after `.` (e.g. `self.`, `Form1.`, `Button1.`) or after typing 2+ identifier characters outside comments and string literals, without hijacking `Enter` (use `Tab` to accept, or navigate with arrows then `Enter`).
  - Pressing `Ctrl+Space` while the auto-popup is open promotes it to manual mode (or inserts immediately when only one match remains).
  - Typing `(` or `,` automatically shows parameter hints (local + LSP).
  - Added `autoComplete`, `autoCompleteDelayMs`, and `autoCompleteMinChars` settings in `settings.json`.
- Refreshed `symbolindex.nim` for `nimvcl 0.6.1`.

## 0.4.1 - 2026-12-08

Requires nimvcl 0.6.0 (`>= 0.6.0`).

- **LSP Phase 2 (rich editor integration with `nimvcl 0.6.0`):**
  - Inline diagnostic squiggles (`dkSquiggleError`, `dkSquiggleWarning`, `dkSquiggleInfo`) via `CodeEdit.setDecorations("lsp", ...)` with UTF-16→UTF-8 range conversion and unsaved-form component filtering.
  - Mouse-hover tooltips (`CodeEdit.onHover` / `onHoverEnd`) combining inline diagnostic tips with asynchronous `textDocument/hover` replies in a wrapped multi-line `TipPanel` (`showMultiLineTip`).
  - LSP-backed Parameter Hints (`Shift+Ctrl+Space`) via `textDocument/signatureHelp`, extending parameter hints to `nimvcl` and stdlib procs.
  - Refreshed `symbolindex.nim` for `nimvcl 0.6.0`.

## 0.4.0 - 2026-12-08

Requires nimvcl 0.5.1 (`>= 0.5.1`). Optional `nimlangserver` support (falls back seamlessly to built-in code insight when `nimlangserver` is not installed).

- **Optional Nim Language Server (`nimlangserver`) integration (LSP MVP):**
  - Added `PipedChild` / `startChildPiped` in `proctree.nim` with separate stdin/stdout/stderr pipes and process-group / Windows Job Object cleanup.
  - Added `lspproto.nim` (JSON-RPC 2.0 `Content-Length` framing, file URI conversion, UTF-8/UTF-16 column conversion, response parsers, and unsaved `.nfm` form-component diagnostic filtering).
  - Added `lspclient.nim` (background reader/writer threads, `workspace/configuration` `projectMapping` handshake gating, debounced document sync, crash backoff, and clean shutdown).
  - Added `lspcmds.nim` and IDE wiring: live diagnostics in Messages (`[live]`) + gutter markers (`mkUser0`) + status bar on caret line, asynchronous merged code completion (`Ctrl+Space` shows local candidates immediately and merges LSP results in place via `codepicker.updateRows`), and **Search > Go to Definition** (`Ctrl+Alt+G`).
  - Added `lspEnabled`, `lspPath`, and `lspTimeoutMs` settings in `settings.json`.
- **Code insight, editor & cleanup improvements:**
  - Fixed `Form1.` member completion (in addition to `self.`).
  - Unified `isIdentByte`, `RoutineWords`, `splitParams`, and `codeOfLine` in `nimsource.nim` across `codeinsight`, `codeoutline`, `codepicker`, and `symbolscan`.
  - Batched Output panel updates in `messagespanel.nim` via `addStrings`, fixed `nimPath` stripping and `window.maximized` validation in `ideconfig.nim`, removed the `[UnreachableElse]` warning in `buildcheck.nim`, and removed unused imports in `session.nim`.

## 0.3.4 - 2026-12-08

Requires nimvcl 0.5.1 (`>= 0.5.1`).

- Aligned saved window coordinates with nimvcl 0.5.1 display scaling and refreshed the symbol index.
- Process & builder stability: fixed POSIX low-fd (`0..2`) collision in `posix_spawn`, fixed the `SIGKILL` escalator PID/PGID reuse race and exit flush, added `shutdownBuilder()` to join worker threads cleanly before `Application.shutdown()`, prevented pipe deadlocks on early `readSome` errors, configured `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE` on Windows, bounded line scanning and stop-path backpressure, and fixed the compile-cancellation race.
- Designer & inheritance: rebind the Object Inspector and bump `UnitEditor.designGen` for the Object TreeView after `rebuildDesign`, and preserve unsaved form changes when `rebaseOnAncestor` fails.
- Project & imports: roll back unit renames completely when `.nimproj` fails to save, fix `addUserImport` with multi-line bracket imports, and scope `import nimvcl` checks in `importsModule` to `nimvcl/*` modules.
- Messages & build checks: strip ANSI SGR codes, fix column-0 compiler diagnostics and space-padded lineless traceback frames, guard `buildcheck` timestamp overflow (bumping `StampVersion` to 2), handle unreadable directories, and follow symlinked subdirectories with cycle detection.
- Editor & utilities: keep exact matches in code completion and cache the candidate pool while narrowing, fix bookmark tracking on multi-line inserts at column 0 and pre-shift undo recovery, harden `findinfiles` (unreadable dirs, symlinks with cycle guard, streaming matches), and back up corrupt `settings.json` before falling back to defaults.

## 0.3.3 - 2026-12-01

Requires nimvcl 0.5.0 (`>= 0.5.0`).

- Component palette, icons, unit imports and symbol index updated for nimvcl 0.5.0 (`ToggleSwitch`, `SegmentedControl`, `RichView`, `TrayIcon`, `Notifier`, `scaledImage`, `focusVisible`, `stayAliveWhenHidden`).
- Global `Application.onException` handler so unhandled `CatchableError`s report and keep the IDE running instead of exiting and losing unsaved work.
- Designer nil-guards (`hasDesigner`) when a form's `.nfm` fails to load, `NonVisualTile` child unwrapping in `deleteSelection`, open-descendant protection during empty-handler pruning, and popup dismissal on tab switch/close/view toggle.
- Project, parser, codegen and build hardening: style-insensitive (`styleKey`) unit collision checks and case-only rename support, `beforeMainEdit` failure abort, bracketed `renameImport` handling, `parseInt` overflow guards in `todoscan` and `messages`, single-line section handling in `codeoutline`, Windows Job Object and POSIX process-group `SIGKILL` escalation fixes, and build exception recovery.

## 0.3.2 - 2026-11-21

- `nimble install` failed with "cannot open file: sdl3" when nimvcl or the SDL3 binding was already installed: nimvcl is now required by version range (`>= 0.4.1`, which requires SDL3 the same way) instead of a pinned tag.

## 0.3.1 - 2026-11-21

- The IDE builds without compiler warnings (unused imports removed), so `nimble install` is quiet.

## 0.3.0 - 2026-11-21

A full audit of the IDE and of nimvcl, Delphi-style features and the switch to the new nimvcl APIs; requires nimvcl 0.4.0.

- Two bookmarked lines swapped with Alt+Up/Down swap their bookmark numbers with them (nimvcl `onLinesMove`).
- Numbered bookmarks follow the gutter markers: a deleted bookmark line frees its slot (undo brings it back) and a line moved with Alt+Up/Down keeps its bookmark.
- Double click on the form creates `FormCreate` (its `onCreate`, like Delphi) instead of `FormShow`; the default events come from nimvcl.
- Designer: changes made in the Object Inspector (a rename and a handler change included) are undo steps of the form designer (Ctrl+Z), and Edit > Size and Tab Order are one undo step each.
- View > Code Explorer: a docked tree (a tab of Object TreeView, closed at first) of the active
  unit's top-level declarations: Types, Procs, Constants, Variables, Imports. Double click or
  Enter jumps to the line; it follows the active editor and the text after a short pause in typing.
- View > To-Do List: a docked list (a tab of Messages, closed at first) of the `# TODO`, `# FIXME`,
  `# NOTE`, `# HACK` and `# XXX` comments of the project's units: priority (`# TODO 1: ...`), text,
  unit, line; owner and category (`(me)`, Delphi's `-oMe -cUI`) are read too. Unsaved text of open
  units is scanned first; double click opens the place; refreshed on Refresh, when shown and after a save.
- Opening a project brings back the units that were open when it was closed (or the IDE was
  left) and the active one; units that are gone are skipped. Kept in `settings.json`
  (`sessions`, last 20 projects), not in the `.nimproj`.
- Clickable runtime tracebacks: a Nim traceback in the output of the running program (frames and
  the `unhandled exception` line) is listed in Messages; double click or `F8` opens the file and
  line of a project unit. Messages is shown when the program ended with one.
- Edit > Parameter Hints (`Shift+Ctrl+Space`): inside `name(` on the current line, a hint over
  the line shows the parameters of the proc, func, method, template, iterator or macro called
  `name` that the unit declares. It closes when the caret leaves the call.
- Edit > Insert Template (`Ctrl+J`): code templates (`proc`, `func`, `if`, `ife`, `for`, `fori`,
  `while`, `case`, `try`, `tryf`, `when`, `block`, `obj`, `echo`, `discard`). When the word before
  the caret is a template's name it is expanded, indented like the line, with the caret at the
  right place; otherwise the templates are listed like completions. Your own go into
  `settings.json` as `"codeTemplates": [{"name", "description", "code"}]` (`|` marks the caret).
- Edit > Complete Code (`Ctrl+Space`): the names that fit the word before the caret, listed under
  it (`Up`, `Down`, `PageUp`, `PageDown` choose, `Enter` or `Tab` insert, `Esc` closes; typing
  narrows the list, `Backspace` widens it). After `self.` they are the form's components and its
  properties and events, after `Button1.` the properties and events of that component's class;
  elsewhere the identifiers of the unit, the components, nimvcl names and keywords. One match
  is inserted at once.
- Search > Find in Files... (`Shift+Ctrl+F`): text (the selection or the word at the caret to
  start with), case sensitive, whole words, regular expression, in all units of the project
  or in the project folder (`.nim` and `.nfm`; not hidden folders, `nimcache` or the output
  folder). The lines found are listed in Messages (file, line, text); a double click or `F8`
  opens the place, a form file opens the form. Units with unsaved edits are searched as
  edited. At most 1000 lines are listed, files over 2 MB are skipped.
- Numbered bookmarks as in Delphi: `Shift+Ctrl+0` .. `9` set bookmark N on the caret line (or
  remove it when it is on that line), `Ctrl+0` .. `9` go to it, also in another unit. The
  gutter shows a bookmark icon, bookmarks follow their line while you edit, and a number is
  used once in the whole project. Search > Toggle Bookmarks and Go to Bookmark list them.
  They are not saved with the project.
- Tools > Editor Options... is a dialog now: font family, font size, tab width, insert spaces for
  Tab and line numbers. It applies to every open and new editor and is kept in `settings.json`
  (`editorFontFamily`, `editorTabWidth`, `editorInsertSpaces`, `editorLineNumbers`; files
  without them keep working). The default tab width stays 2.
- Project > Build (`Shift+F9`) compiles everything again with `-f`, ignoring the up-to-date
  check; Project > Syntax Check runs `nim check` and lists the messages like a compile,
  without making a program or writing the build record. Program Reset stops either.
- Edit > Align... and Edit > Size... (Delphi's dialogs): left sides, centers, right sides, space
  equally or center in window, horizontally and vertically; shrink to smallest, grow to
  largest or an exact width and height. Edit > Tab Order... lists the controls of the selected
  control's parent in tab order with Move Up and Move Down and saves it as `tabOrder` in the form.
- Save removes an event handler that is still the generated stub (its body is only `discard`)
  and clears the events bound to it, as Delphi does. A handler with any code of yours, one
  that other code calls, one an inherited component uses, or one a descendant form uses stays.
- A double click in the designer creates the default event of the class, as in Delphi:
  `onChange` for Edit, Memo, ComboBox, TrackBar, ScrollBar, SpinEdit, CheckBox, ListBox
  and RadioButton, `onTimer` for Timer, `onShow` for the form, `onClick` otherwise.
- Stop (Program Reset) asks the program and the processes it started to end first
  (SIGTERM on Linux and macOS) and kills what is still running after 0.3 s.
- Saving keeps the permissions of the file (an executable script stays executable) and
  writes through a symbolic link instead of replacing it.
- The window comes back where it was (position, size, maximized). A saved docking layout
  that cannot be used no longer fails silently: the default layout is shown and the
  status bar says so. Component search also finds a class by other words (`tabs` finds
  PageControl, `multiline` Memo, `interval` Timer); a class without an icon shows its
  name on its palette button.
- Save no longer silently overwrites a `.nim` or `.nfm` that another program changed
  since the unit was opened or last saved: it asks "... changed on disk. Overwrite?",
  and Cancel leaves the file alone (the save counts as failed, so closing stays open).
- The Object TreeView is no longer looked at again after every property change or drag
  step, and when it is rebuilt (a component added, removed, renamed or moved) the nodes
  you collapsed stay collapsed and the scroll position is kept.
- Edit > Revert to Inherited is enabled only while the designer shows and the selected
  property (or component) really differs from the ancestor form's.
- Help > About shows the version from `nimrad.nimble` (it said 0.0.1).
- Closing a tab that is not the active one keeps the active tab.
- Smaller fixes: a main file that cannot be saved before the IDE edits it is reported and
  its text kept; Save As / Save Project As stop when a file cannot be saved first;
  a path from `$NIMVCL_SRC` is made absolute and `nimble path` giving nothing no longer
  yields a relative `src`; a project listing the same unit twice is refused; `&` in a
  project name no longer becomes a mnemonic in File > Reopen; `nimrad FILE.nimproj`
  opens the project, and unknown options or `--project` without a file are reported on
  stderr; a settings file that cannot be written is reported once in the status bar.
- Opening a project that cannot be read (corrupt, made by a newer version, no permission)
  no longer removes it from File > Reopen; only a project whose file is gone is dropped.
- Add to Project checks first that the file exists and is a `.nim` file, takes a relative
  path from the project's folder, and refuses a form whose `.nfm` cannot be read (it used
  to add a form unit without a form type).
- File > New Application that fails half way removes the files it made (so trying again
  works) and reopens the project that was open; changing the import mode in Project >
  Options puts the files back when one cannot be written; Remove Font deletes the font
  file only after the project and the main file were saved.
- New Form refuses a unit name whose form type would hide a nimvcl class (`button`
  gives `Button`).
- Add Font File refuses a second file with the same family and style (the program would
  not compile).
- Saving a project keeps the keys this version does not know inside unit and font
  records (as it already did at the top level).
- Output: a partial line (a prompt without a newline) shows after 0.2 s instead of
  waiting for the rest; Program Reset after the program ended on its own no longer
  reports "cancelled".
- Quick fixes: "Did you mean ...?" is refused ("compile again") when its line has changed
  since the build instead of editing the wrong place; an import for a file outside
  the project says so instead of "already imported"; the automatic import option
  only adds types and `newXxx` constructors, not noise names like `caption` or `add`.
- Stopping a build or program can no longer hit an unrelated process (a reaped pid or
  a reused job handle), and a program started elsewhere at the same moment cannot
  keep a build's output open (the pipe is close-on-exec from the start).
- Run and Compile no longer walk `.git`, nimcache or the output folder when checking
  whether the program is up to date, and files unchanged since the last build are
  not hashed again, so the pause on large project folders is gone.
- Run no longer skips the build wrongly: an output folder that is (or contains) the
  project folder, or `-o`/`--out`/`--outdir` among the project's flags, always
  builds, and a module replaced during the build (even keeping an older time)
  is noticed by the next check.
- A build lists up to 100 errors in Messages (`--errorMax:100`), not just the first;
  a project's own `--errorMax` flag still wins.
- Messages: the gcc/ld lines that follow `Error: execution of an external compiler
  program ... failed` are kept in that message instead of being dropped.
- A new handler stub of an inherited event puts the caret on its `discard`, not on
  the hint comment; the fallback placement after the imports skips the lines of
  a multi-line `import a,\n  b`; a unit with mixed line endings is no longer
  rewritten as all-CRLF; reloading a unit from disk keeps the selected control.
- A control import stays in a unit's managed import block while the unit's code
  still names the class (`Timer(...)`, `cast[Label](x)`), also after the last
  object of the class left the form.
- The program file: a commented-out `# let x = newForm1()` is not taken for the
  form's create line, and a file whose first line has no CRLF but others do keeps
  its CRLF endings when units are added.
- Handler and component names are compared the way Nim does (case after the first
  letter and underscores ignored): `button1click` is the handler `button1Click`
  and no second stub is added.
- A proc such as `proc makeForm(): Form1` or `proc f(a = 1): Form1` is no longer
  taken for an event handler of Form1.
- A file that cannot be written (read-only, disk full) is reported when saving,
  closing a tab or project, or closing the window, instead of raising; a failed
  save counts as Cancel, so nothing is lost.
- Closing the window saves the units like Save All does (forms inheriting from
  another are written before it), and asks about all of them first.
- Remove from Project on a form that others inherit from says so and keeps its
  tab open; a failure while removing is reported instead of raising.
- New Application, Open Project and closing the project are refused (and
  disabled) while the compiler or the program runs, so the build's messages
  and fixes no longer reach another project. Use Program Reset first.
- An unexpected error while running the compiler or the program no longer
  leaves the IDE busy for good: the job always ends, the error is listed as
  output and the child process is always waited for.
- A form file that does not parse no longer makes the unit lose its control
  imports.
- A unit that cannot be written stays marked as modified.
- Deleting a control that has children no longer breaks forms inheriting from
  this one: the check covers every control below the selected ones.

## 0.2.1 - 2026-11-20

- Editor tabs leave room for the close button again (nimvcl 0.2.1).

## 0.2.0 - 2026-11-20

- The Object Inspector's popup (Revert to Inherited) acts on the row that was
  right-clicked, and properties that differ from the ancestor form show their
  name in bold. The ancestor form is read once per version of its file.
- Remove Font unregisters the family in the IDE; closing or switching projects
  unregisters the project's fonts.
- Inherited forms stay current while open: saving an ancestor rebuilds the open
  descendants on top of its new file, keeping their selection, their unsaved
  code and their unsaved form changes (laid over the new ancestor as
  differences). Save All writes descendants before ancestors.
- **Project > Remove Font...** removes a font from the project, the program
  file's font block and the `fonts/` folder.
- A form that uses a component class of the project (declared with
  `ref object of` or registered with `registerClass` in one of its units, or
  named in `classImports` of the `.nimproj`) gets the import in its managed
  import block, also when the designer cannot show the form. Quick Fix and
  Find Unit offer those units too.
- Renaming an event handler in the Object Inspector renames its proc (when no
  other event uses it) instead of leaving it behind with a second stub.
- Code review leftovers: a unit file is saved through a temporary file;
  `codegen` finds procs with the lexer (a column-0 comment or a string line no
  longer cuts a body); `from x import name` is not taken for an import of unit
  `name` when a unit is renamed; compiler flags with a quoted space survive
  Project > Options; New Form skips a number whose `.nfm` exists and refuses a
  form type another unit has; New Application refuses a folder that holds its
  files; the main form's unit cannot be removed through the model; an open
  descendant follows the rename of its ancestor; the Object TreeView follows
  edits through the editor's own notification; the nimvcl folder is looked up
  once, not for every compile; `--shots` is gone from the program (use
  `scripts/docshots.nim`).
- Inherited forms: **Edit > Revert to Inherited** (also in the Object
  Inspector's context menu) puts the selected property back to the ancestor's
  value, **Revert Component to Inherited** every property of the component;
  the value then leaves the descendant's `.nfm`.
- A right click in the Messages window selects the row under the mouse before
  the context menu opens, so Quick Fix acts on that message.
- Run skips the compiler when nothing changed: it compares the files the
  compiler read (from the list it leaves in the nimcache), the project
  folder, the compiler arguments and the program, and builds at any doubt.
  The nimcache of a project is now `<output folder>/nimcache`.
- The IDE is now called NimRAD (Rapid Application Development). The package,
  the program and the main module are `nimrad` (was `nimvcl_ide`), and the
  repository is https://github.com/Vyrnexis/NimRAD.
- Settings move from `nimvcl-ide/` to `nimrad/` in the user config folder the
  first time NimRAD starts (only when `nimrad/` does not exist yet).
- New projects get `# nimrad: ...` marker comments. Projects with the old
  `# nimvcl-ide: ...` markers (and the `# nimvcl-ide: all` import tag) are
  still recognised and are edited in place, keeping their markers.

## 0.1.6 - 2026-11-19

- Unit paths are stored canonical like the project's own path, so a unit
  named through a symlink (macOS: /var is /private/var) gets a working
  relative import.

## 0.1.5 - 2026-11-19

- macOS: the IDE builds again (the process-tree code took `environ` from
  `_NSGetEnviron`).
- Windows: a program started by Run or a build sees the end of its input
  instead of waiting forever; Stop ends the program even when it could not
  be put into a job object.

## 0.1.4 - 2026-11-19

Fixes from a full code review; requires nimvcl 0.1.4.

- Run always builds first (nim c is incremental), so it can no longer start a
  stale program.
- Stop ends the whole process tree (process group on Linux/macOS, job object
  on Windows).
- Renaming or deleting a component that a descendant form inherits or uses is
  refused; renaming a unit or project rolls back if a step fails.
- Timers of a designed form stop when its editor closes.
- `.nimproj`: the format version is `formatVersion` (no longer clashing with
  the application `version`); files from a newer IDE are refused; unknown
  fields survive a save; project files are written atomically.
- Units outside the program folder are imported by relative path.
- Compiler and program output arrive in batches; the Output tab keeps the
  last 5000 lines.
- Quick fixes read form files only when an error could need them; panels
  refresh only when something changed.
- Internals: project paths are canonical from load; one module for Nim source
  facts; the main form is split into focused modules with a single build
  state.

## 0.1.3 - 2026-11-19

- Windows and macOS support (experimental), with CI jobs for both; requires
  nimvcl 0.1.3.
- Windows: the built program's path gets the `.exe` suffix; `nim` is found
  on `PATH` as `nim.exe`.
- macOS: the IDE and the projects it builds link SDL at build time, and new
  projects get the same flags in their `nim.cfg` so `nim c` works outside
  the IDE. Compiler messages match units by real path (`/private/var`).
- Project files are read with `/` or `\` path separators.

## 0.1.2 - 2026-11-19

- Quick fix for missing imports: when a build fails on an undeclared nimvcl
  name, Messages offers "Add import ..." (Ctrl+.), adds it above the
  IDE-managed block and rebuilds. Several candidate modules give a chooser.
- "Did you mean Edit1?" for a component name written with the wrong case of
  its first letter (Nim is case-sensitive there).
- Search > Find Unit (Shift+Ctrl+A) adds the import for the name at the caret.
- Project options: "Add missing nimvcl imports automatically" (off by
  default) and "Import all of nimvcl" (simpler, slower builds).

## 0.1.1 - 2026-11-19

- New units and the program file import `nimvcl/prelude`, so handler code can
  call `showMessage`, `messageDlg`, `inputBox`, timers, colours and fonts
  without extra imports. Requires nimvcl 0.1.2.
- Projects created with 0.1.0 keep working; to get the same in them, add
  `import nimvcl/prelude` to each unit, above the `nimvcl-ide: imports` block.

## 0.1.0 - 2026-11-18

First public release.

- Form designer on the nimvcl property registry, Object Inspector, Object
  TreeView, component palette with search (`Ctrl+Alt+C`).
- Code editor with Nim highlighting; events created by double click; `F12`
  switches between form and code.
- Compile and run in the background, with messages, jump to errors, live
  program output.
- Inherited forms (File > New Inherited Form).
- Design-time editors for pictures, image lists, string lists and collections;
  colour and `font.color`; font drop-down; project fonts (Project > Add Font
  File).
- Form units import only the controls they use, so builds are fast.
- Editable program file with managed import and form blocks.
- Docking panels with a saved layout; light and dark themes.
- nimvcl is found without environment variables: `$NIMVCL_SRC`, the folder the
  IDE was compiled against, or `nimble path nimvcl`.
