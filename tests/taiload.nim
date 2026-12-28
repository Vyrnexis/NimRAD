## Sustained load through the full IDE: endless replies, long chats, large projects,
## repeated enable and disable cycles, and shutdowns in the middle of a request.
## It prints what it measured. The limits are far above that, because other tests run
## at the same time. Only a loopback server and stand-in programs are used.
when not defined(nimradNoAi) and defined(linux):
  import std/[algorithm, assertions, monotimes, os, osproc, strutils, tempfiles, times]
  from std/posix import getpid, SIGKILL, SIGTERM
  import nimvcl
  import ide/[aibackend, aicontext, aihistory, aiinline, aipanel, ideconfig, ideform, mainform,
              project, session, trustcmds]
  import fakeprovider

  when defined(checkAiTrust):
    static: doAssert not defined(nimradTrustAll)

  const
    Marker = "NIMRAD_LOAD_TEST"
    Claude = """#!/bin/sh
read -r line
echo '{"type":"control_response","response":{"subtype":"success","request_id":"nimrad","response":{"account":{"subscriptionType":"Claude Pro","apiProvider":"firstParty"},"models":[{"value":"light","displayName":"Light"}]}}}'
read -r line || exit 0
echo '{"type":"system","subtype":"init","session_id":"s-1","tools":[]}'
echo '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"started"}}}'
read -r line
"""

  func ms(d: Duration): float = d.inMicroseconds.float / 1000

  proc rss(): int =
    ## KiB.
    result = 0
    for line in readFile("/proc/self/status").splitLines():
      if line.startsWith("VmRSS:"): return parseInt(line.splitWhitespace()[1])

  proc entries(dir: string): int =
    result = 0
    for _ in walkDir(dir): inc result

  proc marked(id: string): seq[string] =
    ## Every process that inherited this run's marker, wherever it was reparented.
    result = @[]
    for dir in walkDirs("/proc/[0-9]*"):
      let pid = dir.extractFilename()
      if pid == $getCurrentProcessId(): continue
      try:
        if (Marker & "=" & id) in readFile(dir / "environ").split('\0'):
          result.add(pid & " " & readFile(dir / "cmdline").replace('\0', ' '))
      except IOError, OSError: discard

  type Desk = object
    root, prefs, folder: string
    ide: IdeForm

  var samples: seq[float] = @[]

  proc step() =
    let start = getMonoTime()
    Application.processMessages(0)
    samples.add(ms(getMonoTime() - start))
    sleep(1)

  proc report(name: string) =
    samples.sort()
    var total = 0.0
    for s in samples: total += s
    echo name, ": pump median ", samples[samples.len div 2].formatFloat(ffDecimal, 2),
      " p99 ", samples[samples.len * 99 div 100].formatFloat(ffDecimal, 2),
      " max ", samples[^1].formatFloat(ffDecimal, 2), " ms, UI busy ",
      total.formatFloat(ffDecimal, 0), " ms in ", samples.len, " pumps, RSS ", rss(), " KiB"
    samples.setLen(0)

  proc open(root: string): Desk =
    result = Desk(root: root, prefs: root / "prefs" / "settings.json", folder: root / "Demo")
    createDir(root / "bin")
    createDir(root / "prefs")
    writeFile(root / "bin" / "claude", Claude)
    setFilePermissions(root / "bin" / "claude", {fpUserRead, fpUserWrite, fpUserExec})
    putEnv("PATH", root / "bin" & PathSep & "/usr/bin" & PathSep & "/bin")
    var settings = defaultSettings()
    settings.lspEnabled = false
    settings.aiEnabled = true
    doAssert settings.saveSettings(result.prefs)
    Application.init()
    let ide = newIdeForm(settingsFile = result.prefs)
    result.ide = ide
    ide.trustUnknown = false
    ide.showWindow(1000, 700)
    if dirExists(result.folder): doAssert ide.openProject(result.folder / "Demo.nimproj")
    else: doAssert ide.newApplication(result.folder, "Demo")
    ide.trustFolder(result.folder)
    ide.applyPrivacy()
    ide.askAgentLaunch = proc(details: string): bool = true

  proc connect(ide: IdeForm, base: string) =
    ide.chatItem.click()
    ide.chat.provider.itemIndex = 1
    ide.chat.provider.onSelect(ide.chat.provider)
    ide.chat.apiUrl.text = base
    ide.chat.requestRefresh()
    let deadline = getMonoTime() + initDuration(seconds = 30)
    while ide.chatJob != nil:
      doAssert getMonoTime() < deadline
      step()
    doAssert ide.chat.ready(), ide.chat.statusLabel.caption
    samples.setLen(0)

  proc send(ide: IdeForm, prompt: string) =
    ide.chat.composer.text = prompt
    ide.chat.submitPrompt()
    doAssert ide.chatJob != nil, ide.chat.statusLabel.caption

  proc finish(ide: IdeForm, seconds = 60) =
    let deadline = getMonoTime() + initDuration(seconds = seconds)
    while ide.chatJob != nil or ide.chat.localJob != nil:
      doAssert getMonoTime() < deadline, ide.chat.statusLabel.caption
      step()

  proc sustained(ide: IdeForm, server: FakeProvider) =
    ## A reply that never ends is cut at the response limit with bounded memory.
    ide.connect(server.base("sustained"))
    ide.chat.conversation.private = true
    let before = rss()
    let start = getMonoTime()
    ide.send("go on forever")
    ide.finish(240)
    echo "4 MiB reply shown after ", ms(getMonoTime() - start).int, " ms, RSS grew ", rss() - before, " KiB"
    report("sustained reply")
    doAssert "4 MiB" in ide.chat.statusLabel.caption, ide.chat.statusLabel.caption
    doAssert ide.chat.transcriptText().len <= MaxTranscriptBytes
    # Stop in the middle of the flood.
    var stops: seq[float] = @[]
    for i in 0..<10:
      ide.chat.clearBtn.onClick(ide.chat.clearBtn)
      ide.send("again")
      while ide.chat.transcriptText().len < 2000: step()
      let at = getMonoTime()
      ide.chat.stopBtn.onClick(ide.chat.stopBtn)
      stops.add(ms(getMonoTime() - at))
      doAssert ide.chatJob == nil and ide.chatTimer == nil
    stops.sort()
    echo "stop during a flood: median ", stops[5], " max ", stops[^1], " ms"
    doAssert stops[5] < 1000
    samples.setLen(0)

  proc longChat(ide: IdeForm) =
    ## Hundreds of turns stay bounded, and adding one to them stays cheap.
    let chat = ide.chat
    let before = rss()
    let turn = "Some **bold** text with `code`.\n\n" & "- a point in a list\n".repeat(20) &
      "\n```nim\n" & "let answer = compute(41) + 1\n".repeat(30) & "```\n"
    var first, last = 0.0
    for i in 1..600:
      let start = getMonoTime()
      chat.appendMessage("You", "Question " & $i)
      chat.appendMessage("Assistant", turn)
      Application.processMessages(0)
      let took = ms(getMonoTime() - start)
      if i in 11..20: first += took / 10
      if i > 590: last += took / 10
    echo "long chat: turn 11-20 ", first, " ms each, turn 591-600 ", last, " ms each, RSS grew ",
      rss() - before, " KiB"
    doAssert chat.transcriptText().len <= MaxTranscriptBytes
    chat.clearBtn.onClick(chat.clearBtn)

  proc cycles(ide: IdeForm, server: FakeProvider) =
    ## Nothing is left behind when AI is turned off during a request, again and again.
    proc set(on: bool) =
      ide.settings.aiEnabled = on
      ide.applyPrivacy()
      ide.saveSettings()
    var threads, files, memory = 0
    var slowest = 0.0
    for i in 1..60:
      ide.connect(server.base("sustained"))
      ide.send("work")
      while ide.chat.transcriptText().len < 500: step()
      let start = getMonoTime()
      set(false)
      slowest = max(slowest, ms(getMonoTime() - start))
      doAssert ide.chat == nil and ide.chatJob == nil and ide.chatTimer == nil and ide.inlineIdle()
      Application.processMessages(0)
      if i == 20:
        threads = entries("/proc/self/task")
        files = entries("/proc/self/fd")
        memory = rss()
      set(true)
      Application.processMessages(0)
    set(false)
    echo "60 cycles: slowest disable ", slowest, " ms, threads ", threads, " -> ",
      entries("/proc/self/task"), ", files ", files, " -> ", entries("/proc/self/fd"),
      ", RSS after 20 ", memory, " after 60 ", rss(), " KiB"
    doAssert entries("/proc/self/task") <= threads and entries("/proc/self/fd") <= files
    doAssert rss() - memory < 20_000
    set(true)
    samples.setLen(0)

  proc largeProject(desk: Desk) =
    ## Retrieval stays bounded when a project has thousands of files.
    let ide = desk.ide
    let folder = desk.root / "Large"
    for d in 0..<50:
      createDir(folder / "lib" & $d)
      for f in 0..<100:
        var body = ""
        for k in 0..<40: body.add("proc helper" & $k & "At" & $d & "x" & $f & "*(a: int): int = a + " & $k & "\n")
        writeFile(folder / "lib" & $d / "unit" & $f & ".nim", body)
    ide.trustFolder(folder)
    doAssert ide.openFolder(folder)
    let deadline = getMonoTime() + initDuration(seconds = 60)
    while ide.project.folderIndex.nimFiles.len < 5000 and getMonoTime() < deadline: step()
    echo "indexed ", ide.project.folderIndex.nimFiles.len, " files"
    for (tool, arg) in [("list_files", ""), ("search_text", "helper7At3x9"), ("search_text", "absent words"),
        ("read_symbol", "helper1At0x1"), ("find_references", "helper1At0x1"), ("read_file", "lib3/unit9.nim"),
        ("get_diagnostics", "")]:
      var times: seq[float] = @[]
      var size = 0
      for i in 0..<5:
        let start = getMonoTime()
        size = ide.readTool(tool, arg).len
        times.add(ms(getMonoTime() - start))
      times.sort()
      echo "  ", tool, " ", arg, ": ", times[2], " ms, ", size, " bytes"
      doAssert size in 1..16384 + 64 and times[2] < 2000

  proc shutdowns(root: string, server: FakeProvider) =
    ## A new process each time, ended in a different way during a request.
    let id = $getCurrentProcessId()
    putEnv(Marker, id)
    for scenario in ["stream", "claude"]:
      for ending in ["close", "exit", "term", "kill"]:
        for i in 0..<3:
          let child = startProcess(getAppFilename(), args = ["child", root, server.base("hang"), scenario, ending],
            options = {poStdErrToStdOut})
          let code = child.waitForExit(60_000)
          var left = marked(id)
          let start = getMonoTime()
          while left.len > 0 and (getMonoTime() - start).inSeconds < 10:
            sleep(20)
            left = marked(id)
          echo "shutdown ", scenario, " ", ending, ": exit ", code, ", all gone after ",
            ms(getMonoTime() - start).int, " ms ", left
          doAssert left.len == 0, $left
          child.close()
    delEnv(Marker)

  proc child(root, base, scenario, ending: string) =
    let desk = open(root)
    let ide = desk.ide
    if scenario == "claude":
      ide.chatItem.click()
      ide.chat.claudeBtn.onClick(ide.chat.claudeBtn)
      ide.finish()
    else: ide.connect(base)
    ide.send("wait")
    while ide.chat.transcriptText().len < 12: step()
    # The real main loop, which turns SIGTERM into closing the window.
    let timer = newTimer(nil, 20)
    timer.onTimer = proc(sender: Timer) =
      timer.enabled = false
      case ending
      of "close": ide.close()
      of "exit": quit(0)
      of "term": discard posix.kill(getpid(), SIGTERM)
      else: discard posix.kill(getpid(), SIGKILL)
    timer.enabled = true
    Application.run(ide)

  proc exercise() =
    if paramCount() == 5 and paramStr(1) == "child":
      child(paramStr(2), paramStr(3), paramStr(4), paramStr(5))
      return
    let path = getEnv("PATH")
    let root = createTempDir("load-", "")
    defer: removeDir(root)
    let desk = open(root)
    let server = startProvider()
    let only = if paramCount() > 0: paramStr(1) else: ""
    template run(name: string, body: untyped) =
      if only.len == 0 or only == name: body
    run("sustained"): desk.ide.sustained(server)
    run("long"): desk.ide.longChat()
    run("cycles"): desk.ide.cycles(server)
    run("project"): desk.largeProject()
    desk.ide.close()
    run("shutdown"): shutdowns(root, server)
    server.stop()
    putEnv("PATH", path)
    echo "taiload ok"

  exercise()
