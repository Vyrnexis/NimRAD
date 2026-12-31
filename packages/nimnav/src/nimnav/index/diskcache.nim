# ── the index on disk: a library or package file parsed once, not again in every session. One small file per
#    source file in ~/.cache/ned/index, used only when it was made from the same text (its hash and length), by the
#    same parser (a hash of its source and of the declaration layout) with the same defines (what `when` decided):
#    anything else is parsed afresh and written again ──

var
  nxDiskCache* = true                   # nim.indexCache
  nxDiskCacheDir* = ""                  # (tests: another folder)
  nxDiskCacheTidied* = false            # (old entries removed once a session)

proc nxLayoutOf[T](x: T): string =
  ## a text naming each field of x and its type, used in the cache's parser key so a change to the declarations' layout
  ## makes old entries unreadable
  for n, v in fieldPairs(x): result.add n & ":" & $typeof(v) & ";"

func nxSrcUp(p: string): string =
  ## (compile time) p's folder, with '/' whatever the target (parentDir writes '\' for Windows)
  p[0 ..< max(0, p.rfind({'/', '\\'}))]

const NxCacheParser = block:
  # what a cached file depends on besides its text: the parser's own code, and what it fills in
  var s = staticRead(currentSourcePath().nxSrcUp & "/lex.nim") & staticRead(currentSourcePath().nxSrcUp & "/text.nim") &
          staticRead(currentSourcePath().nxSrcUp & "/parse.nim")
  var f: typeof(NxFile()[])
  s.add nxLayoutOf(f) & nxLayoutOf(NxSym()) & nxLayoutOf(NxParam()) & nxLayoutOf(NxImport())
  $hash(s)

const NxCacheMagic = "NEDX1"

proc nxCacheDir(): string =
  ## the folder the index cache lives in: the test override if set, else ned/index under XDG_CACHE_HOME (or ~/.cache)
  if nxDiskCacheDir.len > 0: return nxDiskCacheDir
  getEnv("XDG_CACHE_HOME", getHomeDir() / ".cache") / "nimnav" / "index"

proc nxCacheDirOf*(): string = nxCacheDir()     ## where the index cache is (ned --warm-index says it)

var nxDkMemo: (int, Hash, bool, string)   # (how many, their hash, complete, the key): asked for each file read

proc nxDefinesKey(): string =
  ## the defines the index is using, sorted and joined, with whether the list is complete or guessed — part of a cache
  ## entry's key. The last answer is remembered, as it is asked for on every file read
  var hx: Hash = 0
  for d in nxDefines: hx = hx xor hash(d)
  if nxDkMemo[3].len > 0 and nxDkMemo[0] == nxDefines.len and nxDkMemo[1] == hx and nxDkMemo[2] == nxDefinesComplete:
    return nxDkMemo[3]
  var ds: seq[string]
  for d in nxDefines: ds.add d
  ds.sort()
  result = ds.join(",") & (if nxDefinesComplete: "|complete" else: "|guessed")
  nxDkMemo = (nxDefines.len, hx, nxDefinesComplete, result)

var nxCacheProject* = true   # (nim.indexCacheProject) the project's own files too, as they are on disk

proc nxCacheable*(path: string): bool =
  ## a library or package file — and the project's own files as they are on disk (an entry is for one text: one
  ## that changed is parsed again; reopening a project of hundreds of files reads them instead of parsing them)
  if not nxDiskCache or path.len == 0: return false
  if nxLibDir.len > 0 and path.startsWith(nxLibDir & "/"): return true
  for d in nxPkgDirs:
    if path.startsWith(d & "/"): return true
  if "/pkgs2/" in path or "/pkgs/" in path: return true
  nxCacheProject and path.endsWith(".nim") and "/untitled-" notin path

# (integers as zigzag varints, strings and lists with their length first)
func nxPut(s: var string, x: int64) =
  var u = (cast[uint64](x) shl 1) xor (if x < 0: not 0'u64 else: 0'u64)
  while u >= 0x80'u64:
    s.add char((u and 0x7f) or 0x80)
    u = u shr 7
  s.add char(u)
# writes a bool as one byte
func nxPut(s: var string, x: bool) = s.add char(ord(x))
# writes a smaller integer as the 64-bit one
proc nxPut[T: int | int8 | int16 | int32](s: var string, x: T) = nxPut(s, int64(x))
# writes an enum value as its ordinal
proc nxPut[T: enum](s: var string, x: T) = nxPut(s, int64(ord(x)))
func nxPut(s: var string, x: string) =
  ## writes a string as its length, then its bytes
  nxPut(s, int64(x.len))
  s.add x
proc nxPut[T](s: var string, x: seq[T])
proc nxPut[T: tuple | object](s: var string, x: T) =
  ## writes each field of a tuple or object, one after the other
  for v in fields(x): nxPut(s, v)
proc nxPut[T](s: var string, x: seq[T]) =
  ## writes a seq as its length, then its elements
  nxPut(s, int64(x.len))
  for v in x: nxPut(s, v)

type NxReader = object
  s: string
  p: int

func nxNeed(r: var NxReader, n: int64) =
  ## raises when fewer than n bytes are left to read (the cache entry is cut short or its length is nonsense)
  if n < 0 or n > int64(r.s.len - r.p): raise newException(ValueError, "index cache: cut short")

func nxGet(r: var NxReader, x: var int64) =
  ## reads a zigzag varint written by nxPut; raises when it is cut short or longer than 64 bits
  var u = 0'u64
  var sh = 0
  while true:
    r.nxNeed(1)
    let c = uint64(ord(r.s[r.p]))
    inc r.p
    if sh > 63: raise newException(ValueError, "index cache: bad number")
    u = u or ((c and 0x7f) shl sh)
    if c < 0x80: break
    sh += 7
  x = cast[int64](u shr 1) xor -cast[int64](u and 1)
func nxGet(r: var NxReader, x: var bool) =
  ## reads a bool from one byte
  r.nxNeed(1)
  x = r.s[r.p] != '\0'
  inc r.p
proc nxGet[T: int | int8 | int16 | int32](r: var NxReader, x: var T) =
  ## reads an integer and raises when it does not fit the type
  var v: int64
  nxGet(r, v)
  if v < int64(low(T)) or v > int64(high(T)): raise newException(ValueError, "index cache: number out of range")
  x = T(v)
proc nxGet[T: enum](r: var NxReader, x: var T) =
  ## reads an enum value and raises when its ordinal is outside the enum
  var v: int64
  nxGet(r, v)
  if v < int64(ord(low(T))) or v > int64(ord(high(T))): raise newException(ValueError, "index cache: bad kind")
  x = T(v)
func nxGet(r: var NxReader, x: var string) =
  ## reads a length-prefixed string; raises when the length passes the end
  var n: int64
  nxGet(r, n)
  r.nxNeed(n)
  x = r.s[r.p ..< r.p + int(n)]
  r.p += int(n)
proc nxGet[T](r: var NxReader, x: var seq[T])
proc nxGet[T: tuple | object](r: var NxReader, x: var T) =
  ## reads each field of a tuple or object in the order nxPut wrote them
  for v in fields(x): nxGet(r, v)
proc nxGet[T](r: var NxReader, x: var seq[T]) =
  ## reads a seq: its length (checked against the bytes left, each element takes one at least), then the elements
  var n: int64
  nxGet(r, n)
  r.nxNeed(n)                      # (every element takes a byte at least)
  x.setLen(int(n))
  for i in 0 ..< x.len: nxGet(r, x[i])

proc nxCacheBytes*(f: NxFile): string =
  ## a parsed file as the cache keeps it (without the header)
  for n, v in fieldPairs(f[]):
    when v is Table or v is HashSet: discard
    else: nxPut(result, v)

proc nxCacheFile(path: string): string =
  ## the cache file of a source file: the cache folder plus a hash of the path and the defines, with the extension .nx
  nxCacheDir() / toHex(cast[uint64](hash(path & "\0" & nxDefinesKey()))) & ".nx"

proc nxCacheHeader(path, text: string): string =
  ## the lines that start a cache file: magic, the parser's key, the defines, the source text's length and hash, and the
  ## path. An entry is read only when all of it matches
  NxCacheMagic & "\n" & NxCacheParser & "\n" & nxDefinesKey() & "\n" & $text.len & ":" & $hash(text) & "\n" & path & "\n"

proc nxCacheRead*(path, text: string): NxFile =
  ## the file as parsed before, when the cache has it for this very text (nil: parse it)
  if not nxCacheable(path): return nil
  try:
    let s = readFile(nxCacheFile(path))
    let h = nxCacheHeader(path, text)
    if not s.startsWith(h): return nil
    # (then the body's length and hash: a file cut short or changed on disk is not read)
    let nl = s.find('\n', h.len)
    if nl < 0 or s[h.len ..< nl] != $(s.len - nl - 1) & ":" & $hash(s.toOpenArray(nl + 1, s.high)): return nil
    var r = NxReader(s: s, p: nl + 1)
    var f = NxFile()
    for n, v in fieldPairs(f[]):
      when v is Table or v is HashSet: discard
      else: nxGet(r, v)
    if r.p != r.s.len or f.path != path: return nil
    f
  except CatchableError: nil

proc nxEncode*[T](x: T): string =
  ## any plain value (numbers, strings, enums, objects and tuples of them, seqs) as bytes — for what ned keeps on disk
  nxPut(result, x)

proc nxDecode*[T](s: string, x: var T): bool =
  ## … read back; false when the bytes are not a whole value of that type
  try:
    var r = NxReader(s: s, p: 0)
    nxGet(r, x)
    r.p == r.s.len
  except CatchableError: false

proc nxDefinesKeyOf*(): string = nxDefinesKey()   ## (what the defines and the toolchain are: part of a cache entry's key)

proc nxMacroCallsBytes*(calls: seq[NxMacroCall]): string =
  ## what a file's macro calls make, as bytes — for the engine worker, and for the disk (nim/macronames.nim)
  nxPut(result, NxCacheParser)
  nxPut(result, calls)

proc nxMacroCallsFrom*(s: string): seq[NxMacroCall] =
  ## … read back: nothing when another version of the parser made them, or they are cut short
  try:
    var r = NxReader(s: s, p: 0)
    var v = ""
    nxGet(r, v)
    if v != NxCacheParser: return
    nxGet(r, result)
    if r.p != r.s.len: result = @[]
  except CatchableError: result = @[]

var nxCacheTidyHere*: proc(): bool {.nimcall.}   # (the editor: no — its engine worker tidies, off its thread —
                                                 #   and writes the entries: a write can wait for the disk too)

proc nxCacheTidy(dir: string) =
  ## at most 4000 entries: the oldest go (a Nim or package version no longer used). Counted first, without a look
  ## at each: the dates of thousands of files, and a thousand removed, took a moment no key was read (up to 0.7 s)
  nxDiskCacheTidied = true
  var n = 0
  try:
    for k, p in walkDir(dir):
      if k == pcFile and p.endsWith(".nx"): inc n
  except OSError: return
  if n <= 4000: return
  var es: seq[(times.Time, string)]
  try:
    for k, p in walkDir(dir):
      if k == pcFile and p.endsWith(".nx"): es.add (getLastModificationTime(p), p)
  except OSError: return
  es.sort(proc(a, b: (times.Time, string)): int = cmp(a[0], b[0]))
  for i in 0 ..< es.len - 3000:
    try: removeFile(es[i][1])
    except OSError: discard

proc nxCacheWrite*(path, text: string, f: NxFile) =
  ## keep a freshly parsed library file for the next session (written whole or not at all)
  if not nxCacheable(path) or f == nil: return
  if nxCacheTidyHere != nil and not nxCacheTidyHere(): return
  try:
    let dir = nxCacheDir()
    if not dirExists(dir):
      createDir(dir)
      discard chmod(dir.cstring, 0o700)
    if not nxDiskCacheTidied and (nxCacheTidyHere == nil or nxCacheTidyHere()): nxCacheTidy(dir)
    let body = nxCacheBytes(f)
    let s = nxCacheHeader(path, text) & $body.len & ":" & $hash(body.toOpenArray(0, body.high)) & "\n" & body
    let dest = nxCacheFile(path)
    let tmp = dest & "." & $getCurrentProcessId() & ".tmp"
    writeFile(tmp, s)
    moveFile(tmp, dest)
  except CatchableError: discard

when defined(linux) or defined(android):
  proc nxMincore(a: pointer, len: csize_t, vec: ptr uint8): cint {.importc: "mincore", header: "<sys/mman.h>".}

proc nxInMemory(path: string): bool =
  ## is the file's content in memory (read ahead by the system)? Then reading it does not wait for the disk.
  ## (true where that cannot be told)
  when defined(linux) or defined(android):
    let fd = posix.open(path.cstring, O_RDONLY or O_CLOEXEC)
    if fd < 0: return true
    defer: discard posix.close(fd)
    var st: Stat
    if fstat(fd, st) != 0 or st.st_size <= 0: return true
    let size = int(st.st_size)
    let m = mmap(nil, size, PROT_READ, MAP_SHARED, fd, 0)
    if m == MAP_FAILED or m == nil: return true
    defer: discard munmap(m, size)
    let pg = max(4096, sysconf(SC_PAGESIZE))
    var vec = newSeq[uint8]((size + pg - 1) div pg)
    if nxMincore(m, csize_t(size), addr vec[0]) != 0: return true
    for v in vec:
      if (v and 1) == 0: return false
    true
  else: true

proc nxReadyToRead*(path: string): bool =
  ## can the file be read without waiting for the disk: read already, or in memory (with its entry in the disk
  ## cache)?
  if path in nxFiles: return true
  if not nxInMemory(path): return false
  if nxCacheable(path) and not nxInMemory(nxCacheFile(path)): return false
  true

proc nxPrefetch*(path: string) =
  ## the system asked to read a file ahead, in the background — and its entry in the disk cache: the files a scope
  ## is made of are then read from memory a moment later (on a phone's storage, or a disk not read yet, a file took
  ## up to 8 ms to read, each)
  when defined(linux) or defined(android):
    if path in nxFiles: return
    for p in [path, (if nxCacheable(path): nxCacheFile(path) else: "")]:
      if p.len == 0: continue
      let fd = posix.open(p.cstring, O_RDONLY or O_CLOEXEC)
      if fd >= 0:
        discard posix_fadvise(fd, 0, 0, POSIX_FADV_WILLNEED)
        discard posix.close(fd)

proc nxLinesOf*(text: string): seq[string] =
  ## text.splitLines, faster: each line found with memchr (a lone \r — no source file has one — by splitLines)
  if text.find('\r') >= 0 and text.find("\r\n") < 0: return text.splitLines
  result = newSeqOfCap[string](text.len div 32 + 1)
  var a = 0
  while true:
    let nl = text.find('\n', a)
    let e = if nl < 0: text.len else: nl
    var z = e
    if z > a and text[z - 1] == '\r': dec z
    result.add text.substr(a, z - 1)
    if nl < 0: break
    a = nl + 1

proc nxParseDisk*(path: string): NxFile =
  ## a file on disk parsed (from the cache when it has this text)
  let text = readFile(path)
  result = nxCacheRead(path, text)
  if result != nil: return
  result = nxParse(nxLinesOf(text), path)
  nxCacheWrite(path, text, result)
