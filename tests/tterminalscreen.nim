## Terminal screen tests use raw PTY bytes, including CR before LF.
import std/[assertions, strutils]
import nimvcl/graphics/color
import ide/ansi

block splitReads:
  var s = initTermScreen()
  for c in "\e]0;title\e\\\e[1;31;48;5;244mé\e[38;2;51;67;93;104mA\e[mB":
    s.feed($c)
  doAssert s.row(0).text == "éAB"
  doAssert s.row(0)[0].style.bold
  doAssert s.row(0)[0].style.fg == rgb(205, 0, 0)
  doAssert s.row(0)[0].style.bg == rgb(128, 128, 128)
  doAssert s.row(0)[1].style.fg == rgb(51, 67, 93)
  doAssert s.row(0)[1].style.bg == cubeColor(12)
  doAssert s.row(0)[2].style == TermStyle()
  s.feed("\e[38;5;202;48;2;1;2;3mZ")
  doAssert s.row(0)[3].style.fg == rgb(255, 95, 0)
  doAssert s.row(0)[3].style.bg == rgb(1, 2, 3)

block columnWidths:
  var s = initTermScreen(8, 2)
  s.feed("e\u0301界.")
  doAssert s.cx == 4
  doAssert s.row(0).text == "e\u0301界."

block movementAndErasing:
  var s = initTermScreen(10, 3)
  s.feed("working\rOK\e[K\e[2;4Hword\e[2D\e[P\e[1@!")
  doAssert s.row(0).text == "OK"
  doAssert s.row(1).text == "   wo!d"
  s.feed("\e[1K\e[1A\e[1Gx\e[6n")
  doAssert s.row(1).text == ""
  doAssert s.row(0).text == "xK"
  doAssert s.replies == "\e[1;2R"
  s.feed("\e[2J\e[H1234567890")
  doAssert s.cy == 0 and s.cx == 9
  s.feed("x\ny")
  doAssert s.row(1).text == "x" and s.row(2).text == " y"

block regionAndReverseIndex:
  var s = initTermScreen(8, 4)
  s.feed("a\r\nb\r\nc\r\nd\e[2;3r\e[3;1H\n")
  doAssert s.row(0).text == "a" and s.row(3).text == "d"
  doAssert s.row(1).text == "c" and s.row(2).text == ""
  s.feed("\e[?6h\eM\e(0lqk\e(B")
  doAssert s.row(1).text == "┌─┐" and s.row(2).text == "c"
  doAssert s.scrollback == 0

block alternateAndResize:
  var s = initTermScreen(12, 4)
  s.feed("one\r\ntwo\r\nthree\r\nfour\e[?1049h\e[?25l\e[?1;2004h")
  doAssert s.alternate and not s.cursorVisible and s.appCursor and s.bracketedPaste
  s.feed("alt\e[4;12H!\e7")
  s.resize(9, 2)
  s.feed("\e8")
  doAssert s.cy == 1 and s.cx == 8 and s.scrollback == 0
  s.feed("\e[?1049l!")
  doAssert s.row(1).text == "four!" and s.row(-1).text == "two"
  s.feed("\e[?1049h\e[31mquit\e[")
  s.endOutput()
  doAssert not s.alternate and s.cursorVisible and not s.appCursor and not s.bracketedPaste
  s.feed("done")
  doAssert s.row(1).text == "done" and s.row(1)[0].style == TermStyle()

block boundedInput:
  var s = initTermScreen(3, 2)
  s.feed("\e[" & repeat('9', 60) & "B\e[" & repeat(';', 400) & "mX")
  doAssert s.row(1).text == "X"
  s.feed(repeat("\r\ny", MaxTerminalLines + 4))
  doAssert s.scrollback == MaxTerminalLines
  s.feed("\e[3J")
  doAssert s.scrollback == 0
