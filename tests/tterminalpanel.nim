## The Terminal panel: layout, running a real command, history, stop, shutdown.
import std/[unittest, os, strutils, times, sequtils]
import ./waits
import nimvcl
import headless
import ide/terminalpanel

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

Application.init()
let host = newForm(nil, 700, 400)
host.show()
let term = newTerminalPanel(host)
term.historyDir = getTempDir() / ("nimrad_tp_hist_" & $getCurrentProcessId())
term.workDir = proc(): string = getTempDir()
host.syncMetrics()

proc logText(): string = term.output.lines.text

when defined(windows):
  const longCmd = "ping -n 30 127.0.0.1"
else:
  const longCmd = "sleep 30"

suite "Terminal panel":
  test "construction and layout":
    check term.output != nil and term.cmdEdit != nil
    check term.runBtn.caption == "Run"
    check term.stopBtn.caption == "Stop"
    check term.clearBtn.caption == "Clear"
    check term.inputBar.align == alBottom
    check term.output.align == alClient
    check term.cmdEdit.align == alClient
    check term.output.readOnly
    check not term.isRunning
    check term.runBtn.enabled
    check not term.stopBtn.enabled

  test "empty commands are ignored":
    check not term.runCommand("   ")
    check term.history.len == 0

  test "runs a real command and reports its end":
    check term.runCommand("echo hello_nimrad")
    check term.isRunning
    check not term.runBtn.enabled
    check term.stopBtn.enabled
    check not term.cmdEdit.enabled
    # refused while running
    check not term.runCommand("echo second")
    check waitUntil(proc(): bool = not term.isRunning)
    let t = logText()
    check "> echo hello_nimrad" in t
    check "hello_nimrad" in t
    check "[done (0)]" in t
    check term.runBtn.enabled
    check term.cmdEdit.enabled
    check not term.stopBtn.enabled

  when defined(posix):
    test "Enter while draining submits only the unchanged command":
      for edit in [false, true]:
        require term.runCommand("true")
        term.cmdEdit.text = "echo after_drain"
        var k = keyEnter
        term.output.onTypeAheadKey(k, {})
        check k == Key(0)
        if edit: term.cmdEdit.text = "changed"
        check waitUntil(proc(): bool = not term.isRunning)
        if edit:
          check term.cmdEdit.text == "changed"
          check term.history[^1] == "true"
          term.cmdEdit.text = ""
        else:
          check term.cmdEdit.text == ""
          check term.history[^1] == "echo after_drain"

  test "Run and Enter share submitInput and isolate pending input per project":
    let root = getTempDir() / ("nimrad_tp_c1_" & $getCurrentProcessId())
    let projA = root / "projA"
    let projB = root / "projB"
    let hdir = root / "hist"
    createDir projA
    createDir projB
    # Stop changes the UI immediately. Join the reader before deleting its
    # working directory, which Windows locks while the child is exiting.
    let projectHost = newForm(nil, 700, 400)
    let term = newTerminalPanel(projectHost)
    defer:
      term.shutdown()
      projectHost.freeWindow()
      removeSmokeProjects(root)
    var activeDir = projA
    term.historyDir = hdir
    term.workDir = proc(): string = activeDir
    term.setHistoryProject(projA)
    check term.cwdLabel.caption == "in " & projA

    # Run button clears cmdEdit on success, just like Enter
    term.cmdEdit.text = "echo from_a"
    term.runBtn.onClick(term.runBtn)
    check term.cmdEdit.text == ""
    check waitUntil(proc(): bool = not term.isRunning)
    check "from_a" in term.output.lines.text

    # Switching to B after a successful Run in A leaves nothing to run on Enter
    activeDir = projB
    term.setHistoryProject(projB)
    check term.cwdLabel.caption == "in " & projB
    check term.cmdEdit.text == ""
    var enterKey = keyEnter
    term.cmdEdit.onKeyDown(term.cmdEdit, enterKey, {})
    check not term.isRunning

    # Refused submission keeps text in its originating project only
    activeDir = projA
    term.setHistoryProject(projA)
    check term.runCommand(longCmd)
    term.cmdEdit.text = "echo pending_a"
    check not term.submitInput()
    check term.cmdEdit.text == "echo pending_a"
    term.stop()
    activeDir = projB
    term.setHistoryProject(projB)
    check term.cmdEdit.text == ""
    check not term.submitInput()
    term.cmdEdit.text = "echo pending_b"
    activeDir = projA
    term.setHistoryProject(projA)
    check term.cmdEdit.text == "echo pending_a"
    activeDir = projB
    term.setHistoryProject(projB)
    check term.cmdEdit.text == "echo pending_b"
    term.cmdEdit.text = ""

  test "cd is remembered for the next commands":
    let base = getTempDir() / ("nimrad-cd-" & $getCurrentProcessId())
    createDir base / "sub dir"
    term.workDir = proc(): string = base
    check term.runCommand("cd 'sub dir'")
    check not term.isRunning                       # done by the panel, no shell
    check cmpPaths(term.currentDir, base / "sub dir") == 0
    check term.runCommand("pwd")
    check waitUntil(proc(): bool = not term.isRunning)
    # macOS: /var is /private/var, and the long temp path wraps at the screen width
    check expandFilename(base / "sub dir") in logText().replace("\n", "")
    check term.runCommand("cd ..")
    check cmpPaths(term.currentDir, base) == 0
    check term.runCommand("cd nope")
    check "[cd: no such folder: nope]" in logText()
    check cmpPaths(term.currentDir, base) == 0
    check term.runCommand("cd sub\\ dir && pwd")    # combined: left to the shell
    check term.isRunning
    check waitUntil(proc(): bool = not term.isRunning)
    check cmpPaths(term.currentDir, base) == 0
    check term.runCommand("cd 'sub dir'")
    check term.runCommand("cd")                    # back to the work folder
    check cmpPaths(term.currentDir, base) == 0
    term.setHistoryProject("")                     # another project resets it
    check term.cwd == ""
    term.workDir = nil
    removeDir base

  test "a failing command shows its exit code":
    check term.runCommand("exit 3")
    check waitUntil(proc(): bool = not term.isRunning)
    check "[exited 3]" in logText()

  test "history is recorded, deduped and walked with Up/Down":
    term.history.setLen 0
    for c in ["echo a", "echo a", "echo b"]:
      check term.runCommand(c)
      check waitUntil(proc(): bool = not term.isRunning)
    check term.history == @["echo a", "echo b"]
    term.cmdEdit.text = "draft"
    term.historyPrev()
    check term.cmdEdit.text == "echo b"
    term.historyPrev()
    check term.cmdEdit.text == "echo a"
    term.historyPrev()
    check term.cmdEdit.text == "echo a"
    term.historyNext()
    check term.cmdEdit.text == "echo b"
    term.historyNext()
    check term.cmdEdit.text == "draft"

  test "history is bounded":
    for i in 0 ..< MaxHistory + 5:
      check term.runCommand("echo n" & $i)
      check waitUntil(proc(): bool = not term.isRunning)
    check term.history.len == MaxHistory
    check term.history[^1] == "echo n" & $(MaxHistory + 4)

  test "a command with a leading space runs but is not recorded":
    check isPrivateCommand(" echo x") and not isPrivateCommand("echo x") and not isPrivateCommand("")
    let n = term.history.len
    let last = term.history[^1]
    check term.runCommand(" echo private_probe")
    check waitUntil(proc(): bool = not term.isRunning)
    check "private_probe" in logText()                # it ran
    check term.history.len == n and term.history[^1] == last
    check not term.history.anyIt("private_probe" in it)
    if fileExists(historyFilePath(term.historyDir, "")):
      check "private_probe" notin readFile(historyFilePath(term.historyDir, ""))
    check term.runCommand("echo public_probe")        # no space: recorded
    check waitUntil(proc(): bool = not term.isRunning)
    check term.history[^1] == "echo public_probe"

  test "clear empties the log":
    term.clear()
    check term.output.lines.count <= 1 and logText().strip.len == 0

  test "stop kills a running command":
    check term.runCommand(longCmd)
    check term.isRunning
    let t0 = epochTime()
    term.stop()
    check not term.isRunning
    check term.runBtn.enabled
    check not term.stopBtn.enabled
    check "[stopped]" in logText()
    # a new command works once the old reader is gone
    check term.runCommand("echo after_stop")
    check waitUntil(proc(): bool = not term.isRunning)
    check "after_stop" in logText()
    check epochTime() - t0 < 25

  test "context menu: Copy, Copy All, Stop Command, Clear Terminal":
    let pm = term.output.popupMenu
    check pm != nil
    check pm.items.count == 5
    check pm.items[0].caption == "&Copy"
    check pm.items[1].caption == "Copy &All"
    check pm.items[2].isSeparator
    check pm.items[3].caption == "&Stop Command"
    check pm.items[4].caption == "C&lear Terminal"
    term.clear()
    pm.onPopup(pm)
    check not pm.items[0].enabled
    check not pm.items[1].enabled
    check not pm.items[3].enabled
    check term.runCommand("echo menu_probe")
    pm.onPopup(pm)
    check pm.items[3].enabled                      # running
    check waitUntil(proc(): bool = not term.isRunning)
    pm.onPopup(pm)
    check not pm.items[3].enabled
    check pm.items[1].enabled
    check not pm.items[0].enabled                  # nothing selected
    term.output.select(0, 2)
    pm.onPopup(pm)
    check pm.items[0].enabled
    pm.items[0].click()
    check Application.clipboard == "> "
    pm.items[1].click()
    check Application.clipboard == logText()
    check "menu_probe" in Application.clipboard
    # Stop Command stops a running command
    check term.runCommand(longCmd)
    pm.onPopup(pm)
    check pm.items[3].enabled
    pm.items[3].click()
    check not term.isRunning
    check "[stopped]" in logText()
    pm.items[4].click()
    check logText().len == 0

  test "shutdown kills a running command and joins cleanly":
    check term.runCommand(longCmd)
    term.shutdown()
    check not term.isRunning
    term.shutdown()          # idempotent
    Application.processMessages(0)
when not defined(windows):
  suite "Terminal panel with a descendant holding the output":
    const orphanCmd = "echo parent_done; printf tail_no_newline; sleep 40 &"
    let host2 = newForm(nil, 700, 400)
    host2.show()
    let term = newTerminalPanel(host2)           # the first panel was shut down above
    term.historyDir = getTempDir() / ("nimrad_tp_hist2_" & $getCurrentProcessId())
    term.workDir = proc(): string = getTempDir()
    host2.syncMetrics()
    proc logText(): string = term.output.lines.text

    test "the command ends promptly and keeps the last partial line":
      let t0 = epochTime()
      check term.runCommand(orphanCmd)
      check waitUntil(proc(): bool = not term.isRunning)
      check epochTime() - t0 < 20
      let t = logText()
      check "parent_done" in t
      check "tail_no_newline" in t
      check "[done (0)]" in t

    test "the panel accepts another command afterwards":
      check term.runCommand("echo next_command")
      check waitUntil(proc(): bool = not term.isRunning)
      check "next_command" in logText()

    test "a long-running command still streams":
      check term.runCommand("echo first_chunk; sleep 5; echo second_chunk")
      check waitUntil(proc(): bool = "first_chunk" in logText())
      check term.isRunning
      check waitUntil(proc(): bool = not term.isRunning)
      check "second_chunk" in logText()

    test "stop and shutdown do not hang":
      check term.runCommand("sleep 40 & sleep 60")
      let t0 = epochTime()
      term.stop()
      check not term.isRunning
      check term.runCommand("echo after_stop2")
      check waitUntil(proc(): bool = not term.isRunning)
      check term.runCommand(orphanCmd)
      term.shutdown()
      check not term.isRunning
      check epochTime() - t0 < 30

removeDir term.historyDir
