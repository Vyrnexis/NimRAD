## Recovery copies of unsaved work: the store, without any UI.
##
## An editor with unsaved changes writes its text now and then (see
## `recoverycmds`) to `<base>/recovery/<project key>/`. Every IDE window that
## has the project open is a *session* with its own id, and only touches its
## own files there (and the copies the user restored into it):
##
## * `<session>.session`: the process the session runs in (`SessionMarker`);
## * `<session>.<unit>.<gen>.nim` / `.nif`: the code / form text of one copy.
##   They are written once and never changed; every new copy of the unit gets
##   the next generation `<gen>`;
## * `<session>.<unit>.json`: the manifest (`RecoveryManifest`), naming the
##   payload files of the newest copy with their size and SHA-1. It is
##   written (atomically) after them, and the payloads of the copy before are
##   deleted only then, so a crash at any moment leaves a complete copy.
##
## `<base>` is the folder of the settings file and the project key is the
## SHA-1 of the canonical path of the project's `.nimproj`.
## Nothing is written into the project. A save, a discard, a clean close and a
## normal quit delete the session's copies, so a copy of a session that is no
## longer running means the IDE stopped unexpectedly; `listRecovery` finds it
## when the project is opened again.

import std/[json, os, strutils, times, sets, sysrand, math]
import ./[fileio, sha1hex]
when defined(posix): import std/posix
elif defined(windows): import std/winlean

const
  MaxHashBytes* = 1024 * 1024
    ## Larger files get no SHA-1 in the manifest (the size and time still
    ## tell). Hashing 1 MB takes about 5 ms, once per editing session.

type
  DiskState* = object
    ## A file on disk as it was when editing began.
    stamp*: string        ## `fileio.fileStamp` ("" = the file was not there)
    size*: int64
    mtime*: float         ## seconds since the epoch
    sha1*: string         ## of the content ("" = not computed)

  Payload* = object
    ## One text of a copy: its file (a bare name in the recovery folder) with
    ## the size and SHA-1 it was written with.
    present*: bool        ## part of the copy (its text may be empty)
    file*: string
    size*: int64
    sha1*: string

  RecoveryManifest* = object
    session*: string      ## the session that wrote it
    unit*: string         ## the unit's name (the project's name for the program file)
    gen*: int             ## the generation of the payloads
    nimFile*: string      ## the unit's `.nim`
    formFile*: string     ## its form file ("" for a plain unit)
    time*: float          ## when the copy was written (seconds since the epoch, UTC)
    code*, form*: Payload ## the code and the form text, when they were copied
    nimDisk*, formDisk*: DiskState

  DiskStatus* = enum
    dsUnchanged    ## the file is as it was when editing began
    dsChanged      ## someone changed (or made) the file since
    dsMissing      ## the file is gone

proc projectKey*(projectFile: string): string =
  ## The SHA-1 of the canonical path of the project's `.nimproj` (lower case
  ## where file names ignore case): two projects in one folder are two keys.
  let key = when defined(windows) or defined(macosx): canonicalPath(projectFile).toLowerAscii()
            else: canonicalPath(projectFile)
  sha1Hex(key)

proc recoveryDir*(base, projectFile: string): string =
  ## Where the recovery copies of the project `projectFile` go.
  base / "recovery" / projectKey(projectFile)

proc safeName*(unit: string): string =
  ## `unit` usable as a file name (unit names are identifiers; anything else
  ## becomes `_`).
  result = newStringOfCap(unit.len)
  for c in unit:
    result.add(if c in {'a'..'z', 'A'..'Z', '0'..'9', '_', '-', '.'}: c else: '_')
  if result.len == 0 or result[0] == '.': result = "_" & result


proc hashBounded(path: string): string =
  ## The SHA-1 of the file at `path`; "" when it is larger than
  ## `MaxHashBytes` (checked before it is read) or cannot be read.
  try:
    if symlinkExists(path) and not fileExists(path): return ""
    if getFileSize(path) > MaxHashBytes: return ""
    let data = readFile(path)
    if data.len > MaxHashBytes: return ""
    sha1Hex(data)
  except CatchableError: ""

proc diskState*(path: string, stamp = "", hash = true): DiskState =
  ## `path` as it is now. `stamp` (when given) is the stamp an editor read the
  ## file with: the content is hashed only while the file still has it, so the
  ## SHA-1 belongs to the text the editing started from.
  let now = fileStamp(path)
  result.stamp = if stamp.len > 0: stamp else: now
  if result.stamp.len == 0: return
  let bar = result.stamp.find('|')
  if bar > 0:
    try:
      result.size = parseBiggestInt(result.stamp[0 ..< bar])
      result.mtime = parseFloat(result.stamp[bar + 1 .. ^1])
    except ValueError: discard
  if hash and now == result.stamp and result.size <= MaxHashBytes:
    result.sha1 = hashBounded(path)

proc diskStatus*(saved: DiskState, path: string): DiskStatus =
  ## Whether the file at `path` is still what the editing started from. When
  ## the SHA-1 of then is known it decides (up to `MaxHashBytes`): a touched
  ## file with the same text is unchanged, a file replaced by another text of
  ## the same size and time is changed. Without it, the size and time do.
  let now = fileStamp(path)
  if now.len == 0: return (if saved.stamp.len == 0: dsUnchanged else: dsMissing)
  if saved.stamp.len == 0: return dsChanged
  if saved.sha1.len > 0:
    let h = hashBounded(path)
    if h.len > 0: return (if h == saved.sha1: dsUnchanged else: dsChanged)
  if now == saved.stamp: dsUnchanged else: dsChanged

const ManifestVersion = 2

proc hasCode*(m: RecoveryManifest): bool = m.code.present
proc hasForm*(m: RecoveryManifest): bool = m.form.present

# ------------------------------------------------------------------ sessions

proc newSessionId*(): string =
  ## 16 random hex digits.
  var b: array[8, byte]
  if not urandom(b):
    let t = epochTime()
    for i in 0 ..< 8: b[i] = byte((int64(t * 1e6) shr (i * 8)) and 0xFF) xor byte(getCurrentProcessId() and 0xFF)
  result = newStringOfCap(16)
  for x in b: result.add toHex(x.int, 2).toLowerAscii

proc isSessionId(s: string): bool =
  s.len == 16 and allCharsInSet(s, {'0'..'9', 'a'..'f'})

var liveSessions: HashSet[string]   ## the sessions of this process (UI thread)

proc processToken(pid: int): string =
  ## Tells a process from a later one with the same id: its start time, where
  ## the system says it ("" elsewhere).
  when defined(linux):
    try:
      let s = readFile("/proc/" & $pid & "/stat")
      let fields = s[s.rfind(')') + 2 .. ^1].splitWhitespace
      if fields.len > 19: return fields[19]
    except CatchableError: discard
  ""

proc processAlive(pid: int, token: string): bool =
  if pid <= 0: return false
  when defined(posix):
    if posix.kill(Pid(pid), 0) != 0 and errno != EPERM: return false
    token.len == 0 or processToken(pid) == token
  elif defined(windows):
    let h = openProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, DWORD(pid))
    if h == 0: return false
    var code: int32
    result = getExitCodeProcess(h, code) != 0 and code == STILL_ACTIVE
    discard closeHandle(h)
  else:
    true

proc sessionPath*(dir, session: string): string = dir / session & ".session"

proc startSession*(dir, session: string) =
  ## Marks `session` as running in this process (before its first copy).
  liveSessions.incl session
  privateStore(dir, 2)
  let pid = getCurrentProcessId()
  writePrivateFile(sessionPath(dir, session), $pid & " " & processToken(pid) & "\n")

proc endSession*(dir, session: string) =
  ## The session is over (its copies are gone or kept on purpose).
  liveSessions.excl session
  if session.len > 0 and dir.len > 0:
    if linkFree(dir, 2):
      try: removeFile sessionPath(dir, session)
      except OSError: discard

proc forgetSession*(session: string) =
  ## Tests: the session stops as if its process had died (its files stay).
  liveSessions.excl session

proc sessionAlive*(dir, session: string): bool =
  ## Whether the session that wrote copies in `dir` is still running: in this
  ## process, or in another one that is still there.
  if session in liveSessions: return true
  var text: string
  try:
    if symlinkExists(sessionPath(dir, session)): return false
    text = readFile(sessionPath(dir, session))
  except CatchableError: return false
  let parts = text.splitWhitespace
  if parts.len == 0: return false
  var pid: int
  try: pid = parseInt(parts[0])
  except ValueError: return false
  if pid == getCurrentProcessId(): return false   # this process, but not one of its sessions
  processAlive(pid, if parts.len > 1: parts[1] else: "")

# ------------------------------------------------------------------ files

proc manifestPath*(dir, session, unit: string): string =
  dir / session & "." & safeName(unit) & ".json"

proc payloadName(session, unit: string, gen: int, ext: string): string =
  session & "." & safeName(unit) & "." & $gen & ext

proc `%`(d: DiskState): JsonNode =
  %*{"stamp": d.stamp, "size": d.size, "mtime": d.mtime, "sha1": d.sha1}

proc `%`(p: Payload): JsonNode =
  %*{"present": p.present, "file": p.file, "size": p.size, "sha1": p.sha1}

const
  MaxManifestBytes = 64 * 1024
  MaxTime = 32503680000.0   ## the year 3000: anything later is not a time

proc isSha1(s: string): bool = s.len == 40 and allCharsInSet(s, {'0'..'9', 'a'..'f'})

proc saneTime(t: float): bool = t.classify in {fcNormal, fcZero} and t >= 0 and t <= MaxTime

proc strField(j: JsonNode, key: string, v: var string, maxLen = 4096): bool =
  let n = j{key}
  if n == nil or n.kind != JString or n.str.len > maxLen: return false
  v = n.str
  true

proc intField(j: JsonNode, key: string, v: var int64): bool =
  let n = j{key}
  if n == nil or n.kind != JInt or n.num < 0: return false
  v = n.num
  true

proc floatField(j: JsonNode, key: string, v: var float): bool =
  let n = j{key}
  if n == nil: return false
  case n.kind
  of JFloat: v = n.fnum
  of JInt: v = n.num.float
  else: return false
  saneTime(v)

proc toDiskState(j: JsonNode, d: var DiskState): bool =
  if j == nil or j.kind != JObject: return false
  if not (strField(j, "stamp", d.stamp, 64) and intField(j, "size", d.size) and
          floatField(j, "mtime", d.mtime) and strField(j, "sha1", d.sha1, 40)):
    return false
  d.sha1.len == 0 or isSha1(d.sha1)

proc toPayload(j: JsonNode, p: var Payload): bool =
  if j == nil or j.kind != JObject: return false
  let pr = j{"present"}
  if pr == nil or pr.kind != JBool: return false
  p.present = pr.bval
  strField(j, "file", p.file, 255) and intField(j, "size", p.size) and
    strField(j, "sha1", p.sha1, 40)

proc toJson*(m: RecoveryManifest): JsonNode =
  %*{"version": ManifestVersion, "session": m.session, "unit": m.unit, "gen": m.gen,
     "nimFile": m.nimFile, "formFile": m.formFile, "time": m.time,
     "code": %m.code, "form": %m.form, "nimDisk": %m.nimDisk, "formDisk": %m.formDisk}

proc parseManifest*(text: string, m: var RecoveryManifest): bool =
  ## False when `text` is not a whole, consistent manifest (a damaged or
  ## foreign file is skipped, never trusted): every field is there with its
  ## type, times are real times, the payload names are the ones this session,
  ## unit and generation have, and a copy holds at least one text.
  if text.len > MaxManifestBytes: return false
  try:
    let j = parseJson(text)
    if j.kind != JObject: return false
    let v = j{"version"}
    if v == nil or v.kind != JInt or v.num != ManifestVersion: return false
    var gen: int64
    if not (strField(j, "session", m.session, 16) and strField(j, "unit", m.unit, 200) and
            intField(j, "gen", gen) and strField(j, "nimFile", m.nimFile) and
            strField(j, "formFile", m.formFile) and floatField(j, "time", m.time) and
            toPayload(j{"code"}, m.code) and toPayload(j{"form"}, m.form) and
            toDiskState(j{"nimDisk"}, m.nimDisk) and toDiskState(j{"formDisk"}, m.formDisk)):
      return false
    if gen < 1 or gen > high(int32): return false
    m.gen = gen.int
    if not isSessionId(m.session) or m.unit.len == 0: return false
    if m.nimFile.len == 0 or not m.nimFile.isAbsolute: return false
    if m.formFile.len > 0 and not m.formFile.isAbsolute: return false
    if not (m.code.present or m.form.present): return false
    if m.form.present and m.formFile.len == 0: return false
    for (p, ext) in [(m.code, ".nim"), (m.form, ".nif")]:
      if p.present:
        if p.file != payloadName(m.session, m.unit, m.gen, ext) or not isSha1(p.sha1):
          return false
      elif p.file.len > 0 or p.size != 0 or p.sha1.len > 0:
        return false
    true
  except CatchableError:
    false

proc readManifest(path: string, m: var RecoveryManifest): bool =
  try:
    if symlinkExists(path) or getFileSize(path) > MaxManifestBytes: return false
    parseManifest(readFile(path), m)
  except CatchableError: false

proc payloadFiles(m: RecoveryManifest): seq[string] =
  for p in [m.code, m.form]:
    if p.present and p.file.len > 0: result.add p.file

proc removeQuietly(path: string): bool =
  try:
    if fileExists(path) or symlinkExists(path):
      removeFile path
      return true
  except OSError: discard

proc writeRecovery*(dir: string, m: var RecoveryManifest, code, form: string) =
  ## Publishes a new copy of `m.unit` for `m.session` (generation `m.gen`):
  ## the payloads first (new files), then the manifest (atomically), then the
  ## payloads of the copy it replaces go. On an error nothing of the new copy
  ## stays and the copy before is still whole. Raises on a write error.
  privateStore(dir, 2)
  let mp = manifestPath(dir, m.session, m.unit)
  var old: RecoveryManifest
  let hadOld = fileExists(mp) and readManifest(mp, old)
  var written: seq[string]
  try:
    for (p, text, ext) in [(addr m.code, code, ".nim"), (addr m.form, form, ".nif")]:
      if p[].present:
        p[].file = payloadName(m.session, m.unit, m.gen, ext)
        p[].size = text.len
        p[].sha1 = sha1Hex(text)
        writePrivateFile(dir / p[].file, text)
        written.add p[].file
      else:
        p[] = Payload()
    writePrivateFile(mp, $m.toJson & "\n")
  except CatchableError:
    for f in written: discard removeQuietly(dir / f)
    raise
  if hadOld:
    for f in old.payloadFiles:
      if f notin written: discard removeQuietly(dir / f)

proc removeRecovery*(dir: string, m: RecoveryManifest): bool {.discardable.} =
  ## Deletes the copy `m` (its manifest first, then its payloads); true when
  ## nothing of it is left. The folder goes too once it is empty.
  if not isStoreDir(dir, 2): return not dirExists(dir)
  let mp = manifestPath(dir, m.session, m.unit)
  var cur: RecoveryManifest
  var files = m.payloadFiles
  if readManifest(mp, cur) and cur.session == m.session:
    for f in cur.payloadFiles:
      if f notin files: files.add f
  result = true
  discard removeQuietly(mp)
  if fileExists(mp): result = false
  for f in files:
    discard removeQuietly(dir / f)
    if fileExists(dir / f): result = false
  discard removeEmptyDir(dir)

proc removeSessionCopy*(dir, session, unit: string): bool {.discardable.} =
  ## Deletes the copy of `unit` that `session` wrote (true when nothing of it is left).
  var m = RecoveryManifest(session: session, unit: unit)
  removeRecovery(dir, m)

proc listRecovery*(dir: string, all = false): seq[RecoveryManifest] =
  ## The copies in `dir` of sessions that are no longer running (with `all`,
  ## of every session), oldest first; unreadable ones are skipped.
  if not isStoreDir(dir, 2): return
  for kind, path in walkDir(dir):
    if kind != pcFile or not path.endsWith(".json"): continue
    var m: RecoveryManifest
    if not readManifest(path, m): continue
    if manifestPath(dir, m.session, m.unit).extractFilename != path.extractFilename: continue
    if not all and sessionAlive(dir, m.session): continue
    result.add m
  for i in 1 ..< result.len:
    var j = i
    while j > 0 and result[j - 1].time > result[j].time:
      swap(result[j - 1], result[j])
      dec j

proc sweepDeadSessions*(dir: string): int =
  ## Deletes what sessions that are no longer running left besides their
  ## copies: their markers, and payloads no manifest names (a copy cut short).
  if not isStoreDir(dir, 2): return
  var keep: HashSet[string]
  var files: seq[string]
  for kind, path in walkDir(dir):
    if kind != pcFile: continue
    let name = path.extractFilename
    files.add name
    if name.endsWith(".json"):
      var m: RecoveryManifest
      if readManifest(path, m):
        for f in m.payloadFiles: keep.incl f
  var alive: seq[(string, bool)]
  for name in files:
    let dot = name.find('.')
    if dot != 16 or not isSessionId(name[0 ..< 16]): continue
    let session = name[0 ..< 16]
    var live = false
    var known = false
    for (s, l) in alive:
      if s == session:
        known = true
        live = l
    if not known:
      live = sessionAlive(dir, session)
      alive.add (session, live)
    if live or name.endsWith(".json") or name in keep: continue
    if name.endsWith(".session"):
      var hasCopies = false
      for f in files:
        if f.startsWith(session & ".") and f.endsWith(".json"): hasCopies = true
      if hasCopies: continue
    if removeQuietly(dir / name): inc result
  discard removeEmptyDir(dir)

proc readPayload*(dir: string, p: Payload, text: var string): string =
  ## Reads the text `p` of a copy into `text`, checking its size and SHA-1.
  ## Gives "" when it is whole, else what is wrong (`text` is then "").
  text = ""
  if not p.present: return "not part of the copy"
  if p.file.len == 0 or p.file.extractFilename != p.file: return "the copy names no file"
  let path = dir / p.file
  if symlinkExists(path) or not isStoreDir(dir, 2): return p.file & " is not a file of the recovery store"
  var data: string
  try: data = readFile(path)
  except CatchableError as e: return "cannot read " & p.file & ": " & e.msg
  if data.len != p.size or sha1Hex(data) != p.sha1:
    return p.file & " is damaged (not what was written)"
  text = data

proc recoveredCopyPath*(original: string, alsoExt = ""): string =
  ## `<name>.recovered<ext>` beside `original`; `.recovered2`, `.recovered3`...
  ## when that exists already (or, with `alsoExt`, the same name with that
  ## extension: the form file that goes with it).
  let (d, name, ext) = splitFile(original)
  proc taken(p: string): bool =
    fileExists(p) or symlinkExists(p) or dirExists(p) or
      (alsoExt.len > 0 and fileExists(p.changeFileExt(alsoExt)))
  result = d / name & ".recovered" & ext
  var n = 2
  while taken(result) and n < 1000:
    result = d / name & ".recovered" & $n & ext
    inc n

proc formatLocalTime*(t: float): string =
  ## `t` (seconds since the epoch) as local `yyyy-MM-dd HH:mm:ss` ("?" for a
  ## time that is none).
  if not saneTime(t): return "?"
  try: fromUnixFloat(t).local.format("yyyy-MM-dd HH:mm:ss")
  except CatchableError: "?"
