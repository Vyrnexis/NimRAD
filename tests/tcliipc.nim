## `nimrad FILE` handed to a running window: the command line forms, and the
## server and client of `ide/cliipc` against a real window.

import std/[atomics, json, monotimes, nativesockets, net, os, strutils, times, unittest]
import nimvcl
import ide/[cliipc, fileio, ideeditors, ideform, mainform, project, projectcommands, session, uniteditor]
import waits

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

let root = canonicalPath(getTempDir()) / ("nimrad-cliipc-" & $getCurrentProcessId())
removeDir(root)
createDir(root / "work" / "sub")
createDir(root / "other")
createDir(root / "locks")
let work = root / "work"
let cli = root / "cli"
const text = "echo 1\necho 22\necho 333\n"
writeFile(work / "one.nim", text)
writeFile(work / "sub" / "two.nim", text)
writeFile(root / "other" / "far.nim", text)

Application.init()
let ide = newIdeForm(settingsFile = root / "settings.json")
ide.projectLockDir = root / "locks"
ide.lsp.autoStart = false
ide.showWindow(1000, 700)

type Call = object
  path, dir: string
  line, col: int

var
  answer: Atomic[int]     # 0 pending, 1 no, 2 yes
  client: Thread[Call]

proc ask(c: Call) {.thread.} =
  answer.store(1 + ord(askRunningWindow(c.path, c.line, c.col, "", c.dir)))

proc request(path: string, line = 0, col = 0): bool =
  ## What `nimrad` does, from another thread while the UI runs.
  answer.store(0)
  createThread(client, ask, Call(path: path, dir: cli, line: line, col: col))
  doAssert waitUntil(proc(): bool = answer.load != 0)
  joinThread(client)
  pumpFor(0.05)           # the opening follows the answer
  answer.load == 2

proc activeFile(): string =
  if ide.activeEditor == nil: "" else: ide.editorFilePath(ide.activeEditor)

proc caret(): (int, int) =
  let p = ide.activeEditor.code.caretPos
  (p.line + 1, p.col + 1)

proc info(): JsonNode = parseJson(readFile(cli / ($getCurrentProcessId() & ".json")))

proc connectRaw(): Socket =
  result = newSocket(buffered = false)
  result.connect("127.0.0.1", Port(info()["port"].getInt), 2000)

proc exchange(line: string): string =
  ## Sends `line` as it is and gives what comes back before the server closes.
  let s = connectRaw()
  defer: s.close()
  s.send(line)
  result = ""
  let deadline = getMonoTime() + initDuration(seconds = 10)
  var buf = default(array[256, char])
  while getMonoTime() < deadline:
    Application.processMessages(10)
    var fds = @[s.getFd]
    if selectRead(fds, 10) == 0: continue
    let n = s.recv(addr buf[0], buf.len)
    if n <= 0: return
    for i in 0 ..< n: result.add buf[i]

suite "command line":
  test "positions after a file name":
    check splitLocation("x.nim") == ("x.nim", 0, 0)
    check splitLocation("x.nim:12") == ("x.nim", 12, 1)
    check splitLocation("x.nim:12:5") == ("x.nim", 12, 5)
    check splitLocation("x.nim(12, 5)") == ("x.nim", 12, 5)
    check splitLocation("x.nim(12)") == ("x.nim", 12, 1)
    check splitLocation("x.nim:0:0") == ("x.nim", 1, 1)
    check splitLocation("x.nim:99999999999999999999").line == 999_999_999
    check splitLocation("C:\\a\\x.nim") == ("C:\\a\\x.nim", 0, 0)
    check splitLocation("C:\\a\\x.nim:12") == ("C:\\a\\x.nim", 12, 1)
    check splitLocation("C:\\a\\x.nim:12:5") == ("C:\\a\\x.nim", 12, 5)
    check splitLocation("C:12") == ("C:12", 0, 0)
    check splitLocation("x.nim:ab") == ("x.nim:ab", 0, 0)
    check splitLocation("x (copy).nim") == ("x (copy).nim", 0, 0)

  test "a file whose name has the colon wins":
    when defined(posix):
      let odd = root / "odd:3"
      writeFile(odd, "")
      check splitLocation(odd) == (odd, 0, 0)
      check splitLocation(odd & ":7") == (odd, 7, 1)

  test "target and problems":
    let f = work / "one.nim"
    check cliTarget(@[f & ":2:3"]) == (f, 2, 3)
    check cliTarget(@["--new-window", f & "(2, 3)"]) == (f, 2, 3)
    check cliTarget(@["--project", work]) == (work, 0, 0)
    check commandLineProblems(@[f & ":2:3", "--new-window", "--version"]).len == 0
    check commandLineProblems(@[work]).len == 0
    check commandLineProblems(@[root / "none.nim:3"]).len == 1
    check commandLineProblems(@[root / "none.nimproj"]).len == 1
    check commandLineProblems(@[root / "none"]).len == 1
    writeFile(root / "notes.txt", "")
    check commandLineProblems(@[root / "notes.txt"]).len == 1
    check commandLineProblems(@["--bogus"]).len == 1

suite "a running window":
  setup:
    startCliServer(ide, cli)

  test "the info file is private":
    check info()["pid"].getInt == getCurrentProcessId()
    check info()["token"].getStr.len == 64
    when defined(posix):
      check getFilePermissions(cli / ($getCurrentProcessId() & ".json")) ==
        {fpUserRead, fpUserWrite}
      check getFilePermissions(cli) == {fpUserRead, fpUserWrite, fpUserExec}

  test "a folder takes its files and itself":
    check not request(work / "one.nim")       # nothing open yet
    check ide.openFolder(work)
    check request(work / "sub" / "two.nim", 2, 6)
    check activeFile() == work / "sub" / "two.nim"
    check caret() == (2, 6)
    check request(work / "one.nim", 99, 99)
    check activeFile() == work / "one.nim"
    check request(work / "sub" / "two.nim")
    check activeFile() == work / "sub" / "two.nim" and caret() == (2, 6)
    check request(work)
    check request(work / ".")
    check not request(work / "sub")
    check not request(root / "other" / "far.nim")
    check not request(root / "other")
    check not request(work / "missing.nim")
    check ide.project.rootDir == work and activeFile() == work / "sub" / "two.nim"

  test "behind a dialog only the folder itself is taken":
    check ide.openFolder(work)
    check request(work / "one.nim")
    beginModalState()
    check not request(work / "sub" / "two.nim")
    check request(work)
    endModalState()
    check activeFile() == work / "one.nim"

  test "a project takes its units, main file and itself":
    let dir = root / "app"
    check ide.newApplication(dir, "app")
    let manifest = ide.project.filePath
    let unit = ide.project.nimPathOf(ide.project.units[0])
    writeFile(dir / "loose.nim", text)
    check request(manifest)
    check request(ide.project.mainPath, 1, 1)
    check activeFile() == ide.project.mainPath
    check request(unit)
    check activeFile() == unit
    check not request(dir / "loose.nim")
    check not request(dir)

  test "a wrong token gets nothing, bad input a no":
    check ide.openFolder(work)
    let token = info()["token"].getStr
    check exchange($(%*{"token": "x".repeat(64), "cmd": "open", "path": work}) & "\n") == ""
    check exchange($(%*{"cmd": "open", "path": work}) & "\n") == ""
    check exchange("not json\n") == "{\"ok\":false}\n"
    check exchange("[1]\n") == "{\"ok\":false}\n"
    check exchange($(%*{"token": token, "cmd": "run", "path": work}) & "\n") == "{\"ok\":false}\n"
    check exchange($(%*{"token": token, "cmd": "open", "path": "one.nim"}) & "\n") == "{\"ok\":false}\n"
    check exchange("a".repeat(17 * 1024)) == ""
    check exchange($(%*{"token": token, "cmd": "open", "path": work}) & "\n") == "{\"ok\":true}\n"

  test "a request the UI did not take in time never opens":
    check ide.openFolder(work)
    check request(work / "one.nim")
    answer.store(0)
    createThread(client, ask, Call(path: work / "sub" / "two.nim", dir: cli))
    joinThread(client)                      # the UI is not running meanwhile
    check answer.load == 1
    pumpFor(0.2)
    check activeFile() == work / "one.nim"

  test "a silent client does not hold up others for long, nor the exit":
    check ide.openFolder(work)
    let silent = connectRaw()
    let started = getMonoTime()
    shutdownCliServer()
    check getMonoTime() - started < initDuration(milliseconds = 1500)
    silent.close()
    check not fileExists(cli / ($getCurrentProcessId() & ".json"))
    shutdownCliServer()                     # twice is harmless

  test "files left by a crash are removed":
    let spare = newSocket()
    spare.bindAddr(Port(0), "127.0.0.1")
    let closed = spare.getLocalAddr()[1].int
    spare.close()
    let dead = cli / "999999999.json"
    let busy = cli / "busy.json"
    writeFile(dead, $(%*{"port": closed, "token": "t", "pid": 999_999_999}))
    writeFile(busy, $(%*{"port": closed, "token": "t", "pid": getCurrentProcessId()}))
    writeFile(cli / "junk.json", "{")
    check ide.openFolder(work)
    check request(work)                     # the others do not stop it
    removeFile(cli / ($getCurrentProcessId() & ".json"))
    check not request(work)
    check not fileExists(dead)
    check fileExists(busy)
    removeFile(busy)

  test "a program that has the port of a crashed window is not asked":
    when defined(linux):                    # elsewhere the start time is not known
      let other = newSocket()
      defer: other.close()
      other.bindAddr(Port(0), "127.0.0.1")
      other.listen()
      let old = cli / "old.json"
      # the process id is in use again, by one that started at another time
      writeFile(old, $(%*{"port": other.getLocalAddr()[1].int, "token": "t",
                          "pid": getCurrentProcessId(), "started": "1"}))
      shutdownCliServer()
      check not request(work)
      check not fileExists(old)
      var fds = @[other.getFd]
      check selectRead(fds, 50) == 0        # nobody connected

suite "starting with a position":
  test "startup puts the caret at the line and column":
    check ide.closeProject()
    ide.startup(defaultDir = root / "fallback", project = work / "one.nim", line = 3, col = 4)
    pumpFor(0.2)
    check activeFile() == work / "one.nim"
    check caret() == (3, 4)

shutdownCliServer()
doAssert ide.closeProject()      # Windows cannot delete its lock file while it is open
removeDir(root)
