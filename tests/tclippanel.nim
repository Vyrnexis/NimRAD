## The Clipboard History: entries (dedupe, cap, labels), the panel, pasting a
## row without touching the system clipboard, and the IDE wiring.
import std/[unittest, os, strutils]
import nimvcl
import ide/[clippanel, mainform, session, actions, uniteditor, terminalpanel, ideconfig]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

Application.init()
let root = expandFilename(getTempDir()) / ("nimrad-clip-" & $getCurrentProcessId())
removeDir root
createDir root

test "a designer clip with CRLF line ends is still a designer clip":
  check clipLabel("(.nif27)\r\n(form :nvclipboard Panel\r\n  (object :Button1 Button)\r\n)\r\n") ==
        "[1 control] Button1"

suite "clip entries":
  test "newest first, a known text moves to the front":
    var e: seq[string]
    for t in ["a", "b", "c", "a"]: addClipEntry(e, t)
    check e == @["a", "c", "b"]
    addClipEntry(e, "")
    check e.len == 3

  test "capped at MaxClipEntries":
    var e: seq[string]
    for i in 1 .. MaxClipEntries + 5: addClipEntry(e, "t" & $i)
    check e.len == MaxClipEntries
    check e[0] == "t" & $(MaxClipEntries + 5)
    check "t1" notin e

  test "labels":
    check clipLabel("hello") == "hello"
    check clipLabel("  \t a \t\t b   c  ") == "a b c"
    check clipLabel("one\ntwo") == "one  (+1 line)"
    check clipLabel("one\ntwo\nthree\n\n") == "one  (+2 lines)"
    check clipLabel("\n\n  first\r\nsecond\r\nthird") == "first  (+2 lines)"
    check clipLabel("") == "(blank)"
    check clipLabel(" \t\n  \n") == "(blank)"

  test "cut at 120 characters without splitting a multibyte character":
    let s = "ä".repeat(150)
    let l = clipLabel(s)
    check l == "ä".repeat(MaxClipLabel)
    check l.len == MaxClipLabel * 2

  test "row numbers":
    check clipRowLabel(0, "x") == "1 x"
    check clipRowLabel(8, "x") == "9 x"
    check clipRowLabel(9, "x") == "- x"

  test "designer clips":
    let clip = "(.nif27)\n(form :nvclipboard Panel\n  (object :Button1 Button)\n  (object :Edit1 Edit))\n"
    check clipLabel(clip) == "[2 controls] Button1, Edit1"
    let one = "(.nif27)\n(form :nvclipboard Panel\n  (object :Panel1 Panel\n    (object :Button1 Button)))\n"
    check clipLabel(one) == "[1 control] Panel1"
    # the retired .nfm text of a clip is plain text now
    check clipLabel("object nvclipboard: Panel\n  object Button1: Button\n  end\nend\n").startsWith("object nvclipboard")

suite "clip panel":
  let host = newForm(nil, 500, 400)
  host.show()
  let cp = newClipPanel(host)
  host.syncMetrics()

  test "rows follow the entries; remove and clear":
    cp.add "a"; cp.add "b"; cp.add "c"; cp.add "a"
    check cp.list.count == 3
    check cp.list.items[0] == "1 a"
    check cp.list.items[2] == "3 b"
    cp.removeAt 1
    check cp.entries == @["a", "b"]
    check cp.list.count == 2
    cp.clearAll()
    check cp.list.count == 0
    check cp.entries.len == 0

  test "the context menu has Paste, Copy, Remove, Clear All":
    let pm = cp.list.popupMenu
    check pm.items.count == 5          # with the separator

suite "clip preview":
  let host = newForm(nil, 800, 400)
  host.show()
  let cp = newClipPanel(host)
  host.syncMetrics()
  var pasted: seq[string]
  cp.onPaste = proc(t: string) = pasted.add t

  test "empty list, empty preview; a selection shows the full text":
    check cp.preview.text == ""
    check cp.preview.readOnly
    check not cp.preview.showLineNumbers
    check not cp.preview.showMinimap
    cp.add "first"
    cp.add "line1\nline2\nline3"
    cp.list.itemIndex = 0
    check cp.preview.text == "line1\nline2\nline3"
    cp.list.itemIndex = 1
    check cp.preview.text == "first"
    check cp.preview.topLine == 0

  test "a click selects and previews without pasting":
    pasted.setLen 0
    cp.list.itemIndex = 0
    check cp.list.onMouseUp == nil        # a click has no paste handler any more
    check pasted.len == 0
    check cp.preview.text == "line1\nline2\nline3"

  test "double click and Enter paste the selected row":
    pasted.setLen 0
    cp.list.itemIndex = 1
    cp.list.onDblClick(cp.list)
    check pasted == @["first"]
    var k = keyEnter
    cp.list.onKeyDown(cp.list, k, {})
    check pasted == @["first", "first"]

  test "the selection stays on its entry when a new one arrives":
    cp.list.itemIndex = 1                 # "first"
    cp.add "newest"
    check cp.entries[0] == "newest"
    check cp.list.itemIndex == 2
    check cp.preview.text == "first"
    cp.add "first"                        # moves to the top: the selection follows it
    check cp.list.itemIndex == 0
    check cp.preview.text == "first"

  test "a removed selection clears or moves the preview":
    cp.list.itemIndex = 0
    cp.removeAt 0
    check cp.list.itemIndex == 0
    check cp.preview.text == cp.entries[0]
    cp.clearAll()
    check cp.preview.text == ""

  test "designer clips preview without a highlighter":
    cp.add "(.nif27)\n(form :nvclipboard Panel\n  (object :Button1 Button))\n"
    cp.list.itemIndex = 0
    check cp.preview.highlighter == nil
    cp.add "var x = 1"
    cp.list.itemIndex = 0
    check cp.preview.highlighter != nil

  test "a text over the byte limit is not recorded":
    let big = newClipPanel(host)
    check big.maxBytes == DefaultMaxClipBytes and DefaultMaxClipBytes == 64 * 1024
    big.maxBytes = 10
    big.add "0123456789"            # exactly the limit: kept
    big.add "0123456789X"           # one byte over: dropped
    big.add "\xC3\xA9\xC3\xA9\xC3\xA9\xC3\xA9\xC3\xA9\xC3\xA9"   # 12 bytes, 6 characters: bytes count
    check big.entries == @["0123456789"]
    big.maxBytes = 11
    big.add "0123456789X"
    check big.entries == @["0123456789X", "0123456789"]

  test "a narrow panel hides the preview and the splitter":
    check cp.preview.visible
    cp.root.width = 300                   # the resize event runs the layout rule
    check not cp.preview.visible
    check not cp.splitter.visible
    check cp.list.align == alClient
    cp.root.width = 800
    check cp.preview.visible
    check cp.splitter.visible
    check cp.list.align == alLeft

suite "IDE wiring":
  let ide = newIdeForm(settingsFile = root / "settings.json")
  ide.showWindow(1360, 860)
  ide.askSave = proc(unitName: string): SaveChoice = scDiscard
  doAssert ide.newApplication(root / "Proj", "Proj")
  let ed = ide.openUnit("unit1")
  doAssert ed != nil

  test "Application.clipboard feeds the list (panel hidden)":
    check ide.pnlClipboard.state == dpHidden
    Application.clipboard = "from-test"
    check ide.clipboard.entries.len >= 1
    check ide.clipboard.entries[0] == "from-test"
    check ide.clipboard.list.items[0] == "1 from-test"

  test "recording off stops new entries, whether the window is hidden or shown":
    let n = ide.clipboard.entries.len
    ide.settings.recordClipboardHistory = false
    ide.applyPrivacy()
    Application.clipboard = "secret-1"
    check ide.clipboard.entries.len == n
    check "secret-1" notin ide.clipboard.entries
    ide.pnlClipboard.show()
    Application.clipboard = "secret-2"
    check "secret-2" notin ide.clipboard.entries
    ide.pnlClipboard.hide()
    ide.settings.recordClipboardHistory = true
    ide.applyPrivacy()
    Application.clipboard = "recorded-again"
    check ide.clipboard.entries[0] == "recorded-again"

  test "the saved recording settings reach the panels of a restarted IDE":
    ide.settings.recordTerminalHistory = false
    ide.settings.recordClipboardHistory = false
    ide.saveSettings()
    let ide2 = newIdeForm(settingsFile = root / "settings.json")
    check not ide2.settings.recordTerminalHistory
    check not ide2.terminal.recording
    check not ide2.clipboard.recording
    Application.onClipboardChange = proc(text: string) = ide.clipboard.add text   # ide2 took the hook
    ide.settings.recordTerminalHistory = true
    ide.settings.recordClipboardHistory = true
    ide.applyPrivacy()
    ide.saveSettings()

  test "the settings limit reaches the panel and the Clipboard hook":
    ide.settings.clipboardMaxBytes = 2048
    ide.applyPrivacy()
    check ide.clipboard.maxBytes == 2048
    Application.clipboard = repeat('x', 2049)
    check repeat('x', 2049) notin ide.clipboard.entries
    Application.clipboard = repeat('y', 2048)
    check ide.clipboard.entries[0] == repeat('y', 2048)
    ide.settings.clipboardMaxBytes = DefaultClipboardMaxBytes
    ide.applyPrivacy()

  test "the Tools commands clear the clipboard and terminal histories":
    ide.refreshActions()
    check ide.acts[aClearClipboardHistory].enabled and ide.acts[aClearTerminalHistory].enabled
    ide.clipboard.add "to-clear"
    ide.terminal.recordHistory "echo to-clear"
    check ide.clipboard.entries.len > 0 and ide.terminal.history.len > 0
    ide.acts[aClearClipboardHistory].onExecute(ide.acts[aClearClipboardHistory])
    check ide.clipboard.entries.len == 0 and ide.clipboard.list.count == 0
    ide.acts[aClearTerminalHistory].onExecute(ide.acts[aClearTerminalHistory])
    check ide.terminal.history.len == 0
    ide.terminal.recordHistory "echo all"
    var asked = 0
    ide.askClearAllHistory = proc(): bool = (inc asked; false)
    ide.acts[aClearAllTerminalHistory].onExecute(ide.acts[aClearAllTerminalHistory])
    check asked == 1 and ide.terminal.history == @["echo all"]   # cancelled: kept
    ide.askClearAllHistory = proc(): bool = (inc asked; true)
    ide.acts[aClearAllTerminalHistory].onExecute(ide.acts[aClearAllTerminalHistory])
    check asked == 2 and ide.terminal.history.len == 0

  test "pasting a row inserts the text, keeps the clipboard, is one undo":
    ed.showCode()
    ide.activeControl = ed.code
    ed.code.caretPos = (0, 0)
    let before = ed.code.text
    Application.clipboard = "keep-me"
    ide.clipboard.add "alpha\nbeta"
    ide.clipboard.pasteRow(0)
    check ed.code.text == "alpha\nbeta" & before
    check Application.clipboard == "keep-me"
    ed.code.undo()
    check ed.code.text == before

  test "Edit > Delete leaves the clipboard and the history alone":
    ed.showCode()
    ide.activeControl = ed.code
    let before = ed.code.text
    var changes = 0
    let prev = Application.onClipboardChange
    Application.clipboard = "keep-me"
    ide.settle()
    Application.onClipboardChange = proc(text: string) = inc changes
    let entries = ide.clipboard.entries
    ed.code.selectAll()
    ide.editDelete()
    ide.settle()
    Application.onClipboardChange = prev
    check ed.code.text == ""
    check Application.clipboard == "keep-me"
    check changes == 0 and ide.clipboard.entries == entries
    ed.code.undo()
    check ed.code.text == before

  test "the list gets its width back after a narrow panel":
    let f = newForm(nil, 700, 300)
    let p = newClipPanel(f)
    p.root.align = alNone
    p.root.setBounds(0, 0, 600, 200)
    p.list.width = 200
    p.root.width = 300
    check p.list.align == alClient
    p.root.width = 600
    check p.list.align == alLeft and p.list.width == 200
    f.free()

  test "Terminal History action shows the Terminal and toggles the list":
    ide.pnlTerminal.hide()
    ide.terminal.showHistory(false)
    ide.refreshActions()
    check not ide.acts[aViewTerminalHistory].checked
    ide.acts[aViewTerminalHistory].onExecute(ide.acts[aViewTerminalHistory])
    check ide.pnlTerminal.state != dpHidden
    check ide.terminal.historyVisible
    check ide.settings.terminalHistory
    ide.refreshActions()
    check ide.acts[aViewTerminalHistory].checked
    ide.acts[aViewTerminalHistory].onExecute(ide.acts[aViewTerminalHistory])
    check not ide.terminal.historyVisible
    check not ide.settings.terminalHistory

  test "Alt+digit actions need the visible panel":
    ide.pnlClipboard.hide()
    ide.refreshActions()
    check not ide.acts[aPasteClip1].enabled
    ide.pnlClipboard.show()
    ide.refreshActions()
    check ide.acts[aPasteClip1].enabled

  test "split view keeps code as the paste target when clipboard history is focused":
    check ed.showSplitView()
    ed.code.setFocus()
    ed.code.caretPos = (0, 0)
    let before = ed.code.text
    check not ed.designerVisible
    ide.pnlClipboard.show()
    ide.clipboard.add "from-split-history"
    ide.clipboard.list.setFocus()
    check Control(ide.clipboard.list).focused
    check not Control(ed.code).focused
    check not ed.designerVisible
    check not ide.routeToDesigner
    ide.clipboard.pasteRow(0)
    check ed.code.text == "from-split-history" & before
    check Control(ed.code).focused
    ed.code.undo()
    check ed.code.text == before
    ed.focusDesigner()
    check ed.designerVisible
    ide.clipboard.list.setFocus()
    check ed.designerVisible
    check ide.routeToDesigner
    ed.showDesigner()
    ide.pnlClipboard.hide()

removeDir root
