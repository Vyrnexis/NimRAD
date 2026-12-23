# Build Quick Notes in NimRAD

In this tutorial you build **Quick Notes** — a resizable, two-pane desktop
notes app with a top toolbar, a split list and editor, a live Dark Mode switch,
and a status bar. Along the way you will use the core NimRAD workflow:
Delphi-style `align` layouts, the dockable **Tool Palette** with camel-hump
search, the **Object TreeView** and **Object Inspector**, double-click event
handlers, **Code Insight**, syntax color schemes, and background builds.

You need NimRAD installed (see the [README](../README.md); on Windows and macOS
see its platform notes). Start it with `nimrad`.

> **Reading inside NimRAD.** When viewing this tutorial in NimRAD's built-in
> Markdown preview, use **View Source** / **View Rendered** in the top bar to
> switch between rendered text and Markdown source. Relative links such as the
> [User Guide](user-guide.md) open as read-only tabs. Inline screenshots are not
> rendered inside the built-in preview, and `http://` / `https://` links report
> their URL in the status line instead of opening a browser.

---

## Part 1: Build the core app

### 1. Create a new project

Choose **File > New Application**. NimRAD creates a project in
`~/nimvcl-projects/ProjectN` with one empty form (`Form1`) and opens it in the
form designer.

Click the empty form surface and set these properties in the **Object
Inspector** on the left (values you change appear in **bold**):

| Property | Value |
|---|---|
| `caption` | `Quick Notes` |
| `width` | `640` |
| `height` | `440` |

### 2. Design a resizable layout (zero layout code)

Instead of manually recalculating control positions when the window resizes,
`nimvcl` uses Delphi's `align` property (`alTop`, `alBottom`, `alLeft`,
`alClient`) together with a `Splitter`.

The **Tool Palette** is docked on the right, below the Project Manager. You can
click a component there or press **`Ctrl+Alt+C`** to filter by name or
camel-hump initials (for example `TS` for `ToggleSwitch`, `SB` for `StatusBar`,
`LB` for `ListBox`).

Place the layout containers first:

1. Drop a **`Panel`** on `Form1`. In the Object Inspector set `align = alTop`,
   `height = 44`, and clear `caption` to empty.
2. Drop a **`StatusBar`** on `Form1` (it defaults to `alBottom`). Set
   `simpleText = 0 notes`.
3. Drop a **`ListBox`** on `Form1` (below the panel). Set `align = alLeft` and
   `width = 180`.
4. Drop a **`Splitter`** on `Form1` (to the right of the list box). Set
   `align = alLeft`.
5. Drop a **`Memo`** on the remaining area of `Form1`. Set `align = alClient`.

Now drop the toolbar controls **inside `Panel1`** (click directly on `Panel1`
when placing them, or select `Panel1` in the **Object TreeView** above the
inspector first):

| Component | Parent | Key properties |
|---|---|---|
| `Edit1` | `Panel1` | `left = 8`, `top = 8`, `width = 240`, `text = ""` |
| `Button1` | `Panel1` | `left = 256`, `top = 8`, `width = 96`, `height = 28`, `caption = &Add Note` |
| `Button2` | `Panel1` | `left = 360`, `top = 8`, `width = 80`, `height = 28`, `caption = &Delete` |
| `ToggleSwitch1` | `Panel1` | `left = 540`, `top = 10`, `caption = Dark` |

> **Tip:** Right-click any component (or a multi-selection) on the form for the
> designer context menu — **Align...**, **Size...**, **Tab Order...**, **Bring
> to Front**, **Send to Back**, and **Toggle Form/Unit (`F12`)**.

Check the **Object TreeView** on the top left: `Edit1`, `Button1`, `Button2`,
and `ToggleSwitch1` should appear nested under `Panel1`, while `ListBox1`,
`Splitter1`, `Memo1`, and `StatusBar1` sit directly under `Form1`.

![Quick Notes in the Form Designer with Object TreeView and Object Inspector](images/tutorial-1-properties.png)

### 3. Wire up events and write the code

Double-clicking a component in the form designer creates its default event
handler in `unit1.nim`, connects it in `unit1.nif`, and switches you to the
code editor (`F12` toggles between form and code at any time).

Double-click each of these five components in turn (press `F12` to return to
the form between them):

- **`Button1`** → `Button1Click`
- **`Button2`** → `Button2Click`
- **`ListBox1`** → `ListBox1Change`
- **`Memo1`** → `Memo1Change`
- **`ToggleSwitch1`** → `ToggleSwitch1Change`

Now add `import std/strutils` right above `import nimvcl/prelude`, add a small
`noteBodies` sequence + `updateStatus` helper, and fill in the five handlers:

```nim
import std/strutils
```

```nim
loadForm Form1, "unit1.nif"

var noteBodies: seq[string]

proc updateStatus(self: Form1) =
  let n = noteBodies.len
  self.StatusBar1.simpleText = $n & (if n == 1: " note" else: " notes")

proc Button1Click(self: Form1, sender: Control) =
  let title = self.Edit1.text.strip()
  if title.len == 0: return
  self.ListBox1.add(title)
  noteBodies.add ""
  self.ListBox1.itemIndex = noteBodies.high
  self.Memo1.text = ""
  self.Edit1.text = ""
  self.updateStatus()

proc Button2Click(self: Form1, sender: Control) =
  let i = self.ListBox1.itemIndex
  if i < 0 or i >= noteBodies.len: return
  self.ListBox1.delete(i)
  noteBodies.delete(i)
  self.Memo1.text = if self.ListBox1.itemIndex >= 0: noteBodies[self.ListBox1.itemIndex] else: ""
  self.updateStatus()

proc ListBox1Change(self: Form1, sender: Control) =
  let i = self.ListBox1.itemIndex
  self.Memo1.text = if i >= 0 and i < noteBodies.len: noteBodies[i] else: ""

proc Memo1Change(self: Form1, sender: Control) =
  let i = self.ListBox1.itemIndex
  if i >= 0 and i < noteBodies.len:
    noteBodies[i] = self.Memo1.text

proc ToggleSwitch1Change(self: Form1, sender: Control) =
  Application.theme = if self.ToggleSwitch1.checked: themeDark() else: themeLight()
```

A few things to notice while typing:

- **Instant Code Insight:** typing `self.` lists every component on `Form1`;
  typing `self.ListBox1.` lists its properties and events; typing `noteBodies.`
  or `self.update` completes scoped locals, fields, and UFCS procedures
  immediately without waiting for an external server.
- **Managed imports:** when you save, NimRAD automatically updates the
  `# nimrad: imports begin ... end` block with only the `nimvcl` controls your
  form uses (`panel`, `edit`, `button`, `toggleswitch`, `statusbar`, `listbox`,
  `splitter`, `memo`). Your own `import std/strutils` above the markers is
  never touched.
- **Syntax themes & formatting:** open **Tools > Options... → Syntax Colors**
  to pick from 14 built-in themes (such as *Catppuccin Mocha*, *One Dark*,
  *Dracula*, or *Nord*), and press **`Shift+Alt+F`** (**Edit > Format Unit**)
  to format your code with `nimpretty` or `nph`.

![Quick Notes code in the editor with the Catppuccin Mocha syntax color scheme](images/tutorial-2-code.png)

### 4. Build and run (`F9`)

Press **`F9`**. NimRAD saves all files, compiles the project in the background
(showing progress in the status bar and **Messages**), and launches Quick
Notes.

![A successful build in Messages](images/tutorial-3-built.png)

Try it out:

1. Type a title in the edit box and click **Add Note** (or press `Alt+A`).
2. Type note content in the right-hand memo, add a second note, and switch
   between them in the list.
3. Drag the splitter between the list and the memo, resize the window, and flip
   the **Dark** toggle switch to switch themes live.

![Quick Notes running in its own window](images/tutorial-4-running.png)

Close the window (or press **`Ctrl+F2`** in NimRAD) to stop the program. Press
**`F9`** again without editing anything: Messages reports `Up to date` and the
app launches immediately. **`Ctrl+F9`** (Compile) always runs the compiler.

If the compiler ever reports `undeclared identifier` for a `nimvcl` symbol,
select the message and press **`Ctrl+.`** (**Quick Fix**) to insert the
missing import and rebuild automatically.

---

## Part 2: Taking it further

Once Quick Notes is running, here are four quick upgrades that show off the
rest of NimRAD:

### 1. Add a `MainMenu` for Save and Open

Drop a **`MainMenu`** from the Tool Palette onto `Form1` — non-visual
components appear as small tiles on the form surface and automatically attach
to `Form1.menu`. Select `MainMenu1`, click **`...`** on its `items` property
in the Object Inspector to open the **Collection Editor**, and add a `&File`
menu with `&Open...` (`Ctrl+O`), `&Save...` (`Ctrl+S`), and `E&xit`. Then call
`openFileDialog` / `saveFileDialog` (already exported by `nimvcl/prelude`) in
their `onClick` handlers to save and load notes as text or JSON.

### 2. Add a second form (About dialog)

Choose **File > New Form**. NimRAD creates `unit2.nim` / `unit2.nif` (`Form2`),
adds `import unit2` and `let form2 {.used.} = newForm2()` to the main program file
automatically, and opens the new form in the designer. Add a `Label` and an
`OK` button (`modalResult = mrOk`), then import `unit2` from `unit1.nim` and
open it with `discard newForm2().showModal()`.

### 3. Navigate fast as your project grows

- **`Ctrl+P` (Quick Open):** jump to any project file, jump to a line with
  `unit1.nim:25`, or jump to any top-level symbol across units with
  `@updateStatus`.
- **`Shift+Ctrl+P` (Command Palette):** fuzzy-search and run any IDE command
  (or type `>` inside `Ctrl+P`).
- **`Ctrl+Alt+G` (Go to Definition):** jump directly to where a variable, proc,
  or `nimvcl` symbol is declared (external library files open in read-only
  `[RO]` tabs).

> **Form files.** NimRAD saves forms as `.nif` files ([NIF](https://github.com/nim-lang/nifspec/blob/master/doc/nif-spec.md),
> the s-expression format of the Nimony compiler).
> A project from an older version that still has Delphi-style `.nfm` forms
> offers to convert them to NIF when you open it (**Project > Convert Forms to
> NIF...** does the same later). To see or edit the text of a form, press `Alt+F12` in the designer
> (**View > Toggle Form/Text**); press it again to go back to the form.

### 4. Visual Form Inheritance

Use **File > New Inherited Form...** to create a descendant form that inherits
layout and controls from an ancestor form, stores only differences in its
`.nif`, and updates live whenever the ancestor is saved.

For the full reference on project options, docking, bookmarks, Find in Files,
and LSP / `nimsuggest` integration, see the [User Guide](user-guide.md).
