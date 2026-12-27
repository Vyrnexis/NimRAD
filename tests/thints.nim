## Keyboard hints: the labels, finding targets in text, and the mode in a
## running IDE through real key and text events.
import std/[os, sequtils, sets, strutils, unittest]
import nimvcl
import ideproject
import ide/[hints, hintscmds, mainform, ideform, uniteditor, messagespanel,
            messages, terminalpanel, session, ideeditors]
when defined(posix):
  import std/monotimes, std/times
  import ide/terminal

suite "hint labels":
  test "as many as asked, prefix-free, the short ones first":
    for n in [0, 1, 26, 27, 200, 676, 700]:
      let l = hintLabels(n)
      check l.len == min(n, 676)
      check l.toHashSet.len == l.len
      for i, a in l:
        check a.len in 1..2
        if i > 0: check a.len >= l[i - 1].len
        for b in l:
          if a != b: check not b.startsWith(a)

  test "one letter as long as they last, home row first":
    check hintLabels(3) == @["a", "s", "d"]
    check hintLabels(26).allIt(it.len == 1)
    check hintLabels(27).countIt(it.len == 1) == 25

proc all(text: string): bool = true
proc found(line: string, kinds = {hkUrl, hkPath, hkHash},
           isFile: proc(text: string): bool = all): seq[string] =
  findHints(line, kinds, isFile).mapIt(it.text)

suite "hint targets":
  test "file positions in every form":
    check found("src/a.nim:12 x") == @["src/a.nim:12"]
    check found("at src/a.nim:12:5: bad") == @["src/a.nim:12:5"]
    check found("/p/a.nim(3, 4) Error: x") == @["/p/a.nim(3, 4)"]
    check found("/p/a.nim(3) unit") == @["/p/a.nim(3)"]
    check found("see tests/t.nim.") == @["tests/t.nim"]
    check found("edit README.md, then") == @["README.md"]
    check found("""File "x.py", line 3""") == @["x.py"]
    check found("Makefile and echo(1) and e.g. this").len == 0
    check found("(src/a.nim:2)") == @["src/a.nim:2"]

  test "Windows paths":
    check found(r"C:\dir\a.nim(3, 4) Error") == @[r"C:\dir\a.nim(3, 4)"]
    check found("C:/dir/a.nim:7:") == @["C:/dir/a.nim:7"]
    check found(r"in ..\b\c.h now") == @[r"..\b\c.h"]

  test "URLs without the punctuation around them":
    check found("see http://a.org/x.") == @["http://a.org/x"]
    check found("(https://a.org/x), ok") == @["https://a.org/x"]
    check found("https://en.org/A_(b) done") == @["https://en.org/A_(b)"]
    check found("[https://a.org/?q=1&r=2]") == @["https://a.org/?q=1&r=2"]
    check found("http:// and httpd", {hkUrl}).len == 0

  test "git hashes":
    check found("commit 1a2b3c4 and deadbee1") == @["1a2b3c4", "deadbee1"]
    check found("1234567 abcdefa 1a2b3c 1A2B3C4 x1a2b3c4d").len == 0

  test "words, and what is inside a target":
    let spans = findHints("let ab = total/count + héllo_1 # 0xff12",
                          {hkUrl, hkPath, hkWord},
                          proc(text: string): bool = false)
    check spans.mapIt(it.text) == @["let", "total", "count", "héllo_1"]
    check found("open src/aaa.nim:3 now", {hkPath, hkWord}) ==
      @["open", "src/aaa.nim:3", "now"]

  test "columns are bytes, also after other scripts":
    let line = "日本語 → src/a.nim:2"
    let s = findHints(line, {hkPath}, all)
    check s.len == 1
    check s[0].first == line.find("src")

# ------------------------------------------------------------------- the IDE

const Code = """import std/strutils

proc greeting(name: string): string =
  ## see helper.nim:3:1 and https://nim-lang.org.
  result = "Hello " & name

proc second(): int =
  result = 42
"""

let p = startIdeProject("hints", Code, "# one\n# two\nconst answer* = 42\n")
let ide = p.ide
let ed = ide.activeEditor
var opened: seq[string]
ide.keyHints.openUrl = proc(url: string): bool =
  opened.add url
  true

proc code(): CodeEdit = ide.openUnit("unit1").code

proc send(kind: EventKind, k = Key(0), shift: ShiftState = {}, text = "") =
  Application.dispatch(PlatformEvent(kind: kind, windowId: ide.win.id, key: k,
                                     shift: shift, text: text))

proc typeLetters(letters: string, shift = false) =
  ## As SDL sends them: key down, the text, key up.
  for c in letters:
    let s: ShiftState = if shift: {ssShift} else: {}
    send(ekKeyDown, key(c), s)
    send(ekTextInput, text = if shift: $c.toUpperAscii else: $c)
    send(ekKeyUp, key(c), s)
  ide.settle()

proc hintsOn(): KeyHints =
  ide.pressKey(keyF6, {ssCtrl})
  result = ide.keyHints
  if not result.active: checkpoint "hints did not start"

proc labelOf(h: KeyHints, text: string): string =
  for t in h.targets:
    if t.text == text: return t.label
  checkpoint "no target " & text & " in " & $h.targets.mapIt(it.text)
  fail()

proc startIn(view: Control) =
  ide.activeControl = view
  ide.settle()
  require ide.activeControl == view

proc startCode(line = 0, col = 0) =
  discard ide.openUnit("unit1")
  ide.keyHints.stop()
  ed.showCode()
  code().caretPos = (line, col)
  ide.settle()
  startIn(code())

suite "hints over the code editor":
  test "a word moves the caret, nearest ones have one letter":
    startCode(2, 0)
    let h = hintsOn()
    require h.active
    check h.targets[0].text == "proc"
    check h.targets[0].label == "a"
    let label = h.labelOf("second")
    typeLetters(label)
    check not h.active
    check ide.activeControl == code()
    check code().caretPos == (6, 5)
    check code().text == Code

  test "a file position and a URL":
    startCode()
    var h = hintsOn()
    typeLetters(h.labelOf("https://nim-lang.org"))
    check opened == @["https://nim-lang.org"]
    check code().text == Code
    h = hintsOn()
    typeLetters(h.labelOf("helper.nim:3:1"))
    check ide.activeEditor.unitName == "helper"
    check ide.activeEditor.code.caretPos == (2, 0)
    check code().text == Code

  test "Shift copies instead, for every kind":
    startCode(3, 0)
    for text in ["helper.nim:3:1", "https://nim-lang.org", "greeting"]:
      let h = hintsOn()
      Application.clipboard = ""
      typeLetters(h.labelOf(text), shift = true)
      check not h.active
      check Application.clipboard == text
      check ide.activeEditor.unitName == "unit1"
      check code().caretPos == (3, 0)
    check opened.len == 1
    check code().text == Code

  test "Esc, a foreign key and a letter that is no label end it":
    startCode(2, 0)
    for k in [keyEscape, keyDown, keyEnter, keyBackspace, keyTab]:
      let h = hintsOn()
      ide.pressKey(k)
      check not h.active
      check ide.activeControl == code()
    for c in [("1", key('1')), (" ", keySpace)]:
      let h = hintsOn()
      send(ekKeyDown, c[1])
      check h.active              # until the release, so the text stays here
      send(ekTextInput, text = c[0])
      send(ekKeyUp, c[1])
      check not h.active
    let h = hintsOn()
    ide.pressKey(key('a'), {ssCtrl})
    check not h.active
    check code().caretPos == (2, 0)
    check not code().hasSelection
    check code().text == Code

  test "modifiers and the shortcut's own release change nothing":
    startCode()
    send(ekKeyDown, keyF6, {ssCtrl})
    let h = ide.keyHints
    require h.active
    send(ekKeyUp, keyF6, {ssCtrl})
    send(ekKeyDown, Key(0x400000E1), {ssShift})
    send(ekKeyUp, Key(0x400000E1))
    send(ekTextInput, text = "a")     # text without a key press
    check h.active and h.typed == ""
    h.stop()

  test "two letters: the first narrows, rolling over is fine":
    let many = "proc x() =\n" & "  discard aaa bbb ccc ddd eee fff\n".repeat(12)
    p.ide.writeUnit1(many)
    startCode()
    var h = hintsOn()
    require h.targets.len > 26
    let long = h.targets.filterIt(it.label.len == 2)
    require long.len > 0
    let target = long[^1]
    send(ekKeyDown, key(target.label[0]))
    send(ekTextInput, text = $target.label[0])
    check h.active and h.typed == $target.label[0]
    send(ekKeyDown, key(target.label[1]))
    send(ekKeyUp, key(target.label[0]))   # released after the next one went down
    check h.active
    send(ekTextInput, text = $target.label[1])
    check h.active
    send(ekKeyUp, key(target.label[1]))
    check not h.active
    check code().caretPos != (0, 0)
    check code().text == many
    # a second letter that goes with no label
    startCode()
    h = hintsOn()
    typeLetters($h.targets[^1].label[0])
    send(ekKeyDown, key('1'))
    send(ekTextInput, text = "1")
    send(ekKeyUp, key('1'))
    check not h.active
    check code().text == many
    p.ide.writeUnit1(Code)

  test "clicks, the wheel, focus and edits end it":
    startCode()
    var h = hintsOn()
    send(ekMouseWheel)
    check not h.active
    h = hintsOn()
    ide.activeControl = ide.inspector
    check not h.active
    check ide.activeControl == ide.inspector
    startCode()
    h = hintsOn()
    code().text = Code & "\n"
    for i in 0 ..< 40:
      sleep 10
      Application.processMessages(10)
    check not h.active
    code().text = Code

  test "scrolled and folded lines":
    var text = "proc folded() =\n  discard hiddenword\n  discard hiddenword\n\n"
    for i in 1..200: text.add "let value" & $i & " = 1\n"
    p.ide.writeUnit1(text)
    startCode()
    check code().foldMap != nil
    require code().foldMap.collapse(0)
    code().invalidate()
    ide.settle()
    var h = hintsOn()
    require h.active
    check h.targets.allIt(it.text != "hiddenword")
    for t in h.targets:
      if t.text == "value1":
        check t.y == code().pointOfPos((4, 4)).y
        check t.x == code().pointOfPos((4, 4)).x
    typeLetters(h.labelOf("value2"))
    check code().caretPos == (5, 4)
    code().ensureVisible(150, center = true)
    ide.settle()
    h = hintsOn()
    check h.targets.allIt(it.text != "value1")
    check h.targets.allIt(it.y >= -code().rowHeight and it.y < code().height)
    typeLetters(h.labelOf("value145"))
    check code().caretPos == (148, 4)
    p.ide.writeUnit1(Code)

  test "nothing to jump to":
    p.ide.writeUnit1("\n")
    startCode()
    check not hintsOn().active
    check ide.activeControl == code()
    p.ide.writeUnit1(Code)

suite "hints over the panels":
  test "a row of the Messages list is opened like with Enter":
    ide.messages.clear()
    ide.messages.feed(p.projDir / "helper.nim(2, 1) Error: first")
    ide.messages.feed(p.projDir / "helper.nim(3, 7) Error: second")
    ide.messages.finish()
    ide.pnlMessages.activate()
    ide.showWindow(1360, 1300)     # room for more than one row
    ide.messages.root.activePageIndex = 0
    ide.settle()
    startIn(ide.messages.list)
    let h = hintsOn()
    require h.active
    checkpoint "rows " & $ide.messages.list.items.count & " " & $ide.messages.list.viewport
    check h.targets.len == 2
    check h.targets[0].y < h.targets[1].y
    typeLetters(h.targets[1].label)
    check ide.activeEditor.unitName == "helper"
    check ide.activeEditor.code.caretPos == (2, 6)
    ide.showWindow(1360, 860)

  test "a path in the program's output":
    ide.messages.showOutput()
    ide.messages.output.text = "first\n  see\thelper.nim(3, 7) and 1a2b3c4d\n"
    ide.settle()
    startIn(ide.messages.output)
    var h = hintsOn()
    require h.active
    check h.targets.len == 2
    let at = h.targets[0]
    check ide.messages.output.posAtPoint(at.x + 2, at.y + at.h / 2).col == 6
    typeLetters(h.labelOf("1a2b3c4d"))
    check Application.clipboard == "1a2b3c4d"
    startIn(ide.messages.output)
    h = hintsOn()
    typeLetters(h.labelOf("helper.nim(3, 7)"))
    check ide.activeEditor.unitName == "helper"
    check ide.activeEditor.code.caretPos == (2, 6)

  when defined(posix):
    test "the terminal's output, also while a program runs":
      ide.pnlTerminal.show()
      ide.pnlTerminal.activate()
      ide.settle()
      let term = ide.terminal.output
      term.clear()
      term.appendLine "日本 helper.nim:2 https://a.org/x."
      startIn(ide.terminal.cmdEdit)
      var h = hintsOn()
      require h.active
      check h.view == Control(term)
      check h.targets.len == 2
      # after two wide characters and a space
      check h.targets[0].x == term.cellRect(5, 0).x
      typeLetters(h.labelOf("helper.nim:2"))
      check ide.activeEditor.unitName == "helper"
      check ide.activeEditor.code.caretPos.line == 1

      startIn(ide.terminal.cmdEdit)
      ide.terminal.cmdEdit.text = "echo commit abc1234; cat"
      ide.pressKey(keyEnter)
      let until = getMonoTime() + initDuration(seconds = 30)
      while "commit abc1234\n" notin term.text & "\n" and getMonoTime() < until:
        Application.processMessages(10)
      ide.settle()
      startIn(term)
      h = hintsOn()
      require h.active
      let shown = term.text
      typeLetters(h.labelOf("abc1234"))
      check Application.clipboard == "abc1234"
      check ide.activeControl == term
      for i in 0 ..< 20:
        sleep 10
        Application.processMessages(10)
      check term.text == shown      # `cat` would have echoed a leaked letter
      ide.terminal.stop()

p.finish()
