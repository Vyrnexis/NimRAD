## Design checks without a window, then the real dialog under a fake modal loop.
import std/[assertions, os, sequtils, strutils]
import nimvcl
import ide/aidesignpreview

const
  Clean = """(.nif27)
(form :CustomerForm Form (width 400) (height 240) (borderStyle bsSingle)
  (object :nameLabel Label (left 20) (top 20) (width 80) (height 32) (caption "&Name") (focusControl nameEdit))
  (object :nameEdit Edit (left 120) (top 20) (width 200) (height 32))
  (object :saveButton Button (left 120) (top 80) (width 100) (height 34) (caption "&Save") (onClick saveClick)))
"""
  Code = "proc save_Click(self: CustomerForm, sender: Control) =\n  discard\n"

proc has(found: seq[DesignFinding], component, part: string): bool =
  found.anyIt(it.component == component and part in it.message)

proc checks() =
  # Nim's style-insensitive names: save_Click declares saveClick
  doAssert reviewDesign(Clean, Code).len == 0, $reviewDesign(Clean, Code)
  let missing = reviewDesign(Clean, "proc SaveClick() = discard")
  doAssert missing.len == 1 and missing.has("saveButton", "[handlers]"), $missing
  # a comment is not a declaration
  doAssert reviewDesign(Clean, "# proc saveClick\n").has("saveButton", "[handlers]")

  let flawed = """(.nif27)
(form :Form1 Form (width 400) (height 240)
  (object :Edit1 Edit (left 300) (top 20) (width 90) (height 32))
  (object :okButton Button (left 340) (top 30) (width 100) (height 34) (caption "OK"))
  (object :faint Label (left 10) (top 200) (width 100) (height 24) (caption "Hint") (font (color (rgb 0xfefefe))) (color (rgb 0xffffff))))
"""
  let found = reviewDesign(flawed, "")
  doAssert found.has("Edit1", "[naming]"), $found
  doAssert found.has("Edit1", "[accessibility] No Label"), $found
  doAssert found.has("Edit1", "[layout] Overlaps okButton"), $found
  doAssert found.has("okButton", "[layout] Outside"), $found
  doAssert found.has("faint", "Low contrast"), $found
  doAssert found == reviewDesign(flawed, ""), "not deterministic"

  # fits the design size, not the smaller one
  let tight = Clean.replace("(borderStyle bsSingle)", "").replace("(width 200)", "(width 240)")
  let resized = reviewDesign(tight, "proc saveClick() = discard")
  doAssert resized.has("nameEdit", "[resizing] at 320×192"), $resized

  # What cannot be shown stays in the form, in its place, but is never created or added.
  let kept = Clean.replace("  (object :saveButton",
    "  (object :ask TaskDialog (caption \"Sure?\") (onVerificationClick asked))\n  (object :saveButton")
  var canonical = ""
  let clean = reviewDesign(kept, Code & "proc asked() = discard", canonical, kept)
  doAssert clean.len == 0, $clean
  doAssert "(object :ask TaskDialog" in canonical and "(onVerificationClick asked)" in canonical, canonical
  doAssert canonical.find(":nameEdit") < canonical.find(":ask") and
    canonical.find(":ask") < canonical.find(":saveButton"), canonical
  doAssert "cannot be previewed" in reviewDesign(kept, Code, Clean)[0].message
  doAssert "cannot be previewed" in reviewDesign(kept, Code)[0].message

  for bad in [
      "", "not nif", "(.nif27)\n(form :F Button)",
      "(.nif27)\n(form :F Form (width 100000))",
      "(.nif27)\n(form :F Form (object :s ShellTreeView))",
      "(.nif27)\n(form :F Form (object :x NoSuchClass))",
      "(.nif27)\n(form :F Form (object :i ImageControl (picture \"/etc/a.png\")))",
      "(.nif27)\n(form :F Form (ancestor \"base.nif\"))",
      "(.nif27)\n(form :F Form (object :b Button (noSuchProperty 1)))",
      "(.nif27)\n(form :F Form)\0"]:
    let r = reviewDesign(bad, "")
    doAssert r.len == 1 and r[0].message.startsWith("[validation]"), bad & " " & $r

proc dialog() =
  proc press(caption: string) =
    modalLoopProc = proc(f: Form) =
      proc find(parent: Container): Button =
        result = nil
        for c in parent.children:
          if c of Button and c.caption == caption: return Button(c)
          if c of Container:
            result = find(Container(c))
            if result != nil: return
      let b = find(f)
      doAssert b != nil, caption
      f.modalResult = b.modalResult

  for (caption, answer) in [("&Accept", "accept"), ("Re&fine", "refine"),
                            ("Re&ject", "reject")]:
    press(caption)
    doAssert previewDesign(Clean, Clean, "Adds a button", "+proc saveClick") == answer
  # every size and theme lays out and paints both forms in the shown dialog
  modalLoopProc = proc(f: Form) =
    var boxes: seq[ComboBox] = @[]
    var pictures: seq[PaintBox] = @[]
    proc walk(parent: Container) =
      for c in parent.children:
        if c of ComboBox: boxes.add ComboBox(c)
        elif c of PaintBox: pictures.add PaintBox(c)
        elif c of Container: walk(Container(c))
    walk(f)
    doAssert boxes.len == 2 and pictures.len == 2
    let shots = getEnv("NIMRAD_SHOTS")
    for theme in 0..1:
      boxes[1].itemIndex = theme
      for i, factor in [1'f32, 0.8, 1.5]:
        boxes[0].itemIndex = i
        Application.processMessages(0)
        for picture in pictures:
          doAssert abs(picture.width - 400 * factor) < 1 and
            abs(picture.height - 240 * factor) < 1, $picture.width
        if shots.len > 0:
          doAssert f.screenshot(shots / ("design" & $theme & $i & ".png"))
    f.modalResult = mrCancel
  let grown = Clean.replace("(caption \"&Save\") (onClick saveClick)))",
    "(caption \"&Save\") (onClick saveClick))\n  (object :emailEdit Edit (left 120) (top 130) (width 200) (height 32)))")
  doAssert grown != Clean
  doAssert previewDesign(Clean, grown, "Added Edit emailEdit (CustomerForm)", "") == "reject"
  # closing without an answer must not accept
  modalLoopProc = proc(f: Form) = f.modalResult = mrCancel
  doAssert previewDesign("", Clean, "New form", "") == "reject"
  # invalid input raises before anything is shown
  modalLoopProc = proc(f: Form) = doAssert false
  for after in ["", "(.nif27)\n(form :F Form (ancestor \"base.nif\"))"]:
    var refused = false
    try: discard previewDesign(Clean, after, "", "")
    except CatchableError: refused = true
    doAssert refused

Application.init()
checks()
dialog()
echo "taidesignpreview OK"
