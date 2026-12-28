## Orchestrated jobs through the full IDE: plans, edits, control and worktree checks.
when not defined(nimradNoAi) and defined(posix):
  import std/[algorithm, assertions, json, monotimes, os, osproc, strutils, times]
  import nimvcl
  import ide/[aihistory, aipanel, aiworktree, ideconfig, ideform, project, session, trustcmds]
  import ./faketeam

  when defined(checkAiTrust):
    static: doAssert not defined(nimradTrustAll)

  proc orchestrated() =
    connect()
    saveProfiles()
    addRoute("tests", "helium")
    addRoute("coordinator", "neon")
    addRoute("explore", "light")
    let one = readFile(folder / "one.nim")

    # Declining, or changing something behind the dialog, starts nothing.
    reset()
    attach("@file one.nim\n@file two.nim")
    allow = false
    send("split this work")
    doAssert runs().len == 0 and asked.len == 1 and ide.aiTeam == nil
    for part in ["coordinator → neon", "tests → helium", "explore → light", "your Claude Pro plan",
        "At most 6 tasks, 20 requests", "Allow chat never covers this", "let one* = 1", "split this work"]:
      doAssert part in asked[0], part & "\n" & asked[0]
    doAssert not chat.offerFollowups
    allow = true

    # One coordinator, light and medium workers, one review and one undo.
    reset()
    attach("@file one.nim\n@file two.nim")
    writeFile(root / "slow", "")
    reply("neon", "```json\n" & plan(
      task("look", "explore", "answer", "Describe the files"),
      task("first", "tests", "edit", "Raise one", @["one.nim"]),
      task("second", "tests", "edit", "Raise two", @["two.nim"]),
      task("sum", "explore", "answer", "Summarize", after = @["look", "first"])) & "\n```")
    reply("light", "two files", "all done")
    reply("helium", edit("one.nim", "one* = 1", "one* = 10"), edit("two.nim", "two* = 1", "two* = 20"))
    submit("raise the numbers")
    var most = 0
    pump(proc(): bool =
      most = max(most, rows().count("· running ·"))
      not chat.isBusy())
    doAssert most == 2 and runs()[0] == "neon" and runs().sorted() ==
      @["helium", "helium", "light", "light", "neon"], $most & $runs() & chat.transcriptText()
    doAssert asked.len == 1 and rows().count("· done ·") == 5, rows()
    doAssert "two files" in text("in.light") and "one* = 10" in text("in.light")  # Handed over.
    doAssert "strong" notin rows() and "5 of 5 tasks done" in chat.statusLabel.caption
    doAssert readFile(folder / "one.nim") == one and chat.reviewBtn.enabled
    doAssert "--resume" notin text("args.helium") and "--tools= " in text("args.helium")
    let saved = loadHistory(prefs.parentDir() / "ai", folder, chat.conversation.history.id)
    doAssert "raise the numbers" in saved.turns[^1].prompt and "one* = 10" in saved.turns[^1].answer
    # Asked before unreviewed work is dropped, and only once the new action can happen.
    let questions = verified.len
    send("/fork 99")
    send("/resume no-such-chat")
    doAssert verified.len == questions and ide.aiTeam != nil
    allow = false
    send("another job")
    doAssert verified.len == questions and ide.aiTeam != nil and chat.reviewBtn.enabled
    chat.composer.text = ""
    chat.clearBtn.onClick(chat.clearBtn)
    doAssert ide.aiTeam != nil and "unreviewed" in verified[^1]
    chat.reviewBtn.onClick(chat.reviewBtn)
    doAssert readFile(folder / "one.nim") == one and chat.reviewBtn.enabled
    allow = true
    chat.reviewBtn.onClick(chat.reviewBtn)
    doAssert "one* = 10" in readFile(folder / "one.nim") and "two* = 20" in readFile(folder / "two.nim")
    doAssert not chat.reviewBtn.enabled and chat.undoBtn.enabled
    chat.undoBtn.onClick(chat.undoBtn)
    doAssert readFile(folder / "one.nim") == one, chat.transcriptText()
    chat.strategy.itemIndex = ord(stSingle)
    chat.references.text = ""
    send("thanks")
    doAssert ide.aiTeam == nil and chat.teamList.count == 0

    # Two agents on one file work one after the other, and conflicts are retried once each.
    reset()
    attach("@file one.nim")
    reply("neon", plan(task("first", "tests", "edit", "A", @["one.nim"]),
                       task("second", "tests", "edit", "B", @["one.nim"])))
    reply("helium", edit("one.nim", "one* = 1", "one* = 5"), edit("one.nim", "one* = 1\n", "one* = 6\n"),
      edit("one.nim", "one* = 5", "one* = 6"))
    send("twice")
    doAssert runs() == @["neon", "helium", "helium", "helium"], $runs()
    doAssert "not found" in text("in.helium") and "2 agents" notin chat.transcriptText()
    chat.reviewBtn.onClick(chat.reviewBtn)
    doAssert "one* = 6" in readFile(folder / "one.nim"), chat.transcriptText()
    chat.undoBtn.onClick(chat.undoBtn)

    # A file the user changed meanwhile is a conflict, never overwritten.
    reset()
    attach("@file one.nim")
    reply("neon", plan(task("first", "tests", "edit", "A", @["one.nim"])))
    reply("helium", edit("one.nim", "one* = 1", "one* = 5"))
    send("change it")
    writeFile(folder / "one.nim", one & "# mine\n")
    chat.reviewBtn.onClick(chat.reviewBtn)
    doAssert readFile(folder / "one.nim") == one & "# mine\n" and "Conflict" notin rows()
    doAssert "changed on disk" in chat.transcriptText() and chat.reviewBtn.enabled
    writeFile(folder / "one.nim", one)

    # A plan with an unapproved route goes back twice, then the job ends.
    reset()
    addRoute("escalate", "strong")
    reply("neon", plan(task("x", "opus", "answer", "p")))
    reply("strong", "no plan", "still no plan")
    send("do a lot")
    doAssert runs() == @["neon", "strong", "strong"], $runs()
    doAssert "0 of 1 tasks done" in chat.statusLabel.caption and "failed" in rows()

  proc control() =
    # A provider failure is reported. Moving the work is the user's decision.
    reset()
    writeFile(root / "fail.light", "")
    reply("neon", plan(task("look", "explore", "answer", "Look"), task("after", "tests", "answer", "More",
      after = @["look"])))
    send("two steps")
    doAssert runs() == @["neon", "light"] and "1 of 3 tasks done" in chat.statusLabel.caption, $runs()
    doAssert not menu(0, "Give to tests") and menu(1, "Give to tests")
    pump()
    doAssert runs() == @["neon", "light", "helium", "helium"], $runs()
    doAssert asked.len == 1 and "3 of 3 tasks done" in chat.statusLabel.caption
    doAssert menu(1, "Show instructions") and "**Instructions**" in chat.transcriptText()

    # Pause holds what has not started. Then stop one agent, and then everything.
    reset()
    writeFile(root / "hang.light", "")
    writeFile(root / "hang.helium", "")
    reply("neon", plan(task("a", "explore", "answer", "A"), task("b", "tests", "answer", "B"),
      task("c", "explore", "answer", "C"), task("d", "tests", "answer", "D")))
    submit("four things")
    pump(proc(): bool = text("pids").countLines() == 2 + 1)
    chat.pauseBtn.onClick(chat.pauseBtn)
    doAssert menu(1, "Stop this agent") and "a · stopped" in rows()
    for i in 0..60:
      Application.processMessages(0)
      sleep(1)
    doAssert runs().len == 3 and chat.isBusy() and "Paused" in chat.statusLabel.caption
    doAssert menu(3, "Give to tests")
    chat.pauseBtn.onClick(chat.pauseBtn)
    pump(proc(): bool = text("pids").countLines() == 3 + 1)
    doAssert runs()[^1] == "helium"
    let start = getMonoTime()
    chat.requestStop()
    let stopMs = (getMonoTime() - start).inMilliseconds
    pump()
    doAssert stopMs < 1000, $stopMs
    doAssert "Hello from helium" in loadHistory(prefs.parentDir() / "ai", folder,
      chat.conversation.history.id).turns[^1].answer
    for pid in text("pids").splitLines():
      if pid.len > 0: doAssert not dirExists("/proc" / pid) or not defined(linux), pid
    doAssert "d · waiting" in rows() and "Stopped" in chat.statusLabel.caption

    # Endless reading ends at the request limit, whoever asks.
    reset()
    chat.readTools.checked = true
    var reads: seq[string] = @[]
    for i in 0..7: reads.add("NIMRAD_READ @files\n")
    reply("neon", plan(task("a", "explore", "answer", "A"), task("b", "tests", "answer", "B"),
      task("c", "coder", "answer", "C")).replace("coder", "explore"))
    reply("light", reads)
    reply("helium", reads)
    send("read everything")
    doAssert "Explore project" in asked[0] and "Read tool limit" in rows(), rows()
    doAssert runs().len <= 20 and "unit1.nim" in text("in.light"), $runs().len

    # Trust that ends behind the question also ends what was asked for.
    reset()
    reply("neon", plan(task("ones", "tests", "edit", "Raise one", @["one.nim"])))
    reply("helium", edit("one.nim", "one* = 1", "one* = 10"))
    chat.references.text = "@file one.nim"
    chat.inspectBtn.onClick(chat.inspectBtn)
    send("raise one")
    doAssert chat.reviewBtn.enabled, rows() & chat.transcriptText()
    let ask = ide.askVerification
    ide.askVerification = proc(details: string): bool =
      doAssert "unreviewed" in details
      ide.trustFolder(folder, false)
      result = true
    send("/fork 1")
    doAssert "Saved separately" notin chat.transcriptText(), chat.transcriptText()
    ide.askVerification = ask
    ide.trustFolder(folder)
    doAssert ide.aiTeam != nil and chat.reviewBtn.enabled  # The work is still there.

    # Revoked trust stops every agent.
    reset()
    writeFile(root / "hang.neon", "")
    submit("long plan")
    pump(proc(): bool = fileExists(root / "pids"))
    ide.trustFolder(folder, false)
    doAssert not chat.isBusy() and "stopped" in rows(), rows()
    ide.trustFolder(folder)

    # Private jobs leave nothing on disk.
    reset()
    send("/private")
    reply("neon", $(%*{"answer": "secret plan"}))
    send("a private job")
    doAssert "Private in NimRAD" in asked[^1] and chat.conversation.history.id.len == 0
    doAssert searchHistory(prefs.parentDir() / "ai", folder, "private job").len == 0

  proc repeated() =
    ## Stopping two agents again and again leaves no thread, pipe or process.
    when defined(linux):
      proc entries(dir: string): int =
        result = 0
        for _ in walkDir(dir): inc result
      var threads, files = 0
      var slowest = 0'i64
      for round in 1..12:
        reset()
        writeFile(root / "hang.light", "")
        writeFile(root / "hang.helium", "")
        reply("neon", plan(task("a", "explore", "answer", "A"), task("b", "tests", "answer", "B")))
        submit("two things")
        pump(proc(): bool = text("pids").countLines() == 2 + 1)
        let start = getMonoTime()
        chat.requestStop()
        slowest = max(slowest, (getMonoTime() - start).inMilliseconds)
        pump()
        for pid in text("pids").splitLines():
          doAssert pid.len == 0 or not dirExists("/proc" / pid), pid
        doAssert not chat.isBusy() and ide.chatTimer == nil
        if round == 4:
          threads = entries("/proc/self/task")
          files = entries("/proc/self/fd")
      doAssert entries("/proc/self/task") <= threads and entries("/proc/self/fd") <= files
      doAssert slowest < 2000, $slowest
      echo "two agents stopped 12 times, slowest ", slowest, " ms"

  proc worktree() =
    if findExe("git").len == 0: return
    let env = "git -c user.name=t -c user.email=t@example.invalid -c init.defaultBranch=main "
    writeFile(folder / ".gitignore", "*.log\nbuild/\n")
    # Output outside the project must not be used by a trial.
    var profile = ide.project.activeBuildProfile()
    profile.outputDir = "../outside"
    ide.project.buildProfiles = @[profile]
    for args in ["init -q", "add -A", "commit -qm start"]:
      doAssert execCmdEx(env & args, workingDir = folder).exitCode == 0
    # A stand-in compiler: it fails while one.nim holds a "bad" value.
    writeFile(root / "nim", "#!/bin/sh\npwd >> " & quoteShell(root / "built") & "\n" &
      "if grep -q bad one.nim; then echo \"$PWD/one.nim(1, 5) Error: undeclared identifier\"; exit 1; fi\n")
    setFilePermissions(root / "nim", {fpUserRead, fpUserWrite, fpUserExec})
    ide.settings.nimPath = root / "nim"
    removeFile(prefs.parentDir() / "ai" / "preferences" / "routes.nif")
    reset()
    addRoute("coordinator", "light")
    reset()
    attach("@file one.nim")
    reply("light", plan(task("a", "coordinator", "edit", "A", @["one.nim"])),
      edit("one.nim", "one* = 1", "one* = bad"), edit("one.nim", "one* = bad", "one* = 3"))
    send("change one")
    let one = readFile(folder / "one.nim")
    chat.checkBtn.onClick(chat.checkBtn)
    pump()
    doAssert "/outside" notin verified[^1] and "--out:WORKTREE/build/trial/Demo" in verified[^1], verified[^1]
    doAssert "separate Git worktree" in verified[^1] and "one more attempt" in verified[^1], verified[^1]
    doAssert "Check failed" in chat.transcriptText() and runs().len == 3, chat.transcriptText()
    doAssert "undeclared identifier" in text("in.light") and readFile(folder / "one.nim") == one
    chat.checkBtn.onClick(chat.checkBtn)
    pump()
    doAssert "Check passed" in chat.transcriptText(), chat.transcriptText()
    let base = prefs.parentDir()
    let ids = trials(base, folder)
    doAssert ids.len == 2 and folder & "\n" notin text("built") and "worktrees" in text("built")
    # Someone looked at the first one and changed it, so accepting the work keeps it.
    for line in text("built").splitLines():
      if ids[0] in line: writeFile(line / "private.log", "mine\n")
    chat.reviewBtn.onClick(chat.reviewBtn)
    pump()
    doAssert "one* = 3" in readFile(folder / "one.nim") and trials(base, folder) == @[ids[0]],
      chat.transcriptText()
    send("/worktrees")
    doAssert ids[0] in chat.transcriptText()
    allow = false
    send("/worktrees remove " & ids[0])
    doAssert trials(base, folder).len == 1
    allow = true
    send("/worktrees remove " & ids[0])
    doAssert trials(base, folder).len == 0, chat.transcriptText()

    # A proposed test file is run too. Trust that another window ends stops the check,
    # while the question is open as well as during a build.
    proc distrust() =
      var window = loadSettings(prefs)
      window.setTrust(folder, false)
      doAssert window.saveSettings(prefs)
    writeFile(root / "nim", "#!/bin/sh\necho \"$@\" >> " & quoteShell(root / "calls") & "\n" &
      "if [ -f " & quoteShell(root / "long") & " ]; then sleep 30; fi\n")
    reset()
    chat.readTools.checked = true
    reply("light", plan(task("a", "coordinator", "edit", "A", @["tests/tnew.nim"])),
      $(%*[{"path": "tests/tnew.nim", "new": "doAssert true\n"}]))
    send("add a test")
    doAssert chat.checkBtn.enabled, chat.transcriptText() & rows()
    chat.checkBtn.onClick(chat.checkBtn)
    pump()
    doAssert "Check passed" in chat.transcriptText(), chat.transcriptText()
    doAssert "tests/tnew.nim" in text("calls") and "--run:on" in text("calls"), text("calls")
    doAssert not fileExists(folder / "tests" / "tnew.nim")
    removeFile(root / "calls")
    let ask = ide.askVerification
    ide.askVerification = proc(details: string): bool =
      distrust()
      result = true
    chat.checkBtn.onClick(chat.checkBtn)
    ide.askVerification = ask
    pump()
    doAssert not fileExists(root / "calls")
    ide.trustFolder(folder)
    writeFile(root / "long", "")
    doAssert chat.checkBtn.enabled
    chat.checkBtn.onClick(chat.checkBtn)
    pump(proc(): bool = fileExists(root / "calls"))
    distrust()
    let since = getMonoTime()
    pump()
    doAssert (getMonoTime() - since).inSeconds < 15
    ide.trustFolder(folder)
    removeFile(root / "long")

  withTeam(proc() =
    orchestrated()
    control()
    repeated()
    worktree())
  echo "taiteam ok, longest pump ", slowest, " us"
