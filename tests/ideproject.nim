## Shared by tests that need a running IDE with a small project open: the unit
## `unit1` with its form, and `helper.nim` when its text is given.
import std/os
import nimvcl
import ide/[mainform, session, uniteditor, terminalpanel, gitdiff, fileio]

type IdeProject* = object
  ide*: IdeForm
  root*, projDir*: string       ## `root` is a temporary folder, removed by `finish`

proc writeUnit1*(ide: IdeForm, text: string) =
  ## Replaces and saves the code of `unit1`, and shows it.
  let ed = ide.openUnit("unit1")
  doAssert ed != nil
  ed.showCode()
  discard replaceAllCode(ed.code, text)
  doAssert ide.trySave(ed)
  ide.sync()

proc startIdeProject*(name, unit1: string, helper = ""): IdeProject =
  if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
  putEnv("SDL_RENDER_DRIVER", "software")
  let root = canonicalPath(getTempDir()) / ("nimrad-" & name & "-" & $getCurrentProcessId())
  removeDir root
  createDir root
  Application.init()
  let ide = newIdeForm(settingsFile = root / "settings.json")
  ide.showWindow(1360, 860)
  ide.askSave = proc(unitName: string): SaveChoice = scDiscard
  let projDir = root / "DemoProj"
  doAssert ide.newApplication(projDir, "DemoProj")
  if helper.len > 0:
    writeFile(projDir / "helper.nim", helper)
    doAssert ide.addToProject(projDir / "helper.nim")
  ide.writeUnit1(unit1)
  IdeProject(ide: ide, root: root, projDir: projDir)

proc finish*(p: IdeProject) =
  if p.ide.terminal != nil: p.ide.terminal.shutdown()
  shutdownGitDiff()
  p.ide.close()
  removeDir p.root
