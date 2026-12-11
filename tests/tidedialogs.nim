import std/[unittest, os, strutils, sequtils]
import nimvcl
import ide/[actions, idedialogs]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

Application.init()

proc clickControl(f: Form, c: Control) =
  let p = c.clientToForm(pointF(c.width / 2, c.height / 2))
  Application.dispatch(PlatformEvent(kind: ekMouseMove, windowId: f.win.id, x: p.x, y: p.y))
  Application.dispatch(PlatformEvent(kind: ekMouseDown, windowId: f.win.id, x: p.x, y: p.y,
                                     button: mbLeft, clicks: 1))
  Application.dispatch(PlatformEvent(kind: ekMouseUp, windowId: f.win.id, x: p.x, y: p.y,
                                     button: mbLeft, clicks: 1))
  Application.processMessages(0)

suite "idedialogs":
  test "askColorDefault preset swatches produce distinct hex colors":
    let prevLoop = modalLoopProc
    var swatchIndex = 0
    var seenHexes: seq[string]
    modalLoopProc = proc(f: Form) =
      f.syncMetrics()
      discard f.paintIfDirty()
      var swatches: seq[Panel]
      var hexEdit: Edit
      for c in f.children:
        if c of Panel and c.width == 24'f32 and c.height == 24'f32:
          swatches.add Panel(c)
        elif c of Edit:
          hexEdit = Edit(c)
      check swatches.len >= 2
      check hexEdit != nil
      clickControl(f, swatches[swatchIndex])
      seenHexes.add hexEdit.text
      f.modalResult = mrOk
    try:
      var chosen1, chosen2: Color
      swatchIndex = 0
      check askColorDefault(rgb(0, 0, 0), chosen1)
      swatchIndex = 1
      check askColorDefault(rgb(0, 0, 0), chosen2)
      check seenHexes.len == 2
      check seenHexes[0].toLowerAscii != seenHexes[1].toLowerAscii
      check chosen1.toHex.toLowerAscii == seenHexes[0].toLowerAscii
      check chosen2.toHex.toLowerAscii == seenHexes[1].toLowerAscii
      check chosen1 != chosen2
    finally:
      modalLoopProc = prevLoop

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
