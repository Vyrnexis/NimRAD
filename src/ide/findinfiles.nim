## Native Find in Files. A SearchInput owns only values, so directory traversal,
## buffer alias resolution, I/O and nimvcl matching can all run on a worker.
## Display hits are per line. Opt in to exact matches only for consumers that
## need to retain the original bytes of matching sources.

import std/[os, algorithm, strutils, sets, atomics, tables, sequtils]
import nimvcl/controls/[codemodel, search]
import ./[project, gitignore, fileio]

const
  MaxHits* = 1000
  MaxFileSize* = 2_000_000
  MaxFiles* = 5000
  MaxHitText = 300
  MaxSearchBytes* = 32 * 1024 * 1024  ## each of edited inputs and retained originals
  MaxSearchSpans* = 50_000
  MaxWalkEntries = 100_000            # bound sorted directory entries and visited set
  MaxWalkDepth = 128
  RegexWork* = 500_000
    ## Pattern size times line length a regular expression may search. nimvcl's
    ## matcher gives up on a line silently when its backtracking stack (2M
    ## entries) or step budget runs out, which is about program size times line
    ## length; this stays well below. Lines longer than `regexLineLimit` are not
    ## searched and the file is reported, never searched in part.

type
  FindScope* = enum fsUnits, fsFolder

  FindOptions* = object
    text*: string
    caseSensitive*, wholeWord*, regex*: bool
    scope*: FindScope

  FindHit* = object
    file*: string
    line*, col*: int         ## 1-based (col counts bytes)
    text*: string            ## the line, stripped and cut

  SourceKind* = enum skDisk, skCode, skFormText, skDesign

  SearchBuffer = object
    path, text: string
    kind: SourceKind
    oversized: bool
    onDisk: bool                ## unmodified editor: the file's bytes, as the editor holds them

  SearchInput* = object
    options: FindOptions
    dir: string
    ignoredDirs: seq[string]
    units: seq[string]
    buffers: seq[SearchBuffer]
    bufferBytes: int
    keepMatches, replacing: bool
    replacement: string

  FindSpan* = object
    newText*: string         ## expanded on the worker for Replace in Files
    match*: Match            ## zero-based model positions for Searcher.replacementFor
    first*, past*: int       ## half-open byte range in original, including BOM/EOL offsets

  MatchedSource* = object
    file*: string            ## enumerated path
    sourcePath*: string      ## edited buffer's path, or resolved disk path
    kind*: SourceKind
    original*: string        ## unmodified bytes for revalidation and splicing
    spans*: seq[FindSpan]

  FindResult* = object
    hits*: seq[FindHit]
    files*: int              ## files that have a hit
    scanned*: int            ## files read
    skipped*: int            ## too big, binary or unreadable files
    skippedDirs*: int
    truncated*: bool         ## more than MaxHits matching lines
    fileLimit*: bool         ## another eligible file after MaxFiles
    walkLimit*: bool         ## traversal memory/depth budget exhausted
    cancelled*: bool
    error*: string
    sources*: seq[MatchedSource]   ## only with keepMatches, complete files only
    matchLimit*: bool              ## original bytes or span budget exhausted
    invalidSources*: int           ## matched, but repaired UTF-8 has no safe raw spans
    longLines*: int                ## files with a line over `regexLineLimit`, not searched

  TextOf* = proc(file: string, text: var string): bool
    ## Gives the text of a file that is not the one on disk (an edited unit);
    ## false = read the file.

  CancelFlag* = ptr Atomic[bool]

proc stopped(flag: CancelFlag): bool {.inline.} =
  flag != nil and flag[].load(moRelaxed)

func isSourceExt(name: string): bool {.inline.} =
  name.len > 4 and name[^4] == '.' and
    name[^3] in {'n', 'N'} and name[^2] in {'i', 'I'} and
    name[^1] in {'m', 'M', 'f', 'F'}

proc searchInput*(p: Project, o: FindOptions, keepMatches = false): SearchInput =
  ## Snapshot project paths without touching the filesystem.
  result.options = o
  result.keepMatches = keepMatches
  case o.scope
  of fsUnits:
    result.units.add p.mainPath
    for u in p.units: result.units.add p.nimPathOf(u)
  of fsFolder:
    result.dir = p.dir
    result.ignoredDirs = p.allProfileIgnoredDirs

proc replaceWith*(input: var SearchInput, replacement: string) =
  ## An empty replacement is a deletion, distinct from a search for spans.
  input.keepMatches = true
  input.replacing = true
  input.replacement = replacement

proc addOversizedBuffer*(input: var SearchInput, path: string, kind: SourceKind) =
  ## Mark a path as skipped without materialising the oversized editor text.
  if path.len > 0:
    input.buffers.add SearchBuffer(path: path, kind: kind, oversized: true)

proc addUnmodifiedBuffer*(input: var SearchInput, path: string, kind: SourceKind) =
  ## An editor without unsaved changes holds exactly the decoded file. Let the
  ## worker read it instead of copying the text and charging the byte budget.
  if path.len > 0: input.buffers.add SearchBuffer(path: path, kind: kind, onDisk: true)

proc addBuffer*(input: var SearchInput, path: string, text: sink string, kind: SourceKind) =
  ## Never fall back to stale disk text for oversized edits.
  if path.len == 0: return
  if text.len > MaxFileSize:
    input.addOversizedBuffer(path, kind)
    return
  if input.bufferBytes + text.len > MaxSearchBytes:
    raise newException(ValueError, "Too much unsaved text to search. Save some changes and retry.")
  input.bufferBytes += text.len
  input.buffers.add SearchBuffer(path: path, text: move text, kind: kind)

proc canonical(path: string): string =
  try: expandFilename(path) except OSError: normalizedPath(absolutePath(path))

proc bufferIndex(input: SearchInput, cancel: CancelFlag): Table[string, int] =
  for i, buf in input.buffers:
    if cancel.stopped: break
    # The file's identity, not its spelling: a name compared lexically can
    # name another file after a link (`lnk/..`) or differ only in case.
    let key = fileKey(buf.path)
    if key notin result: result[key] = i

proc lookup(index: Table[string, int], file: string): int =
  if index.len == 0 or file.len == 0: return -1
  index.getOrDefault(fileKey(file), -1)

proc editedText*(input: SearchInput): TextOf =
  ## Compatibility adapter for synchronous file-list callers.
  if input.buffers.len == 0: return nil
  let index = input.bufferIndex(nil)
  result = proc(file: string, text: var string): bool =
    let i = index.lookup(file)
    if i < 0: return false
    text = if input.buffers[i].oversized: newString(MaxFileSize + 1) else: input.buffers[i].text
    true

proc missingEdited(input: SearchInput): Table[string, string] =
  ## Edited buffers whose file is not on disk (deleted or not saved yet), by
  ## `fileKey`: the disk enumeration cannot find them, yet their text counts.
  for buf in input.buffers:
    if not buf.onDisk and not fileExists(buf.path):
      result[fileKey(buf.path)] = buf.path

proc enumerate(input: SearchInput, status: var FindResult, cancel: CancelFlag): seq[string] =
  let missing = input.missingEdited
  case input.options.scope
  of fsUnits:
    var seen: HashSet[string]
    for f in input.units:
      if cancel.stopped: break
      let key = fileKey(f)
      if seen.containsOrIncl(key): continue
      if fileExists(f) or key in missing: result.add f
      else: inc status.skipped
  of fsFolder:
    var visited: HashSet[string]
    var visitedIds: HashSet[tuple[dev: DeviceId, file: FileId]]
    var walked = 0
    let root = if input.dir.len == 0: "." else: input.dir
    let top = canonical(root)
    var ignored: HashSet[string]
    for path in input.ignoredDirs: ignored.incl pathKey(canonical(path))
    let (rootIgn, lead) = workspaceIgnores(top)
    proc keyOf(rel: string): string =
      if lead.len == 0: rel elif rel.len == 0: lead else: lead & "/" & rel
    type Entry = tuple[kind: PathComponent, name: string]
    var pending = 0
    proc walk(dir, realDir, rel: string, outer: Ignores, depth: int,
              acc: var seq[string], info: var FindResult) =
      if depth > MaxWalkDepth or walked >= MaxWalkEntries:
        info.walkLimit = true
        return
      # A folder is known by its id; only one without an id by its name.
      try:
        let fi = getFileInfo(dir, followSymlink = true)
        if visitedIds.containsOrIncl((fi.id.device, fi.id.file)): return
      except OSError:
        if visited.containsOrIncl(pathKey(realDir)): return
      inc walked
      var entries: seq[Entry]
      var hasGitignore, isRepo = false
      try:
        for kind, name in walkDir(dir, relative = true, checkDir = true):
          if cancel.stopped: return
          if name == ".gitignore" and kind in {pcFile, pcLinkToFile}: hasGitignore = true
          if name == ".git": isRepo = true
          if kind in {pcDir, pcLinkToDir}:
            if name.startsWith(".") or name == "nimcache": continue
            # Replace in Files never goes through a folder link (a symlink or,
            # on Windows, any reparse point such as a junction): a path below
            # one cannot be proven to stay inside the project folder, as
            # Windows does not resolve junctions in a path's folders.
            if kind == pcLinkToDir and input.replacing: continue
          elif not isSourceExt(name): continue
          if pending >= MaxWalkEntries:
            info.walkLimit = true
            return
          entries.add (kind, name)
          inc pending
      except OSError:
        pending -= entries.len
        inc info.skippedDirs
        return
      entries.sort(proc(a, b: Entry): int = cmp(a.name, b.name))
      var ign = if isRepo and rel.len > 0: repoIgnores(dir, keyOf(rel)) else: outer
      if hasGitignore:
        ign = withIgnoreFile(ign, dir / ".gitignore", keyOf(rel))
      for (kind, name) in entries:
        if cancel.stopped or info.fileLimit or info.walkLimit: return
        let childRel = if rel.len == 0: name else: rel & "/" & name
        let isDir = kind in {pcDir, pcLinkToDir}
        if ign.len > 0 and isIgnored(ign, keyOf(childRel), isDir): continue
        let path = dir / name
        if isDir:
          let nextReal = if kind == pcDir: realDir / name else: canonical(path)
          if pathKey(nextReal) in ignored: continue
          walk(path, nextReal, childRel, ign, depth + 1, acc, info)
        elif acc.len >= MaxFiles:
          info.fileLimit = true
          return
        else:
          acc.add path
      pending -= entries.len
    walk(root, top, "", rootIgn, 0, result, status)
    for path in missing.values:
      if cancel.stopped or status.fileLimit or status.walkLimit: break
      # The profiles' output and cache folders are skipped as in the walk (never the top itself).
      if isSourceExt(extractFilename(path)) and path.isInside(top) and
         not input.ignoredDirs.anyIt(fileKey(it) != fileKey(top) and path.isInside(it)):
        if result.len >= MaxFiles:
          status.fileLimit = true
          break
        result.add path

proc projectFiles*(p: Project, scope: FindScope): seq[string] =
  ## The files `findInFiles` reads, in a stable order.
  var status: FindResult
  enumerate(searchInput(p, FindOptions(scope: scope)), status, nil)

proc cut(line: string): string =
  result = line.strip
  if result.len > MaxHitText:
    var n = MaxHitText
    while n > 0 and (result[n].ord and 0xC0) == 0x80: dec n
    result = result[0 ..< n] & "..."

proc readSource(path: string, text: var string): bool =
  try:
    let info = getFileInfo(path)
    if info.isSpecial or info.size < 0 or info.size > MaxFileSize: return false
    let f = open(path)
    defer: f.close()
    # A file that grows or shrinks while opening must not yield a partial source.
    text = newString(info.size.int + 1)
    if f.readBuffer(addr text[0], text.len) != info.size: return false
    text.setLen(info.size.int)
    true
  except CatchableError:
    false

func regexLineLimit*(pattern: string): int =
  ## The longest line a regular expression `pattern` searches completely (see
  ## `RegexWork`). A counted repetition `{n}` copies its body n times.
  var rep = 1
  var i = 0
  while i < pattern.len:
    if pattern[i] == '\\':
      i += 2
      continue
    if pattern[i] == '{':
      var n = 0
      var j = i + 1
      var counted = false
      while j < pattern.len and pattern[j] in {'0'..'9', ','}:
        if pattern[j] == ',': n = 0
        elif n < RegexWork: n = n * 10 + (pattern[j].ord - '0'.ord)
        counted = true
        inc j
      if counted and j < pattern.len and pattern[j] == '}':
        rep = min(rep * max(n, 1), RegexWork)
    inc i
  max(1, RegexWork div max(1, pattern.len * rep))

proc scan(input: SearchInput, files: seq[string], textOf: TextOf,
          cancel: CancelFlag): FindResult =
  let o = input.options
  if o.text.len == 0: return
  var searcher: Searcher
  try:
    searcher = newSearcher(o.text, SearchOptions(ignoreCase: not o.caseSensitive,
                                                 wholeWord: o.wholeWord, regex: o.regex))
  except RegexError as e:
    result.error = "bad regular expression: " & e.msg
    return
  let index = input.bufferIndex(cancel)
  let model = newCodeModel()
  let lineLimit = if o.regex: regexLineLimit(o.text) else: high(int)
  var retained, spanCount, replacementBytes: int
  for f in files:
    if cancel.stopped: break
    var text = ""
    let i = index.lookup(f)
    if i >= 0:
      if input.buffers[i].oversized:
        inc result.skipped
        continue
      if input.buffers[i].onDisk:
        if not readSource(f, text):
          inc result.skipped
          continue
        text = decodeFileText(text)
      else:
        text = input.buffers[i].text
    elif (textOf == nil or not textOf(f, text)) and not readSource(f, text):
      inc result.skipped
      continue
    if text.len > MaxFileSize or '\0' in text:
      inc result.skipped
      continue
    let report = model.loadText(text)
    if lineLimit < text.len:
      var long = false
      for l in 0 ..< model.lineCount:
        if model.line(l).len > lineLimit:
          long = true
          break
      if long:
        inc result.longLines
        continue
    inc result.scanned
    var lastLine = -1
    var spans: seq[FindSpan]
    var lineStart = if report.bom: 3 else: 0
    var line = 0
    var eol = "\n"
    if input.replacing and i < 0:
      let first = text.find({'\r', '\n'})
      if first >= 0 and text[first] == '\r':
        eol = if first + 1 < text.len and text[first+1] == '\n': "\r\n" else: "\r"
    for mt in searcher.matches(model):
      if cancel.stopped: break
      let colShift = if i >= 0 and report.bom and mt.a.line == 0: 3 else: 0
      if mt.a.line != lastLine:
        if result.hits.len >= MaxHits:
          result.truncated = true
          break
        if lastLine < 0:
          inc result.files
          if input.keepMatches and report.invalidBytes > 0: inc result.invalidSources
        lastLine = mt.a.line
        result.hits.add FindHit(file: f, line: mt.a.line + 1, col: mt.a.col + colShift + 1,
                                text: cut(model.line(mt.a.line)))
      if input.keepMatches and report.invalidBytes == 0 and not result.matchLimit:
        if retained + text.len > MaxSearchBytes or spanCount >= MaxSearchSpans:
          result.matchLimit = true
          continue
        # Walk raw terminators once, preserving mixed LF, CRLF and lone CR.
        while line < mt.a.line:
          lineStart += model.line(line).len
          if text[lineStart] == '\r' and lineStart + 1 < text.len and text[lineStart + 1] == '\n':
            inc lineStart
          inc lineStart
          inc line
        var matchPos = mt
        if colShift > 0:
          matchPos.a.col += colShift
          if matchPos.b.line == 0: matchPos.b.col += colShift
        var newText: string
        if input.replacing:
          # Expand against the original model, before any BOM column shift.
          let size = mt.b.col - mt.a.col
          if o.regex and size > 0 and input.replacement.len > MaxSearchBytes div size * 2:
            # Bound even a single expansion of many copies of a large capture.
            if input.replacement.count({'$', '\\'}) > MaxSearchBytes div size:
              result.matchLimit = true
              continue
          newText = searcher.replacementFor(model, mt, input.replacement)
          if i < 0 and '\n' in newText:
            # A line keeps its own terminator. The file's first one only covers
            # an unterminated last line.
            var lineEol = eol
            let at = lineStart + model.line(mt.a.line).len
            if at < text.len:
              lineEol = if text[at] != '\r': "\n"
                        elif at + 1 < text.len and text[at + 1] == '\n': "\r\n"
                        else: "\r"
            if lineEol != "\n": newText = newText.replace("\n", lineEol)
          replacementBytes += newText.len
          if replacementBytes > MaxSearchBytes:
            result.matchLimit = true
            continue
        spans.add FindSpan(match: matchPos, first: lineStart + mt.a.col,
                           past: lineStart + mt.b.col, newText: move newText)
        inc spanCount
    if cancel.stopped or result.truncated: break
    if spans.len > 0 and not result.matchLimit:
      retained += text.len
      result.sources.add MatchedSource(file: f,
        sourcePath: (if i >= 0: input.buffers[i].path else: canonical(f)),
        kind: (if i >= 0: input.buffers[i].kind else: skDisk),
        original: move text, spans: move spans)
  result.cancelled = cancel.stopped

proc searchProject*(input: SearchInput, cancel: CancelFlag = nil): FindResult =
  ## Enumerate and scan a snapshot. A cancelled or limited search is incomplete.
  if cancel.stopped: return FindResult(cancelled: true)
  if input.options.text.len == 0: return
  if input.options.regex:
    try:
      {.cast(gcsafe).}:
        discard newSearcher(input.options.text,
          SearchOptions(ignoreCase: not input.options.caseSensitive,
                        wholeWord: input.options.wholeWord, regex: true))
    except RegexError as e:
      return FindResult(error: "bad regular expression: " & e.msg)
  var status: FindResult
  let files = enumerate(input, status, cancel)
  if cancel.stopped: return FindResult(cancelled: true)
  # nimvcl's recursive regex parser and model notifications lack gcsafe.
  # Both are local here, with no model observers or TextOf callback.
  {.cast(gcsafe).}:
    result = scan(input, files, nil, cancel)
  result.fileLimit = status.fileLimit
  result.walkLimit = status.walkLimit
  result.skipped += status.skipped
  result.skippedDirs = status.skippedDirs

func incomplete*(r: FindResult): bool =
  ## Check before planning edits. Limited scans may contain partial display
  ## rows, but never partial span sets for a file in sources.
  r.cancelled or r.error.len > 0 or r.truncated or r.fileLimit or r.walkLimit or
    r.matchLimit or r.invalidSources > 0 or r.skipped > 0 or r.skippedDirs > 0 or
    r.longLines > 0

proc findInFiles*(files: seq[string], o: FindOptions, textOf: TextOf = nil): FindResult =
  scan(SearchInput(options: o), files, textOf, nil)
