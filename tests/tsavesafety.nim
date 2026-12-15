## Save commands must agree on conflicts, even before the idle disk poll.
import std/[os, strutils, tempfiles, assertions]
import nimvcl
import ide/[mainform, project, uniteditor, session, builder]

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

block externalProject:
  let dir = root / "Settings"
  doAssert ide.newApplication(dir, "Settings")
  let path = ide.project.filePath
  let original = readFile(path)
  let external = original.replace("\"defines\": []", "\"defines\": [\"outside\"]")
  doAssert external != original
  writeFile(path, external)
  prompts.setLen 0
  doAssert not ide.saveAll()
  doAssert not ide.run()
  let program = readFile(ide.project.mainPath)
  doAssert ide.newForm() == nil
  doAssert not fileExists(dir / "unit2.nim")
  doAssert readFile(ide.project.mainPath) == program
  doAssert not ide.closeProject()
  doAssert prompts.len == 4 and path.extractFilename in prompts[0]
  doAssert readFile(path) == external
  doAssertRaises(ProjectError): ide.project.save()
  doAssertRaises(ProjectError): ide.project.renameProject("Renamed")
  doAssert readFile(path) == external
  ide.askOverwrite = proc(text: string): bool = true
  doAssert ide.closeProject()
  doAssert readFile(path) == external
  doAssert ide.openProject(path)
  doAssert ide.project.defines == @["outside"]
  writeFile(path, original)
  ide.project.defines.add "mine"
  ide.askOverwrite = proc(text: string): bool =
    writeFile(path, original & " ")
    true
  doAssert not ide.saveAll()  # the confirmation was for the earlier version
  doAssert readFile(path) == original & " "
  ide.askOverwrite = proc(text: string): bool = true
  doAssert ide.saveAll()
  doAssert loadProject(path).defines == @["outside", "mine"]
  ide.project.save()
  doAssert ide.closeProject()

block generatedImports:
  let dir = root / "Imports"
  doAssert ide.newApplication(dir, "Imports")
  let ed = ide.openUnit("unit1")
  doAssert ide.dropComponent("Button")
  doAssert ed.designModified and not ed.code.modified
  let path = dir / "unit1.nim"
  let form = readFile(dir / "unit1.nif")
  let external = readFile(path) & "\n# outside\n"
  writeFile(path, external)
  ide.askOverwrite = proc(text: string): bool =
    prompts.add text
    false
  prompts.setLen 0
  doAssert not ide.trySave(ed)
  doAssert prompts.len == 1 and "unit1.nim" in prompts[0]
  doAssert readFile(path) == external and readFile(dir / "unit1.nif") == form
  doAssert ed.designModified and not ed.code.modified
  doAssert ide.checkDiskChanges(force = true) == 1
  doAssert ide.trySave(ed)
  doAssert "# outside" in readFile(path) and "controls/button" in readFile(path)
  doAssert ide.closeProject()

block pendingFormText:
  let dir = root / "Bindings"
  doAssert ide.newApplication(dir, "Bindings")
  let ed = ide.openUnit("unit1")
  doAssert ide.dropComponent("Button")
  ide.settle()
  ide.doubleClick ed.designedForm.children[0].controlCenter
  doAssert ed.viewFormAsText()
  ed.formText.text = ed.formText.text.replace("(caption \"Form1\")", "(caption \"Changed\")")
  ed.formText.modified = true
  let path = dir / "unit1.nim"
  let original = readFile(path)
  writeFile(path, original & "# external\n")
  let code = ed.code.text
  let text = ed.formText.text
  doAssert "Button1Click" in code and "Button1Click" in text
  doAssert not ide.trySave(ed)
  doAssert ed.code.text == code and ed.formText.text == text and ed.textPending
  ide.askOverwrite = proc(text: string): bool = true
  doAssert ide.saveAll()
  doAssert "Changed" in readFile(dir / "unit1.nif")
  doAssert "Button1Click" notin readFile(path)
  doAssert "Button1Click" notin readFile(dir / "unit1.nif")
  doAssert "Button1Click" notin ed.formText.text
  doAssert ide.project.compileProjectSync().ok
  doAssert ide.closeProject()

removeDir(root)
