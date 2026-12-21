## Test discovery: which files of a project are tests, and which suites and
## tests a file declares. Pure Nim, no UI, no results (see `testmodel`).
##
## Test files are the `.nim` files below the project's `tests` or `test`
## folder named `t*.nim`, `test*.nim` or `*_test.nim`. A file is read (at most
## `MaxScanSize` bytes) for `suite "name":` and `test "name":` lines with a
## literal name; the line of each is kept. Names made at run time (loops,
## templates) are not found here, they appear once the file has run. A file
## that does not import `unittest` has no tests of its own: it counts as one
## test that passes when it exits with 0.
##
## The walk is bounded (`MaxFiles`, `MaxDepth`) and skips hidden folders,
## compiler caches and links to folders.

import std/[os, strutils, algorithm, atomics]
import ./fileio
when defined(posix): import std/posix

const
  TestFolders* = ["tests", "test"]
  MaxScanSize* = 1_000_000     ## a bigger file is listed but not read
  MaxScanTotal* = 32_000_000   ## bytes read by one discovery; later files are listed but not read
  MaxFiles* = 2000
  MaxDepth* = 4
  SkippedFolders = ["nimcache", "node_modules", "build", "htmldocs"]

type
  DeclaredSuite* = object
    name*: string
    line*: int                 ## 1-based

  DeclaredTest* = object
    suite*: string             ## "" outside a suite
    name*: string
    line*: int                 ## 1-based

  TestFile* = object
    path*: string              ## absolute
    rel*: string               ## relative to the project folder, with `/`
    usesUnittest*: bool
    usesUnittest2*: bool       ## imports `unittest2`, which prints the time of a test after its name
    scanned*: bool             ## false when the file was too big to read
    suites*: seq[DeclaredSuite]
    tests*: seq[DeclaredTest]

  Discovery* = object
    files*: seq[TestFile]
    truncated*: bool           ## the file limit was reached
    skipped*: int              ## unreadable files and folders

func isTestFileName*(name: string): bool =
  ## `t*.nim`, `test*.nim` or `*_test.nim` (any case of the first letter).
  let (_, stem, ext) = splitFile(name)
  if ext != ".nim" or stem.len == 0: return false
  let low = stem.toLowerAscii
  low.startsWith("t") or low.endsWith("_test")

# ------------------------------------------------------------------ the source

proc literalAt(s: string, i: int, value: var string, endPos: var int): bool =
  ## A plain `"..."` string literal starting at `s[i]`. Escapes other than
  ## `\"`, `\\`, `\t` and `\'` make it unusable (the name could not be matched
  ## against the output); triple-quoted and raw strings are not names.
  if i >= s.len or s[i] != '"': return false
  if s.continuesWith("\"\"\"", i): return false
  value = ""
  var k = i + 1
  while k < s.len:
    let c = s[k]
    if c == '"':
      endPos = k + 1
      return true
    if c == '\\':
      if k + 1 >= s.len: return false
      case s[k + 1]
      of '"': value.add '"'
      of '\\': value.add '\\'
      of '\'': value.add '\''
      of 't': value.add '\t'
      else: return false
      k += 2
      continue
    value.add c
    inc k
  false

proc declarationOf(trimmed, keyword: string, name: var string): bool =
  ## `keyword "name":` or `keyword("name"):` at the start of `trimmed`.
  if not trimmed.startsWith(keyword): return false
  var i = keyword.len
  if i >= trimmed.len: return false
  if trimmed[i] == '(':
    inc i
    while i < trimmed.len and trimmed[i] == ' ': inc i
  elif trimmed[i] == ' ':
    while i < trimmed.len and trimmed[i] == ' ': inc i
  else:
    return false
  var e = 0
  if not literalAt(trimmed, i, name, e): return false
  # what follows the literal must open the body: `:`, `)` or `, ...`
  var rest = trimmed[e .. ^1].strip
  if rest.startsWith(")"): rest = rest[1 .. ^1].strip
  rest.len > 0 and rest[0] == ':'

func withoutComment(line: string): string =
  ## `line` up to a `#` that is not inside a string literal.
  var inStr = false
  for i, c in line:
    if c == '"': inStr = not inStr
    elif c == '#' and not inStr: return line[0 ..< i]
  line

func mentionsUnittest(line: string): bool =
  var i = 0
  while true:
    i = line.find("unittest", i)
    if i < 0: return false
    let before = if i == 0: ' ' else: line[i - 1]
    var after = i + len("unittest")
    # `unittest2` is the same interface
    if after < line.len and line[after] == '2': inc after
    let c = if after >= line.len: ' ' else: line[after]
    if before notin IdentChars and c notin IdentChars: return true
    i += 1

func mentionsUnittest2(line: string): bool =
  var i = 0
  while true:
    i = line.find("unittest2", i)
    if i < 0: return false
    let before = if i == 0: ' ' else: line[i - 1]
    let after = i + len("unittest2")
    let c = if after >= line.len: ' ' else: line[after]
    if before notin IdentChars and c notin IdentChars: return true
    i += 1

proc scanSource*(src: string): TestFile =
  ## The suites and tests `src` declares (`path` and `rel` are left empty).
  result.scanned = true
  var suiteName = ""
  var suiteIndent = -1
  var importing = false
  var inTriple = false        # inside a triple-quoted string: nothing there is code
  var ln = 0
  for raw in src.split('\n'):
    inc ln
    let line = raw.strip(chars = {'\r'}, leading = false)
    let triples = line.count("\"\"\"")
    if inTriple:
      if triples mod 2 == 1: inTriple = false
      continue
    if triples mod 2 == 1: inTriple = true
    let trimmed = line.strip(trailing = false)
    if trimmed.len == 0 or trimmed[0] == '#': continue
    let code = withoutComment(trimmed).strip(leading = false)
    let indent = line.len - trimmed.len
    if importing:
      if mentionsUnittest(code):
        result.usesUnittest = true
        if mentionsUnittest2(code): result.usesUnittest2 = true
      importing = code.endsWith(",") or code.endsWith("[")
      continue
    if indent <= suiteIndent:
      suiteName = ""
      suiteIndent = -1
    if trimmed.startsWith("import ") or trimmed.startsWith("from ") or
       trimmed.startsWith("include "):
      if mentionsUnittest(code):
        result.usesUnittest = true
        if mentionsUnittest2(code): result.usesUnittest2 = true
      importing = code.endsWith(",") or code.endsWith("[")
      continue
    var name: string
    if declarationOf(trimmed, "suite", name):
      suiteName = name
      suiteIndent = indent
      result.suites.add DeclaredSuite(name: name, line: ln)
    elif declarationOf(trimmed, "test", name):
      result.tests.add DeclaredTest(suite: if indent > suiteIndent and suiteIndent >= 0: suiteName else: "",
                                    name: name, line: ln)

proc isRegularFile*(path: string): bool =
  ## Whether `path` (a link is followed) is an ordinary file: not a named pipe,
  ## socket or device, which a read could wait on forever. Never opens it.
  when defined(posix):
    var st: Stat
    stat(path.cstring, st) == 0 and S_ISREG(st.st_mode)
  else:
    try: getFileInfo(path).kind in {pcFile, pcLinkToFile}
    except OSError: false

proc readRegularBounded*(path: string, maxBytes: int, content: var string): bool =
  ## Reads a regular file of at most `maxBytes` bytes into `content`. False for
  ## anything else, a file that grew past the limit while being read included.
  ## It is opened without waiting and checked after opening (not before), so a
  ## file swapped for a pipe in between is not read either.
  var f: File
  when defined(posix):
    let fd = posix.open(path.cstring, O_RDONLY or O_NONBLOCK)
    if fd < 0: return false
    var st: Stat
    if fstat(fd, st) != 0 or not S_ISREG(st.st_mode) or st.st_size.int64 > maxBytes.int64:
      discard posix.close(fd)
      return false
    if not open(f, FileHandle(fd), fmRead):
      discard posix.close(fd)
      return false
  else:
    if not isRegularFile(path) or not open(f, path, fmRead): return false
  defer: close(f)
  try:
    content = newString(maxBytes + 1)
    let n = f.readBuffer(addr content[0], maxBytes + 1)
    if n > maxBytes: return false
    content.setLen n
    true
  except CatchableError:
    false

proc scanTestFile*(path, projectDir: string): TestFile =
  ## Reads and scans one file; a file that cannot be read, is not an ordinary
  ## file or is too big is returned with `scanned = false`.
  var res = TestFile(scanned: false)
  var text: string
  if readRegularBounded(path, MaxScanSize, text): res = scanSource(text)
  res.path = path
  res.rel = relPosix(path, projectDir)
  res

# --------------------------------------------------------------------- the walk

proc collect(dir: string, depth: int, projectDir: string, found: var seq[string], d: var Discovery, stop: ptr Atomic[bool]) =
  var entries: seq[tuple[kind: PathComponent, path: string]]
  try:
    for e in walkDir(dir):
      if stop != nil and stop[].load(): return
      entries.add (e.kind, e.path)
  except OSError:
    inc d.skipped
    return
  entries.sort(proc(a, b: tuple[kind: PathComponent, path: string]): int = cmp(a.path, b.path))
  for e in entries:
    if stop != nil and stop[].load(): return
    let name = e.path.extractFilename
    case e.kind
    of pcFile, pcLinkToFile:
      if isTestFileName(name):
        # a link to a file outside the project is not the project's test: the
        # run would compile and execute someone else's code
        if e.kind == pcLinkToFile and not isInside(e.path, projectDir):
          inc d.skipped
          continue
        # a pipe, socket or device named like a test is no test, and a read of
        # it could wait forever
        if not isRegularFile(e.path):
          inc d.skipped
          continue
        if found.len >= MaxFiles:
          d.truncated = true
          return
        found.add e.path
    of pcDir:
      if depth < MaxDepth and not name.startsWith(".") and name.toLowerAscii notin SkippedFolders:
        collect(e.path, depth + 1, projectDir, found, d, stop)
        if d.truncated: return
    of pcLinkToDir: discard

proc discoverTests*(projectDir: string, stop: ptr Atomic[bool] = nil): Discovery =
  ## The test files below `projectDir/tests` and `projectDir/test`, sorted by
  ## path, each scanned. `projectDir` should be canonical (`fileio.canonicalPath`).
  if projectDir.len == 0 or not dirExists(projectDir): return
  var paths: seq[string]
  for f in TestFolders:
    let dir = projectDir / f
    if dirExists(dir) and (not symlinkExists(dir) or isInside(dir, projectDir)):
      collect(dir, 1, projectDir, paths, result, stop)
  paths.sort(proc(a, b: string): int = cmp(a, b))
  var budget = MaxScanTotal
  for p in paths:
    if stop != nil and stop[].load(): return
    if budget <= 0:
      # enough has been read: the rest is listed as a file that was not read
      result.files.add TestFile(path: p, rel: relPosix(p, projectDir))
      continue
    let f = scanTestFile(p, projectDir)
    result.files.add f
    if f.scanned:
      try: budget -= int(getFileSize(p))
      except OSError: discard
