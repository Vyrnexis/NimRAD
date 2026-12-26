## Non-mutating comparisons against the active source or form buffer.
import std/os
import nimvcl
import ./[ideform, uniteditor, fileio, gitdiff]

const TooLarge = "File is too large to compare (16 MiB limit)"

proc readForCompare(file: string): string =
  if getFileSize(file) > MaxCompareBytes:
    raise newException(IOError, TooLarge)
  readFile(file)

proc currentText(ed: UnitEditor, form: bool): string =
  # Never switch views or apply pending form edits just to preview a diff.
  if not form: return ed.code.text
  if ed.designModified: return ed.pendingFormText
  # A clean designer can omit default properties when serialized.
  # Its original text on disk preserves those properties and formatting.
  decodeFileText(readForCompare(ed.watchedFiles[1]))

proc compareVersion*(ide: IdeForm, ed: UnitEditor, form: bool,
                     oldBytes, caption: string): ActResult =
  inc ide.compareGeneration
  let files = ed.watchedFiles
  if files.len <= ord(form): return (false, "The editor has no matching file")
  let file = files[ord(form)]
  let current = ed.currentText(form)
  if max(oldBytes.len, current.len) > MaxCompareBytes:
    ide.say TooLarge
    return (false, TooLarge)
  let oldText = decodeFileText(oldBytes)
  var diff: LineDiff
  if oldText != current: diff = lineDiff(oldText, current)
  if diff.changes.len == 0:
    result = (false, "No changes")
  else:
    ide.showDiff(file.extractFilename, caption, move(diff))
    result = (true, "Compared " & file.extractFilename & " with " & caption)
  ide.say result.msg

proc compareSaved*(ide: IdeForm, ed: UnitEditor) =
  if ed == nil: return
  let form = not ed.codeShown
  let files = ed.watchedFiles
  if files.len <= ord(form):
    ide.say "The editor has no saved file"
    return
  try:
    let saved = readForCompare(files[ord(form)])
    if form and not ed.designModified:
      inc ide.compareGeneration
      ide.say "No changes"
    else:
      discard ide.compareVersion(ed, form, saved, "Saved")
  except CatchableError as e:
    ide.say "Cannot compare with saved file: " & e.msg

proc compareHead*(ide: IdeForm, ed: UnitEditor) =
  if ed == nil: return
  let form = not ed.codeShown
  let files = ed.watchedFiles
  if files.len <= ord(form):
    ide.say "The editor has no file to compare"
    return
  let file = files[ord(form)]
  if not ide.gitAllowed(file.parentDir):
    ide.say "Git is off: this folder is not trusted (Project > Folder Trust)"
    return
  inc ide.compareGeneration
  let generation = ide.compareGeneration
  ide.say "Reading Git HEAD for " & file.extractFilename & "..."
  requestGitHead(file, proc(content, error: string) =
    if generation != ide.compareGeneration or modalForm() != nil or
        ide.activeEditor != ed or file notin ed.watchedFiles or
        form != (not ed.codeShown): return
    if error.len > 0:
      ide.say error
      return
    try:
      discard ide.compareVersion(ed, form, content, "Git HEAD")
    except CatchableError as e:
      ide.say "Cannot compare with Git HEAD: " & e.msg)
