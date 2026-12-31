## Scoped AI code edits staged through Replace in Files and coordinated history.
## Fails closed on permission, path, redaction, schema, uniqueness or version errors.

when defined(nimradNoAi):
  {.error: "AI-free builds must not import aiedits".}

import std/[algorithm, os, sets, strutils, tables, times]
from std/unicode import validateUtf8
import nimvcl
import ./[aicontext, aidesignpreview, aidesignproposal, aipaths, fileio, findinfiles, ideconfig,
          ideeditors, ideform, lspcmds, mainfile, nimsource, project, reloaddiff, replaceinfiles, strictjson,
          uniteditor]

const
  MaxScopeFiles = 8
  MaxRefsBytes = 4096
  MaxPathBytes = 1024
  MaxFileBytes = 16 * 1024  # Never grant edits to the omitted tail of a truncated attachment.
  MaxReplyBytes* = 64 * 1024
  MaxHunks = 64
  MaxNewFiles = 12

type
  ScopeEntry = object
    relPath: string
    path: string
    key: string
    editor: UnitEditor
    model: CodeModel
    version: int
    original: string
    diskSize: BiggestInt
    diskMtime: times.Time
    diskId: tuple[device: DeviceId, file: FileId]
    fresh: bool   # Does not exist. Its empty original is never a file with no text.
    own: bool     # The main file, which only NimRAD changes, to register new units.

  EditScope* = object
    ## Immutable snapshot of explicitly attached editable `.nim` files and versions.
    project: Project
    root: string
    trust: seq[FolderTrust]
    entries: seq[ScopeEntry]
    manifest: string   # The project file when new units will be registered in it.

  RawHunk = object
    path: string
    oldText: string    # Empty for a new file.
    newText: string
    design: JVal       # A new form, as a design proposal.

  DiskRead = object
    data: string
    size: BiggestInt
    mtime: times.Time
    id: tuple[device: DeviceId, file: FileId]

proc readClosedChecked(root, path, relPath: string): DiskRead =
  # Reuse the inspector's descriptor-relative no-follow walk for every component.
  result = DiskRead()
  try:
    let before = getFileInfo(path, followSymlink = false)
    if before.kind != pcFile or before.isSpecial or before.linkCount != 1 or
        before.size notin 1..MaxFileBytes:
      raise newException(ValueError, "Expected a nonempty file up to 16 KiB: " & relPath)
    let data = readContextFile(root, path)
    let after = getFileInfo(path, followSymlink = false)
    if data.len != before.size or before.id != after.id or before.size != after.size or
        before.lastWriteTime != after.lastWriteTime or after.linkCount != 1:
      raise newException(ValueError, "File changed or unavailable: " & relPath)
    result = DiskRead(data: data, size: before.size, mtime: before.lastWriteTime, id: before.id)
  except OSError:
    raise newException(ValueError, "Cannot read file: " & relPath)

proc checkTextValid(text, relPath: string) =
  if '\0' in text or validateUtf8(text) != -1:
    raise newException(ValueError, "File must be valid UTF-8 without NUL bytes: " & relPath)

proc checkNoSecrets(text, relPath: string) =
  if redactContext(text) != text:
    raise newException(ValueError, "File contains sensitive content and cannot be edited: " & relPath)
  let decoded = decodeFileText(text)
  if decoded != text and redactContext(decoded) != decoded:
    raise newException(ValueError, "File contains sensitive content and cannot be edited: " & relPath)

proc validateRelNimPath(raw: string): string =
  if raw.len == 0 or raw.len > MaxPathBytes:
    raise newException(ValueError, "Invalid @file path length")
  if '\0' in raw or '\r' in raw or '\n' in raw or '\\' in raw:
    raise newException(ValueError, "Invalid characters in @file path")
  if raw.isAbsolute or raw.startsWith("/") or raw.endsWith("/") or
     (raw.len >= 2 and raw[1] == ':'):
    raise newException(ValueError, "Expected project-relative @file path: " & raw)
  let parts = raw.split('/')
  for seg in parts:
    if seg.len == 0 or seg == "." or seg == "..":
      raise newException(ValueError, "Invalid segment in @file path: " & raw)
  if not raw.endsWith(".nim") or parts[^1].len <= 4:
    raise newException(ValueError, "Only .nim files may be attached for editing: " & raw)
  result = raw

proc parseRefPaths(refs: string): seq[string] =
  result = @[]
  if refs.len > MaxRefsBytes:
    raise newException(ValueError, "Attached references exceed size limit")
  if '\0' in refs or validateUtf8(refs) != -1:
    raise newException(ValueError, "Attached references must be valid UTF-8 without NUL bytes")
  for raw in refs.splitLines():
    let line = raw.strip()
    if line.len == 0: continue
    let parts = line.split(' ', 1)
    if parts.len != 2 or parts[0] != "@file":
      raise newException(ValueError, "Only explicit @file relative/path.nim attachments are editable")
    if result.len >= MaxScopeFiles:
      raise newException(ValueError, "Too many @file attachments for one edit scope")
    result.add(validateRelNimPath(parts[1].strip()))
  if result.len == 0:
    raise newException(ValueError, "No @file attachments provided")

proc requireCanEdit(ide: IdeForm): string =
  if ide == nil:
    raise newException(ValueError, "IDE is unavailable")
  ide.settings.refreshTrust(ide.settingsFile)
  if not ide.canRead():
    raise newException(ValueError, "AI edits require AI enabled in a trusted project")
  result = try: canonicalPath(ide.project.dir())
           except OSError:
             raise newException(ValueError, "Project directory is unavailable")
  if result.len == 0:
    raise newException(ValueError, "Project directory is unavailable")

proc findProjectEditor(ide: IdeForm, key, relPath: string): UnitEditor =
  result = nil
  for ed in ide.editors:
    let file = lspFileOf(ed)
    if file.len == 0 or fileKey(file) != key: continue
    if ed.isExternal or (ed.project != ide.project and not ide.isMainEditor(ed)) or
       ed.code == nil or ed.code.model == nil or ed.code.readOnly:
      raise newException(ValueError, "Editor is read-only or unavailable: " & relPath)
    if result != nil:
      raise newException(ValueError, "Multiple editors open for file: " & relPath)
    result = ed

proc checkedFilePath(ide: IdeForm, root, relPath: string): tuple[path, key: string] =
  if not allowedPath(root, relPath):
    raise newException(ValueError, "Path is excluded, symlinked, or not allowed: " & relPath)
  let joined = normalizedPath(absolutePath(relPath, root))
  if not ide.fileTrusted(joined):
    raise newException(ValueError, "File folder is not trusted: " & relPath)
  let canon = try: canonicalPath(joined)
              except OSError:
                raise newException(ValueError, "Cannot resolve file path: " & relPath)
  if canon != joined or not canon.isInside(root):
    raise newException(ValueError, "File escapes project root or crosses a symlink: " & relPath)
  if not ide.fileTrusted(canon):
    raise newException(ValueError, "File folder is not trusted: " & relPath)
  result = (path: canon, key: fileKey(canon))

proc readEditorText(ed: UnitEditor, relPath: string): string =
  let model = ed.code.model
  if model.offsetOf(model.docEnd) > MaxFileBytes:
    raise newException(ValueError, "Open editor exceeds edit size limit: " & relPath)
  result = ed.code.text
  if result.len > MaxFileBytes:
    raise newException(ValueError, "Open editor exceeds edit size limit: " & relPath)
  if '\r' in result:
    raise newException(ValueError, "Open editor contains CR line endings: " & relPath)
  checkTextValid(result, relPath)
  checkNoSecrets(result, relPath)

proc captureEdits*(ide: IdeForm, refs: string): EditScope =
  ## Capture an immutable edit scope for explicitly attached `@file relative/path.nim`
  ## files. Rejects non-`@file` refs, missing/non-`.nim`/excluded/untrusted/symlinked
  ## files, hard links, oversized/binary/invalid-UTF-8 files, and files with secrets.
  let root = ide.requireCanEdit()
  let relPaths = parseRefPaths(refs)
  var seen = initHashSet[string]()
  var entries: seq[ScopeEntry] = @[]
  for rel in relPaths:
    let (path, key) = ide.checkedFilePath(root, rel)
    if seen.containsOrIncl(key):
      raise newException(ValueError, "Duplicate @file attachment: " & rel)
    # Require the file to exist on disk even when open in an editor.
    let diskInfo = try: getFileInfo(path, followSymlink = false)
                   except OSError:
                     raise newException(ValueError, "File does not exist: " & rel)
    if diskInfo.kind != pcFile or diskInfo.isSpecial or diskInfo.linkCount != 1:
      raise newException(ValueError, "Target must be an existing regular file: " & rel)
    let ed = ide.findProjectEditor(key, rel)
    var entry = ScopeEntry(relPath: rel, path: path, key: key, editor: ed)
    if ed != nil:
      let text = readEditorText(ed, rel)
      entry.model = ed.code.model
      entry.version = entry.model.version
      entry.original = text
    else:
      let disk = readClosedChecked(root, path, rel)
      checkTextValid(disk.data, rel)
      checkNoSecrets(disk.data, rel)
      entry.original = disk.data
      entry.diskSize = disk.size
      entry.diskMtime = disk.mtime
      entry.diskId = disk.id
    entries.add(move entry)
  result = EditScope(
    project: ide.project,
    root: root,
    trust: ide.settings.folderTrust,
    entries: move entries)

proc checkedNewPath(ide: IdeForm, root, rel: string): tuple[path, key: string] =
  ## A name that is free, plain and allowed. Configuration can never be created.
  let ext = splitFile(rel).ext
  if rel.len > MaxPathBytes or rel.isAbsolute or ext notin [".nim", ".nif", ".md"] or
      not rel.allCharsInSet(Letters + Digits + {'_', '-', '.', '/'}):
    raise newException(ValueError, "New files must be plain .nim, .nif or .md paths: " & rel)
  for part in rel.split('/'):
    if part.len == 0 or part[0] in {'.', '-'}:
      raise newException(ValueError, "Invalid folder or file name: " & rel)
  if ext != ".md" and not validName(splitFile(rel).name):
    raise newException(ValueError, "Not a valid Nim module name: " & rel)
  result = ide.checkedFilePath(root, rel)
  if fileExists(result.path) or dirExists(result.path) or symlinkExists(result.path):
    raise newException(ValueError, rel & " already exists, so it is not replaced")

proc exists*(ide: IdeForm, rel: string): bool =
  result = fileExists(ide.project.dir() / rel)

func isTest(rel: string): bool =
  result = rel.startsWith("tests/") or rel.startsWith("test/")

proc captureNew*(ide: IdeForm, scope: var EditScope, paths: openArray[string]) =
  ## Allow these files to be created together with the changes already in `scope`. A
  ## form brings its unit. In a project, the main file and the project file join, so
  ## one review and one undo cover the registration too.
  let root = ide.requireCanEdit()
  if scope.entries.len == 0:
    scope = EditScope(project: ide.project, root: root, trust: ide.settings.folderTrust)
  var wanted: seq[string] = @[]
  for rel in paths:
    if rel.endsWith(".nif"):
      if ide.project.isFolder(): raise newException(ValueError, "Forms need a NimRAD project: " & rel)
      let unit = rel.changeFileExt("")
      discard ide.project.newUnitText(unit)   # Its name must be free too.
      if rel.changeFileExt(".nim") notin wanted: wanted.add(rel.changeFileExt(".nim"))
    if rel notin wanted: wanted.add(rel)
  if wanted.len > MaxNewFiles: raise newException(ValueError, "At most " & $MaxNewFiles & " new files at once")
  var units = false
  for rel in wanted:
    let (path, key) = ide.checkedNewPath(root, rel)
    for e in scope.entries:
      if e.key == key: raise newException(ValueError, "Two names for one file: " & rel)
    scope.entries.add(ScopeEntry(relPath: rel, path: path, key: key, fresh: true))
    if rel.endsWith(".nim") and not rel.isTest(): units = true
  if not units or ide.project.isFolder(): return
  if ide.project.projectModified() or ide.project.projectChangedOnDisk():
    raise newException(ValueError, "Save the project first, so new units can be registered in it")
  scope.manifest = ide.project.savedText()
  if not ide.project.hasMainFile(): return
  let main = relPosix(canonicalPath(ide.project.mainPath()), root)
  for e in scope.entries:
    if e.relPath == main: return
  var more = ide.captureEdits("@file " & main)
  more.entries[0].own = true
  scope.entries.add(more.entries)

proc validateEdits*(ide: IdeForm, scope: EditScope) =
  ## Re-verify AI consent, trust, exclusions, redaction, file identity, open/closed
  ## state, editor versions, and exact bytes for every target in `scope`.
  if scope.project == nil or scope.entries.len == 0:
    raise newException(ValueError, "Empty or invalid edit scope")
  let root = ide.requireCanEdit()
  if ide.project != scope.project or root != scope.root:
    raise newException(ValueError, "Project changed since edit scope was captured")
  if ide.settings.folderTrust != scope.trust:
    raise newException(ValueError, "Folder trust changed since edit scope was captured")
  if scope.manifest.len > 0 and (scope.manifest != ide.project.savedText() or
      ide.project.projectModified() or ide.project.projectChangedOnDisk()):
    raise newException(ValueError, "The project file changed")
  for e in scope.entries:
    if e.fresh:
      if ide.checkedNewPath(root, e.relPath) != (e.path, e.key):
        raise newException(ValueError, "File identity changed: " & e.relPath)
      continue
    let (path, key) = ide.checkedFilePath(root, e.relPath)
    if path != e.path or key != e.key:
      raise newException(ValueError, "File identity changed: " & e.relPath)
    let ed = ide.findProjectEditor(key, e.relPath)
    if ed != e.editor:
      raise newException(ValueError, "Editor opened or closed: " & e.relPath)
    if e.editor != nil:
      if e.editor notin ide.editors:
        raise newException(ValueError, "Editor closed: " & e.relPath)
      if e.editor.code.model != e.model or e.model.version != e.version:
        raise newException(ValueError, "Editor changed since edit scope was captured: " & e.relPath)
      let text = readEditorText(e.editor, e.relPath)
      if text != e.original:
        raise newException(ValueError, "Editor content changed: " & e.relPath)
    else:
      let disk = readClosedChecked(root, path, e.relPath)
      if disk.size != e.diskSize or disk.mtime != e.diskMtime or disk.id != e.diskId:
        raise newException(ValueError, "File changed on disk: " & e.relPath)
      checkTextValid(disk.data, e.relPath)
      checkNoSecrets(disk.data, e.relPath)
      if disk.data != e.original:
        raise newException(ValueError, "File content changed on disk: " & e.relPath)

proc parseHunks(reply: string): seq[RawHunk] =
  result = @[]
  if reply.len == 0 or reply.len > MaxReplyBytes:
    raise newException(ValueError, "Edit reply is empty or exceeds size limit")
  if '\0' in reply or validateUtf8(reply) != -1:
    raise newException(ValueError, "Edit reply must be valid UTF-8 without NUL bytes")
  let list = parseJson(reply)
  if list.kind != jkArray:
    raise newException(ValueError, "Edit reply must be a JSON array")
  if list.elems.len notin 1..MaxHunks:
    raise newException(ValueError, "Edit reply must contain 1 to " & $MaxHunks & " hunks")
  for item in list.elems:
    var hunk = RawHunk()
    # Duplicate keys never parse, so known keys and their number say which fields there are.
    if item.kind != jkObject or item.keys.len != (if item.jGet("old") == nil: 2 else: 3):
      raise newException(ValueError, "Edit hunk must contain only 'path', 'old', and 'new'")
    for i, key in item.keys:
      let val = item.vals[i]
      if key == "edits" and item.keys.len == 2:
        hunk.design = JVal(kind: jkObject, keys: @["edits"], vals: @[val])
        continue
      if val.kind != jkString:
        raise newException(ValueError, "Edit hunk values must be strings")
      case key
      of "path": hunk.path = val.sVal
      of "old": hunk.oldText = val.sVal
      of "new": hunk.newText = val.sVal
      else: raise newException(ValueError, "Unexpected key in edit hunk: " & key)
    if '\0' in hunk.path or '\0' in hunk.oldText or '\0' in hunk.newText:
      raise newException(ValueError, "Edit hunk must not contain NUL bytes")
    if validateUtf8(hunk.path) != -1 or validateUtf8(hunk.oldText) != -1 or
       validateUtf8(hunk.newText) != -1:
      raise newException(ValueError, "Edit hunk must contain valid UTF-8")
    if hunk.path.len == 0 or hunk.path.len > MaxPathBytes:
      raise newException(ValueError, "Edit hunk 'path' is empty or exceeds limit")
    if item.keys.len == 2:
      let form = hunk.path.endsWith(".nif")
      if hunk.design != nil and not form:
        raise newException(ValueError, "Only a new form can have 'edits': " & hunk.path)
      if hunk.design == nil and hunk.newText.strip().len == 0:
        raise newException(ValueError, "A new file needs text: " & hunk.path)
      if hunk.design == nil and form:
        hunk.design = JVal(kind: jkObject, keys: @["nif"], vals: @[JVal(kind: jkString, sVal: hunk.newText)])
      result.add(move hunk)
      continue
    if hunk.oldText.len == 0:
      raise newException(ValueError, "Edit hunk 'old' must be non-empty")
    if hunk.oldText == hunk.newText:
      raise newException(ValueError, "Edit hunk makes no change")
    result.add(move hunk)

proc advancePos(text: string, fromOff: int, fromPos: CodePos, targetOff: int): CodePos =
  var i = fromOff
  var line = fromPos.line
  var col = fromPos.col
  while i < targetOff:
    if text[i] == '\r':
      inc line
      col = 0
      if i + 1 < targetOff and text[i + 1] == '\n':
        inc i
    elif text[i] == '\n':
      inc line
      col = 0
    else:
      inc col
    inc i
  (line, col)

proc spanOf(src: string, h: RawHunk): FindSpan =
  let first = src.find(h.oldText)
  if first < 0:
    raise newException(ValueError, "Hunk 'old' text not found in " & h.path)
  if src.find(h.oldText, first + 1) >= 0:
    raise newException(ValueError, "Hunk 'old' text is not unique in " & h.path)
  let past = first + h.oldText.len
  if (first == 0 and src.startsWith("\xEF\xBB\xBF")) or
      (first > 0 and src[first - 1] == '\r' and src[first] == '\n') or
      (past < src.len and src[past - 1] == '\r' and src[past] == '\n'):
    raise newException(ValueError, "Cannot replace a BOM or split a line ending")
  let ending = if "\r\n" in src: "\r\n" elif '\r' in src: "\r" else: "\n"
  let replacement = h.newText.replace("\r\n", "\n").replace('\r', '\n').replace("\n", ending)
  if first == 0 and replacement.startsWith("\xEF\xBB\xBF"):
    raise newException(ValueError, "Cannot insert a BOM")
  result = FindSpan(first: first, past: past, newText: replacement)

proc sortSpans(spans: var seq[FindSpan], relPath: string) =
  spans.sort(proc(a, b: FindSpan): int = cmp(a.first, b.first))
  for i in 1 ..< spans.len:
    if spans[i].first < spans[i - 1].past:
      raise newException(ValueError, "Overlapping hunks in " & relPath)

proc planSpans(ide: IdeForm, scope: EditScope, grouped: var seq[seq[FindSpan]]): ReplacementPlan
proc stageHunks*(ide: IdeForm, files: var seq[tuple[path, text: string]], allowed: openArray[string],
                 reply: string)
proc prepareTexts*(ide: IdeForm, scope: EditScope,
                   files: openArray[tuple[path, text: string]]): ReplacementPlan

func files*(scope: EditScope): seq[tuple[path, text: string]] =
  ## Every file with the text it had when captured. A new one has none yet.
  result = @[]
  for e in scope.entries: result.add((e.relPath, e.original))

func creates*(scope: EditScope): seq[string] =
  result = @[]
  for e in scope.entries:
    if e.fresh: result.add(e.relPath)

func editable*(scope: EditScope): seq[string] =
  ## What a reply may name.
  result = @[]
  for e in scope.entries:
    if not e.own: result.add(e.relPath)

proc prepareEdits*(ide: IdeForm, scope: EditScope, reply: string): ReplacementPlan =
  ## Parse a strict JSON array of `{path, old, new}` hunks against `scope` and
  ## return a native `ReplacementPlan` ready for `ChangeReview` and `selectedBatch`.
  if scope.creates().len > 0:
    var texts = scope.files()
    ide.stageHunks(texts, scope.editable(), reply)
    return ide.prepareTexts(scope, texts)
  ide.validateEdits(scope)
  let hunks = parseHunks(reply)
  var indexByPath = initTable[string, int]()
  for i, e in scope.entries:
    indexByPath[e.relPath] = i
  var grouped = newSeq[seq[FindSpan]](scope.entries.len)
  for h in hunks:
    let idx = indexByPath.getOrDefault(h.path, -1)
    if idx < 0:
      raise newException(ValueError, "Edit references file outside captured scope: " & h.path)
    if h.oldText.len == 0:
      raise newException(ValueError, h.path & " already exists, so it is not replaced")
    grouped[idx].add(spanOf(scope.entries[idx].original, h))
  result = ide.planSpans(scope, grouped)

proc add*(scope: var EditScope, more: EditScope) =
  ## Files that were captured later, after the ones already there.
  if scope.entries.len == 0:
    scope = more
    return
  if scope.project != more.project or scope.root != more.root or scope.trust != more.trust:
    raise newException(ValueError, "Project or folder trust changed since the first files were captured")
  if scope.entries.len + more.entries.len > MaxScopeFiles:
    raise newException(ValueError, "At most " & $MaxScopeFiles & " files can change at once")
  for entry in more.entries:
    for old in scope.entries:
      if old.key == entry.key: raise newException(ValueError, "Two names for one file: " & entry.relPath)
  scope.entries.add(more.entries)

proc proposedPaths*(reply: string): tuple[changed, created: seq[string]] =
  ## The files that a proposal names, unchecked. Raises ValueError for a malformed one.
  result = (@[], @[])
  for hunk in parseHunks(reply):
    if hunk.oldText.len > 0:
      if hunk.path notin result.changed: result.changed.add(hunk.path)
    elif hunk.path notin result.created: result.created.add(hunk.path)

const
  ChangeMark = "NIMRAD_CHANGE"
  OfferMark* = "NIMRAD_EDIT"   ## Ends an answer in Ask to a message that wants a change.

func visibleEnd*(text: string, start: int, mark = ChangeMark): int =
  ## Up to a proposal or another `mark`, or up to a last line that can still become one. `start` begins
  ## text that was not shown yet.
  result = start
  while result < text.len:
    var stop = text.find('\n', result)
    let line = strutils.strip(text[result ..< (if stop < 0: text.len else: stop)], chars = Whitespace + {'`'})
    if line == mark or line.startsWith(mark & " ") or (stop < 0 and mark.startsWith(line)): return
    result = if stop < 0: text.len else: stop + 1

func foundProposal*(text: string): tuple[form, body: string] =
  ## The part that `visibleEnd` holds back.
  result = ("", "")
  let first = visibleEnd(text, 0)
  let stop = text.find('\n', first)
  if stop < 0: return
  result.form = text[first ..< stop].strip(chars = Whitespace + {'`'})
  result.form.removePrefix(ChangeMark)
  result.form = strutils.strip(result.form)
  result.body = strutils.strip(text[stop + 1 .. ^1])
  if result.body.startsWith("```") and '\n' in result.body:
    result.body = result.body[result.body.find('\n') + 1 .. ^1]
  if result.body.endsWith("```"): result.body = strutils.strip(result.body[0 .. ^4])

func find(files: openArray[tuple[path, text: string]], path: string): int =
  result = -1
  for i, file in files:
    if file.path == path: return i

proc stageHunks*(ide: IdeForm, files: var seq[tuple[path, text: string]], allowed: openArray[string],
                 reply: string) =
  ## Apply one agent's reply to the texts it was shown. All of it or, with a
  ## ValueError, none of it. Nothing outside `files` in memory is touched.
  let hunks = parseHunks(reply)
  var next = files
  for h in hunks:
    let i = files.find(h.path)
    if i < 0 or h.path notin allowed:
      raise newException(ValueError, "Edit changes a file that belongs to another task: " & h.path)
    if h.oldText.len > 0 or h.design != nil: continue
    # Only a new file has no text yet.
    if next[i].text.len > 0: raise newException(ValueError, h.path & " already exists, so it is not replaced")
    next[i].text = h.newText.replace("\r\n", "\n")
    if next[i].text[^1] != '\n': next[i].text.add('\n')
  for h in hunks:
    # Forms come after their units, whose code decides which handlers are missing.
    if h.design == nil: continue
    let i = files.find(h.path)
    let unit = files.find(h.path.changeFileExt(".nim"))
    if next[i].text.len > 0 or unit < 0:
      raise newException(ValueError, h.path & " already exists, so it is not replaced")
    let start = ide.project.newUnitText(splitFile(h.path).name)
    let made = prepareDesign(start.nif, if next[unit].text.len > 0: next[unit].text else: start.code, h.design)
    next[i].text = made.nif
    next[unit].text = made.code
  for i in 0 ..< files.len:
    var spans: seq[FindSpan] = @[]
    for h in hunks:
      if h.path == files[i].path and h.oldText.len > 0: spans.add(spanOf(files[i].text, h))
    spans.sortSpans(files[i].path)
    for k in countdown(spans.high, 0):
      next[i].text = next[i].text[0 ..< spans[k].first] & spans[k].newText &
        next[i].text[spans[k].past .. ^1]
    if next[i].text != files[i].text:
      if next[i].text.len > MaxFileBytes:
        raise newException(ValueError, "Edited file exceeds 16 KiB: " & files[i].path)
      checkTextValid(next[i].text, files[i].path)
      checkNoSecrets(next[i].text, files[i].path)
  files = next

proc newUnits(ide: IdeForm, scope: EditScope, files: openArray[tuple[path, text: string]]): seq[ProjectUnit] =
  result = @[]
  if scope.manifest.len == 0: return
  for i, e in scope.entries:
    if not e.fresh or files[i].text.len == 0 or not e.relPath.endsWith(".nim") or e.relPath.isTest(): continue
    var unit = ProjectUnit(name: splitFile(e.relPath).name, nimPath: e.relPath)
    let form = files.find(e.relPath.changeFileExt(".nif"))
    if form >= 0 and scope.entries[form].fresh and files[form].text.len > 0:
      unit.nfmPath = files[form].path
      unit.isForm = true
      unit.formType = ide.project.newUnitText(unit.name).form
    result.add(unit)

proc completed*(ide: IdeForm, scope: EditScope, files: openArray[tuple[path, text: string]]):
                seq[tuple[path, text: string]] =
  ## `files` with the main file that also knows the new units, then the project file.
  result = @files
  let units = ide.newUnits(scope, files)
  if units.len == 0: return
  let p = ide.project
  for i, e in scope.entries:
    if e.fresh or e.path != canonicalPath(p.mainPath()): continue
    for u in units:
      result[i].text = mainfile.addUnit(result[i].text, p.importPath(u, p.mainPath().parentDir()), u.formType)
  result.add((relPosix(canonicalPath(p.filePath), scope.root), p.textWithUnits(units)))

proc changes*(ide: IdeForm, scope: EditScope, files: openArray[tuple[path, text: string]]):
              seq[tuple[path, text: string]] =
  ## Only what differs from the captured project, for a check in a worktree.
  result = @[]
  for i, file in ide.completed(scope, files):
    if i >= scope.entries.len or file.text != scope.entries[i].original: result.add(file)

proc prepareTexts*(ide: IdeForm, scope: EditScope,
                   files: openArray[tuple[path, text: string]]): ReplacementPlan =
  ## One reviewable plan from the captured texts to `files`, line by line. Fails
  ## like `prepareEdits` when the user changed a file in the meantime.
  ide.validateEdits(scope)
  let texts = ide.completed(scope, files)
  var grouped = newSeq[seq[FindSpan]](scope.entries.len)
  for i, e in scope.entries:
    if texts[i].path != e.relPath: raise newException(ValueError, "Staged files do not match")
    if e.fresh or texts[i].text == e.original: continue
    # Offsets of line starts, so a hunk covers whole lines with their endings.
    let before = e.original.splitLines(keepEol = true)
    let after = texts[i].text.splitLines(keepEol = true)
    var starts = newSeqOfCap[int](before.len + 1)
    starts.add(0)
    for line in before: starts.add(starts[^1] + line.len)
    let diff = diffLines(before, after)
    if diff.reason != frNone: raise newException(ValueError, "Too many changes in " & e.relPath)
    for h in diff.hunks:
      var span = FindSpan(first: starts[h.oldStart], past: starts[h.oldStart + h.oldCount],
        newText: after[h.newStart ..< h.newStart + h.newCount].join())
      if span.first == 0 and span.past >= 3 and e.original.startsWith("\xEF\xBB\xBF"):
        # The mark belongs to the file, not to the change.
        span.first = 3
        span.newText.removePrefix("\xEF\xBB\xBF")
      grouped[i].add(span)
  result = ide.planSpans(scope, grouped)
  let units = ide.newUnits(scope, files)
  for i, e in scope.entries:
    if not e.fresh or texts[i].text.len == 0: continue
    var text = texts[i].text
    if e.relPath.endsWith(".nif"):
      for finding in reviewDesign(text, texts[texts.find(e.relPath.changeFileExt(".nim"))].text, text):
        if finding.message.startsWith("[validation]"):
          raise newException(ValueError, e.relPath & ": " & finding.message)
    result.addWhole(e.path, "", text, fresh = true)
  if units.len == 0: return
  for i, e in scope.entries:
    if e.fresh or e.path != canonicalPath(scope.project.mainPath()): continue
    for u in units:
      if scope.project.importPath(u, e.path.parentDir()) notin importedModules(texts[i].text) or
          (u.formType.len > 0 and "new" & u.formType & "()" notin texts[i].text):
        result.review.notice.add(" The main file has no place for " & u.name & ". Add it there yourself.")
  let project = scope.project
  let before = scope.manifest
  let after = texts[^1].text
  result.addWhole(canonicalPath(project.filePath), before, after)
  result.moved = proc(applied: bool) =
    project.takeUnits(units, if applied: after else: before, applied)
    if ide.project == project: ide.refreshProject()

proc planSpans(ide: IdeForm, scope: EditScope, grouped: var seq[seq[FindSpan]]): ReplacementPlan =
  let snapshot = ReplaceSnapshot()
  var found = FindResult()
  var fileCount = 0
  var totalHunks = 0
  for i, e in scope.entries:
    if grouped[i].len == 0: continue
    grouped[i].sortSpans(e.relPath)
    var spans = newSeqOfCap[FindSpan](grouped[i].len)
    var cursor = if e.editor == nil and e.original.startsWith("\xEF\xBB\xBF") and
                    grouped[i][0].first >= 3: 3 else: 0
    var pos: CodePos = (0, 0)
    var prevLine = -1
    for item in grouped[i]:
      var s = item
      let a = advancePos(e.original, cursor, pos, s.first)
      let b = advancePos(e.original, s.first, a, s.past)
      if e.editor != nil:
        if e.model.offsetOf(a) != s.first or e.model.offsetOf(b) != s.past:
          raise newException(ValueError, "Editor offset mismatch in " & e.relPath)
        # The replacement planner merges edits on one line without changing endLine.
        if prevLine == a.line and b.line > a.line:
          raise newException(ValueError, "Multi-line edit shares a start line in " & e.relPath)
        prevLine = a.line
      cursor = s.past
      pos = b
      s.match = (a, b)
      spans.add(move s)
    if e.editor != nil:
      snapshot.remember(e.path, e.editor, form = false)
    found.sources.add(MatchedSource(
      file: e.path,
      sourcePath: e.path,
      kind: (if e.editor != nil: skCode else: skDisk),
      original: e.original,
      spans: move spans))
    inc fileCount
    totalHunks += grouped[i].len

  result = prepareReplacements(scope.project, found, snapshot, fsFolder)
  if result.review.files.len != fileCount or result.review.totalChanges != totalHunks:
    raise newException(ValueError, "Failed to prepare all edits: " & result.review.notice.strip())
  result.review.title = "AI Edits"
