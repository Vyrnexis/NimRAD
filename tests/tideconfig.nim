import std/[unittest, os, strutils, sequtils, tables, json]
import ide/[ideconfig, buildprofiles]

let dir = getTempDir() / ("nimrad-cfg-" & $getCurrentProcessId())
removeDir dir
createDir dir
let path = dir / "sub" / "settings.json"

suite "settings":
  test "missing file gives defaults":
    let s = loadSettings(path)
    check s.theme == "light" and s.nimPath == "nim" and s.editorFontSize == DefaultFontSize
    check s.recentProjects.len == 0 and s.layout == "" and not s.showHints

  test "AI opt-in belongs to the user and survives unrelated window saves":
    let prefs = dir / "consent.json"
    when defined(nimradNoAi):
      static: doAssert not compiles(defaultSettings().aiEnabled)
      writeFile(prefs, """{"aiEnabled": true}""")
      var excluded = loadSettings(prefs)
      check excluded.saveSettings(prefs)
      check parseFile(prefs){"aiEnabled"}.getBool()
    else:
      check not loadSettings(prefs).aiEnabled
      for data in ["{}", "{", """{"aiEnabled": "true"}""", """{"aiEnabled": 1}""",
                   """{"layout":"ai", "sessions":[{"project":"demo","aiEnabled":true}]}"""]:
        writeFile(prefs, data)
        check not loadSettings(prefs).aiEnabled
      var first = loadSettings(prefs)
      var second = first
      first.aiEnabled = true
      check first.saveSettings(prefs)
      check second.saveSettings(prefs)
      second.refreshTrust(prefs)
      check second.aiEnabled
      first.aiEnabled = false
      check first.saveSettings(prefs)
      check second.saveSettings(prefs)
      check not loadSettings(prefs).aiEnabled
      second.refreshTrust(prefs)
      check not second.aiEnabled

  test "save and load":
    var s = defaultSettings()
    s.theme = "dark"
    s.editorFontSize = 16
    s.nimPath = "/usr/bin/nim"
    s.layout = "a|b\nc"
    s.showHints = true
    s.window = (120, 40, 1280, 800, true)
    s.addRecent("/p/one.nimproj")
    check saveSettings(s, path)
    check fileExists(path)
    let q = loadSettings(path)
    check q == s

  test "code templates: round trip, bad entries are dropped":
    var s = defaultSettings()
    check s.codeTemplates.len == 0
    s.codeTemplates = @[("log", "echo a line", "echo \"|\"")]
    check saveSettings(s, path)
    check loadSettings(path).codeTemplates == s.codeTemplates
    writeFile(path, """{"codeTemplates": [{"name": "ok", "code": "x|"}, {"name": "no code"}, {"name": "bad name", "code": "x"}, 5, {"code": "y"}]}""")
    check loadSettings(path).codeTemplates == @[("ok", "", "x|")]
    writeFile(path, """{"codeTemplates": "nope"}""")
    check loadSettings(path).codeTemplates.len == 0

  test "sessions: round trip, newest first, capped, bad entries dropped":
    var s = defaultSettings()
    s.rememberSession("/p/a.nimproj", @["a", "u1"], "u1")
    s.rememberSession("/p/b.nimproj", @["b"], "b")
    s.rememberSession("/p/a.nimproj", @["a"], "a")
    check s.sessions.len == 2 and s.sessions[0].project == "/p/a.nimproj"
    check s.sessionOf("/p/a.nimproj") == ("/p/a.nimproj", @["a"], "a", newSeq[ViewMode]())
    check s.sessionOf("/p/none.nimproj").units.len == 0
    check saveSettings(s, path)
    check loadSettings(path).sessions == s.sessions
    s.rememberSession("/p/b.nimproj", @[], "")          # nothing open: forgotten
    check s.sessions.len == 1
    for i in 1 .. 30: s.rememberSession("/p/x" & $i & ".nimproj", @["u"], "u")
    check s.sessions.len == MaxSessions and s.sessions[0].project == "/p/x30.nimproj"
    writeFile(path, """{"sessions": [{"project": "/p", "units": ["a", 3], "active": 1}, {"project": "/q"}, 7, {"units": ["x"]}]}""")
    check loadSettings(path).sessions == @[("/p", @["a"], "", newSeq[ViewMode]())]
    # view modes: kept for open units only, with a known mode
    s = defaultSettings()
    s.rememberSession("/p/v.nimproj", @["u1", "u2"], "u1", @[("u1", "split"), ("u2", "code")])
    check saveSettings(s, path)
    check loadSettings(path).sessionOf("/p/v.nimproj").views == @[("u1", "split"), ("u2", "code")]
    writeFile(path, """{"sessions": [{"project": "/p", "units": ["a"], "views": {"a": "split", "b": "code", "c": 3}}, {"project": "/q", "units": ["a"], "views": {"a": "weird"}}]}""")
    let ls = loadSettings(path)
    check ls.sessionOf("/p").views == @[("a", "split")]
    check ls.sessionOf("/q").views.len == 0
    writeFile(path, """{"sessions": "nope"}""")
    check loadSettings(path).sessions.len == 0

  test "profile states: round trip per project, default state forgotten, bad entries dropped":
    var s = defaultSettings()
    s.rememberProfileState(("/p/a.nimproj", "release", "fast", "Fast", "fp1", @[]))
    s.rememberProfileState(("/p/b.nimproj", "", "", "", "", @[]))          # nothing chosen: nothing kept
    check s.profileStates.len == 1
    check s.profileStateOf("/p/a.nimproj") == ("/p/a.nimproj", "release", "fast", "Fast", "fp1", @[])
    check s.profileStateOf("/p/none.nimproj").lastRun == ""
    check saveSettings(s, path)
    check loadSettings(path).profileStates == s.profileStates
    s.rememberProfileState(("/p/a.nimproj", "debug", "", "", "", @[]))     # a deliberate Debug choice is kept
    check s.profileStateOf("/p/a.nimproj").active == "debug"
    s.rememberProfileState(("/p/a.nimproj", "", "", "", "", @[]))          # nothing chosen or run: forgotten
    check s.profileStates.len == 0
    for i in 1 .. 60: s.rememberProfileState(("/p/x" & $i & ".nimproj", "release", "", "", "", @[]))
    check s.profileStates.len == MaxProfileStates and s.profileStates[0].project == "/p/x60.nimproj"
    writeFile(path, """{"profileStates": [{"project": "/p", "active": 3, "lastRun": "r"}, {"active": "x"}, 7]}""")
    check loadSettings(path).profileStates == @[("/p", "", "r", "", "", newSeq[string]())]

  test "approved outside folders are kept per project, with the state they belong to":
    var s = defaultSettings()
    s.rememberProfileState(("/p/a.nimproj", "", "", "", "", @["/data/out/debug", "/data/out/release"]))
    check s.profileStates.len == 1                           # an approval alone is state worth keeping
    check saveSettings(s, path)
    check loadSettings(path).profileStateOf("/p/a.nimproj").approvedOutside == @["/data/out/debug", "/data/out/release"]
    s.rememberProfileState(("/p/a.nimproj", "", "", "", "", newSeq[string]()))
    check s.profileStates.len == 0
    var many: seq[string]
    for i in 1 .. MaxLoadedApprovedFolders + 5: many.add "/o/" & $i
    writeFile(path, $ %*{"profileStates": [{"project": "/p", "approvedOutside": many & @["/o/1", "", "x"] & @[]}, {"project": "/q", "approvedOutside": "nope"}]})
    let ls = loadSettings(path)
    check ls.profileStateOf("/p").approvedOutside.len == MaxLoadedApprovedFolders
    check ls.profileStateOf("/q").approvedOutside.len == 0

  test "a saved newFormFormat (a retired setting) is ignored and not written again":
    writeFile(path, """{"newFormFormat": "nfm", "styleCheck": true}""")
    var s = loadSettings(path)
    check s.styleCheck
    check saveSettings(s, path)
    check "newFormFormat" notin readFile(path)

  test "terminal history list: hidden by default, a saved true is kept":
    check not defaultSettings().terminalHistory
    let path = getTempDir() / ("nimrad-th-" & $getCurrentProcessId() & ".json")
    writeFile(path, """{"terminalHistory": true}""")
    check loadSettings(path).terminalHistory
    writeFile(path, "{}")
    check not loadSettings(path).terminalHistory
    removeFile path

  test "terminal keys: shared by default, \"program\" is kept, anything else is not":
    check defaultSettings().terminalKeys == "shared"
    let path = getTempDir() / ("nimrad-tk-" & $getCurrentProcessId() & ".json")
    var s = defaultSettings()
    s.terminalKeys = "program"
    check saveSettings(s, path)
    check loadSettings(path) == s
    for bad in ["""{"terminalKeys": "all"}""", """{"terminalKeys": true}""", "{}"]:
      writeFile(path, bad)
      check loadSettings(path).terminalKeys == "shared"
    removeFile path

  test "recording is on by default, separate from visibility, and a saved off survives a restart":
    let d = defaultSettings()
    check d.recordTerminalHistory and d.recordClipboardHistory
    let path = getTempDir() / ("nimrad-rec-" & $getCurrentProcessId() & ".json")
    var s = defaultSettings()
    s.terminalHistory = true                 # list shown ...
    s.recordTerminalHistory = false          # ... but nothing recorded
    s.recordClipboardHistory = false
    check saveSettings(s, path)
    let back = loadSettings(path)
    check back.terminalHistory and not back.recordTerminalHistory
    check not back.recordClipboardHistory
    check back == s
    writeFile(path, """{"recordTerminalHistory": "no", "recordClipboardHistory": 0}""")
    check loadSettings(path).recordTerminalHistory and loadSettings(path).recordClipboardHistory
    writeFile(path, "{}")
    check loadSettings(path).recordTerminalHistory
    removeFile path

  test "recovery and local history: defaults, round trip, clamping and bad values":
    let d = defaultSettings()
    check d.recoveryEnabled and d.historyEnabled
    check d.historyMaxVersions == 50 and d.historyMaxDays == 30 and d.historyMaxMB == 50
    let path = getTempDir() / ("nimrad-rh-" & $getCurrentProcessId() & ".json")
    var s = defaultSettings()
    s.recoveryEnabled = false
    s.historyEnabled = false
    s.historyMaxVersions = 7
    s.historyMaxDays = 90
    s.historyMaxMB = 5
    check saveSettings(s, path)
    let back = loadSettings(path)
    check back == s
    let j = parseJson(readFile(path))
    check not j["recoveryEnabled"].getBool and j["historyMaxVersions"].getInt == 7
    writeFile(path, """{"historyMaxVersions": 0, "historyMaxDays": 999999, "historyMaxMB": -3}""")
    let c = loadSettings(path)
    check c.historyMaxVersions == MinHistoryMaxVersions
    check c.historyMaxDays == MaxHistoryMaxDays
    check c.historyMaxMB == MinHistoryMaxMB
    writeFile(path, """{"recoveryEnabled": "no", "historyEnabled": 1, "historyMaxVersions": "9"}""")
    let b = loadSettings(path)
    check b.recoveryEnabled and b.historyEnabled and b.historyMaxVersions == 50
    removeFile path

  test "clipboard byte limit: default, round trip, clamping and bad values":
    check defaultSettings().clipboardMaxBytes == 64 * 1024
    let path = getTempDir() / ("nimrad-cl-" & $getCurrentProcessId() & ".json")
    var s = defaultSettings()
    s.clipboardMaxBytes = 4096
    check saveSettings(s, path)
    check loadSettings(path).clipboardMaxBytes == 4096
    writeFile(path, """{"clipboardMaxBytes": 1}""")
    check loadSettings(path).clipboardMaxBytes == MinClipboardMaxBytes
    writeFile(path, """{"clipboardMaxBytes": 99999999999}""")
    check loadSettings(path).clipboardMaxBytes == MaxClipboardMaxBytes
    writeFile(path, """{"clipboardMaxBytes": "big"}""")
    check loadSettings(path).clipboardMaxBytes == DefaultClipboardMaxBytes
    removeFile path

  test "editor options: defaults, round trip, old files and bad values":
    let d = defaultSettings()
    check d.editorTabWidth == 2 and d.editorInsertSpaces and d.editorLineNumbers and d.editorFontFamily == ""
    var s = defaultSettings()
    s.editorFontFamily = "DejaVu Sans Mono"
    s.editorTabWidth = 4
    s.editorInsertSpaces = false
    s.editorLineNumbers = false
    check saveSettings(s, path)
    check loadSettings(path) == s
    writeFile(path, """{"theme": "dark", "editorFontSize": 15, "somethingNew": 1}""")   # an old file
    let o = loadSettings(path)
    check o.editorFontSize == 15 and o.editorTabWidth == 2 and o.editorInsertSpaces and o.editorLineNumbers
    writeFile(path, """{"editorTabWidth": 99, "editorInsertSpaces": "no", "editorLineNumbers": 0, "editorFontFamily": 7}""")
    let b = loadSettings(path)
    check b.editorTabWidth == 2 and b.editorInsertSpaces and b.editorLineNumbers and b.editorFontFamily == ""

  test "the window bounds are kept only when they make sense":
    writeFile(path, """{"window": {"x": -5, "y": 7, "w": 1000, "h": 700, "maximized": true}}""")
    check loadSettings(path).window == (-5, 7, 1000, 700, true)
    writeFile(path, """{"window": {"x": 1, "y": 2, "w": 10, "h": 700}}""")        # too small
    check loadSettings(path).window.w == 0
    writeFile(path, """{"window": {"x": 1, "w": 1000, "h": 700}}""")             # no y
    check loadSettings(path).window.w == 0
    writeFile(path, """{"window": "big"}""")
    check loadSettings(path).window.w == 0

  test "maximized alone, without valid bounds, is ignored":
    writeFile(path, """{"window": {"maximized": true}}""")
    check loadSettings(path).window == (0, 0, 0, 0, false)
    writeFile(path, """{"window": {"x": 1, "y": 2, "w": 10, "h": 700, "maximized": true}}""")
    check loadSettings(path).window == (0, 0, 0, 0, false)

  test "nimPath is stripped":
    writeFile(path, """{"nimPath": "  /opt/nim/bin/nim \t"}""")
    check loadSettings(path).nimPath == "/opt/nim/bin/nim"
    writeFile(path, """{"nimPath": "   "}""")
    check loadSettings(path).nimPath == "nim"

  test "language server: defaults, round trip, old files, clamping and bad values":
    let d = defaultSettings()
    check d.lspEnabled and d.lspPath == "" and d.lspTimeoutMs == DefaultLspTimeoutMs
    var s = defaultSettings()
    s.lspEnabled = false
    s.lspPath = "/usr/local/bin/nimlangserver"
    s.lspTimeoutMs = 30000
    check saveSettings(s, path)
    check loadSettings(path) == s
    writeFile(path, """{"theme": "dark"}""")                         # an old file
    let o = loadSettings(path)
    check o.lspEnabled and o.lspPath == "" and o.lspTimeoutMs == DefaultLspTimeoutMs
    writeFile(path, """{"lspTimeoutMs": 5}""")
    check loadSettings(path).lspTimeoutMs == MinLspTimeoutMs
    writeFile(path, """{"lspTimeoutMs": 99999999999}""")
    check loadSettings(path).lspTimeoutMs == MaxLspTimeoutMs
    writeFile(path, """{"lspTimeoutMs": -3}""")
    check loadSettings(path).lspTimeoutMs == MinLspTimeoutMs
    writeFile(path, """{"lspEnabled": "no", "lspPath": 3, "lspTimeoutMs": "long"}""")
    let b = loadSettings(path)
    check b.lspEnabled and b.lspPath == "" and b.lspTimeoutMs == DefaultLspTimeoutMs
    writeFile(path, """{"lspPath": "  nimlangserver  "}""")
    check loadSettings(path).lspPath == "nimlangserver"

  test "auto-complete: defaults, round trip, old files, clamping and bad values":
    let d = defaultSettings()
    check d.autoComplete and d.autoCompleteDelayMs == 150 and d.autoCompleteMinChars == 2
    check DefaultAutoCompleteDelayMs == 150 and DefaultAutoCompleteMinChars == 2
    var s = defaultSettings()
    s.autoComplete = false
    s.autoCompleteDelayMs = 400
    s.autoCompleteMinChars = 3
    check saveSettings(s, path)
    check loadSettings(path) == s
    writeFile(path, """{"theme": "dark"}""")                         # an old file
    let o = loadSettings(path)
    check o.autoComplete and o.autoCompleteDelayMs == 150 and o.autoCompleteMinChars == 2
    writeFile(path, """{"autoCompleteDelayMs": -50, "autoCompleteMinChars": 0}""")
    let lo = loadSettings(path)
    check lo.autoCompleteDelayMs == 0 and lo.autoCompleteMinChars == 1
    writeFile(path, """{"autoCompleteDelayMs": 99999999999, "autoCompleteMinChars": 40}""")
    let hi = loadSettings(path)
    check hi.autoCompleteDelayMs == 2000 and hi.autoCompleteMinChars == 8
    writeFile(path, """{"autoCompleteDelayMs": 0, "autoCompleteMinChars": 8}""")
    let edge = loadSettings(path)
    check edge.autoCompleteDelayMs == 0 and edge.autoCompleteMinChars == 8
    writeFile(path, """{"autoComplete": "yes", "autoCompleteDelayMs": "slow", "autoCompleteMinChars": 2.5}""")
    let b = loadSettings(path)
    check b.autoComplete and b.autoCompleteDelayMs == 150 and b.autoCompleteMinChars == 2

  test "options dialog settings: defaults, round trip, old files and bad values":
    let d = defaultSettings()
    check d.editorShowIndentGuides and not d.editorShowWhitespace
    check d.editorHighlightCurrentLine and d.editorHighlightBrackets
    check d.editorCodeFolding and not d.editorShowMinimap and d.editorEnsureTrailingNewline
    check d.editorStickyScroll
    check d.colorScheme == "default" and d.tokenOverrides.len == 0
    check not d.styleCheck and not d.checkOnSave
    check d.formatter == "nimpretty" and not d.formatOnSave and d.showNotices
    var s = defaultSettings()
    s.editorShowIndentGuides = false
    s.editorShowWhitespace = true
    s.editorHighlightCurrentLine = false
    s.editorHighlightBrackets = false
    s.editorCodeFolding = false
    s.editorShowMinimap = true
    s.editorStickyScroll = false
    s.editorEnsureTrailingNewline = false
    s.colorScheme = "catppuccin-mocha"
    s.tokenOverrides["keyword"] = TokenOverride(color: "#ff8800", hasBold: true, bold: true)
    s.tokenOverrides["comment"] = TokenOverride(hasItalic: true, italic: false)
    s.tokenOverrides["string"] = TokenOverride(color: "#00aa00")
    s.styleCheck = true
    s.checkOnSave = true
    s.formatter = "nph"
    s.formatOnSave = true
    s.showNotices = false
    check saveSettings(s, path)
    let q = loadSettings(path)
    check q == s
    # the overrides are a JSON object by token key, without empty fields
    let j = parseFile(path)["tokenOverrides"]
    check j.kind == JObject and j.len == 3
    check j["keyword"] == %*{"color": "#ff8800", "bold": true}
    check j["comment"] == %*{"italic": false}
    check j["string"] == %*{"color": "#00aa00"}
    # an old file keeps the defaults of everything new
    writeFile(path, """{"theme": "dark", "editorFontSize": 15}""")
    let o = loadSettings(path)
    check o.editorFontSize == 15 and o.theme == "dark"
    check o.editorShowIndentGuides and o.editorEnsureTrailingNewline and o.editorCodeFolding
    check o.colorScheme == "default" and o.tokenOverrides.len == 0
    check o.formatter == "nimpretty" and not o.styleCheck and not o.formatOnSave and o.showNotices
    # wrong types, unknown schemes, formatters and token keys, bad colors, empty entries
    writeFile(path, """{"editorShowWhitespace": "yes", "editorCodeFolding": 0,
      "colorScheme": "no-such-scheme", "formatter": "clang-format", "styleCheck": 1,
      "tokenOverrides": {"nonsense": {"color": "#123456"}, "Keyword": {"color": "#ABC"},
                         "number": {"color": "not a color"}, "type": {}, "pragma": 3,
                         "doc_comment": {"bold": false}}}""")
    let b = loadSettings(path)
    check not b.editorShowWhitespace and b.editorCodeFolding and not b.styleCheck
    check b.colorScheme == "default" and b.formatter == "none"
    check b.tokenOverrides.len == 2
    check b.tokenOverrides["keyword"].color == "#aabbcc"
    check b.tokenOverrides["docComment"].hasBold and not b.tokenOverrides["docComment"].bold
    writeFile(path, """{"colorScheme": "  One-Dark ", "formatter": " NPH ", "tokenOverrides": []}""")
    let c = loadSettings(path)
    check c.colorScheme == "one-dark" and c.formatter == "nph" and c.tokenOverrides.len == 0

  test "recent projects: front, no duplicates, max 10":
    var s = defaultSettings()
    for i in 1 .. 12: s.addRecent("/p/" & $i)
    check s.recentProjects.len == MaxRecent
    check s.recentProjects[0] == "/p/12"
    s.addRecent("/p/5")
    check s.recentProjects[0] == "/p/5"
    check s.recentProjects.count("/p/5") == 1
    check s.recentProjects.len == MaxRecent
    s.removeRecent("/p/5")
    check "/p/5" notin s.recentProjects

  proc removeBackups(p: string) =
    let prefix = extractFilename(p) & ".bak"
    for kind, f in walkDir(p.parentDir):
      if kind == pcFile and extractFilename(f).startsWith(prefix):
        removeFile f

  test "corrupt file":
    writeFile(path, "{ not json")
    check loadSettings(path) == defaultSettings()
    writeFile(path, "[1, 2]")
    check loadSettings(path) == defaultSettings()
    removeBackups(path)

  test "a corrupt file is moved aside before the defaults can overwrite it":
    let broken = """{"recentProjects": ["/p/a.nimproj"], "codeTemplates": [ oops"""
    writeFile(path, broken)
    check loadSettings(path) == defaultSettings()
    check not fileExists(path) and readFile(path & ".bak") == broken
    var fresh = defaultSettings()
    check saveSettings(fresh, path)
    check readFile(path & ".bak") == broken          # saving the defaults keeps the backup
    writeFile(path, "null")                           # a second bad file does not replace it
    check loadSettings(path) == defaultSettings()
    check readFile(path & ".bak") == broken and readFile(path & ".bak1") == "null"
    check backupPath(path) == path & ".bak2"
    removeBackups(path)
    check loadSettings(path) == defaultSettings()     # a missing file makes no backup
    check not fileExists(path & ".bak")

  test "wrong field types fall back per field":
    writeFile(path, """{"theme": 3, "editorFontSize": "big", "nimPath": "", "recentProjects": ["/a", 4, "/a", "/b"], "layout": "L", "showHints": "yes"}""")
    let s = loadSettings(path)
    check s.theme == "light" and s.editorFontSize == DefaultFontSize and s.nimPath == "nim"
    check s.recentProjects == @["/a", "/b"]
    check s.layout == "L" and not s.showHints

  test "folder states: round trip, helpers, capping, malformed fallback":
    var s = defaultSettings()
    check s.folderStates.len == 0
    let rootA = "/home/me/my.app"
    let rootB = "/home/me/other"
    check s.folderStateOf(rootA) == FolderState(root: rootA)
    s.setFolderMainFile(rootA, r"src\main.nim")
    s.setFolderRunArgs(rootA, @["--port", "8080"])
    let custom = BuildProfile(id: "fast", name: "Fast", buildMode: bmCustom,
                              compilerArgs: @["-d:fast"], runArgs: @["--bench"], favourite: true)
    s.setFolderBuildProfiles(rootA, defaultBuildProfiles() & @[custom])
    s.setFolderMainFile(rootB, "app.nim")
    check s.folderStates.len == 2
    check s.folderStates[0].root == rootB
    check s.folderStates[1].root == rootA
    check s.folderStateOf(rootA).mainFile == "src/main.nim"
    check s.folderStateOf(rootA).runArgs == @["--port", "8080"]
    check s.folderStateOf(rootA).buildProfiles.len == 3
    check s.folderStateOf(rootA).buildProfiles[2].id == "fast"
    check saveSettings(s, path)
    let loaded = loadSettings(path)
    check loaded.folderStates == s.folderStates
    check loaded.folderStateOf(rootA).buildProfiles[2].favourite
    # clearing fields removes the entry once empty
    s.setFolderMainFile(rootB, "")
    check s.folderStates.len == 1
    s.clearFolderState(rootA)
    check s.folderStates.len == 0
    # cap at MaxFolderStates
    for i in 1 .. MaxFolderStates + 10:
      s.setFolderMainFile("/p/folder" & $i, "main.nim")
    check s.folderStates.len == MaxFolderStates
    check s.folderStates[0].root == "/p/folder" & $(MaxFolderStates + 10)
    # missing field defaults cleanly
    writeFile(path, """{"theme": "dark"}""")
    check loadSettings(path).folderStates.len == 0
    # malformed entries are dropped safely without failing load
    writeFile(path, """{
      "theme": "dark",
      "folderStates": [
        "not-an-object",
        {"root": ""},
        {"root": 42, "mainFile": "a.nim"},
        {"root": "/empty"},
        {"root": "/ok", "mainFile": "src/app.nim", "runArgs": ["--x", 7, "y"],
         "buildProfiles": [
           {"id": "release", "name": "Release", "buildMode": "release", "compilerArgs": ["--opt:speed"]},
           {"id": "bad", "buildMode": "bogus"},
           "nope",
           {"id": "custom1", "name": "Custom 1", "buildMode": "custom", "runArgs": ["a"]}
         ]},
        {"root": "/ok", "mainFile": "duplicate.nim"},
        {"root": "/badprofiles", "mainFile": "main.nim", "buildProfiles": "nope", "runArgs": "nope"}
      ]
    }""")
    let mal = loadSettings(path)
    check mal.theme == "dark"
    check mal.folderStates.len == 2
    let okSt = mal.folderStateOf("/ok")
    check okSt.mainFile == "src/app.nim"
    check okSt.runArgs == @["--x", "y"]
    check okSt.buildProfiles.len == 3
    check okSt.buildProfiles[0].id == "debug"
    check okSt.buildProfiles[1].id == "release" and okSt.buildProfiles[1].compilerArgs == @["--opt:speed"]
    check okSt.buildProfiles[2].id == "custom1" and okSt.buildProfiles[2].runArgs == @["a"]
    let bpSt = mal.folderStateOf("/badprofiles")
    check bpSt.mainFile == "main.nim" and bpSt.buildProfiles.len == 0 and bpSt.runArgs.len == 0
    writeFile(path, """{"folderStates": "nope"}""")
    check loadSettings(path).folderStates.len == 0

  test "mixed .nimproj and folder paths in recentProjects, sessions, and profileStates":
    var s = defaultSettings()
    let projFile = "/home/me/app/app.nimproj"
    let folderDir = "/home/me/my.nim.folder"
    let nestedDir = "/home/me/app"
    s.addRecent(projFile)
    s.addRecent(folderDir)
    s.addRecent(nestedDir)
    s.rememberSession(projFile, @["app", "unit1"], "unit1", @[("unit1", "split")])
    s.rememberSession(folderDir, @["src/main.nim", "tests/utils.nim", "src/utils.nim"], "src/utils.nim")
    s.rememberSession(nestedDir, @["main.nim"], "main.nim")
    s.rememberProfileState((projFile, "release", "release", "Release", "fp-p", @[]))
    s.rememberProfileState((folderDir, "custom", "custom", "Custom", "fp-f", @["/tmp/out"]))
    s.rememberProfileState((nestedDir, "debug", "", "", "", @[]))
    check saveSettings(s, path)
    let q = loadSettings(path)
    check q.recentProjects == @[nestedDir, folderDir, projFile]
    check q.sessionOf(projFile).units == @["app", "unit1"]
    check q.sessionOf(folderDir).units == @["src/main.nim", "tests/utils.nim", "src/utils.nim"]
    check q.sessionOf(folderDir).active == "src/utils.nim"
    check q.sessionOf(nestedDir).units == @["main.nim"]
    check q.profileStateOf(projFile).active == "release"
    check q.profileStateOf(folderDir).active == "custom"
    check q.profileStateOf(folderDir).approvedOutside == @["/tmp/out"]
    check q.profileStateOf(nestedDir).active == "debug"

  test "unwritable location":
    # a plain file where the settings folder should be: createDir cannot succeed
    let blocker = dir / "blocker"
    writeFile(blocker, "x")
    var s = defaultSettings()
    check not saveSettings(s, blocker / "nope" / "settings.json")

removeDir dir

suite "settings folder rename":
  test "the nimvcl-ide folder is moved to nimrad once":
    let cfg = dir / "cfg"
    createDir(cfg / "nimvcl-ide")
    writeFile(cfg / "nimvcl-ide" / "settings.json", """{"theme": "dark"}""")
    check migrateLegacySettings(cfg)
    check not dirExists(cfg / "nimvcl-ide")
    check loadSettings(cfg / "nimrad" / "settings.json").theme == "dark"
    check not migrateLegacySettings(cfg)

  test "an existing nimrad folder wins and the old one is left alone":
    let cfg = dir / "cfg2"
    createDir(cfg / "nimvcl-ide")
    createDir(cfg / "nimrad")
    writeFile(cfg / "nimvcl-ide" / "settings.json", """{"theme": "dark"}""")
    check not migrateLegacySettings(cfg)
    check fileExists(cfg / "nimvcl-ide" / "settings.json")
    check not fileExists(cfg / "nimrad" / "settings.json")

  test "a failed migration keeps both the source and the destination":
    let cfg = dir / "blocked"
    createDir(cfg / "nimvcl-ide")
    writeFile(cfg / "nimvcl-ide" / "settings.json", "old")
    writeFile(cfg / "nimrad", "existing")
    check not migrateLegacySettings(cfg)
    check readFile(cfg / "nimrad") == "existing"
    check readFile(cfg / "nimvcl-ide" / "settings.json") == "old"

  test "nothing to migrate":
    check not migrateLegacySettings(dir / "cfg3")

removeDir dir
