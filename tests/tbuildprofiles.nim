## Headless unit and IDE integration tests for Named Build & Run Profiles + Rerun Last.
import std/[unittest, os, strutils, json, sequtils, unicode]
import nimvcl
import ide/[fileio, project, builder, buildprofiles, mainform, ideform,
            idedialogs, ideeditors, projectcommands, buildcontroller, actions,
            quickopen, messagespanel, session, ideconfig, ideui]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

let root = canonicalPath(getTempDir()) / ("nimrad-profiles-" & $getCurrentProcessId())
removeDir root
createDir root

const probeSrc = """
import std/[os, strutils]
const tag {.strdefine.} = "NONE"
when defined(release):
  echo "mode=release"
else:
  echo "mode=debug"
echo "tag=" & tag
echo "cwd=" & getCurrentDir()
echo "argc=" & $paramCount()
for i in 1 .. paramCount():
  echo "arg" & $i & "=" & paramStr(i)
"""

proc mkProbeProject(name: string, extraNimFlags: seq[string] = @[],
                    runArgs: seq[string] = @[]): Project =
  let d = root / name
  createDir d
  writeFile(d / name & ".nim", probeSrc)
  result = Project(filePath: d / name & ".nimproj", name: name, mainFile: name & ".nim",
                   outputDir: "build", nimFlags: extraNimFlags, runArgs: runArgs)
  result.save()

proc noteCaptions(ide: IdeForm): seq[string] =
  for i in 0 ..< ide.messages.list.items.count:
    result.add ide.messages.list.items[i].caption

Application.init()

suite "profile model and backwards-compatible persistence":
  test "legacy .nimproj loads with built-in Debug and Release and stays clean on save":
    let d = root / "legacy"
    createDir d
    writeFile(d / "legacy.nim", probeSrc)
    let legacyJson = """{
  "formatVersion": 1,
  "name": "legacy",
  "mainFile": "legacy.nim",
  "units": [],
  "fonts": [],
  "outputDir": "build",
  "nimFlags": [],
  "defines": [],
  "title": "",
  "version": "",
  "runArgs": [],
  "nimvclPath": ""
}
"""
    writeFile(d / "legacy.nimproj", legacyJson)
    let p = loadProject(d / "legacy.nimproj")
    check p.profileWarning == ""
    check p.activeProfileId == DefaultProfileId
    check p.lastRunProfile == ""
    check p.profiles.len == 2
    check p.profiles[0].id == "debug" and p.profiles[0].builtin and p.profiles[0].buildMode == bmDebug
    check p.profiles[1].id == "release" and p.profiles[1].builtin and p.profiles[1].buildMode == bmRelease
    # Unmodified default profiles do not pollute legacy .nimproj JSON
    let j = p.toJson
    check not j.hasKey("buildProfiles")
    check not j.hasKey("activeProfile")
    check not j.hasKey("lastRunProfile")

  test "custom profiles, favourites, activeProfile, lastRunProfile, and unknown keys round-trip":
    let p = mkProbeProject("roundtrip")
    let custom = p.addBuildProfile(
      name = "Sanitizer (ASan)",
      buildMode = bmCustom,
      outputDir = "out/asan",
      nimcacheDir = "cache/asan",
      compilerArgs = @["-d:profileTag=ASAN", "--opt:none"],
      runArgs = @["--flag", "value with spaces"],
      workingDir = "work",
      favourite = true
    )
    check custom.id == "sanitizer-asan"
    check not custom.builtin
    check p.toggleProfileFavourite(ReleaseProfileId) == (true, true)
    check p.setActiveProfile(custom.id)
    p.lastRunProfile = ReleaseProfileId      # personal state: kept in the user settings, not the .nimproj
    # Attach an unknown future key to verify preservation
    var idx = p.findProfile(custom.id)
    p.buildProfiles[idx].extra = %*{"futureEnv": {"FOO": "1"}}
    p.save()

    let q = loadProject(p.filePath)
    check q.profileWarning == ""
    check q.activeProfileId == DefaultProfileId
    check q.lastRunProfile == ""
    let onDisk = parseJson(readFile(p.filePath))
    check not onDisk.hasKey("activeProfile") and not onDisk.hasKey("lastRunProfile")
    check q.profiles.len == 3
    let got = q.profileById("sanitizer-asan")
    check got.found
    check got.prof.name == "Sanitizer (ASan)"
    check got.prof.outputDir == "out/asan"
    check got.prof.nimcacheDir == "cache/asan"
    check got.prof.compilerArgs == @["-d:profileTag=ASAN", "--opt:none"]
    check got.prof.runArgs == @["--flag", "value with spaces"]
    check got.prof.workingDir == "work"
    check got.prof.favourite
    check q.profileById("release").prof.favourite
    check not q.profileById("debug").prof.favourite
    q.save()
    let raw = parseJson(readFile(q.filePath))
    check raw["buildProfiles"][2]["futureEnv"]["FOO"].getStr == "1"

  test "stable IDs survive rename, deduplicate cleanly, and built-ins cannot be deleted":
    let p = mkProbeProject("stableids")
    let p1 = p.addBuildProfile("Bench Fast")
    check p1.id == "bench-fast"
    let p2 = p.addBuildProfile("Bench-Fast!")
    check p2.id == "bench-fast-2"
    # Renaming keeps the stable ID unchanged
    var renamed = p1
    renamed.name = "Benchmark Ultra"
    check p.updateBuildProfile(renamed)
    check p.profileById("bench-fast").found
    check p.profileById("bench-fast").prof.name == "Benchmark Ultra"
    # Duplicating creates a fresh stable ID and auto-isolates paths
    var srcProf = p.profileById("bench-fast").prof
    srcProf.outputDir = "out/custom-bench"
    srcProf.nimcacheDir = "cache/custom-bench"
    check p.updateBuildProfile(srcProf)
    let dup = duplicateProfile(p.profiles, srcProf)
    check dup.id != srcProf.id and not dup.builtin
    check dup.outputDir == "" and dup.nimcacheDir == ""
    # Built-ins cannot be deleted
    check not p.deleteBuildProfile(DefaultProfileId).deleted
    check not p.deleteBuildProfile(ReleaseProfileId).deleted
    # Deleting active custom profile falls back to debug
    check p.setActiveProfile(p1.id)
    let delRes = p.deleteBuildProfile(p1.id)
    check delRes.deleted and delRes.wasActive and delRes.removedName == "Benchmark Ultra"
    check p.activeProfileId == DefaultProfileId

  test "validation rejects colliding outputs, colliding caches, and output/nimcache compiler flags":
    let p = mkProbeProject("validate")
    expect ProjectError:
      discard p.addBuildProfile("BadOut", compilerArgs = @["--out:hijack"])
    expect ProjectError:
      discard p.addBuildProfile("BadOut2", compilerArgs = @["-o:hijack"])
    expect ProjectError:
      discard p.addBuildProfile("BadCache", compilerArgs = @["--nimcache:shared"])
    expect ProjectError:
      discard p.addBuildProfile("CollideDebugOut", outputDir = "build/debug")
    expect ProjectError:
      discard p.addBuildProfile("CollideDebugCache", outputDir = "out/ok",
                                nimcacheDir = "build/debug/nimcache")
    let ok = p.addBuildProfile("Isolated", outputDir = "out/iso", nimcacheDir = "cache/iso")
    check ok.id == "isolated"
    expect ProjectError:
      discard p.addBuildProfile("Isolated")  # duplicate name


  test "isolation compares resolved folders: links, every output/cache pair, and folders outside the project":
    let p = mkProbeProject("isolation")
    # an output equal to Debug's nimcache (different spelling, same folder)
    expect ProjectError:
      discard p.addBuildProfile("OutIsCache", outputDir = "build/debug/../debug/nimcache")
    # a cache equal to Debug's output
    expect ProjectError:
      discard p.addBuildProfile("CacheIsOut", outputDir = "out/cio", nimcacheDir = "build/debug")
    # a profile whose output and cache are one folder
    expect ProjectError:
      discard p.addBuildProfile("SelfShare", outputDir = "out/self", nimcacheDir = "out/self")
    # absolute paths and `..` leave the project
    expect ProjectError:
      discard p.addBuildProfile("Abs", outputDir = root / "elsewhere" / "abs")
    expect ProjectError:
      discard p.addBuildProfile("Up", nimcacheDir = "../upcache")
    try:
      discard p.addBuildProfile("Up2", outputDir = "../up2out")
      check false
    except ProjectError as e:
      check "outside the project folder" in e.msg
    # a symlink to Debug's output folder is Debug's output folder
    when defined(posix):
      createDir p.dir / "build" / "debug"
      createSymlink(p.dir / "build" / "debug", p.dir / "linked")
      expect ProjectError:
        discard p.addBuildProfile("ViaLink", outputDir = "linked")
      # a link out of the project is outside the project, however short the path
      createDir root / "outside-target"
      createSymlink(root / "outside-target", p.dir / "escape")
      expect ProjectError:
        discard p.addBuildProfile("Escape", outputDir = "escape/out")
      # `link/..` leaves the link's target, not the link's folder
      expect ProjectError:
        discard p.addBuildProfile("DotDot", outputDir = "escape/../inside-looking")
    # an isolated one still passes
    check p.addBuildProfile("Fine", outputDir = "out/fine", nimcacheDir = "cache/fine").id == "fine"

  when defined(posix):
    test "validation and compilation resolve the same destination, also after `..` and missing folders":
      let p = mkProbeProject("onedest")
      createDir p.dir / "sub" / "nested"
      createSymlink(p.dir / "sub" / "nested", p.dir / "link")
      let via = p.addBuildProfile("Via", outputDir = "link/../build/debug")
      # validated as sub/build/debug, and that is what the compiler is told too
      check p.profileOutputPath(via) == p.dir / "sub" / "build" / "debug"
      check p.profileExePath(via).startsWith(p.dir / "sub" / "build" / "debug")
      let args = p.compileArgs(via)
      check ("--outdir:" & p.dir / "sub" / "build" / "debug") in args
      check ("--nimcache:" & p.dir / "sub" / "build" / "debug" / "nimcache") in args
      # a link met after a missing folder and `..` is still followed
      createDir root / "onedest-outside"
      createSymlink(root / "onedest-outside", p.dir / "escape")
      expect ProjectError:
        discard p.addBuildProfile("Missing", outputDir = "missing/../escape/out")
      createDir p.dir / "build" / "debug"
      createSymlink(p.dir / "build" / "debug", p.dir / "toDebug")
      expect ProjectError:
        discard p.addBuildProfile("Missing2", outputDir = "missing/../toDebug")

suite "isolated outputs, nimcaches, and structured arguments":
  test "Debug, Release, and Custom profiles build to separate executables and caches without clobbering":
    let p = mkProbeProject("isolated")
    let workSub = p.dir / "worksub"
    createDir workSub
    let pwnPath = workSub / "pwned"
    let custom = p.addBuildProfile(
      name = "Custom Probe",
      buildMode = bmCustom,
      outputDir = "out/probe",
      nimcacheDir = "caches/probe",
      compilerArgs = @["-d:tag=CUSTOM_TAG"],
      runArgs = @["plain", "two words", "; touch " & pwnPath, "$(touch " & pwnPath & ")", "\"quoted\""],
      workingDir = "worksub"
    )
    p.save()

    # Build Debug
    check p.setActiveProfile(DefaultProfileId)
    let dbgExe = p.exePath
    let dbgCache = p.nimcachePath
    let rDbg = p.compileProjectSync()
    check rDbg.ok and rDbg.exe == dbgExe and fileExists(dbgExe)
    check dirExists(dbgCache)
    check p.isUpToDate()

    # Build Release
    check p.setActiveProfile(ReleaseProfileId)
    let relExe = p.exePath
    let relCache = p.nimcachePath
    check relExe != dbgExe and relCache != dbgCache
    check "-d:release" in p.compileArgs()
    let rRel = p.compileProjectSync()
    check rRel.ok and rRel.exe == relExe and fileExists(relExe)
    check dirExists(relCache)
    check p.isUpToDate()

    # Build Custom
    check p.setActiveProfile(custom.id)
    let cusExe = p.exePath
    let cusCache = p.nimcachePath
    check cusExe != dbgExe and cusExe != relExe
    check cusCache != dbgCache and cusCache != relCache
    let rCus = p.compileProjectSync()
    check rCus.ok and rCus.exe == cusExe and fileExists(cusExe)
    check dirExists(cusCache)
    check p.isUpToDate()

    # Switching back: Debug and Release executables and stamps are still intact and up-to-date!
    check fileExists(dbgExe) and fileExists(relExe) and fileExists(cusExe)
    check p.setActiveProfile(DefaultProfileId)
    check p.isUpToDate()
    check p.setActiveProfile(ReleaseProfileId)
    check p.isUpToDate()

    # Run each binary directly and confirm distinct builds + no shell injection
    let outDbg = runCapture(dbgExe, p.profileRunArgs(p.profileById("debug").prof),
                            p.profileWorkingDir(p.profileById("debug").prof))
    check outDbg.exitCode == 0
    check "mode=debug" in outDbg.lines and "tag=NONE" in outDbg.lines

    let outRel = runCapture(relExe, p.profileRunArgs(p.profileById("release").prof),
                            p.profileWorkingDir(p.profileById("release").prof))
    check outRel.exitCode == 0
    check "mode=release" in outRel.lines and "tag=NONE" in outRel.lines

    let outCus = runCapture(cusExe, p.profileRunArgs(custom), p.profileWorkingDir(custom))
    check outCus.exitCode == 0
    check "mode=debug" in outCus.lines and "tag=CUSTOM_TAG" in outCus.lines
    check ("cwd=" & workSub) in outCus.lines
    check "argc=5" in outCus.lines
    check "arg1=plain" in outCus.lines
    check "arg2=two words" in outCus.lines
    check ("arg3=; touch " & pwnPath) in outCus.lines
    check ("arg4=$(touch " & pwnPath & ")") in outCus.lines
    check "arg5=\"quoted\"" in outCus.lines
    check not fileExists(pwnPath)

suite "build-mode flags belong to profiles":
  const legacyHead = """{
  "formatVersion": 1,
  "name": "NAME",
  "mainFile": "NAME.nim",
  "outputDir": "build",
  "nimFlags": FLAGS
}"""
  proc legacyProject(name, flags: string): string =
    let d = root / name
    createDir d
    writeFile(d / name & ".nim", probeSrc)
    writeFile(d / name & ".nimproj", legacyHead.replace("NAME", name).replace("FLAGS", flags))
    d / name & ".nimproj"

  test "legacy -d:release moves to Release; Debug stays a debug build; Release stays the active profile":
    let p = loadProject(legacyProject("modeflags", """["-d:release", "-d:keepme"]"""))
    check p.nimFlags == @["-d:keepme"]
    check p.projectModified                          # the migration is saved only on request
    check p.migratedActiveProfile == ReleaseProfileId
    check "Release" in p.profileWarning and "Debug builds in debug mode" in p.profileWarning
    check "-d:release" notin p.compileArgs(p.profileById(DefaultProfileId).prof)
    check "-d:release" in p.compileArgs(p.profileById(ReleaseProfileId).prof)
    check "-d:keepme" in p.compileArgs(p.profileById(DefaultProfileId).prof)
    p.save()
    let q = loadProject(p.filePath)
    check q.nimFlags == @["-d:keepme"] and not q.projectModified and q.profileWarning == ""

  test "a migrated release project starts every user, not only the first, on Release":
    let path = legacyProject("modeshared", """["-d:release"]""")
    let p = loadProject(path)
    check p.defaultProfile == ReleaseProfileId
    p.save()
    check parseJson(readFile(path))["defaultProfile"].getStr == ReleaseProfileId
    for who in ["first", "second"]:
      let ide = newIdeForm(settingsFile = root / ("shared-" & who & ".json"))
      ide.projectLockDir = root / ("shared-locks-" & who)
      ide.showWindow(1200, 720)
      check ide.openProject(path)
      check ide.project.activeProfileId == ReleaseProfileId      # no state of this user yet
      check ide.closeProject()
    # a missing, unknown or retired id means Debug
    for bad in ["", "nope"]:
      var j = parseJson(readFile(path))
      if bad.len > 0: j["defaultProfile"] = %bad else: j.delete("defaultProfile")
      writeFile(path, $j)
      let ide = newIdeForm(settingsFile = root / ("shared-bad" & bad & ".json"))
      ide.projectLockDir = root / "shared-locks-bad"
      ide.showWindow(1200, 720)
      check ide.openProject(path)
      check ide.project.activeProfileId == DefaultProfileId
      check ide.closeProject()

  test "other mode flags move to the matching profile; mixed flags are reported":
    let p = loadProject(legacyProject("modemixed", """["-d:danger", "--opt:speed", "--opt:none", "-d:debug"]"""))
    check p.nimFlags.len == 0
    let rel = p.profileById(ReleaseProfileId).prof
    let dbg = p.profileById(DefaultProfileId).prof
    check rel.compilerArgs == @["-d:danger", "--opt:speed", "--opt:none"]   # the optimisation follows the release build
    check dbg.compilerArgs == @["-d:debug"]
    check p.migratedActiveProfile == ReleaseProfileId        # release took effect before
    check "both release and debug flags" in p.profileWarning
    let onlyDebug = loadProject(legacyProject("modedebug", """["--opt:none"]"""))
    check onlyDebug.migratedActiveProfile == ""
    check onlyDebug.profileById(DefaultProfileId).prof.compilerArgs == @["--opt:none"]

  test "--opt alone is an optimisation setting: no Release, no release define":
    for opt in ["--opt:speed", "--opt:size", "--OPT: Speed"]:
      let p = loadProject(legacyProject("modeopt", "[\"" & opt & "\", \"-d:keepme\"]"))
      check p.migratedActiveProfile == ""            # Release is not selected
      check p.nimFlags == @["-d:keepme"]
      let dbg = p.profileById(DefaultProfileId).prof
      check dbg.compilerArgs == @[opt]               # kept on the profile that built before
      check dbg.buildMode == bmDebug and p.profileById(ReleaseProfileId).prof.compilerArgs.len == 0
      check "does not make the profile a release build" in p.profileWarning
      check "-d:release" notin p.compileArgs(dbg) and opt in p.compileArgs(dbg)
      check p.activeProfileId == DefaultProfileId
    # a release define still wins, and the optimisation goes with it
    let both = loadProject(legacyProject("modeoptrel", """["--opt:size", "-d:release"]"""))
    check both.migratedActiveProfile == ReleaseProfileId
    check both.profileById(ReleaseProfileId).prof.compilerArgs == @["--opt:size"]   # plain -d:release is implied
    check both.profileById(DefaultProfileId).prof.compilerArgs.len == 0

  test "a release define moves to Release like a flag does":
    let path = legacyProject("modedefine", """["-d:keepme"], "defines": ["release", "level=2"]""")
    let p = loadProject(path)
    check p.defines == @["level=2"]
    check p.nimFlags == @["-d:keepme"]
    check p.migratedActiveProfile == ReleaseProfileId
    check "-d:release" notin p.compileArgs(p.profileById(DefaultProfileId).prof)
    check "-d:level=2" in p.compileArgs(p.profileById(DefaultProfileId).prof)
    p.defines = @["danger"]
    check "build profile" in p.buildFlagError()

  test "the Project Options hint recommends no define that the options refuse":
    for d in ProjectOptionsExampleDefines:
      check d in ProjectOptionsHint
      check modeFlagError(["-d:" & d]) == ""
    check "e.g.  release" notin ProjectOptionsHint
    check modeFlagError(["-d:release"]).len > 0

  test "a Debug profile cannot carry release flags, a project cannot carry mode flags":
    let p = mkProbeProject("modevalid")
    var dbg = p.profileById(DefaultProfileId).prof
    dbg.compilerArgs = @["-d:release"]
    expect ProjectError:
      discard p.updateBuildProfile(dbg)
    dbg.buildMode = bmCustom
    check p.updateBuildProfile(dbg)
    p.nimFlags = @["-d:danger"]
    check "build profile" in p.buildFlagError()

  test "opening a legacy -d:release project builds Debug as debug and keeps Release as the default":
    let ide = newIdeForm(settingsFile = root / "mode-settings.json")
    ide.projectLockDir = root / "mode-locks"
    ide.showWindow(1200, 720)
    var errs: seq[string]
    ide.showError = proc(text: string) = errs.add text
    ide.askSave = proc(unitName: string): SaveChoice = scSave
    let path = legacyProject("modeide", """["-d:release"]""")
    check ide.openProject(path)
    check ide.project.activeProfileId == ReleaseProfileId
    check ide.noteCaptions().anyIt("moved from the project flags" in it)
    # Debug is a real debug build now
    check ide.selectBuildProfile(DefaultProfileId)
    check ide.run()
    check ide.waitIdle(120)
    check "mode=debug" in ide.messages.output.text
    # the choice sticks across a reopen, also once the migrated flags were saved
    ide.project.save()
    check ide.closeProject()
    check ide.openProject(path)
    check ide.project.activeProfileId == DefaultProfileId
    check ide.rerunLast()
    check ide.waitIdle(120)
    # project options refuse a mode flag that would again apply to every profile
    errs.setLen 0
    ide.applyOptions ProjectOptions(outputDir: "build", flags: "-d:release")
    check errs.anyIt("build profile" in it)
    check ide.project.nimFlags.len == 0
    # and a word that is no option, which nim would take as the file to compile
    errs.setLen 0
    ide.applyOptions ProjectOptions(outputDir: "build", flags: "--threads:on useFoo")
    check errs.anyIt("'useFoo'" in it and "not an option" in it)
    check ide.project.nimFlags.len == 0
    ide.applyOptions ProjectOptions(outputDir: "build", flags: "--define: useFoo")
    check errs.len == 1 and ide.project.nimFlags.len == 2
    check ide.closeProject()
    ide.close()

suite "config files and the build mode":
  test "a nim.cfg that defines release is reported when a Debug profile builds":
    let proj = mkProbeProject("cfgrelease")
    writeFile(proj.dir / "nim.cfg", "# project settings\n-d:release\n--nimcache:\"" &
              (root / "cfgrelease" / "cfgcache").toPosixPath & "\"\n")
    let ide = newIdeForm(settingsFile = root / "cfg-settings.json")
    ide.projectLockDir = root / "cfg-locks"
    ide.showWindow(1200, 720)
    ide.askSave = proc(unitName: string): SaveChoice = scSave
    check ide.openProject(proj.filePath)
    check ide.project.activeProfileId == DefaultProfileId
    check ide.run()
    check ide.waitIdle(120)
    check "mode=release" in ide.messages.output.text         # the file is what makes Debug a release build
    let notes = ide.noteCaptions().filterIt("may enable release mode" in it)
    check notes.len == 1 and "'nim.cfg' line 2" in notes[0] and "Debug" in notes[0]
    # the cache of the profile is its own: the command line wins over nim.cfg
    check dirExists(proj.dir / "build" / "debug" / "nimcache")
    check not dirExists(proj.dir / "cfgcache")
    # the Release profile is not told, and a project without such a file is not either
    check ide.selectBuildProfile(ReleaseProfileId)
    check ide.run()
    check ide.waitIdle(120)
    check ide.noteCaptions().allIt("may enable release mode" notin it)
    check ide.closeProject()
    ide.close()

suite "loaded projects are validated":
  proc rawProject(name, extra: string, outputDir = "build"): string =
    let d = root / name
    createDir d
    writeFile(d / name & ".nim", probeSrc)
    writeFile(d / name & ".nimproj", "{\"formatVersion\": 1, \"name\": \"" & name &
              "\", \"mainFile\": \"" & name & ".nim\", \"outputDir\": \"" & outputDir &
              "\", " & extra & "}")
    d / name & ".nimproj"

  test "malformed and duplicate entries are reported and kept in the file":
    let path = rawProject("badentries", """"buildProfiles": [
      {"id": "debug", "name": "Debug"},
      {"id": "fast", "name": "Fast"},
      {"id": "fast", "name": "Fast again"},
      {"id": "has space", "name": "Broken"},
      42]""")
    let p = loadProject(path)
    check p.profiles.len == 3                    # debug, release, fast
    check p.profileById("fast").prof.name == "Fast"
    check p.profileWarning.splitLines.len == 3
    check "entry 3" in p.profileWarning and "repeats the ID 'fast'" in p.profileWarning
    check "entry 4" in p.profileWarning and "has space" in p.profileWarning
    check "entry 5" in p.profileWarning
    p.save()                                      # nothing is lost by saving
    let raw = parseJson(readFile(path))["buildProfiles"]
    check raw.len == 6
    check raw[5].kind == JInt and raw[3]["name"].getStr == "Fast again"

  test "a retired ID cannot come back from a preserved duplicate entry":
    let path = rawProject("retiredback", """"buildProfiles": [
      {"id": "fast", "name": "Fast"},
      {"id": "fast", "name": "Fast again"}]""")
    let p = loadProject(path)
    check p.profileById("fast").prof.name == "Fast"
    check p.deleteBuildProfile("fast").deleted
    p.save()
    let again = loadProject(path)
    check not again.profileById("fast").found
    check again.activeProfileId == DefaultProfileId
    check again.retiredProfileIds == @["fast"]
    check "deleted profile" in again.profileWarning and "entry 3" in again.profileWarning
    again.save()                                   # still kept, not lost
    check parseJson(readFile(path))["buildProfiles"].len == 3
    # a set that names a retired ID is refused outright
    var list = again.profiles
    list.add BuildProfile(id: "fast", name: "Back", buildMode: bmCustom)
    check "cannot be used again" in again.validateProjectProfiles(list)

  test "a set-aside duplicate stays unused when the entry it repeated is removed from the file":
    let path = rawProject("setaside", """"buildProfiles": [
      {"id": "a", "name": "A"},
      {"id": "fast", "name": "Fast", "runArgs": ["one"]},
      {"id": "fast", "name": "Fast again", "runArgs": ["two"]},
      {"id": "slow", "name": "Slow"}]""")
    let p = loadProject(path)
    check p.profileById("fast").prof.runArgs == @["one"]
    p.save()
    let saved = parseJson(readFile(path))["buildProfiles"]
    check saved[4][IgnoredEntryKey].getStr.len > 0         # the duplicate says it was set aside
    check not saved[3].hasKey(IgnoredEntryKey)
    check not p.projectModified
    # the accepted entry disappears from the file without the ID being retired
    # (a hand edit, a merge, another tool): the duplicate must not take its place
    var edited = parseJson(readFile(path))
    var kept = newJArray()
    for i, e in edited["buildProfiles"].getElems:
      if i != 3: kept.add e
    edited["buildProfiles"] = kept
    writeFile(path, edited.pretty)
    let again = loadProject(path)
    check not again.profileById("fast").found
    check again.profiles.mapIt(it.id) == @["debug", "release", "a", "slow"]
    check "set aside" in again.profileWarning and "Fast again" notin again.profileWarning
    check IgnoredEntryKey in again.profileWarning
    # it cannot be the active or last-run profile either
    again.activeProfile = "fast"
    again.lastRunProfile = "fast"
    check again.activeProfileId == DefaultProfileId
    check not again.profileById(again.lastRunProfile).found
    again.save()                                           # still kept, with its note
    let final = parseJson(readFile(path))["buildProfiles"]
    check final.len == 5 and final[3]["name"].getStr == "Fast again"
    check IgnoredEntryKey in final[3]
    # removing the note is how a user takes it into use
    var released = parseJson(readFile(path))
    released["buildProfiles"][3].delete(IgnoredEntryKey)
    writeFile(path, released.pretty)
    check loadProject(path).profileById("fast").prof.runArgs == @["two"]

  test "an entry with a wrongly typed field is rejected and written back exactly where it was":
    let path = rawProject("strictfields", """"buildProfiles": [
      {"id": "a", "name": "A"},
      {"id": "fast", "runArgs": [1, "x"], "buildMode": "typo"},
      {"id": "b", "name": "B", "favourite": "yes"},
      {"id": "c", "name": "C", "compilerArgs": "-d:x"},
      {"id": "d", "name": "D", "buildMode": "fast"},
      {"id": "e", "name": "E", "outputDir": 5},
      {"id": "f", "name": "F", "buildMode": "Custom", "runArgs": ["ok"]}]""")
    let p = loadProject(path)
    check p.profiles.mapIt(it.id) == @["debug", "release", "a", "f"]
    check p.profileById("f").prof.buildMode == bmCustom and p.profileById("f").prof.runArgs == @["ok"]
    for n in 2 .. 6: check ("entry " & $n & " is malformed") in p.profileWarning
    check "'runArgs' has an entry that is not text" in p.profileWarning
    check "build mode 'fast'" in p.profileWarning
    let before = parseJson(readFile(path))["buildProfiles"]
    p.save()
    let after = parseJson(readFile(path))["buildProfiles"]
    check after.len == 9                       # debug and release are added, nothing else changes
    for i in 1 .. 5: check after[i + 2] == before[i]    # the rejected ones, as written, after "a"
    check after[8]["id"].getStr == "f"
    check after[2]["id"].getStr == "a" and after[3]["id"].getStr == "fast"
    check after[3]["runArgs"][0].kind == JInt and after[3]["buildMode"].getStr == "typo"
    let again = loadProject(path)
    check again.profiles.mapIt(it.id) == p.profiles.mapIt(it.id)
    check not again.profileById("fast").found

  test "a buildProfiles value that is not a list is kept as it is and blocks profile edits":
    for raw in ["""{"id": "fast", "name": "Fast"}""", "\"fast\"", "7"]:
      let path = rawProject("notalist", """"buildProfiles": """ & raw)
      let p = loadProject(path)
      check p.profiles.mapIt(it.id) == @["debug", "release"]
      check "not a list" in p.profileWarning
      check not p.projectModified
      p.save()
      check parseJson(readFile(path))["buildProfiles"] == parseJson(raw)
      check "profiles cannot be changed" in p.validateProjectProfiles(
        p.profiles & BuildProfile(id: "x", name: "X", buildMode: bmCustom))
      expect ProjectError: discard p.addBuildProfile("Extra")
      p.save()
      check parseJson(readFile(path))["buildProfiles"] == parseJson(raw)
      check not loadProject(path).profileById("fast").found

  test "colliding or outside folders are reported on load and refuse a build":
    let shared = loadProject(rawProject("shared", """"buildProfiles": [
      {"id": "a", "name": "A", "outputDir": "out/x"},
      {"id": "b", "name": "B", "outputDir": "out/x"}]"""))
    check "Builds are blocked" in shared.profileWarning and "shares its output folder" in shared.profileWarning
    check "shares its output folder" in shared.buildFlagError()
    let outside = loadProject(rawProject("outside", "\"nimFlags\": []", outputDir = "../outside-build"))
    check "outside the project folder" in outside.profileWarning
    check "Project > Options" in outside.buildFlagError()
    let fine = loadProject(rawProject("fine", "\"nimFlags\": []"))
    check fine.profileWarning == "" and fine.buildFlagError() == ""

  test "the IDE reports a bad profile set at open, refuses to build, and checks the base folder on change":
    let ide = newIdeForm(settingsFile = root / "valid-settings.json")
    ide.projectLockDir = root / "valid-locks"
    ide.showWindow(1200, 720)
    var errs: seq[string]
    ide.showError = proc(text: string) = errs.add text
    ide.askSave = proc(unitName: string): SaveChoice = scSave
    ide.askOutsideFolders = proc(name: string, folders: seq[string]): bool = false
    let path = rawProject("idebad", """"buildProfiles": [
      {"id": "a", "name": "A", "outputDir": "out/x"},
      {"id": "b", "name": "B", "outputDir": "out/x"}]""")
    check ide.openProject(path)
    check ide.noteCaptions().anyIt("Builds are blocked" in it)
    ide.messages.clear()
    check not ide.run()
    check ide.noteCaptions().anyIt("shares its output folder" in it)
    check ide.buildPhase == bpIdle
    check ide.closeProject()
    # a base folder that would make an automatic folder collide with a custom one is refused
    let p2 = mkProbeProject("basechange")
    discard p2.addBuildProfile("Mine", outputDir = "alt/debug")
    p2.save()
    check ide.openProject(p2.filePath)
    errs.setLen 0
    ide.applyOptions ProjectOptions(outputDir: "alt", flags: "")
    check errs.len == 1 and "shares" in errs[0]
    check ide.project.outputDir == "build"
    ide.applyOptions ProjectOptions(outputDir: "elsewhere", flags: "")
    check ide.project.outputDir == "elsewhere"
    errs.setLen 0
    ide.applyOptions ProjectOptions(outputDir: "../outside", flags: "")
    check errs.len == 1 and "outside the project folder" in errs[0]
    check ide.project.outputDir == "elsewhere"
    check ide.closeProject()
    ide.close()

suite "folders outside the project need this user's approval":
  const asked = "outside"
  proc outsideProject(name: string, outputDir: string): string =
    let d = root / name
    createDir d
    writeFile(d / name & ".nim", probeSrc)
    writeFile(d / name & ".nimproj", "{\"formatVersion\": 1, \"name\": \"" & name &
              "\", \"mainFile\": \"" & name & ".nim\", \"outputDir\": \"" & outputDir & "\"}")
    d / name & ".nimproj"

  test "an approved resolved folder passes containment, collisions still apply, a new folder needs a new approval":
    let p = loadProject(outsideProject("apmodel", "../apmodel-out"))
    let outs = p.outsideDestinations(p.profiles)
    check outs.len == 4                              # output and nimcache of Debug and Release
    check "outside the project folder" in p.buildFlagError()
    check "when Compile or Run asks" in p.buildFlagError()
    let paths = outs.mapIt(it.path)
    check p.validateProjectProfiles(p.profiles, paths) == ""      # what an approval would make valid
    p.approvedDestinations = paths
    check p.outsideDestinations(p.profiles).len == 0
    check p.outsideDestinations(p.profiles, includeApproved = true).len == 4
    check p.buildFlagError() == ""
    check ("--outdir:" & root / "apmodel-out" / "debug") in p.compileArgs()
    # collision checks apply to approved folders as well
    var dup = p.profiles
    dup.add BuildProfile(id: "same", name: "Same", buildMode: bmCustom,
                         outputDir: "../apmodel-out/debug/nimcache", nimcacheDir: "cache/same")
    p.approvedDestinations.add root / "apmodel-out" / "debug" / "nimcache"   # already Debug's cache
    check "same folder" in p.validateProjectProfiles(dup)
    p.approvedDestinations.setLen(p.approvedDestinations.len - 1)
    # another destination is not covered by the old approval
    p.outputDir = "../apmodel-other"
    check "outside the project folder" in p.buildFlagError()
    check p.outsideDestinations(p.profiles).len == 4
    p.outputDir = "../apmodel-out"
    check p.buildFlagError() == ""
    # a link that now leads elsewhere changes the resolved folder
    when defined(posix):
      createDir root / "apmodel-t1"
      createDir root / "apmodel-t2"
      createSymlink(root / "apmodel-t1", root / "apmodel-link")
      p.outputDir = "../apmodel-link"
      p.approvedDestinations = p.outsideDestinations(p.profiles).mapIt(it.path)
      check p.buildFlagError() == ""
      removeFile root / "apmodel-link"
      createSymlink(root / "apmodel-t2", root / "apmodel-link")
      check "outside the project folder" in p.buildFlagError()

  test "the IDE asks at open, on a refused build and on an options change, and remembers the answer per user":
    let ide = newIdeForm(settingsFile = root / "outside-settings.json")
    ide.projectLockDir = root / "outside-locks"
    ide.showWindow(1200, 720)
    var errs: seq[string]
    ide.showError = proc(text: string) = errs.add text
    ide.askSave = proc(unitName: string): SaveChoice = scSave
    var asks: seq[seq[string]]
    var answer = false
    ide.askOutsideFolders = proc(name: string, folders: seq[string]): bool =
      asks.add folders
      answer
    let path = outsideProject("apide", "../apide-out")
    # declined at open: reported, builds refused, the build asks again
    check ide.openProject(path)
    check asks.len == 1 and asks[0].len == 4 and "apide-out" in asks[0][0]
    check ide.noteCaptions().anyIt("Builds are blocked" in it and "outside the project folder" in it)
    check not ide.run()
    check asks.len == 2
    check ide.noteCaptions().anyIt("outside the project folder" in it)
    check ide.project.approvedDestinations.len == 0
    check not fileExists(root / "apide-out" / "debug" / "apide".addFileExt(ExeExt))
    # approved by the build's own question: the build goes on, the approval is kept in the settings
    answer = true
    check ide.run()
    check ide.waitIdle(120)
    check asks.len == 3
    check fileExists(root / "apide-out" / "debug" / "apide".addFileExt(ExeExt))
    let st = ide.settings.profileStateOf(ide.project.filePath)
    check st.approvedOutside.len == 4
    check "apide-out" in loadSettings(ide.settingsFile).profileStateOf(ide.project.filePath).approvedOutside[0]
    check "approvedOutside" notin readFile(ide.project.filePath)         # personal: not in the .nimproj
    check ide.project.profileWarning.find("Builds are blocked") < 0
    # reopened: no question, builds
    check ide.closeProject()
    check ide.openProject(path)
    check asks.len == 3
    check ide.project.profileWarning.find("Builds are blocked") < 0
    check ide.project.buildFlagError() == ""
    # a different folder is asked again (and a declined one is not kept)
    answer = false
    errs.setLen 0
    ide.applyOptions ProjectOptions(outputDir: "../apide-moved", flags: "")
    check asks.len == 4 and errs.len == 1 and "outside the project folder" in errs[0]
    check ide.project.outputDir == "../apide-out"
    answer = true
    ide.applyOptions ProjectOptions(outputDir: "../apide-moved", flags: "")
    check asks.len == 5 and ide.project.outputDir == "../apide-moved"
    check ide.project.buildFlagError() == ""
    # another user (settings without the approval) is asked again
    check ide.closeProject()
    let other = newIdeForm(settingsFile = root / "outside-settings-other.json")
    other.projectLockDir = root / "outside-locks"
    other.showWindow(1200, 720)
    var otherAsks = 0
    other.askOutsideFolders = proc(name: string, folders: seq[string]): bool =
      inc otherAsks
      false
    other.showError = proc(text: string) = discard
    check other.openProject(path)
    check otherAsks == 1 and other.project.approvedDestinations.len == 0
    check other.closeProject()
    other.close()
    ide.close()

  test "an approval that cannot be written is not kept":
    let ide = newIdeForm(settingsFile = root / "not-a-dir2" / "settings.json")
    writeFile(root / "not-a-dir2", "x")                  # the settings folder cannot be made
    ide.projectLockDir = root / "outside-locks2"
    ide.showWindow(1200, 720)
    var errs: seq[string]
    ide.showError = proc(text: string) = errs.add text
    ide.askSave = proc(unitName: string): SaveChoice = scSave
    ide.askOutsideFolders = proc(name: string, folders: seq[string]): bool = true
    check ide.openProject(outsideProject("apfail", "../apfail-out"))
    check errs.anyIt("Cannot save the build profile state" in it)
    check ide.project.approvedDestinations.len == 0
    check not ide.run()
    check ide.closeProject()
    ide.close()

suite "IDE build profiles UI, favourites, Quick Open, and Rerun Last":
  let ide = newIdeForm(settingsFile = root / "ide-settings.json")
  ide.projectLockDir = root / "locks"
  ide.showWindow(1200, 720)
  var ideErrors: seq[string]
  ide.showError = proc(text: string) = ideErrors.add text
  ide.askSave = proc(unitName: string): SaveChoice = scSave

  test "toolbar selector, exact target executable display, favourites, and Run menu":
    let p = mkProbeProject("ideproj")
    createDir p.dir / "subwork"
    check ide.openProject(p.filePath)
    ide.sync()

    # Initial state: Debug active, exact target executable displayed beside Run, Rerun Last disabled
    check ide.project.activeProfileId == DefaultProfileId
    check ide.displayedTargetExe() == "build/debug/" & "ideproj".addFileExt(ExeExt)
    check ide.displayedProfileLabel() == "Debug"
    check "build/debug/" in ide.acts[aRun].hint
    check not ide.acts[aRerunLast].enabled
    check not ide.rerunLast()

    # Switch to Release via toolbar selector
    let relIdx = ide.profileComboIds.find(ReleaseProfileId)
    check relIdx >= 0
    ide.profileCombo.itemIndex = relIdx
    ide.profileCombo.onChange(ide.profileCombo)
    ide.sync()
    check ide.project.activeProfileId == ReleaseProfileId
    check ide.displayedTargetExe() == "build/release/" & "ideproj".addFileExt(ExeExt)
    check ide.displayedProfileLabel() == "Release"
    check "Release" in ide.acts[aRun].hint

    # Pin Release as favourite: moves first with `* ` prefix in toolbar & Run > Build Profile menu
    check ide.acts[aToggleProfileFav].enabled
    check not ide.acts[aToggleProfileFav].checked
    discard ide.acts[aToggleProfileFav].execute()
    ide.sync()
    check ide.acts[aToggleProfileFav].checked
    check ide.profileComboIds[0] == ReleaseProfileId
    check ide.profileCombo.items[0] == "* Release"
    let menuItems = toSeq(ide.profileMenu.items)
    check menuItems.len >= 4
    check menuItems[0].caption.startsWith("* Release")
    check menuItems[0].checked

    # Persists favourite & active profile across close/reopen
    let projPath = ide.project.filePath
    check ide.closeProject()
    check ide.openProject(projPath)
    ide.sync()
    check ide.project.activeProfileId == ReleaseProfileId
    check ide.project.profileById(ReleaseProfileId).prof.favourite
    check ide.displayedProfileLabel() == "* Release"
    check ide.displayedTargetExe() == "build/release/" & "ideproj".addFileExt(ExeExt)

  test "BuildProfilesDialog drives add, edit, duplicate, favourite, validation, and delete":
    let d = newBuildProfilesDialog(ide.project, ide.project.profiles, ide.project.activeProfileId)
    check d.profiles.len == 2
    # Built-in cannot be deleted
    check not d.delBtn.enabled
    check not d.deleteSelected()

    # Add custom profile and edit its structured fields
    d.addProfile("Fast Probe")
    check d.profiles.len == 3
    let addedId = d.profiles[2].id
    check addedId == "fast-probe"
    check d.delBtn.enabled
    d.modeCombo.itemIndex = ord(bmCustom)
    d.modeCombo.onChange(d.modeCombo)
    d.outputDirEdit.text = "out/fast"
    d.outputDirEdit.onChange(d.outputDirEdit)
    d.nimcacheDirEdit.text = "cache/fast"
    d.nimcacheDirEdit.onChange(d.nimcacheDirEdit)
    d.compilerArgsEdit.text = "-d:tag=FAST_V1"
    d.compilerArgsEdit.onChange(d.compilerArgsEdit)
    d.runArgsEdit.text = "--alpha \"beta gamma\""
    d.runArgsEdit.onChange(d.runArgsEdit)
    d.workingDirEdit.text = "subwork"
    d.workingDirEdit.onChange(d.workingDirEdit)
    d.favCheck.checked = true
    d.favCheck.onChange(d.favCheck)
    check "out/fast/" in d.targetPreviewLabel.caption
    check d.validate() == ""

    # Duplicate produces an isolated copy without colliding
    d.duplicateSelected()
    check d.profiles.len == 4
    check d.profiles[3].id != addedId
    check d.validate() == ""

    # Introducing a conflicting --out flag fails validation
    d.compilerArgsEdit.text = "--out:bad"
    d.compilerArgsEdit.onChange(d.compilerArgsEdit)
    check "--out:bad" in d.validate()
    # Delete the duplicate -> valid again
    check d.deleteSelected()
    check d.profiles.len == 3
    check d.validate() == ""

    let collected = d.collect()
    d.form.free()
    check ide.applyBuildProfiles(collected.profiles, addedId)
    ide.sync()
    check ide.project.activeProfileId == "fast-probe"
    check ide.displayedTargetExe() == "out/fast/" & "ideproj".addFileExt(ExeExt)

  test "Quick Open exposes favourite profile switch/run commands and Rerun Last":
    var seenItems: seq[QuickOpenItem]
    ide.askQuickOpen = proc(initialQuery: string,
                            search: proc(q: string): seq[QuickOpenItem]): tuple[ok: bool, item: QuickOpenItem] =
      seenItems = search(initialQuery)
      for it in seenItems:
        if it.label == "Switch Profile: * Release":
          return (true, it)
      (false, QuickOpenItem())
    check ide.openQuickOpen(">Switch Profile")
    check seenItems.anyIt(it.label == "Switch Profile: * Release" and "build/release/" in it.detail)
    check seenItems.anyIt(it.label == "Switch Profile: * Fast Probe" and "out/fast/" in it.detail)
    check ide.project.activeProfileId == ReleaseProfileId

    ide.askQuickOpen = proc(initialQuery: string,
                            search: proc(q: string): seq[QuickOpenItem]): tuple[ok: bool, item: QuickOpenItem] =
      seenItems = search(initialQuery)
      (false, QuickOpenItem())
    discard ide.openQuickOpen(">Rerun Last")
    check seenItems.anyIt("Rerun Last" in it.label) or not ide.acts[aRerunLast].enabled

  test "Run, Rerun Last across profile switch & reopen, modified profile rebuild, and removed profile rejection":
    # Switch to fast-probe and Run (F9)
    check ide.selectBuildProfile("fast-probe")
    ideErrors.setLen 0
    check ide.run()
    check ide.waitIdle(120)
    check ide.lastBuildOk and ideErrors.len == 0
    check "tag=FAST_V1" in ide.messages.output.text
    check "arg1=--alpha" in ide.messages.output.text
    check "arg2=beta gamma" in ide.messages.output.text
    check ("cwd=" & (ide.project.dir / "subwork")) in ide.messages.output.text
    check ide.project.lastRunProfile == "fast-probe"
    ide.sync()
    check ide.acts[aRerunLast].enabled

    # Switch active profile to Debug (do NOT run Debug), then invoke Rerun Last -> runs fast-probe!
    check ide.selectBuildProfile(DefaultProfileId)
    check ide.displayedTargetExe() == "build/debug/" & "ideproj".addFileExt(ExeExt)
    check ide.rerunLast()
    check ide.waitIdle(120)
    check ide.lastBuildOk
    check "tag=FAST_V1" in ide.messages.output.text
    check ide.project.activeProfileId == DefaultProfileId  # active profile stayed Debug

    # Reopen project: lastRunProfile persisted in the user settings still works with Rerun Last
    let projPath = ide.project.filePath
    check ide.closeProject()
    check ide.openProject(projPath)
    ide.sync()
    check ide.project.lastRunProfile == "fast-probe"
    check ide.acts[aRerunLast].enabled
    check ide.rerunLast()
    check ide.waitIdle(120)
    check ide.lastBuildOk
    check "tag=FAST_V1" in ide.messages.output.text

    # Modify fast-probe (rename + new tag + new outputDir + new runArgs) while keeping stable ID
    var edited = ide.project.profiles
    let fi = ide.project.findProfile("fast-probe")
    check fi >= 0
    edited[fi].name = "Fast Probe V2"
    edited[fi].outputDir = "out/fast_v2"
    edited[fi].nimcacheDir = "cache/fast_v2"
    edited[fi].compilerArgs = @["-d:tag=FAST_V2"]
    edited[fi].runArgs = @["--updated"]
    check ide.applyBuildProfiles(edited, "fast-probe")
    check ide.displayedTargetExe() == "out/fast_v2/" & "ideproj".addFileExt(ExeExt)

    # Rerun Last detects the modification, reports it explicitly, and builds/runs V2 (never stale V1!)
    check ide.rerunLast()
    check ide.waitIdle(120)
    check ide.lastBuildOk
    check ide.noteCaptions().anyIt("changed since last run" in it and "renamed from 'Fast Probe'" in it)
    check "tag=FAST_V2" in ide.messages.output.text
    check "arg1=--updated" in ide.messages.output.text
    check "tag=FAST_V1" notin ide.messages.output.text

    # Delete fast-probe while it is active -> falls back explicitly to Debug
    check ide.deleteBuildProfileCommand("fast-probe")
    ide.sync()
    check ide.project.activeProfileId == DefaultProfileId
    check ide.displayedTargetExe() == "build/debug/" & "ideproj".addFileExt(ExeExt)
    check "was removed" in ide.status.panels[ord spMessage].text
    check ide.noteCaptions().anyIt("was removed" in it and "Debug" in it)

    # Rerun Last after removal: refuses explicitly without running Debug or any stale binary!
    ideErrors.setLen 0
    ide.messages.output.text = ""
    check not ide.rerunLast()
    check ide.buildPhase == bpIdle
    check ideErrors.len == 1 and "was removed" in ideErrors[0]
    check ide.noteCaptions().anyIt("was removed" in it)
    check "--- running" notin ide.messages.output.text
    check "mode=" notin ide.messages.output.text

    # Nonexistent workingDir fails cleanly with an actionable error
    var badWork = ide.project.profiles
    badWork.add BuildProfile(id: "bad-wd", name: "Bad WorkDir", buildMode: bmDebug,
                             workingDir: "does_not_exist_dir")
    check ide.applyBuildProfiles(badWork, "bad-wd")
    ideErrors.setLen 0
    check ide.run()
    check ide.waitIdle(120)
    check ideErrors.anyIt("working directory does not exist" in it)

    # duplicate and invalid IDs are reported, not silently dropped by normalizing
    ideErrors.setLen 0
    var dup = ide.project.profiles
    dup.add BuildProfile(id: "twin", name: "Twin A", buildMode: bmCustom)
    dup.add BuildProfile(id: "twin", name: "Twin B", buildMode: bmCustom)
    check not ide.applyBuildProfiles(dup)
    check ideErrors.anyIt("Duplicate build profile ID 'twin'" in it)
    ideErrors.setLen 0
    var invalid = ide.project.profiles
    invalid.add BuildProfile(id: "Bad Id!", name: "Bad", buildMode: bmCustom)
    check not ide.applyBuildProfiles(invalid)
    check ideErrors.anyIt("invalid ID" in it)

    check ide.closeProject()

  test "opening a project whose remembered active profile is gone reports a warning and falls back to Debug":
    let d = root / "missingactive"
    createDir d
    writeFile(d / "ma.nim", probeSrc)
    writeFile(d / "ma.nimproj", """{
  "formatVersion": 1,
  "name": "ma",
  "mainFile": "ma.nim",
  "outputDir": "build"
}""")
    ide.settings.rememberProfileState((d / "ma.nimproj", "ghost-profile", "removed-last", "", "", @[]))
    check ide.openProject(d / "ma.nimproj")
    ide.sync()
    check ide.project.activeProfileId == DefaultProfileId
    check "ghost-profile" in ide.status.panels[ord spMessage].text
    check ide.noteCaptions().anyIt("ghost-profile" in it)
    check ide.project.lastRunProfile == "removed-last"
    check ide.closeProject()

  test "mid-build profile removal or edit skips launch explicitly":
    let p = mkProbeProject("midbuild")
    let pDel = p.addBuildProfile("Mid Delete", compilerArgs = @["-d:tag=MID_DEL"])
    let pEdit = p.addBuildProfile("Mid Edit", compilerArgs = @["-d:tag=MID_EDIT"], runArgs = @["before"])
    p.save()
    check ide.openProject(p.filePath)

    # Case 1: profile deleted mid-build -> launch skipped
    check ide.selectBuildProfile(pDel.id)
    ide.messages.output.text = ""
    check ide.run()
    check ide.buildPhase == bpCompilingForRun
    discard ide.project.deleteBuildProfile(pDel.id)
    check ide.waitIdle(120)
    check ide.lastBuildOk
    check ide.noteCaptions().anyIt("removed profile" in it and "launch skipped" in it)
    check "MID_DEL" notin ide.messages.output.text

    # Case 2: profile edited mid-build -> launch skipped to avoid running outdated config
    check ide.selectBuildProfile(pEdit.id)
    ide.messages.output.text = ""
    check ide.run()
    check ide.buildPhase == bpCompilingForRun
    var modProf = ide.project.profileById(pEdit.id).prof
    modProf.runArgs = @["after"]
    check ide.project.updateBuildProfile(modProf)
    check ide.waitIdle(120)
    check ide.lastBuildOk
    check ide.noteCaptions().anyIt("changed during build" in it and "launch skipped" in it)
    check "before" notin ide.messages.output.text

    check ide.closeProject()

  test "deleted profile IDs are never reused, so Rerun Last cannot resolve an unrelated profile":
    let p = mkProbeProject("noreuse")
    check ide.openProject(p.filePath)
    # Add a profile through the real dialog, apply it, and make it the last-run profile
    var d = newBuildProfilesDialog(ide.project, ide.project.profiles, ide.project.activeProfileId)
    d.addProfile("Reuse Me")
    let firstId = d.profiles[2].id
    var res = d.collect()
    check ide.applyBuildProfiles(res.profiles, res.activeProfileId)
    ide.project.lastRunProfile = firstId
    # Delete it, then add a profile with the same name through a fresh dialog
    check ide.deleteBuildProfileCommand(firstId)
    check firstId in ide.project.retiredProfileIds
    d = newBuildProfilesDialog(ide.project, ide.project.profiles, ide.project.activeProfileId)
    d.addProfile("Reuse Me")
    let secondId = d.profiles[2].id
    check secondId != firstId
    # Delete + add inside the same dialog session must not reuse the ID either
    d.deleteSelected()
    d.addProfile("Reuse Me")
    check d.profiles[2].id notin [firstId, secondId]
    res = d.collect()
    check ide.applyBuildProfiles(res.profiles, res.activeProfileId)
    check not ide.project.profileById(firstId).found
    # Rerun Last refuses instead of launching the new, unrelated profile
    ideErrors.setLen 0
    check not ide.rerunLast()
    check ideErrors.len == 1 and "was removed" in ideErrors[0]
    # The retired IDs survive a save and reload
    let reloaded = loadProject(ide.project.filePath)
    check firstId in reloaded.retiredProfileIds
    check nextProfileId(reloaded.profiles, "Reuse Me", reloaded.retiredProfileIds) != firstId
    check ide.closeProject()

  test "personal run state lives in the user settings; the shared .nimproj is untouched":
    let p = mkProbeProject("personal")
    let custom = p.addBuildProfile("Mine", compilerArgs = @["-d:tag=MINE"])
    p.save()
    let before = readFile(p.filePath)
    check ide.openProject(p.filePath)
    check not ide.project.projectModified
    check ide.selectBuildProfile(custom.id)
    check not ide.project.projectModified
    check ide.run()
    check ide.waitIdle(120)
    check ide.lastBuildOk
    check not ide.project.projectModified
    check readFile(p.filePath) == before
    let st = ide.settings.profileStateOf(p.filePath)
    check st.active == custom.id and st.lastRun == custom.id
    check st.lastRunFingerprint.len > 0
    # the fingerprint of the last run survives a close and reopen: an edit made
    # meanwhile (e.g. pulled from version control) is reported by Rerun Last
    check ide.closeProject()
    var edited = loadProject(p.filePath)
    var prof = edited.profileById(custom.id).prof
    prof.runArgs = @["pulled"]
    check edited.updateBuildProfile(prof)
    edited.save()
    check ide.openProject(p.filePath)
    check ide.project.activeProfileId == custom.id
    check ide.rerunLast()
    check ide.waitIdle(120)
    check ide.noteCaptions().anyIt("changed since last run" in it)
    check "arg1=pulled" in ide.messages.output.text
    check ide.closeProject()

  test "a failed write of the personal state is reported and not pretended":
    let p = mkProbeProject("statefail")
    check ide.openProject(p.filePath)
    let goodFile = ide.settingsFile
    writeFile(root / "not-a-dir", "x")
    ide.settingsFile = root / "not-a-dir" / "settings.json"
    ideErrors.setLen 0
    check not ide.selectBuildProfile(ReleaseProfileId)
    check ide.project.activeProfileId == DefaultProfileId
    check ideErrors.anyIt("Cannot save the build profile state" in it)
    # the rejected choice is not left in the cached settings: a later save cannot write it
    ide.settingsFile = goodFile
    check ide.settings.profileStateOf(ide.project.filePath).active != ReleaseProfileId
    ide.saveSettings()
    check loadSettings(goodFile).profileStateOf(ide.project.filePath).active != ReleaseProfileId
    # a Run whose last-run state cannot be written keeps that warning (the compile clears the messages first)
    ide.settingsFile = root / "not-a-dir" / "settings.json"
    ide.messages.clear()
    check ide.run()
    check ide.noteCaptions().anyIt("Cannot remember the last-run profile" in it)
    check ide.waitIdle(240)
    check ide.noteCaptions().anyIt("Cannot remember the last-run profile" in it)
    ide.settingsFile = goodFile
    check ide.selectBuildProfile(ReleaseProfileId)
    check ide.closeProject()

  test "the automatic import retry keeps the profile snapshot of the build that failed":
    let p = mkProbeProject("retrysnap")
    writeFile(p.dir / "retrysnap.nim", probeSrc & "\nif false: discard newProgressBar()\n")
    let prof = p.addBuildProfile("Snap", runArgs = @["before"])
    p.autoImports = true
    p.save()
    check ide.openProject(p.filePath)
    check ide.selectBuildProfile(prof.id)
    ide.messages.output.text = ""
    check ide.run()
    check ide.buildPhase == bpCompilingForRun
    # edited while the first (failing) build is still running
    var edited = ide.project.profileById(prof.id).prof
    edited.runArgs = @["after"]
    check ide.project.updateBuildProfile(edited)
    check ide.waitIdle(240)
    check ide.noteCaptions().anyIt("Added import nimvcl/controls/progressbar" in it)
    check ide.lastBuildOk                             # the retry built
    # ... but it is still the first run: the edit is reported, nothing outdated is launched
    check ide.noteCaptions().anyIt("changed during build" in it and "launch skipped" in it)
    check "arg1=" notin ide.messages.output.text
    check ide.closeProject()

  test "removing the active profile in the dialog says so and names the new active profile":
    let p = mkProbeProject("dlgfallback")
    let keep = p.addBuildProfile("Keeper")
    let gone = p.addBuildProfile("Going")
    p.save()
    check ide.openProject(p.filePath)
    check ide.selectBuildProfile(gone.id)
    let d = newBuildProfilesDialog(ide.project, ide.project.profiles, ide.project.activeProfileId)
    check d.profiles[d.selectedIdx].id == gone.id
    check d.deleteSelected()
    check d.activeProfileId == DefaultProfileId       # the dialog itself fell back
    let res = d.collect()
    ide.messages.clear()
    check ide.applyBuildProfiles(res.profiles, res.activeProfileId)
    check ide.project.activeProfileId == DefaultProfileId
    check ide.noteCaptions().anyIt("'Going' was removed" in it and "switched to Debug" in it)
    check "was removed" in ide.status.panels[ord spMessage].text
    # another profile chosen in the same dialog is the one named
    check ide.selectBuildProfile(keep.id)
    let d2 = newBuildProfilesDialog(ide.project, ide.project.profiles, ide.project.activeProfileId)
    d2.selectedIdx = d2.profiles.high
    d2.loadSelected()
    check d2.deleteSelected()
    d2.selectedIdx = 1                                # Release
    d2.setSelectedActive()
    let res2 = d2.collect()
    ide.messages.clear()
    check ide.applyBuildProfiles(res2.profiles, res2.activeProfileId)
    check ide.noteCaptions().anyIt("'Keeper' was removed" in it and "switched to Release" in it)
    check ide.closeProject()

  test "the target label shows `&` as text and keeps the end of a long path":
    let p = mkProbeProject("targetlabel")
    let amp = p.addBuildProfile("Amp", outputDir = "out/Tom&Jerry/a-long-folder-name/and-another-one/x")
    p.save()
    check ide.openProject(p.filePath)
    check ide.selectBuildProfile(amp.id)
    ide.showWindow(1024, 720)
    check not ide.profileTargetLabel.visible
    check ide.viewSwitch.left + ide.viewSwitch.width <= ide.viewSwitch.parent.width
    ide.showWindow(1360, 860)
    check ide.profileTargetLabel.visible
    ide.showWindow(1200, 720)
    let caption = ide.profileTargetLabel.caption
    check mnemonicOf(caption) == Rune(0)             # no letter is underlined
    let shown = ide.displayedTargetExe()
    check shown.runeLen <= 32 and shown.startsWith("\u2026")
    check shown.endsWith("x/" & "targetlabel".addFileExt(ExeExt))
    check "Tom&Jerry" in ide.profileTargetLabel.hint   # the hint has the whole path
    check ide.selectBuildProfile(DefaultProfileId)
    check ide.displayedTargetExe() == "build/debug/" & "targetlabel".addFileExt(ExeExt)
    check ide.closeProject()
    let q = mkProbeProject("a&b")
    check ide.openProject(q.filePath)
    check "&&" in ide.profileTargetLabel.caption and ide.displayedTargetExe() == "build/debug/a&b".addFileExt(ExeExt)
    check ide.closeProject()

  ide.close()

shutdownBuilder()
Application.shutdown()
removeDir root
