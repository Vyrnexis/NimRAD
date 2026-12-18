## Quick Open read-only preview: pure excerpt extraction, binary/large-file
## guards, and a bounded single-worker asynchronous disk loader.
##
## * Zero UI / SDL / nimvcl imports so excerpt logic and concurrency guards stay
##   fast to test and independent of widgets.
## * At most one background worker thread and one latest-request slot: rapid
##   selection changes supersede pending work, bump an atomic generation counter
##   so in-flight reads abort between chunks, and drop any late UI replies.

import std/[os, strutils, locks, atomics, monotimes, times]
when defined(posix):
  import std/posix
import ./quickopen

const
  DefaultPreviewMaxFileBytes* = 512 * 1024
    ## Files larger than this (512 KiB) are skipped instead of loaded.
  DefaultPreviewBinaryProbeBytes* = 8 * 1024
    ## Initial byte window inspected for NUL / binary control bytes.
  DefaultPreviewContextBefore* = 12
    ## Context lines shown above a target line (file:line or symbol).
  DefaultPreviewContextAfter* = 24
    ## Context lines shown below a target line.
  DefaultPreviewHeadLines* = 40
    ## Lines shown from the top when no target line is requested.
  DefaultPreviewLexLookback* = 64
    ## Bounded lookback lines before `firstLine` so multiline comments/strings
    ## highlight accurately in mid-file excerpts.
  DefaultPreviewMaxLineChars* = 500
    ## Per-line character cap so minified / single-line files stay cheap to paint.
  DefaultPreviewDelayMs* = 90
    ## Selection settle delay before reading from disk.
  DefaultPreviewCacheEntries* = 16
    ## Bounded per-dialog cache of recently loaded disk excerpts.

type
  QuickPreviewStatus* = enum
    psEmpty         ## no previewable item or empty file
    psLoading       ## waiting for debounce or async disk read
    psReady         ## excerpt ready to display
    psBinary        ## skipped: binary content detected
    psTooLarge      ## skipped: exceeds `maxBytes`
    psMissing       ## file does not exist on disk
    psUnreadable    ## IO / OS error or non-regular file

  QuickPreviewRequest* = object
    path*: string
    displayPath*: string
    symbolName*: string
    targetLine*: int          ## 1-based (`0` = top of file, no target highlight)
    targetCol*: int           ## 1-based (`0` = none)
    maxBytes*: int
    contextBefore*: int
    contextAfter*: int
    headLines*: int

  QuickPreviewExcerpt* = object
    status*: QuickPreviewStatus
    path*: string
    displayPath*: string
    symbolName*: string
    fromUnsaved*: bool        ## sourced from an open modified editor buffer
    fromOpenBuffer*: bool     ## sourced from an open editor buffer (saved or unsaved)
    firstLine*: int           ## 1-based line number of `lines[0]` (`0` when empty)
    targetLine*: int          ## 1-based clamped target line (`0` = none)
    targetCol*: int           ## 1-based target column (`0` = none)
    totalLines*: int          ## total lines in the source text
    fileSize*: int64          ## file size in bytes (`-1` when unknown)
    truncatedAbove*: bool     ## `firstLine > 1`
    truncatedBelow*: bool     ## `firstLine + lines.len - 1 < totalLines`
    lines*: seq[string]       ## bounded excerpt lines
    lexPrefixLines*: seq[string] ## bounded lookback lines before `firstLine`
    message*: string          ## status message for non-ready states

  QuickPreviewReply* = object
    gen*: int
    excerpt*: QuickPreviewExcerpt

  QuickPreviewCancelCheck* = proc(): bool {.closure, gcsafe.}
  QuickPreviewPoster* = proc(r: sink QuickPreviewReply) {.nimcall, gcsafe.}
  QuickPreviewLoader* = proc(req: QuickPreviewRequest,
                             isCancelled: QuickPreviewCancelCheck): QuickPreviewExcerpt {.nimcall, gcsafe.}
  QuickPreviewCallback* = proc(excerpt: QuickPreviewExcerpt)

# ------------------------------------------------------------------ formatting

proc formatByteSize*(bytes: int64): string =
  ## Human-readable file size (`"512 B"`, `"64.0 KB"`, `"1.5 MB"`).
  if bytes < 0: return "0 B"
  if bytes < 1024: return $bytes & " B"
  let kb = bytes.float64 / 1024.0
  if kb < 1024.0:
    return formatFloat(kb, ffDecimal, 1) & " KB"
  let mb = kb / 1024.0
  if mb < 1024.0:
    return formatFloat(mb, ffDecimal, 1) & " MB"
  let gb = mb / 1024.0
  formatFloat(gb, ffDecimal, 1) & " GB"

proc displayPathFor(file, projectDir: string): string =
  if projectDir.len > 0:
    try:
      let rel = relativePath(file, projectDir).replace('\\', '/')
      if rel.len > 0 and not rel.startsWith(".."):
        return rel
    except ValueError, OSError:
      discard
  if '\\' in file: file.replace('\\', '/') else: file

proc previewRequestForItem*(item: QuickOpenItem, projectDir = "",
                            maxBytes = DefaultPreviewMaxFileBytes,
                            contextBefore = DefaultPreviewContextBefore,
                            contextAfter = DefaultPreviewContextAfter,
                            headLines = DefaultPreviewHeadLines): tuple[ok: bool, req: QuickPreviewRequest] =
  ## Builds a `QuickPreviewRequest` for a file or symbol item.
  ## Returns `(false, ...)` for commands (`qkAction`) or items without a file path.
  if item.kind == qkAction or item.file.len == 0:
    return (false, QuickPreviewRequest())
  let disp = displayPathFor(item.file, projectDir)
  case item.kind
  of qkFile:
    (true, QuickPreviewRequest(
      path: item.file,
      displayPath: disp,
      symbolName: "",
      targetLine: max(item.line, 0),
      targetCol: 0,
      maxBytes: maxBytes,
      contextBefore: contextBefore,
      contextAfter: contextAfter,
      headLines: headLines
    ))
  of qkSymbol:
    (true, QuickPreviewRequest(
      path: item.file,
      displayPath: disp,
      symbolName: item.label,
      targetLine: max(item.line + 1, 1),
      targetCol: max(item.col + 1, 1),
      maxBytes: maxBytes,
      contextBefore: contextBefore,
      contextAfter: contextAfter,
      headLines: headLines
    ))
  of qkAction:
    (false, QuickPreviewRequest())

proc statusExcerpt*(status: QuickPreviewStatus, req: QuickPreviewRequest,
                    message: string, fileSize: int64 = -1,
                    fromOpenBuffer = false, fromUnsaved = false): QuickPreviewExcerpt =
  QuickPreviewExcerpt(
    status: status,
    path: req.path,
    displayPath: if req.displayPath.len > 0: req.displayPath else: req.path,
    symbolName: req.symbolName,
    fromUnsaved: fromUnsaved,
    fromOpenBuffer: fromOpenBuffer,
    targetLine: req.targetLine,
    targetCol: req.targetCol,
    fileSize: fileSize,
    message: message
  )

# ------------------------------------------------------- binary & text helpers

func isBinaryBytes*(data: openArray[char]): bool =
  ## Fast heuristic binary check on the leading `DefaultPreviewBinaryProbeBytes`
  ## bytes: any NUL byte or >10% non-whitespace ASCII control bytes marks binary.
  ## Valid UTF-8 multibyte text (bytes >= 0x80) is not treated as binary.
  let limit = min(data.len, DefaultPreviewBinaryProbeBytes)
  if limit == 0: return false
  var ctrl = 0
  for i in 0 ..< limit:
    let b = ord(data[i])
    if b == 0:
      return true
    if (b >= 1 and b <= 8) or (b >= 14 and b <= 31) or b == 127:
      inc ctrl
  ctrl * 10 > limit

func validUtf8SeqLen(s: string, i: int): int {.inline.} =
  ## Returns the byte length (1..4) of a valid UTF-8 codepoint starting at `s[i]`,
  ## or `0` when `s[i]` starts an invalid byte sequence.
  let b0 = ord(s[i])
  if b0 < 0x80: return 1
  if b0 in 0xC2 .. 0xDF:
    if i + 1 < s.len and (ord(s[i + 1]) and 0xC0) == 0x80:
      return 2
    return 0
  if b0 in 0xE0 .. 0xEF:
    if i + 2 < s.len:
      let b1 = ord(s[i + 1])
      let b2 = ord(s[i + 2])
      if (b1 and 0xC0) == 0x80 and (b2 and 0xC0) == 0x80:
        if b0 == 0xE0 and b1 < 0xA0: return 0           # overlong
        if b0 == 0xED and b1 >= 0xA0: return 0          # UTF-16 surrogate
        return 3
    return 0
  if b0 in 0xF0 .. 0xF4:
    if i + 3 < s.len:
      let b1 = ord(s[i + 1])
      let b2 = ord(s[i + 2])
      let b3 = ord(s[i + 3])
      if (b1 and 0xC0) == 0x80 and (b2 and 0xC0) == 0x80 and (b3 and 0xC0) == 0x80:
        if b0 == 0xF0 and b1 < 0x90: return 0           # overlong
        if b0 == 0xF4 and b1 > 0x8F: return 0           # > U+10FFFF
        return 4
    return 0
  0

proc sanitizePreviewLine*(s: string, maxChars = DefaultPreviewMaxLineChars): string =
  ## Ensures valid UTF-8, replaces any stray NUL bytes, and caps line length
  ## at `maxChars` codepoints without splitting multibyte characters.
  if s.len == 0: return ""
  let cap = if maxChars > 0: maxChars else: DefaultPreviewMaxLineChars
  result = newStringOfCap(min(s.len, cap * 4))
  var i = 0
  var chars = 0
  while i < s.len:
    if chars >= cap:
      result.add "…"
      break
    let c = s[i]
    if c == '\0':
      result.add "␀"
      inc i
      inc chars
    elif ord(c) < 0x80:
      result.add c
      inc i
      inc chars
    else:
      let n = validUtf8SeqLen(s, i)
      if n > 0:
        for k in 0 ..< n: result.add s[i + k]
        i += n
      else:
        result.add "\xEF\xBF\xBD"   # U+FFFD
        inc i
      inc chars

proc extractPreviewExcerpt*(text: string, req: QuickPreviewRequest,
                            fromOpenBuffer = false, fromUnsaved = false,
                            fileSize: int64 = -1): QuickPreviewExcerpt =
  ## Extracts a bounded line excerpt around `req.targetLine` (or from line 1
  ## when `targetLine <= 0`) in a single scan without copying the whole file.
  let sz = if fileSize >= 0: fileSize else: int64(text.len)
  if text.len == 0:
    return statusExcerpt(psEmpty, req, "Empty file", sz, fromOpenBuffer, fromUnsaved)
  if isBinaryBytes(text):
    return statusExcerpt(psBinary, req, "Binary file — preview skipped", sz,
                         fromOpenBuffer, fromUnsaved)

  # Strip UTF-8 BOM if present.
  let startOff =
    if text.len >= 3 and text[0] == '\xEF' and text[1] == '\xBB' and text[2] == '\xBF': 3
    else: 0
  if startOff >= text.len:
    return statusExcerpt(psEmpty, req, "Empty file", sz, fromOpenBuffer, fromUnsaved)

  # Single-pass line boundary index (handles LF, CRLF, and lone CR).
  var ranges = newSeqOfCap[(int, int)](max(16, min(text.len div 32, 4096)))
  var i = startOff
  var lineStart = startOff
  while i < text.len:
    let c = text[i]
    if c == '\n':
      ranges.add (lineStart, i)
      inc i
      lineStart = i
    elif c == '\r':
      ranges.add (lineStart, i)
      if i + 1 < text.len and text[i + 1] == '\n':
        i += 2
      else:
        inc i
      lineStart = i
    else:
      inc i
  # Only add the final slice when there is text after the last newline (or the
  # file has no newlines at all); avoids a bogus trailing blank line after EOF LF.
  if lineStart < text.len or ranges.len == 0:
    ranges.add (lineStart, text.len)

  let totalLines = ranges.len
  let headLines = if req.headLines > 0: req.headLines else: DefaultPreviewHeadLines
  let ctxBefore = if req.contextBefore >= 0: req.contextBefore else: DefaultPreviewContextBefore
  let ctxAfter = if req.contextAfter >= 0: req.contextAfter else: DefaultPreviewContextAfter

  var firstLine, lastLine, clampedTarget: int
  if req.targetLine <= 0:
    clampedTarget = 0
    firstLine = 1
    lastLine = min(totalLines, headLines)
  else:
    clampedTarget = clamp(req.targetLine, 1, totalLines)
    let win = ctxBefore + ctxAfter + 1
    firstLine = max(1, clampedTarget - ctxBefore)
    lastLine = min(totalLines, clampedTarget + ctxAfter)
    if firstLine == 1 and lastLine < totalLines:
      lastLine = min(totalLines, win)
    elif lastLine == totalLines and firstLine > 1:
      firstLine = max(1, totalLines - win + 1)

  let lexStart = max(1, firstLine - DefaultPreviewLexLookback)
  var lexPrefix = newSeqOfCap[string](firstLine - lexStart)
  for ln in lexStart ..< firstLine:
    let (a, b) = ranges[ln - 1]
    lexPrefix.add sanitizePreviewLine(text[a ..< b])

  var lines = newSeqOfCap[string](lastLine - firstLine + 1)
  for ln in firstLine .. lastLine:
    let (a, b) = ranges[ln - 1]
    lines.add sanitizePreviewLine(text[a ..< b])

  QuickPreviewExcerpt(
    status: psReady,
    path: req.path,
    displayPath: if req.displayPath.len > 0: req.displayPath else: req.path,
    symbolName: req.symbolName,
    fromUnsaved: fromUnsaved,
    fromOpenBuffer: fromOpenBuffer,
    firstLine: firstLine,
    targetLine: clampedTarget,
    targetCol: if clampedTarget > 0: req.targetCol else: 0,
    totalLines: totalLines,
    fileSize: sz,
    truncatedAbove: firstLine > 1,
    truncatedBelow: lastLine < totalLines,
    lines: move lines,
    lexPrefixLines: move lexPrefix,
    message: ""
  )

# --------------------------------------------------------- bounded disk reader

proc loadDiskPreviewExcerpt*(req: QuickPreviewRequest,
                             isCancelled: QuickPreviewCancelCheck = nil): QuickPreviewExcerpt {.nimcall, gcsafe.} =
  ## Safely loads a bounded preview excerpt from disk.
  ## Checks regular-file kind and size before reading, probes the first chunk
  ## for binary bytes before reading the rest, caps total bytes read at
  ## `req.maxBytes`, and checks `isCancelled` between steps.
  template cancelled(): bool =
    isCancelled != nil and isCancelled()

  if cancelled():
    return statusExcerpt(psEmpty, req, "")

  let maxBytes = if req.maxBytes > 0: req.maxBytes else: DefaultPreviewMaxFileBytes
  var info: FileInfo
  try:
    info = getFileInfo(req.path, followSymlink = true)
  except OSError:
    if not fileExists(req.path):
      return statusExcerpt(psMissing, req, "File not found")
    return statusExcerpt(psUnreadable, req, "Cannot access file")

  if info.kind != pcFile:
    return statusExcerpt(psUnreadable, req, "Preview unavailable for non-regular file")
  when defined(posix):
    var st: Stat
    if stat(req.path.cstring, st) != 0 or not S_ISREG(st.st_mode):
      return statusExcerpt(psUnreadable, req, "Preview unavailable for non-regular file")
  if info.size == 0:
    return statusExcerpt(psEmpty, req, "Empty file", fileSize = 0)
  if info.size > int64(maxBytes):
    return statusExcerpt(psTooLarge, req,
      "Large file (" & formatByteSize(info.size) & ") — preview skipped",
      fileSize = info.size)

  if cancelled():
    return statusExcerpt(psEmpty, req, "")

  var f: File
  when defined(posix):
    let fd = posix.open(req.path.cstring, O_RDONLY or O_NONBLOCK)
    if fd < 0:
      return statusExcerpt(psUnreadable, req, "Cannot open file", fileSize = info.size)
    var fst: Stat
    if fstat(fd, fst) != 0 or not S_ISREG(fst.st_mode):
      discard posix.close(fd)
      return statusExcerpt(psUnreadable, req, "Preview unavailable for non-regular file")
    if not open(f, FileHandle(fd), fmRead):
      discard posix.close(fd)
      return statusExcerpt(psUnreadable, req, "Cannot open file", fileSize = info.size)
  else:
    if not open(f, req.path, fmRead):
      return statusExcerpt(psUnreadable, req, "Cannot open file", fileSize = info.size)
  defer: close(f)

  # Probe initial chunk first so binary files stop after <= 8 KiB.
  let probeCap = min(maxBytes, DefaultPreviewBinaryProbeBytes)
  var probe = newString(probeCap)
  let firstRead =
    try: f.readBuffer(addr probe[0], probeCap)
    except CatchableError:
      return statusExcerpt(psUnreadable, req, "Cannot read file", fileSize = info.size)
  if firstRead <= 0:
    return statusExcerpt(psEmpty, req, "Empty file", fileSize = info.size)
  probe.setLen(firstRead)

  if cancelled():
    return statusExcerpt(psEmpty, req, "")

  if isBinaryBytes(probe):
    return statusExcerpt(psBinary, req, "Binary file — preview skipped", fileSize = info.size)

  # Read the rest in bounded chunks, aborting on cancel or growth beyond maxBytes.
  var data = newStringOfCap(min(int(info.size), maxBytes))
  data.add probe
  const ChunkSize = 64 * 1024
  var chunk = newString(ChunkSize)
  while true:
    if cancelled():
      return statusExcerpt(psEmpty, req, "")
    let remaining = maxBytes - data.len + 1   # +1 detects files that grew past maxBytes
    let want = min(ChunkSize, remaining)
    let n =
      try: f.readBuffer(addr chunk[0], want)
      except CatchableError:
        return statusExcerpt(psUnreadable, req, "Cannot read file", fileSize = info.size)
    if n <= 0:
      break
    if data.len + n > maxBytes:
      return statusExcerpt(psTooLarge, req,
        "Large file (>" & formatByteSize(int64(maxBytes)) & ") — preview skipped",
        fileSize = max(info.size, int64(data.len + n)))
    let oldLen = data.len
    data.setLen(oldLen + n)
    copyMem(addr data[oldLen], addr chunk[0], n)

  if cancelled():
    return statusExcerpt(psEmpty, req, "")

  extractPreviewExcerpt(data, req, fromOpenBuffer = false, fromUnsaved = false,
                        fileSize = max(info.size, int64(data.len)))

# ------------------------------------------------ bounded single-worker loader

var
  workLock: Lock
  workCond: Cond
  workerThread: Thread[void]
  workerStarted: bool
  workerStop: bool
  workerBusy: bool
  hasPending: bool
  pendingGen: int
  pendingReq: QuickPreviewRequest
  previewPoster: QuickPreviewPoster
  previewLoader: QuickPreviewLoader = loadDiskPreviewExcerpt

  generation: Atomic[int]
  workerStopAtomic: Atomic[bool]

  # UI-thread-only delivery callback (nil when dialog closed or cancelled).
  uiCallback: QuickPreviewCallback

initLock(workLock)
initCond(workCond)

proc currentPreviewGen*(): int =
  ## Current generation counter (monotonically incremented on every request/cancel).
  generation.load

proc setQuickPreviewPoster*(poster: QuickPreviewPoster) =
  ## Installs the thread-safe UI delivery poster (e.g. `runOnUi`).
  withLock workLock:
    previewPoster = poster

proc setQuickPreviewLoader*(loader: QuickPreviewLoader) =
  ## Replaces the disk loader (tests only; `nil` restores `loadDiskPreviewExcerpt`).
  withLock workLock:
    previewLoader = if loader != nil: loader else: loadDiskPreviewExcerpt

proc workerLoop() {.thread.} =
  {.cast(gcsafe).}:
    while true:
      var req: QuickPreviewRequest
      var reqGen = 0
      var loaderFn: QuickPreviewLoader = loadDiskPreviewExcerpt
      withLock workLock:
        while not workerStop and not hasPending:
          wait(workCond, workLock)
        if workerStop:
          break
        req = move pendingReq
        reqGen = pendingGen
        hasPending = false
        workerBusy = true
        loaderFn = if previewLoader != nil: previewLoader else: loadDiskPreviewExcerpt

      let myGen = reqGen
      let isCancelled: QuickPreviewCancelCheck = proc(): bool {.gcsafe.} =
        generation.load != myGen or workerStopAtomic.load

      var excerpt: QuickPreviewExcerpt
      if not isCancelled():
        try:
          excerpt = loaderFn(req, isCancelled)
        except CatchableError, Defect:
          excerpt = statusExcerpt(psUnreadable, req, "Cannot read file")

      var posterFn: QuickPreviewPoster = nil
      withLock workLock:
        if not workerStop and generation.load == myGen:
          posterFn = previewPoster

      if posterFn != nil and generation.load == myGen:
        posterFn(QuickPreviewReply(gen: myGen, excerpt: move excerpt))

      withLock workLock:
        workerBusy = false

proc ensureWorkerLocked(): bool =
  if workerStop: return false
  if not workerStarted:
    try:
      workerStopAtomic.store false
      createThread(workerThread, workerLoop)
      workerStarted = true
    except CatchableError:
      return false
  true

proc requestQuickPreview*(req: QuickPreviewRequest,
                          cb: QuickPreviewCallback): int {.discardable.} =
  ## UI thread: supersedes any pending or in-flight disk preview with `req`
  ## (bounded queue depth 1) and returns its generation id.
  let gen = generation.fetchAdd(1) + 1
  uiCallback = cb
  var queued = false
  withLock workLock:
    if previewPoster != nil and ensureWorkerLocked():
      pendingReq = req
      pendingGen = gen
      hasPending = true
      signal(workCond)
      queued = true
  if not queued and cb != nil:
    cb(statusExcerpt(psUnreadable, req, "Preview unavailable"))
  gen

proc cancelQuickPreview*() =
  ## UI thread: invalidates any in-flight or queued preview without blocking.
  discard generation.fetchAdd(1)
  uiCallback = nil
  withLock workLock:
    hasPending = false

proc deliverQuickPreview*(reply: QuickPreviewReply) =
  ## UI thread: delivers a worker reply unless superseded or closed.
  if reply.gen != generation.load:
    return
  let cb = uiCallback
  if cb != nil:
    cb(reply.excerpt)

proc waitQuickPreviewIdle*(timeoutMs = 2_000): bool =
  ## Waits up to `timeoutMs` for the background preview worker to finish any
  ## active job (tests and clean shutdown).
  let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
  while true:
    var idle = false
    withLock workLock:
      idle = not hasPending and not workerBusy
    if idle: return true
    if getMonoTime() >= deadline: return false
    sleep 5

proc shutdownQuickPreview*() =
  ## UI thread: cancels pending work and stops/joins the worker thread cleanly.
  discard generation.fetchAdd(1)
  uiCallback = nil
  workerStopAtomic.store true
  var needJoin = false
  withLock workLock:
    hasPending = false
    if workerStarted:
      workerStop = true
      signal(workCond)
      needJoin = true
  if needJoin:
    joinThread(workerThread)
    withLock workLock:
      workerStarted = false
      workerStop = false
      workerBusy = false
  workerStopAtomic.store false
