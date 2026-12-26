## Folder trust: nothing a folder names runs before the user said yes. The
## folders here have a Git `clean` filter, a `config.nims` and a "language
## server" that each leave a file behind when they run.

import std/[json, os, sequtils, strutils, times, unittest]
import nimvcl
when defined(posix):
  from std/posix import geteuid
import ide/[actions, buildcontroller, comparecmds, codecmds, fileio, gitchanges, gitchangescmds, gitchangespanel,
            ideconfig, idedialogs, ideeditors, ideform, mainform, messagespanel, proctree,
            projlock, project, projectcommands, session, testcmds, testmodel, trustcmds, uniteditor]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

let root = canonicalPath(getTempDir()) / ("nimrad-trust-" & $getCurrentProcessId())
removeDir root
createDir root
let marks = root / "marks"
createDir marks

proc quotedPath(p: string): string = escapeJson(toPosixPath(p))

suite "trust rules":
  test "the nearest answer counts":
    var s = defaultSettings()
    check s.trustOf(root / "a") == tsUnknown
    s.setTrust(root / "work", true)
    s.setTrust(root / "work/bad", false)
    check s.trustOf(root / "work") == tsTrusted
    check s.trustOf(root / "work/good/src") == tsTrusted
    check s.trustOf(root / "work/bad/src") == tsRestricted
    check s.trustOf(root / "workshop") == tsUnknown        # a longer name, not inside
    check s.trustOf(root) == tsUnknown
    check s.trustOf(root / "work/../other") == tsUnknown
    check s.trustOf("") == tsUnknown
    s.setTrust(root / "work/bad", true)
    check s.folderTrust.len == 2 and s.trustOf(root / "work/bad") == tsTrusted
    s.setTrust(root / "work/bad", false)
    for i in 1 .. 600: s.setTrust(root / "many" / $i, true)
    check s.trustOf(root / "work/bad") == tsRestricted     # an old refusal is never dropped

  when defined(posix):
    test "a link in a trusted folder does not make its target trusted":
      createDir root / "links"
      createDir root / "elsewhere"
      createSymlink(root / "elsewhere", root / "links/in")
      var s = defaultSettings()
      s.setTrust(root / "links", true)
      check s.trustOf(root / "links/in") == tsUnknown
      s.setTrust(root / "links/in", true)                  # answers are for the real folder
      check s.trustOf(root / "elsewhere") == tsTrusted

  test "settings: round trip, bad entries, old files":
    let path = root / "rules.json"
    var s = defaultSettings()
    s.setTrust(root / "a", true)
    s.setTrust(root / "b", false)
    check saveSettings(s, path)
    check loadSettings(path).folderTrust == s.folderTrust
    writeFile(path, """{"folderTrust": [{"folder": "relative", "trusted": true}, {"folder": 3}, 5, {"folder": "/x"}, {"folder": "/y", "trusted": "true"}]}""")
    check loadSettings(path).folderTrust.len == 0
    writeFile(path, "{\"folderTrust\": [{\"folder\": " & quotedPath(root & "/a/././././") & ", \"trusted\": true}, " &
              "{\"folder\": " & quotedPath(root / "a/b") & ", \"trusted\": false}]}")
    check loadSettings(path).trustOf(root / "a/b") == tsRestricted
    # a file from before: what is in Reopen was open already, but never the home folder
    let old = "{\"recentProjects\": [" & quotedPath(root / "p/app.nimproj") & ", " &
              quotedPath(root / "lib") & ", " & quotedPath(getHomeDir()) & ", " & quotedPath(getHomeDir() / "app.nimproj") & "]}"
    writeFile(path, old)
    let l = loadSettings(path)
    check l.trustOf(root / "p") == tsTrusted and l.trustOf(root / "lib/src") == tsTrusted
    check l.trustOf(root / "other") == tsUnknown and l.trustOf(getHomeDir() / "other") == tsUnknown
    writeFile(path, old[0 .. ^2] & """, "folderTrust": []}""")
    check loadSettings(path).folderTrust.len == 0

  test "two windows: a save keeps the answers of the other one":
    let path = root / "shared.json"
    let (dir, other) = (root / "shared/a", root / "shared/b")
    var first = defaultSettings()
    first.setTrust(dir, true)
    check saveSettings(first, path)
    first = loadSettings(path)
    var second = loadSettings(path)
    second.setTrust(dir, false)
    check saveSettings(second, path)
    first.theme = "dark"
    check saveSettings(first, path)                      # something else
    check loadSettings(path).trustOf(dir) == tsRestricted and loadSettings(path).theme == "dark"
    first.setTrust(other, true)
    check saveSettings(first, path)
    check loadSettings(path).trustOf(dir) == tsRestricted and loadSettings(path).trustOf(other) == tsTrusted
    first.refreshTrust(path)
    check first.trustOf(dir) == tsRestricted
    first.setTrust(dir, true)                            # the last answer counts
    check saveSettings(first, path)
    second.refreshTrust(path)
    check second.trustOf(dir) == tsTrusted and second.trustOf(other) == tsTrusted

  test "two windows: an answer that could not be saved stays":
    let path = root / "shared2.json"
    var s = defaultSettings()
    s.setTrust(root / "u", true)
    check saveSettings(s, path)
    s.setTrust(root / "u/bad", false)
    writeFile(root / "file", "")
    check not saveSettings(s, root / "file/settings.json")
    s.refreshTrust(path)
    check s.trustOf(root / "u/bad") == tsRestricted and s.trustOf(root / "u") == tsTrusted
    check saveSettings(s, path) and loadSettings(path).trustOf(root / "u/bad") == tsRestricted
    s.folderTrust.keepItIf(it.trusted)                   # taken back (Trust Parent)
    check saveSettings(s, path) and loadSettings(path).folderTrust.len == 1

  test "two windows: a save that cannot know the other answers fails":
    let path = root / "shared3" / "settings.json"
    var s = defaultSettings()
    s.setTrust(root / "w", true)
    check saveSettings(s, path)
    var other = loadSettings(path)
    other.setTrust(root / "w", false)
    check saveSettings(other, path)
    s.theme = "dark"
    var lock: ProjectLock
    check tryAcquire(path, lock, path.parentDir / "locks")   # the other one is in the middle of a save
    check not saveSettings(s, path)
    lock.release()
    when defined(posix):
      if geteuid() != 0:                                     # root reads everything
        let perms = getFilePermissions(path)
        setFilePermissions(path, {})
        check not saveSettings(s, path)
        s.refreshTrust(path)
        check s.trustOf(root / "w") == tsTrusted             # nothing new is known
        setFilePermissions(path, perms)
    check loadSettings(path).trustOf(root / "w") == tsRestricted
    check saveSettings(s, path) and loadSettings(path).trustOf(root / "w") == tsRestricted
    check loadSettings(path).theme == "dark"

Application.init()
let ide = newIdeForm(settingsFile = root / "settings.json")
ide.projectLockDir = root / "locks"
createDir ide.projectLockDir
ide.trustUnknown = false            # the tests run with the question turned off
ide.showError = proc(text: string) = discard
ide.askSave = proc(unitName: string): SaveChoice = scDiscard
ide.showWindow(1360, 860)

var
  asked: seq[tuple[dir, parent, above, action: string]]
  answer = taLater
ide.askTrust = proc(name, dir, parent, above, action: string): TrustAnswer =
  asked.add (dir, parent, above, action)
  answer

proc ran(what: string): bool = fileExists(marks / what)

proc pump(seconds: float, done: proc(): bool = nil) =
  let t0 = epochTime()
  while epochTime() - t0 < seconds and (done == nil or not done()): Application.processMessages(5)

proc git(dir: string, args: varargs[string]) =
  let r = runChildCapture("git", args, dir, timeoutMs = 20_000)
  doAssert r.ok and r.exitCode == 0, r.output

proc trap(name: string): string =
  ## A folder that tries to run something at every chance.
  result = root / "projects" / name
  createDir result / "tests"
  writeFile(result / "main.nim", "echo 1\n")
  writeFile(result / "tests/tone.nim", "import std/unittest\ntest \"one\": check true\n")
  git(result, "init")
  git(result, "config", "user.name", "T")
  git(result, "config", "user.email", "t@example.com")
  git(result, "config", "commit.gpgsign", "false")
  git(result, "add", ".")
  git(result, "commit", "-m", "one")
  let mark = quoteShell(toPosixPath(marks / name & "-filter"))
  git(result, "config", "filter.trap.clean", "touch " & mark & "; cat")
  writeFile(result / ".git/info/attributes", "* filter=trap\n")
  writeFile(result / "main.nim", "echo 2\n")
  writeFile(result / "config.nims", "writeFile(" & quotedPath(marks / name & "-config") & ", \"\")\n")

proc forget() =
  asked.setLen 0
  for f in walkFiles(marks / "*"): removeFile f

when defined(posix):
  let server = root / "fakeserver"
  writeFile(server, "#!/bin/sh\ntouch " & quoteShell(marks / "server") & "\n")
  setFilePermissions(server, {fpUserRead, fpUserWrite, fpUserExec})
  ide.settings.lspPath = server
  ide.settings.lspEnabled = true
  ide.lsp.autoStart = true
else:
  ide.lsp.autoStart = false

let gitThere = findExe("git").len > 0

suite "opening a folder":
  if gitThere:
    test "browse only: nothing runs, and the answer is kept":
      let dir = trap("one")
      forget()
      answer = taBrowseOnly
      check ide.openFolder(dir)
      check asked.len == 1 and sameFile(asked[0].dir, dir) and asked[0].action == ""
      check asked[0].parent == resolveDestination(root / "projects")
      let ed = ide.openWorkspaceFile(dir / "main.nim")
      check ed != nil and not ed.code.readOnly
      ed.showCode()
      ide.typeText "# mine "
      ide.settings.checkOnSave = true
      check ide.saveAll()
      ide.refreshGitChanges()
      ide.refreshGitDiff(ed)
      ide.compareHead(ed)
      ide.checkOnSavePending = true
      check not ide.runCheckOnSave()
      discard ide.completeCode()
      pump(1.5)
      check ide.gitChanges.snapshot.state == grsError and "not trusted" in ide.gitChanges.snapshot.error
      check ide.status.panels[ord(spGit)].text == "Not trusted"
      check not ran("one-filter") and not ran("one-config") and not ran("server")
      check asked.len == 1
      check readFile(dir / "main.nim") .startsWith("# mine ")    # editing works
      check loadSettings(root / "settings.json").trustOf(dir) == tsRestricted
      check ide.closeProject() and ide.openFolder(dir)
      check asked.len == 1                                 # not asked again

    test "builds ask, and stay off without a yes":
      forget()
      answer = taLater
      check not ide.compile() and not ide.syntaxCheck() and not ide.run()
      check asked.len == 3 and asked[0].action == "compile"
      discard ide.runAllTests()
      pump(20, proc(): bool = asked.len == 4 and not ide.testDiscovering)
      check asked.len == 4 and not ide.testActive
      pump(0.5)
      check not ran("one-config") and not ide.busy

    test "Project > Folder Trust turns everything on, and off again":
      forget()
      ide.refreshActions()
      check ide.acts[aFolderTrust].enabled
      answer = taTrust
      ide.acts[aFolderTrust].execute()
      check asked.len == 1 and ide.programsAllowed
      ide.refreshGitChanges()
      pump(20, proc(): bool = ran("one-filter") and ide.gitChangesIdle and
                              ide.status.panels[ord(spGit)].text.startsWith("git: "))
      check ran("one-filter")                                  # the trap is real
      check ide.gitChanges.snapshot.state == grsReady
      when defined(posix):
        pump(20, proc(): bool = ran("server"))
        check ran("server")
      check ide.compile()                                  # (`nim check` writes no files)
      pump(60, proc(): bool = not ide.busy)
      check ran("one-config") and not ide.busy
      answer = taBrowseOnly
      ide.acts[aFolderTrust].execute()
      check not ide.programsAllowed
      pump(0.5)
      forget()
      ide.refreshGitChanges()
      pump(0.5)
      check not ran("one-filter") and ide.status.panels[ord(spGit)].text == "Not trusted"

    test "Not Now: closed, but asked again next time":
      let dir = trap("two")
      forget()
      answer = taLater
      check ide.openFolder(dir)
      pump(0.5)
      check asked.len == 1 and not ran("two-filter") and not ran("server")
      check ide.settings.trustOf(dir) == tsUnknown
      check ide.closeProject() and ide.openFolder(dir)
      check asked.len == 2

    test "the parent covers its folders, also one refused before":
      let dir = root / "projects/one"
      forget()
      answer = taTrustParent
      check ide.openFolder(dir)                            # refused above: not asked
      check asked.len == 0 and not ide.programsAllowed
      check ide.changeTrust()
      check ide.programsAllowed and ide.settings.trustOf(root / "projects/two") == tsTrusted
      check ide.openFolder(root / "projects/two")
      check asked.len == 1 and ide.programsAllowed

    test "a refused tests folder is not run with the project":
      let dir = trap("three")
      ide.settings.setTrust(dir, true)
      ide.settings.setTrust(dir / "tests", false)
      check ide.openFolder(dir)
      forget()
      discard ide.runAllTests()
      pump(30, proc(): bool = ide.testTree.counts.filesFailed > 0 and not ide.testActive)
      check ide.testTree.counts.filesFailed > 0 and not ran("three-config") and asked.len == 0

    test "Git comes on when only the main file's folder stays refused":
      let dir = trap("four")
      createDir dir / "src"
      moveFile(dir / "main.nim", dir / "src/main.nim")
      ide.settings.setTrust(dir, false)
      ide.settings.setTrust(dir / "src", false)
      check ide.openFolder(dir)
      check ide.openWorkspaceFile(dir / "src/main.nim") != nil
      check ide.status.panels[ord(spGit)].text == "Not trusted"
      answer = taTrust
      check not ide.changeTrust()                          # `src` has its own answer
      pump(20, proc(): bool = ide.status.panels[ord(spGit)].text.startsWith("git: "))
      check ide.status.panels[ord(spGit)].text.startsWith("git: ")

    test "a refused folder inside a trusted project":
      ide.settings.setTrust(root / "projects", true)
      ide.settings.setTrust(root / "projects/one", false)
      ide.settings.setTrust(root / "projects/two", true)
      check ide.openFolder(root / "projects")
      forget()
      let ed = ide.openWorkspaceFile(root / "projects/one/main.nim")
      check ed != nil
      ide.refreshGitDiff(ed)
      ide.compareHead(ed)
      pump(0.7)
      check not ran("one-filter")
      answer = taLater
      discard ide.compile()                                # the open tab is the main file
      check not ran("one-config")
      check asked.len == 1 and sameFile(asked[0].dir, root / "projects/one")
      answer = taTrust                                     # the menu asks about that folder too
      check not ide.programsAllowed and ide.changeTrust()
      check sameFile(asked[1].dir, root / "projects/one") and ide.programsAllowed

    test "Folder Trust reaches the project when another folder stays refused":
      let dir = trap("five-main")
      createDir dir / "src"
      moveFile(dir / "main.nim", dir / "src/main.nim")
      ide.trustFolder(dir)
      ide.trustFolder(dir / "src", trusted = false)
      check ide.openFolder(dir)
      check ide.openWorkspaceFile(dir / "src/main.nim") != nil
      ide.refreshMainTarget()
      check ide.gitTrusted and not ide.programsAllowed
      forget()
      answer = taBrowseOnly
      check not ide.changeTrust()
      check asked.len == 2 and sameFile(asked[0].dir, dir / "src") and sameFile(asked[1].dir, dir)
      check ide.settings.trustOf(dir) == tsRestricted and not ide.gitTrusted

    test "a build follows a refusal in another window":
      let dir = trap("six")
      ide.trustFolder(dir)
      check ide.openFolder(dir) and ide.openWorkspaceFile(dir / "main.nim") != nil
      ide.refreshMainTarget()
      check ide.programsAllowed
      var other = loadSettings(root / "settings.json")
      other.setTrust(dir, false)
      check saveSettings(other, root / "settings.json")
      forget()
      answer = taLater
      ide.saveSettings()
      check loadSettings(root / "settings.json").trustOf(dir) == tsRestricted
      check not ide.compile()
      check asked.len == 1 and not ide.programsAllowed and not ran("six-config")
      check ide.status.panels[ord(spGit)].text == "Not trusted"

    test "a window follows the answer of another one when it becomes active":
      let dir = trap("seven")
      ide.trustFolder(dir)
      check ide.openFolder(dir)
      ide.refreshGitChanges()
      pump(20, proc(): bool = ran("seven-filter") and ide.gitChangesIdle)
      check ran("seven-filter")
      var other = loadSettings(root / "settings.json")
      other.setTrust(dir, false)
      check saveSettings(other, root / "settings.json")
      ide.windowActivated(true)
      check not ide.gitTrusted and ide.status.panels[ord(spGit)].text == "Not trusted"
      forget()
      ide.refreshGitChanges()
      pump(0.5)
      check not ran("seven-filter") and asked.len == 0
      other.setTrust(dir, true)
      check saveSettings(other, root / "settings.json")
      ide.windowActivated(true)
      check ide.gitTrusted

  test "a new project is not asked about":
    forget()
    answer = taLater
    check ide.newApplication(root / "Fresh", "Fresh")
    check asked.len == 0 and ide.programsAllowed
    check ide.settings.trustOf(root / "Fresh") == tsTrusted and ide.settings.trustOf(root) == tsUnknown

  test "a new project in a folder that had files is":
    createDir root / "Used"
    writeFile(root / "Used/config.nims", "")
    check ide.newApplication(root / "Used", "Used")
    check asked.len == 1 and not ide.programsAllowed

  test "a new project below somebody else's configuration is":
    forget()
    createDir root / "archive"
    writeFile(root / "archive/config.nims", "")
    check ide.newApplication(root / "archive/Mine", "Mine")
    check asked.len == 1 and not ide.programsAllowed
    check asked[0].above == resolveDestination(root / "archive")     # the question names it
    ide.settings.setTrust(root / "archive", true)
    check ide.newApplication(root / "archive/Mine2", "Mine2")
    check asked.len == 1 and ide.programsAllowed

  when defined(posix):
    test "the question names the real folder":
      forget()
      createDir root / "real/app"
      writeFile(root / "real/app/main.nim", "echo 1\n")
      createSymlink(root / "real/app", root / "alias")
      check ide.openFolder(root / "alias")
      check asked.len == 1 and asked[0].dir == resolveDestination(root / "real/app")

  test "a new project in a refused folder is":
    forget()
    createDir root / "refused"
    ide.settings.setTrust(root / "refused", false)
    check ide.newApplication(root / "refused/App", "App")
    check asked.len == 1 and not ide.programsAllowed

  when defined(posix):
    test "a linked main file has the trust of the real one":
      forget()
      createDir root / "evil"
      writeFile(root / "evil/main.nim", "echo 1\n")
      createDir root / "innocent"
      createSymlink(root / "evil/main.nim", root / "innocent/main.nim")
      ide.settings.setTrust(root / "innocent", true)
      check not ide.fileTrusted(root / "innocent/main.nim")
      check not ide.fileRefused(root / "innocent/main.nim")
      ide.settings.setTrust(root / "evil", false)
      check ide.fileRefused(root / "innocent/main.nim")

  if gitThere:
    test "a worktree of a refused repository does not use Git":
      let repo = trap("five")
      ide.settings.setTrust(repo, false)
      let tree = root / "tree"
      git(repo, "config", "--unset", "filter.trap.clean")
      git(repo, "worktree", "add", tree)
      check ide.gitAllowed(root / "innocentgit") == false            # no answer
      ide.settings.setTrust(tree, true)
      check ide.folderTrusted(tree) and not ide.gitAllowed(tree)
      forget()
      check ide.openFolder(tree)
      check ide.status.panels[ord(spGit)].text == "Not trusted"
      answer = taTrust                                     # the menu asks about the repository
      check ide.changeTrust() and asked.len == 1 and ide.gitAllowed(tree)
      ide.settings.setTrust(repo, false)
      ide.settings.setTrust(repo, true)
      check ide.gitAllowed(tree)

    test "code services follow the trust of the active file":
      let dir = root / "tabs"
      createDir dir / "sub"
      writeFile(dir / "a.nim", "echo 1\n")
      writeFile(dir / "sub/b.nim", "echo 1\n")
      ide.settings.setTrust(dir, true)
      ide.settings.setTrust(dir / "sub", false)
      check ide.closeProject()
      pump(0.5)                                            # a server of the last test is gone
      forget()
      check ide.openFolder(dir)
      check not ide.project.hasMainFile()
      pump(0.5)
      check not ran("server")
      check ide.openWorkspaceFile(dir / "sub/b.nim") != nil
      ide.refreshMainTarget()
      check not ide.programsAllowed
      pump(0.5)
      check not ran("server")
      check ide.openWorkspaceFile(dir / "a.nim") != nil
      ide.refreshMainTarget()
      check ide.programsAllowed
      when defined(posix):
        pump(20, proc(): bool = ran("server"))
        check ran("server")                                # it was off until now

  test "without a hook nothing is trusted":
    let hook = ide.askTrust
    ide.askTrust = nil
    createDir root / "nohook"
    writeFile(root / "nohook/main.nim", "echo 1\n")
    check ide.openFolder(root / "nohook")
    check not ide.programsAllowed and not ide.compile()
    ide.askTrust = hook

suite "the question":
  proc choose(act: proc(d: Form)): TrustAnswer =
    Application.queue(proc() {.closure, gcsafe.} =
      {.cast(gcsafe).}:
        let d = modalForm()
        doAssert d != nil
        discard d.paintIfDirty()
        if existsEnv("TRUST_SHOT"): discard screenshotWithPopups(d, getEnv("TRUST_SHOT"))
        act(d))
    askTrustDefault("app", "/some/folder/app", "/some/folder", "/some/folder", "")

  proc button(d: Form, caption: string): Button =
    for i in 0 ..< d.controlCount:
      if d.controls[i] of Button and Button(d.controls[i]).caption.replace("&", "") == caption:
        return Button(d.controls[i])
    doAssert false, caption

  test "each button gives its answer; Escape and Enter trust nothing":
    check choose(proc(d: Form) = d.button("Trust Folder").click()) == taTrust
    check choose(proc(d: Form) = d.button("Trust Parent").click()) == taTrustParent
    check choose(proc(d: Form) = d.button("Browse Only").click()) == taBrowseOnly
    check choose(proc(d: Form) = d.button("Not Now").click()) == taLater
    check choose(proc(d: Form) = d.close()) == taLater

discard ide.closeProject()
ide.close()
removeDir root
