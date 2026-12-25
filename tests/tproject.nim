import std/[unittest, os, osproc, strutils, json, sequtils]
import headless
when defined(posix): import std/posix
import ide/[project, builder, fileio]

let root = expandFilename(getTempDir()) / ("nimrad-proj-" & $getCurrentProcessId())
removeDir root
createDir root

proc smoke(p: Project): tuple[output: string, exitCode: int] =
  headlessCmd(quoteShell(p.exePath) & " --smoke")

proc build(p: Project): CompileResult =
  result = p.compileProjectSync()
  if not result.ok: echo result.lines.join("\n")

suite "project file":
  test "save and load round trip":
    let p = Project(filePath: root / "rt" / "rt.nimproj", name: "rt", mainFile: "rt.nim",
                    outputDir: "build", nimFlags: @["--threads:on", "--hint:XDeclaredButNotUsed:off"],
                    runArgs: @["--x", "a b"], nimvclPath: "../nimvcl/src")
    createDir root / "rt"
    discard p.addUnit("u1", root / "rt" / "sub" / "u1.nim", "sub/u1.nif")
    discard p.addUnit("plain", "plain.nim")
    p.save()
    let q = loadProject(p.filePath)
    check q.name == "rt" and q.mainFile == "rt.nim" and q.outputDir == "build"
    check q.nimFlags == @["--threads:on", "--hint:XDeclaredButNotUsed:off"]
    check q.runArgs == @["--x", "a b"]
    check q.units.len == 2
    check q.units[0].nimPath == "sub/u1.nim"        # stored relative
    check q.nimPathOf(q.units[0]) == root / "rt" / "sub" / "u1.nim"
    check q.units[0].isForm and not q.units[1].isForm
    check q.nfmPathOf(q.units[1]) == ""

  test "the format version and the application version are separate keys":
    let p = Project(filePath: root / "fv" / "fv.nimproj", name: "fv", mainFile: "fv.nim",
                    outputDir: "build", version: "2.5")
    let j = p.toJson
    check j["formatVersion"].getInt == FormatVersion
    check j["version"].getStr == "2.5"
    createDir root / "fv"
    p.save()
    check loadProject(p.filePath).version == "2.5"

  test "a file from a newer IDE is refused":
    createDir root / "newer"
    writeFile(root / "newer" / "n.nimproj", """{"formatVersion": 99, "name": "n"}""")
    expect ProjectError: discard loadProject(root / "newer" / "n.nimproj")

  test "fields this version does not know survive a save":
    createDir root / "keep"
    writeFile(root / "keep" / "k.nimproj",
              """{"formatVersion": 1, "name": "k", "future": {"a": [1, 2]}, "autoImports": true}""")
    let p = loadProject(root / "keep" / "k.nimproj")
    p.autoImports = false
    p.save()
    let j = parseJson(readFile(p.filePath))
    check j["future"]["a"].len == 2
    check not j.hasKey("autoImports")
    check j["formatVersion"].getInt == 1

  test "saving an unchanged project does not touch the file":
    let p = Project(filePath: root / "fv" / "same.nimproj", name: "same", mainFile: "same.nim",
                    outputDir: "build")
    p.save()
    let t = getLastModificationTime(p.filePath)
    sleep 1100
    p.save()
    check getLastModificationTime(p.filePath) == t

  test "defaults and tolerance":
    writeFile(root / "min.nimproj", """{"name": "m", "units": [1, {"name": "x"}], "nimFlags": "bad"}""")
    let p = loadProject(root / "min.nimproj")
    check p.outputDir == "build" and p.mainFile == "m.nim"
    check p.units.len == 0 and p.nimFlags.len == 0
    writeFile(root / "bad.nimproj", "not json")
    expect ProjectError: discard loadProject(root / "bad.nimproj")
    expect ProjectError: discard loadProject(root / "missing.nimproj")

  test "nimvcl path detection":
    let found = detectNimvclPath().replace(DirSep, '/')
    check found.endsWith("nimvcl/src") or found == ""
    let p = Project(filePath: root / "x.nimproj", nimvclPath: "../elsewhere/src")
    check p.nimvclSrc == root.parentDir / "elsewhere" / "src"

suite "duplicate units":
  test "a project listing a unit name twice (Nim style equality) is refused":
    createDir root / "dup"
    for (n, second) in [("a", "unit1"), ("b", "unit_1")]:
      writeFile(root / "dup" / (n & ".nimproj"), """{"name": "d", "units": [
        {"name": "unit1", "nim": "unit1.nim"}, {"name": """" & second & """", "nim": "x.nim"}]}""")
      expect ProjectError: discard loadProject(root / "dup" / (n & ".nimproj"))

suite "unknown keys in records":
  test "unit and font records keep the keys this version does not know":
    createDir root / "keep2"
    writeFile(root / "keep2" / "k.nimproj", """{"name": "k",
      "units": [{"name": "u", "nim": "u.nim", "nfm": "", "isForm": false, "formType": "",
                 "future": {"a": 1}}],
      "fonts": [{"file": "fonts/F.ttf", "family": "F", "style": "regular", "license": "OFL"}]}""")
    let p = loadProject(root / "keep2" / "k.nimproj")
    p.save()
    let j = parseJson(readFile(p.filePath))
    check j["units"][0]["future"]["a"].getInt == 1
    check j["fonts"][0]["license"].getStr == "OFL"

suite "project options and names":
  test "defines, title and version are saved and become compiler arguments":
    let p = Project(filePath: root / "o" / "o.nimproj", name: "o", mainFile: "o.nim",
                    outputDir: "build", defines: @["foo", "level=2"], title: "My App",
                    version: "1.0")
    createDir root / "o"
    p.save()
    let q = loadProject(p.filePath)
    check q.defines == @["foo", "level=2"] and q.title == "My App" and q.version == "1.0"
    check "\"defines\"" in readFile(p.filePath)
    let a = compileArgs(q)
    check "-d:foo" in a and "-d:level=2" in a
    check "-d:appTitle=My App" in a and "-d:appVersion=1.0" in a
    let e = loadProject(root / "min.nimproj")
    check e.defines.len == 0 and e.title == "" and e.version == ""
    check not compileArgs(e).anyIt(it.startsWith("-d:app"))

suite "new application":
  test "files are created from the templates":
    let p = newApplicationProject(root / "app", "hello")
    for f in ["hello.nimproj", "hello.nim", "unit1.nim", "unit1.nif", "nim.cfg"]:
      check fileExists(root / "app" / f)
    check readFile(root / "app" / "unit1.nim").contains("loadForm Form1, \"unit1.nif\"")
    check readFile(root / "app" / "unit1.nif").contains("(caption \"Form1\")")
    check readFile(root / "app" / "unit1.nif").contains("(width 640)")
    check readFile(root / "app" / "hello.nim").contains("import unit1")
    check readFile(root / "app" / "hello.nim").contains("import nimvcl/prelude")
    check readFile(root / "app" / "unit1.nim").contains("import nimvcl/prelude")
    check readFile(root / "app" / "nim.cfg").contains("--path:")
    check "${" notin readFile(root / "app" / "hello.nim")
    check p.units.len == 1 and p.units[0].formType == "Form1"
    check loadProject(root / "app" / "hello.nimproj").units.len == 1

  test "bad names":
    expect ProjectError: discard newApplicationProject(root / "b", "1bad")
    expect ProjectError: discard newApplicationProject(root / "b", "has space")

  test "the new project builds and starts":
    let p = loadProject(root / "app" / "hello.nimproj")
    let r = p.build()
    check r.ok
    check fileExists(p.exePath)
    let (o, code) = p.smoke()
    check code == 0
    if code != 0: echo o

  test "a new form unit builds":
    let p = loadProject(root / "app" / "hello.nimproj")
    let u = p.newFormUnit()
    check u.name == "unit2" and u.formType == "Form2"
    check fileExists(root / "app" / "unit2.nim") and fileExists(root / "app" / "unit2.nif")
    check p.units.len == 2
    check p.newFormUnit().name == "unit3"
    p.removeUnit("unit3", deleteFiles = true)
    check not fileExists(root / "app" / "unit3.nim")
    p.save()
    # the main file imports it and creates the form (between the markers)
    let main = readFile(root / "app" / "hello.nim")
    check "import unit2\n" in main and "let form2 {.used.} = newForm2()\n" in main
    check "unit3" notin main and "Form3" notin main        # removed again with its unit
    let r = p.build()
    check r.ok
    check p.smoke().exitCode == 0

  test "rename a unit updates files and imports":
    let p = loadProject(root / "app" / "hello.nimproj")
    p.renameUnit("unit2", "second")
    check p.findUnit("second") >= 0 and p.findUnit("unit2") < 0
    check fileExists(root / "app" / "second.nim") and fileExists(root / "app" / "second.nif")
    check not fileExists(root / "app" / "unit2.nim")
    check readFile(root / "app" / "hello.nim").contains("import second\n")
    check not readFile(root / "app" / "hello.nim").contains("import unit2")
    check readFile(root / "app" / "second.nim").contains("loadForm Form2, \"second.nif\"")
    expect ProjectError: p.renameUnit("second", "unit1")
    expect ProjectError: p.renameUnit("nope", "x")
    p.save()
    check loadProject(p.filePath).units[1].nimPath == "second.nim"
    let r = p.build()
    check r.ok
    check p.smoke().exitCode == 0

suite "paths":
  test "a project opened through a symlink uses the real paths the compiler prints":
    when defined(posix):
      let p = newApplicationProject(root / "real", "real")
      createSymlink(root / "real", root / "link")
      let q = loadProject(root / "link" / "real.nimproj")
      check q.filePath == expandFilename(root / "real") / "real.nimproj"
      check q.unitOfFile(expandFilename(root / "real" / "unit1.nim")) == "unit1"
      check q.unitOfFile(root / "link" / "unit1.nim") == "unit1"     # found through the link too
      check q.unitOfFile(q.mainPath) == "real"
      check q.unitOfFile(root / "real" / "nope.nim") == ""
      discard p

suite "units outside the program's folder":
  test "they are imported by a path relative to the program and still build":
    let app = root / "outside" / "app"
    let p = newApplicationProject(app, "app")
    createDir root / "outside" / "ext"
    createDir app / "sub"
    writeFile(root / "outside" / "ext" / "helper.nim", "const helperValue* = 42\n")
    writeFile(app / "sub" / "local.nim", "const localValue* = 1\n")
    let h = p.addUnit("helper", root / "outside" / "ext" / "helper.nim")
    let l = p.addUnit("local", app / "sub" / "local.nim")
    check p.addToMain(h) and p.addToMain(l)
    let main = readFile(p.mainPath)
    check "import ../ext/helper\n" in main and "import sub/local\n" in main
    check p.build().ok
    check p.smoke().exitCode == 0
    # removing takes the same lines out
    p.removeUnit("helper")
    check "ext/helper" notin readFile(p.mainPath)
    # renaming a unit in another folder follows the import
    p.renameUnit("local", "nearby")
    check "import sub/nearby\n" in readFile(p.mainPath)
    check fileExists(app / "sub" / "nearby.nim")
    check p.build().ok

suite "symlinked paths":
  test "a unit named through a symlink is stored by its real path":
    when defined(posix):
      let real = root / "unitreal"
      createDir real / "lib"
      writeFile(real / "lib" / "util.nim", "const util* = 1\n")
      createSymlink(real, root / "unitlink")
      let p = newApplicationProject(real / "app", "app")
      let u = p.addUnit("util", root / "unitlink" / "lib" / "util.nim")
      check u.nimPath == "../lib/util.nim"
      check p.importPath(u, p.mainPath.parentDir) == "../lib/util"

suite "renaming is all or nothing":
  test "a write that fails puts the moved files back":
    # root writes into a read-only folder, so the failure can't be forced (CI containers)
    if (when defined(posix): geteuid() == 0 else: true):
      skip()
    else:
      let app = root / "atomic" / "app"
      let p = newApplicationProject(app, "app")
      createDir app / "sub"
      writeFile(app / "sub" / "foo.nim", "const foo* = 1\n")
      discard p.addUnit("foo", app / "sub" / "foo.nim")
      p.addToMain(p.units[^1])
      p.save()
      let mainBefore = readFile(p.mainPath)
      let before = p.units
      setFilePermissions(app, {fpUserRead, fpUserExec})        # the program's folder is read-only
      try:
        expect CatchableError: p.renameUnit("foo", "bar")
      finally:
        setFilePermissions(app, {fpUserRead, fpUserWrite, fpUserExec})
      check fileExists(app / "sub" / "foo.nim") and not fileExists(app / "sub" / "bar.nim")
      check readFile(p.mainPath) == mainBefore
      check p.units == before

  test "a project file that cannot be saved puts the files and the units back":
    let app = root / "atomicsave" / "app"
    let p = newApplicationProject(app, "app")
    writeFile(app / "foo.nim", "const foo* = 1\n")
    discard p.addUnit("foo", app / "foo.nim")
    p.addToMain(p.units[^1])
    p.save()
    let mainBefore = readFile(p.mainPath)
    let before = p.units
    let metadata = readFile(p.filePath)
    # the `.nimproj` turned into a (non-empty) folder: it can't be written, also as root
    removeFile p.filePath
    createDir p.filePath
    writeFile(p.filePath / "keep", "")
    try:
      expect CatchableError: p.renameUnit("foo", "bar")
    finally:
      removeDir p.filePath
    check fileExists(app / "foo.nim") and not fileExists(app / "bar.nim")
    check readFile(p.mainPath) == mainBefore
    check p.units == before and p.findUnit("foo") >= 0 and p.findUnit("bar") < 0
    # External deletion must not implicitly recreate metadata. Restore it before retry.
    expect ProjectConflict: p.renameUnit("foo", "bar")
    writeFile(p.filePath, metadata)
    p.renameUnit("foo", "bar")
    check loadProject(p.filePath).findUnit("bar") >= 0

suite "rename the project":
  test "the project file and the main file move, the units stay":
    let p = loadProject(root / "app" / "hello.nimproj")
    expect ProjectError: p.renameProject("1bad")
    expect ProjectError: p.renameProject("unit1")           # a unit has that name
    writeFile(root / "app" / "taken.nimproj", "{}")
    expect ProjectError: p.renameProject("taken")
    check fileExists(root / "app" / "hello.nimproj")        # nothing happened
    p.renameProject("world")
    check p.name == "world" and p.mainFile == "world.nim"
    check p.filePath == root / "app" / "world.nimproj"
    check fileExists(root / "app" / "world.nimproj") and fileExists(root / "app" / "world.nim")
    check not fileExists(root / "app" / "hello.nimproj") and not fileExists(root / "app" / "hello.nim")
    let q = loadProject(p.filePath)
    check q.name == "world" and q.units.len == 2
    check readFile(root / "app" / "world.nim").contains("import unit1")
    check q.build().ok
    check q.exePath.extractFilename == "world".addFileExt(ExeExt)
    check q.smoke().exitCode == 0

suite "units and forms: names and invariants":
  test "a stray form file makes New Form take the next number":
    let p = newApplicationProject(root / "nums", "nums")
    writeFile(root / "nums" / "unit2.nif", "(.nif27)\n(form :Form2 Form)\n")
    let u = p.newFormUnit()
    check u.name == "unit3" and u.formType == "Form3"

  test "two units cannot get the same form type":
    let p = loadProject(root / "nums" / "nums.nimproj")
    check p.newFormUnit("bar").formType == "Bar"
    check p.newFormUnit("barForm").formType == "BarForm"
    var msg = ""
    try: discard p.newFormUnit("Bar")                  # would be BarForm again
    except ProjectError as e: msg = e.msg
    check msg.len > 0
    check p.units.filterIt(it.formType == "BarForm").len == 1

  test "a unit name that would give a form the name of a nimvcl class is refused":
    let p = loadProject(root / "nums" / "nums.nimproj")
    for n in ["button", "label", "form"]:
      expect ProjectError: discard p.newFormUnit(n)
    expect ProjectError: discard p.newFormUnit("proc")           # a keyword
    check p.findUnit("button") < 0 and not fileExists(root / "nums" / "button.nim")

  test "a new application does not overwrite files that are there":
    createDir root / "taken"
    writeFile(root / "taken" / "taken.nim", "echo 1\n")
    expect ProjectError: discard newApplicationProject(root / "taken", "taken")
    check readFile(root / "taken" / "taken.nim") == "echo 1\n"
    createDir root / "cfg"
    writeFile(root / "cfg" / "nim.cfg", "-d:mine\n")
    expect ProjectError: discard newApplicationProject(root / "cfg", "other")
    check readFile(root / "cfg" / "nim.cfg") == "-d:mine\n"

  test "a new application that fails half way leaves nothing behind, so a retry works":
    let app = root / "halfway" / "app"
    createDir app / "nim.cfg"                          # written last: a folder in the way makes it fail
    expect CatchableError: discard newApplicationProject(app, "app")
    for f in ["app.nimproj", "app.nim", "unit1.nim", "unit1.nif"]:
      check not fileExists(app / f)
    removeDir app / "nim.cfg"
    check newApplicationProject(app, "app").units.len == 1
    let made = root / "halfway" / "made"               # a bad name is refused before the folder is made
    expect ProjectError: discard newApplicationProject(made, "bad name")
    check not dirExists made

  test "the unit of the main form cannot be removed from the model either":
    let p = newApplicationProject(root / "mainform", "mainform")
    expect ProjectError: p.removeUnit("unit1")
    check p.findUnit("unit1") >= 0
    let u = p.newFormUnit()                            # the main form is still unit1's
    p.removeUnit(u.name)
    check p.findUnit(u.name) < 0


suite "names Nim takes for the same":
  test "no unit differs from another only in style, so the project reopens":
    let p = newApplicationProject(root / "style", "style")
    expect ProjectError: discard p.addUnit("unit_1", "unit_1.nim")
    expect ProjectError: discard p.addUnit("uNit1", "x.nim")
    expect ProjectError: discard p.newFormUnit("unit_1")
    expect ProjectError: p.renameProject("unit_1")
    discard p.newFormUnit("other")
    expect ProjectError: p.renameUnit("other", "uni_t1")
    expect ProjectError: p.renameUnit("other", "other")
    check fileExists(root / "style" / "other.nim")
    p.save()
    check loadProject(p.filePath).units.len == 2
    expect ProjectError: discard newApplicationProject(root / "style2", "unit_1")

  test "New Form skips a number taken in another style":
    let p = newApplicationProject(root / "skip", "skip")
    writeFile(root / "skip" / "unit_2.nim", "")
    discard p.addUnit("unit_2", "unit_2.nim")
    check p.newFormUnit().name == "unit3"

  test "a unit can be renamed in case or underscores only":
    let p = newApplicationProject(root / "casing", "casing")
    discard p.newFormUnit("myUnit")
    for (a, b) in [("myUnit", "myunit"), ("myunit", "my_unit")]:
      p.renameUnit(a, b)
      check p.findUnit(b) >= 0
      check fileExists(root / "casing" / b & ".nim") and fileExists(root / "casing" / b & ".nif")
      var names: seq[string]
      for _, f in walkDir(root / "casing"): names.add f.extractFilename
      check (b & ".nim") in names and (a & ".nim") notin names
      check ("import " & b) in readFile(p.mainPath) or b in readFile(p.mainPath)
    p.save()
    check loadProject(p.filePath).findUnit("my_unit") >= 0

  test "a second file under the new case is not overwritten":
    when defined(posix):
      let p = newApplicationProject(root / "linked", "linked")
      discard p.newFormUnit("myUnit")
      let old = root / "linked" / "myUnit.nim"
      let other = root / "linked" / "myunit.nim"
      if fileExists(other):
        skip()                         # case-insensitive filesystem (e.g. macOS APFS)
      else:
        createHardlink(old, other)     # `sameFile`, yet two names
        let before = readFile(old)
        expect ProjectError: p.renameUnit("myUnit", "myunit")
        check readFile(old) == before and fileExists(other)
        check not fileExists(old & ".renaming")
        check p.findUnit("myUnit") >= 0
    else:
      skip()

suite "font files":
  test "an unreadable font file is skipped":
    # root reads any file, so the failure can't be forced (CI containers)
    if (when defined(posix): geteuid() == 0 else: true):
      skip()
    else:
      createDir root / "unread" / "fonts"
      let file = root / "unread" / "fonts" / "a.ttf"
      writeFile(file, "x")
      setFilePermissions(file, {})
      let p = Project(filePath: root / "unread" / "u.nimproj", name: "u",
                      fonts: @[ProjectFont(file: "fonts/a.ttf", family: "Nope", style: "regular")])
      try:
        p.registerFonts()
      finally:
        setFilePermissions(file, {fpUserRead, fpUserWrite})

  test "a font already in the fonts folder, named through a link, is recorded as it is":
    when defined(posix):
      var found = ""
      for f in walkDirRec("/usr/share/fonts"):
        if f.toLowerAscii.endsWith(".ttf"):
          found = f
          break
      if found.len == 0:
        skip()
      else:
        let d = root / "linkfont"
        createDir d / "fonts"
        let dest = d / "fonts" / found.extractFilename
        copyFile(found, dest)
        createDir d / "elsewhere"
        let link = d / "elsewhere" / found.extractFilename
        createSymlink(dest, link)
        let p = Project(filePath: d / "l.nimproj", name: "l")
        let f = p.addFontFile(link)
        check f.file == "fonts/" & found.extractFilename and p.fonts.len == 1
        check readFile(dest) == readFile(found)
        check p.addFontFile(link).file == f.file and p.fonts.len == 1
    else:
      skip()

suite "syncNimCfg":
  test "updates a stale nimvcl path while preserving @if macosx, flags and line endings":
    let d = root / "sync1"
    let vcl = root / "fake-nimvcl" / "src"
    createDir d
    createDir vcl
    writeFile(vcl / "nimvcl.nim", "")
    let p = Project(filePath: d / "s.nimproj", name: "s", nimvclPath: "../fake-nimvcl/src")
    let cfg = "--path:\"../../.nimble/pkgs2/nimvcl-0.6.0-deadbeef\"\r\n" &
              "--path:\"../mycustomlib\"\r\n" &
              "# comment\r\n" &
              "@if macosx:\r\n" &
              "  --passL:\"-framework Cocoa\"\r\n" &
              "@end\r\n"
    writeFile(d / "nim.cfg", cfg)
    check p.syncNimCfg()
    let updated = readFile(d / "nim.cfg")
    check updated == "--path:\"../fake-nimvcl/src\"\r\n" &
                     "--path:\"../mycustomlib\"\r\n" &
                     "# comment\r\n" &
                     "@if macosx:\r\n" &
                     "  --passL:\"-framework Cocoa\"\r\n" &
                     "@end\r\n"

  test "a folder whose name would end the quoted entry is not written":
    when defined(posix):
      let d = root / "sync3"
      let vcl = root / "fake\"--define:evil" / "src"
      createDir d
      createDir vcl
      writeFile(vcl / "nimvcl.nim", "")
      let p = Project(filePath: d / "s.nimproj", name: "s", nimvclPath: vcl)
      let cfg = "--path:\"../../.nimble/pkgs2/nimvcl-0.6.0-deadbeef\"\n"
      writeFile(d / "nim.cfg", cfg)
      check p.nimvclSrc == vcl
      check not p.syncNimCfg()
      check readFile(d / "nim.cfg") == cfg

  test "returns false and does not modify nim.cfg when already pointing to nimvclSrc":
    let d = root / "sync2"
    let vcl = root / "fake-nimvcl2" / "src"
    createDir d
    createDir vcl
    writeFile(vcl / "nimvcl.nim", "")
    let p = Project(filePath: d / "s.nimproj", name: "s", nimvclPath: "../fake-nimvcl2/src")
    let cfg = "--path:\"../fake-nimvcl2/src\"\n--threads:on\n"
    writeFile(d / "nim.cfg", cfg)
    let t = getLastModificationTime(d / "nim.cfg")
    sleep 1100
    check not p.syncNimCfg()
    check getLastModificationTime(d / "nim.cfg") == t
    check readFile(d / "nim.cfg") == cfg

  test "leaves unrelated --path entries untouched":
    let d = root / "sync3"
    let vcl = root / "fake-nimvcl3" / "src"
    createDir d
    createDir vcl
    writeFile(vcl / "nimvcl.nim", "")
    let p = Project(filePath: d / "s.nimproj", name: "s", nimvclPath: "../fake-nimvcl3/src")
    let cfg = "--path:\"../mycustomlib\"\n"
    writeFile(d / "nim.cfg", cfg)
    check not p.syncNimCfg()
    check readFile(d / "nim.cfg") == cfg

  test "never replaces an unrelated or optional path, and keeps trailing comments":
    let d = root / "sync5"
    let vcl = root / "fake-nimvcl5" / "src"
    createDir d
    createDir vcl
    writeFile(vcl / "nimvcl.nim", "")
    createDir root / "fake-nimvcl5-extras" / "src"
    let p = Project(filePath: d / "s.nimproj", name: "s", nimvclPath: "../fake-nimvcl5/src")
    # a missing optional dependency, a library that merely mentions the name,
    # and a managed entry that is current, each with a trailing comment
    let keep = "--path:\"../nimvcl-extras/src\" # optional, may be absent\n" &
               "--path:\"../nimvcl-2extras/src\" # a version-like start is not enough\n" &
               "--path:../nimvcl-0.8.0-extras/src\n" &
               "--path:../nimvcl-1.x/src\n" &
               "--path:../vendor/nimvcl_plugins/src\n" &
               "--path:\"../fake-nimvcl5-extras/src\"  # not the core library\n" &
               "--path:\"../fake-nimvcl5/src\" # the real one\n"
    writeFile(d / "nim.cfg", keep)
    check not p.syncNimCfg()
    check readFile(d / "nim.cfg") == keep
    # a stale managed entry is updated and its comment survives, quoted or not
    writeFile(d / "nim.cfg", "--path:\"../old/nimvcl/src\" # core lib\n" &
                             "  --path:../nimvcl-0.5.0/src\t# unquoted\n" &
                             "--path:\"../nimvcl-extras/src\" # mine\n")
    check isNimvclFolderName("nimvcl") and isNimvclFolderName("nimvcl-0.8.0") and
          isNimvclFolderName("nimvcl-0.6.0-deadbeef") and isNimvclFolderName("nimvcl-#head") and
          isNimvclFolderName("nimvcl#v1.2")
    check not isNimvclFolderName("nimvcl-2extras") and not isNimvclFolderName("nimvcl-0.8.0-extras") and
          not isNimvclFolderName("nimvcl-") and not isNimvclFolderName("nimvcl-extras") and
          not isNimvclFolderName("nimvcl-1..2")
    check p.syncNimCfg()
    check readFile(d / "nim.cfg") == "--path:\"../fake-nimvcl5/src\" # core lib\n" &
                                     "  --path:\"../fake-nimvcl5/src\"\t# unquoted\n" &
                                     "--path:\"../nimvcl-extras/src\" # mine\n"

  test "returns false when nim.cfg does not exist":
    let d = root / "sync4"
    let vcl = root / "fake-nimvcl4" / "src"
    createDir d
    createDir vcl
    writeFile(vcl / "nimvcl.nim", "")
    let p = Project(filePath: d / "s.nimproj", name: "s", nimvclPath: "../fake-nimvcl4/src")
    check not p.syncNimCfg()
    check not fileExists(d / "nim.cfg")

suite "rollback errors":
  test "an undo step that fails is named in the error that is raised":
    let d = root / "undoerr"
    createDir d
    var undo: Undo
    writeFile(d / "a.txt", "old")
    undo.writeTracked(d / "a.txt", "new")
    undo.add proc() = raise newException(OSError, "cannot restore b.txt")
    undo.writeTracked(d / "c.txt", "created")
    var msg = ""
    try:
      try: raise newException(ProjectError, "save failed")
      except CatchableError as e: failedAndRolledBack(e, rollback undo)
    except ProjectError as e: msg = e.msg
    check msg.startsWith("save failed") and "Could not put back: cannot restore b.txt" in msg
    check readFile(d / "a.txt") == "old"           # the steps around the failed one still ran
    check not fileExists(d / "c.txt")
    # nothing failed: the original error comes through untouched
    var plain = ""
    try:
      try: raise newException(ProjectError, "save failed")
      except CatchableError as e: failedAndRolledBack(e, rollback(@[]))
    except ProjectError as e: plain = e.msg
    check plain == "save failed"

suite "snapshot rollback":
  test "a project saved by another writer during rollback survives":
    let p = newApplicationProject(root / "snapProject", "app")
    let snap = p.takeSnapshot([])
    p.title = "updated"
    p.save()
    atomicWriteHook = proc(path: string) =
      if path == p.filePath: writeFile(path, "replacement")
    defer: atomicWriteHook = nil
    let failed = snap.restore(p)
    check readFile(p.filePath) == "replacement"
    check failed.len == 1 and "app.nimproj" in failed[0]

  test "rollback only removes new form files still holding the generated bytes":
    let p = newApplicationProject(root / "snapForm", "app")
    let snap = p.takeSnapshot([p.mainPath])
    let u = p.newFormUnit()
    let source = p.nimPathOf(u)
    let form = p.nfmPathOf(u)
    writeFile(source, "replacement")
    let failed = snap.restore(p, [source, form])
    check readFile(source) == "replacement"
    check not fileExists(form)
    check failed.len == 1 and "unit2.nim" in failed[0]

  test "an undo puts back only what the change wrote, and keeps newer files":
    let d = root / "snap"
    createDir d
    let p = Project(filePath: d / "s.nimproj", name: "s")
    let (a, b, c, e) = (d / "a.nim", d / "b.nim", d / "c.nim", d / "e.nim")
    for f in [a, b, c, e]: writeFile(f, "old " & f.extractFilename)
    let snap = p.takeSnapshot([a, b, c, e])
    writeFile(a, "rewritten a")           # the change wrote a, b and c, not e
    writeFile(b, "rewritten b")
    writeFile(c, "rewritten c")
    for (f, t) in [(a, "rewritten a"), (b, "rewritten b"), (c, "rewritten c")]: p.recordWrite(f, t)
    writeFile(b, "someone else's b")       # saved meanwhile: a file the change wrote
    writeFile(e, "someone else's e")       # saved meanwhile: a file it never touched
    let failed = snap.restore(p)
    check readFile(a) == "old a.nim"       # uncontested: rolled back
    check readFile(c) == "old c.nim"
    check readFile(b) == "someone else's b"
    check readFile(e) == "someone else's e"
    check failed.len == 1 and "b.nim" in failed[0]

  test "a snapshot restores nothing the change did not write":
    let d = root / "snap2"
    createDir d
    let p = Project(filePath: d / "s.nimproj", name: "s")
    writeFile(d / "m.nim", "old")
    writeFile(d / "n.nim", "old n")
    let snap = p.takeSnapshot([d / "m.nim", d / "n.nim"])
    writeFile(d / "m.nim", "new")                 # not a recorded write of the change
    writeFile(d / "n.nim", "new n")
    p.recordWrite(d / "n.nim", "new n")
    check snap.restore(p).len == 0
    check readFile(d / "m.nim") == "new"          # untouched files survive the failure
    check readFile(d / "n.nim") == "old n"

  test "the recorded output is what the change wrote, not what was read back":
    let d = root / "snap3"
    createDir d
    let p = Project(filePath: d / "s.nimproj", name: "s")
    writeFile(d / "m.nim", "old")
    let snap = p.takeSnapshot([d / "m.nim"])
    p.recordWrite(d / "m.nim", "mine")            # published ...
    writeFile(d / "m.nim", "someone else's")      # ... and replaced before the rollback
    let failed = snap.restore(p)
    check readFile(d / "m.nim") == "someone else's"
    check failed.len == 1 and "m.nim" in failed[0]

suite "the program's name is reserved":
  test "automatic form numbering skips the program name even with a different main file":
    let p = newApplicationProject(root / "numbering", "unit2")
    moveFile(p.mainPath, p.dir / "start.nim")
    p.mainFile = "start.nim"
    check p.newFormUnit().name == "unit3"

  test "no unit takes the project's name, whichever file is the program":
    let d = root / "reserved"
    createDir d
    let p = Project(filePath: d / "App.nimproj", name: "App", mainFile: "start.nim")
    writeFile(d / "start.nim", "echo 1\n")
    writeFile(d / "App.nim", "echo 2\n")           # not the program file, so no file clash
    expect ProjectError: discard p.addUnit("App", d / "App.nim")
    check p.units.len == 0
    expect ProjectError: discard p.newFormUnit("App")
    check not fileExists(d / "App.nif")              # nothing was written first
    let u = p.addUnit("Helper", d / "Helper.nim")
    writeFile(d / "Helper.nim", "echo 3\n")
    expect ProjectError: p.renameUnit("Helper", "App")
    check p.units.len == 1 and p.units[0].name == u.name

removeSmokeProjects(root)
