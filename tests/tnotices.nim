## The pop-up notices (`IdeForm.notify`): how a build ended and what was not
## saved; the place above the status bar; and the option that turns them off.
import std/[os, strutils, times, unittest]
import nimvcl
import ide/[buildcontroller, ideconfig, ideeditors, ideform, ideui, mainform, project, projectcommands, session, uniteditor]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

let root = expandFilename(getTempDir()) / ("nimrad-notices-" & $getCurrentProcessId())
removeDir root
createDir root

Application.init()
let ide = newIdeForm(settingsFile = root / "settings.json")
ide.projectLockDir = root / "locks"
ide.lsp.autoStart = false
ide.showWindow(1000, 700)
ide.showError = proc(text: string) = discard
ide.askSave = proc(unitName: string): SaveChoice = scDiscard

proc shown(): bool = ide.notice != nil and ide.notice.visible

createDir root / "app"
let p = Project(filePath: root / "app" / "app.nimproj", name: "app", mainFile: "app.nim", outputDir: "build")
writeFile(p.mainPath, "echo 1\n")
p.save()

suite "pop-up notices":
  test "a build that succeeds, and one that fails":
    check ide.openProject(p.filePath)
    check not shown()
    check ide.compile()
    check ide.waitIdle(120)
    check ide.lastBuildOk and shown()
    check ide.notice.kind == tkSuccess and ide.notice.message.startsWith("Build succeeded: app (")
    writeFile(p.mainPath, "echo undeclaredThing\n")
    discard ide.checkDiskChanges(force = true)
    check ide.compile()
    check ide.waitIdle(120)
    check not ide.lastBuildOk
    check ide.notice.kind == tkError and ide.notice.message == "Build failed: 1 error"

  test "it sits above the status bar and stays there when the window changes":
    let n = ide.notice
    proc placed(): bool =
      n.left + n.width == ide.clientRect.w - 16 and n.top + n.height == ide.status.top - 10
    check placed()
    ide.setBounds(ide.left, ide.top, 820, 520)
    Application.processMessages()
    check placed()
    ide.notify(repeat("a long text ", 60))
    check n.left >= 0 and placed()

  test "a program that starts has no notice of its build":
    writeFile(p.mainPath, "echo 2\n")
    discard ide.checkDiskChanges(force = true)
    ide.notice.dismiss()
    check ide.run()
    check ide.waitIdle(120)
    check ide.lastBuildOk and not shown()

  test "unsaved edits of a file that changed on disk":
    let ed = ide.openMain()
    ed.code.insertAt((0, 0), "# mine\n")
    writeFile(p.mainPath, "echo 3 # theirs\n")
    setLastModificationTime(p.mainPath, getTime() + initDuration(seconds = 5))
    discard ide.checkDiskChanges(force = true)
    check shown() and ide.notice.kind == tkWarning
    check "unsaved edits kept" in ide.notice.message
    ide.notice.dismiss()
    ide.askOverwrite = proc(text: string): bool = false
    check not ide.trySave(ed)
    check shown() and ide.notice.message.startsWith("Not saved: ")

  test "the option turns them off, the status bar still tells":
    ide.notice.dismiss()
    ide.askEditorOptions = proc(o: var EditorOptions): bool =
      check o.showNotices
      o.showNotices = false
      true
    check ide.editorOptions()
    check not loadSettings(root / "settings.json").showNotices
    ide.sayWarning "something"
    check not shown()
    check ide.status.panels[ord spMessage].text == "something"

doAssert ide.closeProject()      # Windows cannot delete its lock file while it is open
removeDir root
