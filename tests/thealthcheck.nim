import std/[unittest, os, strutils, monotimes, times]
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

suite "healthcheck redaction":
  test "redacts project dir before home dir and embedded path prefixes":
    let home = "/home/alice"
    let proj = "/home/alice/work/secret"
    check redactString("/home/alice/work/secret/src/main.nim", home, proj) == "<project>/src/main.nim"
    check redactString("/home/alice/.nimble/bin/nimpretty", home, proj) == "~/.nimble/bin/nimpretty"
    check redactString("--path:/home/alice/work/secret/src", home, proj) == "--path:<project>/src"
    check redactString("--path:/home/alice/work/secret/src", home, "") == "--path:~/work/secret/src"
    check redactString("NIMVCL_SRC=/home/alice/dev/nimvcl", home, proj) == "NIMVCL_SRC=~/dev/nimvcl"
    check redactString("'/home/alice/work/secret/app.nim'", home, proj) == "'<project>/app.nim'"

  test "redacts arbitrary absolute paths and bare usernames structurally":
    let home = "/home/alice"
    let proj = "/home/alice/myapp"
    check redactString("/mnt/Acme/BigClient/nim", home, proj) == "<path>"
    check redactString("Found at /mnt/Acme/BigClient/nimlangserver", home, proj) == "Found at <path>"
    check redactString("Nim Compiler Version 2.4.4 (built by alice)", home, proj) ==
      "Nim Compiler Version 2.4.4 (built by <user>)"
    # URLs are preserved
    check "https://github.com/Vyrnexis/nimvcl" in
      redactString("Install via https://github.com/Vyrnexis/nimvcl", home, proj)

  test "handles 1-char username in paths without corrupting normal words":
    let home = "/home/x"
    let proj = "/home/x/app"
    check redactString("/home/x/app/main.nim", home, proj) == "<project>/main.nim"
    check redactString("/home/x/tools/x/bin", home, proj) == "~/tools/<user>/bin"
    check redactString("/tmp/x/cache", home, proj) == "<path>"
    # 1-char username does not mangle normal words in version strings
    check redactString("Nim 2.4.4 (linux / amd64) extra x", home, proj) ==
      "Nim 2.4.4 (linux / amd64) extra x"

  test "redacts Windows-style paths case-insensitively and with mixed slashes":
    let home = r"C:\Users\Alice"
    let proj = r"C:\Users\Alice\Projects\MyApp"
    check redactString(r"C:\Users\Alice\Projects\MyApp\src\app.nim", home, proj) == r"<project>\src\app.nim"
    check redactString(r"c:\users\alice\.nimble\bin\nim.exe", home, proj) == r"~\.nimble\bin\nim.exe"
    check redactString("C:/Users/Alice/Projects/MyApp/app.nimproj", home, proj) == "<project>/app.nimproj"
    check redactString(r"D:\builds\Acme\Client\nim.exe", home, proj) == "<path>"

  test "exportHealthReport reduces external tool paths to filename and keeps first version line":
    let raw = HealthReport(
      projectDir: "/home/alice/dev/secretproj",
      osName: "linux / amd64",
      rows: @[
        HealthCheckRow(name: "NimRAD", status: hsOk, value: "0.11.1", detail: "linux / amd64"),
        HealthCheckRow(name: "Nim compiler", status: hsOk,
                       value: "Nim 2.4.4 by alice\nsecret second line /opt/Corp/build",
                       detail: "/mnt/Acme/BigClient/nim",
                       settingsHint: hstToolchain, isToolPath: true),
        HealthCheckRow(name: "nimvcl", status: hsOk, value: "0.8.4 (project override)",
                       detail: "/home/alice/dev/secretproj/vendor/nimvcl/src"),
        HealthCheckRow(name: "Language server", status: hsMissing, value: "Not found",
                       detail: "Configured path not found: /opt/Corp/alice/bin/nimlangserver",
                       settingsHint: hstLsp)
      ])
    let md = exportHealthReport(raw, home = "/home/alice", projectDir = "/home/alice/dev/secretproj")
    check "# NimRAD Project Health Check" in md
    check "alice" notin md
    check "secretproj" notin md
    check "Acme" notin md
    check "BigClient" notin md
    check "Corp" notin md
    check "second line" notin md
    check "Project: `<project>`" in md
    check "(`nim`)" in md
    check "<project>/vendor/nimvcl/src" in md
    check "Configured path not found: <path>" in md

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
    test "a bare custom compiler in the current directory resolves like a build":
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
      check resolveConfiguredNim("nimrad-cwd-nim") == getCurrentDir() / "nimrad-cwd-nim"
      check runChildCapture("nimrad-cwd-nim", [], "").ok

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
        let r = runChildCapture(shBin, ["-c", "exec >/dev/null 2>&1; sleep 2"],
                                getTempDir(), timeoutMs = 150)
        let elapsedMs = inMilliseconds(getMonoTime() - t0)
        check r.timedOut
        check not r.ok
        check elapsedMs < 1_000

suite "healthcheck dialog":
  test "Copy and Save export identical sanitized text and Save writes to disk":
    let report = HealthReport(
      projectDir: "/home/alice/myproj",
      osName: "linux / amd64",
      rows: @[
        HealthCheckRow(name: "NimRAD", status: hsOk, value: "0.11.1", detail: "linux / amd64",
                       settingsHint: hstNone),
        HealthCheckRow(name: "Nim compiler", status: hsMissing, value: "Not found",
                       detail: "Configured path: /mnt/Acme/BigClient/nim",
                       settingsHint: hstToolchain),
        HealthCheckRow(name: "Language server", status: hsWarning, value: "Disabled in settings",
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
      writeFile(root / "nim", "#!/bin/sh\ntouch \"$0.started\"\nexec sleep 8\n")
      setFilePermissions(root / "nim", {fpUserRead, fpUserWrite, fpUserExec})
      putEnv("PATH", root & ":" & oldPath)
      resetToolchainCache()
      modalLoopProc = proc(f: Form) =
        let until = getMonoTime() + initDuration(milliseconds = 3_000)
        while not fileExists(root / "nim.started") and getMonoTime() < until:
          sleep 5
        f.modalResult = mrCancel
      let t0 = getMonoTime()
      discard showHealthCheckAsync(nil, HealthInput(appVersion: "0.11.1",
        formatter: "nimpretty", lspEnabled: false), makeIdeIcons(16, dark = false))
      check fileExists(root / "nim.started")
      check inMilliseconds(getMonoTime() - t0) < 2_000
      check waitHealthJobs(2_000)      # the dump was killed, the rest skipped
      Application.processMessages(10)

  test "failPendingRows replaces Checking... rows with failures":
    var report = pendingHealthReport(HealthInput(appVersion: "0.11.1"))
    failPendingRows(report, "boom")
    check not report.checking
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
      let deadline = getMonoTime() + initDuration(milliseconds = 3_000)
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
