## Headless IDE integration tests for the built-in `nimnav` navigation engine
## (Go to Definition, Find Usages, Hover, Completion, and Signature Help without LSP).
import std/[unittest, os, strutils]
import nimvcl
import ./ideproject
import ide/[mainform, uniteditor, ideform, codecmds, lspcmds, navengine]

const HelperCode = """type
  Counter* = object
    value*: int

proc increment*(c: var Counter, delta: int) =
  ## Increase the counter by `delta`.
  c.value += delta

proc describe*(c: Counter): string =
  ## Format the counter value.
  result = $c.value
"""

const UnitCode = """import helper

proc runCounter*() =
  var c = Counter(value: 1)
  c.increment(5)
  let text = c.describe()
  discard text

proc unrelated() =
  let c = 99
  discard c
"""

let demo = startIdeProject("navengine", UnitCode, HelperCode)
let ide = demo.ide
let unit1Path = normalizedPath(absolutePath(demo.projDir / "unit1.nim"))
let helperPath = normalizedPath(absolutePath(demo.projDir / "helper.nim"))

suite "nimnav IDE integration":
  test "gotoDefinition jumps across units via UFCS without LSP":
    let e1 = ide.openUnit("unit1")
    e1.showCode()
    # Line 4 (0-based): "  c.increment(5)" -> col 5 is inside `increment`
    e1.gotoLine(5, 6)
    check ide.gotoDefinition()
    check ide.activeEditor != nil
    check ide.activeEditor.unitName == "helper"
    check ide.activeEditor.code.caretPos.line == 4

  test "navHover returns signature and doc comment for imported UFCS proc":
    let e1 = ide.openUnit("unit1")
    e1.showCode()
    let tip = navHover(ide, e1, unit1Path, 4, 5)
    check "increment" in tip
    check "Increase the counter" in tip

  test "navComplete offers struct fields and UFCS methods on unsaved buffer":
    let e1 = ide.openUnit("unit1")
    e1.showCode()
    let origText = e1.code.text
    defer:
      e1.code.text = origText
    var lines = origText.splitLines()
    lines[4] = "  c."
    e1.code.text = lines.join("\n")
    let cands = navComplete(ide, e1, unit1Path, 4, 4)
    var names: seq[string] = @[]
    for c in cands:
      names.add c.text
    check "value" in names
    check "increment" in names
    check "describe" in names

  test "navSignatures resolves imported UFCS routine parameters":
    let e1 = ide.openUnit("unit1")
    e1.showCode()
    let sigs = navSignatures(ide, e1, unit1Path, 4, 15)
    check sigs.len >= 1
    check "increment" in sigs[0]
    check "delta" in sigs[0]

  test "navReferences finds cross-file usages and scopes locals":
    let e1 = ide.openUnit("unit1")
    e1.showCode()
    let refs = navReferences(ide, e1, unit1Path, 4, 5, @[unit1Path, helperPath])
    check refs.len == 2
    var files: seq[string] = @[]
    for r in refs:
      files.add r.file
    check unit1Path in files
    check helperPath in files

    # Local variable `c` in `runCounter` does not include `c` in `unrelated`
    let localRefs = navReferences(ide, e1, unit1Path, 3, 6, @[unit1Path, helperPath])
    check localRefs.len == 3
    for r in localRefs:
      check r.line <= 5

demo.finish()
