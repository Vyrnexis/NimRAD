# NimRAD user guide

NimRAD is a Delphi 7-style environment for writing windowed applications
with [nimvcl](https://github.com/Vyrnexis/nimvcl): you draw a form, double
click a button to write its handler, press F9, and the program runs.

![The form designer](images/ide-designer.png)

## Contents

- [Starting](#starting)
- [The window](#the-window)
- [Your first program](#your-first-program)
- [Working with forms](#working-with-forms)
- [Search and editing](#search-and-editing)
- [Building and running](#building-and-running)
- [Projects](#projects)
- [Comparing with the saved file or Git](#comparing-with-the-saved-file-or-git)
- [Git Changes](#git-changes)
- [Recovery and local history](#recovery-and-local-history)
- [Terminal](#terminal)
- [Privacy](#privacy)
- [Themes](#themes)
- [Platform notes](#platform-notes)
- [Keyboard shortcuts](#keyboard-shortcuts)
- [Files the IDE keeps](#files-the-ide-keeps)
- [Screenshots and tests](#screenshots-and-tests)
- [Known limits](#known-limits)

## Starting

```sh
nimble refresh && nimble install nimrad    # or: nimble build -d:release in a clone
nimrad
```

To upgrade an existing Nimble install:

```sh
nimble refresh && nimble install -y nimrad
```

See the [README](../README.md) for the requirements (Nim 2.4+, SDL3, SDL3_ttf,
SDL3_image). `nim` must be on your `PATH` for building projects (`nimPath` in
`settings.json` selects another compiler). The IDE finds nimvcl's source
folder by itself, in this order: `$NIMVCL_SRC`, the folder nimvcl was compiled
from when the IDE was built, then `nimble path nimvcl`. When none of them
works, Compile says so in Messages.

A short walk-through is in the [tutorial](tutorial.md).

`nimrad --project path/to/app.nimproj` opens that project instead of
the last one (when it cannot be opened, the IDE says so and carries on as
usual). A path alone works too: `nimrad app.nimproj`, a folder (`nimrad .`) or a
source file (`nimrad src/app.nim`). A line and column after a file put the caret
there: `nimrad src/app.nim:12:5`, or `nimrad "src/app.nim(12, 5)"` as Nim prints
it.

When a running NimRAD window already has that project or folder open, or one that
holds the file, the command uses that window: it opens the file, comes to the
front and the command ends. Nothing that is open gets replaced; otherwise a new
window starts, as it does with `--new-window`. While a dialog is open in a window,
that window takes no files. `nimrad --version` prints the version. A path that
does not exist or an unknown option is reported and nothing starts.

On start it reopens the project or folder you had open last. The very first time (or
when that project is gone) it creates `Project1` in
`~/nimvcl-projects/Project1`, or reopens it when it is already there. The
title bar always reads `NimRAD - <project name>`.

When NimRAD creates your first project, a bar shows its location.
Use **Open...** to choose another project, **Tutorial** to read the local
guide when available, or **Focus Mode** to make room for the whole form.
**Dismiss** hides the bar. On small screens NimRAD temporarily hides an
empty Messages panel. A build brings it back, or press `Alt+0` yourself.

## The window

| Part | Where | What it does |
|---|---|---|
| Menu and toolbar | top | Full-width single-row toolbar (File, Edit, Search/Check/Format, Compile/Run/Stop, `Design \| Split \| Code` switch, Theme, Options); menus, toolbar buttons and shortcuts share one set of actions |
| Tool Palette | right, lower | Dockable vertical category tree (`Standard`, `Additional`, `Containers`, `Dialogs`, `Views`, `Docking`, `System`) below Project Manager, with a live filter edit at the top (**View > Tool Palette**, movable to any dock side) |
| Object TreeView | left, upper | The components of the current form as a tree. Click a node to select that component |
| Object Inspector | left, lower | Properties and events of the selection. Double click an empty event row to create its handler. Drag the line between names and values, or double click it to fit the longest name; the width is remembered |
| Editor | centre | One tab per open unit. A tab shows `*` after the name while the unit has unsaved changes. Every tab has a close button (the cross); a middle click on a tab closes it too. Both ask before they drop unsaved changes |
| Project Manager | right, upper | The project and its units (form units have a window icon). Hover or focus the project root to see the main filename. Clipped names in both trees also have keyboard and pointer hints. Double click opens a unit; double click on the project node opens the program file; right click offers **Reveal in File Manager** and **Move Unit to Trash...** |
| Messages | bottom | `Messages` lists compiler errors, warnings and hints; `Output` keeps the raw compiler text and, live, what the running program writes |
| To-Do List | bottom, a tab of Messages, closed at first | **View > To-Do List**: the `# TODO`, `# FIXME`, `# NOTE`, `# HACK` and `# XXX` comments of the program file and the units, with priority, text, unit and line. A priority goes after the marker (`# TODO 1: soon`; 1 is the highest), an owner in brackets (`# FIXME(me): ...`); Delphi's `#[ TODO -oMe -cUI : text ]#` works too. Only real comments count, not text in strings. Units with unsaved changes are read from the editor. Double click (or Enter) opens the place; the list is refreshed by **Refresh**, when the window is shown and after a save |
| Clipboard History | bottom, a tab of Messages, closed at first | **View > Clipboard History**: the last 30 texts that entered the clipboard, newest first, from any program, with a preview of the selected one on the right (see below) |
| Code Explorer | left, a tab of Object TreeView, closed at first | **View > Code Explorer**: what the current unit declares at its top level, in the groups Types, Procs (proc, func, method, iterator, template, macro, converter), Constants, Variables and Imports, in source order; `*` marks exported names. Double click or Enter jumps to the declaration. It follows the active tab and updates a moment after you stop typing |
| Status bar | bottom | State (`Ready`, `Compiling...`, `Running`), lines and time of the last build, caret position, `Modified` |

Panels dock like in Delphi 10 or Visual Studio: drag a tab to another side,
drop it on a guide, or drag it out of the window to float it. The layout is
saved when you quit and restored on the next start. **View** shows a panel you
closed; **View > Reset Layout** brings back the default arrangement.

### Searching the Tool Palette

Type in the filter edit at the top of the **Tool Palette** (or press
`Ctrl+Alt+C`, **View > Find Component**, which also reveals the panel if it is
hidden). The tree narrows to matching components under their categories,
matching prefixes, substrings, camel-hump initials (`SG` finds `StringGrid`,
`cb` finds `CheckBox` and `ComboBox`), and keyword aliases in any case (`grid`
finds `GridPanel`, `StringGrid`, `DrawGrid` and `ColorSwatchGrid`). Clicking a component picks it; clicking it
again (or `Esc` in the tree) returns to the pointer.
If the palette shows **No matches**, click **Clear filter** to start a new
search or press `Esc` in the filter to return to the editor.

| Key (in the edit) | Effect |
|---|---|
| `Down` / `Up` | Move the highlight through the matching components |
| `Enter` | Drop the highlighted component onto the current form, at a default spot, without the mouse. If a container (Panel, GroupBox, ...) is selected it goes into it, else into the form. Non-visual components (Timer, ...) become tiles |
| `Esc` | Clear the filter and leave the edit |

Clearing the text (or `Esc`) restores the full category tree.

- **Standard** includes `LinkLabel` (text with links), `MaskEdit` (input after a
  mask, such as a phone number), `SearchEdit`, `CheckListBox`, `RadioGroup` and `CheckGroup` for
  multi-check lists and grouped choices (`CheckListBox` and `CheckGroup`
  persist checked rows via `checkedIndexLines`).
- **Additional** includes `ColorPicker` and `ColorSwatchGrid` for colours
  directly on a form, `TabControl` for tabs, `FileNameEdit`, `DirectoryEdit`
  and `FloatSpinEdit` for browse/decimal input, `CalendarView` and `DateEdit`
  for dates (the button of `DateEdit` opens a calendar), `TimeEdit`,
  `ShortcutEdit` for a key combination, `RangeSlider` for a from-to range,
  `ValueListEditor` for names with values, `BusyIndicator` and `Toast` for
  feedback, and `Shape` and
  `SimpleChart` for geometry and bar, line and pie charts (`SimpleChart` persists
  `labels` and `valueLines`). Search for “colour” or “color”.
- **Dialogs** adds non-visual tiles, among them `TaskDialog` (a message with your own buttons) and `PrintDialog`. Call `execute` or `executeModal` on `ColorDialog`, `FontDialog`, `OpenDialog`, `SaveDialog` or `SelectFolderDialog` from a handler. For example, `if self.ColorDialog1.executeModal(): self.Panel1.color = self.ColorDialog1.color`.
- **Containers** includes `FlowPanel`, `GridPanel`, `Frame`,
  `CollapsiblePanel` and `Accordion`. For **Docking**, place a `DockSite`, then place each `DockPanel` directly inside it. Put the content controls inside each panel. Panels become tabs in Preview and at runtime. Use `saveLayout` and `loadLayout` for a custom runtime layout.
- **Views** includes `ShellTreeView` and `ShellListView` for folders and files, `DiffView`, `FindBar`, `RichView` and `ObjectInspector`. Link `FindBar.editor` to a `CodeEdit`, or `FindBar.textView` to a `RichView` or `DiffView`, and `ObjectInspector.target` to a component in the Object Inspector (supply `DiffView` texts in code; `RichView.markdown` takes text).
- **System** includes `DataSource` (records for lists and edits), `Validator` (checks a field), `FormStorage` (remembers the window and values), `Notifier` (desktop notifications) and `TrayIcon`. Link the `popupMenu` of a `TrayIcon`, its `images` + `imageIndex` or `picture` in the Object Inspector and call `show` in code. Use menu commands for portable actions. Direct icon clicks require the Linux StatusNotifierItem backend.

![Searching the palette for "grid"](images/ide-palette-search.png)

## Your first program

(The [tutorial](tutorial.md) goes through this step by step, with pictures.)

1. **File > New Application.** A new project appears with an empty `Form1`
   (the project folder is `~/nimvcl-projects/ProjectN`).
2. Click **Button** on the palette (the button stays pressed), then click on the
   form. Do the same for **Label**. The palette returns to the pointer after
   each drop; press the arrow, `Esc`, or click the same class again to cancel.
3. Click the Button. The Object Inspector shows its properties. Change
   `caption` there.
4. **Double click the Button.** The IDE adds
   `proc Button1Click(self: Form1, sender: Control)` to `unit1.nim`, names it in
   the form and switches to the code.
5. Replace `discard` with the code you want:

   ```nim
   proc Button1Click(self: Form1, sender: Control) =
     self.Label1.caption = "Hi"
   ```

   Components are fields of the form: write `self.<ComponentName>` with the exact,
   capitalised name from the Object Inspector (`self.Label1`).
6. Press **F9**. The IDE saves everything, compiles, and starts the program.

![Code of the handler and a successful build](images/ide-code-build.png)

`F12` switches between the form and its code (like Delphi); `Alt+F12` shows
the text of the form file (see "Form files").

## Working with forms

* Select components by clicking, with a rubber band, or in the Object
  TreeView. Move and size them with the mouse (grid and guide lines snap), or
  with the arrow keys (`Shift` resizes, `Ctrl` moves by the grid).
* Double click a component to create the handler of its default event and jump to it:
  `onChange` for Edit, Memo, ComboBox, TrackBar, ScrollBar, SpinEdit, CheckBox, ListBox and
  RadioButton (and the other fields), `onTimer` for Timer, `onIndexChange` for DataSource,
  `onLinkClick` for LinkLabel, `onCreate` for the form, `onClick` for most others.
* Saving a form unit removes unchanged event stubs created since the last save
  and clears their bindings. NimRAD keeps handwritten, edited and exported procedures,
  handlers used elsewhere, and handlers of inherited components. If you're editing
  form text, Save applies those changes before checking the bindings.
* **Edit** and the toolbar work on whatever you are editing: in the form
  designer they undo, copy, cut, paste and delete components; in the code they
  work on the text.
* **Component** has Bring to Front, Send to Back, alignment and centering for
  the selection.
* **Right-click context menu** on any component or on the form surface gives
  direct access to **Cut**, **Copy**, **Paste**, **Delete**, **Bring to Front**,
  **Send to Back**, **Align...**, **Size...**, **Tab Order...**, **Show Tab Order**,
  **Lock Controls**, **Anchor Editor...**, **Designer Preview and Accessibility...**, **Revert to
  Inherited** (on inherited components), **Toggle Form/Unit
  (`F12`)** and **Toggle Form/Text (`Alt+F12`)**.
* **Edit > Align...** aligns the selected controls to the first one selected (left sides,
  centers, right sides, tops, bottoms), spaces three or more equally, or centers them in
  their parent. **Edit > Size...** shrinks them to the smallest, grows them to the largest,
  or gives an exact width and height. **Edit > Tab Order...** lists the controls Tab visits
  among the siblings of the selected control (the form's own controls when the form is
  selected) with Move Up and Move Down; the order is saved as `tabOrder`. These changes of
  geometry and tab order undo with Edit > Undo.
* **Edit > Show Tab Order** numbers the controls on the form itself. Click them in the
  order Tab should visit them: in each container the first one clicked becomes 0, the
  next 1, and the rest keep their order after them; each click can be undone. `Esc`,
  choosing the command again or leaving the designer ends it.
* **Edit > Lock Controls** keeps controls where they are: the mouse and the arrow keys
  still select but do not move or resize, and the align, size and anchor commands are
  disabled. Creating, deleting, pasting and the Object Inspector work as before. It is
  one switch for all forms and is remembered.
* With the designer active, choose **Component > Designer Preview and Accessibility...**,
  right-click the form, or type `>designer preview` in Quick Open. The preview
  uses a read-only copy including unsaved changes. It leaves the form file,
  undo history and IDE zoom alone.
  * Switch **Background** between **Light** and **Dark** to preview the form
    independently of the IDE. Explicit colors stay in place. For custom
    text colors, a warning estimates contrast against the control background
    below 4.5:1. Check the rendered result, especially for custom drawing.
  * Choose **100%**, **125%**, **150%** or **200%** to scale the whole form
    and check pixel rounding. Select **Text only** to enlarge fonts inside
    fixed-size controls and spot clipping. Auto-sized controls still adjust.
    Under **Captions**, try **+30%** or **+50%** to mix accented letters
    and full-width CJK characters into longer captions. Check wrapping,
    automatic sizing and nearby controls. A tab strip warning means the
    captions need scrolling to fit. For custom clickable controls without
    a known text area, the check uses the full client rectangle and may
    miss clipping caused by internal padding or icons.
  * The list flags clipped captions, overlapping siblings, controls outside
    their parent, blank buttons, and duplicate `&` shortcuts across the form.
    The list names the first visible, enabled control to claim the shortcut
    in depth-first order. Inactive pages contribute their selectable tab
    headers, but their contents only claim shortcuts while active.
    Write `&&` for a literal ampersand. Give a label with a shortcut a usable
    `focusControl`.
  * Review hidden or disabled controls and parents, missing Tab stops,
    and ties between nonzero tab orders. Negative values are valid. Child
    order breaks ties, including the default zero values.
  * Select a row to highlight a visible control. Press **Enter**, double-click
    the row or choose **Go to Component** to select it in the designer and
    Object TreeView. A jump opens the containing tab while the selection
    stays on that page. The saved startup tab stays unchanged. Hidden
    controls stay hidden. **Esc** closes the preview
    without changing the selection.
* Non-visual components (Timer, ImageList, ActionList, MainMenu, PopupMenu)
  appear as small tiles on the form.
* **File > New Form** adds `unitN.nim` / `unitN.nif` to the project and to the
  program file (see below). To show it from another form, `import unit2`
  there and call `newForm2()`.
* **View > Units...** (`Ctrl+F12`) and **View > Forms...** (`Shift+F12`) list
  the units (the program file first) or the forms of the project; pick one
  and press Enter (or double click) to open it.

### Data entry forms

Fields, lists and grids can show the objects of a list without code that copies
values. Drop a **DataSource** on the form, then in the Object Inspector:

1. Set `dataSource` of each field to it and `dataField` to the name of a field of
   your object, such as `email`. Every control with a value has the two properties;
   a `Label` shows the value without changing it.
2. Set `dataSource` of a `ListView` or `StringGrid` to it too, and `dataFields` to
   the fields to show (empty: all).
3. Give it the data in the form's `onCreate`:

   ```nim
   type Person = object
     name, email: string

   proc FormCreate(self: Form1, sender: Control) =
     self.DataSource1.data = newDataList(@[Person(name: "Ada", email: "ada@example.com")])
   ```

`self.DataSource1.next()`, `prior()`, `append()` and `delete()` move through the
rows and change them. The designer shows no data.

- **Validator**: set `control` to the field, then `required`, `kind` (such as
  `vkEmail`) or `pattern`, and `message`. The field shows the message when it is
  left with a wrong value, and the DataSource does not leave that row.
- **MaskEdit**: `editMask` says what can be typed, such as `(999) 000-0000;1;_`.
- **FormStorage** needs no code: it remembers the size and position of the window
  and its splitters.
- **TaskDialog**: call `execute` and read `buttonIndex`. **Notifier**: call `notify`
  with a title and a text; it gives 0 when the desktop shows no notifications.

The [contact-book example](../examples/README.md) uses all of these. The
[nimvcl Component Reference](https://vyrnexis.github.io/nimvcl/) has every property
and event.

### Inherited forms

**File > New Inherited Form...** asks which form of the project to inherit from
and adds a descendant (`unitN.nim` / `unitN.nif`, form `FormN`), as Delphi's
File > New > Other > Inheritable Items does. The descendant has every component
of the ancestor and everything you add to it:

![A descendant form: the flags mark the inherited components](images/ide-inherited.png)

* Inherited components carry a small flag in the corner, and the Object
  Inspector title says `(inherited)`. They can be moved, resized and edited,
  but not deleted or renamed; those belong to the ancestor. New components can
  be dropped anywhere.
* The descendant's form file holds only the differences, as `(inherited :Button1 Button ...)`
  blocks with the changed properties and `(object ...)` blocks for the new components.
  It names the ancestor's file: `(ancestor "unit1.nif")`. A property set back to the ancestor's value
  disappears from the file again.
* The ancestor is read afresh every time the descendant is opened and built.
  Change the ancestor's caption or move its button, save, and the descendant
  follows; nothing is copied. A descendant that is open in the designer
  follows too, at once: when you save the ancestor (Save, Save All or Save in the
  close prompt) the open descendants are rebuilt on top of its new file, keeping
  their selection and their unsaved code. Changes you made in a descendant and
  have not saved yet are kept as well; they are laid over the new ancestor as
  differences, and stay unsaved. (The undo history of that form's designer starts
  again.) If the new ancestor no longer has something the descendant had
  changed, that change is dropped, the status line says so, and the form is
  marked modified. Save All writes descendants before their ancestors, so each
  form file holds differences from the ancestor as it was when you made them.
* In the Object Inspector, a property whose value differs from the ancestor's
  shows its **name** in bold (the bold value still means "differs from the
  default of the class"). The ancestor form is read once per version of its file,
  so this costs nothing while you edit.
* **Revert to Inherited**: select an inherited component, select a property in
  the Object Inspector that you changed from the ancestor's value, and choose
  **Edit > Revert to Inherited** (or right click the row in the Object Inspector:
  the menu acts on the row under the mouse, which the click selects). The
  property takes the ancestor's value again and leaves the descendant's form file
  when you save. **Revert Component to Inherited** (Edit menu, or the same
  right click menu) does it for every property of the component, and when
  nothing else differs the whole `inherited Button1` block disappears. It also
  works for the form itself (its caption, size...). Events go back to the
  ancestor's handler. A component you added to the descendant has nothing
  to revert to.
* In code, `Form2` is a type that inherits from `Form1`: `self.button1` works in
  the descendant's handlers. Double clicking an inherited button creates the
  handler in the descendant's unit, `proc Button1Click(self: Form2, sender:
  Control)`, even when the ancestor has a `Button1Click` of its own: the
  descendant's version runs for that form, like a Delphi override. The stub
  carries a comment on calling the ancestor's: `Button1Click(Form1(self),
  sender)` (add `*` to the ancestor's `proc Button1Click` so the other unit can
  see it).
* The ancestor cannot be removed from the project while a form inherits from
  it. Renaming the ancestor's unit (Save As) updates the descendants.

### Live-linked frames

A `Frame` unit lets you reuse a group of controls across multiple forms while
keeping a live link to the source `.nif`:

1. Choose **File > New Frame** to create a reusable `Frame` unit and design its
   layout and event handlers.
2. Open a host form in the designer and choose **Component > Insert Frame...**
   (also in the designer right-click menu). Pick the frame unit to insert a
   live-linked instance backed by `(frameSource "...")`.
3. Edit properties of children directly inside the linked instance to store
   per-instance `(override ...)` entries in the host form. Nested frame
   descendants inside a linked frame cannot be overridden through the outer
   host; edit them in their source frame unit instead.
4. Select the linked frame (or one of its children) and choose **Open Source
   Frame** from the designer or Object TreeView context menu to jump to its
   source unit. Saving the source frame refreshes open host forms.
5. Use **Edit > Revert to Inherited** (single property) or **Revert Component
   to Inherited** (all properties) to discard overrides and restore the source
   frame's values.
6. To remove a link, select the linked frame instance on the host form and
   press `Delete`. Remove all instances and save the host forms before removing
   or trashing the source frame unit.

The context menu also offers **Insert frame copy** when you want an
independent copy instead of a live link.

### DataModules

Choose **File > New DataModule** to add a non-visual `DataModule` unit for
shared `ActionList`, `ImageList`, `Timer`, menus, and dialogs.

* DataModule surfaces accept **non-visual components only**. Dropping a visual
  control reports `"DataModules hold non-visual components only."`
* Non-visual components appear as movable tiles on the surface; their positions
  are stored as `designLeft` / `designTop` and ignored at run time.
* Forms can link controls and toolbars to the module's shared `Action` and
  `ImageList` objects (see `docs/guide/form-files.md` — **DataModules** — in
  the `nimvcl` documentation for `loadForm` and `loadDataModule` usage).

### Anchor Editor

Select a single control on a form or frame (not the form itself and not a
non-visual tile) and choose **Edit > Anchor Editor...** (also in the designer
right-click menu) to configure side-to-side anchoring:

* Each of the four edges (**Left Anchor**, **Top Anchor**, **Right Anchor**,
  **Bottom Anchor**) has an **Enabled** check box, **Target** (`(None)`,
  `(Parent)`, or any non-tile sibling that would not create a cycle), **Side**
  (`Top / Left`, `Bottom / Right`, or `Center`), and **Space** offset in
  logical pixels.
* Click **Reset** to restore `{akLeft, akTop}` with no sibling targets.
* Circular dependencies and unrelated containers are filtered from **Target**
  and rejected on apply without changing the control.
* Accepting applies all four sides and re-lays out the parent as a single
  undoable operation.

### Properties with a "..." button

Some properties are edited in a dialog: click the "..." at the right of the
value (or select the row and press Enter).

| Property | Dialog |
|---|---|
| `picture` of an Image, `image` of a ToolButton | Picture: preview, **Load...** (a PNG, JPG or BMP; Clear removes it). Delete on the row clears it too |
| `images` of an ImageList | Image list: thumbnails, **Add...** (several files at once), Delete, Up, Down |
| `items` of a ListBox or ComboBox, `lines` of a Memo, `tabs` of a TabControl | One entry per line |
| `items` of a ListView or TreeView | **Items Editor**: Add, Delete, Up, Down (and Add child, Indent, Outdent for a tree), and for the selected item its caption, sub-items (list view), image index, selected image index (tree) and check state. OK also sets the per-item images and checks (`itemImages`, `itemSelectedImages`, `checkedItems`) |
| `cells` of a StringGrid | Cell editor: an editable grid (type, Tab and arrows move, `Ctrl+V` pastes a block) with Add and Delete for rows and columns; OK sets `colCount`, `rowCount` and the cells |
| `icon` of a Form | The picture dialog; the file is stored relative to the form file and becomes the window icon |
| `columns` (ListView, TreeView), `panels` (StatusBar), `pages` (PageControl), `buttons` (ToolBar), `actions` (ActionList), `items` (MainMenu, PopupMenu, MenuItem) | Collection editor: Add, Delete, Up, Down and an inspector for the selected item. A menu item's `items` opens another editor for its sub-items |

Pictures are stored in the form file as a path relative to it
(`(picture "images/logo.png")`). A file you pick from outside the project
folder is copied into the project's `images/` folder first; a file that is
already inside the project is used where it is. When the program is built the
picture files are embedded in the executable, so a shipped program does not
need the `images/` folder. If a picture file is missing when a form is opened,
the status line says so and the path is kept.

To link components, pick them from the drop-down of the property: `images` of a
ToolBar, TreeView, ListView, ImageControl, TrayIcon, menus or ActionList takes an
ImageList of the form, `popupMenu` a PopupMenu, `action` an Action, `editor` of
a FindBar a CodeEdit, `target` of an ObjectInspector a component, `menu` of a
Form a MainMenu (a MainMenu dropped on the form is its menu already). A Button takes an ImageList in `images` (or inherits it
from its `action`) and shows image `imageIndex` next to its caption
(`imageAlignment`: left, right, top or bottom). `imageIndex` previews thumbnails
from the linked list (`-1`: none), and reordering or deleting entries in an
ImageList updates linked `imageIndex` values in the same undo step. Right-click
a reference row in the Object Inspector to jump to **Go to `<component>`** or
see **Used by**; right-click the Form Designer for **Insert frame copy** or
**Add button from action** (when a ToolBar is selected). Inside a `GridPanel`,
children expose `gridColumn`, `gridRow`, `gridColumnSpan` and `gridRowSpan`; a
`StatusBar` with `autoHint` displays hovered control hints without overwriting
its panels. `passwordChar` of an Edit is the one character that masks the text;
a `DrawGrid` or `StringGrid` has `colWidths` and `rowHeights` as plain
properties (a comma separated list, one number per column or row).

### Colours and fonts

In the Object Inspector, select `color`, `font` or `font.color` and click
**...** or press **Ctrl+Enter**. The colour picker previews presets, hex
values and RGBA channels. The font picker previews the family, size and
styles. Choose **OK** to apply the change or **Esc** to cancel. When you
change the font of several controls together, each keeps its text colour.

You can still expand `font` with the arrow to edit individual properties.
Click a colour value to open the palette or type a name or `#rrggbb`.
A control follows its parent's colour until you set its own. Undo restores
the previous value and whether the control inherited it.

The `font.family` drop-down lists three groups: **Bundled** (the fonts that
come with nimvcl: `sans`, `mono`, ...), **Project** (the fonts of the project)
and **System** (the fonts installed on the machine). A system font is only
there at run time on machines that have it; to ship a font with the program,
use **Project > Add Font File...**: it copies the `.ttf` or `.otf` into the
project's `fonts/` folder, lists it in the `.nimproj` and makes the program file
register it at start-up (between marker comments), embedded in the executable at
compile time. The family then appears under **Project** in the drop-down.
**Project > Remove Font...** lists the fonts of the project; the one you choose
leaves the `.nimproj` and the program file's font block, and its file is deleted
from `fonts/` (the folder goes too when it is empty). The family is unregistered
in the running IDE at once (faces of the same family that stay in the project
are registered again), so it leaves the drop-down; closing the project or
switching to another one unregisters the project's fonts as well.

## Search and editing

`Ctrl+F` find, `Ctrl+H` replace, `F3` next match, `Alt+G` go to line,
`Shift+Alt+F` (**Edit > Format Unit**) formats the active unit with `nimpretty`
or `nph` in a single undo step. Formatting runs in the background; if you edit
the unit before it finishes, the result is dropped. Format on save waits at most
3 seconds and then saves the unformatted text. The code editor has Nim highlighting, folding,
bracket matching, indent guides and auto indent.

**Tools > Options...** lists all six categories on the left. Use the arrow
keys to browse and Enter to move into the selected page. Ctrl+Tab and
Ctrl+Shift+Tab switch categories from a field. Resize the dialog or scroll
the page to reach settings at larger font sizes. Choose **OK** to apply your changes to all open editors and save them in `settings.json`.

* **Editor:** font family and size, tab width (1–16), insert spaces for Tab,
  line numbers, indent guides, visible whitespace, current-line highlight,
  bracket matching, code folding, minimap, sticky scroll, and ensure trailing newline on save.
* **Syntax Colors:** pick from 14 built-in color schemes (*Default*, *One Dark*,
  *Catppuccin Mocha / Macchiato / Latte*, *Dracula*, *Nord*, *Tokyo Night*,
  *Gruvbox Dark*, *Monokai*, *Solarized Dark / Light*, *Delphi Classic*,
  *GitHub Light*) and customize any token's hex color, **Bold**, or *Italic*
  with a live Nim code preview.
* **Code Insight & LSP:** toggle auto-popup code completion, its delay and
  minimum characters, and configure `nimlangserver` (enabled, path, timeout).
* **Toolchain & Lint:** configure the `nim` compiler path, `--styleCheck:hint`
  style linting, `nim check` on save (when LSP is off), formatter (`nimpretty`,
  `nph`, or `None`), format on save, and the pop-ups above the status bar that tell
  how a build ended, that a file was not saved because it changed on disk, or that
  the language server gave up (`showNotices` in `settings.json`; the status bar has
  the same texts).
* **Privacy:** remember Terminal commands, remember clipboard texts, and the
  largest clipboard text kept (see *Privacy* below).
* **Recovery & History** controls recovery copies, saved versions and retention
  limits. See [Recovery and local history](#recovery-and-local-history).
* **AI:** the opt-in switch and, once it is on, the connections and limits of AI Chat.
  Connecting applies at once, everything else when you choose OK.

**Tools > Project Health Check...** reports your toolchain (see *Project Health Check* under Building and running).

**Sticky scroll.** While you scroll, the header lines of the blocks around the top
of the view (a `proc`, a `type`, an `if` and so on, outermost first, at most five)
stay pinned at the top of the editor; click one to jump to it. It is on by default;
switch it off with **Sticky scroll (pin block headers)** under **Tools > Options... >
Editor** (`editorStickyScroll` in `settings.json`). It needs **Code folding**, because
it pins the headers of the fold regions.

![Code editor with the Catppuccin Mocha syntax color scheme](images/ide-code-catppuccin.png)

**Right-click menu.** Text fields and the code editor have **Undo**, **Redo**, **Cut**,
**Copy**, **Paste**, **Delete** and **Select All** on a right click.

**Quick Open** (`Ctrl+P`, Search menu), **Go to Symbol in File** (`Shift+Ctrl+O`, Search menu), and **Command Palette** (`Shift+Ctrl+P`, Tools menu).
Type a file name or path fragment to jump straight to any project file, add `:line` (for example `unit1.nim:42`) to open at a specific line, prefix with `@` to jump to any top-level symbol across project units, prefix with `#` (what `Shift+Ctrl+O` opens with) to jump to symbols in the active file, or prefix with `>` (what `Shift+Ctrl+P` opens with) to search and run any enabled IDE command by caption, hint, or shortcut. `Up`/`Down` move the selection, `Enter` opens or runs the item, and `Esc` closes the dialog.

Pause on a file or symbol in Quick Open to preview the destination without
opening a tab. The preview uses unsaved editor text when available. Press
`Esc` to return to your original position or `Enter` to go there. Drag the line between
the list and the preview, or press `Tab` until it is marked and use `Left` and `Right`
(with `Ctrl` for one pixel at a time); `Esc` then puts it back first. The line in
**Review Changes** works the same way.

Quick Open highlights JSON, XML, HTML (`.htm` and `.html`), CSS and Markdown
(`.md` and `.markdown`) in both the preview and read-only tabs. Try
`site.css:24` to open a stylesheet at line 24. Files containing NUL bytes or
larger than 2 MB cannot be opened this way. In a folder workspace (see
[Opening existing Nim folders](#opening-existing-nim-folders)) these files open
as editable text instead. They stay outside
folder-wide Find and Replace.

**Markdown preview.** Opening a `.md` or `.markdown` file read-only displays a
`RichView` preview with a top bar containing the **View Source** / **View
Rendered** toggle button. In Quick Open, selecting a plain Markdown file
(`README.md`) opens the rendered view, while adding `:line` (`README.md:12`)
opens the source editor at that line. Relative links to Markdown files open
in read-only tabs. Web links show their URL in the status line. Images display
as plain alternative text. Text can be selected and copied, and `Page Up`,
`Page Down`, `Home` and `End` scroll. The viewer skips binary files and other file types.

**Find in Files** (`Shift+Ctrl+F`, Search menu) searches every unit of the project or the
whole project folder (`.nim` and `.nif` files; hidden folders, `nimcache`, the output
folder, and anything ignored by `.gitignore` or `.git/info/exclude` are left out). The text starts as the selection or the word at the caret. Options:
case sensitive, whole words only, regular expression. Every line found is a row on the **Search**
page of **Messages** (the dock opens if it was hidden; build messages and output are not
touched) with its file and line; double click it, or press `F8` for the next one while that
page is shown, to open the place (a hit in a `.nif` opens the form of that unit). Units you have edited but
not saved are searched as they are in the editor, and so is the text of a form that is
not saved yet (edits in the form text view, `Alt+F12`, or the unsaved design). The list stops at 1000 lines and files
over 2 MB are skipped. Folder searches cover up to 5,000 files. Search runs in
the background using NimRAD’s built-in matcher. Use **Cancel** on the Search
page to stop it. If you edit a file during a search, run the search again to
include the latest edits.

**Replace in Files** (`Shift+Ctrl+H`, Search menu) takes the same options as Find in Files
plus the replacement text. In a regular expression `$1` or `\1` insert a group, `$&` the
whole match and `\n` a line break that uses the ending of the line it replaces. NimRAD
then opens **Review Changes**: a tree lists every file with its matches (`line:column  old
-> new`), and the diff of the selected file is shown on the right. Tick or untick a match
or a whole file (mouse, or `Space` and the arrow keys); `F7` and `Shift+F7` jump
between changes. **Apply** writes the closed files to disk and edits the open ones in
place, so unsaved text stays unsaved and each editor keeps its own undo history. Undo and
Redo in an editor that took part reverse the whole replacement, files on disk included.
A replacement that changed only closed files belongs to the editor that was active when
it was applied, right after that editor's last change; Undo and Redo there reach it in
that order (with no editor active, use Undo and Redo with no editor open). If a write
fails, NimRAD puts back what it already wrote; a file it cannot put back is named in the
message so you can check it. If a file that took part was opened, closed or changed since,
or a form that took part was changed in the designer, Undo changes nothing and says why:
resolve it and try again, or choose **Undo Only This File** to keep the other files as
they are. Nothing changes while the review is open or after Cancel. A scan that hit a
limit (too many matches, unreadable or oversized files, or with a regular expression a
line too long to search completely) says so and only offers fully scanned files. Forms
that are open only in the designer (open them as text with `Alt+F12`), files shown in
read-only editors and files with several hard links (replacing would separate their
names) are skipped with a notice. In the folder scope Replace in Files does not follow
linked folders (symbolic links, or junctions on Windows). Unmodified editors are read
from disk, so many large open files do not block a search.

**Code completion** (`Ctrl+Space`, Edit menu, in the code view). The word before the caret is
completed from a list under it: after `self.` (or the form's own name, e.g. `Form1.`) the
components of the form and its own properties and events; after a component name (`Button1.`)
the properties and events of its class, with their types; after a typed variable or parameter
(`order.`, `result.`) its object fields (including inherited `object of Base` fields) and UFCS
routines across the project; elsewhere the parameters and locals in scope for the current
routine, top-level declarations of the unit, exported declarations of other project units, the
components, any `nimlangserver` (LSP) completions, the names nimvcl exports and the Nim
keywords. Local candidates appear immediately and LSP completions merge into the open list as
they arrive. On manual `Ctrl+Space` and dot-member popups, the built-in `nimnav` engine also
provides in-process Nim and Nimony (Nim 3) completions (including UFCS methods, fields, and
stdlib symbols) when `nimlangserver` is unavailable. When neither `nimlangserver`, `nimnav`,
nor `nimsuggest` answers (not running, failed, timed out, or empty), NimRAD falls back to words
collected from all open files, ranked by prefix/fuzzy match,
proximity to the caret, and frequency, and marked with `[word]`. Names match as in Nim (first letter exact, rest ignoring case and underscores) and
also support camel-hump queries (for example `btnC` for `btnCancel`). `Up`, `Down`, `PageUp`
and `PageDown` choose, `Enter` or `Tab` replace the typed word, `Esc` closes. Keep typing to
narrow the list (`Backspace` widens it); any other key, a click elsewhere or leaving the window
closes it. When only one prefix candidate fits (and differs from what is already typed) it is
inserted without a list.

**Code templates** (`Ctrl+J`, Edit menu). When the word before the caret is the name of a
template the template replaces it, indented like the line (one level is the editor's tab
width, or a tab when Tab does not insert spaces), and the caret lands where the template
needs the next input; one undo step takes it back. Otherwise the templates that start with
the word (all of them when none does) are listed like completions. Built in: `proc`, `func`,
`if`, `ife` (if/else), `for`, `fori` (`for i in 0 ..< n`), `while`, `case`, `try`, `tryf`
(try/finally), `when`, `block`, `obj` (`type X = ref object`), `echo`, `discard`. Add your own
in `settings.json`; a template with a built-in's name replaces it. `|` marks the caret (the
first one; none: the end), and each pair of leading spaces in `code` is one indent level:

```json
"codeTemplates": [{"name": "log", "description": "echo a line", "code": "echo \"|\""}]
```

**Parameter hints** (`Shift+Ctrl+Space`, Edit menu). With the caret inside `name(` (on the
same line), a hint over the line shows the declaration of `name` in the current unit and
exported routines in other project units, one per overload; it goes away when the caret leaves
the call. Both `nimlangserver` and the built-in `nimnav` engine resolve procedures from
`nimvcl`, UFCS receivers, and the standard library.

**Built-in `nimnav` engine, language server (`nimlangserver`, optional) & `nimsuggest` fallback.**
NimRAD includes `nimnav`, an in-process Nim 2 and Nimony (Nim 3) navigation engine that powers
**Go to Definition**, **Find Usages**, **Hover tooltips**, manual/member **Code Completion**,
and **Parameter Hints** without requiring an external language server. Projects containing
`nimony.args`, `nimony.paths`, or `pnak.nif` are automatically detected as Nimony projects with
case-sensitive symbol matching and Nimony stdlib indexing.

When `nimlangserver` is installed on `PATH` (or in `~/.nimble/bin`), NimRAD starts it
automatically for the open project to add live diagnostics and LSP refactoring. When
`nimlangserver` is missing, disabled, or returns no match, navigation falls back to `nimnav`
and on-demand `nimsuggest` from your Nim toolchain (stopped automatically when idle, past
500 MB RSS, or when the project closes):

* **Live diagnostics:** errors and warnings appear as inline squiggles in the editor, gutter
  markers, and `[live]` rows in **Messages** (separate from compiler build messages). Hovering
  over a squiggle or placing the caret on the line shows the message. Unsaved components added
  in the form designer are filtered out of `undeclared` diagnostics until the form is saved.
* **Hover tooltips:** resting the mouse over an identifier shows its type and doc comment from
  `nimlangserver` or the built-in `nimnav` engine (combined with any diagnostic on that span).
* **Go to Definition** (`Ctrl+Alt+G`, Search menu): jumps to the declaration of the identifier
  at the caret across project units via `nimlangserver`, `nimnav`, or `nimsuggest`, or opens
  `nimvcl` and standard-library files in a read-only `[RO]` tab (compiler errors and runtime
  tracebacks outside the project open in read-only `[RO]` tabs too).
* **Find Usages** (`Shift+F7` / `Alt+F7`, Search menu): lists all references to the identifier
  at the caret across the project via `nimlangserver` (`textDocument/references`), `nimsuggest use`,
  `nimnav`, or a fast lexer-aware local fallback on the **Search** page of **Messages** for
  one-click / `F8` jumping.
* **Rename Symbol** (`F2`, Edit menu) uses `nimlangserver` to rename symbols across
  the project. In **Review Changes**, select a file to compare its current and
  proposed text. Use `F7` and `Shift+F7` to move between changes. Apply covers
  the whole rename. `Esc` cancels it. A proven local rename can skip the preview.
  Unresolved matches are available for inspection with Apply disabled.

  Open editors stay unsaved. Apply writes closed files to disk immediately.
  Use **Edit > Undo** or **Redo** from a participating code editor to reverse
  or repeat a multi-file rename, including those disk writes. Keep the affected
  tabs open. If a participating tab closes, its history is lost, or another
  file has newer edits, NimRAD can block the operation to protect your work.
* **Introduce Variable** (`Shift+Ctrl+V`, Edit menu) puts the selected expression in a new
  `let` above the line. Select the whole expression on one line: half of one, such as
  `foo(x)` of `a.foo(x)`, is refused.
* **Extract Proc** (`Shift+Ctrl+M`, Edit menu) moves the selected statements into a new proc
  and calls it. It refuses a selection that would change what the code does, such as one with
  the declaration of a routine or of a local that is used later. The status bar says why.
* **Navigate Back / Forward** (`Alt+Left` / `Alt+Right`, Search menu): steps through your
  recent cursor jump history across Go to Definition, Quick Open, Bookmarks, Messages, Code
  Explorer, and tab switches.
* **Editor gutter & caret helpers:** placing the caret on an identifier softly highlights all
  code occurrences in the active file; lines with `hex"#rrggbb"` color literals display an inline
  color swatch in the gutter; and projects inside a Git repository display added/modified/deleted
  gutter diff stripes alongside the current branch in the status bar.
* **Next Panel** and **Previous Panel** (`F6` and `Shift+F6`) move between the
  editor, Object TreeView, Object Inspector, Project Manager, Tool Palette
  filter, the selected Messages page, and the Terminal, To-Do List, Git Changes,
  Code Explorer and Clipboard History. Hidden and floating panels are skipped. The active panel is highlighted and named in the status bar.
* **Keyboard Hints** (`Ctrl+F6`, Search menu) labels what you can jump to in
  the focused view, so no mouse is needed. Type a label of one or two letters:
  - a file position (`src/a.nim:12:5`, `a.nim(12, 5)`, or the path of a file
    that exists) opens there;
  - an `http` or `https` address opens in the browser;
  - a git hash is copied (not looked for in Nim files);
  - in the code editor any word of three letters or more moves the caret to it,
    the nearest words with the shortest labels;
  - a row of the Messages or Search list opens like with `Enter`.

  Type the last letter with `Shift` to copy the text instead. It works in the
  code editor, the Terminal (also while a program runs; its command line counts
  as the Terminal), the program Output and the Messages and Search lists; from
  anywhere else it labels the active editor. `Esc`, any other key, a click,
  scrolling or a change of the text ends it without doing anything. Only what
  is visible is labelled (on Windows the Terminal is labelled like the Output).
* **View > Code Layout** shows Code Explorer and hides the form tools.
  Choose it again to restore your previous docks, even after restarting.
  Switching tabs leaves the layout alone. Exit Focus Mode to change layouts.
  Folder workspaces switch by themselves between a code and a form arrangement,
  see [Opening existing Nim folders](#opening-existing-nim-folders).
* **Maximize Editor / Focus Mode** (`Shift+Ctrl+F12`, View menu): hides all docked side and
  bottom panels to maximize the editor/designer, and restores the exact prior panel visibility
  on the second press.
* **Settings** (`settings.json`): `"lspEnabled"` (default `true`), `"lspPath"` (default `""`,
  auto-detect), and `"lspTimeoutMs"` (default `15000`, clamped to `1000..120000`).

**External disk changes.** NimRAD watches the open project folder recursively using the OS file
watcher on Linux, macOS and Windows (any system where watching cannot start uses 2-second
polling). Files outside the project, such as external `[RO]` tabs, are still polled every 2
seconds, and a slow 30-second safety poll catches missed events. Outside edits and branch switches are
picked up immediately: an unmodified `.nim`, form file (`.nif`), or `[RO]` tab reloads
automatically from disk (preserving caret, scroll, and numbered bookmarks, and rebasing open
inherited forms when an ancestor form file changes). A code file you had not edited is reloaded as
one undo step: Undo brings the previous text back (unsaved), the steps before it stay, and the
caret and numbered bookmarks follow the lines that survive; a bookmark on a line the other program
removed returns with Undo. A different BOM or line ending style, invalid UTF-8, a very large or
very different file, or a comparison that takes too long loads the file as a whole and clears the
undo history. A tab with unsaved edits keeps your changes
and notifies you once in the status bar; and a loaded file removed on disk prompts you to
**Recreate**, **Locate**, or **Close** it instead of silently recreating it.

**Bookmarks.** `Shift+Ctrl+0` to `Shift+Ctrl+9` put bookmark 0 to 9 on the line of the
caret (on the line already: it is removed); `Ctrl+0` to `Ctrl+9` jump to it, opening the
unit that holds it. Each number exists once, so setting it in another unit moves it. The
gutter marks the line, and the mark moves with the text. Bookmarks are not kept when you
close the project. The same commands are in **Search > Toggle Bookmarks** and
**Search > Go to Bookmark**.

## Building and running

| Command | Shortcut | Notes |
|---|---|---|
| Run > Compile | `Ctrl+F9` | Saves all, compiles in the background; always runs the compiler |
| Project > Build | `Shift+F9` | Like Compile, but compiles everything again (`nim c -f`), ignoring what is up to date; Run still finds the result up to date |
| Project > Syntax Check | | `nim check` on the program file: errors and warnings are listed in Messages and the error lines marked, but no program is made and nothing is recorded |
| Run > Run | `F9` | Compiles when something changed (otherwise says `Up to date`), then starts the program (see below) |
| Run > Rerun Last | `Shift+Ctrl+F9` | Builds and starts the profile you ran last, whichever profile is active now (see "Build profiles") |
| Project > Build Profiles... | | Manage named build and run profiles (see "Build profiles") |
| Run > Run Test File, Run All Tests, Rerun Failed Tests | | Compile and run the project's tests and list the results in Messages > Tests (see "Tests") |
| Run > Program Reset | `Ctrl+F2` | Stops the running program or the compiler, and every process they started (the C compiler, programs your program launched) |
| Run > Parameters... | | The command line arguments of the program, written like a shell line (`--fast "a b"`) |
| Run > Next Message | `F8` or `Ctrl+Alt+Down` | Goes to the next compiler message that has a place in a file |
| Run > Show Hints | | Asks the compiler for hints and lists them in Messages |

The compiler runs `nim c` with the options of **Project > Options** (the
output folder, extra flags, conditional defines, application title and
version). **Output folder** is the base folder: each build profile builds into
its own folder below it (`build/debug/`, `build/release/`, see "Build profiles"),
which must be inside the project folder. Remove `-o`, `--out`, `--outdir` and `--usenimcache` from **Compiler flags**.
NimRAD manages the executable path and needs to link the program. It rejects
flags that skip linking, including `-c`, `--compileOnly`, `--noLinking` and `--genScript`.
You can keep editing while the status bar shows `Compiling...`.

Errors, warnings and hints appear in **Messages**, each kind with its own icon
(a red cross, an amber triangle, a blue "i"), the file and `line:column`. The
first error is opened for you: the editor switches to the code, puts the caret
there and marks the line in the gutter. Double click any message to jump to it
again, or press `F8` (or `Ctrl+Alt+Down`) to go to the next one; after the last
message it starts again at the first. **Run > Show Hints** switches hints on
(the compiler prints them from the next build on) or off; messages you already
have stay in the list, and the hints in it appear and disappear at once.

![A compile error and the jump to it](images/ide-compile-error.png)

### Build profiles

Every project has a **Debug** and a **Release** profile (Release adds
`-d:release`) and any number of profiles of your own. A profile has its own
compiler flags, program arguments, working folder and, if you want, output and
nimcache folders. Without your own folders a profile builds into
`<output folder>/<profile id>/` with its cache in `nimcache` below it, so
switching profiles never overwrites another profile's program or cache. The
program for the active profile appears beside **Run** when space permits.
Narrow windows hide this path to keep **Design**, **Split** and **Code**
accessible. Choose a profile in the
toolbar or in **Run > Build Profile**, and pin favourites to the top. **Project >
Build Profiles...** adds, duplicates, edits and deletes profiles.

* **Rerun Last** (`Shift+Ctrl+F9`) builds and starts the profile you ran last, even
  after you switched to another one. It says so when that profile was edited
  since (it runs the new configuration) or deleted (it does not run anything).
* **Where it is kept.** The profile definitions are shared, in the `.nimproj`
  (`buildProfiles`). Which profile is active, which you ran last and what it
  looked like at that run are yours: they are kept in the NimRAD settings, so
  running a program never changes the project file. A profile's ID is permanent;
  the IDs of deleted profiles are remembered (`retiredProfileIds`) and never reused.
* **Rules.** Every output and nimcache folder of every profile must be its own
  folder inside the project; links are followed (and on Windows junctions, with
  drive and network-share roots kept and case ignored), so a link to another
  profile's folder counts as that folder. A Debug profile cannot carry `-d:release`
  or `-d:danger`, however it is spelled (`-fd:release`, `--define: release`, and as
  two arguments, `--define:` followed by `release`, which the compiler reads as one
  option; the same holds for `--nimcache:`, `--out:` and the other flags below). An
  option that ends in `:` or `=` as the last argument is refused: it would take
  the argument after it.
  Compiler flags that change the output path, the nimcache or skip linking are
  rejected. A project that breaks a rule is reported when it opens, and its builds
  are refused until it is fixed.
* **`nim.cfg` and NimScript files.** The compiler reads `nim.cfg`, `config.nims`,
  `<program>.nim.cfg` and `<program>.nims` (in the project folder, the folders above
  it and your Nim config folder) before the command line, and NimRAD puts
  `--nimcache`, `--outdir` and `--out` last on every build, so a nimcache or output
  folder set in those files never moves a profile's folders; `--run`, `--compileOnly`,
  `--noLinking` and `--genScript` are turned off the same way. The build mode is
  different: nothing undefines `release`, so a `-d:release` or `-d:danger` in one of
  these files makes the Debug profile build in release mode too. NimRAD does not run
  NimScript; it scans those files as text for such a line (an `@if` or `when` around
  it is not evaluated, so the note says the file may switch it on) and, when Debug
  builds, adds a warning to Messages with the file and line. Remove the line, or use
  the Release profile.
* **Entries it cannot use.** An entry in `buildProfiles` that repeats the ID of an
  earlier one or uses the ID of a deleted profile is reported when the project opens
  and kept in the file. The next save adds a field `nimradIgnored` to it, so that it
  stays unused even if the profile it repeated is removed from the file by hand (or
  by a merge): it cannot become the active or the last-run profile on its own.
  Delete the field from the file to put the entry to use.
* **Folders outside the project.** A project that builds outside its folder (an
  output folder such as `../out`) works after one confirmation from you: NimRAD
  asks when the project opens, when Compile or Run is refused for it, and when you
  change the output folder or the profiles, and lists the resolved folders. Your
  answer is kept in the NimRAD settings with your other profile state, not in the
  `.nimproj`, so each user decides for themselves. NimRAD asks again when a folder
  resolves somewhere else (the setting or a link changed). Folders still must not
  collide.
* **Upgrading from an earlier NimRAD.** The program moves from `build/<name>` to
  `build/debug/<name>` (Debug) and `build/release/<name>` (Release); the old file
  is left where it was and can be deleted. A `-d:release` or `-d:danger` in the
  project's flags or defines moves to the Release profile (a `-d:debug` to Debug).
  A project that used to build in release mode starts on Release for everyone
  who opens it (saved as `defaultProfile` in the `.nimproj`, until they choose
  a profile of their own), so Run builds as before, while Debug now builds in
  debug mode. An
  `--opt:...` only sets the optimisation (Nim does not define `release` for it):
  it moves to the profile the project built as before, without a mode change.
  Save the project to keep the moved flags.

**Run** does not start the compiler when nothing changed since the last
successful build: it checks every file the compiler read (your units, nimvcl,
the standard library, config files), every file in the project folder (forms,
fonts, images, `nim.cfg`), the compiler arguments, the compiler itself and the
program. A file that was only touched or saved unchanged does not count. When
anything cannot be told, it builds: no record yet, an unreadable file, a project
folder with more than 4000 files. Files over 4 MB are compared by size and
time only, and after 64 MB have been read in one check the rest are too. The
status bar and Messages say `Up to date` when the build was skipped;
**Compile** always builds. The compiler's cache and this check's record
(`nimrad-build.json`) live in the active profile's nimcache folder
(`<output folder>/<profile id>/nimcache` unless the profile names its own).

While the program runs the title bar reads `NimRAD - Project1 [Running]`
and the `Output` tab shows what the program writes to stdout and stderr, line
by line as it happens. When the program ends (or you stop it with
`Ctrl+F2`; this ends the whole process tree: a process group on Linux and
macOS, a job object on Windows), `Messages` gets a line `Program ended with exit
code N`. When the program dies with a Nim traceback, its frames and the
`unhandled exception` line are also listed in Messages; double click one (or
press `F8`) to open the place, for files of the project. The exception sits at
the innermost frame in your own files. A program started by Run sees the end of its input at once instead of
waiting for a keyboard.

### Tests

**Run > Test Explorer** opens the **Tests** page of
Messages. It lists the test files of the project, the suites and tests in them
and the result of each. Messages and Output keep showing your own builds: a test
run never clears them, and a build never clears the tests.

* **What counts as a test.** The `.nim` files below `tests/` or `test/` of the
  project (and the folders in them, four levels deep) whose names start with
  `t` or end in `_test`: `ttext.nim`, `test_save.nim`, `save_test.nim`. Files
  that use `std/unittest` list their `suite "name":` and `test "name":`. Tests
  whose names are made while the program runs (in a loop or a template) appear
  once the file has run. A file that does not use `unittest` is one test: it
  passes when its program ends with exit code 0. **Refresh** looks again
  and keeps previous results. **Run Test File** and **Run All Tests** also
  scan first. While **Finding tests...** is visible, wait for the scan or use
  **Stop** or **Run > Program Reset** to cancel it. Closing the project
  cancels the pending run. If discovery fails, check the status bar for the
  reason, then choose **Refresh**. If no tests are found, check the folder
  and file names above.
* **Space for results.** The first visit can enlarge the default Messages
  dock on small screens. Drag the dock edge to set your preferred size.
  The details pane appears when the selected row has output or a failure.
* **Run.** **Run Test File** runs the test file in the editor, else the file,
  suite or test selected on the page. **Run All Tests** runs every file, one
  after the other. Each file is compiled with the settings of the **active build
  profile** (its mode, compiler flags, project flags and defines), into its own
  folder below the profile's output (`build/<profile>/tests/`) with a nimcache
  of its own, so your program's build and its up-to-date check stay as they were.
  The program starts in the profile's working folder, without the profile's
  program arguments. Everything is saved first. The project cannot be built or
  run while tests run, and **Stop** (or **Run > Program Reset**) ends the
  running file and everything it started; files that were waiting go back to
  their earlier result.
* **Results.** Every row has an icon: passed, failed, skipped, running, not run.
  A failed test lists its failed checks below it (`ttext.nim:42  Check failed:
  x == 4`); a file that did not compile lists the compiler's errors, and one whose
  program stopped without finishing (a failed `require`, a crash) lists the check
  it stopped at. A file shows how long it took to build and to run (the standard
  `unittest` output has no time per test). Select a row to see its output and the
  full text of a check below the tree. The first time a file fails it opens;
  after that it is up to you.
* **Jump.** Double click a failed check to open the file with the caret on the
  assertion; a test or suite goes to its declaration.
* **Rerun Failed Tests.** Runs again only the tests that failed (as `Suite::test`
  arguments of the program), and the whole file when the file itself failed.
  The other rows keep what they had. **Run** on a suite or test runs only that.
  A test outside any suite whose name a test in a suite shares (`same` and
  `S::same`) is selected by its bare name, which matches both: the page says so
  and runs both.
* **Stable rows.** A rerun, a refresh and new results update the rows where they
  are: the selection, what is expanded and the scroll position stay. Rows of tests
  that were removed from the source disappear once they have no result.
* **Limits.** Only `std/unittest` (and `unittest2`) output is read as tests; a
  program that sets `NIMTEST_OUTPUT_LVL` to hide passing tests shows only the
  failures. Test files are found by name, not by building the project; a link to
  a file outside the project is skipped, and a test build never writes below a
  link that leads out of the profile's folders. A test name that ends like a time
  (`parse (1s)`) is kept whole unless the file uses `unittest2`.

### Project Health Check

**Tools > Project Health Check...** (also in the Command Palette) is the first place to
look when a build will not start. It inspects the active Nim compiler, the nimvcl
source and version, the SDL3 / SDL3_ttf / SDL3_image runtime versions, the configured
formatter, the language server and the IDE version.

* Select a row to open its matching page of **Tools > Options...**.
* **Copy Report** and **Save Report...** export a Markdown report to share. It holds
  only version numbers, fixed descriptions and file names: files in the project show
  as `<project>/...`, others as `<home>/.../name` or `<path>/name`. The dialog itself
  shows full local paths.

## Projects

| Command | What it does |
|---|---|
| File > New Application | A new project with one form |
| File > Open... (`Ctrl+F11`) | Opens a `.nimproj` project, a `.nimble` package or a single `.nim`/`.nims` file. A source file opens together with what it belongs to: the open project, the NimRAD project beside it, or the nearest Nimble package or git checkout above it, else its own folder (also `nimrad file.nim`) |
| File > Open Folder... | Opens any existing Nim folder or `.nimble` repository without creating a `.nimproj` or touching `nim.cfg` (also `nimrad /path/to/dir` or `nimrad .`) |
| File > Reopen | The last ten projects and folders. An entry that is gone from disk is removed when you click it. A project opens with the units that were open when it was closed (or the IDE was left) and the same one active; the list is kept in `settings.json` for the last 20 projects, not in the `.nimproj` |
| File > Save (`Ctrl+S`) / Save All (`Shift+Ctrl+S`) | Saves the unit / everything and the project |
| File > Save As... | Renames the current unit: its `.nim` and form file (`.nif`), the `import` lines in the program and in the other units, and the `loadForm` file name all follow. The form type (`Form2`) keeps its name. On the program file it renames the project. In a folder workspace it renames the file and changes no other |
| File > Save Project As... | Renames the project: `<name>.nimproj` and `<name>.nim` |
| File > Close (`Ctrl+W`) | Closes the current unit (asks when it has changes) |
| File > Reveal in File Manager | Shows the active file (or project folder) in the OS file manager (also on right click in Project Manager) |
| Project > Add to Project... | Adds an existing `.nim` unit (and its `.nif` form) |
| Project > Remove from Project | Drops a unit from the project; the files stay on disk. The main form cannot be removed |
| Project > Move Unit to Trash... | Removes a unit from the project and moves its `.nim` and form files to the OS Trash / Recycle Bin after confirmation (also on right click in Project Manager) |
| Project > View Source | Opens the program file (`<name>.nim`) in the editor; so does a double click on the project node |
| Project > Convert Forms to NIF... | Converts the `.nfm` forms of an older project to `.nif` (see "Older .nfm projects"); enabled when the project has `.nfm` forms |
| Project > Options... | Output folder, compiler flags, conditional defines, application title, version |
| Project > Add Font File... | Copies a font into the project and embeds it in the program (see Colours and fonts) |
| Project > Remove Font... | Takes a font out of the project, the program file and the `fonts/` folder |
| Project > Folder Trust... | Whether NimRAD may start the Nim tools and Git in the open folder (see [Folder trust](#folder-trust)) |

Closing a unit, closing the project or quitting with unsaved changes asks
**Save**, **Don't Save** or **Cancel**. Opening a project that is already open
in another NimRAD window warns you (showing the other window's PID) so two
instances do not overwrite each other's files.

If the `.nimproj` file changed outside NimRAD, cancel the overwrite prompt to
stop Save All or Run. Close the project, keep the disk version and reopen it
to load the external changes. Choosing to overwrite replaces the disk settings
with those currently in NimRAD. The editor also checks for source changes
when a form edit may update the unit's imports.

**Move Unit to Trash** asks what to do with unsaved edits. **Save** moves the
edited version to the Trash. **Don't Save** moves the version on disk and
discards your changes when the move succeeds. **Cancel** keeps the unit open.
If a move fails, check the filenames in the message and recover your edits from
the open tab before closing it.

A project is a folder with `<name>.nimproj` (JSON), `<name>.nim` (the program),
`nim.cfg` (the path to nimvcl's source), and for each form `unitN.nim` and `unitN.nif` (NIF, see "Form files" below).
Everything is plain text and builds with a plain `nim c <name>.nim` too (the
options of the project then have to be given on the command line).

### Opening existing Nim folders

Use **File > Open Folder...** (or pass a directory on the command line, e.g.
`nimrad .` or `nimrad /path/to/app`) to browse, edit, build, and run an existing
Nim repository or console application without converting it into a `.nimproj`.

- **No repository changes:** opening a folder never creates a `.nimproj` and
  never edits `nim.cfg` or `config.nims`. Your chosen main file, build profiles,
  run arguments, and open tabs are stored in NimRAD's user settings. Compiling
  writes the program and its cache to `build/<profile>/` in the folder.
- **Every text file is editable.** Text that is not UTF-8 (Latin-1, say) opens
  read-only, as saving it would lose characters; binary files and files over 2 MB
  are refused.
- **Files panel:** the Project Manager becomes **Files**, a directory tree on the
  left with the Code Explorer below it. The folder with your source starts
  unfolded; double-click (or `Enter`) opens a file, and the selection follows the
  active tab. Move or resize the panels as you like: folders keep their own
  arrangement, separate from the designer's (**View > Reset Layout** forgets both).
- **Editor tabs** show the file name. When two open files have the same name, each
  tab adds the folders that tell them apart (`src/gui.nim`, `tests/gui.nim`). The
  tip of a tab has the whole path.
- **File actions:** the tree (skipping `.git`, `nimcache`, `build`, `bin`, and `node_modules`) has right-click
  actions for **New File...**, **New Folder...**, **Rename...**, **Delete...**,
  **Set as Main File**, **Clear Main File**, **Refresh**, and **Reveal**. Rename
  does not touch `import` lines. Symbolic links cannot be renamed or deleted here.
  Renaming a folder keeps the tabs of its files open, with their unsaved edits and
  local history. Deleting a folder moves it to the Trash and says first how many
  files are inside.
- **Main-file resolution:** Compile and Run (`F9`) pick the target in order:
  your **Set as Main File** override, static `.nimble` `bin` + `srcDir`, the
  package's own module (`<srcDir>/<package>.nim`), `src/<folder>.nim`,
  `<folder>.nim`, `src/main.nim` / `main.nim`, or the `.nim` tab used last. Plain Nim folders compile with ordinary `nim c` without injecting
  `nimvcl` or SDL flags.
- **Automatic Code Layout:** Tool Palette and Object Inspector hide automatically
  while editing source files in a folder workspace and reappear if you open a
  recognized paired `.nim`/`.nif` form, without overwriting your saved layout.
- **Only in `.nimproj` projects:** New Form, Frame and Data Module, Add to Project,
  Save Project As, Project Options, and the managed imports and fonts.

### Folder trust

A folder can run commands by itself: the Nim tools run its `config.nims`, and Git
runs the filters named in the `.git/config` of an unpacked archive. So the first time
you open a folder or project that you did not create in NimRAD, it asks whether you
trust the files in it:

| Answer | What it does |
|---|---|
| **Trust Folder** | Everything works, in this folder and all folders in it |
| **Trust Parent** | The same for the folder around it, such as `~/Projects`, so NimRAD asks no more about anything in there. Not offered when that is your home folder, a folder above it or the temporary folder |
| **Browse Only** | You can read, edit and search. The language server, nimsuggest, everything that uses Git and the check on save stay off |
| **Not Now** (`Esc`) | Like Browse Only, but NimRAD asks again the next time you open the folder |

The status bar shows **Not trusted** where the Git branch would be; click it, or use
**Project > Folder Trust...**, to change the answer in either direction. Compile, Run,
Syntax Check and the tests ask again before they start in a folder that is not trusted.
With several NimRAD windows the last answer counts for all of them; the others follow when
you switch to them. When the project is trusted but the
folder of its main file or its Git repository is not, NimRAD asks about that one first and,
if it stays off, about the project.

The nearest answer counts: a folder with **Browse Only** stays that way inside a trusted
parent. Symbolic links count as the folder they lead to, and a
worktree or submodule does not use Git while the repository it belongs to is refused. Projects made with **File > New
Application** are trusted from the start (unless the folder had files in it, or a folder
around it that you do not trust has a Nim or Git configuration), and so are the projects and folders that were in
**File > Reopen** before NimRAD had this question. The Terminal is your own shell: folder
trust does not limit it.

### Form files

A form is saved next to its unit as a `.nif` file, the [NIF](https://github.com/nim-lang/nifspec/blob/master/doc/nif-spec.md)
s-expression format of the Nimony compiler (nimvcl reads it at compile time with
`loadForm Form1, "unit1.nif"`). NIF is the only form file format; the older
Delphi-style `.nfm` format is retired (see "Older .nfm projects" below). Copy
and paste of controls in the designer uses NIF text too.

```
(.nif27)
(form :Form1 Form
  (caption "Form1")
  (width 640)
  (object :Button1 Button
    (caption "OK")
    (onClick Button1Click)))
```

**View > Split Form & Code** (`Ctrl+\`) shows the designer on the left and
the code editor on the right by default. Choose **View > Swap Split Panes**
to put the code on the left. Each split tab keeps its divider position.
NimRAD remembers your choice of side for new tabs and future sessions.

**View > Focus Split View** opens Split with the panels hidden. Choose it
again to bring back panels while keeping Split. Leaving Split or changing
tabs also brings them back. The divider stays where you dragged it when
you reopen Split in the same tab.

**View > Toggle Form/Text** (`Alt+F12`, also in the designer's right-click menu)
shows the text of the form file in an editor, like Delphi's *View Form as Text*.
Edit it and press `Alt+F12` again: the form is rebuilt from the text and marked
modified (save it as usual). Text that is as it was just returns to the form. Text
that does not build (a syntax error, an unknown class, property or handler) keeps
the text view open with the caret at the error and the message in the status line;
nothing is lost. While the text view is shown the Object Inspector and the Object
TreeView are empty (the text, not the form, is being edited) and come back with
the form. `F12` goes on to the code, and **Split Form & Code** applies the
text first; unapplied text counts as unsaved (the tab shows `*`). Saving applies
it first too; if it does not build, the text is written to the form file as it is,
as Delphi does, the designer is dropped (the unit is then like a form that failed
to load, with its code and this text view) and fixing the text brings the form back.
A form that failed to load can be repaired this way. An inherited form shows exactly
its own file (only the differences from the ancestor) and applying it uses the same
loading as opening the form. If the file changes on disk the unedited text follows
it; with unapplied edits it is a conflict, as for edits made in the designer. A
compiler error that points into a form file opens the text view at that line.

Applying the text rebuilds the form, and saving writes the form's own canonical
text: only the content of what you typed is kept, not its formatting, layout or
`#...#` comments (unless the text does not build and is written as it is, see above).
Bookmarks and Quick Fix work on the code and do nothing while the text is shown.

#### Older .nfm projects

Projects made by earlier versions may still have Delphi-style `.nfm` forms,
which are no longer supported. When you open such a project NimRAD asks at once:
*This project uses .nfm form files, which are no longer supported. Convert them
to NIF now? (the .nfm files go to the Trash)*. **Yes** converts the whole project
(the same as **Project > Convert Forms to NIF...**): it saves the modified units,
writes a `.nif` next to each `.nfm` (an inherited form's `ancestor` follows when
its ancestor is converted too), changes the `loadForm` lines (every string in
your units that names a converted form file, spelled as you wrote it: `"unit1.nfm"`,
`"./unit1.nfm"`, a path with `..` or backslashes, only the extension changes) and the
project file, moves the `.nfm` files to the Trash and reopens the project. All or
nothing: when a form cannot be converted, or a unit would still name a converted
`.nfm`, nothing changes and the problems are listed in **Messages**.

A form whose ancestor is a `.nfm` outside the project is converted but cannot load:
its `.nif` still names the ancestor (`unit2.nif still names the ancestor ../x.nfm,
which must be converted too`). **Messages** and the status line say so after the
conversion; convert that ancestor too (`tools/nfm2nif.nim` of nimvcl) and the form
loads.

If you answer **No**, the project opens, but its `.nfm` forms cannot load: their
editors show the error, the code view still works, and nothing is overwritten.
**Project > Convert Forms to NIF...** stays available (enabled while the project
has `.nfm` forms) to convert later. A unit with a `.nfm` form cannot be renamed
until it is converted.

### The project file

`<name>.nimproj` is JSON; paths in it are relative to its folder and always
written with `/` (a file with `\` separators is read too).

```json
{
  "formatVersion": 1,
  "name": "hello",
  "mainFile": "hello.nim",
  "units": [
    {"name": "unit1", "nim": "unit1.nim", "nfm": "unit1.nif",
     "isForm": true, "formType": "Form1"},
    {"name": "unit2", "nim": "unit2.nim", "nfm": "unit2.nif",
     "isForm": true, "formType": "Form2", "ancestor": "unit1"}
  ],
  "fonts": [{"file": "fonts/Foo-Regular.ttf", "family": "Foo", "style": "regular"}],
  "outputDir": "build",
  "nimFlags": ["--threads:on"],
  "defines": ["useFoo", "level=2"],
  "title": "My App",
  "version": "1.0.0",
  "runArgs": [],
  "nimvclPath": "",
  "autoImports": true,
  "importAll": true,
  "classImports": {"Gauge": "mylib/gauge"}
}
```

| Field | Meaning |
|---|---|
| `formatVersion` | The version of this file format (missing: 1). A file with a larger number was made by a newer NimRAD and is refused. Not the application's `version` |
| `units` | The units; `nfm` is the form file (`.nif`; the key keeps its name so older projects load), `ancestor` (form units) names the unit whose form this one inherits |
| `fonts` | Project fonts (Project > Add Font File), `style` is `regular`, `bold`, `italic` or `bolditalic` |
| `outputDir` | The base output folder (default `build`); each build profile builds into `<outputDir>/<profile id>/` unless it names its own folder |
| `buildProfiles`, `retiredProfileIds` | Written only when you changed the profiles; see "Build profiles". Entries NimRAD cannot use are reported when the project opens and written back unchanged (a repeated or deleted ID gets a `nimradIgnored` note) |
| `nimFlags`, `defines`, `title`, `version`, `runArgs` | Project > Options and Run > Parameters |
| `nimvclPath` | The nimvcl `src` folder for this project; empty detects it (see the README) |
| `autoImports`, `importAll` | The two import options below; written only when on |
| `classImports` | Optional: class name to module for component classes from outside the project (see "Component classes of your own") |

Fields NimRAD does not know are kept and written back unchanged, and the file is
written atomically (a temporary file, then a rename). Files of the units are
saved the same way.

### Project options

* **Conditional defines** are the `-d:` list: `level=2 useFoo` passes
  `-d:level=2 -d:useFoo` (`-d:` in front of a name is accepted too). Build-mode
  settings (`release`, `danger`, `debug`, `--opt:...`) do not belong here or in
  the compiler flags: they would apply to every profile, Debug included. Put them
  in a build profile.
* **Application title** is passed as `-d:appTitle=...`; the generated program
  shows it as the caption of its main form. Leave it empty to keep the form's
  own caption.
* **Version** is passed as `-d:appVersion=...`. The program file declares
  `appVersion` (a `{.strdefine.}` constant) so you can show it in an About box
  or print it.

### The program file

`<name>.nim` is the program: it imports the units, creates the forms and runs
the application. The first form is the main form (the one that is shown); the
other forms are created too but stay hidden until your code shows them, like
Delphi's `Application.CreateForm` list. The IDE edits the file in exactly two
places, between marker comments:

```nim
# nimrad: imports begin
{.push warning[UnusedImport]: off.}
import unit1
import unit2
{.pop.}
# nimrad: imports end
...
  # nimrad: forms begin
  let mainForm = newForm1()
  let form2 {.used.} = newForm2()
  # nimrad: forms end
```

**New Form** and **Add to Project** add the `import` (and, for a form, the
create line); **Remove from Project** takes both out; **Save As** renames the
import. Everything outside the markers is yours and is never touched, and so
are your own lines inside them. If you delete a marker, the IDE leaves that
part of the file alone (add the import yourself). The generated code compiles
without unused-import warnings.

### A form unit's imports

A form unit (`unit1.nim`) imports only what its form needs, so the compiler
does not analyse the whole library on every build:

```nim
{.push warning[UnusedImport]: off.}
import nimvcl/prelude
import nimvcl/dsl/formload
# nimrad: imports begin
import nimvcl/controls/button
import nimvcl/controls/edit
import nimvcl/controls/label
# nimrad: imports end
{.pop.}

loadForm Form1, "unit1.nif"
```

The lines between the markers follow the form: **File > Save** adds the module
of each kind of control on the form (a ListBox adds
`import nimvcl/controls/listbox`) and takes it out again when the last control
of that kind is deleted. Only lines of the form `import nimvcl/<folder>/<module>`
inside the markers are managed; any other line there, and everything outside the
markers, stays as you wrote it. Add your own imports (`import std/strutils`,
`import nimvcl/graphics/image`, a control of your own) above the markers.
The fixed lines import `nimvcl/prelude` and `loadForm`. The prelude is the
small set that handler code needs without any component: the base classes,
the shared types (`Orientation`, colours, `Canvas`, ...), `Application` and
`Application.clipboard`, the dialogs (`showMessage`, `messageDlg`,
`inputQuery`, file dialogs) and `Timer`; it adds about 0.1 s to a build.
`import nimvcl` would also work but makes every build slower (about twice
as slow for a small form). The main program imports the prelude too.

A unit made by an older version (it imports `nimvcl/core/[control, form,
application]` and `nimvcl/controls/common` instead of the prelude) keeps
working unchanged. A unit without the markers (`import nimvcl`) is never changed and keeps building as before.

**Keeping state on a form.** With nimvcl 0.9.0 or its development branch,
add a colon to the existing `loadForm` line and declare typed fields under
`var`. For example, after adding a button named `Button1`, double-click it
and use this handler to count clicks.

```nim
loadForm Form1, "unit1.nif":
  var
    clicks: int
    customerName*: string

proc Button1Click(self: Form1, sender: Control) =
  inc self.clicks
  self.Button1.caption = self.customerName & " " & $self.clicks
```

Each form instance starts with its own zero counter. Another unit can set
`customerName` because it has a `*`. Keep constants at module level and set
non-default values after construction. The fields stay in the Nim unit when
you save the designer or rename the unit.

**Component classes of your own.** A form can use a class that is not nimvcl's.
When a unit of the project declares the class (`Badge* = ref object of Panel`) or
registers it (`registerClass(Badge, parent = Panel)`), a form that has an object of
that class gets `import badge` between the markers (the path from the form
unit's folder: `import sub/badge`, `import ../badge`), and loses it with the last
object of the class. For a class that comes from outside the project (a nimble
package) name its module in the `.nimproj`: `"classImports": {"Gauge": "mylib/gauge"}`.
Quick Fix and Find Unit offer the units of the project for an `undeclared identifier` too.

The designer shows such an object as the nimvcl class its declaration is of (a
`Panel` for a class of a package, or a tile when it has no place on the form),
labelled with its own class name. The IDE does not run your code, so it does not
look like the real control. The Object Inspector offers the properties of that
nimvcl class; the others stay in the form file as written, also when you save.
Renaming a component also updates a property of your class that names it. Deleting
a component does not clear such a property, and your class is not on the Tool
Palette: add its objects in the form text (`Alt+F12`) or copy an existing one. A
class that nothing declares or lists is taken for a typo: the form opens in the
code view and the status line says why.

### Missing imports: quick fixes

When the build says `undeclared identifier: 'newProgressBar'` and nimvcl
declares that name, the message row ends with `[Ctrl+.  Add import
nimvcl/controls/progressbar]`. **Search > Quick Fix** (`Ctrl+.`, also the
context menu of the Messages window) adds `import nimvcl/controls/progressbar`
to the unit, above the IDE's markers and after your own imports (never inside
the managed block), and builds again (or runs again, if you pressed Run). It
works on the selected message (a right click in Messages selects the row under
the mouse first), else on the error at the caret, else on the
first message that has a fix. When several modules declare the name, a small
list asks which one.

The same key corrects a component name written in the wrong case: for
`self.edit1` on a form that has `Edit1` the message offers `Did you mean
Edit1?` and replaces that occurrence (it does not build again).

**Search > Find Unit** (`Ctrl+Shift+A`) looks up the identifier at the caret
(or the selection) in the same table of nimvcl symbols and offers to add its
import, without waiting for a build.

Two project options (**Project > Options**) change how imports are handled:

| Option | Effect |
|---|---|
| Add missing nimvcl imports automatically | Off by default. When a build fails only because of an `undeclared identifier` that exactly one nimvcl module declares, the IDE adds that import and builds once more. What it added is listed in Messages. Names with several candidates are left to Quick Fix |
| Import all of nimvcl | Off by default. Units and the program say `import nimvcl   # nimrad: all` instead of the prelude, and the managed block stays empty. Every name is then known, but builds are slower (about twice as slow for a small form). Switching it rewrites every unit; switching it off restores the prelude and the controls of each form |

The table of symbols (`src/ide/symbolindex.nim`) is generated from the nimvcl
sources by `scripts/gen_symbolindex.nim` (`nimble genindex`); a test fails when
it no longer matches the nimvcl the IDE is built against.

## Comparing with the saved file or Git

**File > Compare with Saved** and **File > Compare with Git HEAD** (also on the
editor tab menu) open the current code or form text next to the file on disk or
the last committed version, in two synchronised read-only panes with word-level
highlights. `F7` and `Shift+F7` move to the next and previous change. Comparing
never changes the editor or the files. The same view is used by Git Changes,
Local History and Review Changes.

## Git Changes

**View > Git Changes** opens a panel that lists what differs in the project's Git
repository, in three groups:

* **Staged** - HEAD against the index (what the next commit would contain).
* **Unstaged** - the index against the files on disk, including untracked files.
* **Unsaved** - the text in open editors against the file on disk.

Select an entry and choose **Compare Diff** (or double-click) for a side-by-side
view of that pair. **Refresh** re-reads Git status and the open editors; the panel
also refreshes by itself when it is visible. Git runs in the background, so the
IDE does not wait for it.

**Stage Selected** stages the on-disk copy of the selected Unstaged files and
**Unstage Selected** removes the selected Staged files from the index; the files
on disk are never touched. Staging never saves an editor: if a staged file has
unsaved edits, the status line says that only the on-disk copy was staged. Save
first to stage the edits. A staged rename is unstaged on both of its paths.

NimRAD refuses an operation instead of risking your work:

* Unstaging a new file whose only copy is in the index because it is missing on
  disk (including the new side of a staged rename). Restore the file first.
* A path that has become a folder, or a folder that has become a file, or a
  parent path that is a tracked file. Resolve it in Git.
* Submodules. Their changes are not supported; use Git directly.
* A repository that changed since the last refresh (HEAD, location or `.git`
  redirect). Refresh and try again.

Index changes may take up to a minute. If one fails because `.git/index.lock`
exists, another Git command may still be running; if none is, delete that file
yourself and retry. NimRAD never deletes it.

## Recovery and local history

NimRAD keeps two kinds of copies of your work, both outside the project folder
(in `recovery/` and `history/` next to `settings.json`, one folder per project
file, readable by you only):

* **Recovery of unsaved work.** While a unit has unsaved changes, its text (and,
  for a changed form, the form file's text) is copied about 2 seconds after you
  stop typing, and at least every 30 seconds while you keep typing; only when
  it changed since the last copy. Saving, choosing **Don't Save**, closing an
  unchanged tab and quitting normally delete the copies. Read-only tabs (files
  outside the project, history versions) are never copied.
* **Recover Unsaved Changes.** If NimRAD stopped unexpectedly (a crash, a kill,
  a power loss), opening the project again lists the units with leftover
  copies, the time of each copy and whether the file on disk is unchanged
  since editing began or was changed since. **Restore** opens the unit with the
  recovered text as unsaved changes (Undo goes back to the file; the file is not
  touched; a form's recovered text opens in its text view, Alt+F12).
  **Save as Copy...** writes it beside the original as
  `<unit>.recovered.nim` (and `.nif`). **Discard** deletes the copy. Closing the
  dialog keeps the remaining copies for the next time the project opens; they
  stay until you restore or discard them, even if you edit the unit meanwhile.
  Restore needs the unit to still have the file the copy was taken of and no
  other unsaved changes (otherwise use Save as Copy). Save as Copy never writes over the unit's own
  files or a file open in an editor, and asks before replacing another file.
  Two NimRAD windows on the same project each keep their own copies; the other
  window's copies are not offered while it runs.
* **Local history.** Every save also keeps the saved file as a version (a save
  identical to the newest version is not kept again). **File > Local History...**
  (or right-click a tab) lists the versions of the current unit, newest first:
  **Open** shows a version in a read-only tab, **Restore** puts it into the
  editor as one undo step (unsaved), **Save as Copy...** writes it beside the
  original as `<unit>.<date-time>.nim` (with the file's own extension). Renaming a unit (File > Save As) or the
  project (Save Project As) takes its history along (after Save Project As the
  versions from before are still listed), and recovery copies kept under the
  old name are still offered; a new unit with an old name starts with an empty
  history.
* **Limits.** At most 50 versions per file, none older than 30 days and at most
  50 MB per project; the oldest go first. The cleanup runs in the background
  when a project opens.
* **Options.** **Tools > Options > Recovery & History** turns either one off,
  changes the three limits and has **Clear History for This Project**. With both
  off nothing is written. Saved in `settings.json` as `recoveryEnabled`,
  `historyEnabled`, `historyMaxVersions`, `historyMaxDays` and `historyMaxMB`.

### Undo branches

An edit after Undo normally throws away what you had undone. NimRAD keeps that
text as a branch instead. **Edit > Undo Branches...** (also in the Command
Palette) lists the branches of the current code editor, newest first: when it
was abandoned, its number of lines, what restoring it would change
(`+3 -2 lines`) and whether it was the saved version of the file.

* **Preview** opens the same side-by-side comparison as Compare with Saved: the
  branch on the left, the editor on the right. Nothing is changed.
* **Restore** puts the branch's text into the editor as one undo step (unsaved).
  Bookmarks and markers follow their lines. Undo brings back the text you had
  before, and the steps you could still redo become a branch of their own, so
  switching back and forth loses nothing.

Restore is refused, and Preview stays available, for a branch that holds a
change to several files (a rename or Replace in Files that Undo took back in the
other files too): putting it back in one file would replay only part of it. It
is also refused while such a change made after the branch is still applied;
undo that change first. A branch holds the whole text, so it stays usable after
the older undo steps are trimmed.

At most 10 branches and 8 MB of text are kept per editor, the oldest first, and
a text over 4 MB is not kept. Branches live as long as the tab: closing the file,
loading it again (a reload that has to replace the whole text) or quitting
drops them, and they are never written to recovery copies or local history.
Forms in the designer and read-only files have none.

## Terminal

Open the Terminal with `Shift+Alt+T`. Enter a command in the bottom bar and
press `Enter` or click **Run**. The folder above the input shows where the
command will run. Both actions clear the input when the command starts.
Unsent commands stay in memory with their project until you quit. Switching
projects restores that project's draft without running it.

On Linux and macOS, try `sh`
for an interactive shell, `nim secret` or `python3` for a REPL, or a full-screen
tool such as `less`, `htop` or `vim`. The terminal follows the panel size.
Windows keeps the read-only command log.

Each command runs in a new shell, so the terminal handles a plain `cd` itself:
`cd ..`, `cd src` or `cd ~/work` changes the folder for the next commands
(shown as `[in <folder>]`), and `cd` alone goes back to the project folder.
Opening another project starts in its folder again. A `cd` combined with
other commands, such as `cd src && make`, runs in the shell as usual.

Text typed right after a command ends goes to the command bar, even while
the terminal still shows the program's last output.

While a program runs, type directly in the terminal. `Ctrl+C` goes to the
program. Drag to select text, use `Ctrl+Shift+C` to copy and `Ctrl+Shift+V`
to paste. Scroll with the wheel or `Shift+PageUp` and `Shift+PageDown`.
Exit the program or click **Stop** to return to the command bar. NimRAD's
history covers commands entered in the bar. Shells and REPLs can keep
their own histories.

### Keys and shortcuts while a program runs

While a program runs and the terminal has the focus, a key that a terminal can
send (`Ctrl+letter`, `F1`-`F12`, arrows and so on) goes to the program even
when it is also an IDE shortcut, so `Ctrl+W`, `F9` or `F10` work in `vim` or
`htop`. Other keys, such as `Alt+letter` and `Ctrl+1`, stay with the IDE.

To give the program all of them, check **All Keys Go to the Program** in the
terminal's right-click menu (also in the Command Palette and Keyboard Shortcuts,
where it can get a shortcut; saved in `settings.json` as `terminalKeys`, which is
`"shared"` or `"program"`). The line above the input then says so. `Alt+letter`
is sent with the `ESC` prefix, and these stay with the IDE:

* `F6` / `Shift+F6` (your **Next Panel** / **Previous Panel** keys): the way out
  of the terminal.
* `Ctrl+Shift+C` / `Ctrl+Shift+V` (also `Shift+Insert`): copy and paste.
* `Shift+PageUp` / `Shift+PageDown`: scrollback.
* The shortcuts of this option and of **Send Next Key to the Program**.

With no program running, or the focus elsewhere, all shortcuts work as usual.
The window manager and the desktop may take some keys before NimRAD sees them.

**Send Next Key to the Program** (`Shift+Ctrl+Q`) passes just the next key press
to the program as it is, also `F6`, `Ctrl+Shift+C` or an IDE shortcut, and
focuses the terminal. It ends after one key, when the terminal loses the focus or
when the program ends. A terminal cannot tell `Ctrl+Shift+C` from `Ctrl+C`, so
that is what the program receives. Both need the interactive terminal (not
available on Windows).

## Privacy

**Enable AI integration** is a user preference under **Tools > Options > AI**.
It starts off, including when upgrading. Press OK to save your choice. Cancel
leaves it unchanged. Reset Defaults followed by OK turns it off. Other open
windows pick up the choice when activated. Projects cannot enable it.

Enabling the preference starts no agent and sends no data. Every connection asks
first, and suggestions while typing need an approval of their own. The README
describes AI Chat, suggestions, pictures and `/app`. Builds compiled with
`-d:nimradNoAi` omit the checkbox and backend and preserve any previous choice.

Two histories can hold sensitive text, so recording is a setting of its own,
separate from whether the list is shown (**Tools > Options > Privacy**; both on
by default, saved in `settings.json` as `recordTerminalHistory`,
`recordClipboardHistory` and `clipboardMaxBytes`, and still off after a restart):

* **Terminal commands** are saved per project in `~/.config/nimrad/history/`,
  outside the project folder, even while the History list is hidden. On POSIX,
  the history folder and saved files are restricted to their owner. Clearing
  all histories reports deleted projects and any failures separately. With
  recording off nothing new is remembered or written, shown or not. A command
  typed with a **leading space** is private: it runs but is never recorded (the
  bash `HISTCONTROL=ignorespace` convention). The command still appears in
  terminal output.
* **Clipboard texts** are kept in memory only, even while the Clipboard History
  is hidden. With recording off nothing new is remembered. A text larger than the
  byte limit (64 KiB by default, 1 KiB to 16 MiB in KiB steps in the dialog) is
  never recorded.
* **Clear:** **Tools > Clear Terminal History** forgets the commands of the open
  project and deletes their saved file; **Tools > Clear Terminal History of All
  Projects** (after a confirmation) does so for every project; **Tools > Clear
  Clipboard History**
  empties the clipboard list. The right-click menus of the two lists (**Clear
  History**, **Clear All**) do the same. Turning recording off does not erase
  what was already recorded: clear it as well.

## Themes

**View > Dark Theme** switches the whole IDE. It is remembered.

![The IDE in the dark theme](images/ide-dark.png)

## Platform notes

Linux is what NimRAD is built and tested on. Windows and macOS are experimental
(CI builds the IDE and runs the tests there, allowed to fail).

* **Windows**: install SDL3, SDL3_ttf and SDL3_image from the official release
  zips of [libsdl-org](https://github.com/libsdl-org) and put the DLLs next to
  `nimrad.exe` (and, for the programs you build, next to them or on `PATH`). Do
  not use MSYS2's `mingw-w64-x86_64-sdl3`: its `SDL_IOFromFile` fails for every
  path, so pictures and fonts cannot be loaded. `nim` is found on `PATH` as
  `nim.exe`; the built program is `<name>.exe`.
* **macOS**: `brew install sdl3 sdl3_ttf sdl3_image`. dyld does not find
  Homebrew's libraries by bare name, so SDL is linked at build time: NimRAD
  itself and every project it builds get `--dynlibOverride` and `--passL` flags
  (one definition, `src/ide/sdllink.nim`), and a new project's `nim.cfg` carries
  the same flags in an `@if macosx` block so a plain `nim c` works too. Add that
  block by hand to older projects when you build them outside NimRAD. A project
  in `/var/...` is reported by the compiler as `/private/var/...`; messages are
  matched to units by real path, and unit paths are stored in that canonical form.
* **Everywhere**: project files store `/` in paths. Native file dialogs,
  clipboard, HiDPI and docking popups are not verified on Windows and macOS.
  Headless runs (the tests, `scripts/docshots.nim`) use SDL's `offscreen` video
  driver; on macOS use `SDL_VIDEO_DRIVER=dummy`.

## Keyboard shortcuts

Open **Help > Keyboard Shortcuts** to search current bindings. Select a
command to see its ID in the footer. Choose **Edit JSON**, edit the object,
then **Save** to apply it immediately. **Reset** replaces the draft with
`{}`. Save that draft to restore the defaults. **Reload** reads external
changes to `keybindings.json` beside your user `settings.json`.

```json
{
  "aSave": ["Primary+S", "F5"],
  "aRun": "Alternate+F6",
  "aFindUsages": null
}
```

IDs are case-sensitive. A string assigns one shortcut. An array replaces
all shortcuts, with the first shown in menus. Use `null` to unbind a command
or omit it to keep its defaults. To swap two keys, edit both commands before
saving. Primary and Control both mean Ctrl (also Command on macOS).
Alternate means Alt. Use Ctrl or Alt unless the key is F1 through F12.

Duplicate IDs, conflicting shortcuts and invalid keys leave the active
profile unchanged. At startup a bad profile leaves defaults active.
Editor gestures, chords and control-specific navigation remain local to
their controls. The editor also accepts `Ctrl+Y` and `Ctrl+Shift+Y` for Redo
with the factory bindings. Moving or unbinding Redo disables both aliases.
The table below shows the factory shortcuts.

| Keys | Command |
|---|---|
| `Ctrl+F11` | Open project or file |
| `Ctrl+S` / `Shift+Ctrl+S` | Save / Save All |
| `Ctrl+W` | Close the current unit |
| `Ctrl+Z` / `Shift+Ctrl+Z` | Undo / Redo |
| `Ctrl+X` `Ctrl+C` `Ctrl+V` | Cut, Copy, Paste |
| `Ctrl+Del` | Delete the selection |
| `Ctrl+A` | Select All |
| `Ctrl+F` / `Ctrl+H` / `F3` | Find / Replace / Find Next |
| `Ctrl+P` / `Shift+Ctrl+P` | Quick Open / Command Palette |
| `Ctrl+E` | Recent Files |
| `Shift+Ctrl+O` | Go to Symbol in File (`#`) |
| `Alt+G` | Go to Line |
| `Ctrl+Alt+G` / `Ctrl+Click` | Go to Definition (LSP / nimnav / nimsuggest / local) |
| `Shift+F7` / `Alt+F7` | Find Usages / References |
| `F7` / `Shift+F7` | Next / previous change in a side-by-side comparison |
| `F2` | Rename Symbol |
| `Shift+Ctrl+V` | Introduce Variable |
| `Shift+Ctrl+M` | Extract Proc |
| `Alt+Left` / `Alt+Right` | Navigate Back / Forward |
| `F6` / `Shift+F6` | Next / previous visible workspace panel |
| `Ctrl+F6` | Keyboard Hints: jump by typing a label (with `Shift`: copy) |
| `Shift+Ctrl+F12` | Maximize Editor / Focus Mode |
| `Ctrl+\` | Split Form & Code View (also on the **Design \| Split \| Code** toolbar switch) |
| `Shift+Alt+T` | Show or hide the integrated Terminal |
| `Shift+Ctrl+Q` | Send the next key to the program in the Terminal |
| `Alt+1` .. `Alt+9` | Paste row 1-9 of the Clipboard History (while it is shown); double-click or `Enter` pastes the selected row |
| `Ctrl+D` / `Shift+Ctrl+L` / `Alt+Click` | Multi-cursor: select next occurrence / split selection / add caret |
| `Shift+Ctrl+D` / `Shift+Ctrl+K` | Duplicate line / delete line |
| `Ctrl+/` | Toggle line comment |
| `Ctrl+K`, then `Ctrl+C` / `Ctrl+U` / `Ctrl+0` / `Ctrl+J` | Comment / uncomment lines, fold all, unfold all |
| `Ctrl+K`, then `Ctrl+K` / `Ctrl+I` | With AI enabled: AI commands for the code / suggest code at the caret |
| `Ctrl+K` in the designer | With AI enabled: AI Design commands for the selected controls |
| `Ctrl+.` | Quick Fix of a compiler message (add a missing import, correct a name) |
| `Shift+Ctrl+A` | Find Unit: add the import of the identifier at the caret |
| `F12` | Toggle Form / Unit |
| `Alt+F12` | Toggle Form / Text: the text of the form file (Delphi's View as Text) |
| `F11` | Show or hide the Object Inspector |
| `Ctrl+Alt+P` | Show or hide the Project Manager |
| `Ctrl+Alt+C` | Search the component palette |
| `Shift+Alt+F11` | Show or hide the Object TreeView |
| `Alt+0` | Show or hide Messages |
| `Ctrl+F12` | View Units... |
| `Shift+F12` | View Forms... |
| `Shift+F11` | Add to Project |
| `Shift+Ctrl+F11` | Project Options |
| `Shift+Ctrl+0..9` / `Ctrl+0..9` | Set or remove / go to bookmark 0..9 |
| `Shift+Ctrl+F` | Find in Files |
| `Shift+Ctrl+H` | Replace in Files |
| `Ctrl+Space` | Complete Code |
| `Ctrl+J` | Insert Template |
| `Shift+Ctrl+Space` | Parameter Hints |
| `Shift+Alt+F` | Format Unit (`nimpretty` / `nph`) |
| `Ctrl+F9` | Compile |
| `Shift+F9` | Build (compile everything again) |
| `F9` | Run |
| `Shift+Ctrl+F9` | Rerun Last |
| `Ctrl+F2` | Program Reset |
| `F8` / `Ctrl+Alt+Down` | Next compiler message |
| `Alt+F4` | Exit |

> **Tip:** Open **Help > Keyboard Shortcuts...** (or `Shift+Ctrl+P` → `Keyboard Shortcuts`) for a live-searchable list of all shortcuts. Every major panel — Code Editor, Editor Tabs, Form Designer, Object TreeView, Project Manager, Messages, Output, Terminal, To-Do List, and Code Explorer — also has a right-click context menu, and clicking `Ln:Col` in the status bar opens **Go to Line**.
>
> **Clipboard History:** the system clipboard holds one text; this window keeps the last 30, filled even while it is hidden. A row shows its first non-blank line (blanks squeezed, cut at 120 characters) and `(+N lines)`; rows 1-9 are numbered. A click or the arrow keys select a row and show its full text in the preview on the right (read-only, in the editor font and colours; you can select and copy a part of it). Double-click a row, press `Enter` or use right-click > **Paste** to insert it at the caret (or into the selected container of the form designer) as one undo step, without changing the clipboard, so the list does not reorder; `Alt+1`..`Alt+9` do the same for rows 1-9 while the window is shown. `Delete` or **Remove** forgets a row, **Copy** puts a row back on the clipboard (it moves to the top), **Clear All** empties the list. When a new text arrives, the selection stays on the same entry. In a panel narrower than 420 px the preview is hidden. Controls copied in the designer show as `[2 controls] Button1, Edit1`. The list is kept in memory only and never saved, because clipboards often hold passwords. Texts larger than the byte limit (64 KiB by default) are not recorded at all; change it in **Tools > Options > Privacy**, which also switches recording of Terminal commands and clipboard texts on or off, independently of whether the lists are shown (see *Privacy* above).
>
> **Terminal history:** `Up` / `Down` in the input line walk through recent commands. The **History (N)** button of the Terminal (or **View > Terminal History**) shows or hides a list of them (hidden at first; newest first, kept per project outside the project folder). Click one to edit it in the input line, double-click or press `Enter` to run it, `Delete` or right-click to remove it. A command typed with a leading space is **private**: it runs but is never remembered (the bash `HISTCONTROL=ignorespace` convention).

## Files the IDE keeps

`~/.config/nimrad/settings.json` (`$XDG_CONFIG_HOME` is honoured) holds the
recent projects, the theme, the editor options (font, size, tab width, spaces, line numbers), the compiler to run, whether
hints are shown and the docking layouts (folder workspaces have one of their own). For each folder
opened without a `.nimproj` it also keeps the main file, build profiles, run arguments and open tabs. `folderTrust` holds your answers to the question whether you trust a folder. If the file cannot be read, or another NimRAD window is writing it for long, a save fails with a note in the status bar and is tried again with the next change. Single-instance project lock files live
under `~/.config/nimrad/locks/` (hashed by project path, so project folders stay
clean). (Before the rename to NimRAD, version
0.2.0, the program was called nimvcl-ide and its folder was `nimvcl-ide`; the
folder is moved to `nimrad` the first time NimRAD starts, and only when `nimrad`
does not exist yet.)

Projects created by earlier versions have `# nimvcl-ide: ...` markers in their
`.nim` files (`# nimvcl-ide: imports begin`, ... and the `import nimvcl   #
nimvcl-ide: all` tag of "Import all of nimvcl"). They keep working: NimRAD still
recognises the old markers and edits those blocks in place, keeping the old
spelling. Blocks and files NimRAD creates itself use `# nimrad: ...`.

## Screenshots and tests

`scripts/docshots.nim` runs a scripted session (new application, a Button and
a Label, the handler, compile, dark theme) through simulated mouse and keyboard
events and saves a PNG after every step; it makes the pictures of these
documents. It is not part of the `nimrad` program. Run it headless:

```sh
SDL_VIDEO_DRIVER=offscreen SDL_RENDER_DRIVER=software nim c -r scripts/docshots.nim docs/images
```

`scripts/test.sh` runs the whole suite (also headless); `tests/tide.nim` is the
same session as an automated test, followed by a smoke run of the built program.

## Known limits

* The designer and the palette only know nimvcl's own classes; a form that uses a
  component class of yours compiles and runs, and its imports are kept, but it
  opens in the code view.
* Save As keeps the form type (`Form2`) of a renamed form unit; rename the type
  in the code by hand if you want.
* The IDE only edits the program file between its markers; a project whose
  program has no markers (an older one) needs its imports added by hand.
* The Output tab shows a line of the program when it is complete; text
  without a newline at the end appears when the program ends.
* The expansion state of TreeView nodes is not stored in the form; expand them
  in code.
* A few properties are code only, such as `ToolButton.glyph` and
  `CodeEdit`'s highlighter.
* Cut, copy and paste in the form designer use the clipboard as text, so they
  also work between two IDE windows.

## Linux accessibility preview

Start with `NIMRAD_ATSPI=1 nimrad` to publish visible windows to the Linux
accessibility bus. This is optional. Other accessibility clients can read
control names and values and invoke supported actions. Terminal drafts,
terminal history and the clipboard history panel are excluded. Full code
editor text navigation and speech feedback are still unverified. Leave
the variable unset to disable publishing.
