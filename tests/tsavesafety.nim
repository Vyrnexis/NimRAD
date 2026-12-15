## Save commands must agree on conflicts, even before the idle disk poll.
import std/[os, strutils, tempfiles, assertions]
import nimvcl
import ide/[mainform, uniteditor, session]

let root = createTempDir("nimrad-save-", "")
Application.init()
let ide = newIdeForm(settingsFile = root / "settings.json", diskCheckDelay = 3600)
ide.showWindow(1200, 800)
ide.showError = proc(text: string) = raise newException(ValueError, text)
ide.askSave = proc(name: string): SaveChoice = scDiscard
var prompts: seq[string]
ide.askOverwrite = proc(text: string): bool =
  prompts.add text
  false

block saveFromOtherTab:
  let dir = root / "Tabs"
  doAssert ide.newApplication(dir, "Tabs")
  let ed = ide.openUnit("unit1")
  let other = ide.newForm()
  ide.settle()
  doAssert ide.activeEditor == other
  ed.code.insertAt((0, 0), "# mine\n")
  let path = dir / "unit1.nim"
  writeFile(path, "# theirs\n")
  let r = ide.pages.tabRect(ide.editors.find(ed))
  ide.pages.onMouseDown(ide.pages, mbRight, {}, r.x + r.w/2, r.y + r.h/2)
  let menu = ide.pages.popupMenu
  menu.onPopup(menu)
  for item in menu.items:
    if item.caption == "Save": item.click()
  doAssert prompts.len == 1 and "unit1.nim" in prompts[0]
  doAssert ed.modified and ed.code.text.startsWith("# mine")
  doAssert readFile(path) == "# theirs\n"
  doAssert ide.closeProject()

removeDir(root)
