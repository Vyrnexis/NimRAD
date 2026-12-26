## NIF form files (`.nif`) in the IDE, the only form file format: new forms,
## saving, inherited forms, the designer clipboard, the retired `.nfm` files
## (Project > Convert Forms to NIF and the question asked when a project that
## still has them is opened).
import std/[unittest, os, osproc, strutils, sequtils, algorithm, json]
import headless
import nimvcl
import nimvcl/dsl/[props, nfmsyntax, nifform]
import nimvcl/controls/inspector
import ide/[project, builder, uniteditor, mainform, actions, session, formfile, ideform]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

let root = getTempDir() / ("nimrad-nif-" & $getCurrentProcessId())
removeDir root
createDir root

Application.init()

proc newHost(): Form =
  result = newForm(nil, 1100, 700)
  result.show()
  result.syncMetrics()

proc ev(f: Form, kind: EventKind, p: PointF, clicks = 1) =
  Application.dispatch(PlatformEvent(kind: kind, windowId: f.win.id, x: p.x, y: p.y,
                                     button: mbLeft, clicks: clicks))

proc click(f: Form, p: PointF, clicks = 1) =
  discard f.paintIfDirty()
  f.ev(ekMouseDown, p, clicks)
  f.ev(ekMouseUp, p, clicks)

proc center(c: Control): PointF =
  pointF(c.formOrigin.x + c.width / 2, c.formOrigin.y + c.height / 2)

proc find(e: UnitEditor, name: string): Control =
  for (c, _) in e.componentTree:
    if c.name == name and c of Control: return Control(c)

proc smoke(p: Project): tuple[output: string, exitCode: int] =
  headlessCmd(quoteShell(p.exePath) & " --smoke")

proc compiles(p: Project): bool =
  let r = p.compileProjectSync()
  if not r.ok: echo r.lines.join("\n")
  r.ok

let host = newHost()
let insp = newObjectInspector(host)
insp.align = alRight
insp.width = 300

proc newProject2(dir: string): Project =
  newApplicationProject(dir, dir.extractFilename)

proc dropButton(e: UnitEditor, x = 40.0'f32): Control =
  let body = e.designedForm
  e.beginCreate "Button"
  host.click(pointF(body.formOrigin.x + x, body.formOrigin.y + 40))
  e.find("Button1")

suite "formfile helpers":
  test "extensions and parsing (nimvcl's parseFormText and parseFormFile)":
    check isFormFile("a/unit1.nif") and isFormFile("unit1.NIF")
    check not isFormFile("unit1.nfm") and not isFormFile("unit1.nim")
    let nif = "(.nif27)\n(form :Form1 Form\n  (caption \"x\"))\n"
    check parseFormText(nif).name == "Form1"
    check parseFormText(nif, "f.nif").name == "Form1"
    # the retired format: text with no file name is NIF, a .nfm file name is refused
    expect NfmError: discard parseFormText("object Form1: Form\n  caption = 'x'\nend\n")
    expect NfmError: discard parseFormText(nif, "f.nfm")

suite "new forms are NIF":
  var proj: Project
  test "a new application has unit1.nif and a loadForm line for it":
    proj = newApplicationProject(root / "app", "app")
    check fileExists(root / "app" / "unit1.nif") and not fileExists(root / "app" / "unit1.nfm")
    check readFile(root / "app" / "unit1.nif").startsWith("(.nif27)")
    let nim = readFile(root / "app" / "unit1.nim")
    check "loadForm Form1, \"unit1.nif\"" in nim and "unit1.nfm" notin nim
    check proj.nfmPathOf(proj.units[0]).endsWith("unit1.nif")
    check loadProject(proj.filePath).units[0].nfmPath == "unit1.nif"
    check proj.nfmFormUnits.len == 0

  test "edit, save, reopen, build and run a NIF form":
    let e = newUnitEditor(proj, "unit1", host)
    check e.loadError == ""
    e.bindInspector(insp)
    let b = e.dropButton()
    check b != nil
    check insp.setValue("caption", pvString("Go"))
    host.click(b.center, 2)                     # the Button1Click stub
    discard e.code.insertAt((e.code.caretLine, 2), "# mine\n  ")
    e.save()
    check not e.modified
    let text = readFile(root / "app" / "unit1.nif")
    check text.startsWith("(.nif27)\n(form :Form1 Form")
    check "(object :Button1 Button" in text
    check "(onClick Button1Click)" in text
    check "(caption \"Go\")" in text
    check not fileExists(root / "app" / "unit1.nfm")
    # round trip: the same form again, saved byte for byte
    let e2 = newUnitEditor(proj, "unit1", host)
    check e2.loadError == ""
    check Button(e2.find("Button1")).caption == "Go"
    e2.save()
    check readFile(root / "app" / "unit1.nif") == text
    check proj.compiles()
    let (o, c) = smoke(proj)
    check c == 0
    if c != 0: echo o

  test "an inherited NIF descendant keeps only the differences and names the .nif ancestor":
    let u = proj.newInheritedFormUnit("unit1")
    check u.name == "unit2" and u.ancestor == "unit1"
    check readFile(root / "app" / "unit2.nif").contains("(ancestor \"unit1.nif\")")
    let nim = readFile(root / "app" / "unit2.nim")
    check "loadForm Form2, \"unit2.nif\"" in nim and "unit1.nif" in nim
    check proj.compiles()
    let e = newUnitEditor(proj, "unit2", host)
    check e.loadError == ""
    let b = e.find("Button1")
    check b != nil and b.inherited
    e.bindInspector(insp)
    e.selectComponent(b)
    check insp.setValue("caption", pvString("Hello"))
    e.save()
    let text = readFile(root / "app" / "unit2.nif")
    check "(ancestor \"unit1.nif\")" in text
    check "(inherited :Button1 Button" in text and "(caption \"Hello\")" in text
    check "(object :Button1" notin text
    let again = newUnitEditor(proj, "unit2", host)
    check Button(again.find("Button1")).caption == "Hello"
    again.save()
    check readFile(root / "app" / "unit2.nif") == text
    check proj.compiles()
    check proj.smoke().exitCode == 0
    # an ancestor change reaches the descendant
    let anc = root / "app" / "unit1.nif"
    writeFile(anc, readFile(anc).replace("(caption \"Form1\")", "(caption \"Ancestor says hi\")"))
    let e3 = newUnitEditor(proj, "unit2", host)
    check e3.loadError == ""
    check e3.find("Button1") != nil and Button(e3.find("Button1")).caption == "Hello"
    check "Ancestor says hi" notin readFile(root / "app" / "unit2.nif")

  test "renaming a unit keeps the .nif extension and the descendant's ancestor reference":
    proj.renameUnit("unit1", "base")
    check fileExists(root / "app" / "base.nif") and not fileExists(root / "app" / "unit1.nif")
    check "loadForm Form1, \"base.nif\"" in readFile(root / "app" / "base.nim")
    check "(ancestor \"base.nif\")" in readFile(root / "app" / "unit2.nif")
    check proj.compiles()
    check proj.smoke().exitCode == 0

suite "the designer clipboard":
  test "controls move between forms as NIF text; retired .nfm text is not pasted":
    let proj = newProject2(root / "clipsrc")
    let a = newUnitEditor(proj, "unit1", host)
    a.bindInspector(insp)
    discard a.dropButton()
    let n = newProject2(root / "clip")
    let b = newUnitEditor(n, "unit1", host)
    check b.find("Button1") == nil
    a.selectComponent(a.find("Button1"))
    check a.copySelection()
    check Application.clipboard.startsWith("(.nif27)\n(form :nvclipboard Panel")
    check b.paste()
    check b.find("Button1") != nil
    b.save()
    check "(object :Button1 Button" in readFile(root / "clip" / "unit1.nif")
    let c = newUnitEditor(newProject2(root / "clip2"), "unit1", host)
    # a Windows clipboard may hand the clip back with CRLF line ends
    let crlf = Application.clipboard.replace("\n", "\r\n")
    check "\r\n" in crlf
    check c.pasteText(crlf)
    check c.find("Button1") != nil
    let c2 = newUnitEditor(newProject2(root / "clip3"), "unit1", host)
    check not c2.pasteText("object nvclipboard: Panel\n  object Button1: Button\n  end\nend\n")
    check c2.find("Button1") == nil

  test "a copy that gets a new name takes object references along, not enum values":
    let u = newUnitEditor(newProject2(root / "clip4"), "unit1", host)
    let clip = "(.nif27)\n(form :nvclipboard Panel\n" &
      "  (object :taRight Label (alignment taRight))\n" &
      "  (object :Label9 Label (focusControl taRight))\n)\n"
    check u.pasteText(clip)
    check u.pasteText(clip)
    let (copy, other) = (u.find("Label1"), u.find("Label2"))     # the new names
    require copy != nil and other != nil
    check Label(copy).alignment == taRight
    check Label(other).focusControl == Control(copy)

suite "the IDE":
  test "new application, New Form and New Inherited Form create .nif":
    let ide = newIdeForm(settingsFile = root / "settings-a.json")
    ide.showWindow(1360, 860)
    var errors: seq[string]
    ide.showError = proc(text: string) = errors.add text
    check ide.newApplication(root / "ide", "ideapp")
    check fileExists(root / "ide" / "unit1.nif")
    check ide.newForm() != nil
    check fileExists(root / "ide" / "unit2.nif")
    check ide.newInheritedForm("unit1") != nil
    check fileExists(root / "ide" / "unit3.nif")
    check readFile(root / "ide" / "unit3.nif").contains("(ancestor \"unit1.nif\")")
    check "loadForm Form3, \"unit3.nif\"" in readFile(root / "ide" / "unit3.nim")
    check errors.len == 0
    check ide.project.compileProjectSync().ok
    # the breadcrumb of the designer names the real file
    check ide.activeEditor.unitName == "unit3"
    ide.activeEditor.showDesigner()
    ide.updateBreadcrumbs()
    check ide.breadcrumbsLabel.caption.startsWith("unit3.nif")
    ide.showWindow()

# Retired `.nfm` projects. `newApplicationProject` only makes NIF forms, so a legacy project
# is made from one: the form files are rewritten as `.nfm` text and the references follow.

const
  legacyUnit1 = """object Form1: Form
  width = 400
  height = 300
  caption = 'Form1'
  font.size = 12
  object Button1: Button
    left = 20
    top = 20
    caption = 'Hi'
    anchors = [akLeft, akTop]
    onClick = Button1Click
  end
end
"""
  legacyUnit2 = """inherited Form2: Form2
  ancestor = 'unit1.nfm'
  inherited Button1: Button
    caption = 'Ho'
  end
  object Label1: Label
    left = 20
    top = 80
    caption = 'text'
  end
end
"""

proc makeLegacyProject(dir: string): Project =
  ## unit1 (a button with a handler) and unit2 inheriting from it, both `.nfm`.
  result = newApplicationProject(dir, "conv")
  discard result.newInheritedFormUnit("unit1")
  # the NIF forms first, so that the units get their control imports
  writeFile(dir / "unit1.nif", nfmToNif(legacyUnit1, "unit1.nfm"))
  writeFile(dir / "unit2.nif", nfmToNif(legacyUnit2, "unit2.nfm", rewriteAncestor = true))
  var nim = readFile(dir / "unit1.nim")
  nim.add "\nproc Button1Click(self: Form1, sender: Control) =\n  discard\n"
  writeFile(dir / "unit1.nim", nim)
  discard result.rewriteImports()
  # then the retired files in their place
  writeFile(dir / "unit1.nfm", legacyUnit1)
  writeFile(dir / "unit2.nfm", legacyUnit2)
  for n in ["unit1", "unit2"]:
    removeFile dir / n & ".nif"
    writeFile(dir / n & ".nim", readFile(dir / n & ".nim").replace(n & ".nif", n & ".nfm"))
  for u in result.units.mitems:
    if u.nfmPath.len > 0: u.nfmPath = u.nfmPath.changeFileExt(".nfm")
  result.save()

var trashed: seq[string]
var asked: seq[string]
var askedAtOpen: seq[bool]
var errors: seq[string]
var answer = true
let ide = newIdeForm(settingsFile = root / "settings-c.json")
ide.showWindow(1360, 860)
ide.showError = proc(text: string) = errors.add text
ide.askConvertForms = proc(forms: seq[string], target: string, atOpen: bool): bool =
  asked = forms
  askedAtOpen.add atOpen
  answer
ide.trashPath = proc(path: string) =
  trashed.add path
  removeFile path
ide.askSave = proc(unitName: string): SaveChoice = scSave

suite "Convert Forms to NIF":
  test "the command is disabled without .nfm forms and while nothing is open":
    ide.refreshActions()
    check not ide.acts[aConvertForms].enabled
    check not ide.convertFormsToNif()

  test "cancelling changes nothing":
    let dir = root / "conv"
    discard makeLegacyProject(dir)
    answer = false
    check ide.openProject(dir / "conv.nimproj")      # declined at the open prompt too
    ide.refreshActions()
    check ide.acts[aConvertForms].enabled
    let before = readFile(dir / "unit1.nim")
    askedAtOpen.setLen 0
    check not ide.convertFormsToNif()
    check asked == @["unit1.nfm", "unit2.nfm"] and askedAtOpen == @[false]
    check fileExists(dir / "unit1.nfm") and not fileExists(dir / "unit1.nif")
    check readFile(dir / "unit1.nim") == before
    check trashed.len == 0

  test "converts the project, rewrites loadForm lines, trashes the .nfm files and keeps working":
    let dir = root / "conv"
    let nfmUnits = ide.project.nfmFormUnits.len
    check nfmUnits == 2
    answer = true
    check ide.convertFormsToNif()
    check errors.len == 0
    check "Converted 2" in ide.status.panels[ord spMessage].text
    check fileExists(dir / "unit1.nif") and fileExists(dir / "unit2.nif")
    check not fileExists(dir / "unit1.nfm") and not fileExists(dir / "unit2.nfm")
    check trashed.mapIt(it.extractFilename).sortedByIt(it) == @["unit1.nfm", "unit2.nfm"]
    check "loadForm Form1, \"unit1.nif\"" in readFile(dir / "unit1.nim")
    check "described in unit1.nif" in readFile(dir / "unit1.nim")   # the header comment too
    check "unit1.nfm" notin readFile(dir / "unit1.nim")
    check "loadForm Form2, \"unit2.nif\"" in readFile(dir / "unit2.nim")
    check "(ancestor \"unit1.nif\")" in readFile(dir / "unit2.nif")
    check "(onClick Button1Click)" in readFile(dir / "unit1.nif")
    # the project file and the model point at the new files
    check ide.project != nil and ide.project.nfmFormUnits.len == 0
    check ide.project.units.mapIt(it.nfmPath) == @["unit1.nif", "unit2.nif"]
    let j = parseJson(readFile(dir / "conv.nimproj"))
    check j["units"].mapIt(it["nfm"].getStr) == @["unit1.nif", "unit2.nif"]
    # the editors were reopened on the new files
    for u in ["unit1", "unit2"]:
      let e = ide.openUnit(u)
      check e.loadError == ""
    check ide.editorOf("unit2").find("Label1") != nil
    check ide.editorOf("unit2").find("Button1").inherited
    ide.refreshActions()
    check not ide.acts[aConvertForms].enabled
    # it still builds and runs
    check ide.project.compileProjectSync().ok
    check ide.project.smoke().exitCode == 0

  test "a form that does not convert leaves everything as it was":
    let dir = root / "convbad"
    discard makeLegacyProject(dir)
    writeFile(dir / "unit2.nfm", "inherited Form2: Form2\n  ancestor = 'unit1.nfm'\n  object\n")
    answer = false
    check ide.openProject(dir / "conv.nimproj")
    let snapshot = ["conv.nim", "unit1.nim", "unit2.nim", "unit1.nfm", "unit2.nfm", "conv.nimproj"]
      .mapIt(readFile(dir / it))
    trashed.setLen 0
    errors.setLen 0
    answer = true
    check not ide.convertFormsToNif()
    check errors.len == 1 and "unit2" in errors[0]
    check ["conv.nim", "unit1.nim", "unit2.nim", "unit1.nfm", "unit2.nfm", "conv.nimproj"]
      .mapIt(readFile(dir / it)) == snapshot
    check not fileExists(dir / "unit1.nif") and not fileExists(dir / "unit2.nif")
    check trashed.len == 0
    check ide.project.nfmFormUnits.len == 2

  test "an ancestor in the project that does not convert fails its descendant too":
    let dir = root / "convbadanc"
    let p = makeLegacyProject(dir)
    writeFile(dir / "unit1.nfm", "object Form1: Form\n  object\n")
    let before = readFile(dir / "unit1.nim")
    var msg = ""
    try: discard p.convertFormsToNif()
    except ProjectError as e: msg = e.msg
    check "unit1 (unit1.nfm):" in msg
    check "unit2 (unit2.nfm): its ancestor unit1.nfm did not convert" in msg
    check not fileExists(dir / "unit1.nif") and not fileExists(dir / "unit2.nif")
    check readFile(dir / "unit1.nim") == before
    check p.nfmFormUnits.len == 2

  test "every spelling of a form file in a string literal is converted, in the user's spelling":
    let dir = root / "convspell"
    let p = makeLegacyProject(dir)
    let n1 = readFile(dir / "unit1.nim")
    check "\"unit1.nfm\"" in n1
    # `./`, a path that goes up and down, backslashes (raw and escaped),
    # and a literal inside a comment, which is not code
    writeFile(dir / "unit1.nim", n1.replace("\"unit1.nfm\"", "\"./unit1.nfm\"") &
      "\nconst other = \"sub/../unit2.nfm\"\nconst third = r\"sub\\..\\unit2.nfm\"\n" &
      "const fourth = \"sub\\\\..\\\\unit1.nfm\"\nconst unrelated = \"elsewhere/x.nfm\"\n" &
      "# \"unit1.nfm\" in a comment\n")
    let r = p.convertFormsToNif()
    check r.converted == @["unit1", "unit2"] and r.stale.len == 0
    let n = readFile(dir / "unit1.nim")
    check "loadForm Form1, \"./unit1.nif\"" in n
    check "const other = \"sub/../unit2.nif\"" in n
    check "const third = r\"sub\\..\\unit2.nif\"" in n
    check "const fourth = \"sub\\\\..\\\\unit1.nif\"" in n
    check "\"elsewhere/x.nfm\"" in n                       # not a converted form
    check "# \"unit1.nfm\" in a comment" in n
    check "described in unit1.nif" in n

  test "an ancestor outside the project stays .nfm; one converted in the same run is renamed":
    let dir = root / "convout"
    createDir root / "shared"
    writeFile(root / "shared" / "base.nfm", "object Base: Form\n  caption = 'Base'\nend\n")
    let p = newApplicationProject(dir, "convout")
    discard p.newInheritedFormUnit("unit1")
    # unit1 inherits from a form outside the project, unit2 from unit1
    writeFile(dir / "unit1.nif", "(.nif27)\n(form :Form1 Form1\n  (ancestor \"../shared/base.nfm\"))\n")
    writeFile(dir / "unit1.nfm", "inherited Form1: Form1\n  ancestor = '../shared/base.nfm'\nend\n")
    writeFile(dir / "unit2.nfm", "inherited Form2: Form2\n  ancestor = 'unit1.nfm'\nend\n")
    removeFile dir / "unit1.nif"
    removeFile dir / "unit2.nif"
    for u in p.units.mitems:
      if u.nfmPath.len > 0: u.nfmPath = u.nfmPath.changeFileExt(".nfm")
    let r = p.convertFormsToNif()
    check r.converted == @["unit1", "unit2"]
    check r.oldFiles.mapIt(it.extractFilename) == @["unit1.nfm", "unit2.nfm"]
    check r.stale == @[(form: "unit1.nif", ancestor: "../shared/base.nfm")]   # only the outside one
    check parseFormFile(dir / "unit1.nif").ancestor == "../shared/base.nfm"
    check parseFormFile(dir / "unit2.nif").ancestor == "unit1.nif"
    check p.convertFormsToNif().converted.len == 0         # nothing left to do

suite "Convert Forms to NIF with an ancestor outside the project":
  test "the IDE warns in Messages and in the status line":
    let dir = root / "convwarn"
    createDir root / "shared2"
    writeFile(root / "shared2" / "base.nfm", "object Base: Form\n  caption = 'Base'\nend\n")
    discard makeLegacyProject(dir)
    writeFile(dir / "unit1.nfm", "inherited Form1: Form1\n  ancestor = '../shared2/base.nfm'\nend\n")
    writeFile(dir / "unit2.nfm", "inherited Form2: Form2\n  ancestor = 'unit1.nfm'\nend\n")
    answer = false
    check ide.openProject(dir / "conv.nimproj")
    answer = true
    errors.setLen 0
    check ide.convertFormsToNif()
    var warned = ""
    for i in 0 ..< ide.messages.list.items.count:
      let c = ide.messages.list.items[i].caption
      if "still names the ancestor" in c: warned = c
    check warned.startsWith("unit1.nif still names the ancestor ../shared2/base.nfm, which must be converted too")
    check "unit1.nif" in ide.status.panels[ord spMessage].text and
          "ancestor" in ide.status.panels[ord spMessage].text
    check not ide.status.panels[ord spMessage].text.startsWith("Cannot")

suite "opening a project with .nfm forms":
  test "a project with NIF forms is opened without a question":
    askedAtOpen.setLen 0
    let p = newApplicationProject(root / "plain", "plain")
    check ide.openProject(p.filePath)
    check askedAtOpen.len == 0

  test "accepting converts the forms at once":
    let dir = root / "openyes"
    discard makeLegacyProject(dir)
    trashed.setLen 0
    askedAtOpen.setLen 0
    errors.setLen 0
    answer = true
    check ide.openProject(dir / "conv.nimproj")
    check askedAtOpen == @[true] and asked == @["unit1.nfm", "unit2.nfm"]
    check ide.project != nil and ide.project.dir.extractFilename == "openyes"
    check ide.project.nfmFormUnits.len == 0
    check fileExists(dir / "unit1.nif") and fileExists(dir / "unit2.nif")
    check not fileExists(dir / "unit1.nfm") and not fileExists(dir / "unit2.nfm")
    check trashed.len == 2
    check errors.len == 0
    let e = ide.openUnit("unit1")
    check e.loadError == "" and e.hasDesigner
    check ide.project.compileProjectSync().ok

  test "declining opens the project; the forms show the load error and nothing is written":
    let dir = root / "opennot"
    discard makeLegacyProject(dir)
    trashed.setLen 0
    askedAtOpen.setLen 0
    errors.setLen 0
    answer = false
    let snapshot = ["conv.nim", "unit1.nim", "unit2.nim", "unit1.nfm", "unit2.nfm", "conv.nimproj"]
    let before = snapshot.mapIt(readFile(dir / it))
    check ide.openProject(dir / "conv.nimproj")
    check askedAtOpen == @[true]
    check ide.project != nil and ide.project.dir.extractFilename == "opennot"
    check ide.project.nfmFormUnits.len == 2
    for u in ["unit1", "unit2"]:
      let e = ide.openUnit(u)
      check e != nil and not e.hasDesigner
      check "no longer supported" in e.loadError
      check e.code.text.len > 0                      # the code view works
      check not e.toggleFormText()                   # no text view of a retired file
      e.code.insertAt((0, 0), "# edit\n")
      e.save()
      check "# edit" in readFile(dir / u & ".nim")
    check readFile(dir / "unit1.nfm") == legacyUnit1 and readFile(dir / "unit2.nfm") == legacyUnit2
    check not fileExists(dir / "unit1.nif") and not fileExists(dir / "unit2.nif")
    check trashed.len == 0 and errors.len == 0
    # it cannot be renamed (that would have to rewrite the .nfm files)
    expect ProjectError: ide.project.renameUnit("unit1", "base")
    # the Convert command is still there
    ide.refreshActions()
    check ide.acts[aConvertForms].enabled
    answer = true
    askedAtOpen.setLen 0
    check ide.convertFormsToNif()
    check askedAtOpen == @[false]
    check fileExists(dir / "unit1.nif") and not fileExists(dir / "unit1.nfm")
    check ide.openUnit("unit1").loadError == ""

removeSmokeProjects(root)
