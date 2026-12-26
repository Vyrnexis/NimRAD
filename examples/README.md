# NimRAD Examples

Self-contained `.nimproj` + `.nif` projects that you can open directly in NimRAD (**File > Open...**) to explore the Form Designer, Object Inspector and the `.nif` form format.

| Example | Highlights |
|---|---|
| [theme-studio](theme-studio/theme_studio.nimproj) | `GridPanel` cell & span layout, `ColorPicker`, `ColorSwatchGrid`, `ColorDialog`, `FontDialog`, `StatusBar.autoHint`, and per-instance `loadForm` `var` fields |
| [mini-code-diff](mini-code-diff/mini_code_diff.nimproj) | `MainMenu` + `ToolBar` driven by `ActionList`, `PageControl`, `CodeEdit` linked to a standalone `FindBar` (`FindBar.editor`), `DiffView`, and `OpenDialog`/`SaveDialog` with `filterItems` |
| [contact-book](contact-book/contact_book.nimproj) | Data binding without copying code: a `DataSource` feeds a `ListView` (`dataFields`) and the fields (`dataSource` + `dataField`); `Validator`, `MaskEdit`, `DateEdit`, `SearchEdit`, `TaskDialog`, `Notifier`, and `FormStorage`, which remembers the window and the splitter |
| [tray-pomodoro](tray-pomodoro/tray_pomodoro.nimproj) | Non-visual component tiles wired in `.nif`: `TrayIcon` linked to an embedded `ImageList` (`images` + `imageIndex`) and `PopupMenu` (`popupMenu`), plus `Timer`, `ProgressBar` and `ToggleSwitch` |

## Running from the command line

Each example has a `nim.cfg` pointing at the `nimvcl/src` checkout next to the NimRAD folder:

```sh
nim c -r examples/theme-studio/theme_studio.nim
nim c -r examples/mini-code-diff/mini_code_diff.nim
nim c -r examples/contact-book/contact_book.nim
nim c -r examples/tray-pomodoro/tray_pomodoro.nim
```

Pass `--smoke` to show the form, paint one frame and exit (useful for headless checks with `SDL_VIDEO_DRIVER=offscreen SDL_RENDER_DRIVER=software`).
