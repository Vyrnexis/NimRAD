## The full IDE with recording stand-ins for Claude Code, for the routing and team
## tests. No real program, sign-in, provider or network is touched.
import std/[assertions, json, monotimes, os, strutils, tempfiles, times]
import nimvcl
import ide/[aibackend, aipanel, ideconfig, ideform, mainform, session, trustcmds]

const
  # Replies come from q/MODEL.N in order. The text there is already JSON-escaped.
  Fake = """#!/bin/sh
d=ROOT
model=none
for a in "$@"; do case $a in --model=*) model=${a#--model=};; esac; done
read -r line
echo '{"type":"control_response","response":{"subtype":"success","request_id":"nimrad","response":{"account":'"$(cat $d/account)"',"models":[{"value":"light","displayName":"Light"},{"value":"helium","displayName":"Helium","supportedEffortLevels":["low","high"]},{"value":"neon","displayName":"Neon"},{"value":"strong","displayName":"Strong"}]}}}'
read -r line || exit 0
case "$line" in *get_usage*) exit 0 ;; esac   # No plan numbers, as from an older version.
echo "$model start" >> $d/runs
printf '%s\n' "$line" >> $d/in.$model
echo "$@" >> $d/args.$model
echo '{"type":"system","subtype":"init","session_id":"s-'$model'","tools":[]}'
text="Hello from $model"
for f in $d/q/$model.*; do [ -f "$f" ] && { text=$(cat "$f"); rm "$f"; break; }; done
printf '%s\n' '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"'"$text"'"}}}'
if [ -f $d/hang.$model ]; then echo $$ >> $d/pids; exec sleep 60; fi
if [ -f $d/slow ]; then sleep 0.3; fi
if [ -f $d/fail.$model ]; then echo '{"type":"result","subtype":"error_during_execution","is_error":true,"errors":["overloaded"]}'; exit 0; fi
printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"session_id":"s-'$model'","total_cost_usd":0.25,"usage":{"input_tokens":70,"output_tokens":9}}'
echo "$model end" >> $d/runs
read -r line
"""
  PlanAccount* = """{"subscriptionType":"Claude Pro","apiProvider":"firstParty"}"""
  KeyAccount* = """{"apiKeySource":"ANTHROPIC_API_KEY"}"""

var
  ide*: IdeForm = nil
  chat*: ChatPanel = nil
  root*, folder*, prefs*: string
  asked*, verified*: seq[string]
  allow* = true
  slowest* = 0'i64

proc pump*(done: proc(): bool = nil) =
  ## Until idle, or until `done`.
  let deadline = getMonoTime() + initDuration(seconds = 40)
  while true:
    let start = getMonoTime()
    Application.processMessages(0)
    slowest = max(slowest, (getMonoTime() - start).inMicroseconds)
    if done != nil:
      if done(): return
    elif not chat.isBusy() and ide.chatJob == nil and chat.localJob == nil: return
    doAssert getMonoTime() < deadline, chat.statusLabel.caption & "\n" &
      ide.status.panels[ord spMessage].text & "\n" & chat.transcriptText()
    sleep(1)

proc submit*(prompt: string) =
  chat.composer.text = prompt
  chat.submitPrompt()

proc send*(prompt: string) =
  submit(prompt)
  pump()

proc text*(path: string): string =
  result = if fileExists(root / path): readFile(root / path) else: ""

proc runs*(): seq[string] =
  ## Models in the order they were started.
  result = @[]
  for line in text("runs").splitLines():
    if line.endsWith(" start"): result.add(line[0..^7])

proc reply*(model: string, texts: varargs[string]) =
  for i, item in texts:
    let escaped = $(%item)
    writeFile(root / "q" / (model & "." & $i), escaped[1..^2])

proc reset*(strategy = stTeam) =
  allow = true
  for name in ["runs", "pids"]: removeFile(root / name)
  for pattern in ["in.*", "args.*", "hang.*", "fail.*", "slow", "q/*"]:
    for file in walkFiles(root / pattern): removeFile(file)
  chat.clearBtn.onClick(chat.clearBtn)
  chat.setMode("Edit")
  chat.strategy.itemIndex = ord(strategy)
  asked.setLen(0)
  verified.setLen(0)

proc attach*(refs: string) =
  chat.references.text = refs
  chat.inspectBtn.onClick(chat.inspectBtn)
  doAssert chat.inspected.len > 0, refs

proc rows*(): string =
  result = ""
  for i in 0..<chat.teamList.count: result.add(chat.teamList.itemText(i) & "\n")

proc menu*(row: int, caption: string): bool =
  ## Choose from the menu of one agent. False when the item is disabled.
  chat.teamList.itemIndex = row
  chat.teamBtn.onClick(chat.teamBtn)
  result = false
  let popup = chat.teamMenu
  for item in popup.items:
    if item.caption.startsWith(caption):
      result = item.enabled
      popup.close()
      if result: item.click()
      return
  popup.close()
  doAssert false, caption

func edit*(path, old, replacement: string): string =
  result = $(%*[{"path": path, "old": old, "new": replacement}])

func task*(name, route, kind, prompt: string, files: seq[string] = @[], after: seq[string] = @[]): JsonNode =
  result = %*{"name": name, "route": route, "kind": kind, "prompt": prompt, "files": files, "after": after}

func plan*(tasks: varargs[JsonNode]): string =
  result = $(%*{"tasks": @tasks})

proc saveProfile*(name, model: string) =
  chat.modelCombo.selectedValue = model
  send("/save-profile " & name)
  doAssert fileExists(prefs.parentDir() / "ai" / "profiles" / (name & ".nif")), chat.transcriptText()

proc addRoute*(task, name: string) =
  send("/routes")
  send("/route " & task & " " & name)
  doAssert "Not done" notin chat.transcriptText(), chat.transcriptText()

proc setup*() =
  writeFile(root / "account", PlanAccount)
  createDir(root / "q")
  let bin = root / "bin"
  createDir(bin)
  writeFile(bin / "claude", Fake.replace("ROOT", quoteShell(root)))
  setFilePermissions(bin / "claude", {fpUserRead, fpUserWrite, fpUserExec})
  putEnv("PATH", bin & PathSep & "/usr/bin" & PathSep & "/bin")
  prefs = root / "prefs" / "settings.json"
  createDir(root / "prefs")
  var settings = defaultSettings()
  settings.lspEnabled = false
  settings.aiEnabled = true
  doAssert settings.saveSettings(prefs)
  Application.init()
  ide = newIdeForm(settingsFile = prefs)
  ide.trustUnknown = false
  ide.showWindow(1000, 800)
  folder = expandFilename(root) / "Demo"
  doAssert ide.newApplication(folder, "Demo")
  for name in ["one", "two"]: writeFile(folder / (name & ".nim"), "let " & name & "* = 1\nlet last* = 2\n")
  ide.trustFolder(folder)
  ide.applyPrivacy()
  chat = ide.chat
  ide.chatItem.click()
  ide.askAgentLaunch = proc(details: string): bool =
    asked.add(details)
    chat.rememberFollowups = chat.offerFollowups
    result = allow
  ide.askVerification = proc(details: string): bool =
    verified.add(details)
    result = allow
  ide.reviewChanges = proc(review: ChangeReview): bool = allow

proc connect*() =
  ## One plan account, with a profile per model.
  chat.claudeBtn.onClick(chat.claudeBtn)
  pump()
  doAssert chat.ready() and chat.links.len == 1, chat.statusLabel.caption

proc saveProfiles*() =
  for name in ["light", "helium", "neon", "strong"]: saveProfile(name, name)

proc withTeam*(exercise: proc(), jobs = true) =
  if fileExists("/usr/bin/claude") or fileExists("/bin/claude"):
    echo "skipped: a system-wide claude is installed"
    return
  root = createTempDir("team-", "")
  let path = getEnv("PATH")
  defer:
    putEnv("PATH", path)
    removeDir(root)
  setup()
  exercise()
  if not jobs: return
  # Disabling ends a running job and leaves no timer or worker behind.
  reset()
  for name in ["light", "neon"]: writeFile(root / ("hang." & name), "")
  submit("last one")
  pump(proc(): bool = fileExists(root / "pids"))
  ide.settings.aiEnabled = false
  ide.applyPrivacy()
  doAssert ide.chat == nil and ide.aiTeam == nil and ide.chatTimer == nil
  ide.close()
