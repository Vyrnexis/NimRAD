## Task routing, billing limits and one-model jobs through the full IDE.
when not defined(nimradNoAi) and defined(posix):
  import std/[assertions, json, os, strutils]
  import nimvcl
  import ide/[aibackend, aicustom, aihttp, aipanel, apiprotocol, ideform]
  import ./faketeam

  when defined(checkAiTrust):
    static: doAssert not defined(nimradTrustAll)

  proc routing() =
    ## The exit check: a version bump is one light request, with nobody deciding.
    connect()
    chat.modelCombo.selectedValue = "strong"

    # Without routes, Auto is the selected model and Orchestrated explains itself.
    send("bump the version")
    doAssert runs() == @["strong"] and "Route" notin asked[^1], $runs()
    reset()
    send("bump the version")
    doAssert runs().len == 0 and "coordinator" in chat.transcriptText() and
      chat.composer.text == "bump the version"

    saveProfiles()
    addRoute("version-bump", "light")
    for strategy in [stAuto, stTeam]:
      reset(strategy)
      chat.modelCombo.selectedValue = "strong"
      send("bump the version to 2.0")
      doAssert runs() == @["light"], $runs() & chat.statusLabel.caption
      doAssert asked.len == 1 and "Route version-bump → light · matched" in asked[0], asked[0]
      doAssert "Model light" in asked[0] and "Separate conversation" in asked[0]
      doAssert chat.session.len == 0 and "Hello from light" in chat.transcriptText()
    # Single agent ignores routes, and other work stays with the selection.
    reset(stSingle)
    send("bump the version to 2.0")
    doAssert runs() == @["strong"]
    reset(stAuto)
    send("explain this project")
    send("and continue")
    doAssert runs() == @["strong", "strong"] and "--resume=s-strong" in text("args.strong")
    # A routed request in between leaves that conversation and its approval alone.
    let before = asked.len
    send("bump the version")
    send("where were we?")
    doAssert runs()[^2..^1] == @["light", "strong"] and asked.len == before + 1, $asked.len
    doAssert "BILLING" notin asked[^1] and chat.session == "s-strong"

    # A classifier sees only the message and only decides the route.
    addRoute("tests", "helium")
    addRoute("classifier", "light")
    reset(stAuto)
    attach("@file one.nim")
    reply("light", "tests")
    chat.modelCombo.selectedValue = "strong"
    send("cover the parser with checks")
    doAssert runs() == @["light", "helium"], $runs() & chat.transcriptText()
    doAssert asked.len == 2 and "Send only this message" in asked[0] and
      "picked by the classifier" in asked[1]
    doAssert "cover the parser" in text("in.light") and "let one" notin text("in.light")
    reply("light", "I am not sure what to pick")
    send("something else")
    doAssert runs()[^2..^1] == @["light", "strong"] and "did not choose" in chat.transcriptText()
    doAssert asked.len == 3, $asked.len  # Allow chat covered the classifier only.
    reset(stAuto)
    writeFile(root / "hang.light", "")
    submit("think about it")
    pump(proc(): bool = fileExists(root / "pids"))
    chat.requestStop()
    pump()
    doAssert runs() == @["light"] and chat.composer.text == "think about it" and ide.aiTeam == nil

    # Advertised prices can have more digits than an amount field takes.
    let links = chat.links
    chat.links = @[AiLink(provider: 1, url: "https://openrouter.ai/api/v1", source: ksStore,
      models: @[ApiModel(id: "m", priceIn: 0.15000000000000002, priceOut: 0.6)])]
    var priced = Route(task: "docs", name: "paid")
    priced.profile = ["1", "https://openrouter.ai/api/v1", "2", "m", "", "4", "", "", "4096", "1", "", "off"]
    let choice = chat.choiceFor(priced, "test")
    doAssert choice.priceIn == "0.15" and choice.priceOut == "0.6", choice.priceIn
    chat.links = links

    # Missing work stops with a reason. Nothing else answers in its place.
    reset(stAuto)
    let store = prefs.parentDir() / "ai" / "profiles"
    let saved = readFile(store / "light.nif")
    writeFile(store / "light.nif", saved.replace("\"light\"", "\"retired\""))
    send("bump the version")
    doAssert runs().len == 0 and "needs the model retired" in chat.transcriptText() and
      chat.composer.text == "bump the version" and asked.len == 0, chat.transcriptText()
    removeFile(store / "light.nif")
    reset(stAuto)
    send("bump the version")
    doAssert runs().len == 0 and "missing profile light" in chat.transcriptText(), chat.transcriptText()
    # A paid key instead of the plan would be another billing source.
    chat.chooseService("Anthropic")
    send("/save-profile paid")
    writeFile(store / "light.nif", readFile(store / "paid.nif"))
    chat.claudeBtn.onClick(chat.claudeBtn)
    pump()
    reset(stAuto)
    send("bump the version")
    doAssert runs().len == 0 and "not connected" in chat.transcriptText() and asked.len == 0,
      chat.transcriptText()
    writeFile(store / "light.nif", saved)

  proc money() =
    addRoute("coordinator", "neon")
    addRoute("explore", "light")
    # The account bills by use now. The old approval and connection do not cover it.
    reset(stAuto)
    writeFile(root / "account", KeyAccount)
    send("bump the version")
    doAssert "another account" in chat.statusLabel.caption and "bump" notin text("in.light")
    chat.accountBtn.onClick(chat.accountBtn)
    pump()
    reset()
    send("split it")
    doAssert asked.len == 0 and "spending limit" in chat.transcriptText(), chat.transcriptText()
    chat.budget.text = "0.6"
    reply("neon", plan(task("a", "explore", "answer", "A"), task("b", "explore", "answer", "B"),
      task("c", "explore", "answer", "C")))
    send("split it")
    doAssert "BILLING SOURCE CHANGES" in asked[0] and "Spending stops at the $0.6000" in asked[0], asked[0]
    # 0.25 each: the third is past the limit and never starts.
    doAssert runs() == @["neon", "light", "light"] and "Over budget" in rows() or "spending limit" in rows(), rows()
    doAssert "--max-budget-usd=0.3000" in text("args.neon"), text("args.neon")
    writeFile(root / "account", PlanAccount)
    chat.accountBtn.onClick(chat.accountBtn)
    pump()
    chat.budget.text = "0"

  proc oneModel() =
    ## Every role on one light model is a complete setup.
    reset()
    removeFile(prefs.parentDir() / "ai" / "preferences" / "routes.nif")
    addRoute("coordinator", "light")
    reset()
    reply("light", plan(task("a", "coordinator", "answer", "A")), "result of a")
    send("a bigger job")
    doAssert runs() == @["light", "light"] and "result of a" in chat.transcriptText(), chat.transcriptText()

  withTeam(proc() =
    routing()
    money()
    oneModel())
  echo "tairouting ok, longest pump ", slowest, " us"
