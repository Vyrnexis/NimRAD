## View Form as Text (Alt+F12): the third view of a form unit, the text of its
## form file. Entering it, applying edits (strictly), saving with text that does
## not build, disk changes, and inherited forms.
import std/[unittest, os, strutils]
import headless
import nimvcl
import nimvcl/dsl/props
import nimvcl/controls/inspector
import ide/[project, uniteditor, actions, formfile, mainform, session, fileio, bookmarks]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

# canonical, as the project folder is (macOS: /var is /private/var)
let root = canonicalPath(getTempDir()) / ("nimrad-ftext-" & $getCurrentProcessId())
removeDir root
createDir root

Application.init()
let host = newForm(nil, 1100, 700)
host.show()
host.syncMetrics()

var messages: seq[string]

func lf(s: string): string = s.replace("\r\n", "\n")

proc open(p: Project, unit = "unit1"): UnitEditor =
  result = newUnitEditor(p, unit, host)
  result.onMessage = proc(e: UnitEditor, msg: string) = messages.add msg
  check result.loadError == ""

proc setText(e: UnitEditor, a, b: string) =
  ## Replaces `a` by `b` in the text view (an edit like the user's).
  let t = e.formText.text
  check a in t
  e.formText.text = t.replace(a, b)
  e.formText.modified = true              # `text=` is not an edit; the user's typing is

proc caption(e: UnitEditor): string =
  let t = e.designNfmText
  let i = t.find("caption")
  if i < 0: "" else: t[i ..< t.find('\n', i)]

proc roundTrip() =
  let dir = root / "rt"
  let proj = newApplicationProject(dir, "rt")
  let path = dir / "unit1.nif"
  let e = proj.open()
  messages.setLen 0

  check not e.textViewVisible and e.formText == nil
  check e.viewFormAsText()
  check e.textViewVisible and not e.designerVisible
  check e.formText.text.lf == e.designNfmText.lf
  check "Form1" in e.formText.text
  check not e.modified
  check not e.formText.canUndo

  # no edits: back to the form, nothing changes
  let before = e.designNfmText
  check e.toggleFormText()
  check e.designerVisible and not e.textViewVisible and not e.modified
  check e.designNfmText == before

  # an edited caption reaches the designer and marks the form modified
  check e.viewFormAsText()
  e.setText("(caption \"Form1\")", "(caption \"Hello\")")
  check e.modified and e.designModified
  check e.viewFormAsForm()
  check e.designerVisible and not e.textViewVisible
  check "Hello" in e.caption
  check e.modified and e.designModified
  e.save()
  check not e.modified
  check "Hello" in readFile(path)
  check "Hello" in newUnitEditor(proj, "unit1", host).designNfmText

  # a text that does not build: the text view stays, the caret is at the error
  check e.viewFormAsText()
  let t = e.formText.text
  let lines = t.splitLines
  e.setText(lines[1], lines[1] & "\n" & "  (nosuchprop 1)")
  messages.setLen 0
  check not e.viewFormAsForm()
  check e.textViewVisible and not e.designerVisible
  check e.formText.caretPos.line == 2
  check messages.len > 0 and "nosuchprop" in messages[^1].toLowerAscii
  check "Hello" in e.caption                # the form is as it was
  check e.modified                          # the edits are not lost
  check not e.toggleFormText()              # again: same, still stays

  # saving it writes the text as it is; the designer does not keep stale content
  let bad = e.formText.text
  e.save()
  check readFile(path).lf == bad.lf
  check not e.hasDesigner and e.loadError.len > 0
  check e.textViewVisible and not e.modified
  e.save()
  check readFile(path).lf == bad.lf

  # fix it in the text view: the form comes back
  e.setText(lines[1] & "\n" & "  (nosuchprop 1)", lines[1])
  check e.viewFormAsForm()
  check e.hasDesigner and e.loadError == "" and e.designerVisible
  check e.modified
  e.save()
  check not e.modified
  check "nosuchprop" notin readFile(path)

suite "View Form as Text":
  test "enter, edit, apply, save, bad text":
    roundTrip()

  test "an emptied form text that did not reach the disk whole stays unsaved":
    let dir = root / "emptyform"
    let proj = newApplicationProject(dir, "emptyform")
    let path = dir / "unit1.nif"
    let e = proj.open()
    check e.viewFormAsText()
    e.formText.text = ""
    e.formText.modified = true
    e.save()
    check readFile(path) == ""
    check not e.modified
    e.keepUnsaved(path, "")               # the verification found another content there
    check e.modified and e.designModified
    e.save()                              # retried: the empty text is written again
    check readFile(path) == ""
    check not e.modified and not e.designModified

  test "F12 from the text view goes to the code; edits stay and apply on the way back":
    let proj = newApplicationProject(root / "f12", "f12")
    let e = proj.open()
    check e.viewFormAsText()
    e.setText("(caption \"Form1\")", "(caption \"Kept\")")
    e.toggleView()
    check not e.textViewVisible and not e.designerVisible and e.code.visible
    check e.modified                         # the unapplied text is not forgotten
    e.showDesigner()                         # applies it first
    check e.designerVisible and "Kept" in e.caption
    check e.modified

  test "split view applies the text first":
    let proj = newApplicationProject(root / "split", "split")
    let e = proj.open()
    check e.viewFormAsText()
    e.setText("(caption \"Form1\")", "(caption \"Both\")")
    check e.showSplitView()
    check e.splitView and not e.textViewVisible and "Both" in e.caption
    e.showCode()
    check e.viewFormAsText()
    e.setText("(caption \"Both\")", "(caption \"Both\"")
    check not e.showSplitView()
    check e.textViewVisible and not e.splitView

  test "saving from the text view applies the edits":
    let proj = newApplicationProject(root / "savetext", "savetext")
    let e = proj.open()
    check e.viewFormAsText()
    e.setText("(caption \"Form1\")", "(caption \"Saved\")")
    e.save()
    check not e.modified and "Saved" in readFile(root / "savetext" / "unit1.nif")
    check e.textViewVisible and e.hasDesigner and "Saved" in e.caption

  test "a form that failed to load can be fixed in the text view":
    let proj = newApplicationProject(root / "broken", "broken")
    let path = root / "broken" / "unit1.nif"
    writeFile(path, readFile(path).replace("(caption \"Form1\")", "(caption \"Form1\" 7)"))
    let e = newUnitEditor(proj, "unit1", host)
    check e.loadError.len > 0 and not e.hasDesigner
    check e.viewFormAsText()
    check "(caption \"Form1\" 7)" in e.formText.text
    check not e.viewFormAsForm()             # unchanged but still broken: the error is shown
    check e.textViewVisible
    e.setText("(caption \"Form1\" 7)", "(caption \"Fixed\")")
    check e.viewFormAsForm()
    check e.hasDesigner and e.loadError == "" and e.modified
    e.save()
    check "Fixed" in readFile(path)

  test "disk changes: an unedited text view follows, an edited one is a conflict":
    let proj = newApplicationProject(root / "disk", "disk")
    let path = root / "disk" / "unit1.nif"
    let e = proj.open()
    check e.viewFormAsText()
    sleep 1100                               # the stamp is size and time
    writeFile(path, readFile(path).replace("(caption \"Form1\")", "(caption \"Outside\")"))
    check e.diskChanged.nfm and not e.diskConflict
    check e.reloadCleanFromDisk.nfm
    check e.textViewVisible and "Outside" in e.formText.text and not e.modified
    # edited: nothing is reloaded, it is a conflict
    e.setText("(caption \"Outside\")", "(caption \"Mine\")")
    sleep 1100
    writeFile(path, readFile(path).replace("(caption \"Outside\")", "(caption \"Again\")"))
    check e.diskConflict
    check not e.reloadCleanFromDisk.nfm
    check "Mine" in e.formText.text
    check e.changedOnDisk.len == 1
    # an explicit reload takes the file and drops the edits
    check e.reloadFromDisk(nim = false, nfm = true)
    check "Again" in e.formText.text and not e.modified

  test "an inherited form shows and applies exactly its own file":
    let proj = newApplicationProject(root / "inh", "inh")
    discard proj.newInheritedFormUnit("unit1")
    let e = proj.open("unit2")
    check e.isInherited
    check e.viewFormAsText()
    check "(ancestor \"unit1.nif\")" in e.formText.text
    check "(object" notin e.formText.text or "(inherited" in e.formText.text
    check e.formText.text.lf == readFile(root / "inh" / "unit2.nif").lf
    e.setText("(ancestor \"unit1.nif\")", "(ancestor \"unit1.nif\")\n  (caption \"Child\")")
    check e.viewFormAsForm()
    check e.modified and "Child" in e.caption
    e.save()
    let text = readFile(root / "inh" / "unit2.nif")
    check "(ancestor \"unit1.nif\")" in text and "Child" in text
    check "(object :Button" notin text

  test "the Object Inspector shows nothing while the text view is shown":
    let proj = newApplicationProject(root / "insp", "insp")
    let e = proj.open()
    let insp = newObjectInspector(host)
    e.bindInspector(insp)
    check insp.targets.len == 1              # the form
    check e.viewFormAsText()
    check insp.targets.len == 0              # nothing to edit: the text replaces the form
    e.setText("(caption \"Form1\")", "(caption \"Typed\")")
    check e.viewFormAsForm()
    check insp.targets.len == 1 and "Typed" in e.caption
    e.showCode()                             # the code view is not the text view
    check insp.targets.len == 1
    check e.viewFormAsText()
    check insp.targets.len == 0
    e.showCode()
    check insp.targets.len == 1
    check e.viewFormAsText()
    check e.showSplitView()
    check insp.targets.len == 1
    e.unbindInspector()

  test "an error after non-ASCII text on its line puts the caret on the error":
    # NfmError columns and the editor's caret columns both count bytes
    let proj = newApplicationProject(root / "utf8", "utf8")
    let e = proj.open()
    check e.viewFormAsText()
    e.setText("(caption \"Form1\")", "(caption \"Ünïcödé\" 7)")
    check not e.viewFormAsForm()
    check e.textViewVisible
    let line = e.formText.lineAt(e.formText.caretPos.line)
    check "Ünïcödé" in line
    check e.formText.caretPos.col == line.find('"')     # the value the error names
    check e.formText.caretPos.col > 0

  test "Alt+F12 is listed in the shortcuts":
    var found = false
    for s in shortcutEntries():
      if s.key == "Alt+F12": found = true
    check found

suite "View Form as Text in the IDE":
  let ide = newIdeForm(settingsFile = root / "settings.json")
  ide.showWindow(1360, 860)
  ide.askSave = proc(unitName: string): SaveChoice = scDiscard
  doAssert ide.newApplication(root / "ide", "ide")

  test "the action toggles the view and follows the active editor":
    let e = ide.openUnit("unit1")
    ide.refreshActions()
    check ide.acts[aViewFormAsText].enabled and not ide.acts[aViewFormAsText].checked
    discard ide.acts[aViewFormAsText].execute()
    ide.refreshActions()
    check e.textViewVisible and ide.acts[aViewFormAsText].checked
    ide.editSelectAll()                      # edit commands act on the text view
    check e.formText.hasSelection
    discard ide.acts[aViewFormAsText].execute()
    check e.designerVisible and not e.textViewVisible

  test "the Object Inspector and the structure tree are empty in the text view":
    let e = ide.openUnit("unit1")
    e.showDesigner()
    ide.sync()
    check ide.treeComps.len > 0 and ide.inspector.targets.len > 0
    check ide.routeToDesigner
    discard ide.acts[aViewFormAsText].execute()
    ide.sync()
    check e.textViewVisible and not ide.routeToDesigner
    check ide.treeComps.len == 0 and ide.inspector.targets.len == 0
    discard ide.acts[aViewFormAsText].execute()
    ide.sync()
    check ide.treeComps.len > 0 and ide.inspector.targets.len > 0

  test "bookmarks and quick fixes leave the hidden code alone in the text view":
    let e = ide.openUnit("unit1")
    e.showCode()
    e.code.gotoLine(2)
    check ide.toggleBookmark(3)              # the code view: works
    check e.bookmarks.lineOf(3) == 2
    check not ide.toggleBookmark(3)          # off again
    check e.viewFormAsText()
    e.formText.gotoLine(1, 0)
    ide.refreshActions()
    check not ide.acts[aToggleBookmark3].enabled and not ide.acts[aQuickFix].enabled
    check not ide.toggleBookmark(3)
    check e.bookmarks.lineOf(3) < 0          # nothing stored for the form text's line
    check ide.status.panels[ord spMessage].text == "Bookmarks are for the code view"
    check not ide.quickFix()
    check ide.status.panels[ord spMessage].text == "Quick fixes are for the code view"
    check not e.codeShown
    e.showDesigner()
    check not e.textViewVisible

  test "a compiler error in the form file opens the text view at its line":
    let e = ide.openUnit("unit1")
    e.showCode()
    check ide.jumpTo(root / "ide" / "unit1.nif", 3, 2)
    check e.textViewVisible
    check e.formText.caretPos.line == 2 and e.formText.caretPos.col == 1

  test "a form file named through a symlinked folder finds its unit":
    # macOS: the project opened as /var/... and the compiler printing /private/var/...
    when not defined(windows):
      let link = root / "ide-link"
      createSymlink(root / "ide", link)
      defer: removeFile(link)
      let e = ide.openUnit("unit1")
      e.showCode()
      check ide.jumpTo(link / "unit1.nif", 3, 2)
      check e.textViewVisible
      check e.formText.caretPos.line == 2

removeSmokeProjects(root)
