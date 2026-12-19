## Fast model and build validation regressions, without an IDE window.
import std/[assertions, os, sequtils, strutils, tempfiles]
import ide/[project, builder, buildprofiles]

let root = createTempDir("nimrad-profile-validation-", "")

proc example(): Project =
  Project(filePath: root / "app.nimproj", name: "app", mainFile: "app.nim", outputDir: "build")

block isolatedCache:
  let p = example()
  for flag in ["--nimcache:shared", "--nim_Cache=shared", "--nimcache"]:
    p.nimFlags = @[flag]
    for prof in p.profiles:
      doAssert flag in p.buildFlagError(prof)
      doAssert "Nimcache folder" in p.compileProjectSync(prof).lines[0]
    p.nimFlags = @[]
    var opts = defaultBuildOptions()
    opts.extraArgs = @[flag]
    doAssert flag in p.buildFlagError(opts)
    doAssert not p.compileProjectSync(opts = opts).ok
    doAssert not dirExists(root / "build")

block nimOptionSemantics:
  # spellings the compiler reads as the managed cache (checked with `nim dump`)
  for flag in ["--nimcache :shared", "--nimcache: shared", "--nimcache = shared",
               "--NimCache=shared", "--nim_cache:shared", "-- nimcache:x".replace("-- ", "--")]:
    doAssert isNimcacheFlag(flag), flag
  for flag in ["--nimcachefoo:x", "-d:nimcache", "--passL:--nimcache:x", "--path:nimcache"]:
    doAssert not isNimcacheFlag(flag), flag
  # forced and spaced defines of `release` select a release build
  for flag in ["-d:release", "-fd:release", "-Fd:release", "--define: release", "-d : release",
               "--define : release", "-d=release", "-D:release", "--De_Fine:rel_ease",
               "-d:Release", "-d:release=false", "-d:release:off", "-d:danger", "-d:Danger",
               "--define:  danger"]:
    doAssert selectsReleaseBuild(flag), flag
    doAssert modeFlagKind(flag) == mfRelease, flag
  for flag in ["-d:releases", "-d:debug", "-d:foo=release", "-u:release", "--opt:speed", "-f",
               "-d:releasex"]:
    doAssert not selectsReleaseBuild(flag), flag
  doAssert modeFlagKind("-fd:debug") == mfDebug
  # the output options too: clusters and spaced separators
  for flag in ["-fo:x", "--out :x", "-fr", "--run : on"]:
    doAssert isOutputFlag(flag), flag
  doAssert not isOutputFlag("--run: off")

block bypassSpellingsAreRefused:
  let p = example()
  for flag in ["--nimcache :shared", "-fd:release", "--define: release", "-Fd:Release"]:
    p.nimFlags = @[]
    var prof = defaultDebugProfile()
    prof.compilerArgs = @[flag]
    p.buildProfiles = @[prof, defaultReleaseProfile()]
    doAssert p.buildFlagError(prof).len > 0, flag
    doAssert not p.compileProjectSync(prof).ok, flag
    doAssert not dirExists(root / "build")
  # validation of the whole set says so as well
  var prof = defaultDebugProfile()
  prof.compilerArgs = @["--nimcache :shared"]
  doAssert "Nimcache folder" in p.validateProjectProfiles(@[prof, defaultReleaseProfile()])
  prof.compilerArgs = @["-fd:release"]
  doAssert "builds in release mode" in p.validateProjectProfiles(@[prof, defaultReleaseProfile()])

block managedCacheComesLast:
  let p = example()
  let prof = defaultDebugProfile()
  var opts = defaultBuildOptions()
  opts.extraArgs = @["--hints:on"]
  let args = p.compileArgs(prof, opts)
  let ci = args.find("--nimcache:" & p.profileNimcachePath(prof))
  doAssert ci >= 0
  # nothing but the output switches and the program follow it
  doAssert args[ci + 1 .. ^2] == @["--outdir:" & p.profileOutputPath(prof), "--out:" & p.profileExePath(prof)]

block explicitProfileSnapshotIsValidated:
  # a snapshot (an explicit profile, the profile of a build that is being retried)
  # builds where *it* says, whatever the project's entry of that ID says now
  let p = example()
  createDir root / "snapproj"
  var snap = defaultReleaseProfile()
  snap.outputDir = "../snap-escape"
  doAssert "outside the project folder" in p.buildFlagError(snap)
  doAssert not p.compileProjectSync(snap).ok
  doAssert not dirExists(root / "snap-escape")
  snap.outputDir = "build/debug"                       # Debug's own folder
  doAssert "shares" in p.buildFlagError(snap)
  snap.outputDir = ""
  snap.buildMode = bmDebug
  snap.compilerArgs = @["-fd:release"]
  doAssert "builds in release mode" in p.buildFlagError(snap)
  snap.compilerArgs = @["--nimcache :x"]
  doAssert "Nimcache folder" in p.buildFlagError(snap)
  # one of a profile that was deleted meanwhile still builds when it is sound ...
  var gone = BuildProfile(id: "gone", name: "Release", buildMode: bmCustom, outputDir: "out/gone")
  p.retiredProfileIds = @["gone"]
  doAssert p.buildFlagError(gone) == ""                # (a name another profile has now does not block it)
  # ... and is refused with its folders outside the project, or colliding with another profile's
  gone.outputDir = "../gone-out"
  doAssert "outside the project folder" in p.buildFlagError(gone)
  gone.outputDir = "build/release"
  doAssert "shares" in p.buildFlagError(gone)
  # the project's own list is still checked
  let q = example()
  q.buildProfiles = @[defaultDebugProfile(), defaultReleaseProfile(),
                      BuildProfile(id: "bad", name: "Bad", buildMode: bmCustom, outputDir: "../bad-out")]
  doAssert "outside the project folder" in q.buildFlagError(defaultDebugProfile())

block splitOptionArguments:
  # `nim dump --define: release` (and `--nimcache= /x`) is accepted as one option: a
  # long option that ends in its separator takes the next argument. A short one does
  # not (`-d: release` is an error), nor does a long one without a separator.
  doAssert optionGroups(["--define:", "release", "-d:", "x", "--nimcache", "y"]) ==
    @[@["--define:", "release"], @["-d:"], @["x"], @["--nimcache"], @["y"]]
  doAssert joinedOptions(["--define=", "release", "--opt:speed"]) == @["--define=release", "--opt:speed"]
  doAssert danglingOption(["--define:"]) == "--define:"
  doAssert danglingOption(["--define:", "release"]) == ""
  doAssert danglingOption(["-d:"]) == ""
  let p = example()
  for pair in [@["--define:", "release"], @["--Define=", "release"], @["--define:", "danger"],
               @["--define: ", "release"]]:
    var prof = defaultDebugProfile()
    prof.compilerArgs = pair
    p.buildProfiles = @[prof, defaultReleaseProfile()]
    doAssert "builds in release mode" in p.buildFlagError(prof), $pair
    doAssert "builds in release mode" in p.validateProjectProfiles(@[prof, defaultReleaseProfile()]), $pair
    doAssert not p.compileProjectSync(prof).ok
    p.buildProfiles = @[]
    p.nimFlags = pair
    doAssert "build-mode flag" in p.buildFlagError(defaultReleaseProfile()), $pair
    doAssert modeFlagError(pair).len > 0
    p.nimFlags = @[]
  for pair in [@["--nimcache:", "shared"], @["--nimcache=", "shared"], @["--nim_cache:", "shared"]]:
    var prof = defaultDebugProfile()
    prof.compilerArgs = pair
    doAssert "Nimcache folder" in p.validateProjectProfiles(@[prof, defaultReleaseProfile()]), $pair
    doAssert "Nimcache folder" in p.buildFlagError(prof), $pair
    p.nimFlags = pair
    doAssert "Nimcache folder" in p.buildFlagError(defaultReleaseProfile()), $pair
    p.nimFlags = @[]
    var opts = defaultBuildOptions()
    opts.extraArgs = pair
    doAssert "Nimcache folder" in p.buildFlagError(opts), $pair
  for pair in [@["--out:", "x"], @["--outdir=", "x"], @["--run:", "on"]]:
    var prof = defaultDebugProfile()
    prof.compilerArgs = pair
    doAssert "linked executable" in p.buildFlagError(prof), $pair
    var opts = defaultBuildOptions()
    opts.extraArgs = pair
    doAssert "Remove" in p.buildFlagError(opts), $pair
  # an option waiting for its value would take the next argument (the project file)
  var dangling = defaultDebugProfile()
  dangling.compilerArgs = @["--hints:off", "--define:"]
  doAssert "has no value" in p.buildFlagError(dangling)
  p.nimFlags = @["--define:"]
  doAssert "has no value" in p.buildFlagError(defaultReleaseProfile())
  p.nimFlags = @[]
  # split options that are harmless stay as they are
  var ok = defaultDebugProfile()
  ok.compilerArgs = @["--define:", "foo", "--hints:off"]
  doAssert p.buildFlagError(ok) == ""
  # moving a split release define out of the project flags keeps it as one option
  let q = example()
  q.nimFlags = @["--define:", "danger", "--define:", "keep"]
  discard q.migrateModeFlags()
  doAssert q.nimFlags == @["--define:", "keep"]
  doAssert "--define:danger" in q.buildProfiles[1].compilerArgs

block approvalCapNeverBlocksUsedFolders:
  let p = Project(filePath: root / "proj" / "app.nimproj", name: "app", mainFile: "app.nim", outputDir: "../out")
  var list = p.profiles
  for i in 1 .. 7: list.add BuildProfile(id: "p" & $i, name: "P" & $i, buildMode: bmCustom)
  let used = p.outsideDestinations(list).mapIt(it.path)
  doAssert used.len == 18
  p.approvedDestinations = @["/stale/a", "/stale/b"] & used
  p.pruneApprovedDestinations(list, 16)
  doAssert p.approvedDestinations == used          # stale dropped, nothing used lost
  doAssert p.validateProjectProfiles(list) == ""
  doAssert p.outsideDestinations(list).len == 0
  let small = list[0 .. 1]
  let need = p.outsideDestinations(small, includeApproved = true).mapIt(it.path)
  p.approvedDestinations = @["/s/1", "/s/2", "/s/3"] & need
  p.pruneApprovedDestinations(small, need.len + 1)
  doAssert p.approvedDestinations == @["/s/3"] & need     # the newest stale one stays

block failedBackupCleanupKeepsTheBuild:
  let d = root / "cleanup"
  createDir d
  writeFile(d / "app.nim", "echo 1\n")
  let p = Project(filePath: d / "app.nimproj", name: "app", mainFile: "app.nim", outputDir: "build")
  doAssert p.compileProjectSync().ok          # an executable now exists to be set aside
  failBackupCleanup = true
  let r = p.compileProjectSync()
  failBackupCleanup = false
  doAssert r.ok and r.exitCode == 0, $r.lines
  doAssert r.lines.anyIt("could not be removed" in it)
  doAssert fileExists(r.exe)

block bareArgumentIsNotAnOption:
  let p = example()
  var prof = BuildProfile(id: "x", name: "X", buildMode: bmCustom)
  for bad in [@["foo.nim"], @["--hints:off", "other.nim"], @["-d:x", "--define:", "release", "extra"]]:
    prof.compilerArgs = bad
    let err = p.validateProjectProfiles(@[prof, defaultReleaseProfile()])
    doAssert "not an option" in err, $bad
  for ok in [@["--define:", "release"], @["--hints:off", "-d:x"], @["--out :", "x"]]:
    prof.compilerArgs = ok
    doAssert "not an option" notin p.validateProjectProfiles(@[prof, defaultReleaseProfile()]), $ok

block destinationMayNotHoldTheSources:
  let d = root / "dest"
  createDir d / "src"
  let p = Project(filePath: d / "app.nimproj", name: "app", mainFile: "src/app.nim", outputDir: "build")
  discard p.addUnit("u1", d / "lib" / "u1.nim")
  for (what, dir) in [("output", "."), ("output", "src"), ("nimcache", "src"), ("nimcache", "lib"),
                      ("output", "lib/"), ("nimcache", "src/../")]:
    var prof = BuildProfile(id: "x", name: "X", buildMode: bmCustom)
    if what == "output": prof.outputDir = dir else: prof.nimcacheDir = dir
    let err = p.validateProjectProfiles(@[defaultDebugProfile(), defaultReleaseProfile(), prof])
    doAssert "holds the project's sources" in err, what & " " & dir & ": " & err
  var ok = BuildProfile(id: "x", name: "X", buildMode: bmCustom, outputDir: "out/x", nimcacheDir: "cache/x")
  doAssert p.validateProjectProfiles(@[defaultDebugProfile(), defaultReleaseProfile(), ok]) == ""

removeDir(root)
