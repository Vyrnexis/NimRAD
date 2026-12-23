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

  MainFileSource* = enum
    msNone, msUser, msNimble, msConvention, msActiveEditor

  MainFileResolution* = object
    relativePath*: string
    source*: MainFileSource
    warning*: string
    staleOverride*: bool

  NimbleMeta* = object
    packageName*: string
    srcDir*: string
    bin*: seq[string]
    binDir*: string

proc normalizeRelPath*(path: string): string =
  ## Normalizes a workspace-relative path to POSIX `/` separators with no leading `./`.
  result = toPosixPath(path)
  while result.startsWith("./"):
    result = result[2 .. ^1]
  result = result.strip(chars = {'/'}, leading = false)

proc isNimFilePath*(path: string): bool =
  ## True when `path` has a `.nim` extension (case-insensitive).
  path.splitFile.ext.toLowerAscii == ".nim"

proc isNimSourcePath*(path: string): bool =
  ## A file **File > Open...** and the command line take besides a `.nimproj`.
  path.splitFile.ext.toLowerAscii in [".nim", ".nims", ".nimble"]

proc isIgnoredDirName*(name: string): bool =
  ## True when a directory basename is always skipped during folder discovery.
  result = false
  for ign in DefaultIgnoredDirs:
    when FileSystemCaseSensitive:
      if name == ign: return true
    else:
      if cmpIgnoreCase(name, ign) == 0: return true

proc isBelowIgnoredDir*(relPath: string): bool =
  ## True when folder discovery never gets to `relPath`: a folder it skips by
  ## name is on the way. The last name may be a file's, so it does not count.
  result = false
  let parts = relPath.split('/')
  for i in 0 ..< parts.high:
    if isIgnoredDirName(parts[i]): return true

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

    var afterDot = false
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
      elif t.kind == tkIdent and text == "loadForm" and not afterDot:
        awaitingTarget = true
        depth = 0

      afterDot = t.kind == tkPunct and text == "."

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

  proc showsUse(rel: string): bool =
    let file = resolveContainedPath(realRoot, rel)
    if file.len == 0: return false
    let (ok, text) = readBoundedText(file)
    if not ok: return false
    # Every file of the folder comes by here for each build: only the few that
    # have the words at all are worth the lexer.
    ("nimvcl" in text.toLowerAscii and importsNimvcl(text)) or
      ("loadForm" in text and findPairedForm(realRoot, file).len > 0)

  if mainFile.len > 0 and showsUse(mainFile): return true
  let main = normalizeRelPath(mainFile)
  for rel in nimFiles:
    if not isExampleDirPath(rel) and rel != main and showsUse(rel): return true

# ------------------------------------------------------- static .nimble / main

proc skipBlockComment(src: string, i: var int) =
  ## Assumes `src[i]` starts `#[`. Advances past the matching `]#` (nested).
  var depth = 1
  i += 2
  while i < src.len and depth > 0:
    if src[i] == '#' and i + 1 < src.len and src[i + 1] == '[':
      inc depth
      i += 2
    elif src[i] == ']' and i + 1 < src.len and src[i + 1] == '#':
      dec depth
      i += 2
    else:
      inc i

proc skipNimbleWsAndComments(src: string, i: var int) =
  while i < src.len:
    let c = src[i]
    if c in {' ', '\t', '\r', '\n'}:
      inc i
    elif c == '#':
      if i + 1 < src.len and src[i + 1] == '[':
        skipBlockComment(src, i)
      else:
        while i < src.len and src[i] != '\n':
          inc i
    else:
      break

proc skipHorizWsAndComments(src: string, i: var int) =
  while i < src.len:
    let c = src[i]
    if c in {' ', '\t'}:
      inc i
    elif c == '#':
      if i + 1 < src.len and src[i + 1] == '[':
        skipBlockComment(src, i)
      else:
        while i < src.len and src[i] != '\n':
          inc i
    else:
      break

proc readLineRemainderEmpty(src: string, i: var int): bool =
  ## Skips trailing horizontal whitespace and comments on the current line.
  ## Returns true when nothing else remains before `\r`, `\n`, or EOF.
  skipHorizWsAndComments(src, i)
  result = i >= src.len or src[i] in {'\r', '\n'}

proc readNimbleString(src: string, i: var int): tuple[ok: bool, val: string] =
  ## Parses a Nim string literal (`"..."`, `r"..."`, `R"..."`, `"""..."""`)
  ## starting at `src[i]`. Returns `(false, "")` on unsupported or unclosed input.
  result = (false, "")
  if i >= src.len: return
  let start = i

  # Triple-quoted string literal.
  if src.continuesWith("\"\"\"", i):
    i += 3
    let bodyStart = i
    while i < src.len:
      if src.continuesWith("\"\"\"", i):
        # In Nim, consecutive quotes keep the extra quotes inside the string.
        var closeEnd = i + 3
        while closeEnd < src.len and src[closeEnd] == '"':
          inc closeEnd
        let bodyEnd = closeEnd - 3
        i = closeEnd
        return (true, src[bodyStart ..< bodyEnd])
      inc i
    return (false, "")

  # Raw string literal: r"..." / R"...".
  if src[i] in {'r', 'R'} and i + 1 < src.len and src[i + 1] == '"':
    i += 2
    var buf = ""
    while i < src.len:
      if src[i] == '\n':
        return (false, "")
      if src[i] == '"':
        if i + 1 < src.len and src[i + 1] == '"':
          buf.add '"'
          i += 2
        else:
          inc i
          return (true, buf)
      else:
        buf.add src[i]
        inc i
    return (false, "")

  # Regular string literal: "...".
  if src[i] == '"':
    inc i
    var buf = ""
    while i < src.len:
      let c = src[i]
      if c == '\n':
        return (false, "")
      if c == '\\' and i + 1 < src.len:
        let next = src[i + 1]
        case next
        of '\\': buf.add '\\'
        of '"': buf.add '"'
        of '/': buf.add '/'
        of 'n': buf.add '\n'
        of 'r': buf.add '\r'
        of 't': buf.add '\t'
        else: buf.add next
        i += 2
      elif c == '"':
        inc i
        return (true, buf)
      else:
        buf.add c
        inc i
    return (false, "")

  i = start

proc readNimbleIdent(src: string, i: var int): string =
  result = ""
  if i >= src.len or src[i] notin {'A' .. 'Z', 'a' .. 'z', '_'}:
    return
  let start = i
  while i < src.len and src[i] in {'A' .. 'Z', 'a' .. 'z', '0' .. '9', '_'}:
    inc i
  result = src[start ..< i]

proc skipStatement(src: string, i: var int) =
  ## Advances past the current statement (and any multiline string literal,
  ## block comment, or balanced bracket group opened on it) up to the next line.
  var depth = 0
  while i < src.len:
    let c = src[i]
    if c == '#':
      if i + 1 < src.len and src[i + 1] == '[':
        skipBlockComment(src, i)
      else:
        while i < src.len and src[i] != '\n':
          inc i
    elif c == '"' or (c in {'r', 'R'} and i + 1 < src.len and src[i + 1] == '"'):
      let saved = i
      let strRes = readNimbleString(src, i)
      if not strRes.ok and i == saved:
        inc i
    elif c in {'[', '(', '{'}:
      inc depth
      inc i
    elif c in {']', ')', '}'}:
      if depth > 0: dec depth
      inc i
    elif c == '\n':
      inc i
      if depth == 0:
        break
    else:
      inc i

proc skipToClosingBracket(src: string, i: var int) =
  ## Advances past the matching `]` (assuming we are currently inside `[...]`
  ## with depth 1), respecting strings, comments, and nested brackets.
  var depth = 1
  while i < src.len and depth > 0:
    let c = src[i]
    if c == '#':
      if i + 1 < src.len and src[i + 1] == '[':
        skipBlockComment(src, i)
      else:
        while i < src.len and src[i] != '\n':
          inc i
    elif c == '"' or (c in {'r', 'R'} and i + 1 < src.len and src[i + 1] == '"'):
      let saved = i
      let strRes = readNimbleString(src, i)
      if not strRes.ok and i == saved:
        inc i
    elif c == '[':
      inc depth
      inc i
    elif c == ']':
      dec depth
      inc i
    else:
      inc i

proc readBinArray(src: string, i: var int): tuple[ok: bool, items: seq[string]] =
  ## Parses a static `@["...", ...]` sequence literal (supporting multiline
  ## entries, trailing commas, and comments). Rejects dynamic/non-literal
  ## elements or trailing expressions without raising.
  result = (false, @[])
  if i >= src.len or src[i] != '@':
    return
  inc i
  while i < src.len and src[i] in {' ', '\t'}:
    inc i
  if i >= src.len or src[i] != '[':
    return
  inc i

  var items: seq[string] = @[]
  while i < src.len:
    skipNimbleWsAndComments(src, i)
    if i >= src.len:
      return (false, @[])
    if src[i] == ']':
      inc i
      if not readLineRemainderEmpty(src, i):
        return (false, @[])
      return (true, items)
    let strRes = readNimbleString(src, i)
    if not strRes.ok:
      skipToClosingBracket(src, i)
      return (false, @[])
    items.add strRes.val
    skipNimbleWsAndComments(src, i)
    if i >= src.len:
      return (false, @[])
    if src[i] == ',':
      inc i
    elif src[i] == ']':
      inc i
      if not readLineRemainderEmpty(src, i):
        return (false, @[])
      return (true, items)
    else:
      skipToClosingBracket(src, i)
      return (false, @[])

proc parseNimbleStatic*(src: string, defaultPackage = ""): NimbleMeta =
  ## Statically extracts literal `srcDir`, `bin`, `binDir`, and `packageName`
  ## declarations from a `.nimble` manifest without executing NimScript or
  ## spawning `nimble`. Indented (conditional/block) statements and dynamic
  ## expressions are safely ignored.
  result = NimbleMeta(
    packageName: defaultPackage,
    srcDir: "",
    bin: @[],
    binDir: ""
  )
  var i = 0
  while i < src.len:
    # Skip blank lines and comments while tracking whether we start at column 0.
    var col = 0
    while i < src.len:
      let c = src[i]
      if c in {' ', '\t'}:
        inc col
        inc i
      elif c == '\r':
        inc i
      elif c == '\n':
        col = 0
        inc i
      elif c == '#':
        if i + 1 < src.len and src[i + 1] == '[':
          skipBlockComment(src, i)
          # If anything remains on the line after `]#`, mark as non-column-0.
          if i > 0 and src[i - 1] != '\n':
            col = 1
        else:
          while i < src.len and src[i] != '\n':
            inc i
      else:
        break
    if i >= src.len:
      break

    # Skip indented statements (e.g., bodies of `when`, `if`, `task`, `proc`).
    if col > 0:
      skipStatement(src, i)
      continue

    let ident = readNimbleIdent(src, i)
    if ident notin ["srcDir", "bin", "binDir", "packageName"]:
      skipStatement(src, i)
      continue

    skipHorizWsAndComments(src, i)
    if i >= src.len or src[i] != '=':
      skipStatement(src, i)
      continue
    inc i
    skipHorizWsAndComments(src, i)

    case ident
    of "bin":
      let parsed = readBinArray(src, i)
      if parsed.ok:
        result.bin = parsed.items
      else:
        skipStatement(src, i)
    of "srcDir", "binDir", "packageName":
      let parsed = readNimbleString(src, i)
      if parsed.ok and readLineRemainderEmpty(src, i):
        case ident
        of "srcDir": result.srcDir = parsed.val
        of "binDir": result.binDir = parsed.val
        of "packageName": result.packageName = parsed.val
        else: discard
      else:
        skipStatement(src, i)
    else:
      skipStatement(src, i)

proc findRootNimble*(rootDir: string): string =
  ## Returns the canonical path of the root `.nimble` manifest to inspect:
  ## prefers `<foldername>.nimble`, otherwise a single root `.nimble` file.
  ## Returns "" when none exists or multiple unrelated manifests are present.
  result = ""
  let realRoot = canonicalPath(rootDir)
  if realRoot.len == 0 or not dirExists(realRoot):
    return
  let folderName = realRoot.splitPath.tail
  var manifests: seq[tuple[name: string, resolved: string]] = @[]
  try:
    for kind, name in walkDir(realRoot, relative = true, checkDir = true):
      if kind notin {pcFile, pcLinkToFile}:
        continue
      if name.splitFile.ext.toLowerAscii != ".nimble":
        continue
      let resolved = resolveContainedPath(realRoot, name)
      if resolved.len == 0 or not fileExists(resolved):
        continue
      manifests.add (name, resolved)
  except OSError:
    return
  if manifests.len == 0:
    return
  manifests.sort(proc(a, b: tuple[name: string, resolved: string]): int =
    result = cmpIgnoreCase(a.name, b.name)
    if result == 0:
      result = cmp(a.name, b.name)
  )
  let preferred = folderName & ".nimble"
  for m in manifests:
    if cmpIgnoreCase(m.name, preferred) == 0:
      return m.resolved
  if manifests.len == 1:
    return manifests[0].resolved

proc isHomeOrAbove*(dir: string): bool =
  ## True for the home folder, its parents and the filesystem root: never a
  ## project, and far too much to index because of one file in it.
  let d = canonicalPath(dir)
  d.isRootDir or insideDestination(canonicalPath(getHomeDir()), d)

proc workspaceRootOf*(file: string): string =
  ## The folder to open for a single source file: the nearest one above it with
  ## a `.nimble` file, else the nearest git checkout, else the file's own folder.
  let own = folderAbove(canonicalPath(file))
  result = own
  var gitRoot = ""
  var dir = own
  while dir.len > 0 and not isHomeOrAbove(dir):
    if findRootNimble(dir).len > 0: return dir
    if gitRoot.len == 0 and (dirExists(dir / ".git") or fileExists(dir / ".git")):
      gitRoot = dir
    dir = folderAbove(dir)
  if gitRoot.len > 0: result = gitRoot

proc validateNimCandidate(realRoot, path: string): tuple[ok: bool, rel: string] =
  ## Checks that `path` (absolute or relative to `realRoot`) refers to an
  ## existing regular `.nim` file physically contained inside `realRoot`.
  result = (false, "")
  if realRoot.len == 0:
    return
  let trimmed = path.strip()
  if trimmed.len == 0:
    return
  let candidateAbs = if trimmed.isAbsolute: trimmed else: realRoot / normalizeRelPath(trimmed)
  let resolved = resolveContainedPath(realRoot, candidateAbs)
  if resolved.len == 0 or not fileExists(resolved):
    return
  var rel = ""
  if trimmed.isAbsolute:
    let lexRel = normalizeRelPath(relPosix(normalizedPath(candidateAbs), realRoot))
    if lexRel.len > 0 and not lexRel.startsWith("..") and lexRel != ".":
      rel = lexRel
    else:
      rel = normalizeRelPath(relPosix(resolved, realRoot))
  else:
    rel = normalizeRelPath(relPosix(normalizedPath(candidateAbs), realRoot))
  if rel.len == 0 or rel == "." or rel.startsWith("..") or rel.isAbsolute:
    return
  if not isNimFilePath(rel) or not isNimFilePath(resolved):
    return
  result = (true, rel)

proc joinWarning(a, b: string): string =
  if a.len == 0: b
  elif b.len == 0: a
  else: a & " " & b

proc resolveFolderMain*(rootDir: string, overridePath = "",
                        activeFile = ""): MainFileResolution =
  ## Resolves the runnable `.nim` target for a folder-backed project.
  ## Priority:
  ## 1. Valid user-selected `overridePath`
  ## 2. Static `.nimble` `bin` entries combined with `srcDir`
  ## 3. The package's own module, `<srcDir>/<package>.nim` (a library)
  ## 4. `src/<folder>.nim`, then `<folder>.nim`
  ## 5. `src/main.nim`, then `main.nim`
  ## 6. Currently active editable in-root `.nim` file (`activeFile`)
  ## 7. `msNone`
  result = MainFileResolution(
    relativePath: "",
    source: msNone,
    warning: "",
    staleOverride: false
  )
  let realRoot = canonicalPath(rootDir)
  let hasRoot = realRoot.len > 0 and dirExists(realRoot)
  let folderName = if hasRoot: realRoot.splitPath.tail else: ""

  var staleWarning = ""
  var stale = false

  # Priority 1: explicit user override.
  if overridePath.strip().len > 0:
    if hasRoot:
      let checked = validateNimCandidate(realRoot, overridePath)
      if checked.ok:
        return MainFileResolution(
          relativePath: checked.rel,
          source: msUser,
          warning: "",
          staleOverride: false
        )
    stale = true
    staleWarning = "Saved main file '" & normalizeRelPath(overridePath.strip()) &
                   "' is missing, invalid, or outside the workspace; using automatic detection."

  if not hasRoot:
    result.warning = staleWarning
    result.staleOverride = stale
    return

  # Priority 2: static .nimble manifest bin entries combined with srcDir.
  var conventions: seq[string] = @[]
  let nimblePath = findRootNimble(realRoot)
  if nimblePath.len > 0:
    let (ok, text) = readBoundedText(nimblePath)
    if ok:
      let manifestPkg = nimblePath.splitFile.name
      let meta = parseNimbleStatic(text, manifestPkg)
      let srcPrefix = normalizeRelPath(meta.srcDir.strip())
      let package = if meta.packageName.len > 0: meta.packageName else: manifestPkg
      conventions.add (if srcPrefix.len == 0: "" else: srcPrefix & "/") & package & ".nim"
      var validBins: seq[string] = @[]
      for rawEntry in meta.bin:
        let entry = normalizeRelPath(rawEntry.strip())
        if entry.len == 0 or entry.isAbsolute or rawEntry.strip().isAbsolute:
          continue
        let withExt = if isNimFilePath(entry): entry else: entry & ".nim"
        let combined = if srcPrefix.len == 0 or srcPrefix == ".": withExt
                       else: srcPrefix & "/" & withExt
        let checked = validateNimCandidate(realRoot, combined)
        if checked.ok and checked.rel notin validBins:
          validBins.add checked.rel
      if validBins.len > 0:
        var chosen = validBins[0]
        var matched = false
        if meta.packageName.len > 0:
          for cand in validBins:
            if cmpIgnoreCase(cand.splitFile.name, meta.packageName) == 0:
              chosen = cand
              matched = true
              break
        if not matched and folderName.len > 0:
          for cand in validBins:
            if cmpIgnoreCase(cand.splitFile.name, folderName) == 0:
              chosen = cand
              break
        var nimbleWarning = ""
        if validBins.len > 1:
          nimbleWarning = "Multiple Nimble binaries found (" & validBins.join(", ") &
                          "); selected '" & chosen & "'."
        return MainFileResolution(
          relativePath: chosen,
          source: msNimble,
          warning: joinWarning(staleWarning, nimbleWarning),
          staleOverride: stale
        )

  # Priorities 3-5: conventional entry points.
  if folderName.len > 0:
    conventions.add "src/" & folderName & ".nim"
    conventions.add folderName & ".nim"
  conventions.add "src/main.nim"
  conventions.add "main.nim"
  for cand in conventions:
    let checked = validateNimCandidate(realRoot, cand)
    if checked.ok:
      return MainFileResolution(
        relativePath: checked.rel,
        source: msConvention,
        warning: staleWarning,
        staleOverride: stale
      )

  # Priority 6: active editable in-root .nim file.
  if activeFile.strip().len > 0:
    let checked = validateNimCandidate(realRoot, activeFile)
    if checked.ok:
      return MainFileResolution(
        relativePath: checked.rel,
        source: msActiveEditor,
        warning: staleWarning,
        staleOverride: stale
      )

  # Priority 7: unresolved.
  result.warning = staleWarning
  result.staleOverride = stale
