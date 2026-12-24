## Introduce Variable and Extract Proc in the running IDE.
import std/[unittest, strutils]
import nimvcl
import ./ideproject
import ide/[mainform, actions, uniteditor, ideform]

const UnitCode = """proc compute*(a: int, b: int): int =
  let sum = (a + b) * 2
  echo sum
  echo sum + 10
  result = sum
"""

let demo = startIdeProject("refactoride", UnitCode)
let ide = demo.ide

suite "Introduce Variable & Extract Proc":
  test "Introduce Variable extracts expression in one undo step":
    let e1 = ide.openUnit("unit1")
    e1.showCode()
    let before = e1.code.text
    # Line 1: `  let sum = (a + b) * 2` -> select `(a + b)` at cols 12..19
    e1.code.select((1, 12), (1, 19))
    ide.askText = proc(caption, prompt: string, value: var string): bool =
      value = "pairSum"
      true
    check ide.introduceVariable()
    check "  let pairSum = (a + b)" in e1.code.text
    check "  let sum = pairSum * 2" in e1.code.text
    e1.code.undo()
    check e1.code.text == before

  test "Extract Proc extracts statements with inferred params in one undo step":
    let e1 = ide.openUnit("unit1")
    e1.showCode()
    let before = e1.code.text
    # Select lines 2..3 (`echo sum` and `echo sum + 10`)
    e1.code.select((2, 0), (3, e1.code.lineAt(3).len))
    ide.flush()
    check ide.acts[aExtractProc].enabled
    ide.askText = proc(caption, prompt: string, value: var string): bool =
      value = "logSteps"
      true
    check ide.extractProc()
    check "proc logSteps(sum: auto) =" in e1.code.text
    check "  logSteps(sum)" in e1.code.text
    e1.code.undo()
    check e1.code.text == before

demo.finish()
