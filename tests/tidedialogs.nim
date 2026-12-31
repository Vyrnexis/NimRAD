import std/[unittest, os, strutils, sequtils]
import nimvcl
import ide/[actions, idedialogs, ideform, ideconfig]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

Application.init()
Application.reraiseErrors = true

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
      proc tap(k: Key) =
        for kind in [ekKeyDown, ekKeyUp]:
          Application.dispatch(PlatformEvent(kind: kind, windowId: f.win.id, key: k))
      f.activeControl = files
      tap(keyTab)
      check f.activeControl == Control(split)
      let width = files.width
      tap(keyRight)
      check files.width == width + SplitterKeyStep
      tap(keyEscape)                              # takes the move back, stays open
      check files.width == width and f.modalResult == mrNone
      tap(keyEscape)
      check f.modalResult == mrCancel
      f.modalResult = mrNone
      f.activeControl = files
      tap(keyEscape)
      check f.modalResult == mrCancel
      f.modalResult = mrOk
    check reviewChangesDefault(review)
    review.warning = "Unresolved references. " & repeat("The language server is not ready to prove every reference in this file. ", 8)
    check not reviewChangesDefault(review)

  test "Options shows all categories, wraps help text and focuses the active page":
    proc findOptionsParts(f: Form): tuple[cats: ListBox, pc: PageControl] =
      for c in f.children:
        if c of ListBox: result.cats = ListBox(c)
        elif c of PageControl: result.pc = PageControl(c)

    proc checkWrappedLabels(container: Container, viewportW: float32, pageIdx: int) =
      for c in container.children:
        if c of Label:
          let lbl = Label(c)
          if lbl.wordWrap and lbl.caption.len > 0:
            let pref = lbl.preferredSize
            check lbl.height >= pref.h - 0.5'f32
            check lbl.left + lbl.width <= viewportW + 0.5'f32
            for other in container.children:
              if other == c or not other.visible: continue
              let horizOverlap = lbl.left < other.left + other.width and
                                 lbl.left + lbl.width > other.left
              let vertOverlap = lbl.top < other.top + other.height and
                                lbl.top + lbl.height > other.top
              if horizOverlap and vertOverlap:
                checkpoint("Overlap on page " & $pageIdx & ": label='" & lbl.caption &
                           "' vs other='" & other.caption & "'")
                check false
        elif c of Container:
          let subW = if c of GroupBox: c.width else: viewportW
          checkWrappedLabels(Container(c), subW, pageIdx)

    proc verifyOptions(enlarged: bool) =
      let prevTheme = currentTheme()
      let prevLoop = modalLoopProc
      defer:
        setTheme(prevTheme)
        modalLoopProc = prevLoop

      if enlarged:
        let big = themeLight()
        big.font = font(DefaultFamily, 20'f32)
        setTheme(big)

      var o = defaultEditorOptions()
      var sawPages = false

      modalLoopProc = proc(f: Form) =
        f.syncMetrics()
        discard f.paintIfDirty()
        let (cats, pc) = findOptionsParts(f)
        check cats != nil
        check pc != nil
        check pc.pageCount == (when defined(nimradNoAi): 6 else: 7)
        check not pc.showTabs
        check cats.items.count == (when defined(nimradNoAi): 6 else: 7)
        check cats.itemIndex == OptionsPageToolchain
        check pc.activePageIndex == OptionsPageToolchain

        # Every category row is discoverable at once without scrolling.
        check float32(cats.items.count) * cats.itemHeight <= cats.viewport.h + 1'f32
        var maxCatW = 0'f32
        for i in 0 ..< cats.items.count:
          maxCatW = max(maxCatW, cats.measure(cats.items[i], cats.font).w)
        check cats.viewport.w >= maxCatW + 8'f32

        # Direct open to Toolchain focuses Nim compiler Edit first.
        check f.activeControl != nil
        check f.activeControl of Edit
        check pc.activePage.isAncestorOf(f.activeControl)
        let firstField = f.activeControl

        # Tab walks through the page, footer buttons, category list and wraps back.
        var visited = @[f.activeControl]
        var sawCats = false
        for _ in 0 ..< 20:
          Application.dispatch(PlatformEvent(kind: ekKeyDown, windowId: f.win.id, key: keyTab))
          discard f.paintIfDirty()
          check f.activeControl != nil
          if f.activeControl == Control(cats): sawCats = true
          if f.activeControl == firstField: break
          visited.add f.activeControl
        check sawCats
        check f.activeControl == firstField
        check visited.len >= 7

        # Check every page's wrapped help text (especially Privacy & Syntax Colors)
        # and verify page changes focus the new page's first field.
        for p in 0 ..< pc.pageCount:
          pc.activePageIndex = p
          f.syncMetrics()
          discard f.paintIfDirty()
          check cats.itemIndex == p
          check f.activeControl != nil
          check pc.activePage.isAncestorOf(f.activeControl)
          for ch in pc.activePage.children:
            if ch of ScrollBox:
              let sb = ScrollBox(ch)
              checkWrappedLabels(sb, sb.viewport.w + 1'f32, p)
              if p == OptionsPageColors:
                var foundColorNote = false
                for c in sb.children:
                  if c of Label and "Reset Token" in c.caption:
                    foundColorNote = true
                    check Label(c).wordWrap
                check foundColorNote
              elif p == OptionsPagePrivacy:
                var foundPrivacyNote = false
                for c in sb.children:
                  if c of Label and "Hiding a list" in c.caption:
                    foundPrivacyNote = true
                    check Label(c).wordWrap
                check foundPrivacyNote

        # Arrow keys browse categories without stealing focus from the list;
        # Enter moves focus into the active page's first field.
        pc.activePageIndex = OptionsPageEditor
        cats.setFocus()
        Application.dispatch(PlatformEvent(kind: ekKeyDown, windowId: f.win.id, key: keyDown))
        discard f.paintIfDirty()
        check cats.itemIndex == OptionsPageColors
        check pc.activePageIndex == OptionsPageColors
        check f.activeControl == Control(cats)
        Application.dispatch(PlatformEvent(kind: ekKeyDown, windowId: f.win.id, key: keyDown))
        discard f.paintIfDirty()
        check cats.itemIndex == OptionsPageLsp
        check pc.activePageIndex == OptionsPageLsp
        check f.activeControl == Control(cats)
        Application.dispatch(PlatformEvent(kind: ekKeyDown, windowId: f.win.id, key: keyEnter))
        discard f.paintIfDirty()
        check f.activeControl != nil
        check pc.activePage.isAncestorOf(f.activeControl)

        # Ctrl+Tab cycles to the next page and focuses its first field (Toolchain).
        Application.dispatch(PlatformEvent(kind: ekKeyDown, windowId: f.win.id,
                                             key: keyTab, shift: {ssCtrl}))
        discard f.paintIfDirty()
        check pc.activePageIndex == OptionsPageToolchain
        check cats.itemIndex == OptionsPageToolchain
        check f.activeControl of Edit
        check pc.activePage.isAncestorOf(f.activeControl)

        sawPages = true
        f.modalResult = mrCancel

      check not askEditorOptionsDefault(o, OptionsPageToolchain)
      check sawPages

    verifyOptions(enlarged = false)
    verifyOptions(enlarged = true)

  test "Options preserves OK/Cancel edits and returns directly to each page's first field":
    let prevLoop = modalLoopProc
    defer: modalLoopProc = prevLoop
    var o = defaultEditorOptions()
    o.nimPath = "nim"
    modalLoopProc = proc(f: Form) =
      f.syncMetrics()
      discard f.paintIfDirty()
      check f.activeControl of Edit
      Edit(f.activeControl).text = "/opt/nim/bin/nim"
      f.modalResult = mrOk
    check askEditorOptionsDefault(o, OptionsPageToolchain)
    check o.nimPath == "/opt/nim/bin/nim"

    modalLoopProc = proc(f: Form) =
      f.syncMetrics()
      discard f.paintIfDirty()
      var pc: PageControl
      for c in f.children:
        if c of PageControl: pc = PageControl(c)
      check pc != nil and pc.activePageIndex == OptionsPagePrivacy
      check f.activeControl of CheckBox
      check "Save Terminal" in f.activeControl.caption
      CheckBox(f.activeControl).checked = false
      f.modalResult = mrCancel
    check not askEditorOptionsDefault(o, OptionsPagePrivacy)
    check o.recordTerminalHistory
