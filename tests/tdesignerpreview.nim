## No window or SDL initialisation required.
import std/[assertions, strutils, unicode, sequtils]
import nimvcl/graphics/[color, geometry]
import ide/designerpreview

func item(name: string, x = 0'f32): PreviewItem =
  PreviewItem(name: name, bounds: rectF(x, 10, 40, 20),
              client: rectF(0, 0, 100, 30), focusable: true, tabStop: true)

func hits(issues: seq[PreviewIssue], kind: PreviewCheck): seq[string] =
  issues.filterIt(it.check == kind).mapIt(it.component)

block expansion:
  doAssert expandedCaption("&Ö&&K", "Ö&K", 0) == "&Ö&&K"
  doAssert expandedCaption("&Ö&&K", "Ö&K", 30) == "&Ö&&Ká"
  doAssert expandedCaption("Åbc&", "Åbc", 50) == "Åbcá界&"
  doAssert expandedCaption("保存&&終了", "保存&終了", 50) == "保存&&終了á界ë"
  doAssert expandedCaption(" ", " ", 50) == " "

block geometry:
  var a = item("A")
  var b = item("B", 40)
  a.textArea = sizeF(32, 18)
  a.textSize = a.textArea
  doAssert checkSiblings([a, b]).len == 0
  b.bounds.x = 39
  a.textSize.w += 0.25
  doAssert checkSiblings([a, b]).hits(pcClipped) == @["A"]
  doAssert checkSiblings([a, b]).hits(pcOverlap) == @["A", "B"]
  a.textSize = sizeF(10, 19)
  a.bounds.x = -1
  b.bounds.x = 61
  doAssert checkSiblings([a, b]).hits(pcOutside) == @["A", "B"]
  doAssert checkSiblings([a]).hits(pcClipped) == @["A"]
  b.bounds.x = 0
  b.decorative = true
  doAssert checkSiblings([a, b]).hits(pcOverlap).len == 0
  doAssert checkSiblings([b, a]).hits(pcOverlap).len == 0
  b.decorative = false
  b.hidden = true
  doAssert checkSiblings([a, b]).hits(pcOverlap).len == 0

block largeContainer:
  var items = newSeqWith(512, item("Normal"))
  doAssert checkSiblings(items).hits(pcOverlapLimit).len == 0
  items.add item("Beyond", 200)
  items.add item("Last", 200)
  items[^2].tabOrder = 3
  items[^1].tabOrder = 3
  let issues = checkSiblings(items)
  doAssert issues.hits(pcOverlapLimit) == @["Beyond"]
  doAssert issues.hits(pcOverlap).len == 512
  doAssert issues.hits(pcOutside) == @["Beyond", "Last"]
  doAssert issues.hits(pcTabOrder) == @["Beyond", "Last"]

block keyboard:
  var a = item("A")
  var b = item("B", 40)
  a.tabOrder = 1
  b.tabOrder = 1
  doAssert checkSiblings([a, b]).hits(pcTabOrder) == @["A", "B"]
  a.disabled = true                     # nimvcl's tab order skips it: no tie
  doAssert checkSiblings([a, b]).hits(pcTabOrder).len == 0
  a.disabled = false
  let c = item("C")
  a.tabOrder = 0
  doAssert checkSiblings([a, b, c]).hits(pcTabOrder).len == 0
  a.tabOrder = -1
  doAssert checkSiblings([a, b]).hits(pcTabOrder).len == 0
  b.tabOrder = -1
  doAssert checkSiblings([a, b]).hits(pcTabOrder) == @["A", "B"]
  b.tabStop = false
  doAssert checkSiblings([a, b]).hits(pcTabOrder).len == 0
  a.disabled = true
  doAssert checkSiblings([a, b]).hits(pcKeyboard) == @["A", "B"]
  a.focusable = false
  b.hidden = true
  b.tabStop = true
  doAssert checkSiblings([a, b]).hits(pcKeyboard) == @["B"]

block captions:
  var a = item("A")
  var b = item("B", 40)
  a.mnemonic = Rune(0xe9)
  b.mnemonic = a.mnemonic
  a.disabled = true
  doAssert checkMnemonics([a, b]).hits(pcMnemonic).len == 0
  doAssert checkMnemonics([b, a]).hits(pcMnemonic).len == 0
  a.disabled = false
  a.label = true
  doAssert checkMnemonics([a, b]).hits(pcMnemonic) == @["A", "B"]
  doAssert checkMnemonics([a]).hits(pcMnemonic).len == 0
  doAssert checkSiblings([a]).hits(pcLabelTarget) == @["A"]
  a.mnemonic = Rune(0)
  b.button = true
  b.caption = "   "
  doAssert checkSiblings([a, b]).hits(pcCaption) == @["B"]
  doAssert checkSiblings([a]).len == 0
  a.caption = "two\nlines"
  doAssert checkSiblings([a]).hits(pcClipped) == @["A"]
  a.wordWrap = true
  doAssert checkSiblings([a]).len == 0

block contrast:
  var a = item("Red")
  a.hasCustomFg = true
  a.fg = hex"#cc0000"
  a.bg = hex"#f3f4f6"
  doAssert checkSiblings([a]).hits(pcContrast).len == 0
  a.bg = hex"#16181d"
  let issues = checkSiblings([a])
  doAssert issues.hits(pcContrast) == @["Red"]
  doAssert "3.0:1" in issues[0].message and "#cc0000" in issues[0].message and
           "#16181d" in issues[0].message
  var b = item("Light")
  b.hasCustomFg = true
  b.fg = hex"#e6e8ec"
  b.bg = hex"#f3f4f6"
  doAssert checkSiblings([b]).hits(pcContrast) == @["Light"]
  b.bg = hex"#16181d"
  doAssert checkSiblings([b]).hits(pcContrast).len == 0
  a.hasCustomFg = false
  doAssert checkSiblings([a]).hits(pcContrast).len == 0
  a.hasCustomFg = true
  a.disabled = true
  doAssert checkSiblings([a]).hits(pcContrast).len == 0
  a.disabled = false
  a.hidden = true
  doAssert checkSiblings([a]).hits(pcContrast).len == 0
  var c = item("Alpha")
  c.hasCustomFg = true
  c.fg = rgba(0, 0, 0, 40)
  c.bg = hex"#ffffff"
  doAssert checkSiblings([c]).hits(pcContrast) == @["Alpha"]
  var bgOnly = item("BgOnly")
  bgOnly.hasCustomBg = true
  bgOnly.fg = hex"#e6e8ec"
  bgOnly.bg = hex"#909090"
  doAssert checkSiblings([bgOnly]).hits(pcContrast) == @["BgOnly"]
  bgOnly.disabled = true
  doAssert checkSiblings([bgOnly]).hits(pcContrast).len == 0
