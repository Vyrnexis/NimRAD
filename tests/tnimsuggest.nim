## The on-demand nimsuggest fallback (`ide/nimsuggest`): the pure wire-format
## parsing, the process lifecycle against a compiled fake (`fakesuggest.nim`:
## answers, timeouts, crashes, idle and memory stops, dirty files, `stopSuggest`)
## and the IDE commands that use it while the language server is not ready
## (Go to Definition into a project unit and an external read-only file,
## Parameter Hints, Complete Code, and the stop on Close Project).
import std/[unittest, os, osproc, strutils, times]
when defined(posix): import std/posix
import ./waits
import nimvcl
import ide/[nimsuggest, mainform, session, project, uniteditor, codepicker]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

let root = expandFilename(getTempDir()) / ("nimrad-tnimsuggest-" & $getCurrentProcessId())
removeDir root
createDir root

# ------------------------------------------------------------ the fakes

let binDir = root / "bin"
createDir binDir
let answersExe = binDir / addFileExt("answers", ExeExt)
let silentExe = binDir / addFileExt("silent", ExeExt)
let crashesExe = binDir / addFileExt("crashes", ExeExt)
block buildFake:
  let src = currentSourcePath().parentDir / "fakesuggest.nim"
  let (output, code) = execCmdEx(quoteShellCommand([getCurrentCompilerExe(), "c",
    "--hints:off", "--warnings:off", "--nimcache:" & root / "cache",
    "-o:" & answersExe, src]))
  if code != 0:
    echo output
    quit "cannot build the fake nimsuggest", 1
  copyFileWithPermissions(answersExe, silentExe)
  copyFileWithPermissions(answersExe, crashesExe)

proc resetLogs() =
  for f in ["starts.log", "commands.log", "def-target.txt"]:
    discard tryRemoveFile(binDir / f)

proc logOf(name: string): string =
  try: readFile(binDir / name) except IOError: ""

proc starts(): int = logOf("starts.log").count("start ")

proc processGone(pid: int): bool =
  when defined(posix): kill(Pid(pid), 0) != 0
  else: true

proc dirtyFiles(): int =
  for _ in walkDir(suggestDirtyDir()): inc result

let projDir = root / "proj"
createDir projDir
let mainNim = projDir / "app.nim"
writeFile(mainNim, "import other\n\necho twice(2)\n")
let otherNim = projDir / "other.nim"
const otherText = "proc f() =\n  echo o.count\n  \n"
writeFile(otherNim, otherText)

proc fake(exe = answersExe): SuggestOptions =
  SuggestOptions(exe: exe, args: @["--path:/some/where", "-d:fakeDefine"])

# ---------------------------------------------------------------- parsing

suite "nimsuggest wire format":
  test "def line with a quoted doc":
    var it: SuggestItem
    check parseSuggestLine("def\tskProc\tstrutils.split\tproc (s: string, sep: char): seq[string]" &
      "\t/lib/strutils.nim\t12\t5\t\"Splits \\\"s\\\".\\nMore.\"\t100", it)
    check it.section == "def"
    check it.kind == "skProc"
    check it.name == "strutils.split"
    check it.file == "/lib/strutils.nim"
    check it.line == 12
    check it.col == 5
    check it.quality == 100
    check it.doc == "Splits \"s\".\nMore."
    check it.heading == "proc split(s: string, sep: char): seq[string]"

  test "sug line with the match kind, con line, CRLF":
    var it: SuggestItem
    check parseSuggestLine("sug\tskVar\tm.count\tint\t/a.nim\t3\t0\t\"\"\t90\tPrefix\r", it)
    check it.section == "sug" and it.doc == "" and it.quality == 90
    check it.heading == "var count: int"
    check parseSuggestLine("con\tskProc\tm.call\tproc (a: int)\t/a.nim\t1\t5\t\"\"\t100", it)
    check it.section == "con" and it.heading == "proc call(a: int)"

  test "Windows prompts are stripped":
    check stripPrompt("> ") == ""
    check stripPrompt("> > \r") == ""
    check stripPrompt("> def\tx") == "def\tx"
    var it: SuggestItem
    check parseSuggestLine("> def\tskType\tm.Window\tobject\t/w.nim\t7\t2\t\"\"\t100", it)
    check it.heading == "type Window = object"

  test "banner and broken lines are skipped":
    var it: SuggestItem
    check not parseSuggestLine("usage: sug|con|def|use|dus|chk|mod project file.nim", it)
    check not parseSuggestLine("type 'quit' to quit", it)
    check not parseSuggestLine("def\tskProc\tm.x\tproc ()\t/a.nim\tone\t5\t\"\"\t100", it)
    check not parseSuggestLine("def\tskProc\tm.x", it)
    check not parseSuggestLine("", it)
    let all = parseSuggestOutput("usage: x\ntype 'quit' to quit\r\n> sug\tskProc\tm.a\tproc ()" &
      "\t/a.nim\t1\t0\t\"\"\t100\r\nsug\tskProc\tm.b\tproc ()\t/a.nim\t2\t0\t\"\"\t100\n\n")
    check all.len == 2
    check shortName(all[0].name) == "a" and shortName(all[1].name) == "b"

  test "doc unquoting":
    check unquoteDoc("\"\"") == ""
    check unquoteDoc("\"a\\\"b\\x41\"") == "a\"bA"
    check unquoteDoc("plain") == "plain"
    check unquoteDoc("\"tab\\tend\\\\x\\q\\x4\"") == "tab\tend\\x\\q\\x4"

  test "command lines":
    check commandLine("def", "/a/b.nim", "", 3, 4) == "def \"/a/b.nim\":3:4"
    check commandLine("sug", "C:\\a.nim", "/t/0_a.nim", 1, 0) == "sug \"C:\\a.nim\";\"/t/0_a.nim\":1:0"
    expect ValueError: discard commandLine("def", "/a\"b.nim", "", 1, 1)

  test "use lines are accepted":
    var it: SuggestItem
    check parseSuggestLine("use\tskProc\tm.f\tproc (x: int)\t/a.nim\t9\t4\t\"\"\t100", it)
    check it.section == "use" and it.line == 9 and it.col == 4
    check parseSuggestLine("> use\tskProc\tm.f\tproc (x: int)\t/a.nim\t10\t2\t\"\"\t100\r", it)
    check it.section == "use" and it.line == 10 and it.col == 2
    check commandLine("use", "/a/b.nim", "", 3, 4) == "use \"/a/b.nim\":3:4"
    check parseSuggestOutput("use\tskProc\tm.f\tproc ()\t/a.nim\t1\t0\t\"\"\t100\n" &
      "use\tskProc\tm.f\tproc ()\t/b.nim\t2\t1\t\"\"\t100\n\n").len == 2

  test "blank statement lines":
    check blankStatementAt(otherText, 3, 2)
    check blankStatementAt(otherText, 3, 0)
    check not blankStatementAt(otherText, 2, 2)          # not blank
    check not blankStatementAt(otherText, 3, 5)          # past the line
    check not blankStatementAt("foo(\n  \n", 2, 2)       # inside brackets
    check not blankStatementAt("a,\n\n  \n", 3, 1)
    check blankStatementAt("\n  \n", 2, 2)               # nothing above
    check not blankStatementAt(otherText, 9, 0)
    check withPlaceholder(otherText, 3, 2) == "proc f() =\n  echo o.count\n  discard \n"

  test "resident memory of a process":
    check residentBytes(getCurrentProcessId()) > 0
    check residentBytes(0) == -1

# -------------------------------------------------------------- lifecycle

suite "nimsuggest process":
  setup:
    stopSuggest()
    resetLogs()

  test "def answers, the process stays for the next question":
    let r = askSuggestSync("def", mainNim, mainNim, 3, 5, opts = fake())
    check r.status == ssDone
    check r.items.len == 1
    check r.items[0].file == mainNim and r.items[0].line == 3 and r.items[0].col == 5
    check r.items[0].doc == "Finds \"it\".\nSecond line."
    let pid = suggestPid()
    check pid > 0
    let log = logOf("starts.log")
    check "--stdin --path:/some/where -d:fakeDefine " & mainNim in log
    check askSuggestSync("def", mainNim, otherNim, 1, 0, opts = fake()).status == ssDone
    check starts() == 1
    check suggestPid() == pid
    check "def \"" & otherNim & "\":1:0" in logOf("commands.log")

  test "another project or other options restart it":
    check askSuggestSync("def", mainNim, mainNim, 1, 0, opts = fake()).status == ssDone
    check askSuggestSync("def", otherNim, otherNim, 1, 0, opts = fake()).status == ssDone
    check starts() == 2
    var o = fake()
    o.args.add "-d:more"
    check askSuggestSync("def", otherNim, otherNim, 1, 0, opts = o).status == ssDone
    check starts() == 3

  test "unsaved text goes through a dirty file that is deleted after":
    let r = askSuggestSync("sug", mainNim, mainNim, 2, 3, dirtyText = "abc\nhello dirty\n",
                           opts = fake())
    check r.status == ssDone
    check r.items.len == 3
    check r.items[0].name == "fake.fakeAlpha"
    check r.items[2].name == "fake.lineText"
    check r.items[2].signature == "hello dirty"
    let log = logOf("commands.log")
    check ";\"" & suggestDirtyDir() in log
    check "dirty-exists=true" in log
    check dirtyFiles() == 0

  test "sug on a blank line after a dot expression asks after `discard `":
    let r = askSuggestSync("sug", mainNim, otherNim, 3, 2, opts = fake())
    check r.status == ssDone
    check r.items[2].signature == "  discard "
    check r.items[2].col == 2 + "discard ".len
    check "dirty-exists=true" in logOf("commands.log")
    check dirtyFiles() == 0
    # an ordinary position: no dirty file at all
    resetLogs()
    let plain = askSuggestSync("sug", mainNim, otherNim, 2, 8, opts = fake())
    check plain.items[2].signature == "  echo o.count"
    check "dirty-exists=false" in logOf("commands.log")

  test "con gives the signatures":
    let r = askSuggestSync("con", mainNim, mainNim, 3, 11, opts = fake())
    check r.status == ssDone
    check r.items.len == 2
    check r.items[0].heading == "proc call(a: int, b: string)"
    check r.items[1].heading == "proc call(s: string)"

  test "use gives every usage (with the unsaved text)":
    let r = askSuggestSync("use", mainNim, mainNim, 2, 3, dirtyText = "abc\nhello dirty\n",
                           opts = fake())
    check r.status == ssDone
    check r.items.len == 3
    for it in r.items: check it.section == "use"
    check r.items[0].line == 2 and r.items[0].col == 3
    check r.items[1].line == 3
    check r.items[2].signature == "hello dirty"
    let log = logOf("commands.log")
    check "use \"" & mainNim & "\";\"" & suggestDirtyDir() in log
    check "dirty-exists=true" in log
    check dirtyFiles() == 0

  test "a timeout stops the process and the next question starts a new one":
    var o = fake(silentExe)
    o.startMs = 300
    let t0 = epochTime()
    let r = askSuggestSync("def", mainNim, mainNim, 1, 0, opts = o)
    check r.status == ssTimeout
    check epochTime() - t0 < 20
    check "no answer" in r.message
    check suggestPid() == 0
    check askSuggestSync("def", mainNim, mainNim, 1, 0, opts = fake()).status == ssDone
    check starts() == 2

  when defined(posix):
    test "a process that never stops writing still times out":
      let chatty = binDir / "chatty.sh"
      writeFile(chatty, "#!/bin/sh\nwhile :; do echo 'chatter line'; done\n")
      setFilePermissions(chatty, {fpUserRead, fpUserWrite, fpUserExec})
      var o = fake(chatty)
      o.startMs = 300
      let t0 = epochTime()
      let r = askSuggestSync("def", mainNim, mainNim, 1, 0, opts = o)
      check r.status == ssTimeout
      check epochTime() - t0 < 20
      check suggestPid() == 0

  test "a crash is an error":
    let r = askSuggestSync("def", mainNim, mainNim, 1, 0, opts = fake(crashesExe))
    check r.status == ssError
    check "exited" in r.message
    check "SIGSEGV" in r.message
    check suggestPid() == 0

  test "a missing executable is an error":
    let r = askSuggestSync("def", mainNim, mainNim, 1, 0,
                           opts = SuggestOptions(exe: root / "no-such-nimsuggest"))
    check r.status == ssError

  test "too much memory after an answer stops it":
    var o = fake()
    o.maxMemory = 1
    check askSuggestSync("def", mainNim, mainNim, 1, 0, opts = o).status == ssDone
    check waitUntil(proc(): bool = suggestPid() == 0)

  test "idle shutdown":
    var o = fake()
    o.idleMs = 200
    check askSuggestSync("def", mainNim, mainNim, 1, 0, opts = o).status == ssDone
    let pid = suggestPid()
    check pid > 0
    check waitUntil(proc(): bool = suggestPid() == 0)
    check waitUntil(proc(): bool = processGone(pid))

  test "stopSuggest ends the process, removes the dirty folder, and allows new questions":
    check askSuggestSync("def", mainNim, mainNim, 1, 0, opts = fake()).status == ssDone
    let pid = suggestPid()
    check pid > 0
    createDir suggestDirtyDir()
    stopSuggest()
    check suggestPid() == 0
    check processGone(pid)
    check not dirExists(suggestDirtyDir())
    check askSuggestSync("def", mainNim, mainNim, 1, 0, opts = fake()).status == ssDone

  when defined(posix):
    test "unsaved text is not written through a link":
      stopSuggest()
      let victim = root / "victim-dir"
      createDir victim
      createSymlink(victim, suggestDirtyDir())
      check askSuggestSync("def", mainNim, mainNim, 1, 0, dirtyText = "secret", opts = fake()).status == ssError
      removeFile suggestDirtyDir()
      var n = 0
      for _ in walkDir(victim): inc n
      check n == 0

# ------------------------------------------------------- the IDE commands

Application.init()
let ide = newIdeForm(settingsFile = root / "settings.json")
ide.showWindow(1000, 700)
ide.askSave = proc(unitName: string): SaveChoice = scDiscard
var errors: seq[string]
ide.showError = proc(text: string) = errors.add text

let extDir = root / "lib"
createDir extDir
let extFile = extDir / "outside.nim"
writeFile(extFile, "## outside\nproc äb*(x: int): int =\n  x + 1\n")

suite "nimsuggest asynchronous API":
  setup:
    stopSuggest()
    resetLogs()

  test "answers arrive on the UI thread":
    var got: seq[SuggestItem]
    var done = false
    check suggestDefinition(mainNim, mainNim, 3, 5, "",
      proc(items: seq[SuggestItem]) =
        got = items
        done = true, fake())
    check waitUntil(proc(): bool = done)
    check got.len == 1 and got[0].line == 3

  test "a newer question of the same kind replaces the older one":
    var first, second = 0
    check suggestCompletion(mainNim, mainNim, 1, 0, "",
                            proc(items: seq[SuggestItem]) = (inc first), fake())
    check suggestCompletion(mainNim, mainNim, 2, 0, "",
                            proc(items: seq[SuggestItem]) = (inc second), fake())
    check waitUntil(proc(): bool = second == 1)
    pumpFor(0.3)
    check first == 0

  test "usages arrive on the UI thread, and do not disturb definition or completion":
    var usages, defs: seq[SuggestItem]
    var usageCalls, defCalls = 0
    check suggestUsages(mainNim, mainNim, 3, 5, "",
      proc(items: seq[SuggestItem]) =
        usages = items
        usageCalls += 1, fake())
    check suggestDefinition(mainNim, mainNim, 3, 5, "",
      proc(items: seq[SuggestItem]) =
        defs = items
        defCalls += 1, fake())
    check waitUntil(proc(): bool = usageCalls == 1 and defCalls == 1)
    check usages.len == 3 and usages[0].section == "use"
    check defs.len == 1 and defs[0].section == "def"

  test "a newer usages question replaces the older one":
    var first, second = 0
    check suggestUsages(mainNim, mainNim, 1, 0, "",
                        proc(items: seq[SuggestItem]) = (inc first), fake())
    check suggestUsages(mainNim, mainNim, 2, 0, "",
                        proc(items: seq[SuggestItem]) = (inc second), fake())
    check waitUntil(proc(): bool = second == 1)
    pumpFor(0.3)
    check first == 0

  test "answers still on their way after stopSuggest are dropped":
    var called = false
    var o = fake(silentExe)
    o.startMs = 5000
    check suggestContext(mainNim, mainNim, 1, 0, "",
                         proc(items: seq[SuggestItem]) = (called = true), o)
    check waitUntil(proc(): bool = suggestPid() > 0)
    stopSuggest()
    pumpFor(0.3)
    check not called
    check suggestPid() == 0

suite "IDE fallback while the language server is not ready":
  test "a project to work in":
    check ide.newApplication(root / "Proj", "Proj")
    check ide.project != nil
    check not lspReady()
    setSuggestDefaults(SuggestOptions())
    check not suggestAvailable()          # headless: never by itself
    setSuggestDefaults(SuggestOptions(exe: answersExe))
    check suggestAvailable()
    resetLogs()

  test "without nimsuggest Go to Definition says the server is not ready":
    setSuggestDefaults(SuggestOptions())
    let ed = ide.openUnit(ide.project.name)
    check ed != nil
    check not ide.gotoDefinition()
    check ide.status.panels[ord spMessage].text == "Language server is not ready"
    setSuggestDefaults(SuggestOptions(exe: answersExe))

  test "Go to Definition jumps into an external read-only file":
    let ed = ide.openUnit(ide.project.name)
    check ed != nil
    writeFile(binDir / "def-target.txt", extFile & "\t2\t8")   # after `äb` (bytes)
    check ide.gotoDefinition()
    check waitUntil(proc(): bool = ide.activeEditor != nil and ide.activeEditor.isExternal)
    let ext = ide.activeEditor
    check ext.unitName == "outside.nim [RO]"
    check ext.code.caretPos == (1, 8)
    # the options of the project were passed
    check "--path:" in logOf("starts.log")
    check ide.project.mainPath in logOf("starts.log")

  test "Go to Definition jumps into a project unit":
    let u = ide.project.units[0]
    let ed = ide.openUnit(ide.project.name)
    check ed != nil
    writeFile(binDir / "def-target.txt", ide.project.nimPathOf(u) & "\t3\t2")
    check ide.gotoDefinition()
    check waitUntil(proc(): bool = ide.activeEditor != nil and
                                   ide.activeEditor.unitName == u.name)
    check ide.activeEditor.code.caretPos == (2, 2)

  test "Parameter Hints ask nimsuggest (with the unsaved text)":
    let ed = ide.openUnit(ide.project.name)
    check ed != nil
    let c = ed.code
    let last = c.lineCount - 1
    let endCol = c.lineAt(last).len
    c.replaceRange((last, endCol), (last, endCol), "\ncall(")
    c.caretPos = (last + 1, 5)
    check ed.modified
    resetLogs()
    check ide.parameterHints()
    check waitUntil(proc(): bool = tipOpen() and tipKey() == "call")
    check "dirty-exists=true" in logOf("commands.log")
    hideTip()

  test "Complete Code asks nimsuggest and lists its names":
    let ed = ide.openUnit(ide.project.name)
    let c = ed.code
    let last = c.lineCount - 1
    c.replaceRange((last, 0), (last, c.lineAt(last).len), "fakeAl")
    c.caretPos = (last, 6)
    check ide.completeCode()
    check waitUntil(proc(): bool =
      for r in pickerRows():
        if r.startsWith("fakeAlpha"): return true
      false)
    closePicker()

  test "Close Project stops nimsuggest":
    check suggestPid() > 0
    let pid = suggestPid()
    check ide.closeProject()
    check suggestPid() == 0
    check processGone(pid)
    check errors.len == 0

stopSuggest()
removeDir root
