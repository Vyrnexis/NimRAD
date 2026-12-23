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
            """{"aSave":"Ctrl+D"}""", """{"aSave":"A"}""", """{"aSave":"Tab"}""", """{"aSave":[]}""",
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
