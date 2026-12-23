## Unit tests for folder-backed recovery and local history storage identities.

import std/[json, os, strutils, times, unittest]
import ide/[recovery, localhistory, project]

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

removeDir(tmpRoot)
