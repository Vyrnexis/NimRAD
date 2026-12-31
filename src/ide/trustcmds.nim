## Folder trust: whether NimRAD may start programs in a folder. Git runs the
## filters of a repository's own configuration, and the Nim tools run its
## `config.nims`, so opening somebody else's folder could run their commands. A
## folder is asked about once; the answers are in the settings
## (`ideconfig.trustOf`). Without trust, reading and editing work; the language
## server, nimsuggest, Git and builds do not start.

import std/[os, sequtils]
when not defined(nimradNoAi): import ./aichat
import ./[ideconfig, icons, ideform, ideeditors, lspcmds, nimsuggest, folderproject, fileio, project,
          messagespanel]

const NotTrustedNote* = "This folder is not trusted: the language server, Git and builds are off. " &
                        "Project > Folder Trust changes that."

proc refreshTrust*(ide: IdeForm) =
  ## Takes over what other NimRAD windows were told, before a decision here.
  ide.settings.refreshTrust(ide.settingsFile)
  when not defined(nimradNoAi): ide.syncChat()

proc trustFolder*(ide: IdeForm, dir: string, trusted = true) =
  ide.refreshTrust()                           # else an answer equal to an old one is no change
  ide.settings.setTrust(dir, trusted)
  when not defined(nimradNoAi): ide.syncChat()
  ide.saveSettings()

proc trustableParent(dir: string): string =
  ## The folder around `dir` (resolved) that can be trusted with one answer; "" when that is
  ## the home folder or above it, or the temporary folder (anybody writes there).
  result = dir.folderAbove
  if result.len == 0 or result == dir or isHomeOrAbove(result) or
      sameDestination(result, resolveDestination(getTempDir())): result = ""

proc configAbove*(ide: IdeForm, dir: string): string =
  ## The folders around `dir` that are not trusted and have a configuration the
  ## Nim tools or Git would use for `dir` as well; "" when there is none. The home
  ## folder is the user's own.
  result = ""
  var cur = resolveDestination(dir)
  while true:
    let up = cur.folderAbove
    if up.len == 0 or up == cur or isHomeOrAbove(up): return
    cur = up
    if ide.folderTrusted(cur): continue
    for name in ["config.nims", "nim.cfg", ".git"]:
      if fileExists(cur / name) or dirExists(cur / name):
        result.add (if result.len > 0: " and " else: "") & cur
        break

proc askAboutTrust*(ide: IdeForm, name, dir: string, action = ""): bool =
  ## Asks about `dir` and remembers the answer. True when `dir` is trusted now.
  if ide.askTrust != nil:
    let dir = resolveDestination(dir)          # the answer is for this folder, not for a link to it
    let parent = trustableParent(dir)
    case ide.askTrust(name, dir, parent, ide.configAbove(dir), action)
    of taLater: discard
    of taBrowseOnly: ide.trustFolder(dir, trusted = false)
    of taTrust: ide.trustFolder(dir)
    of taTrustParent:
      if parent.len > 0:
        # an earlier answer for `dir` alone would win
        ide.refreshTrust()
        ide.settings.folderTrust.keepItIf(not sameDestination(it.folder, dir))
        ide.trustFolder(parent)
  ide.folderTrusted(dir)

proc applyTrust(ide: IdeForm) =
  ## Starts or stops everything that depends on the trust of the open project.
  ide.stopProjectLsp()
  stopSuggest()
  ide.clearGitState()
  ide.startProjectLsp()
  ide.refreshGitBranch()
  for ed in ide.editors: ide.refreshGitDiff(ed)
  ide.refreshActions()

proc followTrust*(ide: IdeForm) =
  ## `refreshTrust` for the open project too: what runs for it stops, or starts,
  ## when the answer in another window was about it.
  let before = ide.programsAllowed
  let gitBefore = ide.gitTrusted
  ide.refreshTrust()
  if ide.programsAllowed != before or ide.gitTrusted != gitBefore: ide.applyTrust()

proc offerTrust*(ide: IdeForm, action: string): bool =
  ## Before a command that starts programs for the open project: true when it
  ## may. Asks when the folder is not trusted (`action`: what for).
  if ide.project == nil: return false
  ide.followTrust()
  if ide.programsAllowed: return true
  let p = ide.project
  var dirs = @[p.dir]
  if p.hasMainFile(): dirs.add [p.mainPath.folderAbove, resolveDestination(p.mainPath).folderAbove]
  let gitBefore = ide.gitTrusted
  for dir in dirs:
    if not ide.folderTrusted(dir) and not ide.askAboutTrust(p.name, dir, action):
      ide.messages.showMessages()
      ide.messages.addNote(NotTrustedNote, icWarning)
      if ide.gitTrusted != gitBefore: ide.applyTrust()    # one yes of the two: Git may run
      ide.say "Cannot " & action & ": the folder is not trusted"
      return false
  ide.applyTrust()
  true

proc changeTrust*(ide: IdeForm): bool =
  ## Project > Folder Trust...: asks again, whatever the answer was. True when
  ## the project is trusted afterwards.
  if ide.project == nil or ide.busy: return false
  ide.followTrust()
  let before = ide.programsAllowed
  let gitBefore = ide.gitTrusted
  let p = ide.project
  var dir = p.dir
  if ide.folderTrusted(p.dir):
    # what is off can be off because of another folder: that of the main file (or
    # of the file it links to), or a repository elsewhere
    if not before:
      dir = p.mainPath.folderAbove
      if ide.folderTrusted(dir): dir = resolveDestination(p.mainPath).folderAbove
    elif not gitBefore: dir = ide.refusedGitDir(p.dir)
  # when that folder stays off, the project's own answer can still be taken back
  if not ide.askAboutTrust(p.name, dir) and dir != p.dir:
    discard ide.askAboutTrust(p.name, p.dir)
  result = ide.programsAllowed
  if result != before or ide.gitTrusted != gitBefore: ide.applyTrust()
  ide.say (if result: "This folder is trusted" else: "This folder is not trusted")
