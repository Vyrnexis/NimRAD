## Alternate undo branches of one code editor (`undobranches`): the text an
## edit after Undo discards is kept exactly, without undoing or redoing
## anything in the editor, and bounded.
import std/[unittest, strutils, random, os]
import nimvcl
import ide/undobranches

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

type Rig = object
  ed: CodeEdit
  k: BranchKeeper

proc rig(text: string): Rig =
  let ed = newCodeEdit()
  ed.text = text
  Rig(ed: ed, k: newBranchKeeper(ed))

proc put(r: Rig, line, col: int, s: string) =
  discard r.ed.model.replace((line, col), (line, col), s, ekOther)

proc cut(r: Rig, a, b: CodePos) =
  discard r.ed.model.replace(a, b, "", ekOther)

proc texts(r: Rig): seq[string] =
  for b in r.k.branches: result.add b.text

suite "undo branches":
  setup:
    branchLimits = defaultBranchLimits()

  test "an edit after Undo keeps the discarded text exactly":
    let r = rig("a\nb\nc")
    r.put(0, 1, "1")
    r.put(1, 1, "2")
    r.put(2, 1, "3")
    let tip = r.ed.text
    check tip == "a1\nb2\nc3"
    check r.ed.undo()
    check r.ed.undo()
    check r.ed.text == "a1\nb\nc"
    check r.k.inExcursion
    check r.k.count == 0
    r.put(0, 0, "X")
    check r.k.count == 1
    check not r.k.inExcursion
    check r.texts == @[tip]
    check r.k.branches[0].lineCount == 3
    check not r.k.branches[0].coordinated

  test "Redo back to the newest state keeps nothing":
    let r = rig("a")
    r.put(0, 1, "b")
    r.put(0, 2, "c")
    check r.ed.undo()
    check r.ed.redo()
    check not r.k.inExcursion
    r.put(0, 3, "d")
    check r.k.count == 0

  test "Undo, a partial Redo and an edit keep the newest state":
    let r = rig("a")
    r.put(0, 1, "b")
    r.put(0, 2, "c")
    r.put(0, 3, "d")
    check r.ed.undo()
    check r.ed.undo()
    check r.ed.undo()
    check r.ed.redo()
    check r.k.inExcursion
    r.put(0, 0, "X")
    check r.texts == @["abcd"]

  test "steps made of several splices and line breaks are inverted":
    let r = rig("one\ntwo\nthree\nfour")
    let m = r.ed.model
    m.beginGroup()
    discard m.replaceInGroup((0, 1), (0, 1), "\nXX\nYY")
    discard m.replaceInGroup((3, 0), (4, 2), "")
    discard m.replaceInGroup((2, 0), (2, 0), "q\n")
    m.endGroup()
    r.put(0, 0, "!")
    let tip = r.ed.text
    check r.ed.undo()
    check r.ed.undo()
    r.put(0, 0, "Z")
    check r.texts == @[tip]

  test "the same text again is not a branch, and equal texts are one branch":
    let r = rig("a")
    r.put(0, 1, "x")
    check r.ed.undo()
    r.put(0, 1, "x")                 # the text of the tip again: nothing was lost
    check r.k.count == 0
    check r.ed.undo()
    r.put(0, 1, "y")                 # "ax" is a branch
    check r.texts == @["ax"]
    check r.ed.undo()
    r.put(0, 1, "x")                 # "ay" is a branch
    check r.ed.undo()
    r.put(0, 1, "y")                 # "ax" again: one branch, the newest
    check r.texts == @["ax", "ay"]
    check r.k.branches[0].serial == 3

  test "the discarded tip equals the text before the first Undo, every time":
    var rng = initRand(7)
    var hits = 0
    for round in 0 ..< 80:
      let r = rig("a\nb\nc\nd")
      let m = r.ed.model
      for i in 0 ..< 1 + rng.rand(6):
        let l = rng.rand(m.lineCount - 1)
        let c = rng.rand(m.lineLen(l))
        discard m.replace((l, c), (l, c), ["x", "y\nz", "\n", "w"][rng.rand(3)], ekOther)
      let tip = r.ed.text
      for i in 0 ..< 1 + rng.rand(m.canUndo.int * 5):
        discard r.ed.undo()
      for i in 0 ..< rng.rand(3):
        discard r.ed.redo()
      let hadRedo = m.canRedo
      discard m.replace((0, 0), (0, 0), "NEW", ekOther)
      if hadRedo and tip != r.ed.text:
        check r.texts == @[tip]
        inc hits
      elif not hadRedo:
        check r.k.count == 0
      check r.k.skipped == 0
    check hits > 20

  test "a load clears the branches":
    let r = rig("a")
    r.put(0, 1, "b")
    check r.ed.undo()
    r.put(0, 1, "c")
    check r.k.count == 1
    r.ed.text = "fresh"
    check r.k.count == 0
    check not r.k.inExcursion

  test "branches are bounded by count, size and text size":
    branchLimits.maxBranches = 3
    let r = rig("")
    for i in 0 ..< 6:
      r.put(0, 0, "a" & $i)
      check r.ed.undo()
      r.put(0, 0, "b" & $i)
    check r.k.count == 3
    check r.k.branches[0].serial == 6          # newest first
    check r.k.branches[2].serial == 4
    branchLimits = defaultBranchLimits()
    branchLimits.maxBytes = 25
    let r3 = rig("")
    for i in 0 ..< 5:
      r3.put(0, 0, "0123456789")
      check r3.ed.undo()
      r3.put(0, 0, $i)
    check r3.k.count in 1 .. 2
    branchLimits = defaultBranchLimits()
    branchLimits.maxText = 20
    let r4 = rig("x")
    r4.put(0, 1, repeat('z', 40))
    check r4.ed.undo()
    r4.put(0, 0, "q")
    check r4.k.count == 0
    check r4.k.skipped == 1

  test "an oversized tip makes no branch, however many Undos follow":
    branchLimits.maxText = 10
    let r = rig("a")
    r.put(0, 1, "b")
    r.put(0, 2, repeat("c", 20))                # the tip: too large to keep
    check r.ed.undo()
    check r.k.skipped == 1
    check r.k.inExcursion                       # tracked, though nothing is kept
    check r.ed.undo()                           # "ab" is no tip: the excursion goes on
    check r.k.skipped == 1
    r.put(0, 0, "x")
    check r.k.count == 0
    check not r.k.inExcursion
    # Redo back to the tip ends the excursion; a later one is a fresh start
    let s = rig("a")
    s.put(0, 1, "b")
    s.put(0, 2, repeat("c", 20))
    check s.ed.undo()
    check s.ed.undo()
    check s.ed.redo()
    check s.ed.redo()
    check not s.k.inExcursion
    check s.ed.undo()                           # still too large: skipped again
    check s.ed.undo()
    s.put(0, 0, "y")
    check s.k.count == 0
    # a small tip after an oversized excursion is kept as usual
    branchLimits = defaultBranchLimits()
    let t = rig("a")
    t.put(0, 1, "b")
    check t.ed.undo()
    t.put(0, 1, "z")
    check t.texts == @["ab"]

  test "a splice over the text limit is counted before it is copied":
    branchLimits.maxText = 100
    let r = rig(repeat("x", 90) & "\n" & repeat("y", 90))
    # what the model reports just before a splice: one huge deletion
    r.ed.model.onSplice((0, 0), (1, 90), "")
    check r.k.heldBytes == 0                    # nothing of it was copied
    let small = rig("abc")
    small.ed.model.onSplice((0, 0), (0, 2), "q")
    check small.k.heldBytes == 3
    # and the same through real edits: no branch, the excursion skipped
    let t = rig(repeat("x", 150))
    branchLimits.maxText = 100
    t.cut((0, 0), (0, 150))
    check t.ed.undo()
    check t.k.skipped == 1
    t.put(0, 0, "q")
    check t.k.count == 0
    # several splices that add up: the one that crosses the limit is not kept
    branchLimits.maxText = 100
    let u = rig(repeat("a", 60))
    u.ed.model.onSplice((0, 0), (0, 60), "")
    check u.k.heldBytes == 60
    u.ed.model.onSplice((0, 0), (0, 60), "")
    check u.k.heldBytes == 0                    # 60 + 60 > 100: lost, not kept

  test "the saved text is identifiable":
    let r = rig("a")
    r.put(0, 1, "b")
    r.ed.markSaved()
    r.k.noteModified(false)
    check r.ed.undo()
    r.k.noteModified(r.ed.modified)
    r.put(0, 1, "c")
    r.k.noteModified(true)
    check r.k.branches[0].saved
    r.put(0, 2, "d")
    check r.ed.undo()
    check r.ed.undo()
    r.put(0, 0, "e")
    check not r.k.branches[0].saved              # an unsaved tip

  test "coordinated steps are flagged by where they lie":
    let r = rig("a")
    r.put(0, 1, "b")
    r.put(0, 2, "c")
    r.put(0, 3, "d")
    let mid = r.ed.model.undoTopId - 1           # the step that made "abc"
    r.k.noteCoordinated(mid)
    check r.ed.undo()
    check r.ed.undo()                            # back at the step before `mid`
    r.put(0, 0, "X")
    check r.k.branches[0].coordinated
    # a step before the point the branch left the history is shared, not the branch's
    let s = rig("a")
    s.put(0, 1, "b")
    s.k.noteCoordinated(s.ed.model.undoTopId)
    s.put(0, 2, "c")
    check s.ed.undo()
    s.put(0, 2, "Z")
    check s.k.count == 1
    check not s.k.branches[0].coordinated
    # an edit of closed files only follows the step it is anchored to
    let t = rig("a")
    t.put(0, 1, "b")
    t.put(0, 2, "c")
    t.k.noteCoordinated(t.ed.model.undoTopId - 1, diskOnly = true)
    check t.ed.undo()
    check t.ed.undo()
    t.put(0, 0, "Y")
    check t.k.branches[0].coordinated

  test "a branch records the coordinated edits of the history it left":
    var one, two: RootRef
    new one
    new two
    let r = rig("a")
    r.put(0, 1, "b")
    r.k.noteCoordinated(r.ed.model.undoTopId, owner = one)
    r.put(0, 2, "c")
    r.k.noteCoordinated(r.ed.model.undoTopId, owner = two)
    r.put(0, 3, "d")
    check r.ed.undo()
    r.put(0, 3, "e")                             # leaves the history after `two`
    check r.k.branches[0].ancestry == @[one, two]
    check not r.k.branches[0].coordinated
    check r.ed.undo()
    check r.ed.undo()                            # back before `two`
    r.put(0, 2, "f")
    check r.k.branches[0].ancestry == @[one]
    check r.k.branches[0].coordinated            # `two` is in the branch itself
    # an edit of closed files follows the step it is anchored to
    let t = rig("a")
    t.put(0, 1, "b")
    t.k.noteCoordinated(t.ed.model.undoTopId, diskOnly = true, owner = one)
    t.put(0, 2, "c")
    t.put(0, 3, "d")
    check t.ed.undo()
    t.put(0, 3, "e")
    check t.k.branches[0].ancestry == @[one]
    check not t.k.branches[0].coordinated

  proc manyEdits(r: Rig, owner: RootRef, n: int) =
    ## An edit of `owner`, then `n` more coordinated steps (one mark each).
    r.put(0, 1, "b")
    r.k.noteCoordinated(r.ed.model.undoTopId, owner = owner)
    for i in 1 .. n:
      r.put(0, 1, "x")
      r.k.noteCoordinated(r.ed.model.undoTopId)
    r.put(0, 1, "y")                             # a plain step on top
    check r.ed.undo()
    r.put(0, 0, "Z")                             # leaves the history after them all

  test "a coordinated step still in the history keeps its mark however many follow":
    var one: RootRef
    new one
    let r = rig("a")
    r.manyEdits(one, 2100)                       # the model keeps 10,000 steps
    check r.k.count == 1
    check r.k.branches[0].ancestry == @[one]
    check not r.k.branches[0].coordinated

  test "a mark dropped while its step may still be in the history makes branches refuse":
    var one: RootRef
    new one
    branchLimits.maxMarks = 3                    # far below the steps the model keeps
    let r = rig("a")
    r.manyEdits(one, 8)
    check r.k.count == 1
    check r.k.branches[0].coordinated            # `one` may be in its history: no restore

  test "a mark is dropped quietly once the history cannot hold its step":
    var one: RootRef
    new one
    branchLimits.maxMarks = 3
    let r = rig("a")
    r.ed.model.maxUndoSteps = 3                  # three newer steps push `one` out
    r.manyEdits(one, 8)
    check r.k.count == 1
    check not r.k.branches[0].coordinated
    check one notin r.k.branches[0].ancestry

  test "discarded coordinated steps flag no later branch":
    let r = rig("a")
    r.put(0, 1, "b")
    r.k.noteCoordinated(r.ed.model.undoTopId)    # step 1 is a project-wide edit
    check r.ed.undo()
    r.put(0, 1, "X")                             # abandons it: branch 1 holds it
    check r.k.branches[0].coordinated
    check r.ed.undo()
    r.put(0, 1, "Y")                             # abandons "aX": unrelated to the edit
    check r.k.count == 2
    check r.k.branches[0].text == "aX"
    check not r.k.branches[0].coordinated        # the old step is not in its history
    check r.k.branches[1].coordinated            # still the branch that had it
    # a disk-only step after a discarded step goes the same way
    let t = rig("a")
    t.put(0, 1, "b")
    t.k.noteCoordinated(t.ed.model.undoTopId, diskOnly = true)
    t.put(0, 2, "c")
    check t.ed.undo()
    check t.ed.undo()
    t.put(0, 0, "Y")
    check t.k.branches[0].coordinated
    check t.ed.undo()
    t.put(0, 0, "Z")
    check not t.k.branches[0].coordinated

  test "dropped redo steps of a rolled back edit are no branch":
    let r = rig("a")
    r.put(0, 1, "b")
    check r.ed.undo()
    check r.ed.model.dropRedoTop()
    r.k.cancelExcursion()
    r.put(0, 0, "x")
    check r.k.count == 0

  test "drop removes one branch":
    let r = rig("a")
    r.put(0, 1, "b")
    check r.ed.undo()
    r.put(0, 1, "c")
    check r.k.count == 1
    let serial = r.k.branches[0].serial
    r.k.drop serial
    check r.k.count == 0
    check r.k.find(serial) == nil
