## A workspace edit is prepared once. The exact bytes that passed validation
## are also the ones reviewed, compared before writing and used for rollback.
import std/[os, strutils, tables, times]
from std/unicode import validateUtf8
import nimvcl
import ./[fileio, folderproject, ideform, lspcmds, lspproto, occurrences, project, uniteditor]

type
  RenameSource* = ref object
    target*: ChangeTarget
    loaded*: bool
    diskSize*: BiggestInt
    diskMtime*: Time
    diskId*: tuple[device: DeviceId, file: FileId]
  RenameSources* = Table[string, RenameSource]  ## by `fileKey`
  BatchAction = enum baApply, baUndo, baRedo
  ChangeWriter* = proc(path, text: string)

proc projectEditor(ide: IdeForm, path: string, folderTarget = false): UnitEditor =
  if ide.project == nil or (not folderTarget and ide.unitOfFile(path).len == 0) or
     canonicalPath(path) != path or not path.isInside(ide.project.dir):
    raise newException(IOError, "not a unit inside the project")
  let key = fileKey(path)
  for ed in ide.editors:
    if folderTarget and ed.isForm and not ed.isExternal:
      let idx = ide.project.findUnit(ed.unitName)
      if idx >= 0:
        let form = ide.project.nfmPathOf(ide.project.units[idx])
        if form.len > 0 and fileKey(form) == key:
          if ed.formText == nil or ed.formText.readOnly or
             not (ed.textPending or ed.textViewVisible):
            raise newException(IOError, "open the form as text before replacing")
          if result != nil: raise newException(IOError, "multiple editors for the same file")
          result = ed
    let file = lspFileOf(ed)
    if file.len > 0 and fileKey(file) == key:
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

proc buffer(t: ChangeTarget): CodeEdit =
  if t.formText: t.editor.formText else: t.editor.code

proc checkTarget(ide: IdeForm, t: ChangeTarget, expected: string, strict: bool) =
  ## `strict` checks that a target may be changed at all (apply). Undo, redo and
  ## rollback check that the recorded editor is still the one that holds it: a
  ## form text view that Undo made clean again is no longer offered, but Redo
  ## must still be able to restore the change it reverted.
  when not defined(nimradNoAi):
    if t.liveDesign:
      if t.editor notin ide.editors or not t.editor.hasDesigner() or
          t.editor.textPending() or t.buffer.readOnly or
          t.editor.designNfmText().replace("\r\n", "\n") notin [expected, t.settled] or
          t.buffer.model != t.model or t.buffer.text != expected or
          (strict and t.model.version != t.version):
        raise newException(IOError, "live design changed")
      return
    if t.fresh and expected.len == 0:
      if fileExists(t.path) or dirExists(t.path) or symlinkExists(t.path):
        raise newException(IOError, "the file already exists")
      if canonicalPath(t.path) != t.path or not t.path.isInside(ide.project.dir):
        raise newException(IOError, "not inside the project")
      return
  if t.editor == nil or strict:
    if ide.projectEditor(t.path, t.folderTarget) != t.editor:
      raise newException(IOError, "editor opened or closed")
  elif t.editor notin ide.editors or t.buffer.readOnly:
    raise newException(IOError, "editor opened or closed")
  if t.formText and t.editor != nil and t.editor.designAheadOfText:
    raise newException(IOError, "form changed in the designer")
  if t.editor == nil:
    let info = getFileInfo(t.path)
    if info.kind != pcFile or info.isSpecial or info.size != expected.len or
       readFile(t.path) != expected: raise newException(IOError, "file changed on disk")
  elif t.buffer.model != t.model or (strict and t.model.version != t.version) or
       t.buffer.text != expected:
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
  var known: Table[string, int]   # editor versions by `fileKey`
  for file, v in versions: known[fileKey(file)] = v
  var order: seq[string]   # canonical paths, one per file
  var merged: Table[string, seq[TextEditSpan]]
  for plan in plans:
    if plan.edits.len == 0: continue
    if plan.file.len == 0 or '\0' in plan.file: raise newException(IOError, "missing file name")
    let path = canonicalPath(plan.file)
    let key = fileKey(path)
    if key notin merged: order.add path
    merged.mgetOrPut(key, @[]).add plan.edits
  for path in order:
    let key = fileKey(path)
    try:
      var t: ChangeTarget
      if sources.len > 0:
        let entry = sources.getOrDefault(key)
        if entry == nil: raise newException(IOError, "no request-time snapshot")
        let src = ide.loadSource(entry)
        ide.checkTarget(src, src.before, true)
        new t
        t[] = src[]
      else:
        t = snapshot(path, ide.projectEditor(path))
      if versions.len > 0 and ((key in known) != (t.editor != nil) or
          (key in known and known[key] != t.version)):
        raise newException(IOError, "editor changed since the rename was planned")
      # Positions exclude the BOM. Keep the original line endings, even mixed.
      let bom = t.editor == nil and t.before.startsWith("\xEF\xBB\xBF")
      let src = if bom: t.before[3 .. ^1] else: t.before
      let checked = prepareRenameEdits(src, merged[key], oldName)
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
  var editors: Table[string, UnitEditor]
  for ed in ide.editors:
    let file = lspFileOf(ed)
    if file.len > 0: editors[fileKey(file)] = ed
  var paths: seq[string] = @[]
  if p.hasMainFile(): paths.add p.mainPath
  for unit in p.units:
    let up = p.nimPathOf(unit)
    if isNimFilePath(up): paths.add up
  for file in paths:
    let path = canonicalPath(file)
    if not path.isInside(p.dir): continue
    let key = fileKey(path)
    if key in result: continue
    let ed = editors.getOrDefault(key)
    if ed != nil:
      result[key] = RenameSource(target: snapshot(path, ed), loaded: true)
    else:
      try:
        let info = getFileInfo(path)
        if info.kind != pcFile: continue
        result[key] = RenameSource(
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
    let entry = sources.getOrDefault(fileKey(path))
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
  let c = t.buffer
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

proc dropRedo(t: ChangeTarget) =
  ## Drops the redo step a rolled back edit left. It is no branch to keep.
  discard t.model.dropRedoTop()
  if t.editor != nil and not t.formText and t.editor.branches != nil:
    t.editor.branches.cancelExcursion()

proc moveBuffer(t: ChangeTarget, action: BatchAction) =
  # Keep the real editor history, selections, markers and saved step.
  let c = t.buffer
  case action
  of baApply:
    when not defined(nimradNoAi):
      if t.designCode:
        if not t.editor.restoreBranchText(t.after):
          raise newException(IOError, "Cannot update form unit")
      else: t.editBuffer()
    else: t.editBuffer()
  of baUndo:
    if not c.undo(): raise newException(IOError, "undo unavailable")
  of baRedo:
    if not c.redo(): raise newException(IOError, "redo unavailable")
  var failed = c.text != t.destination(action)
  when not defined(nimradNoAi):
    if t.liveDesign and not failed:
      failed = not t.editor.publishDesign() or
        t.editor.designNfmText().replace("\r\n", "\n") != c.text
    if t.liveDesign and not failed:
      # The designer aligns and sizes controls when it lays the form out. Do that now,
      # so that the result is not taken for an edit of the user later.
      let form = t.editor.designedForm()
      if form != nil:
        form.relayoutAll()
        form.layout()
      t.settled = t.editor.designNfmText().replace("\r\n", "\n")
  if failed:
    if action == baUndo: discard c.redo()
    else:
      discard c.undo()
      if action == baApply: t.dropRedo()
    when not defined(nimradNoAi):
      if t.liveDesign and not t.editor.publishDesign():
        raise newException(IOError, "could not restore the original design")
    raise newException(IOError, "editor history changed")

proc atBoundary(t: ChangeTarget, redo: bool): bool =
  t.editor != nil and t.model == t.buffer.model and t.stepId > 0 and
    (if redo: t.model.redoTopId == t.stepId else: t.model.undoTopId == t.stepId)

proc detachHistory*(ide: IdeForm, ed: UnitEditor, closing = false, formText = false)

when not defined(nimradNoAi):
  proc dropMadeDirs(t: ChangeTarget) =
    ## Only folders that this change made, and only while they are empty.
    while t.madeDirs.len > 0 and removeEmptyDir(t.madeDirs[^1]): t.madeDirs.setLen(t.madeDirs.len - 1)
    t.madeDirs = @[]

proc writeClosedFile(t: ChangeTarget, text, expected: string) =
  when not defined(nimradNoAi):
    if t.fresh and expected.len == 0:
      # Never over a file that appeared meanwhile.
      var dir = t.path.parentDir()
      var missing: seq[string] = @[]
      while not dirExists(dir):
        missing.add(dir)
        dir = dir.parentDir()
      try:
        for i in countdown(missing.high, 0):
          # Again before each step, so a folder swapped for a link is not followed.
          if canonicalPath(dir) != dir: raise newException(IOError, "a folder was replaced")
          if not existsOrCreateDir(missing[i]): t.madeDirs.add(missing[i])
          dir = missing[i]
        if canonicalPath(t.path) != t.path or not writeFileAtomicNew(t.path, text):
          raise newException(IOError, "the file already exists")
      except CatchableError:
        t.dropMadeDirs()
        raise
      return
    if t.fresh and text.len == 0:
      # Moved aside first. What is then checked is what is deleted, even if another
      # program saves a new file under this name right now.
      let aside = t.path & ".nimrad-undo"
      if not fileHolds(t.path, expected): raise newException(IOError, "file changed on disk")
      if fileExists(aside) or symlinkExists(aside): raise newException(IOError, aside & " is in the way")
      moveFile(t.path, aside)   # A plain rename, so there is no moment with two names.
      var problem = "file changed on disk"
      if fileHolds(aside, expected):
        if tryRemoveFile(aside): problem = ""
        else: problem = "cannot delete the file"
      if problem.len > 0:
        if not renameFileNew(aside, t.path): problem.add(". It is now " & aside)
        raise newException(IOError, problem)
      t.dropMadeDirs()
      return
  writeFileAtomicIfUnchanged(t.path, text, expected)

proc runBatch(ide: IdeForm, batch: ChangeBatch, action: BatchAction, failure: var string,
              writeClosed: ChangeWriter = nil): bool =
  ## Nothing is left half done: on failure every file is restored (or named in
  ## `failure`) and the step can be tried again.
  result = false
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
          t.writeClosedFile(t.destination(action), t.source(action))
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
            t.writeClosedFile(t.source(action), t.destination(action))
          else:
            t.moveBuffer(if action == baUndo: baRedo else: baUndo)
            if action == baApply: t.dropRedo()
            t.version = t.model.version
        except CatchableError: lost.add extractFilename(t.path)
      var applying = if batch.replacement: "Replace in Files not applied: " else: "Rename not applied: "
      when not defined(nimradNoAi):
        if batch.targets.len > 0 and batch.targets[^1].liveDesign:
          applying = "Design not applied: "
      failure = [applying, "Cannot undo changes: ", "Cannot redo changes: "][action.ord]
      if current != nil: failure.add extractFilename(current.path) & ": "
      failure.add e.msg
      if lost.len > 0: failure.add "; could not restore " & lost.join(", ") & " - check these files"
      elif written.len > 0: failure.add "; the files already written were restored"
  finally:
    ide.steppingHistory = prevStepping
  when not defined(nimradNoAi):
    if result and batch.moved != nil: batch.moved(action != baUndo)
  if action == baApply:
    # Any open editor touched by `editBuffer` cleared its redo stack.
    for t in written:
      if t.editor != nil: ide.detachHistory(t.editor, formText = t.formText)

proc participant(batch: ChangeBatch, code: CodeEdit): ChangeTarget =
  if code == nil: return nil
  for t in batch.targets:
    if t.editor != nil and t.buffer == code: return t

proc clearBatchPayload(batch: ChangeBatch) =
  for t in batch.targets:
    t.before = ""
    t.after = ""
    t.edits.setLen 0

proc discardDiskStep(ide: IdeForm, batch: ChangeBatch) =
  ## A disk-only step left the change history for good: no later undo branch has
  ## it in its history, and nothing needs its payload any more (branches that
  ## already hold it only look at its state).
  for e in ide.editors:
    if e.branches != nil: e.branches.retireOwner(batch)
  clearBatchPayload(batch)

proc applyBatch*(ide: IdeForm, batch: ChangeBatch, writeClosed: ChangeWriter = nil): bool =
  var failure = ""
  if not ide.runBatch(batch, baApply, failure, writeClosed):
    ide.fail failure
    return false
  var hasEditor = false
  for t in batch.targets:
    if t.editor != nil:
      t.version = t.model.version
      t.stepId = t.model.undoTopId
      # One editor's change is a plain step of its history: only a change that
      # spans several targets is coordinated.
      if batch.targets.len > 1 and not t.formText and t.editor.branches != nil:
        t.editor.branches.noteCoordinated(t.stepId, owner = batch)
      hasEditor = true
  if not hasEditor and batch.replacement:
    # A selection may exclude every open editor. Record where this operation
    # belongs without manufacturing a text edit in an unrelated document.
    batch.diskOnly = true
    let ed = ide.activeEditor
    if ed != nil:
      batch.anchor = ed.activeCode.model
      batch.anchor.breakGroup()
      batch.anchorId = batch.anchor.undoTopId
      if ed.branches != nil and ed.code.model == batch.anchor:
        ed.branches.noteCoordinated(batch.anchorId, diskOnly = true, owner = batch)
    # A new step after this anchor replaces only the redo of the same anchor.
    for i in countdown(ide.changeHistory.high, 0):
      let old = ide.changeHistory[i]
      if old.diskOnly and old.undone and old.anchor == batch.anchor:
        ide.changeHistory.delete i
        ide.discardDiskStep old
    ide.changeHistory.add batch
  elif batch.targets.len > 1 and hasEditor:
    ide.changeHistory.add batch
  elif hasEditor:
    when not defined(nimradNoAi):
      if batch.targets[0].liveDesign: ide.changeHistory.add batch
  true

type Place = enum
  plNone     ## not in this history
  plNative   ## the native step of this history is newer, so it goes first
  plNext     ## the next step of this history
  plLost     ## this history no longer holds the step where it was recorded

proc place(batch: ChangeBatch, code: CodeEdit, redo: bool): Place =
  ## Where `batch` sits in the history that Undo (Redo) of buffer `code` walks.
  ## Step ids of a CodeModel only grow, so they order native and coordinated
  ## steps. `code` is nil for disk-only steps applied while no editor was active.
  if batch.diskOnly:
    # The step sits right after native step `anchorId` of the anchor buffer.
    if batch.anchor == nil: return (if code == nil: plNext else: plNone)
    if code == nil or code.model != batch.anchor: return plNone
    let top = batch.anchor.undoTopId
    if top == batch.anchorId: return plNext
    if not redo: return (if top > batch.anchorId: plNative else: plLost)
    return (if top < batch.anchorId and batch.anchor.canRedo: plNative else: plLost)
  let t = batch.participant(code)
  if t == nil: return plNone
  if t.model != t.buffer.model: return plLost
  if not redo:
    let top = t.model.undoTopId
    if top == t.stepId: plNext elif top > t.stepId: plNative else: plLost
  else:
    let top = t.model.redoTopId
    if top == t.stepId: plNext elif top != 0 and top < t.stepId: plNative else: plLost

proc boundaryIn(ide: IdeForm, code: CodeEdit, redo: bool): tuple[batch: ChangeBatch, lost: bool] =
  ## The coordinated step that Undo (Redo) in buffer `code` reaches before any
  ## native step, or nil when native steps are newer than every coordinated one
  ## here. Native history never crosses a coordinated step. Edits in other tabs
  ## have their own history.
  ## Steps are ordered by where they sit in that history, not by when they were
  ## recorded: a disk-only step applied after Undo sits before the undone step.
  var best: (int, int, int)
  for i, batch in ide.changeHistory:
    if batch.undone != redo: continue
    let p = batch.place(code, redo)
    if p notin {plNext, plLost}: continue
    # A disk-only step sits right after its anchor step; several at one anchor
    # in the order they were applied.
    let key = if batch.diskOnly: (batch.anchorId, 1, i)
              else: (batch.participant(code).stepId, 0, i)
    # Redo: the earliest undone step; Undo: the latest applied one.
    if result.batch == nil or (if redo: key < best else: key > best):
      result = (batch, p == plLost)
      best = key

proc boundary(ide: IdeForm, ed: UnitEditor, redo: bool): tuple[batch: ChangeBatch, lost: bool] =
  when not defined(nimradNoAi):
    if ed != nil and ed.designerVisible() and ed.formText() != nil and
        not (if redo: ed.designer.canRedo else: ed.designer.canUndo):
      let step = ide.boundaryIn(ed.formText(), redo)
      # A disk-only step can sit in this history without changing the form.
      let target = if step.batch != nil: step.batch.participant(ed.formText()) else: nil
      if target != nil and target.liveDesign: return step
  result = ide.boundaryIn(if ed == nil: nil else: ed.activeCode, redo)

proc blockedBy(ide: IdeForm, batch: ChangeBatch, redo: bool): tuple[at: ChangeTarget, step: ChangeBatch] =
  ## A shared step reached from one editor must be the next coordinated step in
  ## every participating buffer too, or it would cross another step there (for
  ## example a disk-only step anchored in that buffer).
  for t in batch.targets:
    if t.editor == nil or t.editor notin ide.editors: continue
    let other = ide.boundaryIn(t.buffer, redo).batch
    if other != nil and other != batch: return (t, other)

func files(n: int): string = $n & (if n == 1: " file" else: " files")

proc diskStepReady*(ide: IdeForm, redo: bool): bool =
  let batch = ide.boundary(ide.activeEditor, redo).batch
  result = batch != nil and batch.diskOnly
  when not defined(nimradNoAi):
    let ed = ide.activeEditor()
    if batch != nil and ed != nil and ed.designerVisible() and
        not (if redo: ed.designer.canRedo else: ed.designer.canUndo):
      let target = batch.participant(ed.formText())
      # A detached design no longer names this form. Report that it is lost
      # instead of doing nothing.
      if (target != nil and target.liveDesign) or
          (batch.detached and batch.targets[^1].liveDesign): result = true

proc nativeStep(ed: UnitEditor, redo: bool) =
  if ed == nil: return
  if redo: discard ed.activeCode.redo() else: discard ed.activeCode.undo()

proc whenHistoryIdle*(ide: IdeForm, work: proc()) =
  ## Runs `work` now, or after the open "forget step" dialog closes. A review
  ## applied inside that dialog would change the history it is deciding about.
  if ide.historyDialogs > 0: ide.afterHistoryDialog.add work
  else: work()

proc runDeferred(ide: IdeForm) =
  while ide.historyDialogs == 0 and ide.afterHistoryDialog.len > 0:
    let work = ide.afterHistoryDialog[0]
    ide.afterHistoryDialog.delete 0
    work()

proc stepHistory*(ide: IdeForm, ed: UnitEditor, redo: bool) =
  ## Undo or Redo in `ed` (nil: no editor is active). See "Coordinated history"
  ## in docs/dev/design-review-changes.md.
  defer: ide.runDeferred()
  ide.steppingHistory = true
  defer: ide.steppingHistory = false
  let (batch, lost) = ide.boundary(ed, redo)
  if batch == nil:
    ed.nativeStep(redo)
    return
  var failure = ""
  if not (batch.detached or lost):
    let (at, other) = ide.blockedBy(batch, redo)
    if other != nil:
      # Not a conflict to resolve here: the other step must go first.
      ide.fail (if redo: "Cannot redo changes: " else: "Cannot undo changes: ") &
               extractFilename(at.path) & ": " &
               (if redo: "redo the earlier change to " else: "undo the later change to ") &
               files(other.targets.len) & " in that editor first"
      return
  if batch.detached or lost:
    failure = (if redo: "Cannot redo changes: " else: "Cannot undo changes: ") &
              "a participating editor closed or lost its history"
  elif ide.runBatch(batch, if redo: baRedo else: baUndo, failure):
    batch.undone = not redo
    for target in batch.targets:
      if target.editor != nil:
        target.version = target.model.version
    ide.say (if redo: "Redid changes in " else: "Undid changes in ") &
            $batch.targets.len & " files"
    return
  # Keep the step: a conflict can be resolved and the step tried again. Only
  # the user's explicit choice drops it.
  ide.say failure
  when not defined(nimradNoAi):
    # A hidden code editor is never a valid fallback for a designer Undo. In the
    # code view, only a step that can never be repaired may be split, or it
    # would block every older code step.
    if batch.targets.len > 0 and batch.targets[^1].liveDesign and
        (ed == nil or ed.designerVisible() or not (batch.detached or lost)):
      return
  if ide.askForgetStep == nil:
    ide.showError failure
    return
  let verb = if redo: "Redo" else: "Undo"
  let together = if batch.detached or lost:
      "The change to " & $batch.targets.len & " files can no longer be " &
        verb.toLowerAscii & "ne together."
    else:
      "The change to " & $batch.targets.len & " files is kept as one step. " &
        "Resolve the conflict and try again, or " & verb.toLowerAscii & " only this file."
  let choice = if ed == nil: "Forget Step" else: verb & " Only This File"
  inc ide.historyDialogs
  let forget = try:
      ide.askForgetStep(failure & "\n\n" & together & " The other files stay as they are " &
                        "and keep their own history.", choice)
    finally:
      dec ide.historyDialogs
  if not forget: return
  # Locate the step again: something may have changed while the dialog was open.
  let idx = ide.changeHistory.find(batch)
  if idx < 0 or (ed != nil and ed notin ide.editors) or ide.boundary(ed, redo).batch != batch:
    ide.say "The change history changed while the dialog was open. Nothing was forgotten."
    return
  ide.changeHistory.delete idx
  if batch.diskOnly: ide.discardDiskStep batch
  else: clearBatchPayload(batch)
  ide.actionsDirty = true
  if ide.boundary(ed, redo).batch == nil: ed.nativeStep(redo)

proc detachHistory*(ide: IdeForm, ed: UnitEditor, closing = false, formText = false) =
  # Closing a tab, reloading, or branching after Undo discards its native step.
  # Keep the guard in any other participants so they cannot undo/redo only their part.
  let c = if formText: ed.formText else: ed.code
  if ide.steppingHistory or (not closing and c.canRedo): return
  let lostUndo = closing or not c.canUndo
  for i in countdown(ide.changeHistory.high, 0):
    let batch = ide.changeHistory[i]
    if batch.diskOnly:
      if batch.anchor == c.model or (closing and ed.formText != nil and batch.anchor == ed.formText.model):
        if closing or batch.undone:
          ide.changeHistory.delete i
          when not defined(nimradNoAi):
            # The anchor only orders Ctrl+Z. Closing it must not erase a live
            # disk-only task checkpoint, whose targets are all independent.
            if closing and not batch.undone and ide.aiCheckpoint == batch:
              batch.anchor = nil
              continue
          ide.discardDiskStep batch
        elif lostUndo: batch.anchorId = 0
      continue
    if not lostUndo and not batch.undone: continue
    var hit = false
    var retained = false
    for t in batch.targets:
      if t.editor == ed and (closing or t.formText == formText):
        hit = true
        t.editor = nil
        t.model = nil
      elif t.editor != nil: retained = true
    if hit:
      batch.detached = true
      clearBatchPayload(batch)
    if not retained: ide.changeHistory.delete i

when not defined(nimradNoAi):
  proc discardDesignRedo*(ide: IdeForm, ed: UnitEditor) =
    ## Branching in the designer invalidates dependent code redo steps too.
    if ide.steppingHistory or ed.formText() == nil: return
    let batch = ide.boundaryIn(ed.formText(), true).batch
    if batch == nil or batch.detached or batch.targets.len == 0 or
        not batch.targets[^1].liveDesign: return
    for t in batch.targets:
      if t.atBoundary(true): t.dropRedo()
    ide.detachHistory(ed, formText = true)
    ide.detachHistory(ed)

proc branchRestoreBlock*(ide: IdeForm, ed: UnitEditor, b: UndoBranch): string =
  ## Why the text of the undo branch `b` must not replace the code of `ed`, or ""
  ## when it may. A coordinated edit is never replayed or taken away in one file
  ## alone: not when the branch holds a step of one (it is undone in the other
  ## files), not when one the branch's history holds was undone since (its part
  ## here would come back alone), and not while one made after the branch left
  ## the history is still applied (this file's part of it would go).
  if b.coordinated:
    return "This branch holds a change to several files that is undone in the others. " &
           "It cannot be restored in this file alone."
  for owner in b.ancestry:
    # The branch's text holds this edit, so it must still be applied everywhere.
    # The batch keeps its state when it left the history (undone steps whose redo
    # an edit discarded, steps the user forgot).
    if owner of ChangeBatch and ChangeBatch(owner).undone:
      return "This branch holds a change to " & files(ChangeBatch(owner).targets.len) &
             " that was undone. Redo it first, or compare the branch with the editor."
  for batch in ide.changeHistory:
    # A detached batch (a participant closed) is still applied in the others.
    if batch.undone: continue
    let hit = if batch.diskOnly: batch.anchor == ed.code.model and batch.anchorId > b.base
              else:
                let t = batch.participant(ed.code)
                t != nil and t.model == ed.code.model and t.stepId > b.base
    if hit:
      return "A change to " & files(batch.targets.len) & " was made after this branch. " &
             "Undo it first, or compare the branch with the editor."

when not defined(nimradNoAi):
  proc undoCheckpoint*(ide: IdeForm, batch: ChangeBatch): string =
    ## Never fall through to an unrelated native undo or offer to split the task.
    result = "Checkpoint conflict. Undo later edits first or check closed files."
    if batch == nil or batch.undone or batch.detached or batch.project != ide.project or
        batch.targets.len == 0 or ide.steppingHistory or ide.historyDialogs > 0: return
    if batch.diskOnly:
      if batch notin ide.changeHistory and ide.aiCheckpoint != batch: return
      for target in batch.targets:
        if target.before == target.after: return
    elif batch.targets.len > 1 and batch notin ide.changeHistory: return
    if ide.blockedBy(batch, false).step != nil: return
    var failure = ""
    if not ide.runBatch(batch, baUndo, failure): return failure
    batch.undone = true
    if batch.diskOnly:
      let index = ide.changeHistory.find(batch)
      if index >= 0: ide.changeHistory.delete(index)
      ide.discardDiskStep(batch)
    for target in batch.targets:
      if target.editor != nil: target.version = target.model.version
    result = ""
