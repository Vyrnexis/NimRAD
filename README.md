<p align="center">
  <img src="assets/nimrad.svg" width="96" height="96" alt="NimRAD logo">
</p>

<h1 align="center">NimRAD</h1>

<p align="center">
  <a href="https://github.com/Vyrnexis/NimRAD/actions/workflows/ci.yml"><img src="https://github.com/Vyrnexis/NimRAD/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="https://github.com/Vyrnexis/NimRAD/tags"><img src="https://img.shields.io/github/v/tag/Vyrnexis/NimRAD?label=version&color=F5B800" alt="Version"></a>
  <a href="https://nim-lang.org/"><img src="https://img.shields.io/badge/Nim-%3E%3D%202.4.0-FFE953?logo=nim&logoColor=181C24" alt="Nim >= 2.4.0"></a>
  <a href="https://github.com/Vyrnexis/nimvcl"><img src="https://img.shields.io/badge/nimvcl-0.11.4-1E2638" alt="nimvcl 0.11.4"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue" alt="MIT License"></a>
</p>

NimRAD (Rapid Application Development) is a Delphi 7-like RAD IDE for Nim,
built on [nimvcl](https://github.com/Vyrnexis/nimvcl), the Delphi VCL-style GUI
library for Nim and SDL3. You draw a form from a component palette, set
properties in an object inspector, write event handlers in a code editor, and
build and run the program with one key. Forms are saved as plain-text `.nif`
(NIF) files that nimvcl loads at compile time, so a finished program has no designer
runtime. (NimRAD was called nimvcl-ide before 0.2.0; see
[Upgrading](#upgrading-from-nimvcl-ide).)

![NimRAD: the form designer](docs/images/ide-designer.png)

<p>
<img src="docs/images/ide-code-build.png" width="32%" alt="The handler code and a successful build">
<img src="docs/images/ide-palette-search.png" width="32%" alt="Searching the component palette">
<img src="docs/images/ide-inherited.png" width="32%" alt="An inherited form">
</p>
<p>
<img src="docs/images/ide-compile-error.png" width="32%" alt="A compile error and the jump to it">
<img src="docs/images/ide-dark.png" width="32%" alt="The dark theme">
<img src="docs/images/ide-code-catppuccin.png" width="32%" alt="Code editor with Catppuccin Mocha syntax theme">
</p>
<p>
<img src="docs/images/ide-code-onedark.png" width="32%" alt="Code editor with One Dark syntax theme">
</p>

**Status:** version 0.14.1, built on nimvcl 0.11.4 (`nimrad.nimble` requires
`>= 0.11.4 & < 0.12.0`), with optional `nimlangserver` LSP integration (and on-demand `nimsuggest` fallback). Linux is the supported platform; Windows and macOS are
experimental. New to it? Start with the [tutorial](docs/tutorial.md); the
[user guide](docs/user-guide.md) covers the rest, and the online
[nimvcl Component Reference](https://vyrnexis.github.io/nimvcl/) documents every
control's properties, events, and examples. Source:
<https://github.com/Vyrnexis/NimRAD>.

## Features

Each group is covered in the [user guide](docs/user-guide.md).

### Designer

- **Form designer** on top of the nimvcl property registry. Drop components
  from the dockable **Tool Palette**, move and size them (grid and guide lines),
  and edit properties in the Object Inspector and Object TreeView. Right-click a
  component or the form for Cut/Copy/Paste/Delete, Z-order, Align/Size/Tab Order,
  Revert to Inherited and View Code. Forms are saved as `.nif` (NIF) files; a
  project with older Delphi-style `.nfm` forms is offered a conversion when it
  opens (also **Project > Convert Forms to NIF...**).
- **Data entry without glue code**: link fields, lists and grids to a `DataSource`
  in the Object Inspector, check input with `Validator` and `MaskEdit`, and let
  `FormStorage` remember the window. The [contact-book](examples/README.md) example
  shows them together.
- **Tool Palette search** (`Ctrl+Alt+C`): filter by prefix, substring, camel-hump
  initials (`SG` for `StringGrid`) or keyword alias; `Enter` drops the match.
- **Inherited forms & live-linked Frames** (**File > New Inherited Form**,
  **File > New Frame**): a descendant form or embedded live `Frame` stores only
  its differences and follows the source unit. Changed properties show in bold;
  **Revert to Inherited** puts one back.
- **DataModules** (**File > New DataModule**): non-visual container units for
  shared `ActionList`, `ImageList`, `Timer`, and components.
- **Visual Anchor Editor**: configure Lazarus-style sibling/parent `AnchorSides`
  and spacing directly from the designer context menu with cycle prevention.
- **Property editors** for pictures, image lists, string lists, collections
  (columns, panels, pages, buttons, actions, menu items), the `ListView` and
  `TreeView` item editors, the `StringGrid` cell editor, and drop-downs for
  component references (`images`, `popupMenu`, `action`, `menu`).
- **Colour and font pickers**: click `...` (or `Ctrl+Enter`) on a colour or font
  row to preview changes; type `#rrggbb` or use the swatch. **Project >
  Add Font File** embeds a `.ttf` or `.otf` in the program, **Remove Font** takes
  it out. See [Colours and fonts](docs/user-guide.md#colours-and-fonts).
- **Events and form text**: double click a component to create its handler;
  `F12` switches between form and code, `Alt+F12` edits the form file's text
  (Delphi's View Form as Text).
- **Custom form fields**: typed `var` declarations under `loadForm` give each
  instance its own fields; generated handlers go after them and they survive
  saving and renaming a unit.
- **Designer preview and accessibility checks** (**Component > Designer Preview
  and Accessibility...**): view the form at 100-200% scale with longer captions,
  and jump from a clipping, overlap, tab-order or shortcut warning to the control.
- **Object TreeView reordering**: `Alt+Up` / `Alt+Down` move the selected control
  among its siblings.
- **Split view**: **Form & Code** side by side (`Ctrl+\` or the **Design | Split |
  Code** switch). It stays open while you place components, create handlers or
  jump to a line; **View > Swap Split Panes** puts the code on the left; each form
  reopens in the view it was last shown in.

### Code editor

- **Syntax and layout**: 14 built-in colour schemes (*One Dark*, *Catppuccin*,
  *Dracula*, *Nord*, *Tokyo Night*, *Gruvbox*, *Monokai*, *Solarized*, *Delphi
  Classic*, *GitHub Light* and more, editable in **Tools > Options...**), built-in
  highlighting for Nim, JSON, XML, HTML, CSS, and Markdown, rendered `RichView`
  preview for external Markdown files (including the built-in Tutorial) with a
  Source/Rendered toggle, code folding, bracket matching, indent guides, optional
  minimap and breadcrumbs, and `hex"#rrggbb"` colour swatches in the gutter.
- **Sticky scroll**: the headers of the blocks around the top of the view stay
  pinned while you scroll; click one to jump to it (**Tools > Options... >
  Editor**).
- **Multi-cursor editing** (`Ctrl+D`, `Shift+Ctrl+L`, `Alt+Click`), automatic
  Highlight Occurrences, **Maximize Editor / Focus Mode** (`Shift+Ctrl+F12`).
- **Code Insight**: instant local completion, signatures and Go to Definition
  (scoped locals, UFCS and inherited fields, camel-hump matching, cross-unit
  exports), with a **word-completion fallback** (`[word]`) from the open files when
  nothing else answers.
- **Language server** (optional `nimlangserver`, falling back to on-demand
  `nimsuggest`): live diagnostic squiggles, **hover tooltips**, async merged
  completion, parameter hints and **Go to Definition** (`Ctrl+Alt+G`). Changed
  ranges are sent incrementally to servers that support it.
- **Refactoring**: **Rename Symbol** (`F2`) with a per-file review before it is
  applied, **Introduce Variable** (`Shift+Ctrl+V`), **Extract Proc**
  (`Shift+Ctrl+M`), **Format Unit** (`Shift+Alt+F`, via `nimpretty` or `nph`).
- **Quick fixes** (`Ctrl+.`) add a missing nimvcl import or correct a component's
  case; **Find Unit** (`Shift+Ctrl+A`) adds the import for the name at the caret.
- **Reload with undo**: an unmodified file changed by another program or a
  branch switch reloads as one undo step, keeping caret, folds and bookmarks.
  Read-only `[RO]` tabs show `nimvcl` and standard-library definitions.
- **Branching undo** (**Edit > Undo Branches...**): text you undid before editing
  again is kept as a branch you can preview and restore. See
  [Undo branches](docs/user-guide.md#undo-branches).

### Navigation and search

- **Quick Open** (`Ctrl+P`), **File Symbols** (`Shift+Ctrl+O`) and **Command
  Palette** (`Shift+Ctrl+P`): fuzzy-jump to a file, `file:line`, `@symbol` across
  units, `#symbol` in the file, or `>command`. Pausing on a result **previews** it,
  including unsaved text. JSON, XML, HTML and CSS open in highlighted read-only tabs
  (editable in a folder workspace).
- **Find in Files** (`Shift+Ctrl+F`) runs in the background with NimRAD's own
  matcher (no external search tool) and can be cancelled from Messages.
  **Replace in Files** is below.
- **Keyboard hints** (`Ctrl+F6`): labels over the visible file positions, links, hashes
  and words; type one to go there without the mouse.
- **Find Usages** (`Shift+F7` / `Alt+F7`), **Navigate Back / Forward**
  (`Alt+Left` / `Alt+Right`), `Ctrl+Click` Go to Definition, **Recent Files**
  (`Ctrl+E`), bookmarks (`Ctrl+0..9`), the Editor Breadcrumbs bar, a Messages
  Filter bar and a clickable status bar (`Ln:Col` opens Go to Line).

### Review changes and Git

- **Replace in Files** (`Shift+Ctrl+H`) opens **Review Changes**: tick or untick
  single matches or files while the diff updates. Apply edits open editors in
  place and one Undo reverses the whole replacement, closed files included.
- **Side-by-side diff**: **Compare with Saved** and **Compare with Git HEAD**
  (File menu or the editor tab menu); `F7` / `Shift+F7` move between changes.
- **Git Changes** (**View > Git Changes**): Staged, Unstaged and Unsaved groups,
  a diff for any entry, and Stage/Unstage Selected, with checks that refuse a
  change that could lose work. Git runs in the background. The editor gutter
  shows added, modified and deleted lines and the status bar the branch.

### Build, run and tests

- **Fast builds**: a form unit imports only the nimvcl modules of the controls it
  uses, in a block the IDE keeps up to date. Your own component classes (or those
  in `classImports` of the `.nimproj`) are imported too.
- **Plain Nim folders**: **File > Open Folder...** (or `nimrad /path/to/repo`)
  opens existing Nim repositories, `.nimble` packages, and console applications
  without creating a `.nimproj` or editing `nim.cfg`. Designer panels hide
  automatically while editing code, main targets resolve from your override,
  `.nimble` `bin`, conventional entry points, or the active `.nim` file, and
  plain Nim builds run without injecting `nimvcl` or SDL flags.
- **Compile** (`Ctrl+F9`) and **Run** (`F9`) run in the background. Errors,
  warnings and hints are listed in Messages, the first error opens and `F8` goes
  to the next. Output is shown live with the exit code; Run skips the compiler
  when nothing changed; **Stop** (`Ctrl+F2`) ends the program and everything it
  started.
- **Build profiles**: Debug, Release and your own, each with flags, program
  arguments and working folder, built into separate `build/<profile>/` folders.
  Pick one in the toolbar or **Run > Build Profile**; **Run > Rerun Last**
  (`Shift+Ctrl+F9`) repeats the last run. See
  [Build profiles](docs/user-guide.md#build-profiles).
- **Test explorer** (**Run > Test Explorer**): lists the test files, `unittest`
  suites and tests, runs a file, everything or only the failures with the active
  profile's flags, and opens the failing assertion. See
  [Tests](docs/user-guide.md#tests).
- **The program file** is part of the project and editable (**Project > View
  Source**); New Form, Add to Project and Remove from Project keep its imports and
  form list up to date between marker comments.

### Terminal and clipboard

- **Integrated terminal** (`Shift+Alt+T`): on Linux and macOS each command runs in
  a full pseudo-terminal (colours, cursor control, REPLs, `less`, Vim, `htop`);
  Windows keeps a plain output view. A per-project command history is kept.
- **Clipboard History**: the last 30 copies from any program, with a preview;
  `Alt+1`..`Alt+9` paste.
- **Privacy options** (**Tools > Options > Privacy**): stop recording terminal
  commands or clipboard texts, set the size limit, and clear the histories. A
  command typed with a leading space is never recorded.
- **Instant file watching**: changes made by another editor, `git checkout` or a
  coding agent are noticed at once; deleted files offer Recreate, Locate or Close.

### AI integration branch

**Tools > Options > Privacy > Enable AI integration** is off by default.
Enabling it adds **View > AI Chat**. You can draft a question without trusting
a folder. To connect, open a trusted project, choose **Discover** or enter an
absolute executable path, and supply any arguments as a JSON array of strings.
**Connect** requests the agent’s model list. Selecting a model refreshes its
reasoning choices. Confirm each launch separately.

Choose **Ask** or **Plan** and press Enter to send, Shift+Enter for a new line,
or Esc to stop from the composer. Each request starts a fresh offline session
with the mode, current prompt and any inspected attachments. The transcript stays in memory.
**Stop** ends the process. Disabling AI removes the panel and cancels work.

**Context** opens the inspector. Enter one reference per line and choose
**Inspect** to preview the text. For example, use `@selection`, `@file src/app.nim`,
`@symbol saveCustomer`, `@references saveCustomer`, `@search TODO`, `@diagnostics`,
`@form customer.nif` or `@schema Button`. Remove a line to exclude it and inspect
again. Closing the inspector keeps the references for subsequent prompts.
Changes to the resolved text block sending until you inspect again.
Use project-relative paths. POSIX file reads respect nested `.aiignore` files
with Git-style patterns. Filtering and redaction can miss secrets.

For a code change choose **Agent** or **Debug** and inspect one or more
`@file path.nim` attachments. Only those existing sources can change.
**Fix with AI…** in the Messages context menu prepares a Debug draft for a
located diagnostic and shows the file and visible diagnostics before sending.
Clear any existing draft and references first.

- **Review** is the default. Select files or individual edits in Review Changes.
  Apply with everything checked to accept all, or Cancel to reject all.
  **Auto once** skips the review for one explicitly approved edit request.
  **Read only** keeps replies as text. Ask and Plan always stay read-only.
- Open files stay unsaved. Closed files change on disk. **Undo task** restores
  the last accepted batch in the current project session without Git. Resolve
  conflicts such as a newer edit first. Earlier steps use normal Undo.
- **Build** and **Tests** each ask before running the IDE’s Save All and
  verification workflow outside the ACP sandbox. These can run arbitrary
  project code. Undo cannot reverse saves or external effects. Use Program
  Reset to stop a running command. Results appear in Messages.
- Inspect updated context before **Retry**. Each retry needs approval and
  starts a fresh offline request. The limit is two retries per prompt.
  No command output is automatically sent to an agent.

For a form change select the controls, right-click the designer and choose a
command under **AI Design**. This opens **Design** mode with the form and its unit attached.
Edit the prompt, keep **Review** selected and send.

- NimRAD checks the reply against the registered components, properties, events
  and handler signatures, then opens the current and proposed forms side by
  side. Switch size and theme, and read the summary and code diff.
- **Accept** applies the form and its generated handlers together, unsaved.
  One Undo or **Undo task** restores both. **Refine** returns the proposal to
  the prompt for another round. **Reject** or closing changes nothing.
- Proposals can add controls and change properties. They cannot remove, rename
  or move existing controls between parents, or replace existing handlers.
  Inherited forms, linked frames, data modules and your own component classes
  are read-only here. The form and unit can be up to 16 KiB each.
- Accepting rebuilds the form, so earlier designer undo steps are lost. Editing
  in the designer between two accepted designs ends the first one's group Undo.
- **Review form locally** needs no agent. It lists layout, accessibility,
  resizing, naming and handler findings in Messages. Double-click one to select
  the control, or choose **Fix with AI…** to draft a proposal.

To use a model without an agent, set **Provider** to OpenAI-compatible,
Anthropic or Gemini. The first suggested endpoint is a local Ollama server.
LM Studio, OpenAI and OpenRouter are also listed, or enter your own base URL.
Remote endpoints need `https`. Requests are sent by the system's `curl`.

- **Keys** come from `OPENAI_API_KEY`, `OPENROUTER_API_KEY`, `ANTHROPIC_API_KEY`
  or `GEMINI_API_KEY`, each for its own service only, or from the system
  credential store through **Key…** (`secret-tool` on Linux). A stored key is
  used only for the server it was entered for. Changing one needs a trusted
  project open. NimRAD never saves keys itself.
- **Every request asks first.** The dialog shows whether the destination is
  local or remote, the billing source and any change to it, the highest
  estimated cost, the model and the tools. A failed request is never retried
  or sent to another provider.
- **Budget $** limits estimated spending on remote requests in this IDE session
  and starts at 0, which refuses them. Prices are per million tokens. They are
  filled in if the provider lists them, otherwise enter them yourself. Without
  prices the dialog says **COST UNKNOWN** and the budget cannot limit the
  request. Check the provider's own billing page for actual charges.
- The usage line separates tokens the provider reported from estimates and from
  requests counted at their maximum because no usage arrived.
- **Read tools** lets the model read more of the project in Ask and Plan, under
  the same exclusions as **Context**. Each read appears in the chat. One approval
  covers up to 24 reads.
- A local server can forward requests elsewhere. Ollama cloud models are treated
  as remote, but NimRAD cannot detect every such setup.

On Linux, **MCP** opens a one-use local connection for a separate read-only
client. Configure your client to run the displayed command within one minute
(the optional `socat` relay forwards stdio). Verify the process and project
before approving. When using a relay, the PID belongs to the relay and the
client name is self-reported. Approval covers all permitted project reads,
including unsaved text, independently of the chat attachment list. The client
can copy or forward results. **End MCP**, disconnecting, switching projects,
changing trust or disabling AI ends access. Reconnecting requires fresh approval.

This development build supports [restricted offline ACP on Linux x86-64](docs/dev/roadmap-ai.md#a2-native-chat-and-acp)
and [direct providers](docs/dev/roadmap-ai.md#a6-direct-and-local-providers), which have not yet been tried with a live service.
Discovery checks names on PATH only. A listed agent may require unavailable
libraries, sign-in or network access. Never enter keys in arguments or prompts.
Build with `nim c -d:nimradNoAi src/nimrad.nim` to omit AI entirely.

### Safety nets

- **Folder trust**: opening somebody else's folder runs nothing in it until you say that
  you trust it, and all NimRAD windows follow the last answer. See [Folder trust](docs/user-guide.md#folder-trust).
- **Recovery of unsaved work**: unsaved units are copied outside the project; after
  a crash, **Recover Unsaved Changes** offers Restore, Save as Copy or Discard.
- **Local history** (**File > Local History...**): every save keeps a version to
  open, compare, restore or save as a copy. See
  [Recovery and local history](docs/user-guide.md#recovery-and-local-history).
- **Project Health Check** (**Tools > Project Health Check...**): reports the Nim
  compiler, nimvcl, SDL3 libraries, formatter, language server and IDE version,
  links to the matching settings, and exports a Markdown report that holds only
  version numbers and file names.

### Workbench

- **Docking panels** with a saved layout, project manager, recent projects, light
  and dark themes. One action list drives the menu, the toolbars and the
  shortcuts; **Help > Keyboard Shortcuts...** lists them and lets you
  [edit or reset command bindings](docs/user-guide.md#keyboard-shortcuts).

## Install

Requirements: Nim 2.4 or newer and the SDL3 libraries that
[nimvcl](https://github.com/Vyrnexis/nimvcl) draws with (SDL3, SDL3_ttf,
SDL3_image). `nim` must be on the `PATH` when you build projects from the IDE.

- **Linux**: `pacman -S sdl3 sdl3_ttf sdl3_image` on Arch; see nimvcl's
  [Getting started](https://github.com/Vyrnexis/nimvcl/blob/main/docs/getting-started.md)
  for other distributions.
- **Windows** (experimental): the official SDL3, SDL3_ttf and SDL3_image release
  zips from [libsdl-org](https://github.com/libsdl-org), with the DLLs next to
  `nimrad.exe` or on `PATH` (not the MSYS2 build).
- **macOS** (experimental): `brew install sdl3 sdl3_ttf sdl3_image`; SDL is
  linked at build time.

Details are under [Platform support](#platform-support).

With nimble (this also installs nimvcl):

```sh
nimble refresh
nimble install nimrad
nimrad
```

To upgrade an existing nimble install (pulls the matching nimvcl too):

```sh
nimble refresh && nimble install -y nimrad
# or latest development head:
nimble refresh && nimble install -y "nimrad@#head"
```

Old versions stay installed side by side; `nimble uninstall nimrad@<version>`
removes one. Use nimble 0.28 or newer for uninstalling (`nimble install nimble`):
nimble 0.26 fails with "Nim binary needed but not yet resolved" on any package
whose `.nimble` file defines tasks.

From source:

```sh
git clone https://github.com/Vyrnexis/NimRAD
cd NimRAD
nimble build -d:release        # the program is ./nimrad
./nimrad                       # opens the last project
./nimrad --project app.nimproj
./nimrad path/to/folder        # any Nim folder; a .nim file works too
./nimrad src/app.nim:12:5      # in the window that has it open, at that line
./nimrad --nimvcl-path       # print the nimvcl source folder projects are built with
```

The first start creates `~/nimvcl-projects/Project1`.

### Upgrading from nimvcl-ide

The package, the program and the main module are `nimrad` now. The first time
NimRAD starts it moves the settings folder `nimvcl-ide` to `nimrad` in your user
config folder (only when `nimrad` does not exist yet). Projects made before the
rename keep their `# nimvcl-ide: ...` marker comments; NimRAD still recognises
them and edits those blocks in place, while new blocks use `# nimrad: ...`.

### Where the IDE finds nimvcl

Projects you build in the IDE need nimvcl's source folder on the compiler's
path. The IDE looks for it, in this order:

1. `$NIMVCL_SRC`, if set (an override: the `src` folder of a nimvcl checkout);
2. the folder nimvcl was compiled from when the IDE itself was built;
3. `nimble path nimvcl`.

If none works, Compile says so in Messages. Setting `nimvclPath` in the
`.nimproj` overrides all of this for one project.

When developing, a nimvcl checkout next to this one (`../nimvcl`) is used
instead of the nimble package (see `config.nims`).

## Keyboard shortcuts

| Keys | Command | Keys | Command |
|---|---|---|---|
| `Ctrl+F11` | Open project or file | `Ctrl+F9` | Compile |
| `Ctrl+S` | Save | `F9` | Run |
| `Shift+Ctrl+S` | Save All | `Ctrl+F2` | Program Reset |
| `Ctrl+W` | Close unit | `F12` | Toggle Form / Unit (from the text view: the unit) |
| `Ctrl+Z` / `Shift+Ctrl+Z` | Undo / Redo | `F11` | Object Inspector |
| `Ctrl+X` `Ctrl+C` `Ctrl+V` | Cut, Copy, Paste | `Ctrl+Alt+P` | Project Manager |
| `Ctrl+A` | Select All | `Shift+Alt+F11` | Object TreeView |
| `Ctrl+Alt+C` | Search the palette | `Ctrl+.` | Quick Fix |
| `Ctrl+F` / `Ctrl+H` | Find / Replace | `Alt+0` | Messages |
| `F3` | Find Next | `Shift+F11` | Add to Project |
| `Ctrl+P` | Quick Open (`file:line`, `@sym`, `>cmd`) | `Shift+Ctrl+P` | Command Palette |
| `Alt+G` | Go to Line | `Shift+Ctrl+F11` | Project Options |
| `Ctrl+F12` | View Units | `F8` / `Ctrl+Alt+Down` | Next compiler message |
| `Shift+F12` | View Forms | `Alt+F4` | Exit |
| `Shift+Ctrl+A` | Find Unit | `Ctrl+Alt+G` | Go to Definition (LSP) |
| `Shift+Ctrl+F` / `Shift+Ctrl+H` | Find / Replace in Files | `Alt+F12` | Toggle Form / Text |
| `F7` / `Shift+F7` | Next / previous change (diff views) | `Shift+Ctrl+F9` | Rerun Last |

## Platform support

- **Linux**: built and tested; this is what CI gates on.
- **Windows** and **macOS**: experimental. CI has jobs for both (allowed to
  fail) that build the IDE and run the headless test suite against the nimvcl
  release this IDE pins (`nimrad.nimble`). Known so far:
  - Building and running projects looks `nim` up in `PATH` (`nim.exe` on
    Windows, found with `findExe`) and starts it without a shell. Stop ends the
    whole process tree: a process group on Linux and macOS, a job object on
    Windows. Project files always store
    paths with `/`, and backslashes are converted when a project is loaded.
  - The compiler reports real paths (macOS: `/private/var/...` for a project
    under `/var/...`); messages are matched to units by real path.
  - nimvcl finds system fonts by scanning the font folders on those systems
    (fontconfig-free); the bundled fonts always work.
  - Verified on Windows 11: native file dialogs, HiDPI scaling (100–150%), and
    building/running projects. Not yet verified: Windows clipboard/docking popups
    and all GUI checks on macOS.
  - Headless runs: SDL's `offscreen` driver cannot create windows on macOS, use
    `SDL_VIDEO_DRIVER=dummy` there (what CI does).
  - Install SDL3, SDL3_ttf and SDL3_image:
    - Windows: the release zips from [libsdl-org](https://github.com/libsdl-org)
      (DLLs next to `nimrad.exe` or on `PATH`). Do not use the MSYS2
      `mingw-w64-x86_64-sdl3` build: its `SDL_IOFromFile` fails for every path,
      so pictures and fonts cannot be loaded.
    - macOS: `brew install sdl3 sdl3_ttf sdl3_image`. dyld does not find
      Homebrew's dylibs by bare name, so SDL is linked at build time instead:
      the IDE (for itself and for the projects it builds) passes
      `--dynlibOverride:SDL3 --dynlibOverride:SDL3_ttf --dynlibOverride:SDL3_image
      --passL:"-L/opt/homebrew/lib -L/usr/local/lib -lSDL3 -lSDL3_ttf -lSDL3_image"`
      (defined once in `src/ide/sdllink.nim`; new projects get the same in
      their `nim.cfg`). Add it to your own project's config when building
      without the IDE.
  - `scripts/test.sh` needs bash (Git Bash on Windows).

## Screenshots and tests

```sh
export SDL_VIDEO_DRIVER=offscreen SDL_RENDER_DRIVER=software
nim c -r scripts/docshots.nim docs/images   # remake the pictures of the documentation
scripts/test.sh                          # the test suite (add -d:release for a release run)
```

## Documentation

- [Tutorial: your first application](docs/tutorial.md)
- [User guide](docs/user-guide.md)
- [Examples](examples/README.md): small projects to open in NimRAD
- [Module layout](docs/dev/modules.md) and [roadmap](docs/dev/roadmap.md) (developer notes)

## License

MIT, see [LICENSE](LICENSE).

### Third-party notices

Parts of the terminal and the word completion fallback are ported from [Araq/focim](https://github.com/Araq/focim) (MIT), and file watching uses [septag/dmon](https://github.com/septag/dmon) (BSD-2-Clause). See [NOTICE](NOTICE).
