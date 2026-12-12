## NIF form files (`.nif`) in the IDE: the default for new forms, saving in the
## format of the form's own file, inherited and mixed `.nfm`/`.nif` forms, the
## designer clipboard between the two formats, the `newFormFormat` setting and
## Project > Convert Forms to NIF.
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

proc newProject2(dir: string, format = "nif"): Project =
  newApplicationProject(dir, dir.extractFilename, format = format)

proc dropButton(e: UnitEditor, x = 40.0'f32): Control =
  let body = e.designedForm
  e.beginCreate "Button"
  host.click(pointF(body.formOrigin.x + x, body.formOrigin.y + 40))
  e.find("Button1")

suite "formfile helpers":
  test "extensions and sniffing":
    check isFormFile("a/unit1.nif") and isFormFile("unit1.NFM") and not isFormFile("unit1.nim")
    check formExtOf("x.nif") == ".nif" and formExtOf("x.nfm") == ".nfm"
    check formExtFor("nfm") == ".nfm" and formExtFor("nif") == ".nif" and formExtFor("") == ".nif"
    let nif = "(.nif27)\n(form :Form1 Form\n  (caption \"x\"))\n"
    check parseFormAuto(nif).name == "Form1"
    check parseFormAuto("object Form1: Form\n  caption = 'x'\nend\n").name == "Form1"
    check parseFormAuto(nif, "f.nif").name == "Form1"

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

suite "mixed .nfm and .nif":
  var proj: Project
  test "a .nif descendant of a .nfm ancestor and a .nfm descendant of a .nif one":
    proj = newApplicationProject(root / "mixed", "mixed", format = "nfm")
    check fileExists(root / "mixed" / "unit1.nfm")
    check "loadForm Form1, \"unit1.nfm\"" in readFile(root / "mixed" / "unit1.nim")
    let u2 = proj.newInheritedFormUnit("unit1")                    # .nif on a .nfm
    check proj.nfmPathOf(u2).endsWith("unit2.nif")
    check readFile(root / "mixed" / "unit2.nif").contains("(ancestor \"unit1.nfm\")")
    let u3 = proj.newInheritedFormUnit("unit2", format = "nfm")    # .nfm on a .nif
    check proj.nfmPathOf(u3).endsWith("unit3.nfm")
    check readFile(root / "mixed" / "unit3.nfm").contains("ancestor = 'unit2.nif'")
    check proj.ancestorUnitOf(proj.nfmPathOf(u3)) == "unit2"
    check proj.ancestorUnitOf(proj.nfmPathOf(u2)) == "unit1"
    check proj.nfmFormUnits.len == 2
    let e1 = newUnitEditor(proj, "unit1", host)
    e1.bindInspector(insp)
    discard e1.dropButton()
    e1.save()
    for n in ["unit2", "unit3"]:
      let e = newUnitEditor(proj, n, host)
      check e.loadError == ""
      check e.find("Button1") != nil and e.find("Button1").inherited
      e.save()
    check proj.compiles()
    check proj.smoke().exitCode == 0

  test "the designer clipboard moves controls between a .nif and a .nfm form":
    let a = newUnitEditor(proj, "unit1", host)      # .nfm
    let n = newProject2(root / "clip")
    let b = newUnitEditor(n, "unit1", host)         # .nif
    check b.find("Button1") == nil
    a.selectComponent(a.find("Button1"))
    check a.copySelection()
    check b.paste()
    check b.find("Button1") != nil
    b.save()
    check "(object :Button1 Button" in readFile(root / "clip" / "unit1.nif")
    # and back
    let c = newUnitEditor(proj, "unit1", host)
    check c.find("Button1") != nil
    c.selectComponent(c.find("Button1"))
    check c.copySelection()
    let d = newUnitEditor(newProject2(root / "clip2", "nfm"), "unit1", host)
    check d.paste()
    d.save()
    check "object Button1: Button" in readFile(root / "clip2" / "unit1.nfm")

suite "the IDE":
  test "new application, New Form and New Inherited Form create .nif by default":
    let ide = newIdeForm(settingsFile = root / "settings-a.json")
    check ide.settings.newFormFormat == "nif"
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

  test "newFormFormat = nfm still creates .nfm":
    let ide = newIdeForm(settingsFile = root / "settings-b.json")
    ide.settings.newFormFormat = "nfm"
    ide.showWindow(1360, 860)
    check ide.newApplication(root / "ide2", "ideapp2")
    check fileExists(root / "ide2" / "unit1.nfm") and not fileExists(root / "ide2" / "unit1.nif")
    check ide.newForm() != nil and fileExists(root / "ide2" / "unit2.nfm")
    check ide.newInheritedForm("unit1") != nil
    check readFile(root / "ide2" / "unit3.nfm").contains("ancestor = 'unit1.nfm'")
    check "loadForm Form1, \"unit1.nfm\"" in readFile(root / "ide2" / "unit1.nim")
    check ide.project.compileProjectSync().ok
    ide.showWindow()

suite "Convert Forms to NIF":
  proc makeProject(dir: string): Project =
    ## unit1 (a button with a handler) and unit2 inheriting from it, both .nfm.
    result = newApplicationProject(dir, "conv", format = "nfm")
    discard result.newInheritedFormUnit("unit1", format = "nfm")
    result.save()
    writeFile(dir / "unit1.nfm", """object Form1: Form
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
""")
    writeFile(dir / "unit2.nfm", """inherited Form2: Form2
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
""")
    var nim = readFile(dir / "unit1.nim")
    nim.add "\nproc Button1Click(self: Form1, sender: Control) =\n  discard\n"
    writeFile(dir / "unit1.nim", nim)
    discard result.rewriteImports()          # the control imports of the forms written above

  var trashed: seq[string]
  var asked: seq[string]
  var errors: seq[string]
  var answer = true
  let ide = newIdeForm(settingsFile = root / "settings-c.json")
  ide.showWindow(1360, 860)
  ide.showError = proc(text: string) = errors.add text
  ide.askConvertForms = proc(forms: seq[string], target: string): bool =
    asked = forms
    answer
  ide.trashPath = proc(path: string) =
    trashed.add path
    removeFile path
  ide.askSave = proc(unitName: string): SaveChoice = scSave

  test "the command is disabled without .nfm forms and while nothing is open":
    ide.refreshActions()
    check not ide.acts[aConvertForms].enabled
    check not ide.convertFormsToNif()

  test "cancelling changes nothing":
    let dir = root / "conv"
    discard makeProject(dir)
    check ide.openProject(dir / "conv.nimproj")
    ide.refreshActions()
    check ide.acts[aConvertForms].enabled
    answer = false
    let before = readFile(dir / "unit1.nim")
    check not ide.convertFormsToNif()
    check asked == @["unit1.nfm", "unit2.nfm"]
    check fileExists(dir / "unit1.nfm") and not fileExists(dir / "unit1.nif")
    check readFile(dir / "unit1.nim") == before
    check trashed.len == 0

  test "converts the project, rewrites loadForm lines, trashes the .nfm files and keeps working":
    let dir = root / "conv"
    check ide.project.compileProjectSync().ok
    # an open, modified unit is saved first
    let ed = ide.openUnit("unit1")
    check ed != nil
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
    check ide.editorOf("unit1") != nil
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
    discard makeProject(dir)
    writeFile(dir / "unit2.nfm", "inherited Form2: Form2\n  ancestor = 'unit1.nfm'\n  object\n")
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

  test "an ancestor outside the project stays .nfm; one converted in the same run is renamed":
    let dir = root / "convout"
    createDir root / "shared"
    writeFile(root / "shared" / "base.nfm", "object Base: Form\n  caption = 'Base'\nend\n")
    let p = newApplicationProject(dir, "convout", format = "nfm")
    discard p.newInheritedFormUnit("unit1", format = "nfm")
    writeFile(dir / "unit1.nfm", "inherited Form1: Form1\n  ancestor = '../shared/base.nfm'\nend\n")
    let r = p.convertFormsToNif()
    check r.converted == @["unit1", "unit2"]
    check r.oldFiles.mapIt(it.extractFilename) == @["unit1.nfm", "unit2.nfm"]
    check parseFormFileAt(dir / "unit1.nif").ancestor == "../shared/base.nfm"
    check parseFormFileAt(dir / "unit2.nif").ancestor == "unit1.nif"
    check p.convertFormsToNif().converted.len == 0         # nothing left to do
