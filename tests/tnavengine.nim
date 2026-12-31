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
  let text = c.describe() # café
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
    require ide.activeEditor != nil
    check ide.activeEditor.unitName == "helper"
    check ide.activeEditor.code.caretPos.line == 4
    check ide.activeEditor.code.caretPos.col == 5

  test "navDefinition handles UTF-8 prefix byte columns accurately":
    let e1 = ide.openUnit("unit1")
    e1.showCode()
    let origText = e1.code.text
    defer:
      e1.code.text = origText
    var lines = origText.splitLines()
    # "café" is 5 bytes (c=1, a=1, f=1, é=2), so byte col of `increment` is 18
    lines[4] = "  let café = 0; c.increment(5)"
    e1.code.text = lines.join("\n")
    let colByte = lines[4].find("increment")
    let hits = navDefinition(ide, e1, unit1Path, 4, colByte)
    require hits.len >= 1
    check hits[0].file == helperPath
    check hits[0].line == 4
    check hits[0].col == 5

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
    require sigs.len >= 1
    check "increment" in sigs[0]
    check "delta" in sigs[0]

  test "navReferences finds cross-file usages with exact tuples and scopes locals":
    let e1 = ide.openUnit("unit1")
    e1.showCode()
    let refs = navReferences(ide, e1, unit1Path, 4, 5, @[unit1Path, helperPath])
    check not refs.truncated
    check refs.hits.len == 2
    var tuples: seq[(string, int, int)] = @[]
    for r in refs.hits:
      tuples.add (r.file, r.line, r.col)
    check (unit1Path, 4, 4) in tuples
    check (helperPath, 4, 5) in tuples

    # Local variable `c` in `runCounter` does not include `c` in `unrelated`
    let localRefs = navReferences(ide, e1, unit1Path, 3, 6, @[unit1Path, helperPath])
    check not localRefs.truncated
    check localRefs.hits.len == 3
    var localTuples: seq[(string, int, int)] = @[]
    for r in localRefs.hits:
      localTuples.add (r.file, r.line, r.col)
    check (unit1Path, 3, 6) in localTuples
    check (unit1Path, 4, 2) in localTuples
    check (unit1Path, 5, 13) in localTuples

  test "closing, externally modifying, and reopening a unit invalidates navengine buffer cache":
    let e1 = ide.openUnit("unit1")
    e1.showCode()
    # Warm cache on initial unit1
    discard navHover(ide, e1, unit1Path, 4, 5)
    let savedDisk = readFile(unit1Path)
    defer:
      writeFile(unit1Path, savedDisk)
      discard ide.openUnit("unit1")
    # Close tab, rewrite file on disk with a new proc `freshSymbol`, reopen (model.version starts at 0 again)
    check ide.closeEditor(e1)
    let updatedSrc = "proc freshSymbol*() = discard\nfreshSymbol()\n"
    writeFile(unit1Path, updatedSrc)
    let e2 = ide.openUnit("unit1")
    e2.showCode()
    let defs = navDefinition(ide, e2, unit1Path, 1, 2)
    require defs.len >= 1
    check defs[0].file == unit1Path
    check defs[0].line == 0
    check defs[0].col == 5

demo.finish()
