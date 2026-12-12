## Terminal history: move-to-newest, trimming, per-project files, removal, clear.
import std/[unittest, os]
import nimvcl
import ide/terminalpanel

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

Application.init()
let host = newForm(nil, 700, 400)
host.show()
let term = newTerminalPanel(host)
let dir = getTempDir() / "nimrad_thist_" & $getCurrentProcessId()
removeDir dir
term.historyDir = dir
term.setHistoryProject("")
host.syncMetrics()

proc rows(): seq[string] =
  for s in term.historyList.items: result.add s

suite "Terminal history":
  test "running a known command moves it to the newest place":
    for c in ["echo a", "echo b", "echo c", "echo a"]: term.recordHistory c
    check term.history == @["echo b", "echo c", "echo a"]
    check rows() == @["echo a", "echo c", "echo b"]   # newest first

  test "MaxHistory trims the oldest":
    term.clearHistory()
    for i in 1 .. MaxHistory + 5: term.recordHistory "cmd" & $i
    check term.history.len == MaxHistory
    check term.history[0] == "cmd6"
    check term.history[^1] == "cmd" & $(MaxHistory + 5)

  test "save and load round trip per project":
    term.clearHistory()
    let projA = dir / "projA"
    let projB = dir / "projB"
    createDir projA
    createDir projB
    term.setHistoryProject(projA)
    term.recordHistory "one"
    term.recordHistory "two"
    term.setHistoryProject(projB)
    check term.history.len == 0
    term.recordHistory "other"
    term.setHistoryProject(projA)
    check term.history == @["one", "two"]
    check readFile(historyFilePath(dir, projA)) == "one\ntwo\n"
    term.setHistoryProject(projB)
    check term.history == @["other"]
    term.setHistoryProject("")
    check term.history.len == 0

  test "removal and clear are saved":
    let proj = dir / "projA"
    term.setHistoryProject(proj)
    term.removeHistory(0)
    check term.history == @["two"]
    term.removeHistory(5)            # out of range: ignored
    check term.history == @["two"]
    term.setHistoryProject(proj)
    check term.history == @["two"]
    term.clearHistory()
    term.setHistoryProject(proj)
    check term.history.len == 0

  test "commands with line breaks are not saved":
    let proj = dir / "projB"
    term.setHistoryProject(proj)
    term.clearHistory()
    term.recordHistory "ok"
    term.recordHistory "bad\nline"
    term.recordHistory "also\rbad"
    term.setHistoryProject(proj)
    check term.history == @["ok"]

  test "an unwritable history dir is ignored":
    writeFile(dir / "afile", "x")
    term.historyDir = dir / "afile" / "sub"
    term.recordHistory "still works"
    check term.history[^1] == "still works"
    term.historyDir = dir

  test "the History button shows the count":
    term.setHistoryProject("")
    term.clearHistory()
    check term.historyBtn.caption == "History"
    term.recordHistory "a"
    term.recordHistory "b"
    check term.historyBtn.caption == "History (2)"
    term.removeHistory(0)
    check term.historyBtn.caption == "History (1)"
    term.recordHistory "c"
    term.setHistoryProject(dir / "nothing-saved")
    check term.historyBtn.caption == "History"
    term.setHistoryProject("")
    term.clearHistory()
    check term.historyBtn.caption == "History"

  test "list visibility toggle and up/down walking":
    var toggled: seq[bool]
    term.onHistoryToggle = proc(v: bool) = toggled.add v
    check term.historyVisible
    term.historyBtn.onClick(term.historyBtn)
    check not term.historyVisible
    term.toggleHistory()
    check term.historyVisible
    check toggled == @[false, true]
    term.setHistoryProject("")
    term.clearHistory()
    for c in ["x1", "x2", "x3"]: term.recordHistory c
    term.historyPrev(); check term.cmdEdit.text == "x3"
    term.historyPrev(); check term.cmdEdit.text == "x2"
    term.historyNext(); check term.cmdEdit.text == "x3"

term.shutdown()
removeDir dir
