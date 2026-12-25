## How a hover tip is wrapped.
import std/[unittest, unicode]
import ide/codepicker

proc runeWidth(s: string): float32 = float32(s.runeLen * 10)

test "a wide first letter is never cut in the middle":
  for text in ["\u754cabc", "a\u754c\u754cb", "\u754c"]:
    let lines = wrapTipLines(text, 5, 20, runeWidth)
    var joined = ""
    for l in lines:
      check validateUtf8(l) == -1
      joined.add l
    check joined == text
