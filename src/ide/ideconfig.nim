## User settings of the IDE, in `~/.config/nimrad/settings.json`
## (`$XDG_CONFIG_HOME` is honoured):
##
## ```json
## {"recentProjects": ["/home/me/app/app.nimproj"], "theme": "light",
##  "editorFontSize": 13, "editorFontFamily": "", "editorTabWidth": 2,
##  "editorInsertSpaces": true, "editorLineNumbers": true, "nimPath": "nim", "layout": "", "showHints": false, "terminalHistory": false,
##  "recordTerminalHistory": true, "recordClipboardHistory": true, "clipboardMaxBytes": 65536,
##  "terminalKeys": "shared",
##  "lspEnabled": true, "lspPath": "", "lspTimeoutMs": 15000,
##  "autoComplete": true, "autoCompleteDelayMs": 150, "autoCompleteMinChars": 2,
##  "editorShowIndentGuides": true, "editorShowWhitespace": false,
##  "editorHighlightCurrentLine": true, "editorHighlightBrackets": true,
##  "editorCodeFolding": true, "editorEnsureTrailingNewline": true,
##  "colorScheme": "one-dark", "tokenOverrides": {"keyword": {"color": "#ff8800", "bold": true}},
##  "styleCheck": false, "checkOnSave": false, "formatter": "nimpretty", "formatOnSave": false, "showNotices": true,
##  "recoveryEnabled": true, "historyEnabled": true, "historyMaxVersions": 50,
##  "historyMaxDays": 30, "historyMaxMB": 50, "splitCodeLeft": false,
##  "inspectorNameWidth": 180, "lockControls": false,
##  "window": {"x": 100, "y": 60, "w": 1360, "h": 860, "maximized": false},
##  "codeTemplates": [{"name": "log", "description": "echo a line", "code": "echo \"|\""}],
##  "sessions": [{"project": "/home/me/app/app.nimproj", "units": ["app", "unit1"], "active": "unit1",
##                "views": {"unit1": "split"}}],
##  "profileStates": [{"project": "/home/me/app/app.nimproj", "active": "release", "lastRun": "release",
##                     "lastRunName": "Release", "lastRunFingerprint": "{...}",
##                     "approvedOutside": ["/data/out/app/release"]}],
##  "folderTrust": [{"folder": "/home/me", "trusted": true}]}
## ```
##
## `folderTrust` holds the user's answers to "do you trust this folder?"; an entry
## covers everything inside it, and the nearest one counts (`trustOf`). Two NimRAD
## windows share the file, so a save writes only the answers given in its own
## window and keeps the others as they are on disk (`mergeTrust`).
##
## `sessions` remember which units were open in a project when it was closed
## (most recent first, at most `MaxSessions`), so reopening it brings them back;
## `views` keeps how each open form was shown (`design`, `code` or `split`);
## the `.nimproj` itself stays free of editor state.
##
## `profileStates` keep each user's own build-profile state per project (most
## recent first, at most `MaxProfileStates`): the active profile, the last-run
## profile and the fingerprint of its configuration at that run (what Rerun Last
## compares). The profile definitions are shared and stay in the `.nimproj`.
## `approvedOutside` lists the resolved output and nimcache folders outside the
## project that this user allowed it to build into (the IDE keeps every folder the project's profiles use and at most
## `MaxApprovedFolders` others, the newest); a folder that resolves elsewhere needs a new approval.
##
## `tokenOverrides` change single token kinds of the color scheme: the key is a
## `colorschemes.tokenKey` and each entry only has the fields it changes
## (`color` as `#rrggbb`, `bold`, `italic`); unknown keys and empty entries are
## dropped.
##
## `codeTemplates` are the user's own Ctrl+J templates (`codeinsight`: `|` is
## where the caret goes); an entry without a name made of letters, digits and
## `_`, or without code, is ignored.
##
## `loadSettings` never fails: a missing or corrupt file, or a field of the
## wrong type, gives the default for that field. A file that is not a JSON
## object (or cannot be read) is first moved aside to `settings.json.bak`
## (`backupPath`), so saving the defaults later cannot wipe it. `saveSettings` writes through
## a temporary file so a crash cannot leave half a file.

import std/[json, os, strutils, sequtils, tables]
import nimvcl/graphics/color
from nimvcl/controls/highlight import TokenKind
import ./[fileio, colorschemes, buildprofiles, projlock]
export TokenOverride, BuildProfile

const
  MaxRecent* = 10
  MaxSessions* = 20
  MaxProfileStates* = 50
  MaxFolderStates* = 32
  MaxApprovedFolders* = 16       ## unused approved folders kept per project
  MaxLoadedApprovedFolders* = 512  ## sanity limit when reading; the IDE prunes unused ones itself
  MaxSessionUnits = 200
  DefaultFontSize* = 13
  DefaultTabWidth* = 2
  MinWindowW* = 480              ## smaller saved windows are ignored
  MinWindowH* = 320
  DefaultLspTimeoutMs* = 15000
  MinLspTimeoutMs* = 1000
  MaxLspTimeoutMs* = 120000
  DefaultAutoCompleteDelayMs* = 150
  MinAutoCompleteDelayMs* = 0
  MaxAutoCompleteDelayMs* = 2000
  DefaultAutoCompleteMinChars* = 2
  DefaultColorScheme* = "default"
  DefaultFormatter* = "nimpretty"
  MinAutoCompleteMinChars* = 1
  DefaultClipboardMaxBytes* = 64 * 1024   ## larger clipboard texts are not recorded
  MinClipboardMaxBytes* = 1024
  MaxClipboardMaxBytes* = 16 * 1024 * 1024
  MaxAutoCompleteMinChars* = 8
  DefaultHistoryMaxVersions* = 50     ## versions kept per file (local history)
  MinHistoryMaxVersions* = 1
  MaxHistoryMaxVersions* = 1000
  DefaultHistoryMaxDays* = 30         ## older versions are deleted
  MinHistoryMaxDays* = 1
  MaxHistoryMaxDays* = 3650
  DefaultHistoryMaxMB* = 50           ## per project; the oldest versions go first
  MinHistoryMaxMB* = 1
  MaxHistoryMaxMB* = 10_000

type
  Settings* = object
    recentProjects*: seq[string]   ## most recent first, at most `MaxRecent`
    theme*: string                 ## "light" or "dark"
    editorFontSize*: int
    editorFontFamily*: string      ## "" = the theme's monospace font
    editorTabWidth*: int           ## 1 .. 16
    editorInsertSpaces*: bool      ## Tab inserts spaces instead of a tab character
    editorLineNumbers*: bool       ## line numbers in the gutter
    nimPath*: string               ## the compiler to run ("nim" = look in PATH)
    designLayout*: string          ## previous dock arrangement while Code Layout is active
    layout*: string                ## docking layout string (opaque to this module)
    folderLayout*: string          ## the dock arrangement used while editing code in a folder workspace
    showHints*: bool               ## compiler hints are requested and listed
    lockControls*: bool            ## Edit > Lock Controls, for every form designer
    terminalHistory*: bool         ## the Terminal shows its history list
    when not defined(nimradNoAi):
      aiEnabled*: bool  ## User opt-in, independent of project trust.
      aiBase: bool      # Last saved choice in this window.
      aiLimit*: string  ## Dollars per session for services billed by use. Empty is none allowed.
    recordTerminalHistory*: bool   ## commands are remembered (and saved), shown or not
    terminalKeys*: string          ## while a program runs in the Terminal: "shared" or "program" (all keys)
    recordClipboardHistory*: bool  ## clipboard texts are remembered (in memory), shown or not
    clipboardMaxBytes*: int        ## a longer clipboard text is not remembered (`MinClipboardMaxBytes .. MaxClipboardMaxBytes`)
    lspEnabled*: bool              ## use the language server (nimlangserver)
    lspPath*: string               ## the language server to run ("" = look for nimlangserver)
    lspTimeoutMs*: int             ## a request gives up after this long (`MinLspTimeoutMs .. MaxLspTimeoutMs`)
    autoComplete*: bool            ## the completion list opens by itself while typing
    autoCompleteDelayMs*: int      ## after this pause (`MinAutoCompleteDelayMs .. MaxAutoCompleteDelayMs`)
    autoCompleteMinChars*: int     ## once the word has this many characters (`MinAutoCompleteMinChars .. MaxAutoCompleteMinChars`)
    inspectorNameWidth*: int      ## of the name column in the Object Inspector (0: default)
    window*: WindowState           ## where the main window was (w = 0: never saved)
    codeTemplates*: seq[UserTemplate]  ## the user's own code templates (Ctrl+J)
    sessions*: seq[Session]        ## the open units of closed projects, most recent first
    profileStates*: seq[ProfileState]  ## personal build-profile state per project, most recent first
    folderStates*: seq[FolderState]    ## per-folder preferences (main file, build profiles, run args), most recent first
    folderTrust*: seq[FolderTrust]     ## which folders may start programs, most recent answer first
    trustBase*: seq[FolderTrust]       ## `folderTrust` when it last matched the file: what differs was answered here since
    editorShowIndentGuides*: bool  ## vertical lines at each indentation level
    editorShowWhitespace*: bool    ## dots for spaces, arrows for tabs
    editorHighlightCurrentLine*: bool
    editorHighlightBrackets*: bool ## the bracket matching the one at the caret
    editorCodeFolding*: bool       ## fold markers in the gutter
    editorShowMinimap*: bool       ## compact code overview strip on the right edge
    editorStickyScroll*: bool      ## pin the enclosing block headers at the top while scrolling
    editorEnsureTrailingNewline*: bool  ## a saved file ends with a line break
    colorScheme*: string           ## a `colorschemes` id ("default" follows the theme)
    tokenOverrides*: Table[string, TokenOverride]  ## by `tokenKey`, on top of the scheme
    styleCheck*: bool              ## builds pass `--styleCheck:hint`
    checkOnSave*: bool             ## a save runs Syntax Check (when the language server is off)
    formatter*: string             ## "nimpretty", "nph" or "none"
    formatOnSave*: bool            ## a save formats the unit first
    showNotices*: bool             ## a pop-up when a build ends or something needs attention
    recoveryEnabled*: bool         ## unsaved work is copied now and then (`recovery`)
    historyEnabled*: bool          ## every save also keeps the saved version (`localhistory`)
    historyMaxVersions*: int       ## per file (`MinHistoryMaxVersions .. MaxHistoryMaxVersions`)
    historyMaxDays*: int           ## older versions go (`MinHistoryMaxDays .. MaxHistoryMaxDays`)
    historyMaxMB*: int             ## per project (`MinHistoryMaxMB .. MaxHistoryMaxMB`)
    splitCodeLeft*: bool           ## split view puts code on the left and designer on the right (default: designer left)
    starterDismissed*: bool        ## first-run starter project strip was dismissed

  ViewMode* = tuple[unit, mode: string]   ## mode: "design", "code" or "split"
  Session* = tuple[project: string, units: seq[string], active: string, views: seq[ViewMode]]
    ## The units open in a project (tab order) and the one that was active.

  ProfileState* = tuple[project, active, lastRun, lastRunName, lastRunFingerprint: string,
                        approvedOutside: seq[string]]
    ## A user's build-profile state in one project: the active profile ID ("" = Debug),
    ## the last-run profile ID and its name and configuration fingerprint at that run,
    ## and the resolved folders outside the project this user approved for builds.

  FolderState* = object
    ## User-persisted preferences for a folder-backed workspace (no `.nimproj`).
    root*: string
    mainFile*: string
    buildProfiles*: seq[BuildProfile]
    runArgs*: seq[string]

  FolderTrust* = tuple[folder: string, trusted: bool]
    ## An answer for `folder` (resolved, see `setTrust`) and everything in it.
  TrustState* = enum tsUnknown, tsTrusted, tsRestricted

  UserTemplate* = tuple[name, description, code: string]

  WindowState* = tuple[x, y, w, h: int, maximized: bool]
    ## Position and size of the window when it is not maximized, and whether it was.

proc defaultSettings*(): Settings =
  Settings(theme: "light", editorFontSize: DefaultFontSize, editorTabWidth: DefaultTabWidth,
           editorInsertSpaces: true, editorLineNumbers: true, nimPath: "nim",
           lspEnabled: true, lspPath: "", lspTimeoutMs: DefaultLspTimeoutMs,
           terminalHistory: false, recordTerminalHistory: true, terminalKeys: "shared",
           recordClipboardHistory: true,
           clipboardMaxBytes: DefaultClipboardMaxBytes, autoComplete: true, autoCompleteDelayMs: DefaultAutoCompleteDelayMs,
           autoCompleteMinChars: DefaultAutoCompleteMinChars,
           editorShowIndentGuides: true, editorShowWhitespace: false,
           editorHighlightCurrentLine: true, editorHighlightBrackets: true,
           editorCodeFolding: true, editorShowMinimap: false, editorStickyScroll: true, editorEnsureTrailingNewline: true,
           colorScheme: DefaultColorScheme, styleCheck: false, checkOnSave: false,
           formatter: DefaultFormatter, formatOnSave: false, showNotices: true,
           recoveryEnabled: true, historyEnabled: true,
           historyMaxVersions: DefaultHistoryMaxVersions, historyMaxDays: DefaultHistoryMaxDays,
           historyMaxMB: DefaultHistoryMaxMB, splitCodeLeft: false, starterDismissed: false)

proc normalizeFormatter*(s: string): string =
  ## "nimpretty", "nph" or "none" (anything else).
  case s.strip.toLowerAscii
  of "nimpretty": "nimpretty"
  of "nph": "nph"
  else: "none"

proc normalizeColorScheme*(id: string): string =
  ## A known scheme id, or "default".
  let needle = id.strip.toLowerAscii
  for sc in builtinSchemes():
    if sc.id == needle: return sc.id
  DefaultColorScheme

proc cleanTokenOverrides*(t: Table[string, TokenOverride]): Table[string, TokenOverride] =
  ## Canonical keys (`tokenKey`), valid colors only, no empty entries.
  for key, ov in t:
    var k: TokenKind
    if not parseTokenKey(key, k): continue
    var o = ov
    var c: Color
    o.color = if o.color.strip.len > 0 and parseHexColor(o.color, c): formatHexColor(c) else: ""
    if not o.hasBold: o.bold = false
    if not o.hasItalic: o.italic = false
    if o.color.len > 0 or o.hasBold or o.hasItalic:
      result[tokenKey(k)] = o

proc tokenOverridesJson(t: Table[string, TokenOverride]): JsonNode =
  result = newJObject()
  for key, ov in cleanTokenOverrides(t):
    let e = newJObject()
    if ov.color.len > 0: e["color"] = %ov.color
    if ov.hasBold: e["bold"] = %ov.bold
    if ov.hasItalic: e["italic"] = %ov.italic
    result[key] = e

const LegacySettingsDirName* = "nimvcl-ide"   ## the folder before the rename to NimRAD

proc settingsDir*(): string = getConfigDir() / "nimrad"
proc settingsPath*(): string = settingsDir() / "settings.json"

proc addRecent*(s: var Settings, projectPath: string) =
  ## Moves `projectPath` to the front (no duplicates, capped at `MaxRecent`).
  var l = @[projectPath]
  for p in s.recentProjects:
    if p != projectPath and l.len < MaxRecent: l.add p
  s.recentProjects = l

proc removeRecent*(s: var Settings, projectPath: string) =
  var l: seq[string]
  for p in s.recentProjects:
    if p != projectPath: l.add p
  s.recentProjects = l

proc rememberSession*(s: var Settings, project: string, units: seq[string], active: string,
                      views: seq[ViewMode] = @[]) =
  ## Keeps the open units of `project` and how its forms were shown (replacing
  ## its earlier entry, which moves to the front); no units forgets the project.
  var l: seq[Session]
  if units.len > 0: l.add (project, units, active, views)
  for e in s.sessions:
    if e.project != project and l.len < MaxSessions: l.add e
  s.sessions = l

proc profileStateOf*(s: Settings, project: string): ProfileState =
  ## The remembered state of `project`; all fields empty when there is none.
  for e in s.profileStates:
    if e.project == project: return e
  result.project = project

proc rememberProfileState*(s: var Settings, st: ProfileState) =
  ## Keeps `st` for its project (moving it to the front); an empty state (no
  ## profile ever chosen or run) forgets the project. An explicit "debug" is kept:
  ## it tells a deliberate choice from "nothing chosen yet"; an approved folder
  ## is state too.
  var l: seq[ProfileState]
  let isDefault = st.active.len == 0 and st.lastRun.len == 0 and st.approvedOutside.len == 0
  if not isDefault: l.add st
  for e in s.profileStates:
    if e.project != st.project and l.len < MaxProfileStates: l.add e
  s.profileStates = l

proc isEmptyFolderState(st: FolderState): bool =
  st.mainFile.len == 0 and st.buildProfiles.len == 0 and st.runArgs.len == 0

proc folderStateOf*(s: Settings, root: string): FolderState =
  ## The remembered preferences of folder `root`; empty fields when there are none.
  for e in s.folderStates:
    if e.root == root: return e
  FolderState(root: root)

proc rememberFolderState*(s: var Settings, st: FolderState) =
  ## Keeps `st` for its folder root (moving it to the front, capped at
  ## `MaxFolderStates`); an empty state forgets the folder.
  if st.root.len == 0: return
  var entry = st
  entry.mainFile = toPosixPath(entry.mainFile.strip)
  var l: seq[FolderState] = @[]
  if not entry.isEmptyFolderState: l.add entry
  for e in s.folderStates:
    if e.root != entry.root and l.len < MaxFolderStates: l.add e
  s.folderStates = l

proc clearFolderState*(s: var Settings, root: string) =
  ## Removes any stored preferences for folder `root`.
  var l: seq[FolderState] = @[]
  for e in s.folderStates:
    if e.root != root: l.add e
  s.folderStates = l

proc setFolderMainFile*(s: var Settings, root, mainFile: string) =
  ## Updates the explicit main-file override for folder `root` (empty clears it).
  var st = s.folderStateOf(root)
  st.mainFile = toPosixPath(mainFile.strip)
  s.rememberFolderState(st)

proc setFolderBuildProfiles*(s: var Settings, root: string, profiles: seq[BuildProfile]) =
  ## Updates the build profiles stored for folder `root` (empty clears them).
  var st = s.folderStateOf(root)
  st.buildProfiles = if profiles.len > 0: normalizeBuildProfiles(profiles) else: @[]
  s.rememberFolderState(st)

proc setFolderRunArgs*(s: var Settings, root: string, runArgs: seq[string]) =
  ## Updates the program run arguments stored for folder `root` (empty clears them).
  var st = s.folderStateOf(root)
  st.runArgs = runArgs
  s.rememberFolderState(st)

proc trustOf*(s: Settings, dir: string): TrustState =
  ## The user's answer for `dir`: that of the nearest folder around it, so that a
  ## single folder can differ from its parent. Links are resolved first: a link in
  ## a trusted folder does not make its target trusted.
  result = tsUnknown
  if dir.len == 0 or s.folderTrust.len == 0: return
  let path = resolveDestination(dir)
  var nearest = -1
  for e in s.folderTrust:
    if e.folder.len > nearest and insideDestination(path, e.folder):
      nearest = e.folder.len
      result = if e.trusted: tsTrusted else: tsRestricted

proc setTrust*(s: var Settings, dir: string, trusted: bool) =
  ## Remembers the answer for `dir`, in place of an earlier one for the same folder.
  ## There is no limit: a dropped refusal could turn into the trust of a parent.
  let folder = resolveDestination(dir)
  var l = @[(folder: folder, trusted: trusted)]
  for e in s.folderTrust:
    if not sameDestination(e.folder, folder): l.add e
  s.folderTrust = l

proc moveTrust*(s: var Settings, oldDir, newDir: string): bool =
  ## A folder was renamed: the answers for it and for folders in it go with it, or
  ## one that is not trusted would get the answer of its parent. Resolved paths;
  ## false when there was nothing to move.
  var l: seq[FolderTrust] = @[]
  for e in s.folderTrust:
    # not resolved again (as `setTrust` does): a folder that was replaced by a
    # link since must not hand its trust to the target
    if isAt(e.folder, oldDir): l.add (movedPath(e.folder, oldDir, newDir), e.trusted)
  if l.len == 0: return false
  let moved = l.len
  for e in s.folderTrust:
    if isAt(e.folder, oldDir): continue
    var replaced = false
    for i in 0 ..< moved:
      if sameDestination(l[i].folder, e.folder): replaced = true
    if not replaced: l.add e
  s.folderTrust = l
  true

proc mergeTrust*(mine, base, disk: seq[FolderTrust]): seq[FolderTrust] =
  ## The answers in the file with what this window changed since `base`. An older
  ## copy in memory never replaces an answer another window wrote.
  if mine == base: return disk
  result = mine.filterIt(it notin base)
  let changed = result.len
  for e in disk:
    if e in base and e notin mine: continue        # taken back or flipped here
    var answered = false
    for i in 0 ..< changed:
      if sameDestination(result[i].folder, e.folder): answered = true
    if not answered: result.add e

proc parseTrust(j: JsonNode): seq[FolderTrust] =
  result = @[]
  if j.kind != JArray: return
  for e in j:
    if e.kind == JObject and
        e.hasKey("folder") and e["folder"].kind == JString and e["folder"].getStr.isAbsolute and
        e.hasKey("trusted") and e["trusted"].kind == JBool:
      result.add (normalizedPath(e["folder"].getStr),   # `trustOf` compares lengths
                  e["trusted"].getBool)

proc sharedSettings(s: Settings, path: string): tuple[trust: seq[FolderTrust], ai: bool] =
  ## The answers in the file; those last known when it has none. Raises when the
  ## file is there but cannot be read: what it says is not known then.
  result = (s.trustBase, false)
  if not fileExists(path): return
  let text = readFile(path)
  try:
    let j = parseJson(text)
    if j.kind == JObject:
      if j.hasKey("folderTrust"): result.trust = parseTrust(j["folderTrust"])
      result.ai = j{"aiEnabled"}.getBool(false)
  except CatchableError: discard

proc refreshTrust*(s: var Settings, path = settingsPath()) =
  ## Takes over the answers other windows wrote since. Answers of this window
  ## that could not be saved yet stay.
  var disk: seq[FolderTrust] = @[]
  try:
    let shared = s.sharedSettings(path)
    disk = shared.trust
    when not defined(nimradNoAi):
      if s.aiEnabled == s.aiBase:
        s.aiEnabled = shared.ai
        s.aiBase = shared.ai
  except CatchableError: return
  s.folderTrust = mergeTrust(s.folderTrust, s.trustBase, disk)
  s.trustBase = disk

proc folderStateJson(e: FolderState): JsonNode =
  result = %*{"root": e.root}
  if e.mainFile.len > 0: result["mainFile"] = %e.mainFile
  if e.buildProfiles.len > 0:
    var arr = newJArray()
    for p in e.buildProfiles: arr.add profileToJson(p)
    result["buildProfiles"] = arr
  if e.runArgs.len > 0: result["runArgs"] = %e.runArgs

proc profileStateJson(e: ProfileState): JsonNode =
  result = %*{"project": e.project, "active": e.active, "lastRun": e.lastRun,
              "lastRunName": e.lastRunName, "lastRunFingerprint": e.lastRunFingerprint}
  if e.approvedOutside.len > 0: result["approvedOutside"] = %e.approvedOutside

proc sessionJson(e: Session): JsonNode =
  result = %*{"project": e.project, "units": e.units, "active": e.active}
  if e.views.len > 0:
    let v = newJObject()
    for (u, m) in e.views: v[u] = %m
    result["views"] = v

proc sessionOf*(s: Settings, project: string): Session =
  ## What was open in `project`; no units when nothing is remembered.
  for e in s.sessions:
    if e.project == project: return e

proc backupPath*(path: string): string =
  ## Where `loadSettings` keeps a settings file it cannot use: `<path>.bak`, or
  ## `<path>.bak1`, `.bak2`, ... so an earlier backup is never overwritten.
  result = path & ".bak"
  var n = 1
  while (fileExists(result) or symlinkExists(result)) and n < 1000:
    result = path & ".bak" & $n
    inc n

proc backupCorrupt(path: string) =
  ## Moves an unusable settings file aside, so the next `saveSettings` does
  ## not silently replace the user's projects, templates and sessions.
  if not fileExists(path): return
  try: moveFile(path, backupPath(path))
  except CatchableError: discard

proc loadSettings*(path = settingsPath()): Settings =
  result = defaultSettings()
  if not fileExists(path): return
  var j: JsonNode
  try:
    j = parseJson(readFile(path))
  except CatchableError:
    backupCorrupt(path)
    return
  if j.kind != JObject:
    backupCorrupt(path)
    return
  if j.hasKey("recentProjects") and j["recentProjects"].kind == JArray:
    for e in j["recentProjects"]:
      if e.kind == JString and e.getStr.len > 0 and e.getStr notin result.recentProjects and
         result.recentProjects.len < MaxRecent:
        result.recentProjects.add e.getStr
  if j.hasKey("theme") and j["theme"].kind == JString and j["theme"].getStr.len > 0:
    result.theme = j["theme"].getStr
  if j.hasKey("editorFontSize") and j["editorFontSize"].kind == JInt:
    let n = j["editorFontSize"].getInt
    if n in 6 .. 96: result.editorFontSize = n
  if j.hasKey("editorFontFamily") and j["editorFontFamily"].kind == JString:
    result.editorFontFamily = j["editorFontFamily"].getStr.strip
  if j.hasKey("editorTabWidth") and j["editorTabWidth"].kind == JInt:
    let n = j["editorTabWidth"].getInt
    if n in 1 .. 16: result.editorTabWidth = n
  if j.hasKey("inspectorNameWidth") and j["inspectorNameWidth"].kind == JInt:
    let n = j["inspectorNameWidth"].getInt
    if n in 60 .. 2000: result.inspectorNameWidth = n
  if j.hasKey("nimPath") and j["nimPath"].kind == JString and j["nimPath"].getStr.strip.len > 0:
    result.nimPath = j["nimPath"].getStr.strip
  if j.hasKey("layout") and j["layout"].kind == JString:
    result.layout = j["layout"].getStr
    if result.layout.len > 0 and j.hasKey("designLayout") and j["designLayout"].kind == JString:
      result.designLayout = j["designLayout"].getStr
  if j.hasKey("folderLayout") and j["folderLayout"].kind == JString:
    result.folderLayout = j["folderLayout"].getStr
  if j.hasKey("terminalKeys") and j["terminalKeys"].kind == JString and j["terminalKeys"].getStr == "program":
    result.terminalKeys = "program"
  if j.hasKey("lspPath") and j["lspPath"].kind == JString:
    result.lspPath = j["lspPath"].getStr.strip
  if j.hasKey("lspTimeoutMs") and j["lspTimeoutMs"].kind == JInt:
    result.lspTimeoutMs = j["lspTimeoutMs"].getBiggestInt.clamp(MinLspTimeoutMs.BiggestInt, MaxLspTimeoutMs.BiggestInt).int
  if j.hasKey("clipboardMaxBytes") and j["clipboardMaxBytes"].kind == JInt:
    result.clipboardMaxBytes = j["clipboardMaxBytes"].getBiggestInt.clamp(
      MinClipboardMaxBytes.BiggestInt, MaxClipboardMaxBytes.BiggestInt).int
  if j.hasKey("autoCompleteDelayMs") and j["autoCompleteDelayMs"].kind == JInt:
    result.autoCompleteDelayMs = j["autoCompleteDelayMs"].getBiggestInt.clamp(
      MinAutoCompleteDelayMs.BiggestInt, MaxAutoCompleteDelayMs.BiggestInt).int
  if j.hasKey("autoCompleteMinChars") and j["autoCompleteMinChars"].kind == JInt:
    result.autoCompleteMinChars = j["autoCompleteMinChars"].getBiggestInt.clamp(
      MinAutoCompleteMinChars.BiggestInt, MaxAutoCompleteMinChars.BiggestInt).int
  for (key, field, lo, hi) in [("historyMaxVersions", addr result.historyMaxVersions,
                                MinHistoryMaxVersions, MaxHistoryMaxVersions),
                               ("historyMaxDays", addr result.historyMaxDays,
                                MinHistoryMaxDays, MaxHistoryMaxDays),
                               ("historyMaxMB", addr result.historyMaxMB,
                                MinHistoryMaxMB, MaxHistoryMaxMB)]:
    if j.hasKey(key) and j[key].kind == JInt:
      field[] = j[key].getBiggestInt.clamp(lo.BiggestInt, hi.BiggestInt).int
  for (key, field) in [("editorInsertSpaces", addr result.editorInsertSpaces),
                       ("editorLineNumbers", addr result.editorLineNumbers),
                       ("showHints", addr result.showHints),
                       ("lockControls", addr result.lockControls),
                       ("terminalHistory", addr result.terminalHistory),
                       ("recordTerminalHistory", addr result.recordTerminalHistory),
                       ("recordClipboardHistory", addr result.recordClipboardHistory),
                       ("lspEnabled", addr result.lspEnabled),
                       ("autoComplete", addr result.autoComplete),
                       ("editorShowIndentGuides", addr result.editorShowIndentGuides),
                       ("editorShowWhitespace", addr result.editorShowWhitespace),
                       ("editorHighlightCurrentLine", addr result.editorHighlightCurrentLine),
                       ("editorHighlightBrackets", addr result.editorHighlightBrackets),
                       ("editorCodeFolding", addr result.editorCodeFolding),
                       ("editorShowMinimap", addr result.editorShowMinimap),
                       ("editorStickyScroll", addr result.editorStickyScroll),
                       ("editorEnsureTrailingNewline", addr result.editorEnsureTrailingNewline),
                       ("styleCheck", addr result.styleCheck),
                       ("checkOnSave", addr result.checkOnSave),
                       ("formatOnSave", addr result.formatOnSave),
                       ("showNotices", addr result.showNotices),
                       ("recoveryEnabled", addr result.recoveryEnabled),
                       ("historyEnabled", addr result.historyEnabled),
                       ("splitCodeLeft", addr result.splitCodeLeft),
                       ("starterDismissed", addr result.starterDismissed)]:
    if j.hasKey(key) and j[key].kind == JBool: field[] = j[key].getBool
  if j.hasKey("colorScheme") and j["colorScheme"].kind == JString:
    result.colorScheme = normalizeColorScheme(j["colorScheme"].getStr)
  if j.hasKey("formatter") and j["formatter"].kind == JString:
    result.formatter = normalizeFormatter(j["formatter"].getStr)
  if j.hasKey("tokenOverrides") and j["tokenOverrides"].kind == JObject:
    var raw: Table[string, TokenOverride]
    for key, e in j["tokenOverrides"]:
      if e.kind != JObject: continue
      var o: TokenOverride
      if e.hasKey("color") and e["color"].kind == JString: o.color = e["color"].getStr
      if e.hasKey("bold") and e["bold"].kind == JBool:
        o.hasBold = true
        o.bold = e["bold"].getBool
      if e.hasKey("italic") and e["italic"].kind == JBool:
        o.hasItalic = true
        o.italic = e["italic"].getBool
      raw[key] = o
    result.tokenOverrides = cleanTokenOverrides(raw)
  if j.hasKey("codeTemplates") and j["codeTemplates"].kind == JArray:
    for e in j["codeTemplates"]:
      if e.kind != JObject: continue
      proc str(k: string): string =
        if e.hasKey(k) and e[k].kind == JString: e[k].getStr else: ""
      let t: UserTemplate = (str("name").strip, str("description"), str("code"))
      if t.name.len > 0 and t.code.len > 0 and
         t.name.allIt(it in {'a'..'z', 'A'..'Z', '0'..'9', '_'}) and result.codeTemplates.len < 200:
        result.codeTemplates.add t
  if j.hasKey("sessions") and j["sessions"].kind == JArray:
    for e in j["sessions"]:
      if e.kind != JObject or result.sessions.len >= MaxSessions: continue
      let proj = if e.hasKey("project") and e["project"].kind == JString: e["project"].getStr else: ""
      var units: seq[string]
      if e.hasKey("units") and e["units"].kind == JArray:
        for u in e["units"]:
          if u.kind == JString and u.getStr.len > 0 and units.len < MaxSessionUnits: units.add u.getStr
      let active = if e.hasKey("active") and e["active"].kind == JString: e["active"].getStr else: ""
      var views: seq[ViewMode]
      if e.hasKey("views") and e["views"].kind == JObject:
        for u, m in e["views"]:
          if u in units and m.kind == JString and m.getStr in ["design", "code", "split"]:
            views.add (u, m.getStr)
      if proj.len > 0 and units.len > 0 and result.sessions.allIt(it.project != proj):
        result.sessions.add (proj, units, active, views)
  if j.hasKey("profileStates") and j["profileStates"].kind == JArray:
    for e in j["profileStates"]:
      if e.kind != JObject or result.profileStates.len >= MaxProfileStates: continue
      proc str(k: string): string =
        if e.hasKey(k) and e[k].kind == JString: e[k].getStr else: ""
      var approved: seq[string]
      if e.hasKey("approvedOutside") and e["approvedOutside"].kind == JArray:
        for a in e["approvedOutside"]:
          if a.kind == JString and a.getStr.len > 0 and a.getStr notin approved and
             approved.len < MaxLoadedApprovedFolders: approved.add a.getStr
      let st: ProfileState = (str("project"), str("active").strip, str("lastRun").strip,
                              str("lastRunName"), str("lastRunFingerprint"), approved)
      if st.project.len > 0 and result.profileStates.allIt(it.project != st.project):
        result.profileStates.add st
  if j.hasKey("folderStates") and j["folderStates"].kind == JArray:
    for e in j["folderStates"]:
      if e.kind != JObject or result.folderStates.len >= MaxFolderStates: continue
      let root = if e.hasKey("root") and e["root"].kind == JString: e["root"].getStr else: ""
      if root.len == 0 or not result.folderStates.allIt(it.root != root): continue
      let mainFile = if e.hasKey("mainFile") and e["mainFile"].kind == JString:
        toPosixPath(e["mainFile"].getStr.strip)
      else: ""
      var profiles: seq[BuildProfile] = @[]
      if e.hasKey("buildProfiles") and e["buildProfiles"].kind == JArray:
        var seenIds: seq[string] = @[]
        for item in e["buildProfiles"]:
          let parsed = profileFromJson(item)
          if parsed.ok and parsed.prof.id notin seenIds:
            seenIds.add parsed.prof.id
            profiles.add parsed.prof
      if profiles.len > 0:
        profiles = normalizeBuildProfiles(profiles)
      var runArgs: seq[string] = @[]
      if e.hasKey("runArgs") and e["runArgs"].kind == JArray:
        for a in e["runArgs"]:
          if a.kind == JString: runArgs.add a.getStr
      let st = FolderState(root: root, mainFile: mainFile, buildProfiles: profiles, runArgs: runArgs)
      if not st.isEmptyFolderState:
        result.folderStates.add st
  if j.hasKey("folderTrust"):
    result.folderTrust = parseTrust(j["folderTrust"])
  else:
    # settings from before the question existed: what was open then has run already
    for i in countdown(result.recentProjects.high, 0):
      let p = result.recentProjects[i]
      let dir = if p.toLowerAscii.endsWith(".nimproj") and not dirExists(p): p.folderAbove else: p
      # never a drive, the home folder, one above it or the temporary folder:
      # that would be everything
      let real = resolveDestination(dir)
      if p.isAbsolute and folderAbove(real).len > 0 and folderAbove(real) != real and
          not insideDestination(resolveDestination(getHomeDir()), real) and
          not sameDestination(real, resolveDestination(getTempDir())):
        result.setTrust(dir, trusted = true)
  result.trustBase = result.folderTrust
  when not defined(nimradNoAi):
    result.aiEnabled = j{"aiEnabled"}.getBool(false)
    result.aiBase = result.aiEnabled
    let limit = j{"aiLimit"}.getStr()
    if limit.len in 1..9 and limit.allCharsInSet(Digits + {'.'}): result.aiLimit = limit
  if j.hasKey("window") and j["window"].kind == JObject:
    let w = j["window"]
    proc num(k: string, lo, hi: int): int =
      if w.hasKey(k) and w[k].kind == JInt and w[k].getInt in lo .. hi: w[k].getInt
      else: low(int)
    let (x, y, ww, hh) = (num("x", -32000, 32000), num("y", -32000, 32000),
                          num("w", MinWindowW, 20000), num("h", MinWindowH, 20000))
    if low(int) notin [x, y, ww, hh]:           # all four or nothing
      result.window = (x, y, ww, hh, false)
      if w.hasKey("maximized") and w["maximized"].kind == JBool:
        result.window.maximized = w["maximized"].getBool

proc lockSettings(path: string): ProjectLock =
  ## Keeps other windows from saving between the read and the write of a save.
  ## Raises when another one holds it for long: going on could undo its answer. On
  ## a file system without locks the save goes on.
  result = default(ProjectLock)
  try:
    for _ in 1 .. 50:
      if tryAcquire(path, result, path.parentDir / "locks"): return
      sleep 10
  except CatchableError: return
  raise newException(IOError, "another window is writing " & path)

proc saveSettings*(s: var Settings, path = settingsPath()): bool =
  ## Returns false when the file cannot be written, or not without losing what
  ## another window wrote. The folder trust in the file
  ## is merged (`mergeTrust`); `s.folderTrust` itself only follows with
  ## `refreshTrust`, where the caller can act on the change.
  try:
    createDir(parentDir(path))
    var lock = lockSettings(path)
    defer: lock.release()
    let shared = s.sharedSettings(path)
    let trust = mergeTrust(s.folderTrust, s.trustBase, shared.trust)
    let j = %*{"recentProjects": s.recentProjects, "theme": s.theme,
               "editorFontSize": s.editorFontSize, "editorFontFamily": s.editorFontFamily,
               "editorTabWidth": s.editorTabWidth, "editorInsertSpaces": s.editorInsertSpaces,
               "editorLineNumbers": s.editorLineNumbers, "nimPath": s.nimPath,
               "layout": s.layout, "designLayout": s.designLayout, "folderLayout": s.folderLayout, "showHints": s.showHints, "lockControls": s.lockControls, "terminalHistory": s.terminalHistory,
               "recordTerminalHistory": s.recordTerminalHistory, "terminalKeys": s.terminalKeys,
               "recordClipboardHistory": s.recordClipboardHistory,
               "clipboardMaxBytes": s.clipboardMaxBytes,
               "lspEnabled": s.lspEnabled, "lspPath": s.lspPath, "lspTimeoutMs": s.lspTimeoutMs,
               "autoComplete": s.autoComplete, "autoCompleteDelayMs": s.autoCompleteDelayMs,
               "autoCompleteMinChars": s.autoCompleteMinChars,
               "editorShowIndentGuides": s.editorShowIndentGuides,
               "editorShowWhitespace": s.editorShowWhitespace,
               "editorHighlightCurrentLine": s.editorHighlightCurrentLine,
               "editorHighlightBrackets": s.editorHighlightBrackets,
               "editorCodeFolding": s.editorCodeFolding,
               "editorShowMinimap": s.editorShowMinimap,
               "editorStickyScroll": s.editorStickyScroll,
               "editorEnsureTrailingNewline": s.editorEnsureTrailingNewline,
               "colorScheme": s.colorScheme, "tokenOverrides": tokenOverridesJson(s.tokenOverrides),
               "styleCheck": s.styleCheck, "checkOnSave": s.checkOnSave,
               "formatter": s.formatter, "formatOnSave": s.formatOnSave, "showNotices": s.showNotices,
               "recoveryEnabled": s.recoveryEnabled, "historyEnabled": s.historyEnabled,
               "historyMaxVersions": s.historyMaxVersions, "historyMaxDays": s.historyMaxDays,
               "historyMaxMB": s.historyMaxMB, "splitCodeLeft": s.splitCodeLeft,
               "starterDismissed": s.starterDismissed,
               "codeTemplates": s.codeTemplates.mapIt(%*{"name": it.name, "description": it.description, "code": it.code}),
               "sessions": s.sessions.mapIt(sessionJson(it)),
               "profileStates": s.profileStates.mapIt(profileStateJson(it)),
               "folderStates": s.folderStates.mapIt(folderStateJson(it)),
               "folderTrust": trust.mapIt(%*{"folder": it.folder, "trusted": it.trusted}),
               "inspectorNameWidth": s.inspectorNameWidth,
               "window": {"x": s.window.x, "y": s.window.y, "w": s.window.w, "h": s.window.h,
                          "maximized": s.window.maximized}}
    # An unrelated save in a stale window must never restore revoked consent.
    var optIn = shared.ai
    when not defined(nimradNoAi):
      if s.aiEnabled != s.aiBase: optIn = s.aiEnabled
    if optIn: j["aiEnabled"] = %true
    when not defined(nimradNoAi):
      if s.aiLimit.len > 0: j["aiLimit"] = %s.aiLimit
    writeFileAtomic(path, j.pretty & "\n")
    when not defined(nimradNoAi): s.aiBase = s.aiEnabled
    s.trustBase = s.folderTrust
    true
  except CatchableError:
    false

proc migrateLegacySettings*(configDir = getConfigDir()): bool =
  ## One-time move of the settings of the pre-rename IDE (`nimvcl-ide`) to the
  ## `nimrad` folder under `configDir`. Does nothing when the destination already
  ## exists or the old one does not. Returns true when something was moved;
  ## never raises (the IDE then simply starts with defaults).
  let old = configDir / LegacySettingsDirName
  let dest = configDir / "nimrad"
  # On Windows moveDir can replace a regular file at the destination.
  if dirExists(dest) or fileExists(dest) or symlinkExists(dest) or not dirExists(old):
    return false
  try:
    moveDir(old, dest)
    true
  except CatchableError:
    # A concurrent launch may already have migrated the directory.
    # We do not own the destination after a failed move.
    false
