## Scoped AI code edits staged through Replace in Files and coordinated history.
## Fails closed on permission, path, redaction, schema, uniqueness or version errors.

when defined(nimradNoAi):
  {.error: "AI-free builds must not import aiedits".}

import std/[algorithm, os, sets, strutils, tables, times]
from std/unicode import validateUtf8
import nimvcl
import ./[aicontext, aipaths, fileio, findinfiles, ideconfig, ideform, lspcmds,
          project, replaceinfiles, strictjson, uniteditor]

const
  MaxScopeFiles = 8
  MaxRefsBytes = 4096
  MaxPathBytes = 1024
  MaxFileBytes = 16 * 1024  # Never grant edits to the omitted tail of a truncated attachment.
  MaxReplyBytes* = 64 * 1024
  MaxHunks = 64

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

  EditScope* = object
    ## Immutable snapshot of explicitly attached editable `.nim` files and versions.
    project: Project
    root: string
    trust: seq[FolderTrust]
    entries: seq[ScopeEntry]

  RawHunk = object
    path: string
    oldText: string
    newText: string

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
  for e in scope.entries:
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
    # Duplicate keys never parse, so three known keys are all three fields.
    if item.kind != jkObject or item.keys.len != 3:
      raise newException(ValueError, "Edit hunk must contain only 'path', 'old', and 'new'")
    for i, key in item.keys:
      let val = item.vals[i]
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

proc prepareEdits*(ide: IdeForm, scope: EditScope, reply: string): ReplacementPlan =
  ## Parse a strict JSON array of `{path, old, new}` hunks against `scope` and
  ## return a native `ReplacementPlan` ready for `ChangeReview` and `selectedBatch`.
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
    let src = scope.entries[idx].original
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
    grouped[idx].add(FindSpan(first: first, past: past, newText: replacement))

  let snapshot = ReplaceSnapshot()
  var found = FindResult()
  var fileCount = 0
  var totalHunks = 0
  for i, e in scope.entries:
    if grouped[i].len == 0: continue
    grouped[i].sort(proc(a, b: FindSpan): int = cmp(a.first, b.first))
    var prevPast = 0
    var spans = newSeqOfCap[FindSpan](grouped[i].len)
    var cursor = if e.editor == nil and e.original.startsWith("\xEF\xBB\xBF") and
                    grouped[i][0].first >= 3: 3 else: 0
    var pos: CodePos = (0, 0)
    var prevLine = -1
    for item in grouped[i]:
      var s = item
      if s.first < prevPast:
        raise newException(ValueError, "Overlapping hunks in " & e.relPath)
      prevPast = s.past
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
