## Run once per sample with the same compiler flags and SDL drivers.
## Measures a fresh IDE and project, then one second of idle message processing.
import std/[monotimes, os, tempfiles, times]
when defined(linux): import std/strutils
import nimvcl
import ide/[mainform, ideconfig, session]
when not defined(nimradNoAi): import ide/aiinline

proc main() =
  let root = createTempDir("nimrad-bench-", "")
  defer: removeDir(root)
  let path = root / "settings.json"
  var settings = defaultSettings()
  settings.lspEnabled = false
  when not defined(nimradNoAi):
    settings.aiEnabled = "--enabled" in commandLineParams()
  doAssert settings.saveSettings(path)
  let start = getMonoTime()
  Application.init()
  let ide = newIdeForm(settingsFile = path)
  ide.showWindow(1000, 700)
  doAssert ide.newApplication(root / "Demo", "Demo")
  Application.processMessages(0)
  echo "startup_ms ", (getMonoTime() - start).inMicroseconds / 1000
  let idle = getMonoTime()
  let cpu = cpuTime()
  while (getMonoTime() - idle).inMilliseconds < 1000:
    Application.processMessages(20)
  echo "idle_cpu_ms ", (cpuTime() - cpu) * 1000
  when defined(linux):
    for line in readFile("/proc/self/status").splitLines():
      if line.startsWith("VmRSS:"): echo "rss_KiB ", line.splitWhitespace()[1]
  when not defined(nimradNoAi):
    doAssert ide.chatJob == nil and ide.chatTimer == nil and ide.aiTeam == nil
    if ide.chat != nil: doAssert ide.chat.localJob == nil
    doAssert ide.inlineIdle() and (ide.aiInline != nil) == settings.aiEnabled
    when defined(linux): doAssert ide.mcpClient == nil and ide.mcpTimer == nil
    doAssert (ide.chat != nil) == settings.aiEnabled
  ide.close()

main()
