## High-level, editor-agnostic API for `nimnav` — a zero-dependency Nim & Nimony
## IDE navigation engine extracted from `foxoman/ned`.
##
## Editors can either use the clean types and query procs in this module
## (`setBufferHooks`, `configureForProject`, `gotoDefinition`, `findReferences`,
## `hoverInfo`, `completeAt`, `signatureHelpAt`, `documentSymbols`) or access
## the lower-level `nimnav/index` and `nimnav/nimony` modules directly.

import std/[strutils, sets, monotimes, times]
when defined(windows): import ./nimnav/winos as os
else: import std/os
import ./nimnav/[index, nimony]

export index, nimony

func navPath(p: string): string {.inline.} =
  when defined(windows):
    result = p.replace('\\', '/')
  else:
    result = p

func navPathKey(p: string): string {.inline.} =
  when defined(windows):
    result = navPath(p).toLowerAscii
  else:
    result = p

func sameNavPath(a, b: string): bool {.inline.} =
  result = navPathKey(a) == navPathKey(b)

func lineContainsNormalized(ln, nw: string): bool =
  ## Fast zero-alloc prefilter matching Nim 2's style-insensitive rule (`nxNorm2`):
  ## first char exact, remaining chars ASCII case-insensitive ignoring `_`.
  if nw.len == 0:
    return true
  let first = nw[0]
  for i in 0 .. ln.high:
    if ln[i] != first:
      continue
    var j = i + 1
    var k = 1
    while k < nw.len and j < ln.len:
      let ch = ln[j]
      if ch == '_':
        inc j
        continue
      if toLowerAscii(ch) != nw[k]:
        break
      inc j
      inc k
    if k == nw.len:
      return true
  result = false

type
  NavLocation* = object
    path*: string
    line*: int        ## 0-based line
    col*: int         ## 0-based byte column
    detail*: string   ## optional summary (e.g. symbol kind/signature)

  NavCompletionItem* = object
    label*: string
    detail*: string
    insertText*: string
    kind*: NxKind
    rank*: int
    ufcs*: bool

  NavCompletionResult* = object
    member*: bool
    known*: bool
    receiverType*: string
    items*: seq[NavCompletionItem]

  NavSigInfo* = object
    signature*: string
    params*: seq[string]
    doc*: string

  NavSignatureHelp* = object
    activeParam*: int
    ufcs*: bool
    receiverType*: string
    overloads*: seq[NavSigInfo]

  NavRefsResult* = object
    locations*: seq[NavLocation]
    truncated*: bool

const
  DefaultRefsBudgetMs* = 4000
  DefaultRefsHardLimitMs* = 10000

var
  gNimonyMode = false
  gProjectRoot = ""

proc isNimonyMode*(): bool =
  ## True when the engine is currently configured for Nimony (Nim 3).
  result = gNimonyMode

proc setBufferHooks*(
    stamp: proc(path: string): string,
    lines: proc(path: string): seq[string]
) =
  ## Connect your editor's open buffers so unsaved edits win over files on disk.
  ## `stamp(path)` must return `""` when `path` is not open, or a changing token
  ## (such as a buffer revision counter) when open.
  nxBufferStamp = stamp
  nxBufferLines = lines

proc guessNimLibDir*(): string =
  ## Best-effort discovery of the Nim 2 standard library directory without running `nim dump`.
  var cands: seq[string] = @[]
  let exe = findExe("nim")
  if exe.len > 0:
    var real = exe
    for _ in 0 .. 5:
      try:
        let t = expandSymlink(real)
        real = if t.isAbsolute: t else: parentDir(real) / t
      except OSError:
        break
    let top = parentDir(parentDir(real))
    cands.add [top / "lib", top / "lib" / "nim", top / "lib" / "nim" / "lib"]
  let prefix = getEnv("PREFIX")
  if prefix.len > 0:
    cands.add [prefix / "lib" / "nim", prefix / "lib" / "nim" / "lib"]
  cands.add [
    "/usr/lib/nim", "/usr/lib/nim/lib",
    "/usr/local/lib/nim", "/usr/local/lib/nim/lib",
    "/opt/nim/lib"
  ]
  for c in cands:
    if fileExists(c / "system.nim"):
      return normalizedPath(c)
  result = ""

proc configureToolchain*(
    libDir: string,
    searchPaths: seq[string] = @[],
    lazyPaths: seq[string] = @[],
    defines: seq[string] = @[],
    nimonyMode = false,
    projectRoot = ""
) =
  ## Explicitly configure the Nim or Nimony toolchain for `nimnav`.
  let prevExact = nxExact
  let prevDefines = nxDefines
  gNimonyMode = nimonyMode
  gProjectRoot = if projectRoot.len > 0: normalizedPath(projectRoot) else: ""
  nxExact = nimonyMode
  nxDefines.clear()
  nxInitDefines()
  if nimonyMode:
    for d in nimonyDefaultDefines():
      nxDefines.incl d
  for d in defines:
    let trimmed = d.strip()
    if trimmed.len > 0:
      var name = trimmed
      for sep in ['=', ':']:
        let idx = name.find(sep)
        if idx >= 0:
          name = name[0 ..< idx].strip()
      if name.len > 0:
        nxDefines.incl name
  nxSetToolchain(libDir, searchPaths, lazyPaths)
  if nxExact != prevExact or nxDefines != prevDefines:
    nxForgetFiles()

proc configureForProject*(
    projectDir: string,
    nim2LibDir = "",
    extraSearchPaths: seq[string] = @[],
    defines: seq[string] = @[],
    forceNimony = false
): bool =
  ## Auto-configure `nimnav` for `projectDir`. Detects Nimony projects via
  ## `nimony.args` / `nimony.paths` / `pnak.nif` (or when `forceNimony` is true).
  ## Returns `true` when Nimony mode is active.
  let root = if projectDir.len > 0: normalizedPath(projectDir) else: ""
  let useNimony = forceNimony or (root.len > 0 and isNimonyProject(root))
  var sp: seq[string] = @[]
  if useNimony:
    let nRoot = nimonyRoot()
    let lib = if nRoot.len > 0: nRoot / "lib" else: ""
    if lib.len > 0:
      sp.add lib
      sp.add lib / "std"
    if root.len > 0:
      sp.add root
      if dirExists(root / "src"):
        sp.add root / "src"
    for p in extraSearchPaths:
      if p.len > 0 and p notin sp:
        sp.add p
    configureToolchain(lib, sp, @[], defines, nimonyMode = true, projectRoot = root)
    return true

  let lib = if nim2LibDir.len > 0: normalizedPath(nim2LibDir) else: guessNimLibDir()
  if root.len > 0:
    sp.add root
    if dirExists(root / "src"):
      sp.add root / "src"
  for p in extraSearchPaths:
    if p.len > 0 and p notin sp:
      sp.add p
  var lazy: seq[string] = @[]
  let nimbleDir = getEnv("NIMBLE_DIR", getHomeDir() / ".nimble")
  for sub in ["pkgs2", "pkgs"]:
    let d = nimbleDir / sub
    if dirExists(d):
      lazy.add d
  if root.len > 0:
    for dep in ["nimbledeps/pkgs2", "nimbledeps/pkgs", "deps", "vendor"]:
      let d = root / dep
      if dirExists(d):
        lazy.add d
  configureToolchain(lib, sp, lazy, defines, nimonyMode = false, projectRoot = root)
  result = false

proc loadFile*(path: string, lines: seq[string]): NxFile =
  ## Load or parse `path` using the given `lines` when `nxBufferStamp` does not
  ## already supply it.
  let np = navPath(path)
  if np.len > 0 and nxBufferStamp != nil and nxBufferStamp(np).len > 0:
    result = nxLoad(np)
  else:
    result = nxParse(lines, np)

proc wordRangeAt(lineText: string, col: int): tuple[a, b: int] =
  if lineText.len == 0:
    return (0, 0)
  let c = clamp(col, 0, lineText.len)
  var a = c
  if a == lineText.len and a > 0 and nxIsIdent(lineText[a - 1]):
    dec a
  elif a < lineText.len and not nxIsIdent(lineText[a]) and a > 0 and nxIsIdent(lineText[a - 1]):
    dec a
  if a >= lineText.len or not nxIsIdent(lineText[a]):
    return (c, c)
  var b = a + 1
  while a > 0 and nxIsIdent(lineText[a - 1]):
    dec a
  while b < lineText.len and nxIsIdent(lineText[b]):
    inc b
  result = (a, b)

proc gotoDefinition*(
    path: string,
    lines: seq[string],
    line, col: int,
    allowNimonyCli = false
): seq[NavLocation] =
  ## Resolve go-to-definition at 0-based `(line, col)` in `path`.
  result = @[]
  if line < 0 or line >= lines.len:
    return
  let f = loadFile(path, lines)
  if f == nil:
    return
  for (p, l, c, info) in nxDefinition(f, lines, line, col):
    let targetPath = if sameNavPath(p, f.path): path else: p
    if targetPath.len > 0:
      result.add NavLocation(path: targetPath, line: l, col: c, detail: info)
  if result.len == 0 and allowNimonyCli and gNimonyMode:
    for loc in queryNimonyCli("def", path, gProjectRoot, line, col):
      result.add NavLocation(path: loc.path, line: loc.line, col: loc.col)

proc hoverInfo*(path: string, lines: seq[string], line, col: int): string =
  ## Return Markdown hover documentation/type info at 0-based `(line, col)`, or `""`.
  result = ""
  if line < 0 or line >= lines.len:
    return
  let f = loadFile(path, lines)
  if f == nil:
    return
  result = nxHover(f, lines, line, col)

proc completeAt*(
    path: string,
    lines: seq[string],
    line, col: int,
    maxItems = 400
): NavCompletionResult =
  ## Compute completions at 0-based `(line, col)` in `path`.
  result = NavCompletionResult()
  if line < 0 or line >= lines.len:
    return
  let f = loadFile(path, lines)
  if f == nil:
    return
  let comp = nxComplete(f, lines, line, col)
  result.member = comp.member
  result.known = comp.known
  result.receiverType = comp.receiverType
  let limit = if maxItems > 0: min(comp.items.len, maxItems) else: comp.items.len
  result.items = newSeqOfCap[NavCompletionItem](limit)
  for i in 0 ..< limit:
    var it = comp.items[i]
    let det = if it.lazy: nxItemDetail(it) else: it.detail
    result.items.add NavCompletionItem(
      label: it.label,
      detail: det,
      insertText: if it.insert.len > 0: it.insert else: it.label,
      kind: it.kind,
      rank: it.rank,
      ufcs: it.ufcs
    )

proc formatSymSignature(s: NxSym): tuple[sig: string, params: seq[string]] =
  var parts: seq[string] = @[]
  for p in s.params:
    var item = p.name
    if p.typ.len > 0:
      item.add ": "
      item.add p.typ
    if p.default.len > 0:
      item.add " = "
      item.add p.default
    parts.add item
  var sig = nxKindWord(s.kind) & " " & s.name & s.generics & "(" & parts.join(", ") & ")"
  if s.ret.len > 0:
    sig.add ": "
    sig.add s.ret
  result = (sig, parts)

proc signatureHelpAt*(path: string, lines: seq[string], line, col: int): NavSignatureHelp =
  ## Compute call signature help at 0-based `(line, col)` in `path`.
  result = NavSignatureHelp(activeParam: -1)
  if line < 0 or line >= lines.len:
    return
  let f = loadFile(path, lines)
  if f == nil:
    return
  let h = nxSignatureHelp(f, lines, line, col)
  result.activeParam = h.active
  result.ufcs = h.ufcs
  result.receiverType = h.recv
  for r in h.overloads:
    let s = r.sym
    let (sig, params) = formatSymSignature(s)
    result.overloads.add NavSigInfo(signature: sig, params: params, doc: s.doc)

proc documentSymbols*(path: string, lines: seq[string]): seq[NxSym] =
  ## Return the parsed declarations of `path`.
  result = @[]
  let f = loadFile(path, lines)
  if f == nil:
    return
  result = f.syms

func nxSameDecl*(a, b: NxRef): bool =
  ## True when two symbol references point to the same declaration.
  sameNavPath(a.file.path, b.file.path) and a.sym.line == b.sym.line and a.sym.name == b.sym.name

proc findReferences*(
    path: string,
    lines: seq[string],
    line, col: int,
    projectFiles: seq[string],
    includeDeclaration = true,
    budgetMs = DefaultRefsBudgetMs,
    hardLimitMs = DefaultRefsHardLimitMs,
    allowNimonyCli = false
): NavRefsResult =
  ## Find semantic references to the symbol at 0-based `(line, col)` across
  ## `projectFiles` (or within the enclosing routine for locals).
  result = NavRefsResult()
  if line < 0 or line >= lines.len:
    return
  let f = loadFile(path, lines)
  if f == nil:
    return
  let (a0, e0) = wordRangeAt(lines[line], col)
  if a0 >= e0:
    return
  let w = lines[line][a0 ..< e0]
  if w.len == 0 or w[0].isDigit or w in NxKeywords:
    return
  let nw = nxNorm(w)

  var targets: seq[NxRef] = @[]
  var locals: seq[NxSym] = @[]
  var modPath = ""
  let at = nxSymAt(f, line, a0)
  if at >= 0:
    targets = @[NxRef(file: f, idx: int32(at))]
    if f.syms[at].kind in NxRoutineKinds and nxIsForward(lines, f.syms[at]):
      let bi = nxBodyOf(f, lines, f.syms[at])
      if bi >= 0:
        targets.add NxRef(file: f, idx: int32(bi))
  else:
    (targets, locals, modPath) = nxTargets(f, lines, line, a0)

  if modPath.len > 0 or (targets.len == 0 and locals.len == 0):
    if allowNimonyCli and gNimonyMode:
      for loc in queryNimonyCli("usages", path, gProjectRoot, line, col):
        result.locations.add NavLocation(path: loc.path, line: loc.line, col: loc.col)
    return

  var declSet = initHashSet[(string, int, int)]()
  if not includeDeclaration:
    for d in gotoDefinition(path, lines, line, a0):
      declSet.incl (navPathKey(d.path), d.line, d.col)

  var seen = initHashSet[(string, int, int)]()
  template addHit(hp: string, hl, hc: int) =
    let key = (navPathKey(hp), hl, hc)
    if key notin seen and key notin declSet:
      seen.incl key
      result.locations.add NavLocation(path: hp, line: hl, col: hc)

  if locals.len > 0:
    let loc = locals[0]
    let ri = nxEnclosing(f, loc.line)
    let (la, le) = if ri >= 0: (f.syms[ri].line, min(f.syms[ri].endLine, lines.high))
                   else: (loc.line, lines.high)
    var st = NxLexState()
    for l in la .. le:
      for (s, e) in nxIdents(lines[l], st):
        if nxNorm(lines[l][s ..< e]) != nw:
          continue
        if l == loc.line and s == loc.col:
          addHit(path, l, s)
          continue
        let (_, ls, _) = nxTargets(f, lines, l, s)
        if ls.len > 0 and ls[0].line == loc.line and ls[0].name == loc.name:
          addHit(path, l, s)
    return

  let t0 = getMonoTime()
  let normPath = navPath(path)
  var files = newSeqOfCap[string](projectFiles.len + 1)
  for pf in projectFiles:
    files.add navPath(pf)
  if normPath.len > 0:
    var hasSelf = false
    for pf in files:
      if sameNavPath(pf, normPath):
        hasSelf = true
        break
    if not hasSelf:
      files.insert(normPath, 0)

  let limitMs = min(budgetMs, hardLimitMs)
  block scanFiles:
    for candPath in files:
      let elapsed = (getMonoTime() - t0).inMilliseconds
      if elapsed > limitMs:
        result.truncated = true
        break scanFiles
      var candLines: seq[string] = @[]
      let isSelf = sameNavPath(candPath, normPath)
      if isSelf:
        candLines = lines
      elif nxBufferStamp != nil and nxBufferLines != nil and nxBufferStamp(candPath).len > 0:
        candLines = nxBufferLines(candPath)
      else:
        try:
          candLines = readFile(candPath).splitLines()
        except CatchableError:
          continue

      var hasWord = false
      for ln in candLines:
        if nw.len > 0 and (if nxExact: w in ln else: lineContainsNormalized(ln, nw)):
          hasWord = true
          break
      if not hasWord:
        continue

      let cf = if isSelf: f else: loadFile(candPath, candLines)
      if cf == nil:
        continue
      var st = NxLexState()
      for l in 0 .. candLines.high:
        if (getMonoTime() - t0).inMilliseconds > limitMs:
          result.truncated = true
          break scanFiles
        let sLine = candLines[l]
        let ids = nxIdents(sLine, st)
        for (c, e) in ids:
          if nxNorm(sLine[c ..< e]) != nw:
            continue
          if (getMonoTime() - t0).inMilliseconds > limitMs:
            result.truncated = true
            break scanFiles
          let k = nxSymAt(cf, l, c)
          if k >= 0:
            let r = NxRef(file: cf, idx: int32(k))
            for t in targets:
              if nxSameDecl(t, r):
                addHit(candPath, l, c)
                break
          else:
            let (rs, ls, mp) = nxTargets(cf, candLines, l, c)
            if ls.len == 0 and mp.len == 0:
              for r in rs:
                var matched = false
                for t in targets:
                  if nxSameDecl(t, r):
                    addHit(candPath, l, c)
                    matched = true
                    break
                if matched:
                  break
