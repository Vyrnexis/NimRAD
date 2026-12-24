## Runs between the test files of a group (see groups.txt), so that each starts
## like in a process of its own. An IDE that a file leaves open would otherwise
## notice that its project was deleted, and wait for an answer to a dialog.
import std/os
import nimvcl
import ide/[mainform, session]

let startDir = getCurrentDir()

proc nextTestFile*(name: string) =
  for f in Application.forms:
    if f of IdeForm:
      let ide = IdeForm(f)
      ide.askSave = proc(unitName: string): SaveChoice = scDiscard
      ide.askMissing = proc(unitName: string, files: seq[string]): MissingChoice = mcCancel
      ide.askOverwrite = proc(text: string): bool = true    # "close and keep the disk version?"
      ide.showError = proc(text: string) = discard
      # closing saves the settings: not into the folder the test has deleted
      ide.settingsFile = getAppDir() / "closed" / "settings.json"
      ide.close()
  if Application.forms.len > 0: Application.shutdown()
  setCurrentDir(startDir)
  setStdIoUnbuffered()          # a log that stops at a crash or a hang ends there
  echo "\n=== ", name
