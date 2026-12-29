## Tools > Options: color schemes and token overrides on open editors (and on a
## theme switch), Edit > Format Unit, format/check on save, the `editorOptions`
## hook, `styleCheck` in the build options and the dialog's live preview.
import std/[unittest, os, strutils, tables, times, sequtils]
import nimvcl
when not defined(nimradNoAi): import ide/aibackend
import ide/[mainform, session, project, ideconfig, uniteditor, actions, colorschemes,
            formatter, formatjob, builder, messagespanel, messages, lspclient,
            anchoreditor, findinfiles, idedialogs, ideui]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

let root = expandFilename(getTempDir()) / ("nimrad-options-" & $getCurrentProcessId())
removeDir root
createDir root
let settingsFile = root / "settings.json"

Application.init()
let ide = newIdeForm(settingsFile = settingsFile)
ide.showWindow(1000, 700)

var errors: seq[string]
ide.showError = proc(text: string) = errors.add text
ide.askSave = proc(unitName: string): SaveChoice = scDiscard

let hasNimpretty = findFormatterExe(fkNimpretty).len > 0

proc typeIn(ed: UnitEditor, text: string) =
  ## Replaces the code as an edit (`text=` would load it as unmodified).
  check replaceAllCode(ed.code, text)

proc formatNow(): bool =
  ## Format Unit and wait for the worker's result to be applied.
  result = ide.formatActiveUnit()
  var spins = 0
  while formatJobRunning() and spins < 1500:     # 30 s
    Application.processMessages(20)
    inc spins
  check not formatJobRunning()

proc noOverrides(): Table[string, TokenOverride] = initTable[string, TokenOverride]()

proc useScheme(id: string, overrides = noOverrides()) =
  ide.settings.colorScheme = id
  ide.settings.tokenOverrides = overrides
  ide.applyEditorFont()

proc checkScheme(ed: UnitEditor, id: string) =
  ## The editor shows scheme `id` (one with its own background) exactly.
  let sc = findScheme(id)
  check sc.id == id and not sc.useThemeBg
  check ed.code.hasCustomSyntaxStyles
  check not ed.code.parentColor
  check ed.code.color == sc.background
  for k in EditableTokenKinds:
    check ed.code.syntaxStyles.table[k] == sc.styles.table[k]

suite "options":
  test "a project to work in":
    check ide.newApplication(root / "Proj", "Proj")
    check ide.project != nil

  test "project options reject output overrides before changing any settings":
    let before = ide.currentOptions()
    let original = readFile(ide.project.filePath)
    var opts = before
    opts.outputDir = "newfolder"
    opts.importAll = not before.importAll
    for flag in ["--out:elsewhere", "--compileOnly", "-c", "--noLinking:on", "--genScript", "--nimcache:shared"]:
      opts.flags = "--opt:speed " & flag
      ide.applyOptions(opts)
      check errors.len == 1 and flag in errors[0]
      check ide.currentOptions() == before
      check readFile(ide.project.filePath) == original
      errors.setLen 0

  test "color schemes on an open editor: Catppuccin Mocha, One Dark, Delphi Classic, Default":
    let ed = ide.openMain()
    check ed != nil and not ed.isForm
    # the defaults: the theme's styles and background
    check not ed.code.hasCustomSyntaxStyles and ed.code.parentColor
    for id in ["catppuccin-mocha", "one-dark", "delphi-classic"]:
      useScheme(id)
      checkScheme(ed, id)
    useScheme("default")
    check not ed.code.hasCustomSyntaxStyles
    check ed.code.parentColor
    check ed.code.syntaxStyles.table[tkKeyword] == syntaxStylesFor(currentTheme()).table[tkKeyword]

  test "per-token overrides on top of a scheme and of Default":
    let ed = ide.openMain()
    var ov = noOverrides()
    ov["keyword"] = TokenOverride(color: "#ff8800", hasBold: true, bold: false)
    ov["comment"] = TokenOverride(hasItalic: true, italic: false)
    useScheme("one-dark", ov)
    let base = findScheme("one-dark")
    let st = ed.code.syntaxStyles
    check st.table[tkKeyword].color == hex"#ff8800"
    check fsBold notin st.table[tkKeyword].style       # One Dark's keywords are bold
    check fsItalic notin st.table[tkComment].style
    check st.table[tkComment].color == base.styles.table[tkComment].color
    check st.table[tkString] == base.styles.table[tkString]
    check ed.code.color == base.background and not ed.code.parentColor
    # Default with overrides: own styles, but the theme's background
    useScheme("default", ov)
    check ed.code.hasCustomSyntaxStyles
    check ed.code.parentColor
    check ed.code.syntaxStyles.table[tkKeyword].color == hex"#ff8800"
    check ed.code.syntaxStyles.table[tkType] == syntaxStylesFor(currentTheme()).table[tkType]
    # a new editor gets them too
    check ide.closeAllEditors()
    let ed2 = ide.openMain()
    check ed2.code.syntaxStyles.table[tkKeyword].color == hex"#ff8800"
    useScheme("default")
    check not ed2.code.hasCustomSyntaxStyles

  test "switching the theme applies the scheme again":
    let ed = ide.openMain()
    var ov = noOverrides()
    ov["number"] = TokenOverride(color: "#123456")
    useScheme("default", ov)
    ide.setDark(true)
    check ed.code.syntaxStyles.table[tkType] == syntaxStylesFor(currentTheme()).table[tkType]
    check ed.code.syntaxStyles.table[tkNumber].color == hex"#123456"
    useScheme("nord")
    ide.setDark(false)
    checkScheme(ed, "nord")              # a scheme with its own background ignores the theme
    useScheme("default")
    check not ed.code.hasCustomSyntaxStyles and ed.code.parentColor

  test "display flags follow the settings":
    let ed = ide.openMain()
    check ed.code.showIndentGuides and not ed.code.showWhitespace
    check ed.code.highlightCurrentLine and ed.code.highlightBrackets
    check ed.code.folding and ed.code.ensureTrailingNewline
    ide.settings.editorShowIndentGuides = false
    ide.settings.editorShowWhitespace = true
    ide.settings.editorHighlightCurrentLine = false
    ide.settings.editorHighlightBrackets = false
    ide.settings.editorCodeFolding = false
    ide.settings.editorEnsureTrailingNewline = false
    ide.applyEditorFont()
    check not ed.code.showIndentGuides and ed.code.showWhitespace
    check not ed.code.highlightCurrentLine and not ed.code.highlightBrackets
    check not ed.code.folding and not ed.code.ensureTrailingNewline
    let d = defaultSettings()
    ide.settings.editorShowIndentGuides = d.editorShowIndentGuides
    ide.settings.editorShowWhitespace = d.editorShowWhitespace
    ide.settings.editorHighlightCurrentLine = d.editorHighlightCurrentLine
    ide.settings.editorHighlightBrackets = d.editorHighlightBrackets
    ide.settings.editorCodeFolding = d.editorCodeFolding
    ide.settings.editorEnsureTrailingNewline = d.editorEnsureTrailingNewline
    ide.applyEditorFont()
    check ed.code.showIndentGuides and ed.code.folding

  test "Format Unit formats the code in one undo step":
    if not hasNimpretty:
      echo "  (nimpretty not installed: skipped)"
      skip()
    else:
      let ed = ide.openMain()
      let src = "proc  add( a:int , b : int ):int=\n  a+b\n\necho   add(1,2)\n"
      typeIn(ed, src)
      ed.code.caretPos = (3, 6)
      ide.settings.formatter = "nimpretty"
      let expected = formatNimSource(src, fkNimpretty, ide.settings.editorTabWidth)
      check expected.ok and expected.text != src
      ide.refreshActions()
      check ide.acts[aFormatUnit].enabled
      errors.setLen 0
      check formatNow()
      check errors.len == 0
      check ed.code.text == expected.text
      check ed.code.caretPos.line <= ed.code.lineCount - 1
      check ed.code.caretPos.col <= ed.code.lineAt(ed.code.caretPos.line).len
      check ed.modified
      # one undo brings the old text back
      check ed.code.undo()
      check ed.code.text == src
      check ed.code.redo()
      check ed.code.text == expected.text
      # formatting formatted code changes nothing
      check formatNow()
      check ed.code.text == expected.text

  test "Format Unit with no formatter says so":
    let ed = ide.openMain()
    let before = ed.code.text
    ide.settings.formatter = "none"
    errors.setLen 0
    check not formatNow()
    check errors.len == 1 and "No formatter" in errors[0]
    check ed.code.text == before
    ide.settings.formatter = "nimpretty"

  test "Format Unit refuses [RO] tabs":
    let ext = root / "outside.nim"
    let src = "proc  x( ) =  discard\n"
    writeFile(ext, src)
    let ro = ide.openExternalFile(ext)
    check ro != nil and ro.isExternal
    ide.refreshActions()
    check not ide.acts[aFormatUnit].enabled
    errors.setLen 0
    check not formatNow()
    check ro.code.text == src
    check readFile(ext) == src
    check ide.closeEditor(ro)

  test "format on save and check on save":
    let ed = ide.openMain()
    if hasNimpretty:
      let src = "proc  add( a:int , b : int ):int=\n  a+b\n\necho   add(1,2)\n"
      typeIn(ed, src)
      ide.settings.formatOnSave = true
      ide.settings.formatter = "nimpretty"
      check ide.trySave(ed)
      let expected = formatNimSource(src, fkNimpretty, ide.settings.editorTabWidth).text
      check readFile(ide.project.mainPath) == expected
      check ed.code.text == expected and not ed.modified
    # a formatter that fails never blocks the save
    ide.settings.formatOnSave = true
    ide.settings.formatter = "nph"
    typeIn(ed, ed.code.text & "\n# more\n")
    if findFormatterExe(fkNph).len == 0:
      check ide.trySave(ed)
      check "# more" in readFile(ide.project.mainPath)
    ide.settings.formatOnSave = false
    ide.settings.formatter = "nimpretty"
    # check on save: a modified save asks for a Syntax Check at the next idle
    check not ide.checkOnSavePending
    ide.settings.checkOnSave = true
    typeIn(ed, ed.code.text & "# again\n")
    check ide.trySave(ed)
    check ide.checkOnSavePending
    ide.checkOnSavePending = false
    check ide.trySave(ed)                   # nothing changed: no check
    check not ide.checkOnSavePending
    ide.settings.checkOnSave = false
    typeIn(ed, ed.code.text & "# off\n")
    check ide.trySave(ed)
    check not ide.checkOnSavePending
    check not ide.runCheckOnSave()

  when defined(posix):
    proc withFakeNph(secs: int, body: proc()) =
      ## `nph` on PATH that sleeps `secs` and then turns every "foo" into "bar".
      let dir = root / ("fakenph" & $secs)
      createDir dir
      writeFile(dir / "nph", "#!/bin/sh\nsleep " & $secs & "\nsed 's/foo/bar/g' \"$1\" > \"$1.tmp\" && mv \"$1.tmp\" \"$1\"\n")
      setFilePermissions(dir / "nph", {fpUserRead, fpUserWrite, fpUserExec})
      let oldPath = getEnv("PATH")
      putEnv("PATH", dir & ":" & oldPath)
      ide.settings.formatter = "nph"
      try: body()
      finally:
        putEnv("PATH", oldPath)
        ide.settings.formatter = "nimpretty"
        ide.settings.formatOnSave = false

    proc pumpFormat(maxSeconds = 60.0): int =
      ## Runs the UI until the format job delivered; returns how many times the UI ran.
      let t0 = epochTime()
      while formatJobRunning() and epochTime() - t0 < maxSeconds:
        Application.processMessages(20)
        inc result
      check not formatJobRunning()

    test "Format Unit with a slow formatter keeps the UI running and then applies":
      let ed = ide.openMain()
      typeIn(ed, "let foo = 1\n")
      withFakeNph(2, proc() =
        let t0 = epochTime()
        check ide.formatActiveUnit()
        check epochTime() - t0 < 1.5              # nph takes 2 s
        check formatJobRunning()
        check ed.code.text == "let foo = 1\n"          # nothing applied yet
        check not ide.formatActiveUnit()                # one job at a time
        check pumpFormat() > 20                         # the UI kept processing input
        check ed.code.text == "let bar = 1\n"
        check ed.code.undo() and ed.code.text == "let foo = 1\n")
      ed.code.text = ""

    test "a format result for text that changed meanwhile is dropped":
      let ed = ide.openMain()
      typeIn(ed, "let foo = 1\n")
      withFakeNph(1, proc() =
        check ide.formatActiveUnit()
        typeIn(ed, "let foo = 2 # typed while formatting\n")
        discard pumpFormat()
        check ed.code.text == "let foo = 2 # typed while formatting\n")
      ed.code.text = ""

    test "Save cancels a running Format Unit and writes the typed text":
      let ed = ide.openMain()
      typeIn(ed, "let foo = 1\n")
      withFakeNph(60, proc() =
        check ide.formatActiveUnit()
        let t0 = epochTime()
        check ide.trySave(ed)
        check epochTime() - t0 < 20
        check readFile(ide.project.mainPath) == "let foo = 1\n"   # complete, never half-written
        discard pumpFormat()
        check epochTime() - t0 < 30                     # the formatter was killed, not waited for
        check ed.code.text == "let foo = 1\n" and not ed.modified)
      ed.code.text = ""

    test "Format on Save is bounded and a timeout never blocks the save":
      let ed = ide.openMain()
      typeIn(ed, "let foo = 3\n")
      withFakeNph(61, proc() =
        ide.settings.formatOnSave = true
        let t0 = epochTime()
        check ide.trySave(ed)
        let spent = epochTime() - t0
        check spent < (SaveFormatTimeoutMs.float / 1000.0) + 20.0
        check readFile(ide.project.mainPath) == "let foo = 3\n")
      ed.code.text = ""

  test "check on save while a build is busy checks the latest saved version once idle":
    let ed = ide.openMain()
    check not lspReady()
    ide.settings.formatOnSave = false
    ide.settings.checkOnSave = true
    defer:
      ide.settings.checkOnSave = false
      ide.checkOnSavePending = false
    typeIn(ed, "echo \"clean\"\n")
    check ide.trySave(ed)
    ide.checkOnSavePending = false

    # Start a build; while busy, save an edit, then save a newer edit.
    check ide.compile()
    check ide.busy
    typeIn(ed, "let firstBusyErr: int = \"one\"\n")
    check ide.trySave(ed)
    check ide.checkOnSavePending
    check not ide.runCheckOnSave()          # still busy: must not drop pending check
    check ide.checkOnSavePending
    typeIn(ed, "echo \"ok\"\nlet latestBusyErr: int = \"two\"\n")
    check ide.trySave(ed)
    check ide.checkOnSavePending

    # Once the build ends, idle runs Syntax Check on the latest saved version.
    var sawChecking = false
    for _ in 0 ..< 6000:
      if ide.buildPhase == bpChecking: sawChecking = true
      Application.processMessages(20)
      if ide.buildPhase == bpChecking: sawChecking = true
      if not ide.busy and not ide.checkOnSavePending:
        Application.processMessages(0)
        if ide.buildPhase == bpChecking: sawChecking = true
        if not ide.busy and not ide.checkOnSavePending: break
    check sawChecking
    check not ide.busy and not ide.checkOnSavePending
    check ide.messages.errorCount >= 1
    check ide.messages.msgs.anyIt(it.kind == MessageKind.mkError and it.line == 2)
    check not ide.messages.msgs.anyIt(it.kind == MessageKind.mkError and it.line == 1)
    var notes: seq[string]
    for i in 0 ..< ide.messages.list.items.count:
      if ide.messages.list.items[i].tag < 0: notes.add ide.messages.list.items[i].caption
    check notes.anyIt("Syntax check found" in it)

    # Fixing the error and saving while another build is busy checks the clean version once idle.
    check ide.compile()
    check ide.busy
    typeIn(ed, "echo \"clean again\"\n")
    check ide.trySave(ed)
    check ide.checkOnSavePending
    sawChecking = false
    for _ in 0 ..< 6000:
      if ide.buildPhase == bpChecking: sawChecking = true
      Application.processMessages(20)
      if ide.buildPhase == bpChecking: sawChecking = true
      if not ide.busy and not ide.checkOnSavePending:
        Application.processMessages(0)
        if ide.buildPhase == bpChecking: sawChecking = true
        if not ide.busy and not ide.checkOnSavePending: break
    check sawChecking
    check not ide.busy and not ide.checkOnSavePending
    check ide.messages.errorCount == 0
    notes.setLen 0
    for i in 0 ..< ide.messages.list.items.count:
      if ide.messages.list.items[i].tag < 0: notes.add ide.messages.list.items[i].caption
    check notes.anyIt("Syntax check passed" in it)

  test "the editorOptions hook updates the settings and the open editors at once":
    let ed = ide.openMain()
    var seen: EditorOptions
    ide.askEditorOptions = proc(o: var EditorOptions): bool =
      seen = o
      o.showWhitespace = true
      o.codeFolding = false
      o.ensureTrailingNewline = false
      o.colorScheme = "Dracula"
      o.tokenOverrides["keyword"] = TokenOverride(color: "#abcdef", hasItalic: true, italic: true)
      o.tokenOverrides["bogus"] = TokenOverride(color: "#000000")
      o.autoCompleteDelayMs = 99999
      o.lspTimeoutMs = 5
      o.nimPath = "  "
      o.styleCheck = true
      o.checkOnSave = true
      o.formatter = "NPH"
      o.formatOnSave = true
      true
    check ide.editorOptions()
    # the dialog starts with what the settings have
    check seen.colorScheme == "default" and seen.formatter == "nimpretty"
    check seen.showIndentGuides and not seen.showWhitespace and seen.lspEnabled
    check seen.nimPath == "nim" and seen.fontSize == DefaultFontSize
    let s = ide.settings
    check s.editorShowWhitespace and not s.editorCodeFolding and not s.editorEnsureTrailingNewline
    check s.colorScheme == "dracula"
    check s.tokenOverrides.len == 1 and s.tokenOverrides["keyword"].color == "#abcdef"
    check s.autoCompleteDelayMs == MaxAutoCompleteDelayMs and s.lspTimeoutMs == MinLspTimeoutMs
    check s.nimPath == "nim"
    check s.styleCheck and s.checkOnSave and s.formatter == "nph" and s.formatOnSave
    # applied to the open editor at once
    check ed.code.showWhitespace and not ed.code.folding and not ed.code.ensureTrailingNewline
    check ed.code.hasCustomSyntaxStyles and not ed.code.parentColor
    check ed.code.color == findScheme("dracula").background
    check ed.code.syntaxStyles.table[tkKeyword].color == hex"#abcdef"
    check fsItalic in ed.code.syntaxStyles.table[tkKeyword].style
    # and written to settings.json
    check loadSettings(settingsFile) == ide.settings
    # cancel changes nothing
    ide.askEditorOptions = proc(o: var EditorOptions): bool =
      o.colorScheme = "monokai"
      false
    check not ide.editorOptions()
    check ide.settings.colorScheme == "dracula"
    # Reset Defaults in the dialog gives a fresh install's options
    ide.askEditorOptions = proc(o: var EditorOptions): bool =
      o = defaultEditorOptions()
      true
    check ide.editorOptions()
    var fresh = defaultSettings()
    let now = ide.settings
    check now.colorScheme == fresh.colorScheme and now.tokenOverrides.len == 0
    check now.formatter == fresh.formatter and not now.styleCheck and not now.formatOnSave
    check now.editorShowIndentGuides and not now.editorShowWhitespace and now.lspEnabled
    check not ed.code.hasCustomSyntaxStyles and ed.code.parentColor

  when defined(nimradNoAi):
    static:
      doAssert not compiles(ide.ai)
      doAssert not compiles(defaultEditorOptions().aiEnabled)
      doAssert not compiles(default(OptionsDialog).aiEnabled)
  else:
    test "AI requires confirmation and disabling cancels outstanding work":
      check not ide.ai.enabled()
      ide.askEditorOptions = proc(o: var EditorOptions): bool =
        o.aiEnabled = true
        result = false
      check not ide.editorOptions()
      check not ide.ai.enabled()
      ide.askEditorOptions = proc(o: var EditorOptions): bool =
        o.aiEnabled = true
        result = true
      check ide.editorOptions()
      check loadSettings(settingsFile).aiEnabled
      check ide.ai.enabled() and not ide.ai.active()
      let id = ide.ai.start(AgentRequest(prompt: "test"))
      check ide.ai.active()
      ide.askEditorOptions = proc(o: var EditorOptions): bool =
        check o.aiEnabled
        o = defaultEditorOptions()
        result = true
      check ide.editorOptions()
      check not ide.ai.enabled() and not ide.ai.active()
      check not ide.ai.deliver(AgentEvent(id: id, kind: aeCompleted))
      check not loadSettings(settingsFile).aiEnabled

  test "the privacy options reach the panels and the settings":
    ide.askEditorOptions = proc(o: var EditorOptions): bool =
      check o.recordTerminalHistory and o.recordClipboardHistory
      o.recordTerminalHistory = false
      o.recordClipboardHistory = false
      o.clipboardMaxBytes = 8 * 1024
      true
    check ide.editorOptions()
    check not ide.settings.recordTerminalHistory and not ide.settings.recordClipboardHistory
    check not ide.terminal.recording and not ide.clipboard.recording
    check ide.clipboard.maxBytes == 8 * 1024
    check not loadSettings(settingsFile).recordTerminalHistory
    ide.askEditorOptions = proc(o: var EditorOptions): bool =
      check not o.recordTerminalHistory
      o = defaultEditorOptions()
      true
    check ide.editorOptions()
    check ide.terminal.recording and ide.clipboard.recording

  test "the recovery and history options reach the settings, clamped":
    ide.askEditorOptions = proc(o: var EditorOptions): bool =
      check o.recoveryEnabled and o.historyEnabled and o.historyMaxVersions == 50
      o.recoveryEnabled = false
      o.historyEnabled = false
      o.historyMaxVersions = 0
      o.historyMaxDays = 7
      o.historyMaxMB = 100_000
      true
    check ide.editorOptions()
    let s = ide.settings
    check not s.recoveryEnabled and not s.historyEnabled
    check s.historyMaxVersions == MinHistoryMaxVersions and s.historyMaxDays == 7
    check s.historyMaxMB == MaxHistoryMaxMB
    check not loadSettings(settingsFile).recoveryEnabled
    # the dialog's page: values in and out, Clear History only with a project
    var o = ide.currentEditorOptions()
    o.historyMaxVersions = 12
    let d = newOptionsDialog(o)
    check not d.recovery.checked and not d.history.checked
    check d.historyVersions.value == 12 and d.historyDays.value == 7
    check not d.clearHistory.enabled
    d.recovery.checked = true
    d.historyDays.value = 60
    let back = d.collect()
    check back.recoveryEnabled and not back.historyEnabled and back.historyMaxDays == 60
    d.resetDefaults.onClick(d.resetDefaults)
    check d.recovery.checked and d.history.checked and d.historyVersions.value == 50
    d.form.free()
    var cleared = 0
    let d2 = newOptionsDialog(o, proc(): string =
      inc cleared
      "done")
    check d2.clearHistory.enabled and d2.onClearHistory() == "done" and cleared == 1
    d2.form.free()
    ide.askEditorOptions = proc(o: var EditorOptions): bool =
      o = defaultEditorOptions()
      true
    check ide.editorOptions()
    check ide.settings.recoveryEnabled and ide.settings.historyEnabled

  test "every field of the dialogs has a label that names it":
    proc unnamed(f: Form): seq[string] =
      ## The text fields and combo boxes no label points at.
      var named: seq[Control]
      proc walk(c: Control, visit: proc(c: Control)) =
        visit(c)
        if c of Container and not (c of ComboBox):
          for ch in Container(c).children: walk(ch, visit)
      walk(f, proc(c: Control) =
        if c of Label and Label(c).focusControl != nil: named.add Label(c).focusControl)
      var missing: seq[string]
      walk(f, proc(c: Control) =
        if (c of Edit or c of ComboBox) and c notin named:
          missing.add f.caption & " at " & $c.left & ", " & $c.top)
      if named.len == 0: missing.add f.caption & ": no labels"
      missing
    let d = newOptionsDialog(ide.currentEditorOptions())
    check unnamed(d.form) == newSeq[string]()
    d.form.free()
    let b = newBuildProfilesDialog(ide.project, ide.project.profiles,
                                   ide.project.activeProfileId)
    check unnamed(b.form) == newSeq[string]()
    b.form.free()
    let host = newForm()
    let anchors = newAnchorEditorDialog(host, newButton(host, "B"), defaultAnchorSpec())
    check unnamed(anchors.form) == newSeq[string]()
    anchors.form.free()
    host.free()
    # these are built when they are shown
    var shown = 0
    var missing: seq[string]
    proc whileShown(run: proc()) =
      Application.queue(proc() {.closure, gcsafe.} =
        {.cast(gcsafe).}:
          let f = modalForm()
          if f != nil:
            inc shown
            missing.add unnamed(f)
            f.modalResult = mrCancel)
      run()
    var o = FindOptions()
    var text = "x"
    whileShown(proc() = discard askFindInFilesDefault(o))
    whileShown(proc() = discard askReplaceInFilesDefault(o, text))
    whileShown(proc() = discard askRenameDefault("old", text))
    whileShown(proc() = ide.showProjectOptions())
    check shown == 4 and missing == newSeq[string]()

  test "Find in Files has no OK without a text":
    proc search(replacing: bool, typed: string): tuple[before, after: bool] =
      var seen: tuple[before, after: bool] = (true, true)
      let state = addr seen
      Application.queue(proc() {.closure, gcsafe.} =
        {.cast(gcsafe).}:
          let f = modalForm()
          var ok: Button
          var text: Edit
          for c in f.children:
            if c of Button and c.caption == "OK": ok = Button(c)
            elif c of Edit and text == nil: text = Edit(c)
          state.before = ok.enabled
          text.text = typed
          state.after = ok.enabled
          f.modalResult = mrCancel)
      var o = FindOptions()
      var other = ""
      if replacing: discard askReplaceInFilesDefault(o, other)
      else: discard askFindInFilesDefault(o)
      seen
    for replacing in [false, true]:
      check search(replacing, "name") == (false, true)
      check search(replacing, "") == (false, false)

  test "styleCheck goes into the build options":
    ide.settings.styleCheck = true
    let on = ide.currentBuildOptions()
    check on.styleCheck
    check "--styleCheck:hint" in compileArgs(ide.project, on)
    ide.settings.styleCheck = false
    let off = ide.currentBuildOptions()
    check not off.styleCheck
    check "--styleCheck:hint" notin compileArgs(ide.project, off)

  test "the Options dialog: its pages, a live preview, Reset Defaults":
    var o = ide.currentEditorOptions()
    o.colorScheme = "one-dark"
    let d = newOptionsDialog(o)
    check d.pages.pageCount == (when defined(nimradNoAi): 6 else: 7)
    check d.scheme.items.count == builtinSchemes().len and builtinSchemes().len == 14
    check d.tokens.items.count == EditableTokenKinds.len
    check d.preview.readOnly and d.preview.highlighter != nil
    check d.selectedScheme == "one-dark"
    check d.preview.color == findScheme("one-dark").background
    # another scheme: the preview follows at once
    d.scheme.itemIndex = builtinSchemes().len - 1
    d.refreshPreview()
    let last = builtinSchemes()[^1]
    check d.selectedScheme == last.id
    check d.preview.syntaxStyles.table[tkKeyword] == last.styles.table[tkKeyword]
    # a token's color, bold and italic
    d.tokens.itemIndex = EditableTokenKinds.find(tkString)
    d.tokenColor.text = "#ff0000"
    check d.overrides["string"].color == "#ff0000"
    check d.preview.syntaxStyles.table[tkString].color == hex"#ff0000"
    d.tokenBold.checked = true
    check d.overrides["string"].hasBold and d.overrides["string"].bold
    check fsBold in d.preview.syntaxStyles.table[tkString].style
    check d.resetToken.enabled
    d.resetToken.onClick(d.resetToken)
    check not d.overrides.hasKey("string")
    check d.preview.syntaxStyles.table[tkString] == last.styles.table[tkString]
    # what OK gives
    d.formatter.itemIndex = 1
    d.styleCheck.checked = true
    check d.recordTerminal.checked and d.recordClipboard.checked
    when not defined(nimradNoAi):
      check not d.aiEnabled.checked
      d.aiEnabled.checked = true
      check d.collect().aiEnabled
    d.recordTerminal.checked = false
    check d.clipLimit.value == DefaultClipboardMaxBytes div 1024
    d.clipLimit.value = 128
    let got = d.collect()
    check not got.recordTerminalHistory and got.recordClipboardHistory
    check got.clipboardMaxBytes == 128 * 1024
    check got.colorScheme == last.id and got.formatter == "nph" and got.styleCheck
    check got.fontSize == o.fontSize and got.tabWidth == o.tabWidth
    # Reset Defaults
    d.resetDefaults.onClick(d.resetDefaults)
    let back = d.collect()
    check back.colorScheme == "default" and back.formatter == "nimpretty" and not back.styleCheck
    check back.fontSize == DefaultFontSize and back.lspEnabled and back.nimPath == "nim"
    when not defined(nimradNoAi): check not back.aiEnabled
    check back.recordTerminalHistory and back.recordClipboardHistory
    check back.clipboardMaxBytes == DefaultClipboardMaxBytes
    check not d.preview.hasCustomSyntaxStyles
    d.form.free()

  test "cleanup":
    check ide.closeAllEditors()
    check errors.len == 0

shutdownBuilder()
removeDir root
