## Filesystem discovery, workspace containment, form-pair detection, and
## nimvcl-usage detection for folder-backed workspaces.
##
## Kept independent of `IdeForm`, dialogs, docking, and `project.nim` so both
## the project model and future folder utilities can share it cleanly.

import std/[algorithm, os, strutils]
import nimvcl/controls/nimlexer
import nimvcl/dsl/[nfmsyntax, nifform]
import ./[fileio, formfile, nimsource]

const
  DefaultIgnoredDirs* = [
    ".git", ".hg", ".svn",
    "nimcache", ".nimcache",
    "build", "bin",
    "node_modules"
  ]
  ExampleDirNames = [
    "examples", "example", "samples", "sample",
    "demos", "demo", "docs", "doc",
    "vendor", "deps", "third_party", "thirdparty"
  ]
  MaxFolderEntries* = 100_000
  MaxFolderDepth* = 64
  MaxScanFileSize = 2_000_000
  RecognizedFormRoots = ["Form", "Frame", "DataModule"]

type
  FolderEntryKind* = enum
    fekDir, fekFile

  FolderEntry* = object
    relativePath*: string   ## normalized POSIX path relative to rootDir
    name*: string           ## basename
    kind*: FolderEntryKind
    isSymlink*: bool

  FolderIndex* = object
    rootDir*: string        ## canonical absolute root directory
    entries*: seq[FolderEntry]
    nimFiles*: seq[string]  ## normalized relative paths of discovered `.nim` files
    truncated*: bool        ## true when entry or depth limits were hit

proc normalizeRelPath*(path: string): string =
  ## Normalizes a workspace-relative path to POSIX `/` separators with no leading `./`.
  result = toPosixPath(path)
  while result.startsWith("./"):
    result = result[2 .. ^1]
  result = result.strip(chars = {'/'}, leading = false)

proc isNimFilePath*(path: string): bool =
  ## True when `path` has a `.nim` extension (case-insensitive).
  path.splitFile.ext.toLowerAscii == ".nim"

proc isIgnoredDirName*(name: string): bool =
  ## True when a directory basename is always skipped during folder discovery.
  result = false
  for ign in DefaultIgnoredDirs:
    when FileSystemCaseSensitive:
      if name == ign: return true
    else:
      if cmpIgnoreCase(name, ign) == 0: return true

proc isExampleDirPath(relPath: string): bool =
  ## True when any directory segment inside the workspace root is an unrelated
  ## example, sample, demo, doc, or vendored dependency folder.
  result = false
  let parts = normalizeRelPath(relPath).split('/')
  for i in 0 ..< max(0, parts.len - 1):
    let seg = parts[i].toLowerAscii
    if seg in ExampleDirNames:
      return true

proc resolveContainedPath*(rootDir, path: string): string =
  ## Resolves `path` (absolute or relative to `rootDir`) to its physical path
  ## only when it exists and lies physically inside canonical `rootDir`.
  ## Returns "" when missing, unreadable, dangling, or escaping `rootDir`.
  result = ""
  if rootDir.len == 0 or path.len == 0: return ""
  var root = ""
  try:
    root = physicalPath(rootDir)
  except OSError:
    return ""
  if not dirExists(root): return ""
  let candidate = if path.isAbsolute: path else: root / path
  var resolved = ""
  try:
    resolved = physicalPath(candidate)
  except OSError:
    return ""
  if not insideDestination(resolved, root): return ""
  result = resolved

proc isInsideWorkspace*(rootDir, path: string): bool =
  ## True when `path` (existing or not) resolves physically to `rootDir` or inside it.
  if rootDir.len == 0 or path.len == 0: return false
  let root = resolveDestination(rootDir)
  if root.len == 0: return false
  let candidate = if path.isAbsolute: path else: root / path
  insideDestination(resolveDestination(candidate), root)

proc isIgnoredResolved(dirPath: string, ignored: openArray[string]): bool =
  result = false
  if ignored.len == 0: return false
  let dest = resolveDestination(dirPath)
  for ign in ignored:
    if sameDestination(dest, ign): return true

type WalkItem = tuple[kind: PathComponent, name: string]

proc cmpWalkItem(a, b: WalkItem): int =
  let aDir = a.kind in {pcDir, pcLinkToDir}
  let bDir = b.kind in {pcDir, pcLinkToDir}
  if aDir != bDir:
    return (if aDir: -1 else: 1)
  result = cmpIgnoreCase(a.name, b.name)
  if result == 0:
    result = cmp(a.name, b.name)

proc scanFolder*(rootDir: string, ignoredDirs: openArray[string] = []): FolderIndex =
  ## Enumerates directories and files under `rootDir` in deterministic order
  ## (directories before files, case-insensitive with exact-case tie-break).
  ## Skips `DefaultIgnoredDirs` and `ignoredDirs`, never follows directory
  ## symlinks, and only includes file symlinks whose target lies physically
  ## inside `rootDir`.
  let root = canonicalPath(rootDir)
  result = FolderIndex(rootDir: root, entries: @[], nimFiles: @[], truncated: false)
  if root.len == 0 or not dirExists(root): return

  var resolvedIgnored: seq[string] = @[]
  for d in ignoredDirs:
    if d.len > 0:
      resolvedIgnored.add resolveDestination(if d.isAbsolute: d else: root / d)

  proc walk(dir, relPrefix: string, depth: int, index: var FolderIndex) =
    if depth > MaxFolderDepth:
      index.truncated = true
      return
    var items: seq[WalkItem] = @[]
    try:
      for kind, name in walkDir(dir, relative = true, checkDir = true):
        items.add (kind, name)
    except OSError:
      return
    items.sort(cmpWalkItem)
    for item in items:
      if index.entries.len >= MaxFolderEntries:
        index.truncated = true
        return
      let fullPath = dir / item.name
      let rel = if relPrefix.len == 0: item.name else: relPrefix & "/" & item.name
      case item.kind
      of pcLinkToDir:
        # Never follow directory symlinks.
        continue
      of pcDir:
        if isIgnoredDirName(item.name) or isIgnoredResolved(fullPath, resolvedIgnored):
          continue
        index.entries.add FolderEntry(
          relativePath: rel,
          name: item.name,
          kind: fekDir,
          isSymlink: false
        )
        walk(fullPath, rel, depth + 1, index)
      of pcLinkToFile:
        # Include file symlinks only when their physical target stays inside root.
        if resolveContainedPath(index.rootDir, fullPath).len == 0:
          continue
        index.entries.add FolderEntry(
          relativePath: rel,
          name: item.name,
          kind: fekFile,
          isSymlink: true
        )
        if isNimFilePath(item.name):
          index.nimFiles.add rel
      of pcFile:
        index.entries.add FolderEntry(
          relativePath: rel,
          name: item.name,
          kind: fekFile,
          isSymlink: false
        )
        if isNimFilePath(item.name):
          index.nimFiles.add rel

  walk(root, "", 0, result)

# ------------------------------------------------------------- nimvcl / forms

proc readBoundedText(path: string, maxBytes = MaxScanFileSize): tuple[ok: bool, text: string] =
  result = (false, "")
  try:
    let fi = getFileInfo(path)
    if fi.kind != pcFile or fi.size < 0 or fi.size > maxBytes:
      return (false, "")
    result = (true, readFile(path))
  except CatchableError:
    result = (false, "")

proc stripStringsAndComments(line: string, toks: openArray[Token]): string =
  result = line
  for t in toks:
    if t.kind in {tkComment, tkDocComment}:
      if t.start < result.len:
        result.setLen(t.start)
      return result.strip(leading = false)
    if t.kind in {tkString, tkChar}:
      let stop = min(t.start + t.len, result.len)
      for i in t.start ..< stop:
        result[i] = ' '

proc splitTopComma(s: string): seq[string] =
  result = @[]
  var depth = 0
  var cur = ""
  for ch in s:
    if ch == '[': inc depth
    elif ch == ']': dec depth
    if ch == ',' and depth == 0:
      result.add cur
      cur = ""
    else:
      cur.add ch
  result.add cur

proc cleanModuleItem(item: string): string =
  result = item.strip()
  for kw in [" as ", " except "]:
    let i = result.find(kw)
    if i >= 0:
      result = result[0 ..< i]
  result = result.strip().replace(" ", "").replace('\\', '/')

proc hasNimvclModule(listText: string): bool =
  result = false
  for rawItem in splitTopComma(listText):
    let q = rawItem.strip()
    let b = q.find('[')
    if b >= 0 and q.endsWith("]"):
      let prefix = cleanModuleItem(q[0 ..< b]).strip(chars = {'/'}, leading = false)
      for inner in splitTopComma(q[b + 1 ..< q.high]):
        let name = cleanModuleItem(inner)
        if name.len == 0: continue
        let full = if prefix.len > 0: prefix & "/" & name else: name
        if full.split('/')[0].toLowerAscii == "nimvcl": return true
    else:
      let name = cleanModuleItem(q)
      if name.len > 0 and name.split('/')[0].toLowerAscii == "nimvcl": return true

proc splitStatements(line: string): seq[string] =
  result = @[]
  for part in line.split(';'):
    var seg = part.strip()
    if seg.len == 0: continue
    # Support single-line `when ...: import nimvcl` and similar blocks.
    let colon = seg.find(':')
    if colon >= 0 and not seg.startsWith("import ") and not seg.startsWith("from "):
      let after = seg[colon + 1 .. ^1].strip()
      if after.startsWith("import ") or after == "import" or after.startsWith("from "):
        seg = after
    if seg.len > 0:
      result.add seg

proc importsNimvcl*(src: string): bool =
  ## True when `src` contains an explicit `import nimvcl` / `import nimvcl/...`
  ## or `from nimvcl` / `from nimvcl/...` statement outside comments and string
  ## literals.
  result = false
  let h = newNimHighlighter()
  var state = 0
  var collecting = false
  var expectIndented = false
  var importIndent = 0
  var collected = ""
  var toks: seq[Token] = @[]

  for raw in src.split('\n'):
    let line = raw.trimCr()
    toks.setLen(0)
    let inside = state != 0
    state = h.lexLine(line, state, toks)
    if inside: continue
    let code = stripStringsAndComments(line, toks)
    if code.strip().len == 0: continue
    let lineIndent = leadingIndent(code).len

    if collecting and expectIndented and lineIndent <= importIndent:
      if hasNimvclModule(collected): return true
      collected = ""
      collecting = false
      expectIndented = false

    for seg in splitStatements(code):
      if collecting:
        collected.add " " & seg
        let open = collected.count('[') - collected.count(']')
        if not expectIndented and open <= 0 and not seg.endsWith(","):
          if hasNimvclModule(collected): return true
          collected = ""
          collecting = false
      elif seg == "import" or seg.startsWith("import "):
        collecting = true
        expectIndented = seg == "import"
        importIndent = lineIndent
        collected = if seg.len > "import".len: seg["import".len .. ^1] else: ""
        let open = collected.count('[') - collected.count(']')
        if not expectIndented and open <= 0 and not seg.endsWith(","):
          if hasNimvclModule(collected): return true
          collected = ""
          collecting = false
      elif seg.startsWith("from "):
        let rest = seg["from ".len .. ^1]
        var importPos = rest.find(" import")
        if importPos < 0: importPos = rest.find("\timport")
        let modPart = if importPos >= 0: rest[0 ..< importPos] else: rest
        if hasNimvclModule(modPart): return true

  if collecting and collected.len > 0:
    result = hasNimvclModule(collected)

proc unquoteNimString(tok: string): string =
  if tok.len >= 6 and tok.startsWith("\"\"\"") and tok.endsWith("\"\"\""):
    return tok[3 .. ^4].replace('\\', '/')
  if tok.len >= 3 and tok[0] in {'r', 'R'} and tok[1] == '"' and tok[^1] == '"':
    return tok[2 .. ^2].replace("\"\"", "\"").replace('\\', '/')
  if tok.len >= 2 and tok[0] == '"' and tok[^1] == '"':
    result = ""
    var i = 1
    while i < tok.len - 1:
      if tok[i] == '\\' and i + 1 < tok.len - 1:
        case tok[i + 1]
        of '\\': result.add '\\'
        of '"': result.add '"'
        of '/': result.add '/'
        else: result.add tok[i + 1]
        i += 2
      else:
        result.add tok[i]
        inc i
    return result.replace('\\', '/')
  ""

proc loadFormTargets(src: string): seq[string] =
  ## Extracts literal form paths referenced by explicit `loadForm` calls
  ## outside comments and strings.
  result = @[]
  let h = newNimHighlighter()
  var state = 0
  var awaitingTarget = false
  var depth = 0
  var toks: seq[Token] = @[]

  for raw in src.split('\n'):
    let line = raw.trimCr()
    toks.setLen(0)
    let inside = state != 0
    state = h.lexLine(line, state, toks)
    if inside: continue

    var atStmtStart = true
    for t in toks:
      if t.kind in {tkComment, tkDocComment}:
        break
      let stop = min(t.start + t.len, line.len)
      let text = if t.start < stop: line[t.start ..< stop] else: ""
      if text.strip().len == 0: continue

      if awaitingTarget:
        if t.kind == tkPunct:
          if text == "(": inc depth
          elif text == ")": dec depth
          elif text in [":", ";"]:
            awaitingTarget = false
            depth = 0
        elif t.kind == tkString:
          let unquoted = unquoteNimString(text)
          if unquoted.len > 0:
            result.add unquoted
          awaitingTarget = false
          depth = 0
      elif t.kind == tkIdent and text == "loadForm" and atStmtStart:
        awaitingTarget = true
        depth = 0

      atStmtStart = t.kind == tkPunct and text in [";", ":"]

    if awaitingTarget and depth <= 0 and not line.strip().endsWith(","):
      awaitingTarget = false

proc isRecognizedNifContent(nifPath: string): bool =
  let (ok, text) = readBoundedText(nifPath)
  if not ok: return false
  let trimmed = text.strip(trailing = false)
  if not trimmed.startsWith("(.nif"): return false
  try:
    let root = parseFormText(text, nifPath)
    if root == nil or root.name.len == 0: return false
    result = root.className in RecognizedFormRoots or (root.inherited and root.ancestor.len > 0)
  except CatchableError:
    result = false

proc isRecognizedFormPair*(rootDir, nimPath, nifPath: string): bool =
  ## True when `nimPath` and `nifPath` are both physically inside `rootDir`,
  ## `nifPath` is a valid NimRAD/nimvcl NIF form file, and `nimPath` explicitly
  ## loads `nifPath` via `loadForm`. A coincidental filename match returns false.
  result = false
  let realNim = resolveContainedPath(rootDir, nimPath)
  let realNif = resolveContainedPath(rootDir, nifPath)
  if realNim.len == 0 or realNif.len == 0: return false
  if not isFormFile(realNif): return false
  if not isRecognizedNifContent(realNif): return false

  let (ok, nimText) = readBoundedText(realNim)
  if not ok: return false
  let nimDir = realNim.parentDir
  for target in loadFormTargets(nimText):
    if target.isAbsolute: continue
    let resolvedTarget = resolveContainedPath(rootDir, nimDir / target)
    if resolvedTarget.len > 0 and sameDestination(resolvedTarget, realNif):
      return true

proc findPairedForm*(rootDir, nimPath: string): string =
  ## Returns the normalized root-relative path of the recognized `.nif` form
  ## explicitly loaded by `nimPath`, or "" when none exists.
  result = ""
  let realRoot = canonicalPath(rootDir)
  let realNim = resolveContainedPath(realRoot, nimPath)
  if realNim.len == 0: return ""

  let siblingNif = realNim.changeFileExt(NifExt)
  if fileExists(siblingNif) and isRecognizedFormPair(realRoot, realNim, siblingNif):
    return normalizeRelPath(relPosix(siblingNif, realRoot))

  let (ok, nimText) = readBoundedText(realNim)
  if not ok: return ""
  let nimDir = realNim.parentDir
  for target in loadFormTargets(nimText):
    if target.isAbsolute: continue
    let resolvedTarget = resolveContainedPath(realRoot, nimDir / target)
    if resolvedTarget.len > 0 and isFormFile(resolvedTarget) and
       isRecognizedNifContent(resolvedTarget):
      return normalizeRelPath(relPosix(resolvedTarget, realRoot))

proc folderUsesNimvcl*(rootDir: string, nimFiles: openArray[string], mainFile = ""): bool =
  ## True when a folder project shows explicit evidence of nimvcl usage:
  ## either a recognized paired `.nim`/`.nif` form or an explicit
  ## `import nimvcl` / `from nimvcl` statement in Nim source files outside
  ## comments, string literals, and unrelated example/doc/vendor directories.
  result = false
  let realRoot = canonicalPath(rootDir)
  if realRoot.len == 0 or not dirExists(realRoot): return false

  if mainFile.len > 0:
    let realMain = resolveContainedPath(realRoot, mainFile)
    if realMain.len > 0:
      if findPairedForm(realRoot, realMain).len > 0: return true
      let (ok, text) = readBoundedText(realMain)
      if ok and importsNimvcl(text): return true

  for rel in nimFiles:
    if isExampleDirPath(rel): continue
    if mainFile.len > 0 and normalizeRelPath(rel) == normalizeRelPath(mainFile): continue
    let realFile = resolveContainedPath(realRoot, rel)
    if realFile.len == 0: continue
    if findPairedForm(realRoot, realFile).len > 0: return true
    let (ok, text) = readBoundedText(realFile)
    if ok and importsNimvcl(text): return true
