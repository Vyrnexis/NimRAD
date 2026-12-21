## tray_pomodoro: main program.
import std/os
import nimvcl/prelude
# nimrad: imports begin
{.push warning[UnusedImport]: off.}
import unit1
{.pop.}
# nimrad: imports end
# nimrad: fonts begin
# nimrad: fonts end

const
  appTitle {.strdefine.} = ""
  appVersion {.strdefine, used.} = ""

proc main() =
  Application.appId = "org.nimrad.traypomodoro"
  Application.stayAliveWhenHidden = true
  Application.init()
  # nimrad: forms begin
  let mainForm = newPomodoroForm()
  # nimrad: forms end
  when appTitle.len > 0:
    mainForm.caption = appTitle
  if "--smoke" in commandLineParams():
    mainForm.show()
    Application.processMessages()
    Application.shutdown()
  else:
    Application.run(mainForm)

main()
