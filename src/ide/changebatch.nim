## A workspace edit is prepared once. The exact bytes that passed validation
## are also the ones reviewed, compared before writing and used for rollback.
import std/[os, strutils, tables]
from std/unicode import validateUtf8
import nimvcl
import ./[fileio, ideform, lspcmds, occurrences, project, uniteditor]

type
  ChangeTarget* = ref object
    path*: string
    editor*: UnitEditor
    model: CodeModel
    version: int
    before*, after*: string        # raw bytes on disk, LF text in editors
    edits*: seq[TextEditSpan]
  ChangeBatch* = ref object
    project: Project
    targets*: seq[ChangeTarget]
    count*: int
  ChangeWriter* = proc(path, text: string)

proc projectEditor(ide: IdeForm, path: string): UnitEditor =
  if ide.project == nil or ide.unitOfFile(path).len == 0 or
     canonicalPath(path) != path or not path.isRelativeTo(canonicalPath(ide.project.dir)):
    raise newException(IOError, "not a unit inside the project")
  for ed in ide.editors:
    let file = lspFileOf(ed)
    if file.len > 0 and canonicalPath(file) == path:
      if ed.isExternal or ed.project != ide.project or ed.code.readOnly:
        raise newException(IOError, "read-only editor")
      if result != nil: raise newException(IOError, "multiple editors for the same file")
      result = ed
  if result == nil and fpUserWrite notin getFilePermissions(path):
    raise newException(IOError, "file is not writable")

proc snapshot(ide: IdeForm, path: string): ChangeTarget =
  let ed = ide.projectEditor(path)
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

proc prepareRename*(ide: IdeForm, plans: seq[FileRenamePlan], oldName, newName: string,
                    versions = initTable[string, int]()): ChangeBatch =
  ## Merge duplicate file entries and validate every span before any writes.
  result = ChangeBatch(project: ide.project)
  var order: seq[string]
  var merged: Table[string, seq[TextEditSpan]]
  for plan in plans:
    if plan.edits.len == 0: continue
    if plan.file.len == 0: raise newException(IOError, "missing file name")
    let path = canonicalPath(plan.file)
    if path notin merged: order.add path
    merged.mgetOrPut(path, @[]).add plan.edits
  for path in order:
    try:
      let t = ide.snapshot(path)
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

proc editBuffer(t: ChangeTarget) =
  let c = t.editor.code
  c.beginUndoGroup()
  try:
    for e in t.edits:
      c.replaceRange((e.line, e.col), (e.endLine, e.endCol), e.newText)
  finally:
    c.endUndoGroup()

proc applyBatch*(ide: IdeForm, batch: ChangeBatch, writeClosed: ChangeWriter = nil): bool =
  var current: ChangeTarget
  var written: seq[ChangeTarget]
  try:
    if ide.project != batch.project: raise newException(IOError, "project changed")
    for t in batch.targets:
      current = t
      ide.checkTarget(t, t.before, true)
    # Write closed files first. A failed write leaves editor undo stacks intact.
    for t in batch.targets:
      if t.editor != nil: continue
      current = t
      ide.checkTarget(t, t.before, true)
      if writeClosed == nil: writeFileAtomicIfUnchanged(t.path, t.after, t.before)
      else: writeClosed(t.path, t.after)
      written.add t
    # A file or buffer could have changed while another file was written.
    for t in batch.targets:
      current = t
      ide.checkTarget(t, if t.editor == nil: t.after else: t.before, true)
    for t in batch.targets:
      if t.editor == nil: continue
      current = t
      ide.checkTarget(t, t.before, true)
      t.editBuffer()
      written.add t
      if t.editor.code.text != t.after: raise newException(IOError, "editor change failed")
    ide.actionsDirty = true
    ide.updateTabs()
    result = true
  except CatchableError as e:
    var lost: seq[string]
    for i in countdown(written.high, 0):
      let t = written[i]
      try:
        ide.checkTarget(t, t.after, false)
        if t.editor == nil: writeFileAtomicIfUnchanged(t.path, t.before, t.after)
        elif not t.editor.code.undo(): lost.add extractFilename(t.path)
      except CatchableError: lost.add extractFilename(t.path)
    var msg = "Rename not applied: "
    if current != nil: msg.add extractFilename(current.path) & ": "
    msg.add e.msg
    if lost.len > 0: msg.add "; could not restore " & lost.join(", ") & " - check these files"
    elif written.len > 0: msg.add "; the files already written were restored"
    ide.fail msg
