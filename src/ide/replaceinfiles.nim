## Plan replacements against the worker's immutable bytes. Only the UI thread
## keeps references to request-time editors and their native history.
import std/[algorithm, os, sets, strutils, tables]
import nimvcl
import ./[fileio, findinfiles, ideform, occurrences, project, uniteditor]

type
  ReplaceSnapshot* = ref object
    buffers: Table[string, ChangeTarget]
    designs: HashSet[string]     ## `fileKey` of forms open in the designer only
    readOnly: HashSet[string]    ## `fileKey` of files open in an editor that cannot be changed
  ReplacementPlan* = object
    review*: ChangeReview
    project: Project
    targets: seq[ChangeTarget]
    when not defined(nimradNoAi):
      moved*: proc(applied: bool)

proc skipReadOnly*(snapshot: ReplaceSnapshot, path: string) =
  ## A file shown in an external or read-only editor is reported, never replaced.
  if path.len > 0: snapshot.readOnly.incl fileKey(path)

proc remember*(snapshot: ReplaceSnapshot, path: string, ed: UnitEditor, form = false) =
  let c = if form: ed.formText else: ed.code
  if path.len > 0 and c != nil and c.readOnly: snapshot.skipReadOnly path
  if form and not (ed.textViewVisible or ed.textPending):
    snapshot.designs.incl fileKey(path)
  else:
    snapshot.buffers[path] = ChangeTarget(editor: ed, formText: form,
      model: c.model, version: c.model.version)

func scanNotice*(r: FindResult): string =
  if not r.incomplete: return
  var reasons: seq[string]
  if r.cancelled: reasons.add "cancelled"
  if r.error.len > 0: reasons.add r.error
  if r.truncated: reasons.add "matching line limit reached"
  if r.fileLimit: reasons.add "file limit reached"
  if r.walkLimit: reasons.add "folder traversal limit reached"
  if r.matchLimit: reasons.add "match or size limit reached"
  if r.invalidSources > 0: reasons.add $r.invalidSources & " files with invalid UTF-8"
  if r.skipped > 0: reasons.add $r.skipped & " oversized, binary or unreadable files skipped"
  if r.skippedDirs > 0: reasons.add $r.skippedDirs & " folders skipped"
  if r.gaveUp.len > 0: reasons.add r.gaveUpText
  "Incomplete scan (" & reasons.join(", ") & "). Only fully scanned files are included."

func excerpt(s: string): string =
  var n = min(s.len, 48)
  while n > 0 and n < s.len and (s[n].ord and 0xC0) == 0x80: dec n
  result = s[0 ..< n].replace("\r", "").replace("\n", "\\n")
  if n < s.len: result.add "…"

proc replacementFile(t: ChangeTarget, path: string, spans: seq[FindSpan]): ReviewFile =
  let disk = t.editor == nil
  result = ReviewFile(path: path, onDisk: disk,
    current: if disk: decodeFileText(t.before) else: t.before)
  var changes: seq[FindSpan]
  var past = 0
  for s in spans:
    if s.first < past or s.past < s.first or s.past > t.before.len:
      raise newException(ValueError, "Overlapping or invalid matches in " & path)
    past = s.past
    let old = t.before[s.first ..< s.past]
    if old == s.newText: continue
    let pos = s.match.a
    result.matches.add ReviewMatch(checked: true,
      label: $(pos.line + 1) & ":" & $(pos.col + 1) & "  " &
        excerpt(old) & " → " & excerpt(s.newText))
    changes.add s
  result.changes = result.matches.len
  result.dirty = true   # `proposed` and the payload are built on first use
  result.rebuild = proc(file: ReviewFile) =
    # Splice raw bytes forward. Group editor edits per line, then apply them
    # backwards so all coordinates still refer to the original document.
    var cursor = 0
    file.changes = 0
    t.after = newStringOfCap(t.before.len)
    t.edits.setLen 0
    for i, s in changes:
      if not file.matches[i].checked: continue
      inc file.changes
      let gap = t.before[cursor ..< s.first]
      t.after.add gap
      t.after.add s.newText
      cursor = s.past
      if not disk:
        let (a, b) = s.match
        if t.edits.len > 0 and t.edits[^1].line == a.line:
          t.edits[^1].newText.add gap
          t.edits[^1].newText.add s.newText
          t.edits[^1].endCol = b.col
        else:
          t.edits.add TextEditSpan(line: a.line, col: a.col, endLine: b.line,
                                   endCol: b.col, newText: s.newText)
    t.edits.reverse()
    t.after.add t.before[cursor ..< t.before.len]
    if t.after == t.before: file.changes = 0
    file.proposed = if disk: decodeFileText(t.after) else: t.after

proc prepareReplacements*(p: Project, r: FindResult, snapshot: ReplaceSnapshot,
                          scope: FindScope): ReplacementPlan =
  result.project = p
  result.review = ChangeReview(title: "Replace in Files", notice: r.scanNotice)
  # A file the regular expression gave up on may hold matches nobody saw: the
  # plan is refused as a whole, also for the files that were scanned completely
  # (replacing in only some of the files would leave the project half changed).
  if r.cancelled or r.error.len > 0 or r.gaveUp.len > 0: return
  var seen: HashSet[string]
  var designs, outside, readOnly, linked = 0
  let root = canonicalPath(p.dir)
  for src in r.sources:
    let path = if src.kind == skDisk: src.sourcePath else: canonicalPath(src.sourcePath)
    let key = fileKey(path)
    if seen.containsOrIncl(key): continue
    if not path.isInside(root):
      inc outside
      continue
    if src.kind == skDesign or key in snapshot.designs:
      inc designs
      continue
    if key in snapshot.readOnly:
      inc readOnly
      continue
    if src.kind == skDisk:
      # Replacing writes a new file and renames it over the old name: other
      # names of a hard-linked file would keep the old text.
      let links = try: getFileInfo(path).linkCount except OSError: 1
      if links > 1:
        inc linked
        continue
    var t = ChangeTarget()
    if src.kind != skDisk:
      let saved = snapshot.buffers.getOrDefault(src.sourcePath)
      if saved == nil: raise newException(ValueError, "Missing editor snapshot for " & path)
      t[] = saved[]
    t.path = path
    t.folderTarget = scope == fsFolder
    t.before = src.original
    let file = replacementFile(t, relPosix(path, root), src.spans)
    if file.matches.len > 0:
      result.review.files.add file
      result.targets.add t
  if designs > 0:
    result.review.notice.add " Skipped " & $designs & " open designs. Open them as text to replace."
  if readOnly > 0:
    result.review.notice.add " Skipped " & $readOnly & " files open in read-only editors."
  if linked > 0:
    result.review.notice.add " Skipped " & $linked &
      " files with several hard links. Replacing would separate their names."
  if outside > 0:
    result.review.notice.add " Skipped " & $outside & " files outside the project folder."

when not defined(nimradNoAi):
  proc addWhole*(plan: var ReplacementPlan, path, before, after: string) =
    ## A closed file as one change. An empty `before` creates it. The files of such a
    ## plan depend on each other, so the review takes all of them or none.
    for file in plan.review.files:
      file.refresh()
      file.rebuild = nil
    plan.review.files.add(ReviewFile(path: relPosix(path, canonicalPath(plan.project.dir)),
      current: decodeFileText(before), proposed: decodeFileText(after), changes: 1, onDisk: true))
    plan.targets.add(ChangeTarget(path: path, before: before, after: after, folderTarget: true,
      fresh: before.len == 0))

proc selectedBatch*(plan: ReplacementPlan): ChangeBatch =
  result = ChangeBatch(project: plan.project, replacement: true)
  when not defined(nimradNoAi): result.moved = plan.moved
  for i, f in plan.review.files:
    f.refresh()
    if f.changes > 0:
      result.count += f.changes
      # A retained review must not be able to change the undo payload.
      let target = ChangeTarget()
      target[] = plan.targets[i][]
      result.targets.add target
