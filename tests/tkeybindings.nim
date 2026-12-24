import std/[assertions, sequtils, strutils, os, tempfiles]
import nimvcl
import ide/[actions, keybindings]

let acts = newIdeActions(nil, nil)
acts.applyKeybindings("{}")
let original = acts[aSave].shortcut
acts.applyKeybindings("""{"aSave":["primary+F5","Alternate+F6"],"aFindUsages":null}""")
doAssert acts[aSave].shortcutLabel() == "Ctrl+F5 / Alt+F6"
doAssert acts[aFindUsages].shortcut == noShortcut
doAssert acts[aFindUsages].secondaryShortcuts.len == 0
doAssert shortcutEntries(acts).anyIt(it.key == "Unbound" and "aFindUsages" in it.hint)
for bad in ["[]", "{", "{} garbage", """{"aSave":false}""", """{"aSave":["F5",1]}""",
            """{"aSave":"F5","aSave":"F6"}""", """{"aSave":"F9"}""",
            """{"aSave":"Ctrl+D"}""", """{"aSave":"Ctrl+Shift+Y"}""",
            """{"aSave":"A"}""", """{"aSave":"Tab"}""", """{"aSave":[]}""",
            """{"aSave":"F5","unknown":null}"""]:
  doAssertRaises ValueError:
    acts.applyKeybindings(bad)
  doAssert acts[aSave].shortcutLabel() == "Ctrl+F5 / Alt+F6"
acts.applyKeybindings("{}")
doAssert acts[aSave].shortcut == original
doAssert acts[aFindUsages].hasShortcut(shortcut("Alt+F7"))

block disk:
  let root = createTempDir("nimrad-bindings-", "")
  defer: removeDir(root)
  let path = keybindingsPath(root / "settings.json")
  let profile = """{"aSave":"F5"}"""
  acts.saveKeybindings(path, profile, "", false)
  doAssert readFile(path) == profile
  doAssert acts[aSave].shortcut == shortcut("F5")
  writeFile(path, "broken")
  doAssert acts.reloadKeybindings(path).len > 0
  doAssertRaises CatchableError:
    acts.saveKeybindings(path, "{}", profile, true)
  doAssert readFile(path) == "broken"
  doAssert acts[aSave].shortcut == shortcut("F5")
  removeFile(path)
  doAssert acts.reloadKeybindings(path) == ""
  doAssert acts[aSave].shortcut == original
  when defined(posix):
    # a linked settings folder, and a linked profile inside it
    createDir(root / "real")
    createSymlink(root / "real", root / "linked")
    writeFile(root / "real" / "profile.json", "{}")
    createSymlink(root / "real" / "profile.json", root / "real" / "keybindings.json")
    let linkedPath = keybindingsPath(root / "linked" / "settings.json")
    acts.saveKeybindings(linkedPath, profile, "{}", true)
    doAssert readFile(root / "real" / "profile.json") == profile
    doAssert symlinkExists(root / "real" / "keybindings.json")
    doAssert acts[aSave].shortcut == shortcut("F5")
    doAssertRaises CatchableError:             # changed on disk: still refused
      acts.saveKeybindings(linkedPath, "{}", "{}", true)
    doAssert readFile(linkedPath) == profile
acts.list.free()

import ide/[mainform, session, uniteditor, ideform, idedialogs]

block dispatch:
  let root = createTempDir("nimrad-dispatch-", "")
  defer: removeDir(root)
  writeFile(root / "keybindings.json", """{"aSave":["Ctrl+Shift+F","F5"],"aFindInFiles":null,"aFind":null}""")
  Application.init()
  let ide = newIdeForm(settingsFile = root / "settings.json")
  ide.showWindow()
  doAssert ide.newApplication(root / "app", "app")
  let ed = ide.activeEditor
  ed.showCode()
  var saves = 0
  ide.acts[aSave].onExecute = proc(sender: Action) = inc saves
  ide.acts[aSave].enabled = true
  for k in [key('f'), keyF5]:
    var pressed = k
    ed.code.doKeyDown(pressed, if k == keyF5: {} else: {ssCtrl, ssShift})
    doAssert pressed == Key(0)
  doAssert saves == 2
  var findKey = key('f')
  ed.code.doKeyDown(findKey, {ssCtrl})
  doAssert not ed.code.findBarVisible
  ide.acts.applyKeybindings("{}")
  findKey = key('f')
  ed.code.doKeyDown(findKey, {ssCtrl})
  doAssert ed.code.findBarVisible
  let prevLoop = modalLoopProc
  var saved = false
  modalLoopProc = proc(f: Form) =
    var draft: Memo = nil
    var editBtn, saveBtn: Button = nil
    for c in f.children:
      if c of Memo: draft = Memo(c)
      if c of Panel:
        for child in Panel(c).children:
          if child of Button:
            let btn = Button(child)
            if btn.caption == "Edit JSON": editBtn = btn
            if btn.caption == "Save": saveBtn = btn
    doAssert draft != nil and editBtn != nil and saveBtn != nil
    editBtn.click()
    f.syncMetrics()
    discard f.paintIfDirty()
    doAssert draft.visible and saveBtn.enabled
    draft.text = """{"aRun":"F5"}"""
    saveBtn.click()
    doAssert not draft.visible
    saved = true
    f.modalResult = mrCancel
  try:
    showKeybindsDialog(ide)
  finally:
    modalLoopProc = prevLoop
  doAssert saved and ide.acts[aRun].shortcut == shortcut("F5")
  doAssert readFile(root / "keybindings.json") == """{"aRun":"F5"}"""
  ide.close()

import ide/[changebatch, occurrences, project]

block r5RedoSuppression:
  let root = createTempDir("nimrad-r5-", "")
  defer: removeDir(root)
  Application.init()
  let ide = newIdeForm(settingsFile = root / "settings.json", diskCheckDelay = 3600)
  ide.showWindow()
  ide.askSave = proc(unitName: string): SaveChoice = scDiscard
  ide.showError = proc(text: string) = raise newException(ValueError, text)
  defer: ide.close()
  doAssert ide.newApplication(root / "app", "app")
  let ed = ide.activeEditor
  ed.showCode()
  let orig = ed.code.text
  ed.code.insertAt((0, 0), "#!")
  doAssert ed.code.text == "#!" & orig
  ed.code.undo()
  doAssert ed.code.text == orig

  # 1. Unbind aRedo: Ctrl+Y, Ctrl+Shift+Y, and Ctrl+Shift+Z must all be suppressed
  ide.acts.applyKeybindings("""{"aRedo":null}""")
  for (k, sh) in [(key('y'), {ssCtrl}), (key('y'), {ssCtrl, ssShift}),
                  (key('z'), {ssCtrl, ssShift})]:
    var pressed = k
    ed.code.doKeyDown(pressed, sh)
    doAssert pressed == Key(0), "expected suppressed key for " & $shortcut(k, sh)
    doAssert ed.code.text == orig, "local redo ran for " & $shortcut(k, sh)

  # 2. Move aRedo to Ctrl+Shift+R: old aliases stay suppressed, new key redoes
  ide.acts.applyKeybindings("""{"aRedo":"Ctrl+Shift+R"}""")
  var oldY = key('y')
  ed.code.doKeyDown(oldY, {ssCtrl})
  doAssert oldY == Key(0) and ed.code.text == orig
  var oldShiftY = key('y')
  ed.code.doKeyDown(oldShiftY, {ssCtrl, ssShift})
  doAssert oldShiftY == Key(0) and ed.code.text == orig
  var oldShiftZ = key('z')
  ed.code.doKeyDown(oldShiftZ, {ssCtrl, ssShift})
  doAssert oldShiftZ == Key(0) and ed.code.text == orig
  var movedKey = key('r')
  ed.code.doKeyDown(movedKey, {ssCtrl, ssShift})
  doAssert movedKey == Key(0) and ed.code.text == "#!" & orig

  # 3. Pending shared history undo/redo respects unbind, move, and reset
  let unit1Path = ide.project.nimPathOf(ide.project.units[ide.project.findUnit("unit1")])
  let otherPath = ide.project.dir / "other.nim"
  writeFile(otherPath, "echo token\n")
  doAssert ide.addToProject(otherPath)
  let otherTab = ide.editorOf("other")
  if otherTab != nil: doAssert ide.closeEditor(otherTab, promptSave = false)
  let edTextBefore = ed.code.text
  let plans = @[FileRenamePlan(
    file: otherPath,
    edits: @[TextEditSpan(line: 0, col: 5, endLine: 0, endCol: 10, newText: "item")])]
  let batch = ide.prepareRename(plans, "token", "item")
  batch.replacement = true
  doAssert ide.applyBatch(batch)
  doAssert ide.changeHistory.len == 1
  doAssert readFile(otherPath) == "echo item\n"
  # Undo via Ctrl+Z steps shared history back
  var undoKey = key('z')
  ed.code.doKeyDown(undoKey, {ssCtrl})
  doAssert undoKey == Key(0) and batch.undone and readFile(otherPath) == "echo token\n"
  # While aRedo is moved, Ctrl+Y and Ctrl+Shift+Y do NOT redo shared history
  oldY = key('y')
  ed.code.doKeyDown(oldY, {ssCtrl})
  doAssert oldY == Key(0) and batch.undone and readFile(otherPath) == "echo token\n"
  oldShiftY = key('y')
  ed.code.doKeyDown(oldShiftY, {ssCtrl, ssShift})
  doAssert oldShiftY == Key(0) and batch.undone and readFile(otherPath) == "echo token\n"
  # Moved key Ctrl+Shift+R redoes shared history
  movedKey = key('r')
  ed.code.doKeyDown(movedKey, {ssCtrl, ssShift})
  doAssert movedKey == Key(0) and not batch.undone and readFile(otherPath) == "echo item\n"
  # Reset to defaults: Ctrl+Z undoes, Ctrl+Shift+Y and Ctrl+Y redo shared history
  ide.acts.applyKeybindings("{}")
  undoKey = key('z')
  ed.code.doKeyDown(undoKey, {ssCtrl})
  doAssert undoKey == Key(0) and batch.undone and readFile(otherPath) == "echo token\n"
  var shiftY = key('y')
  ed.code.doKeyDown(shiftY, {ssCtrl, ssShift})
  doAssert shiftY == Key(0) and not batch.undone and readFile(otherPath) == "echo item\n"
  undoKey = key('z')
  ed.code.doKeyDown(undoKey, {ssCtrl})
  doAssert undoKey == Key(0) and batch.undone and readFile(otherPath) == "echo token\n"
  var plainY = key('y')
  ed.code.doKeyDown(plainY, {ssCtrl})
  doAssert plainY == Key(0) and not batch.undone and readFile(otherPath) == "echo item\n"
  doAssert ed.code.text == edTextBefore and fileExists(unit1Path)

block r11StarterHints:
  let root = createTempDir("nimrad-r11-", "")
  defer: removeDir(root)
  let cfg = root / "settings.json"
  let kbPath = keybindingsPath(cfg)
  writeFile(kbPath, """{"aMaximizeEditor":null,"aOpenProject":"F5"}""")
  Application.init()
  let ide = newIdeForm(settingsFile = cfg, width = 1200, height = 760)
  ide.showWindow(1200, 760)
  ide.askSave = proc(unitName: string): SaveChoice = scDiscard
  ide.showError = proc(text: string) = raise newException(ValueError, text)
  defer: ide.close()
  ide.startup(defaultDir = root / "Project1")
  let strip = ide.starterStrip
  doAssert strip != nil
  var focusBtn, openBtn: Button = nil
  for c in strip.children:
    if c.name == "firstRunFocus": focusBtn = Button(c)
    if c.name == "firstRunOpen": openBtn = Button(c)
  doAssert focusBtn != nil and openBtn != nil
  # Initial hints reflect loaded profile (unbound vs remapped)
  doAssert "Shift+Ctrl+F12" notin focusBtn.hint
  doAssert "Ctrl+Shift+F12" notin focusBtn.hint
  doAssert "(F5)" in openBtn.hint
  # Apply updates hints live
  ide.acts.applyKeybindings("""{"aMaximizeEditor":"Alt+F10","aOpenProject":null}""")
  doAssert "(Alt+F10)" in focusBtn.hint
  doAssert "F5" notin openBtn.hint and "Ctrl+F11" notin openBtn.hint
  # Reload from disk updates hints live
  writeFile(kbPath, """{"aMaximizeEditor":"Alt+F9","aOpenProject":"Alt+F10"}""")
  doAssert ide.acts.reloadKeybindings(kbPath) == ""
  doAssert "(Alt+F9)" in focusBtn.hint
  doAssert "(Alt+F10)" in openBtn.hint
  # Reset (empty JSON) restores default shortcut labels
  ide.acts.applyKeybindings("{}")
  doAssert "(Ctrl+Shift+F12)" in focusBtn.hint
  doAssert "(Ctrl+F11)" in openBtn.hint
