## The Clipboard History: entries (dedupe, cap, labels), the panel, pasting a
## row without touching the system clipboard, and the IDE wiring.
import std/[unittest, os, strutils]
import nimvcl
import ide/[clippanel, mainform, session, actions, uniteditor]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

Application.init()
let root = expandFilename(getTempDir()) / ("nimrad-clip-" & $getCurrentProcessId())
removeDir root
createDir root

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
    let clip = "object nvclipboard: Panel\n  object Button1: Button\n  end\n  object Edit1: Edit\n  end\nend\n"
    check clipLabel(clip) == "[2 controls] Button1, Edit1"
    let one = "object nvclipboard: Panel\n  object Panel1: Panel\n    object Button1: Button\n    end\n  end\nend\n"
    check clipLabel(one) == "[1 control] Panel1"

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

  test "Alt+digit actions need the visible panel":
    ide.pnlClipboard.hide()
    ide.refreshActions()
    check not ide.acts[aPasteClip1].enabled
    ide.pnlClipboard.show()
    ide.refreshActions()
    check ide.acts[aPasteClip1].enabled

removeDir root
