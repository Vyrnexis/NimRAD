import std/[unittest, os, strutils]
import nimvcl
import ide/idedialogs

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
