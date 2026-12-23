## Value-only checks for a laid-out preview. Geometry and text extents are in
## the same logical units, measured at the preview's render scale.
import std/[strutils, tables, unicode]
import nimvcl/graphics/[color, geometry]

const MinContrast* = 4.5'f32

type
  PreviewItem* = object
    name*: string
    bounds*, client*: RectF          ## both in parent coordinates
    textSize*, textArea*: SizeF
    mnemonic*: Rune                 ## lowercased, zero for no mnemonic
    caption*: string                ## visible text, without mnemonic markers
    button*, label*, hasFocusTarget*, wordWrap*: bool
    hidden*, disabled*: bool         ## include ancestors
    decorative*: bool
    focusable*, tabStop*: bool
    tabOrder*: int
    hasCustomFg*: bool               ## explicit font.color (alpha > 0)
    hasCustomBg*: bool               ## explicit/inherited custom background color
    fg*, bg*: Color

  PreviewCheck* = enum
    pcClipped, pcOutside, pcOverlap, pcKeyboard, pcTabOrder, pcMnemonic,
    pcLabelTarget, pcCaption, pcOverlapLimit, pcLayout, pcContrast

  PreviewIssue* = object
    component*, message*: string
    check*: PreviewCheck

func expandedCaption*(caption, displayed: string, extraPercent: int): string =
  ## Pad by visible Unicode characters. Keep mnemonic markers and escapes
  ## intact, including a final unmatched '&' (which must stay unmatched).
  if extraPercent <= 0 or displayed.strip.len == 0: return caption
  var last = caption.len
  while last > 0 and caption[last - 1] == '&': dec last
  result = caption[0 ..< last]
  let count = (displayed.runeLen * extraPercent + 99) div 100
  for i in 0 ..< count:
    result.add ["á", "界", "ë", "語"][i mod 4]
  result.add caption[last ..< caption.len]

func checkMnemonics*(items: openArray[PreviewItem]): seq[PreviewIssue] =
  ## Input order matches nimvcl's depth-first search. Keep a jump row for
  ## the winner as well as every control that loses the shortcut.
  var first: Table[int, tuple[name: string, reported: bool]]
  for item in items:
    let key = int(item.mnemonic)
    if key == 0 or item.hidden or item.disabled: continue
    if key notin first:
      first[key] = (item.name, false)
      continue
    let winner = first[key].name
    let why = "Alt+" & $item.mnemonic & " goes to " & winner & " first"
    if not first[key].reported:
      result.add PreviewIssue(component: winner, check: pcMnemonic,
                              message: why & ", also used by " & item.name)
      first[key].reported = true
    result.add PreviewIssue(component: item.name, check: pcMnemonic, message: why)

func checkSiblings*(items: openArray[PreviewItem]): seq[PreviewIssue] =
  ## Each member of a conflict gets a jump destination. Report one example
  ## per member even when many controls share a key or overlap each other.
  const overlapLimit = 512
  var candidates: seq[int]
  var cutoff = items.len
  var orders: Table[int, seq[int]]
  for i, item in items:
    if not item.hidden and not item.decorative:
      if candidates.len < overlapLimit:
        candidates.add i
      elif cutoff == items.len:
        cutoff = i
        result.add PreviewIssue(component: item.name, check: pcOverlapLimit,
          message: "Overlap check limited to the first " & $overlapLimit &
                   " visible, non-decorative siblings")
    if not item.hidden and not item.disabled and item.focusable and item.tabStop and
        item.tabOrder != 0:
      orders.mgetOrPut(item.tabOrder, @[]).add i
  for i, item in items:
    template report(kind: PreviewCheck, reason: string) =
      result.add PreviewIssue(component: item.name, check: kind, message: reason)
    if item.button and item.caption.strip.len == 0:
      report(pcCaption, "Button needs a caption")
    if item.label and not item.hasFocusTarget and item.mnemonic != Rune(0):
      report(pcLabelTarget, "Label mnemonic needs a usable FocusControl")
    if item.focusable:
      if item.hidden:
        report(pcKeyboard, "Tab cannot reach this control while it or its parent is hidden")
      elif item.disabled:
        report(pcKeyboard, "Tab cannot reach this control while it or its parent is disabled")
      elif not item.tabStop:
        report(pcKeyboard, "TabStop is off")
      if not item.hidden and not item.disabled and item.tabStop and
          item.tabOrder != 0:
        let peers {.cursor.} = orders[item.tabOrder]
        if peers.len > 1:
          let other = items[if peers[0] == i: peers[1] else: peers[0]]
          report(pcTabOrder, "TabOrder " & $item.tabOrder & " also used by " &
                 other.name & " (child order breaks the tie)")
    if item.hidden: continue
    if not item.disabled and (item.hasCustomFg or item.hasCustomBg) and item.fg.a > 0:
      let effFg = if item.fg.a >= 255: item.fg
                  else: mix(item.bg, item.fg.withAlpha(255), item.fg.a.float32 / 255'f32)
      let ratio = contrastRatio(effFg, item.bg)
      if ratio < MinContrast:
        report(pcContrast, "Low contrast " & formatFloat(ratio, ffDecimal, 1) &
               ":1 (" & item.fg.toHex & " on " & item.bg.toHex & "; aim for 4.5:1)")
    if item.textSize.w > item.textArea.w or item.textSize.h > item.textArea.h or
        (not item.wordWrap and ('\n' in item.caption or '\r' in item.caption)):
      report(pcClipped, "Caption does not fit")
    let r = item.bounds
    let area = item.client
    if r.x < area.x or r.y < area.y or r.right > area.right or r.bottom > area.bottom:
      report(pcOutside, "Outside parent client area")
    if item.decorative or i >= cutoff: continue
    for j in candidates:
      if i != j and r.intersects(items[j].bounds):
        report(pcOverlap, "Overlaps " & items[j].name)
        break
