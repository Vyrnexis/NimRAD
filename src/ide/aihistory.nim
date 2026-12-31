## Bounded, append-friendly per-project AI transcript storage.
##
## Synchronous primitives intended to run on a worker thread:
## * Stored under `<base>/ai-history/<sha1(project)>/<id>.nif` (0700 dirs, 0600 files).
## * One completed prompt/answer pair per line-delimited NIF record with
##   sequence index and truncated SHA-1 integrity tag.
## * Rejects symlinks, invalid IDs, and stale multi-window appends/deletes.
## * Tolerates a truncated/corrupt trailing record on load and keeps earlier
##   valid turns; refuses corrupt earlier records.

when defined(nimradNoAi):
  {.error: "AI-free builds must not import aihistory".}

import std/[algorithm, atomics, os, strutils, sysrand, times]
import ./[fileio, projlock, sha1hex]
when defined(posix):
  import std/posix

const
  StoreDirName = "ai-history"
  HistoryExt = ".nif"
  PlanExt = ".plan"
  MaxIdLen* = 64
  MaxTurns* = 1024
  MaxFieldBytes* = 256 * 1024
  MaxFileBytes* = 4 * 1024 * 1024
  MaxSearchFiles* = 512
  MaxSearchResults* = 20
  SnippetRadius = 40
  DigestHexLen = 16

type
  History* = object
    id*: string
    turns*: seq[tuple[prompt, answer: string]]
    damaged*, unsaved*: bool
    revision: string
    validSize: int

proc validatePathArg(val, name: string) =
  if val.len == 0:
    raise newException(ValueError, name & " must not be empty")
  if '\0' in val:
    raise newException(ValueError, name & " must not contain NUL bytes")

proc validateId(id: string) =
  if id.len == 0 or id.len > MaxIdLen:
    raise newException(ValueError, "invalid history id length")
  if id[0] notin {'a'..'z', '0'..'9'}:
    raise newException(ValueError, "invalid history id start character")
  for ch in id:
    if ch notin {'a'..'z', '0'..'9', '-', '_'}:
      raise newException(ValueError, "invalid history id character")

proc validateField(text, name: string) =
  if text.len > MaxFieldBytes:
    raise newException(ValueError, name & " exceeds maximum size")

proc projectKey*(project: string): string =
  ## Share memory and transcripts across aliases for the same worktree.
  validatePathArg(project, "project")
  let canon = pathKey(canonicalPath(project))
  result = sha1Hex(canon)

proc storeDir(base: string): string =
  validatePathArg(base, "base")
  result = base / StoreDirName

proc projectDir(base, project: string): string =
  result = storeDir(base) / projectKey(project)

proc historyPath(base, project, id: string): string =
  validateId(id)
  result = projectDir(base, project) / (id & HistoryExt)

proc rejectSymlink(path: string) =
  if symlinkExists(path):
    raise newException(IOError, "refusing symlink: " & path)

proc checkDirsNoSymlink(base, project: string) =
  rejectSymlink(base)
  let sDir = storeDir(base)
  rejectSymlink(sDir)
  let pDir = sDir / projectKey(project)
  rejectSymlink(pDir)

proc ensureProjectDir(base, project: string): string =
  validatePathArg(base, "base")
  rejectSymlink(base)
  let sDir = storeDir(base)
  rejectSymlink(sDir)
  let pDir = sDir / projectKey(project)
  rejectSymlink(pDir)
  createDir(base)
  privateDir(sDir)
  privateDir(pDir)
  result = pDir

proc generateId(): string =
  var raw = default(array[16, byte])
  if not urandom(raw):
    raise newException(IOError, "failed to generate history id")
  const Hex = "0123456789abcdef"
  result = newString(raw.len * 2)
  for i, b in raw:
    result[i * 2] = Hex[int(b shr 4)]
    result[i * 2 + 1] = Hex[int(b and 0x0f'u8)]

# --------------------------------------------------------------- NIF encoding

func nifString*(s: string): string =
  ## NIF27 uses two hexadecimal digits for escaped bytes.
  result = "\""
  for c in s:
    if c < ' ' or c in "()[]{}~#'\"\\:@\x7f":
      result.add('\\')
      result.add(toHex(ord(c), 2))
    else: result.add(c)
  result.add('"')

func readString*(line: string, pos: var int): string =
  ## Read one quoted field of a fixed-schema NIF record.
  result = ""
  if pos < line.len and line[pos] == '"':
    inc pos
    while pos < line.len:
      let c = line[pos]
      inc pos
      if c == '"': return
      if c == '\\':
        if pos + 2 > line.len or line[pos] notin HexDigits or line[pos+1] notin HexDigits: break
        result.add(char(parseHexInt(line[pos..<pos+2])))
        inc pos, 2
      else: result.add(c)
  raise newException(ValueError, "Invalid NIF string")

func record(idx: int, prompt, answer: string): string =
  result = "(turn " & $idx & " " & nifString(prompt) & " " & nifString(answer)
  result.add(" \"" & sha1Hex(result)[0..<DigestHexLen] & "\")\n")

proc checkFile(path: string) =
  rejectSymlink(path)
  if not isRegularFile(path) or not isOwn(path) or getFileInfo(path).linkCount != 1:
    raise newException(IOError, "Missing or unsafe chat file")

proc contents(path: string): string =
  checkFile(path)
  let size = getFileSize(path)
  if size notin 0..MaxFileBytes: raise newException(IOError, "Invalid chat size")
  var f = open(path)
  defer: f.close()
  result = newString(int(size))
  if size > 0 and f.readBuffer(addr result[0], result.len) != result.len:
    raise newException(IOError, "Incomplete chat read")

proc loadHistory*(base, project, id: string, forDeletion = false): History =
  ## Recover a valid prefix if only the final write was torn.
  checkDirsNoSymlink(base, project)
  let data = contents(historyPath(base, project, id))
  result = History(id: id, revision: sha1Hex(data))
  while result.validSize < data.len:
    let stop = data.find('\n', result.validSize)
    if stop < 0: break
    let line = data[result.validSize..stop]
    let idx = result.turns.len
    var pos = ("(turn " & $idx & " ").len
    try:
      let prompt = readString(line, pos)
      inc pos
      let answer = readString(line, pos)
      if idx >= MaxTurns or max(prompt.len, answer.len) > MaxFieldBytes or
          record(idx, prompt, answer) != line:
        raise newException(ValueError, "Invalid record")
      result.turns.add((prompt, answer))
      result.validSize = stop + 1
    except ValueError:
      if stop + 1 < data.len:
        if forDeletion: return History(id: id, revision: result.revision, damaged: true)
        raise newException(IOError, "Corrupt history")
      break
  if result.turns.len == 0:
    if not forDeletion: raise newException(IOError, "No complete records")
    result.damaged = true

proc lockStore*(dir: string): ProjectLock =
  ## A separate stable lock survives replacement or deletion of a transcript.
  result = ProjectLock()
  let path = lockFilePath(dir, dir)
  rejectSymlink(path)
  if fileExists(path): checkFile(path)
  for attempt in 0..10:
    if tryAcquire(dir, result, dir): return
    sleep(10)
  raise newException(IOError, "Another window is writing")

proc verified(path: string, h: History): string =
  result = contents(path)
  if sha1Hex(result) != h.revision:
    raise newException(IOError, "History changed in another window")

proc checkStop(stop: ptr Atomic[bool]) =
  if stop != nil and stop[].load(): raise newException(IOError, "Cancelled")

proc saveTurn*(base, project: string, history: var History, prompt, answer: string,
               stop: ptr Atomic[bool] = nil) =
  ## Fork on an empty id. Existing histories append one independently checked line.
  if history.damaged or history.unsaved: raise newException(IOError, "Fork before saving")
  validateField(prompt, "prompt")
  validateField(answer, "answer")
  if history.turns.len >= MaxTurns: raise newException(ValueError, "Too many turns")
  checkStop(stop)
  let dir = ensureProjectDir(base, project)
  var lock = lockStore(dir)
  defer: lock.release()
  let line = record(history.turns.len, prompt, answer)
  var data = ""
  if history.id.len == 0:
    for i, t in history.turns:
      validateField(t.prompt, "prompt")
      validateField(t.answer, "answer")
      data.add(record(i, t.prompt, t.answer))
      if data.len > MaxFileBytes: raise newException(ValueError, "History too large")
    data.add(line)
    if data.len > MaxFileBytes: raise newException(ValueError, "History too large")
    let id = generateId()
    checkStop(stop)
    if not writeNewPrivateFile(dir / (id & HistoryExt), data):
      raise newException(IOError, "History already exists")
    history.id = id
  else:
    let path = historyPath(base, project, history.id)
    data = verified(path, history)
    if history.validSize + line.len > MaxFileBytes:
      raise newException(ValueError, "History too large")
    checkStop(stop)
    if defined(windows) or history.validSize != data.len:
      data.setLen(history.validSize)
      data.add(line)
      writePrivateFile(path, data)
    else:
      # Never recreate a deleted transcript. A torn last line is recoverable.
      var f = open(path, fmReadWriteExisting)
      defer: f.close()
      f.setFilePos(data.len)
      f.write(line)
      f.flushFile()
      when defined(posix):
        if fsync(f.getFileHandle()) != 0: raise newException(IOError, "Sync failed")
      data.add(line)
  history.turns.add((prompt, answer))
  history.revision = sha1Hex(data)
  history.validSize = data.len

proc savePlan*(base, project, id, text: string) =
  ## One plan beside its transcript. A deleted transcript gets none.
  checkDirsNoSymlink(base, project)
  let path = historyPath(base, project, id)
  if not dirExists(path.parentDir()): raise newException(IOError, "Missing chat")
  var lock = lockStore(path.parentDir())
  defer: lock.release()
  checkFile(path)
  if text.len > MaxFieldBytes: raise newException(ValueError, "The plan is too large")
  writePrivateFile(path.changeFileExt(PlanExt), text)

proc loadPlan*(base, project, id: string): string =
  ## Empty when the conversation has none.
  checkDirsNoSymlink(base, project)
  let path = historyPath(base, project, id).changeFileExt(PlanExt)
  result = if fileExists(path) or symlinkExists(path): contents(path) else: ""

proc deleteHistory*(base, project: string, history: History, stop: ptr Atomic[bool] = nil) =
  ## Only delete the exact version that was reviewed.
  checkDirsNoSymlink(base, project)
  let path = historyPath(base, project, history.id)
  if not dirExists(path.parentDir()): raise newException(IOError, "Missing chat")
  var lock = lockStore(path.parentDir())
  defer: lock.release()
  discard verified(path, history)
  checkStop(stop)
  removeFile(path.changeFileExt(PlanExt))
  removeFile(path)
  syncDir(path.parentDir())

proc collapseLine(s: string): string =
  result = newStringOfCap(s.len)
  var lastSpace = true
  for ch in s:
    let mapped = if ch in {'\r', '\n', '\t'}: ' ' else: ch
    if mapped == ' ':
      if not lastSpace:
        result.add(' ')
        lastSpace = true
    else:
      result.add(mapped)
      lastSpace = false
  if result.len > 0 and result[^1] == ' ':
    result.setLen(result.len - 1)

func boundary(s: string, i: int): int =
  ## The start of the UTF-8 character that holds byte `i`.
  result = i
  while result > 0 and result < s.len and (ord(s[result]) and 0xc0) == 0x80: dec result

proc buildSnippet(text, queryLower: string): string =
  let flat = collapseLine(text)
  if flat.len == 0:
    return ""
  if queryLower.len == 0:
    let stop = flat.boundary(min(flat.len, SnippetRadius * 2))
    result = flat[0 ..< stop]
    if stop < flat.len:
      result.add("...")
    return
  let pos = flat.toLowerAscii().find(queryLower)
  if pos < 0:
    return ""
  let start = flat.boundary(max(0, pos - SnippetRadius))
  let stop = flat.boundary(min(flat.len, pos + queryLower.len + SnippetRadius))
  result = ""
  if start > 0:
    result.add("...")
  result.add(flat[start ..< stop])
  if stop < flat.len:
    result.add("...")

proc searchHistory*(base, project, query: string, stop: ptr Atomic[bool] = nil,
                    offset = 0): string =
  ## Search project histories case-insensitively and return a plain newline-
  ## separated list of `<id>: <snippet>` entries. Refuses links and flags unreadable chats.
  validatePathArg(base, "base")
  validatePathArg(project, "project")
  checkDirsNoSymlink(base, project)
  let pDir = projectDir(base, project)
  if not dirExists(pDir):
    return ""
  let queryLower = query.strip().toLowerAscii()
  var lines: seq[string] = @[]
  var files: seq[tuple[modified: times.Time, id: string]] = @[]
  for kind, path in walkDir(pDir):
    if stop != nil and stop[].load(): return ""
    if kind != pcFile: continue
    let (_, id, ext) = splitFile(path)
    if ext != HistoryExt: continue
    try:
      validateId(id)
      files.add((getLastModificationTime(path), id))
    except ValueError, OSError: discard
  files.sort(order = Descending)
  for i in offset..<files.len:
    if stop != nil and stop[].load(): break
    if i - offset >= MaxSearchFiles or lines.len >= MaxSearchResults:
      lines.add("More · /history +" & $i & " " & query)
      break
    let id = files[i].id
    var h = History()
    try:
      h = loadHistory(base, project, id)
    except ValueError, IOError, OSError:
      if query.len == 0: lines.add(id & ": unreadable")
      continue
    if h.turns.len == 0:
      continue
    if queryLower.len == 0:
      let snip = buildSnippet(h.turns[0].prompt, "")
      lines.add(id & ": " & snip)
    else:
      block matchTurn:
        for turn in h.turns:
          var snip = buildSnippet(turn.prompt, queryLower)
          if snip.len == 0:
            snip = buildSnippet(turn.answer, queryLower)
          if snip.len > 0:
            lines.add(id & ": " & snip)
            break matchTurn
  result = lines.join("\n")
