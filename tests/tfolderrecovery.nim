## Unit tests for folder-backed recovery and local history storage identities.

import std/[json, os, strutils, times, unittest]
import nimvcl
import ide/[fileio, ideeditors, ideform, localhistory, mainform, project, projectcommands,
            recovery, recoverycmds, restorecmds, session, uniteditor]

let tmpRoot = getTempDir() / ("nimrad-tfolderrecovery-" & $getCurrentProcessId())
removeDir(tmpRoot)
createDir(tmpRoot)

suite "folder recovery and history identities":
  test "manifest storageUnitId stays backward-compatible":
    check storageUnitId("unit1", false) == safeName("unit1")
    check storageUnitId("my_app", false) == safeName("my_app")
    check storageUnitId("Unit.1", false) == safeName("Unit.1")
    check storageUnitId(".hidden", false) == "_.hidden"
    check storageUnitId("src/a.nim", false) == "src_a.nim"

  test "folder storageUnitId avoids collisions and normalizes separators":
    let idNested = storageUnitId("src/a.nim", true)
    let idFlat = storageUnitId("src_a.nim", true)
    let idBackslash = storageUnitId(r"src\a.nim", true)
    let idManifestFlat = storageUnitId("src_a.nim", false)
    check idNested != idFlat
    check idNested != idManifestFlat
    check idNested == idBackslash
    check idNested.len <= MaxStorageIdLen
    check '/' notin idNested and '\\' notin idNested

  test "long relative paths produce bounded safe storage IDs":
    let longRel = ("deep_segment/").repeat(25) & "leaf.nim"
    check longRel.len > MaxUnitLen
    let idA = storageUnitId(longRel, true)
    let idB = storageUnitId(("deep_segment/").repeat(25) & "other.nim", true)
    check idA.len <= MaxStorageIdLen
    check idB.len <= MaxStorageIdLen
    check idA != idB
    check '/' notin idA and '\\' notin idA

  test "folder and .nimproj inside it have distinct recovery and history keys":
    let dirProj = tmpRoot / "workspace"
    let manifestProj = dirProj / "app.nimproj"
    createDir(dirProj)
    writeFile(manifestProj, "{}")
    check projectKey(dirProj) != projectKey(manifestProj)
    check recoveryDir(tmpRoot, dirProj) != recoveryDir(tmpRoot, manifestProj)
    check historyRoot(tmpRoot, dirProj) != historyRoot(tmpRoot, manifestProj)

  test "recovery manifests isolate src/a.nim vs src_a.nim and preserve relPath":
    let dirProj = tmpRoot / "recProj"
    createDir(dirProj / "src")
    let fileNested = dirProj / "src" / "a.nim"
    let fileFlat = dirProj / "src_a.nim"
    writeFile(fileNested, "echo 1\n")
    writeFile(fileFlat, "echo 2\n")

    let rdir = recoveryDir(tmpRoot / "cfg", dirProj)
    let session = newSessionId()
    startSession(rdir, session)

    var mNested = RecoveryManifest(
      session: session, unit: "src/a.nim", relPath: "src/a.nim", isFolder: true,
      gen: 1, nimFile: fileNested, formFile: "", time: epochTime(),
      code: Payload(present: true), nimDisk: diskState(fileNested))
    var mFlat = RecoveryManifest(
      session: session, unit: "src_a.nim", relPath: "src_a.nim", isFolder: true,
      gen: 1, nimFile: fileFlat, formFile: "", time: epochTime() + 1.0,
      code: Payload(present: true), nimDisk: diskState(fileFlat))

    writeRecovery(rdir, mNested, "echo 11\n", "")
    writeRecovery(rdir, mFlat, "echo 22\n", "")

    check manifestPath(rdir, session, "src/a.nim", true) != manifestPath(rdir, session, "src_a.nim", true)
    check mNested.code.file != mFlat.code.file

    let listed = listRecovery(rdir, all = true)
    check listed.len == 2
    var foundNested, foundFlat = false
    for m in listed:
      var text: string
      check readPayload(rdir, m.code, text) == ""
      if m.relPath == "src/a.nim":
        foundNested = true
        check m.isFolder and m.unit == "src/a.nim" and text == "echo 11\n"
      elif m.relPath == "src_a.nim":
        foundFlat = true
        check m.isFolder and m.unit == "src_a.nim" and text == "echo 22\n"
    check foundNested and foundFlat

    # Adopted marks are independent too
    let adopter = newSessionId()
    markAdopted(rdir, session, "src/a.nim", adopter, true)
    check adoptedBy(rdir, session, "src/a.nim", true) == adopter
    check adoptedBy(rdir, session, "src_a.nim", true) == ""
    releaseAdopter(adopter)

    # Removing one leaves the other intact
    check removeSessionCopy(rdir, session, "src/a.nim", true)
    let remaining = listRecovery(rdir, all = true)
    check remaining.len == 1 and remaining[0].relPath == "src_a.nim"
    endSession(rdir, session)

  test "recovery supports long folder relative paths while keeping manifest limit":
    let rdir = recoveryDir(tmpRoot / "cfg", tmpRoot / "longProj")
    let session = newSessionId()
    startSession(rdir, session)
    let longRel = ("nested_dir_name/").repeat(18) & "module.nim"
    check longRel.len > MaxUnitLen
    let absPath = tmpRoot / "longProj" / longRel
    var mFolder = RecoveryManifest(
      session: session, unit: longRel, relPath: longRel, isFolder: true,
      gen: 1, nimFile: absPath, time: epochTime(),
      code: Payload(present: true))
    writeRecovery(rdir, mFolder, "let x = 1\n", "")
    let listed = listRecovery(rdir, all = true)
    check listed.len == 1
    check listed[0].relPath == longRel
    check listed[0].code.file.len < 200
    var text: string
    check readPayload(rdir, listed[0].code, text) == ""
    check text == "let x = 1\n"
    check sweepDeadSessions(rdir) >= 0

    var mManifest = RecoveryManifest(
      session: session, unit: "u".repeat(MaxUnitLen + 1), isFolder: false,
      gen: 2, nimFile: tmpRoot / "longProj" / "u.nim", time: epochTime(),
      code: Payload(present: true))
    expect IOError:
      writeRecovery(rdir, mManifest, "let y = 2\n", "")
    endSession(rdir, session)

  test "manifest JSON omits folder fields for legacy compatibility":
    let m = RecoveryManifest(
      session: newSessionId(), unit: "unit1", gen: 1,
      nimFile: tmpRoot / "unit1.nim", time: 1_700_000_000.0,
      code: Payload(present: true, file: "x.nim", size: 0, sha1: ""))
    let j = m.toJson
    check not j.hasKey("isFolder")
    check not j.hasKey("relPath")

  test "local history isolates src/a.nim vs src_a.nim and supports long paths":
    let hroot = historyRoot(tmpRoot / "cfg", tmpRoot / "histProj")
    let t0 = fromUnix(1_750_000_000)
    let longRel = ("deep_history_folder/").repeat(14) & "entry.nim"
    check longRel.len > MaxUnitLen
    let p1 = addVersion(hroot, "src/a.nim", ".nim", "nested\n", t0, isFolder = true)
    let p2 = addVersion(hroot, "src_a.nim", ".nim", "flat\n", t0, isFolder = true)
    let p3 = addVersion(hroot, longRel, ".nim", "long\n", t0, isFolder = true)
    check p1.len > 0 and p2.len > 0 and p3.len > 0
    check unitDir(hroot, "src/a.nim", true) != unitDir(hroot, "src_a.nim", true)
    check listVersions(hroot, "src/a.nim", ".nim", true).len == 1
    check listVersions(hroot, "src_a.nim", ".nim", true).len == 1
    check listVersions(hroot, longRel, ".nim", true).len == 1
    check readFile(listVersions(hroot, "src/a.nim", ".nim", true)[0].path) == "nested\n"
    check readFile(listVersions(hroot, "src_a.nim", ".nim", true)[0].path) == "flat\n"
    check readFile(listVersions(hroot, longRel, ".nim", true)[0].path) == "long\n"
    check renameUnitHistory(hroot, "src/a.nim", "src/b.nim", t0, isFolder = true)
    check listVersions(hroot, "src/a.nim", ".nim", true).len == 0
    check listVersions(hroot, "src/b.nim", ".nim", true).len == 1
    check listVersions(hroot, "src_a.nim", ".nim", true).len == 1
    check retireUnitHistory(hroot, "src_a.nim", t0, isFolder = true)
    check listVersions(hroot, "src_a.nim", ".nim", true).len == 0
    check listVersions(hroot, "src/b.nim", ".nim", true).len == 1

  test "storage names leave room for the 260 characters of a Windows path":
    # the longest path of the store: settings folder of a 20 character user,
    # project key, retired folder, version and temporary name
    let id = storageUnitId(("nested/").repeat(60) & "a.nim", true)
    let base = r"C:\Users\" & "u".repeat(20) & r"\AppData\Roaming\nimrad\history\"
    let suffix = ".20250615T150640000Z"
    check (base & "k".repeat(40) & r"\" & id & ".retired-" & suffix & r"\" &
           suffix & ".nim.4294967295-99999.tmp").len < 260

  test "copies and history under the longer names of NimRAD 0.13 are still found":
    # 60 to 120 characters: long enough for another name, short enough for Windows
    let rel = ("old_dir/").repeat(8) & "module.nim"
    let short = storageUnitId(rel, true)
    let long = legacyStorageUnitId(rel, true)
    check short != long
    check legacyStorageUnitId("src/a.nim", true) == storageUnitId("src/a.nim", true)

    let rdir = recoveryDir(tmpRoot / "c", tmpRoot / "old")
    let session = newSessionId()
    startSession(rdir, session)
    var m = RecoveryManifest(
      session: session, unit: rel, relPath: rel, isFolder: true, gen: 1,
      nimFile: tmpRoot / "old" / rel, time: epochTime(), code: Payload(present: true))
    writeRecovery(rdir, m, "let old = 1\n", "")
    # as 0.13 wrote it: the long name on both files and in the manifest
    let mp = manifestPath(rdir, session, rel, true)
    let text = readFile(mp).replace(short, long)
    moveFile(rdir / m.code.file, rdir / m.code.file.replace(short, long))
    removeFile mp
    let oldManifest = rdir / session & "." & long & ".json"
    writeFile(oldManifest, text)
    endSession(rdir, session)
    discard sweepDeadSessions(rdir)               # must not put it aside
    var listed = listRecovery(rdir)
    require listed.len == 1
    var code: string
    check readPayload(rdir, listed[0].code, code) == "" and code == "let old = 1\n"
    let adopter = newSessionId()
    markAdopted(rdir, session, rel, adopter, true)
    check fileExists(rdir / session & "." & long & ".adopted")   # where 0.13 looks
    check listRecovery(rdir).len == 0
    releaseAdopter(adopter)
    check removeRecovery(rdir, listed[0])
    check not dirExists(rdir)                     # payload and mark went too

    let hroot = historyRoot(tmpRoot / "c", tmpRoot / "old")
    let t0 = fromUnix(1_750_000_000)
    discard addVersion(hroot, rel, ".nim", "one\n", t0, isFolder = true)
    moveDir(hroot / short, hroot / long)
    check listVersions(hroot, rel, ".nim", true).len == 1
    check addVersion(hroot, rel, ".nim", "one\n", t0, isFolder = true) == ""
    check addVersion(hroot, rel, ".nim", "two\n", t0, isFolder = true).parentDir == hroot / long
    check listVersions(hroot, rel, ".nim", true).len == 2
    # renamed onto a unit that has an old history of its own: never mixed
    let other = ("old_dir/").repeat(8) & "other.nim"
    discard addVersion(hroot, other, ".nim", "other\n", t0, isFolder = true)
    moveDir(hroot / storageUnitId(other, true), hroot / legacyStorageUnitId(other, true))
    check renameUnitHistory(hroot, rel, other, t0, isFolder = true)
    check dirExists(hroot / storageUnitId(other, true))
    check not dirExists(hroot / legacyStorageUnitId(other, true))
    check listVersions(hroot, other, ".nim", true).len == 2
    check listVersions(hroot, rel, ".nim", true).len == 0

suite "end-to-end folder recovery restoration":
  test "restores nested duplicate basenames independently and blocks missing/escaped paths":
    if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
    putEnv("SDL_RENDER_DRIVER", "software")
    Application.init()
    let cfgDir = tmpRoot / "ide_cfg"
    createDir(cfgDir)
    let lockDir = tmpRoot / "ide_locks"
    createDir(lockDir)
    let ide = newIdeForm(settingsFile = cfgDir / "settings.json")
    ide.projectLockDir = lockDir
    ide.lsp.autoStart = false
    ide.showWindow(1200, 800)
    ide.showError = proc(text: string) = discard
    ide.askOverwrite = proc(text: string): bool = false
    ide.askSave = proc(unitName: string): SaveChoice = scDiscard
    ide.askLocked = proc(projectName: string, pid: int): bool = false
    ide.askConvertForms = proc(forms: seq[string], target: string, atOpen: bool): bool = false
    ide.askTrash = proc(unitName: string, files: seq[string]): bool = false
    ide.askMissing = proc(unitName: string, files: seq[string]): MissingChoice = mcCancel

    let wsDir = canonicalPath(tmpRoot / "restore_ws")
    createDir(wsDir / "src")
    createDir(wsDir / "tests")
    let srcUtils = wsDir / "src" / "utils.nim"
    let testUtils = wsDir / "tests" / "utils.nim"
    let readme = wsDir / "README.md"
    writeFile(srcUtils, "let x = 1\n")
    writeFile(testUtils, "let t = 1\n")
    writeFile(readme, "# orig\n")

    let rdir = recoveryDir(cfgDir, wsDir)
    let deadSession = newSessionId()
    startSession(rdir, deadSession)

    var mSrc = RecoveryManifest(
      session: deadSession, unit: "src/utils.nim", relPath: "src/utils.nim", isFolder: true,
      gen: 1, nimFile: srcUtils, time: epochTime(),
      code: Payload(present: true), nimDisk: diskState(srcUtils))
    var mTest = RecoveryManifest(
      session: deadSession, unit: "tests/utils.nim", relPath: "tests/utils.nim", isFolder: true,
      gen: 1, nimFile: testUtils, time: epochTime() + 1.0,
      code: Payload(present: true), nimDisk: diskState(testUtils))
    var mReadme = RecoveryManifest(
      session: deadSession, unit: "README.md", relPath: "README.md", isFolder: true,
      gen: 1, nimFile: readme, time: epochTime() + 2.0,
      code: Payload(present: true), nimDisk: diskState(readme))
    let missingFile = wsDir / "src" / "deleted.nim"
    var mMissing = RecoveryManifest(
      session: deadSession, unit: "src/deleted.nim", relPath: "src/deleted.nim", isFolder: true,
      gen: 1, nimFile: missingFile, time: epochTime() + 3.0,
      code: Payload(present: true))
    let outsideFile = tmpRoot / "outside.nim"
    writeFile(outsideFile, "let o = 1\n")
    var mOutside = RecoveryManifest(
      session: deadSession, unit: "src/escaped.nim", relPath: "src/escaped.nim", isFolder: true,
      gen: 1, nimFile: outsideFile, time: epochTime() + 4.0,
      code: Payload(present: true))

    # the copy is of the form old.nif, but the unit loads now.nif since
    let formNim = wsDir / "src" / "dialog.nim"
    let seed = tmpRoot / "seed"
    discard newApplicationProject(seed, "Seed")
    let nif = readFile(seed / "unit1.nif")
    writeFile(formNim, readFile(seed / "unit1.nim").replace("unit1.nif", "now.nif"))
    for name in ["old.nif", "now.nif"]: writeFile(wsDir / "src" / name, nif)
    var mForm = RecoveryManifest(
      session: deadSession, unit: "src/dialog.nim", relPath: "src/dialog.nim", isFolder: true,
      gen: 1, nimFile: formNim, formFile: wsDir / "src" / "old.nif", time: epochTime() + 5.0,
      form: Payload(present: true))
    writeRecovery(rdir, mForm, "", nif)
    # now.nif was edited as plain text; its unit came into the folder since
    var mText = RecoveryManifest(
      session: deadSession, unit: "src/now.nif", relPath: "src/now.nif", isFolder: true,
      gen: 1, nimFile: wsDir / "src" / "now.nif", time: epochTime() + 6.0,
      code: Payload(present: true))
    writeRecovery(rdir, mText, "form text", "")
    writeRecovery(rdir, mSrc, "let x = 99\n", "")
    writeRecovery(rdir, mTest, "let t = 88\n", "")
    writeRecovery(rdir, mReadme, "# recovered\n", "")
    writeRecovery(rdir, mMissing, "let gone = 1\n", "")
    writeRecovery(rdir, mOutside, "let bad = 1\n", "")
    forgetSession(deadSession)

    var offeredRows: seq[RecoverRow] = @[]
    var rSrc, rTest, rReadme, rMissing, rOutside, rForm, rText: ActResult
    ide.askRecover = proc(rows: seq[RecoverRow],
                          act: proc(i: int, a: RecoverAction): ActResult) =
      offeredRows = rows
      for i, row in rows:
        case row.unit
        of "src/utils.nim": rSrc = act(i, raRestore)
        of "tests/utils.nim": rTest = act(i, raRestore)
        of "README.md": rReadme = act(i, raRestore)
        of "src/deleted.nim": rMissing = act(i, raRestore)
        of "src/escaped.nim": rOutside = act(i, raRestore)
        of "src/dialog.nim": rForm = act(i, raRestore)
        of "src/now.nif": rText = act(i, raRestore)
        else: discard

    check ide.openFolder(wsDir)
    check offeredRows.len == 7
    check rSrc.ok
    check rTest.ok
    check rReadme.ok
    check not rMissing.ok
    check "Save as Copy" in rMissing.msg
    check not rOutside.ok
    check "Save as Copy" in rOutside.msg
    check not rForm.ok
    check "another form" in rForm.msg
    check not rText.ok
    check "Save as Copy" in rText.msg
    check "form text" notin ide.editorOf("src/dialog.nim").code.text

    check ide.editorOf("src/utils.nim").code.text == "let x = 99\n"
    check ide.editorOf("tests/utils.nim").code.text == "let t = 88\n"
    check ide.editorOf("README.md").code.text == "# recovered\n"
    check ide.editorOf("src/utils.nim").modified
    check ide.editorOf("tests/utils.nim").modified
    check ide.editorOf("README.md").modified
    check ide.closeProject()

removeDir(tmpRoot)
