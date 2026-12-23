## Project-layer support for Frame units: metadata reuse, NIF root detection,
## ordinary main-file imports without top-level creation, add/remove/rename,
## inheritance guards, numbering, importAll mode, and build/smoke verification.
import std/[unittest, os, osproc, json, strutils, sequtils]
import headless
import nimvcl
import ide/[project, builder, mainform, ideform, projectcommands]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

let root = expandFilename(getTempDir()) / ("nimrad-frameproj-" & $getCurrentProcessId())
removeDir root
createDir root

proc smoke(p: Project): tuple[output: string, exitCode: int] =
  headlessCmd(quoteShell(p.exePath) & " --smoke")

proc build(p: Project): CompileResult =
  result = p.compileProjectSync()
  if not result.ok: echo result.lines.join("\n")

suite "new frame unit":
  test "creates FrameN .nif and loadForm module with ordinary main import only":
    let app = root / "basic"
    let p = newApplicationProject(app, "basic")
    let formUnit = p.units[0]
    let u = p.newFrameUnit()
    check u.name == "unit2"
    check u.formType == "Frame2"
    check u.isForm
    check u.nimPath == "unit2.nim"
    check u.nfmPath == "unit2.nif"
    check u.ancestor == ""
    check p.isFrame(u)
    check not p.isFrame(formUnit)
    check not p.isMainForm(u)
    check p.isMainForm(formUnit)
    check p.formUnits.mapIt(it.name) == @["unit1"]

    let nif = readFile(app / "unit2.nif")
    check "(form :Frame2 Frame" in nif
    check "(width 320)" in nif and "(height 240)" in nif
    check "caption" notin nif

    let nim = readFile(app / "unit2.nim")
    check "import nimvcl/prelude" in nim
    check "import nimvcl/dsl/formload" in nim
    check "import nimvcl/controls/frame" in nim
    check "loadForm Frame2, \"unit2.nif\"" in nim

    let main = readFile(p.mainPath)
    check "import unit2\n" in main
    check "newFrame2" notin main
    check "frame2" notin main
    check "let mainForm = newForm1()" in main

    # Existing project schema is unchanged (no extra fields on the unit record)
    p.save()
    let j = parseJson(readFile(p.filePath))
    let rec = j["units"][1]
    check rec.len == 5
    check rec.hasKey("name") and rec.hasKey("nim") and rec.hasKey("nfm") and
          rec.hasKey("isForm") and rec.hasKey("formType")

    # Survives save + load round trip
    let q = loadProject(p.filePath)
    check q.units.len == 2
    check q.isFrame(q.units[1])
    check not q.isFrame(q.units[0])
    check q.formUnits.mapIt(it.name) == @["unit1"]

  test "project with frame unit compiles and passes smoke":
    let p = loadProject(root / "basic" / "basic.nimproj")
    check p.build().ok
    check p.smoke().exitCode == 0

  test "numbering and custom names avoid collisions and nimvcl class shadowing":
    let app = root / "names"
    let p = newApplicationProject(app, "names")
    let fr = p.newFrameUnit()
    check fr.name == "unit2" and fr.formType == "Frame2"
    let fm = p.newFormUnit()
    check fm.name == "unit3" and fm.formType == "Form3"
    let fr2 = p.newFrameUnit()
    check fr2.name == "unit4" and fr2.formType == "Frame4"

    # Custom name colliding with Frame5 makes next auto-number skip 5
    writeFile(app / "custom.nim", "type Frame5* = ref object\n")
    writeFile(app / "custom.nif", "(.nif27)\n(form :Frame5 Frame\n  (width 100)\n  (height 80))\n")
    discard p.addUnit("custom", "custom.nim", "custom.nif", true, "Frame5")
    let fr6 = p.newFrameUnit()
    check fr6.name == "unit6" and fr6.formType == "Frame6"

    let sidebar = p.newFrameUnit("sidebar")
    check sidebar.name == "sidebar" and sidebar.formType == "Sidebar"
    check p.isFrame(sidebar)

    let capped = p.newFrameUnit("Toolbar")
    check capped.name == "Toolbar" and capped.formType == "ToolbarFrame"
    check p.isFrame(capped)

    expect ProjectError: discard p.newFrameUnit("frame")
    expect ProjectError: discard p.newFrameUnit("button")
    expect ProjectError: discard p.newFrameUnit("proc")
    check not fileExists(app / "frame.nim") and not fileExists(app / "frame.nif")

  test "importAll mode generates import nimvcl without redundant frame import":
    let app = root / "impall"
    let p = newApplicationProject(app, "impall")
    p.importAll = true
    let u = p.newFrameUnit()
    let nim = readFile(p.nimPathOf(u))
    check "import nimvcl   # nimrad: all" in nim
    check "import nimvcl/controls/frame" notin nim
    check "loadForm Frame2, \"unit2.nif\"" in nim

suite "frame add, remove, rename and inheritance guard":
  test "adding an existing frame unit adds only ordinary import to main":
    let app = root / "addrem"
    let p = newApplicationProject(app, "addrem")
    let nimPath = app / "card.nim"
    let nifPath = app / "card.nif"
    writeFile(nifPath, "(.nif27)\n(form :CardFrame Frame\n  (width 200)\n  (height 120))\n")
    writeFile(nimPath, """{.push warning[UnusedImport]: off.}
import nimvcl/prelude
import nimvcl/dsl/formload
# nimrad: imports begin
import nimvcl/controls/frame
# nimrad: imports end
{.pop.}

loadForm CardFrame, "card.nif"
""")
    let ft = formTypeOfNfm(nifPath)
    check ft == "CardFrame"
    let u = p.addUnit("card", nimPath, nifPath, true, ft, p.ancestorUnitOf(nifPath))
    check p.isFrame(u)
    check p.addToMain(u)
    let mainAfterAdd = readFile(p.mainPath)
    check "import card\n" in mainAfterAdd
    check "newCardFrame" notin mainAfterAdd
    check "cardFrame" notin mainAfterAdd

    # removeFromMain removes only the import
    check p.removeFromMain(u)
    let mainAfterRem = readFile(p.mainPath)
    check "import card" notin mainAfterRem
    check "let mainForm = newForm1()" in mainAfterRem

  test "renaming a frame unit updates files, loadForm and main import only":
    let app = root / "ren"
    let p = newApplicationProject(app, "ren")
    discard p.newFrameUnit()
    p.renameUnit("unit2", "headerFrame")
    let idx = p.findUnit("headerFrame")
    check idx >= 0 and p.findUnit("unit2") < 0
    let u = p.units[idx]
    check u.formType == "Frame2"
    check p.isFrame(u)
    check fileExists(app / "headerFrame.nim") and fileExists(app / "headerFrame.nif")
    check not fileExists(app / "unit2.nim") and not fileExists(app / "unit2.nif")
    check "loadForm Frame2, \"headerFrame.nif\"" in readFile(app / "headerFrame.nim")
    let main = readFile(p.mainPath)
    check "import headerFrame\n" in main
    check "import unit2" notin main
    check "newFrame2" notin main
    check p.formUnits.mapIt(it.name) == @["unit1"]
    check p.build().ok
    check p.smoke().exitCode == 0

  test "removing a frame unit removes import and files without touching mainForm":
    let app = root / "rem"
    let p = newApplicationProject(app, "rem")
    let u = p.newFrameUnit()
    check not p.isMainForm(u)
    p.removeUnit("unit2", deleteFiles = true)
    check p.findUnit("unit2") < 0
    check not fileExists(app / "unit2.nim") and not fileExists(app / "unit2.nif")
    let main = readFile(p.mainPath)
    check "import unit2" notin main
    check "let mainForm = newForm1()" in main
    check p.build().ok

  test "frame cannot be ancestor of a Form":
    let app = root / "noanc"
    let p = newApplicationProject(app, "noanc")
    let fr = p.newFrameUnit()
    check p.formUnits.mapIt(it.name) == @["unit1"]
    var msg = ""
    try:
      discard p.newInheritedFormUnit(fr.name)
    except ProjectError as e:
      msg = e.msg
    check "frame" in msg.toLowerAscii
    check p.units.len == 2
    check not fileExists(app / "unit3.nim") and not fileExists(app / "unit3.nif")

    # Still blocked after renaming
    p.renameUnit("unit2", "panelFrame")
    expect ProjectError: discard p.newInheritedFormUnit("panelFrame")
    check p.units.len == 2

    # Inheriting from a real Form still works
    let child = p.newInheritedFormUnit("unit1")
    check child.ancestor == "unit1"
    check not p.isFrame(child)
    check p.formUnits.mapIt(it.name) == @["unit1", child.name]

suite "isFrame detection edge cases":
  test "handles plain units, missing files, invalid NIF, inherited frames and cycles":
    let app = root / "edge"
    let p = newApplicationProject(app, "edge")

    writeFile(app / "plain.nim", "const x* = 1\n")
    let plain = p.addUnit("plain", "plain.nim")
    check not p.isFrame(plain)

    writeFile(app / "missing.nim", "")
    let missing = p.addUnit("missing", "missing.nim", "missing.nif", true, "Missing")
    check not p.isFrame(missing)

    writeFile(app / "bad.nim", "")
    writeFile(app / "bad.nif", "not valid nif (((")
    let bad = p.addUnit("bad", "bad.nim", "bad.nif", true, "Bad")
    check not p.isFrame(bad)

    let baseFrame = p.newFrameUnit()
    writeFile(app / "subframe.nim", "")
    writeFile(app / "subframe.nif",
              "(.nif27)\n(form :SubFrame SubFrame\n  (ancestor \"unit2.nif\"))\n")
    let subFrame = p.addUnit("subframe", "subframe.nim", "subframe.nif", true, "SubFrame", baseFrame.name)
    check p.isFrame(subFrame)
    check subFrame.name notin p.formUnits.mapIt(it.name)
    expect ProjectError: discard p.newInheritedFormUnit(subFrame.name)

    writeFile(app / "cycA.nim", "")
    writeFile(app / "cycB.nim", "")
    writeFile(app / "cycA.nif", "(.nif27)\n(form :CycA CycA\n  (ancestor \"cycB.nif\"))\n")
    writeFile(app / "cycB.nif", "(.nif27)\n(form :CycB CycB\n  (ancestor \"cycA.nif\"))\n")
    let cycA = p.addUnit("cycA", "cycA.nim", "cycA.nif", true, "CycA")
    check not p.isFrame(cycA)

suite "projectcommands frame API":
  test "newFrameUnit returns nil without project and newInheritedForm excludes/rejects frame":
    Application.init()
    let ide = newIdeForm(settingsFile = root / "settings.json")
    var shown = ""
    var picked: seq[string] = @[]
    ide.showError = proc(text: string) = shown = text
    ide.pickItem = proc(title: string, items: seq[string], selected: int): int =
      picked = items
      -1
    check ide.newFrameUnit() == nil
    let app = root / "cmd"
    ide.project = newApplicationProject(app, "cmd")
    let fr = ide.project.newFrameUnit()
    check ide.newInheritedForm(fr.name) == nil
    check "frame" in shown.toLowerAscii
    check ide.project.units.len == 2
    check ide.newInheritedForm() == nil
    check picked == @["unit1 (Form1)"]
    check ide.removeFromProject(fr.name)
    check ide.project.findUnit(fr.name) < 0
    check "import unit2" notin readFile(ide.project.mainPath)
    check "let mainForm = newForm1()" in readFile(ide.project.mainPath)

removeSmokeProjects(root)
