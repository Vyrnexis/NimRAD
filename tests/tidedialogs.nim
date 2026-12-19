import std/[unittest, os, strutils, sequtils]
import nimvcl
import ide/[actions, idedialogs, ideform]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

Application.init()
Application.reraiseDefects = true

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

  test "the multi-file step dialog shows all of its text and keeps Cancel as default":
    let prevLoop = modalLoopProc
    defer: modalLoopProc = prevLoop
    var checked = false
    modalLoopProc = proc(d: Form) =
      d.syncMetrics()
      discard d.paintIfDirty()
      var buttons: seq[Control]
      var text: Label
      for c in d.children:
        if c of Label: text = Label(c)
        elif c of Button: buttons.add c
      check text != nil and text.height >= text.preferredSize.h and text.height > 40
      for b in buttons:
        check b.top >= text.top + text.height and b.top + b.height <= d.height
      check d.activeControl != nil and d.activeControl.caption == "Cancel"
      Application.dispatch(PlatformEvent(kind: ekKeyDown, windowId: d.win.id, key: keyEnter))
      check d.modalResult == mrCancel
      checked = true
    check not askForgetStepDefault("Cannot undo changes: first.nim: file changed on disk\n\n" &
      "The change to 2 files is kept as one step. Resolve the conflict and try again, or " &
      "undo only this file. The other files stay as they are and keep their own history.",
      "Undo Only This File")
    check checked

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

  test "review selects a diff, navigates changes and refuses unsafe approval":
    let prevLoop = modalLoopProc
    defer: modalLoopProc = prevLoop
    var review = ChangeReview(title: "Rename token", files: @[
      ReviewFile(path: "a.nim", current: "a\nb\nc", proposed: "d\nb\nf", changes: 2),
      ReviewFile(path: "b.nim", current: "b", proposed: "x", changes: 1, onDisk: true)])
    modalLoopProc = proc(f: Form) =
      f.syncMetrics()
      discard f.paintIfDirty()
      var files: ListBox
      var split: Splitter
      var view: DiffView
      var apply: Button
      var header: Panel
      var summary = ""
      for c in f.children:
        if c of ListBox: files = ListBox(c)
        elif c of Splitter: split = Splitter(c)
        elif c of DiffView: view = DiffView(c)
        elif c of Panel:
          if c.align == alTop: header = Panel(c)
          for sub in Panel(c).children:
            if sub of Label and sub.caption.startsWith("3 changes"): summary = sub.caption
            if sub of Button and sub.caption.startsWith("Apply"): apply = Button(sub)
      check split != nil and split.align == alLeft and split.neighbour == files
      check apply.margins.right == 8'f32
      check ("saves 1 closed file to disk" in summary) == review.canApply
      check ("Open files stay unsaved" in summary) == review.canApply
      check files.itemIndex == 0
      check view.currentChange == 1 and view.changeCount == 2
      var key = keyF7
      f.onKeyDown(f, key, {})
      check view.currentChange == 2
      key = keyF7
      f.onKeyDown(f, key, {ssShift})
      check view.currentChange == 1
      files.itemIndex = 1
      check view.changeCount == 1 and "b.nim" in view.leftCaption
      check view.comparison.right == @["x"]
      files.itemIndex = 0
      check view.changeCount == 2 and "a.nim" in view.leftCaption
      check apply.caption == "Apply 3 Changes"
      check apply.enabled == review.canApply
      if review.warning.len > 200:
        check header != nil and header.height > 86'f32
      key = keyEscape
      f.onKeyDown(f, key, {})
      check f.modalResult == mrCancel
      f.modalResult = mrOk
    check reviewChangesDefault(review)
    review.warning = "Unresolved references. " & repeat("The language server is not ready to prove every reference in this file. ", 8)
    check not reviewChangesDefault(review)
