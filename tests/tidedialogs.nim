import std/[unittest, os, strutils, sequtils]
import nimvcl
import ide/[actions, idedialogs]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

Application.init()

suite "idedialogs":
  test "gutter picker applies a preset only on OK":
    let prevLoop = modalLoopProc
    defer: modalLoopProc = prevLoop
    var accept = false
    let initial = rgb(11, 22, 33)
    modalLoopProc = proc(f: Form) =
      f.syncMetrics()
      discard f.paintIfDirty()
      let picker = ColorDialogForm(f).picker
      check not picker.showAlpha
      check picker.selectedColor == initial
      picker.swatches.pickIndex(0)
      check picker.selectedColor == DefaultColorPresets[0]
      picker.swatches.pickIndex(1)
      f.modalResult = if accept: mrOk else: mrCancel
    var chosen = clBlack
    check not askColorDefault(initial, chosen)
    check chosen == clBlack
    accept = true
    chosen = initial
    check askColorDefault(chosen, chosen)
    check chosen == DefaultColorPresets[1]

  test "shortcutEntries covers IDE actions, bookmarks collapsed, and editor bindings":
    let entries = shortcutEntries()
    check entries.len > 30
    check entries.anyIt(it.key == "Ctrl+P" and "Quick Open" in it.command)
    check entries.anyIt(it.key == "Ctrl+\\" and "Split" in it.command)
    check entries.anyIt(it.key == "Ctrl+D" and "Occurrence" in it.command)
    check entries.anyIt(it.key == "Ctrl+Click")
    # Bookmarks are collapsed into 2 entries instead of 20
    check entries.countIt(it.category == "Bookmarks") == 2

  test "showKeybindsDialog populates and filters shortcuts live":
    let prevLoop = modalLoopProc
    var totalCount = 0
    var filteredCount = 0
    modalLoopProc = proc(f: Form) =
      f.syncMetrics()
      discard f.paintIfDirty()
      var filterEdit: Edit
      var lv: ListView
      for c in f.children:
        if c of ListView: lv = ListView(c)
        elif c of Panel:
          for sub in Panel(c).children:
            if sub of Edit: filterEdit = Edit(sub)
      check filterEdit != nil
      check lv != nil
      totalCount = lv.items.count
      filterEdit.text = "Split"
      filteredCount = lv.items.count
      f.modalResult = mrCancel
    try:
      showKeybindsDialog(nil)
      check totalCount > 30
      check filteredCount > 0 and filteredCount < totalCount
    finally:
      modalLoopProc = prevLoop
