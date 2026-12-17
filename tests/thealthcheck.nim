import std/[unittest, os, strutils]
import nimvcl
import ide/[healthcheck, idedialogs, icons]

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

  test "classifyNimvclSource distinguishes override, nimble package, and sibling":
    let root = getTempDir() / ("nimrad-hc-src-" & $getCurrentProcessId())
    removeDir root
    let srcDir = root / "nimvcl" / "src"
    createDir srcDir
    writeFile(srcDir / "nimvcl.nim", "")
    defer: removeDir root
    check classifyNimvclSource(srcDir, srcDir) == "NIMVCL_SRC override"
    check classifyNimvclSource(srcDir, "") == "sibling checkout"
    check classifyNimvclSource("/home/alice/.nimble/pkgs2/nimvcl-0.8.4/src", "") == "nimble package"
    check classifyNimvclSource(r"C:\Users\Alice\.nimble\pkgs2\nimvcl-0.8.4\src", "") == "nimble package"

suite "healthcheck redaction":
  test "redacts project dir before home dir and preserves path boundaries":
    let home = "/home/alice"
    let proj = "/home/alice/code/myapp"
    check redactString("/home/alice/code/myapp/src/main.nim", home, proj) == "<project>/src/main.nim"
    check redactString("/home/alice/.nimble/bin/nimpretty", home, proj) == "~/.nimble/bin/nimpretty"
    check redactString("/home/alice2/other", home, proj) == "/home/alice2/other"

  test "redacts username in unrelated paths":
    let home = "/home/alice"
    let proj = "/home/alice/myapp"
    check redactString("/tmp/alice/cache/build", home, proj) == "/tmp/<user>/cache/build"
    check redactString("/var/folders/alice", home, proj) == "/var/folders/<user>"
    # explicit username override
    check redactString("/srv/bob/tools/nim", "/home/other", "", username = "bob") == "/srv/<user>/tools/nim"

  test "redacts Windows-style paths case-insensitively and with mixed slashes":
    let home = r"C:\Users\Alice"
    let proj = r"C:\Users\Alice\Projects\MyApp"
    check redactString(r"C:\Users\Alice\Projects\MyApp\src\app.nim", home, proj) == r"<project>\src\app.nim"
    check redactString(r"c:\users\alice\.nimble\bin\nim.exe", home, proj) == r"~\.nimble\bin\nim.exe"
    check redactString("C:/Users/Alice/Projects/MyApp/app.nimproj", home, proj) == "<project>/app.nimproj"
    check redactString(r"D:\builds\Alice\nimvcl\src", home, proj) == r"D:\builds\<user>\nimvcl\src"

  test "redactPaths and formatRedactedReport remove sensitive paths from full report":
    let raw = HealthReport(
      projectDir: "/home/alice/dev/secretproj",
      osName: "linux / amd64",
      rows: @[
        HealthCheckRow(name: "NimRAD", status: hsOk, value: "0.11.1", detail: "linux / amd64"),
        HealthCheckRow(name: "Nim compiler", status: hsOk, value: "2.4.4",
                       detail: "/home/alice/.choosenim/toolchains/nim-2.4.4/bin/nim",
                       settingsHint: hstToolchain),
        HealthCheckRow(name: "nimvcl", status: hsOk, value: "0.8.4 (sibling checkout)",
                       detail: "/home/alice/dev/secretproj/vendor/nimvcl/src",
                       settingsHint: hstProjectOptions),
        HealthCheckRow(name: "Language server", status: hsMissing, value: "Not found",
                       detail: "Configured path not found: /opt/alice/bin/nimlangserver",
                       settingsHint: hstLsp)
      ])
    let md = formatRedactedReport(raw, home = "/home/alice", projectDir = "/home/alice/dev/secretproj")
    check "# NimRAD Project Health Check" in md
    check "alice" notin md
    check "secretproj" notin md
    check "Project: `<project>`" in md
    check "~/.choosenim/toolchains/nim-2.4.4/bin/nim" in md
    check "<project>/vendor/nimvcl/src" in md
    check "/opt/<user>/bin/nimlangserver" in md
    check "Summary: 3 OK, 1 missing." in md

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

    for lib in ["SDL3", "SDL3_ttf", "SDL3_image"]:
      let r = findRow(report, lib)
      check r.status == hsOk
      check '.' in r.value

    let lspRow = findRow(report, "Language server")
    check lspRow.status == hsWarning
    check "Disabled" in lspRow.value
    check lspRow.settingsHint == hstLsp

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
    let nimRow = findRow(report, "Nim compiler")
    check nimRow.status == hsMissing
    check nimRow.settingsHint == hstToolchain

    let vclRow = findRow(report, "nimvcl")
    check vclRow.status == hsMissing
    check vclRow.settingsHint == hstProjectOptions

    let fmtRow = findRow(report, "Formatter")
    check fmtRow.status == hsMissing
    check fmtRow.settingsHint == hstToolchain

    let lspRow = findRow(report, "Language server")
    check lspRow.status == hsMissing
    check lspRow.settingsHint == hstLsp

    let disabledFmt = gatherHealth(HealthInput(
      appVersion: "0.11.1",
      nimPath: "/nonexistent/nimrad-fake-nim",
      formatter: "none",
      lspEnabled: false,
      timeoutMs: 1_000))
    let fRow = findRow(disabledFmt, "Formatter")
    check fRow.status == hsWarning
    check fRow.value == "Disabled"

suite "healthcheck dialog":
  test "showHealthCheckDialog lists rows, copies redacted report, and returns settings target":
    let report = HealthReport(
      projectDir: "/home/alice/myproj",
      osName: "linux / amd64",
      rows: @[
        HealthCheckRow(name: "NimRAD", status: hsOk, value: "0.11.1", detail: "linux / amd64",
                       settingsHint: hstNone),
        HealthCheckRow(name: "Nim compiler", status: hsMissing, value: "Not found",
                       detail: "Configured path: /home/alice/bin/nim", settingsHint: hstToolchain),
        HealthCheckRow(name: "Language server", status: hsWarning, value: "Disabled in settings",
                       detail: "nimlangserver not installed", settingsHint: hstLsp)
      ])
    let icons = makeIdeIcons(16, dark = false)
    let prevLoop = modalLoopProc
    var rowCount = 0
    var copiedText = ""
    var settingsEnabledOnRow0 = true
    var settingsEnabledOnRow1 = false
    modalLoopProc = proc(f: Form) =
      f.syncMetrics()
      discard f.paintIfDirty()
      var lv: ListView
      var settingsBtn, copyBtn: Button
      proc scan(c: Control) =
        if c of ListView: lv = ListView(c)
        elif c of Button:
          let b = Button(c)
          if "Settings" in b.caption: settingsBtn = b
          elif "Copy" in b.caption: copyBtn = b
        if c of Container:
          for ch in Container(c).children: scan(ch)
      scan(f)
      check lv != nil
      check settingsBtn != nil
      check copyBtn != nil
      rowCount = lv.items.count
      # Row 0 (NimRAD) has hstNone -> Settings disabled
      settingsEnabledOnRow0 = settingsBtn.enabled
      # Select row 1 (Nim compiler, hstToolchain) -> Settings enabled
      lv.itemIndex = 1
      if lv.onSelectItem != nil:
        lv.onSelectItem(lv, lv.items[1], true)
      settingsEnabledOnRow1 = settingsBtn.enabled
      # Click Copy Report
      if copyBtn.onClick != nil: copyBtn.onClick(copyBtn)
      # Click Open Settings
      if settingsBtn.onClick != nil: settingsBtn.onClick(settingsBtn)
    try:
      let target = showHealthCheckDialog(nil, report, icons, hasProject = false,
                                         onCopy = proc(t: string) = copiedText = t)
      check rowCount == 3
      check not settingsEnabledOnRow0
      check settingsEnabledOnRow1
      check target == hstToolchain
      check "# NimRAD Project Health Check" in copiedText
      check "Nim compiler" in copiedText
    finally:
      modalLoopProc = prevLoop
