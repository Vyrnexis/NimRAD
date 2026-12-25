import std/[unittest, os, strutils, monotimes, times, atomics]
import nimvcl
import ide/[healthcheck, idedialogs, ideform, icons, proctree, toolchain]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

Application.init()

proc findRow(r: HealthReport, name: string): HealthCheckRow =
  for row in r.rows:
    if row.name == name: return row
  raise newException(KeyError, "row not found: " & name)

suite "healthcheck helpers":
  test "formatSdlVersion decodes SDL3 packed version numbers":
    check formatSdlVersion(3_002_008) == "3.2.8"
    check formatSdlVersion(3_004_018) == "3.4.18"
    check formatSdlVersion(3_000_000) == "3.0.0"
    check formatSdlVersion(0) == ""
    check formatSdlVersion(-1) == ""

  test "parseNimbleVersion extracts version string":
    let sample = """
# Package
version       = "0.8.4"
author        = "Vyrnexis"
"""
    check parseNimbleVersion(sample) == "0.8.4"
    check parseNimbleVersion("author = \"foo\"\n") == ""
    check parseNimbleVersion("version = \"1.2.3\"  # was \"1.2.2\"\n") == "1.2.3"

  test "readNimbleVersion reads nimvcl.nimble from parent of src":
    let root = getTempDir() / ("nimrad-hc-ver-" & $getCurrentProcessId())
    removeDir root
    createDir root / "src"
    writeFile(root / "src" / "nimvcl.nim", "")
    writeFile(root / "nimvcl.nimble", "version = \"0.9.1\"\n")
    defer: removeDir root
    check readNimbleVersion(root / "src") == "0.9.1"

  test "classifyNimvclSource distinguishes project override, env, nimble, and sibling":
    let root = getTempDir() / ("nimrad-hc-src-" & $getCurrentProcessId())
    removeDir root
    let srcDir = root / "nimvcl" / "src"
    createDir srcDir
    writeFile(srcDir / "nimvcl.nim", "")
    defer: removeDir root
    check classifyNimvclSource(srcDir, "", isProjectOverride = true) == "project override"
    check classifyNimvclSource(srcDir, srcDir) == "NIMVCL_SRC override"
    check classifyNimvclSource(srcDir, "") == "sibling checkout"
    check classifyNimvclSource("/home/alice/.nimble/pkgs2/nimvcl-0.8.4/src", "") == "nimble package"
    check classifyNimvclSource(r"C:\Users\Alice\.nimble\pkgs2\nimvcl-0.8.4\src", "") == "nimble package"

proc toolRow(path: string, versionOutput = ""): HealthCheckRow =
  HealthCheckRow(name: "Nim compiler", component: hcNim, status: hsOk, note: hnReady,
                 value: versionOutput, detail: "Found at " & path,
                 version: versionOutput, path: path)

proc exported(row: HealthCheckRow, home = "/home/alice",
              proj = "/home/alice/dev/secretproj"): string =
  exportHealthReport(HealthReport(rows: @[row], projectDir: proj), home, proj)

suite "healthcheck export":
  test "paths are exported as a category and a file name only":
    let home = "/home/alice"
    let proj = "/home/alice/dev/secretproj"
    check exportPath(proj, home, proj) == "<project>"
    check exportPath("/.." & proj, home, proj) == "<project>"     # nothing is above the root
    check exportPath(proj & "/vendor/nimvcl/src/nimvcl.nim", home, proj) ==
      "<project>/vendor/nimvcl/src/nimvcl.nim"
    check exportPath("/home/alice/.nimble/bin/nimpretty", home, proj) == "<home>/…/nimpretty"
    check exportPath("/mnt/Acme Secret/BigClient/nim", home, proj) == "<path>/nim"
    check exportPath(proj & "/../Acme/nim", home, proj) == "<home>/…/nim"
    check exportPath("tools/Acme/nim", home, proj) == "nim"
    check exportPath(r"D:\builds\Acme\Client\nim.exe", home, proj) == "<path>/nim.exe"
    check exportPath(r"c:\users\alice\bin\nim.exe", r"C:\Users\Alice", "") == "<home>/…/nim.exe"
    # a project file kept in the home folder must not expose it
    check exportPath(home & "/clients/Acme/nim", home, home) == "<home>/…/nim"
    check exportPath("/mnt/nim", home, "/") == "<path>/nim"

  test "only a version number is taken from version output":
    check versionToken("Nim Compiler Version 2.4.4 [Linux: amd64]") == "2.4.4"
    check versionToken("v0.6.0") == "0.6.0"
    check versionToken("1.2") == "1.2"
    check versionToken("nimlangserver 1.12.0-rc.1 (built by x)") == "1.12.0-rc.1"
    check versionToken("built by x") == ""
    check versionToken("1.0-alice") == "1.0"
    check versionToken("2.4.4-acme.corp") == "2.4.4"
    check versionToken("0.9.0-beta2") == "0.9.0-beta2"
    check versionToken("2.5.1-0a1b2c3d") == "2.5.1-0a1b2c3d"
    check versionToken("/mnt/Acme-1.0-secret/bin") == ""
    check versionToken("-I/mnt/Acme/2.0/secret 3.1") == "3.1"

  test "free text never reaches the exported report":
    for leak in ["built by x", "built by al", "file:///mnt/Acme/secret",
                 "-I/mnt/Acme/secret", "Found at /mnt/Acme Secret/BigClient/nim"]:
      for home in ["/home/x", "/home/al", "/home/alice"]:
        var row = toolRow("/mnt/Acme Secret/BigClient/nim",
                          "Nim Compiler Version 2.4.4 " & leak & "\nsecond secret line")
        row.name = leak
        row.value = leak
        row.detail = leak
        let md = exported(row, home, home & "/app")
        check "- **Nim compiler**: OK — version 2.4.4 (`<path>/nim`)" in md
        for bad in ["built", "by x", "by al", "Acme", "Secret", "secret", "BigClient",
                    "file:", "-I", "Found at"]:
          check bad notin md

  test "gathered failures export fixed sentences without configured folders":
    let report = gatherHealth(HealthInput(
      appVersion: "0.11.1 (built by x)",
      nimPath: "/mnt/Acme Secret/BigClient/nim",
      formatter: "nimpretty",
      formatterExeOverride: "/mnt/Acme Secret/BigClient/nimpretty",
      lspPath: "/mnt/Acme Secret/BigClient/nimlangserver",
      nimvclSrcOverride: "/mnt/Acme Secret/BigClient",
      projectDir: "/mnt/Acme Secret/app",
      timeoutMs: 1_000))
    let md = exportHealthReport(report, "/home/x")
    check "Project: `<project>`" in md
    check "**NimRAD**: OK — version 0.11.1\n" in md
    check "**Nim compiler**: Missing — not found (`<path>`)" in md
    check "**nimvcl**: Missing — not found (`<path>`)" in md
    check "**Formatter**: Missing — nimpretty, not found (`<path>`)" in md
    for bad in ["Acme", "BigClient", "built"]:
      check bad notin md

  test "a missing configured folder exports no part of its path":
    let report = gatherHealth(HealthInput(
      appVersion: "0.11.1",
      nimPath: "/mnt/Acme/secret",
      formatter: "nimpretty",
      formatterExeOverride: "/mnt/Acme/secret",
      lspPath: "/mnt/Acme/secret",
      nimvclSrcOverride: "/mnt/Acme/secret",
      timeoutMs: 1_000))
    let md = exportHealthReport(report, "/home/x")
    check "secret" notin md
    check "Acme" notin md

suite "healthcheck gathering":
  test "gathers real toolchain and SDL3 versions":
    let report = gatherHealth(HealthInput(
      appVersion: "0.11.1",
      nimPath: "nim",
      formatter: "nimpretty",
      lspEnabled: false,
      timeoutMs: 5_000))
    check report.rows.len == 8
    let ideRow = findRow(report, "NimRAD")
    check ideRow.status == hsOk
    check ideRow.value == "0.11.1"

    let nimRow = findRow(report, "Nim compiler")
    check nimRow.status == hsOk
    check "Nim" in nimRow.value
    check nimRow.detail.len > 0

    let vclRow = findRow(report, "nimvcl")
    check vclRow.status == hsOk
    check vclRow.detail.len > 0
    check vclRow.settingsHint == hstNone

    for lib in ["SDL3", "SDL3_ttf", "SDL3_image"]:
      let r = findRow(report, lib)
      check r.status == hsOk
      check '.' in r.value

    let lspRow = findRow(report, "Language server")
    check lspRow.status == hsWarning
    check "Disabled" in lspRow.value
    check lspRow.settingsHint == hstLsp

  when defined(posix):
    test "a bare custom compiler in the current directory is not used, like a build":
      let root = getTempDir() / ("nimrad-hc-cwd-" & $getCurrentProcessId())
      removeDir root
      createDir root
      let oldDir = getCurrentDir()
      defer:
        setCurrentDir oldDir
        removeDir root
      writeFile(root / "nimrad-cwd-nim", "#!/bin/sh\necho 'Nim Compiler Version 9.9.9'\n")
      setFilePermissions(root / "nimrad-cwd-nim", {fpUserRead, fpUserWrite, fpUserExec})
      setCurrentDir root
      # Bare names resolve through PATH only, never the working directory.
      check resolveConfiguredNim("nimrad-cwd-nim") == ""
      check resolveConfiguredNim("./nimrad-cwd-nim") == getCurrentDir() / "nimrad-cwd-nim"
      check runChildCapture("./nimrad-cwd-nim", [], "").ok

  test "honours project nimvclPath override and flags invalid override as missing":
    let root = getTempDir() / ("nimrad-hc-proj-" & $getCurrentProcessId())
    removeDir root
    let customSrc = root / "custom-nimvcl" / "src"
    createDir customSrc
    writeFile(customSrc / "nimvcl.nim", "")
    writeFile(root / "custom-nimvcl" / "nimvcl.nimble", "version = \"0.8.9\"\n")
    defer: removeDir root

    let okReport = gatherHealth(HealthInput(
      appVersion: "0.11.1",
      nimPath: "/nonexistent/fake-nim",
      formatter: "none",
      lspEnabled: false,
      projectDir: root,
      projectNimvclPath: "custom-nimvcl/src",
      projectNimvclResolved: customSrc,
      timeoutMs: 1_000))
    let vclOk = findRow(okReport, "nimvcl")
    check vclOk.status == hsOk
    check vclOk.value == "0.8.9 (project override)"
    check vclOk.detail == customSrc
    check vclOk.settingsHint == hstNone

    let badReport = gatherHealth(HealthInput(
      appVersion: "0.11.1",
      nimPath: "/nonexistent/fake-nim",
      formatter: "none",
      lspEnabled: false,
      projectDir: root,
      projectNimvclPath: "missing-nimvcl/src",
      projectNimvclResolved: root / "missing-nimvcl" / "src",
      timeoutMs: 1_000))
    let vclBad = findRow(badReport, "nimvcl")
    check vclBad.status == hsMissing
    check "Invalid project override" in vclBad.value
    check vclBad.settingsHint == hstNone

  test "handles missing/fake tool paths and disabled formatter":
    let report = gatherHealth(HealthInput(
      appVersion: "0.11.1",
      nimPath: "/nonexistent/nimrad-fake-nim-compiler",
      formatter: "nimpretty",
      formatterExeOverride: "/nonexistent/nimrad-fake-nimpretty",
      lspEnabled: true,
      lspPath: "/nonexistent/nimrad-fake-nimlangserver",
      nimvclSrcOverride: "/nonexistent/nimrad-fake-nimvcl",
      timeoutMs: 1_000))
    check findRow(report, "Nim compiler").status == hsMissing
    check findRow(report, "nimvcl").status == hsMissing
    check findRow(report, "Formatter").status == hsMissing
    check findRow(report, "Language server").status == hsMissing

    let disabledFmt = gatherHealth(HealthInput(
      appVersion: "0.11.1",
      nimPath: "/nonexistent/nimrad-fake-nim",
      formatter: "none",
      lspEnabled: false,
      timeoutMs: 1_000))
    let fRow = findRow(disabledFmt, "Formatter")
    check fRow.status == hsWarning
    check fRow.value == "Disabled"

  when defined(posix):
    test "broken tools (/bin/false) report Warning instead of OK":
      let falseBin = if fileExists("/bin/false"): "/bin/false" else: findExe("false")
      if falseBin.len > 0:
        let report = gatherHealth(HealthInput(
          appVersion: "0.11.1",
          nimPath: falseBin,
          formatter: "nimpretty",
          formatterExeOverride: falseBin,
          lspEnabled: true,
          lspPath: falseBin,
          timeoutMs: 2_000))
        for name in ["Nim compiler", "Formatter", "Language server"]:
          let r = findRow(report, name)
          check r.status == hsWarning
          check "exited with code 1" in r.value.toLowerAscii

    test "runChildCapture enforces timeout when child closes stdio then sleeps":
      let shBin = findExe("sh")
      if shBin.len > 0:
        let t0 = getMonoTime()
        let r = runChildCapture(shBin, ["-c", "exec >/dev/null 2>&1; sleep 60"],
                                getTempDir(), timeoutMs = 150)
        let elapsedMs = inMilliseconds(getMonoTime() - t0)
        check r.timedOut
        check not r.ok
        check elapsedMs < 20_000

suite "healthcheck dialog":
  test "Copy and Save export identical sanitized text and Save writes to disk":
    let report = HealthReport(
      projectDir: "/home/alice/myproj",
      osName: "linux / amd64",
      rows: @[
        HealthCheckRow(name: "NimRAD", component: hcIde, status: hsOk, value: "0.11.1",
                       version: "0.11.1", detail: "linux / amd64", settingsHint: hstNone),
        HealthCheckRow(name: "Nim compiler", component: hcNim, status: hsMissing,
                       note: hnNotFound, value: "Not found",
                       detail: "Configured path: /mnt/Acme/BigClient/nim",
                       path: "/mnt/Acme/BigClient/nim", settingsHint: hstToolchain),
        HealthCheckRow(name: "Language server", component: hcLangServer, status: hsWarning,
                       note: hnDisabled, value: "Disabled in settings",
                       detail: "nimlangserver not installed", settingsHint: hstLsp)
      ])
    let icons = makeIdeIcons(16, dark = false)
    let tmpFile = getTempDir() / ("nimrad-hc-save-" & $getCurrentProcessId() & ".md")
    removeFile tmpFile
    defer: removeFile tmpFile

    let prevLoop = modalLoopProc
    var rowCount = 0
    var copiedText = ""
    var savedText = ""
    var settingsEnabledOnRow0 = true
    var settingsEnabledOnRow1 = false
    modalLoopProc = proc(f: Form) =
      f.syncMetrics()
      discard f.paintIfDirty()
      var lv: ListView
      var settingsBtn, copyBtn, saveBtn: Button
      proc scan(c: Control) =
        if c of ListView: lv = ListView(c)
        elif c of Button:
          let b = Button(c)
          if "Settings" in b.caption: settingsBtn = b
          elif "Copy" in b.caption: copyBtn = b
          elif "Save" in b.caption: saveBtn = b
        if c of Container:
          for ch in Container(c).children: scan(ch)
      scan(f)
      check lv != nil
      check settingsBtn != nil
      check copyBtn != nil
      check saveBtn != nil
      rowCount = lv.items.count
      settingsEnabledOnRow0 = settingsBtn.enabled
      lv.itemIndex = 1
      if lv.onSelectItem != nil:
        lv.onSelectItem(lv, lv.items[1], true)
      settingsEnabledOnRow1 = settingsBtn.enabled
      if copyBtn.onClick != nil: copyBtn.onClick(copyBtn)
      if saveBtn.onClick != nil: saveBtn.onClick(saveBtn)
      if settingsBtn.onClick != nil: settingsBtn.onClick(settingsBtn)
    try:
      let target = showHealthCheckDialog(
        nil, report, icons,
        onCopy = proc(t: string) = copiedText = t,
        onSave = proc(t: string): string =
          savedText = t
          writeFile(tmpFile, t)
          "Saved")
      check rowCount == 3
      check not settingsEnabledOnRow0
      check settingsEnabledOnRow1
      check target == hstToolchain
      check copiedText.len > 0
      check copiedText == savedText
      check fileExists(tmpFile)
      check readFile(tmpFile) == copiedText
      check "Acme" notin copiedText
      check "BigClient" notin copiedText
    finally:
      modalLoopProc = prevLoop

  test "askEditorOptionsDefault selects the requested initial Options tab":
    let prevLoop = modalLoopProc
    var activeTab = -1
    modalLoopProc = proc(f: Form) =
      for c in f.children:
        if c of PageControl:
          activeTab = PageControl(c).activePageIndex
      f.modalResult = mrCancel
    try:
      var o = defaultEditorOptions()
      discard askEditorOptionsDefault(o, OptionsPageToolchain)
      check activeTab == OptionsPageToolchain
      discard askEditorOptionsDefault(o, OptionsPageLsp)
      check activeTab == OptionsPageLsp
    finally:
      modalLoopProc = prevLoop

  when defined(posix):
    test "closing the dialog stops a slow nim dump without waiting for it":
      let root = getTempDir() / ("nimrad-hc-slow-" & $getCurrentProcessId())
      removeDir root
      createDir root
      let oldPath = getEnv("PATH")
      let prevLoop = modalLoopProc
      defer:
        putEnv("PATH", oldPath)
        modalLoopProc = prevLoop
        resetToolchainCache()
        removeDir root
      writeFile(root / "nim", "#!/bin/sh\ntouch \"$0.started\"\nexec sleep 60\n")
      setFilePermissions(root / "nim", {fpUserRead, fpUserWrite, fpUserExec})
      putEnv("PATH", root & ":" & oldPath)
      resetToolchainCache()
      modalLoopProc = proc(f: Form) =
        let until = getMonoTime() + initDuration(seconds = 60)
        while not fileExists(root / "nim.started") and getMonoTime() < until:
          sleep 5
        f.modalResult = mrCancel
      let t0 = getMonoTime()
      discard showHealthCheckAsync(nil, HealthInput(appVersion: "0.11.1",
        formatter: "nimpretty", lspEnabled: false), makeIdeIcons(16, dark = false))
      check fileExists(root / "nim.started")
      check inMilliseconds(getMonoTime() - t0) < 30_000
      check waitHealthJobs(20_000)      # the dump was killed, the rest skipped
      Application.processMessages(10)

  test "a failing worker shows failed rows and keeps export disabled":
    proc failing(input: HealthInput,
                 cancel: ptr Atomic[bool]): HealthReport {.nimcall, gcsafe.} =
      raise newException(ValueError, "boom")
    let prevLoop = modalLoopProc
    var ran = false
    modalLoopProc = proc(f: Form) =
      var lv: ListView
      var exports: seq[Button]
      proc scan(c: Control) =
        if c of ListView: lv = ListView(c)
        elif c of Button:
          if "Copy" in Button(c).caption or "Save" in Button(c).caption:
            exports.add Button(c)
        if c of Container:
          for ch in Container(c).children: scan(ch)
      scan(f)
      let deadline = getMonoTime() + initDuration(seconds = 60)
      while getMonoTime() < deadline and lv.items[1].subItems[1] == "Checking...":
        Application.processMessages(10)
      check lv.items[1].subItems[1] == "Check failed"
      for item in 0 ..< lv.items.count:
        check lv.items[item].subItems[1] != "Checking..."
      check exports.len == 2
      for b in exports: check not b.enabled
      ran = true
      f.modalResult = mrCancel
    try:
      discard showHealthCheckAsync(nil, HealthInput(appVersion: "0.11.1"),
                                   makeIdeIcons(16, dark = false), gather = failing)
      check ran
      check waitHealthJobs(20_000)
    finally:
      modalLoopProc = prevLoop

  test "failPendingRows replaces Checking... rows with failures":
    var report = pendingHealthReport(HealthInput(appVersion: "0.11.1"))
    failPendingRows(report, "boom")
    check not report.checking
    check report.incomplete
    check "did not finish" in exportHealthReport(report)
    check findRow(report, "Nim compiler").value == "Check failed"
    check findRow(report, "Language server").status == hsWarning

  test "showHealthCheckAsync shows Checking... then populates from worker thread":
    let icons = makeIdeIcons(16, dark = false)
    let prevLoop = modalLoopProc
    var sawChecking = false
    var finalNimValue = ""
    modalLoopProc = proc(f: Form) =
      f.syncMetrics()
      var lv: ListView
      for c in f.children:
        if c of ListView: lv = ListView(c)
      check lv != nil
      if lv.items.count > 1 and lv.items[1].subItems.len > 1 and
         lv.items[1].subItems[1] == "Checking...":
        sawChecking = true
      let deadline = getMonoTime() + initDuration(seconds = 60)
      while getMonoTime() < deadline:
        Application.processMessages(10)
        if lv.items.count > 1 and lv.items[1].subItems.len > 1 and
           lv.items[1].subItems[1] != "Checking...":
          finalNimValue = lv.items[1].subItems[1]
          break
      f.modalResult = mrCancel
    try:
      let target = showHealthCheckAsync(nil, HealthInput(
        appVersion: "0.11.1",
        nimPath: "/nonexistent/fake-nim",
        formatter: "none",
        lspEnabled: false,
        timeoutMs: 1_000), icons)
      check target == hstNone
      check sawChecking
      check finalNimValue == "Not found"
    finally:
      modalLoopProc = prevLoop
