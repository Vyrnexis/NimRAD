## A workspace edit is prepared once. The exact bytes that passed validation
## are also the ones reviewed, compared before writing and used for rollback.
import std/[os, strutils, tables, times]
from std/unicode import validateUtf8
import nimvcl
import ./[fileio, ideform, lspcmds, lspproto, occurrences, project, uniteditor]

type
  RenameSource* = ref object
    target*: ChangeTarget
    loaded*: bool
    diskSize*: BiggestInt
    diskMtime*: Time
    diskId*: tuple[device: DeviceId, file: FileId]
  RenameSources* = Table[string, RenameSource]
  BatchAction = enum baApply, baUndo, baRedo
  ChangeWriter* = proc(path, text: string)

proc projectEditor(ide: IdeForm, path: string): UnitEditor =
  if ide.project == nil or ide.unitOfFile(path).len == 0 or
     canonicalPath(path) != path or not path.isRelativeTo(canonicalPath(ide.project.dir)):
    raise newException(IOError, "not a unit inside the project")
  for ed in ide.editors:
    let file = lspFileOf(ed)
    if file.len > 0 and canonicalPath(file) == path:
      if ed.isExternal or (ed.project != ide.project and not ide.isMainEditor(ed)) or
         ed.code.readOnly:
        raise newException(IOError, "read-only editor")
      if result != nil: raise newException(IOError, "multiple editors for the same file")
      result = ed
  if result == nil and fpUserWrite notin getFilePermissions(path):
    raise newException(IOError, "file is not writable")

proc snapshot(path: string, ed: UnitEditor): ChangeTarget =
  result = ChangeTarget(path: path, editor: ed)
  if ed != nil:
    result.model = ed.code.model
    result.version = result.model.version
    result.before = ed.code.text
  else:
    result.before = readFile(path)
    if validateUtf8(result.before) != -1:
      raise newException(IOError, "invalid UTF-8")

proc checkTarget(ide: IdeForm, t: ChangeTarget, expected: string, strict: bool) =
  if ide.projectEditor(t.path) != t.editor:
    raise newException(IOError, "editor opened or closed")
  if t.editor == nil:
    if readFile(t.path) != expected: raise newException(IOError, "file changed on disk")
  elif t.editor.code.model != t.model or (strict and t.model.version != t.version) or
       t.editor.code.text != expected:
    raise newException(IOError, "editor changed")

proc loadSource(ide: IdeForm, src: RenameSource): ChangeTarget =
  if src.loaded: return src.target
  let path = src.target.path
  if ide.projectEditor(path) != nil:
    raise newException(IOError, "editor opened or closed")
  let info1 = getFileInfo(path)
  if info1.kind != pcFile or info1.size != src.diskSize or
     info1.lastWriteTime != src.diskMtime or info1.id != src.diskId:
    raise newException(IOError, "file changed on disk")
  let data = readFile(path)
  if validateUtf8(data) != -1:
    raise newException(IOError, "invalid UTF-8")
  let info2 = getFileInfo(path)
  if data.len.BiggestInt != src.diskSize or info2.size != src.diskSize or
     info2.lastWriteTime != src.diskMtime or info2.id != src.diskId:
    raise newException(IOError, "file changed on disk")
  src.target.before = data
  src.loaded = true
  src.target

proc prepareRename*(ide: IdeForm, plans: seq[FileRenamePlan], oldName, newName: string,
                    versions = initTable[string, int](),
                    sources = initTable[string, RenameSource]()): ChangeBatch =
  ## Merge duplicate file entries and validate every span before any writes.
  result = ChangeBatch(project: ide.project)
  var order: seq[string]
  var merged: Table[string, seq[TextEditSpan]]
  for plan in plans:
    if plan.edits.len == 0: continue
    if plan.file.len == 0 or '\0' in plan.file: raise newException(IOError, "missing file name")
    let path = canonicalPath(plan.file)
    if path notin merged: order.add path
    merged.mgetOrPut(path, @[]).add plan.edits
  for path in order:
    try:
      var t: ChangeTarget
      if sources.len > 0:
        let entry = sources.getOrDefault(path)
        if entry == nil: raise newException(IOError, "no request-time snapshot")
        let src = ide.loadSource(entry)
        ide.checkTarget(src, src.before, true)
        new t
        t[] = src[]
      else:
        t = snapshot(path, ide.projectEditor(path))
      if versions.len > 0 and ((path in versions) != (t.editor != nil) or
          (path in versions and versions[path] != t.version)):
        raise newException(IOError, "editor changed since the rename was planned")
      # Positions exclude the BOM. Keep the original line endings, even mixed.
      let bom = t.editor == nil and t.before.startsWith("\xEF\xBB\xBF")
      let src = if bom: t.before[3 .. ^1] else: t.before
      let checked = prepareRenameEdits(src, merged[path], oldName)
      if not checked.ok: raise newException(IOError, checked.err)
      for e in checked.edits:
        if e.newText != newName and e.newText != "`" & newName & "`":
          raise newException(IOError, "unexpected replacement text")
      t.edits = checked.edits
      t.after = (if bom: t.before[0 .. 2] else: "") & applyTextEdits(src, t.edits)
      if t.after != t.before:
        result.targets.add t
        result.count += t.edits.len
    except CatchableError as e:
      raise newException(IOError, extractFilename(path) & ": " & e.msg)

proc renameSources*(ide: IdeForm): RenameSources =
  ## The server can name any project unit. Snapshot open editors immediately
  ## and capture lightweight disk metadata for closed files; full disk bytes
  ## are read lazily only for closed files returned by the server.
  let p = ide.project
  let root = canonicalPath(p.dir)
  var editors: Table[string, UnitEditor]
  for ed in ide.editors:
    let file = lspFileOf(ed)
    if file.len > 0: editors[canonicalPath(file)] = ed
  var paths = @[p.mainPath]
  for unit in p.units: paths.add p.nimPathOf(unit)
  for file in paths:
    let path = canonicalPath(file)
    if not path.isRelativeTo(root): continue
    let ed = editors.getOrDefault(path)
    if ed != nil:
      result[path] = RenameSource(target: snapshot(path, ed), loaded: true)
    else:
      try:
        let info = getFileInfo(path)
        if info.kind != pcFile: continue
        result[path] = RenameSource(
          target: ChangeTarget(path: path),
          loaded: false,
          diskSize: info.size,
          diskMtime: info.lastWriteTime,
          diskId: info.id)
      except CatchableError: discard  # cannot authorize an edit to this file

proc serverRename*(ide: IdeForm, sources: RenameSources, we: LspWorkspaceEdit,
                   oldName, newName: string, active: UnitEditor, hit: IdentSpan): ChangeBatch =
  var plans: seq[FileRenamePlan]
  var includesSymbol = false
  for fe in we.files:
    if not fe.file.isAbsolute or '\0' in fe.file:
      raise newException(IOError, "invalid target path")
    let path = canonicalPath(fe.file)
    let entry = sources.getOrDefault(path)
    if entry == nil: raise newException(IOError, "unavailable project file: " & path)
    if fe.versioned and (entry.target.editor == nil or fe.version != entry.target.version):
      raise newException(IOError, "stale document version for " & path)
    let src = ide.loadSource(entry)
    let text = if src.editor == nil and src.before.startsWith("\xEF\xBB\xBF"):
                 src.before[3 .. ^1]
               else:
                 src.before
    let lines = splitSourceLines(text)
    proc byteCol(line, col: int): int =
      if line notin 0 ..< lines.len: raise newException(IOError, "invalid line in " & path)
      result = utf16ColToUtf8(lines[line], col)
      if utf8ColToUtf16(lines[line], result) != col:
        raise newException(IOError, "invalid UTF-16 column in " & path)
    var plan = FileRenamePlan(file: path)
    for e in fe.edits:
      let a = byteCol(e.line, e.col)
      let b = byteCol(e.endLine, e.endCol)
      if src.editor == active and e.line == hit.line and a <= hit.col and b >= hit.endCol:
        includesSymbol = true
      plan.edits.add TextEditSpan(line: e.line, col: a, endLine: e.endLine,
                                  endCol: b, newText: e.newText)
    plans.add plan
  if not includesSymbol: raise newException(IOError, "missing edit for the selected symbol")
  ide.prepareRename(plans, oldName, newName, sources = sources)

proc reviewOf*(batch: ChangeBatch, title: string): ChangeReview =
  result.title = title
  for t in batch.targets:
    let cur = if t.editor == nil: decodeFileText(t.before) else: t.before
    let prop = if t.editor == nil: decodeFileText(t.after) else: t.after
    result.files.add ReviewFile(path: relPosix(t.path, batch.project.dir),
      current: cur, proposed: prop,
      changes: t.edits.len, onDisk: t.editor == nil)

func shiftPos(p, a, b, stop: CodePos): CodePos =
  if p.line < a.line or (p.line == a.line and p.col <= a.col): p
  elif p.line < b.line or (p.line == b.line and p.col < b.col): stop
  elif p.line == b.line: (stop.line, stop.col + p.col - b.col)
  else: (p.line + stop.line - b.line, p.col)

proc editBuffer(t: ChangeTarget) =
  let c = t.editor.code
  let m = c.model
  var s = m.selection
  m.beginGroup()
  try:
    for e in t.edits:
      let a: CodePos = (e.line, e.col)
      let b: CodePos = (e.endLine, e.endCol)
      if m.replaceInGroup(a, b, e.newText):
        let stop = insertionEnd(a, e.newText)
        s = sel(shiftPos(s.anchor, a, b, stop), shiftPos(s.caret, a, b, stop))
    m.setSelection(s)
  finally:
    m.endGroup()
  c.touched(follow = false)

proc source(t: ChangeTarget, action: BatchAction): string =
  if action == baUndo: t.after else: t.before

proc destination(t: ChangeTarget, action: BatchAction): string =
  if action == baUndo: t.before else: t.after

proc moveBuffer(t: ChangeTarget, action: BatchAction) =
  # Keep the real editor history, selections, markers and saved step.
  let c = t.editor.code
  case action
  of baApply: t.editBuffer()
  of baUndo:
    if not c.undo(): raise newException(IOError, "undo unavailable")
  of baRedo:
    if not c.redo(): raise newException(IOError, "redo unavailable")
  if c.text != t.destination(action):
    if action == baUndo: discard c.redo()
    else:
      discard c.undo()
      if action == baApply: discard t.model.dropRedoTop()
    raise newException(IOError, "editor history changed")

proc atBoundary(t: ChangeTarget, redo: bool): bool =
  t.editor != nil and t.model == t.editor.code.model and t.stepId > 0 and
    (if redo: t.model.redoTopId == t.stepId else: t.model.undoTopId == t.stepId)

proc detachHistory*(ide: IdeForm, ed: UnitEditor, closing = false)

proc runBatch(ide: IdeForm, batch: ChangeBatch, action: BatchAction,
              writeClosed: ChangeWriter = nil): bool =
  let prevStepping = ide.steppingHistory
  ide.steppingHistory = true
  var current: ChangeTarget
  var written: seq[ChangeTarget]
  var entryVersions = newSeq[int](batch.targets.len)
  try:
    try:
      if batch.detached: raise newException(IOError, "a participating editor closed or lost its history")
      if ide.project != batch.project: raise newException(IOError, "project changed")
      for i, t in batch.targets:
        current = t
        ide.checkTarget(t, t.source(action), action == baApply)
        if t.editor != nil:
          if action != baApply and not t.atBoundary(action == baRedo):
            raise newException(IOError, "editor history changed")
          entryVersions[i] = t.model.version
      # Write closed files first. A failed write leaves editor undo stacks intact.
      for t in batch.targets:
        if t.editor != nil: continue
        current = t
        ide.checkTarget(t, t.source(action), true)
        if writeClosed == nil:
          writeFileAtomicIfUnchanged(t.path, t.destination(action), t.source(action))
        else:
          try: writeClosed(t.path, t.destination(action))
          except CatchableError:
            # A supplied writer can report a failure after publishing the file.
            if fileHolds(t.path, t.destination(action)): written.add t
            raise
        written.add t
      # A file or buffer could have changed while another file was written.
      for i, t in batch.targets:
        current = t
        ide.checkTarget(t, if t.editor == nil: t.destination(action) else: t.source(action),
                        action == baApply)
        if t.editor != nil and t.model.version != entryVersions[i]:
          raise newException(IOError, "editor changed")
      for i, t in batch.targets:
        if t.editor == nil: continue
        current = t
        ide.checkTarget(t, t.source(action), action == baApply)
        if t.model.version != entryVersions[i]:
          raise newException(IOError, "editor changed")
        t.moveBuffer(action)
        written.add t
      ide.actionsDirty = true
      ide.updateTabs()
      result = true
    except CatchableError as e:
      var lost: seq[string]
      for i in countdown(written.high, 0):
        let t = written[i]
        try:
          ide.checkTarget(t, t.destination(action), false)
          if t.editor == nil:
            writeFileAtomicIfUnchanged(t.path, t.source(action), t.destination(action))
          else:
            t.moveBuffer(if action == baUndo: baRedo else: baUndo)
            if action == baApply:
              discard t.model.dropRedoTop()
            t.version = t.model.version
        except CatchableError: lost.add extractFilename(t.path)
      var msg = ["Rename not applied: ", "Cannot undo changes: ", "Cannot redo changes: "][action.ord]
      if current != nil: msg.add extractFilename(current.path) & ": "
      msg.add e.msg
      if lost.len > 0: msg.add "; could not restore " & lost.join(", ") & " - check these files"
      elif written.len > 0: msg.add "; the files already written were restored"
      ide.fail msg
  finally:
    ide.steppingHistory = prevStepping
  if action == baApply:
    # Any open editor touched by `editBuffer` cleared its redo stack.
    for t in written:
      if t.editor != nil: ide.detachHistory(t.editor)

proc participant(batch: ChangeBatch, ed: UnitEditor): ChangeTarget =
  for t in batch.targets:
    if t.editor == ed: return t

proc applyBatch*(ide: IdeForm, batch: ChangeBatch, writeClosed: ChangeWriter = nil): bool =
  if not ide.runBatch(batch, baApply, writeClosed): return false
  var hasEditor = false
  for t in batch.targets:
    if t.editor != nil:
      t.version = t.model.version
      t.stepId = t.model.undoTopId
      hasEditor = true
  if batch.targets.len > 1 and hasEditor:
    ide.changeHistory.add batch
  true

proc boundary(ide: IdeForm, ed: UnitEditor, redo: bool): ChangeBatch =
  # Only the nearest shared step in this editor can be reachable. Independent
  # edits in other tabs have their own history.
  for batch in ide.changeHistory:
    if batch.undone == redo and batch.participant(ed) != nil:
      result = batch
      if redo: break

proc stepHistory*(ide: IdeForm, ed: UnitEditor, redo: bool) =
  ide.steppingHistory = true
  defer: ide.steppingHistory = false
  let batch = ide.boundary(ed, redo)
  if batch != nil:
    let t = batch.participant(ed)
    if t.atBoundary(redo):
      if ide.runBatch(batch, if redo: baRedo else: baUndo):
        batch.undone = not redo
        for target in batch.targets:
          if target.editor != nil:
            target.version = target.model.version
        ide.say (if redo: "Redid changes in " else: "Undid changes in ") &
                $batch.targets.len & " files"
      return  # never fall through to a partial undo on failure
  if redo: discard ed.code.redo() else: discard ed.code.undo()

proc clearBatchPayload(batch: ChangeBatch) =
  for t in batch.targets:
    t.before = ""
    t.after = ""
    t.edits.setLen 0

proc detachHistory*(ide: IdeForm, ed: UnitEditor, closing = false) =
  # Closing a tab, reloading, or branching after Undo discards its native step.
  # Keep the guard in any other participants so they cannot undo/redo only their part.
  if ide.steppingHistory or (not closing and ed.code.canRedo): return
  let lostUndo = closing or not ed.code.canUndo
  for i in countdown(ide.changeHistory.high, 0):
    let batch = ide.changeHistory[i]
    if not lostUndo and not batch.undone: continue
    var hit = false
    var retained = false
    for t in batch.targets:
      if t.editor == ed:
        hit = true
        t.editor = nil
        t.model = nil
      elif t.editor != nil: retained = true
    if hit:
      batch.detached = true
      clearBatchPayload(batch)
    if not retained: ide.changeHistory.delete i
