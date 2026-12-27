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
##   written (atomically) after them. The payloads of the copy before stay
##   (they go with the next copy, and only once the folder is synced), so a
##   crash at any moment, or a folder update the system lost, leaves a
##   complete copy;
## * `<session>.<unit>.adopted`: the copy was restored into a window whose
##   own copy could not be written yet: that window answers for it;
## * `<old key>.former`: the project had that key before a Save Project As;
##   the copies kept under it are the project's (`projectDirs`).
##
## `<base>` is the folder of the settings file and the project key is the
## SHA-1 of the canonical path of the project's `.nimproj`.
## Nothing is written into the project. A save, a discard, a clean close and a
## normal quit delete the session's copies, so a copy of a session that is no
## longer running means the IDE stopped unexpectedly; `listRecovery` finds it
## when the project is opened again.

import std/[json, os, strutils, times, sets, sysrand, math, tables]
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
    relPath*: string      ## normalized relative path for folder editors ("" for manifest units)
    isFolder*: bool       ## true for folder-backed workspace units (collision-resistant storage ID)
    gen*: int             ## the generation of the payloads
    nimFile*: string      ## the unit's `.nim`
    formFile*: string     ## its form file ("" for a plain unit)
    time*: float          ## when the copy was written (seconds since the epoch, UTC)
    code*, form*: Payload ## the code and the form text, when they were copied
    nimDisk*, formDisk*: DiskState
    dir*: string          ## the folder it was found in (`listRecovery`; not written)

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

const
  MaxUnitLen* = 200          ## longer manifest unit names get no recovery copy (file name limits)
  MaxStorageIdLen* = 60      ## maximum length of a hashed storage identifier: with the settings
                             ## folder, two keys and a temporary name, a path must stay below the
                             ## 260 characters Windows allows
  LegacyStorageIdLen = 120   ## what it was up to NimRAD 0.13; files with such names are still found
  MaxRelativePathLen* = 4096 ## maximum relative path stored for folder editors

proc storageId(unit: string, isFolder: bool, maxLen: int): string =
  ## See `storageUnitId`; `maxLen` limits the name of a folder unit.
  if not isFolder:
    return safeName(unit)
  let norm = toPosixPath(unit)
  let hash = sha1Hex(norm)[0 ..< 16]
  let maxSlug = maxLen - 17   # "-" + 16 hex chars
  var slug = safeName(norm)
  if slug.len > maxSlug:
    slug.setLen(maxSlug)
  result = slug & "-" & hash

proc storageUnitId*(unit: string, isFolder = false): string =
  ## Stable, bounded, filesystem-safe identifier for recovery manifests,
  ## payload filenames, adopted marks, and local-history directories.
  ##
  ## For manifest projects (`isFolder = false`), returns `safeName(unit)`
  ## verbatim for 100% backward compatibility.
  ##
  ## For folder projects (`isFolder = true`), returns
  ## `<safe-slug>-<16-hex-sha1>` derived from the normalized POSIX path
  ## so distinct paths like `src/a.nim` and `src_a.nim` never collide and
  ## long relative paths (>200 chars) stay bounded and filesystem-safe.
  storageId(unit, isFolder, MaxStorageIdLen)

proc legacyStorageUnitId*(unit: string, isFolder = false): string =
  ## The longer name NimRAD 0.13 gave the same unit; equal to `storageUnitId`
  ## unless the path is long.
  storageId(unit, isFolder, LegacyStorageIdLen)

proc storageUnit*(m: RecoveryManifest): string =
  ## The key used to derive on-disk recovery storage names for `m`.
  if m.isFolder and m.relPath.len > 0: m.relPath else: m.unit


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

const
  ManifestVersion = 2
  MaxMarkerBytes = 64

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

proc processToken*(pid: int): string =
  ## Tells a process from a later one with the same id: its start time, where
  ## the system says it ("" elsewhere).
  when defined(linux):
    try:
      let s = readFile("/proc/" & $pid & "/stat")
      let fields = s[s.rfind(')') + 2 .. ^1].splitWhitespace
      if fields.len > 19: return fields[19]
    except CatchableError: discard
  ""

func aliveByToken*(markerToken, nowToken: string): bool =
  ## A process that is there is the marker's unless both start times are
  ## known and differ: when either cannot be read (another system, no
  ## /proc), it counts as running, so its copies are never taken for a
  ## crashed session's (the cost: a copy of a crash whose process id was
  ## reused is offered only once that process is gone).
  markerToken.len == 0 or nowToken.len == 0 or markerToken == nowToken

proc processAlive*(pid: int, token: string): bool =
  ## Whether the process of a session marker still runs. When in doubt, yes.
  if pid <= 0 or pid > high(int32): return false
  when defined(posix):
    if posix.kill(Pid(pid), 0) != 0 and errno != EPERM: return false   # no such process
    aliveByToken(token, processToken(pid))
  elif defined(windows):
    const ErrorInvalidParameter = 87    # what OpenProcess says for a process id no one has
    let h = openProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, DWORD(pid))
    if h == 0: return getLastError() != ErrorInvalidParameter   # access denied: it is there
    var code: int32
    result = getExitCodeProcess(h, code) == 0 or code == STILL_ACTIVE
    discard closeHandle(h)
  else:
    true

proc sessionPath*(dir, session: string): string = dir / session & ".session"

proc startSession*(dir, session: string) =
  ## Marks `session` as running in this process (before its first copy).
  ## Raises when the marker cannot be written; the session is then not
  ## running (and has no copies).
  privateStore(dir, 2)
  let pid = getCurrentProcessId()
  writePrivateFile(sessionPath(dir, session), $pid & " " & processToken(pid) & "\n")
  liveSessions.incl session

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
  ## A marker that is not one (too long, not a process id) counts as a
  ## session that ended: its copies are offered, nothing is deleted for it.
  let marker = sessionPath(dir, session)
  var text: string
  try:
    if symlinkExists(marker) or getFileSize(marker) > MaxMarkerBytes: return false
    text = readFile(marker)
  except CatchableError: return false
  let parts = text.splitWhitespace
  if parts.len == 0 or parts.len > 2 or parts[0].len > 10: return false
  if not allCharsInSet(parts[0], Digits): return false
  var pid: BiggestInt
  try: pid = parseBiggestInt(parts[0])
  except ValueError: return false
  if pid <= 0 or pid > high(int32): return false    # what a process id can be
  if pid == getCurrentProcessId(): return false   # this process, but not one of its sessions
  processAlive(pid.int, if parts.len > 1: parts[1] else: "")

proc storedId(dir, session, unit: string, isFolder: bool): string =
  ## The name the copy of `unit` by `session` has in `dir`: the longer one of
  ## NimRAD 0.13 when its manifest is there. A session has one or the other.
  result = storageUnitId(unit, isFolder)
  let legacy = legacyStorageUnitId(unit, isFolder)
  if legacy != result and fileExists(dir / session & "." & legacy & ".json"):
    result = legacy

var liveAdopters: HashSet[string]   ## the windows of this process holding restored copies

proc adoptedPath*(dir, session, unit: string, isFolder = false): string =
  dir / session & "." & storedId(dir, session, unit, isFolder) & ".adopted"

proc markAdopted*(dir: string, session, unit, adopter: string, isFolder = false) =
  ## The copy of `unit` by `session` was restored into the window `adopter`
  ## (an id of the form of a session's), whose own copy of the text could not
  ## be written: the copy stays and is that window's, so another window
  ## neither offers nor discards it. Raises when the mark cannot be written.
  liveAdopters.incl adopter
  let pid = getCurrentProcessId()
  writePrivateFile(adoptedPath(dir, session, unit, isFolder),
                   adopter & " " & $pid & " " & processToken(pid) & "\n")

proc releaseAdopter*(adopter: string) =
  ## The window `adopter` no longer holds restored copies (its project closed).
  liveAdopters.excl adopter

proc adoptedBy*(dir, session, unit: string, isFolder = false): string =
  ## The window holding the copy of `unit` by `session`, while it runs ("" when
  ## none does).
  let path = adoptedPath(dir, session, unit, isFolder)
  var text: string
  try:
    if symlinkExists(path) or not fileExists(path) or getFileSize(path) > MaxMarkerBytes + 17:
      return ""
    text = readFile(path)
  except CatchableError: return ""
  let parts = text.splitWhitespace
  if parts.len notin 2 .. 3 or not isSessionId(parts[0]): return ""
  if parts[0] in liveAdopters: return parts[0]
  if parts[1].len > 10 or not allCharsInSet(parts[1], Digits): return ""
  let pid = try: parseInt(parts[1]) except ValueError: 0
  if pid == getCurrentProcessId(): return ""      # this process, but that window let go
  if processAlive(pid, if parts.len > 2: parts[2] else: ""): parts[0] else: ""

# ------------------------------------------------------------------ files

proc manifestPath*(dir, session, unit: string, isFolder = false): string =
  dir / session & "." & storedId(dir, session, unit, isFolder) & ".json"

proc payloadName(session, id: string, gen: int, ext: string): string =
  ## `id`: the storage name of the unit.
  session & "." & id & "." & $gen & ext

proc `%`(d: DiskState): JsonNode =
  %*{"stamp": d.stamp, "size": d.size, "mtime": d.mtime, "sha1": d.sha1}

proc `%`(p: Payload): JsonNode =
  %*{"present": p.present, "file": p.file, "size": p.size, "sha1": p.sha1}

const
  MaxManifestBytes = 64 * 1024
  MaxTime = 32503680000.0   ## the year 3000: anything later is not a time

proc isSha1(s: string): bool = s.len == 40 and allCharsInSet(s, {'0'..'9', 'a'..'f'})

proc saneTime(t: float): bool = t.classify in {fcNormal, fcZero} and t >= 0 and t <= MaxTime

proc saneMtime(t: float): bool =
  ## A file's time may be before 1970, but it is a number of this world.
  t.classify in {fcNormal, fcZero, fcSubnormal} and abs(t) <= MaxTime

const
  MaxPathLen = 4096

proc strField(j: JsonNode, key: string, v: var string): bool =
  let n = j{key}
  if n == nil or n.kind != JString: return false
  v = n.str
  true

proc intField(j: JsonNode, key: string, v: var int64): bool =
  let n = j{key}
  if n == nil or n.kind != JInt: return false
  v = n.num
  true

proc floatField(j: JsonNode, key: string, v: var float): bool =
  let n = j{key}
  if n == nil: return false
  case n.kind
  of JFloat: v = n.fnum
  of JInt: v = n.num.float
  else: return false
  true

proc toDiskState(j: JsonNode, d: var DiskState): bool =
  j != nil and j.kind == JObject and strField(j, "stamp", d.stamp) and
    intField(j, "size", d.size) and floatField(j, "mtime", d.mtime) and
    strField(j, "sha1", d.sha1)

proc toPayload(j: JsonNode, p: var Payload): bool =
  if j == nil or j.kind != JObject: return false
  let pr = j{"present"}
  if pr == nil or pr.kind != JBool: return false
  p.present = pr.bval
  strField(j, "file", p.file) and intField(j, "size", p.size) and strField(j, "sha1", p.sha1)

proc toJson*(m: RecoveryManifest): JsonNode =
  result = %*{"version": ManifestVersion, "session": m.session, "unit": m.unit, "gen": m.gen,
     "nimFile": m.nimFile, "formFile": m.formFile, "time": m.time,
     "code": %m.code, "form": %m.form, "nimDisk": %m.nimDisk, "formDisk": %m.formDisk}
  if m.isFolder: result["isFolder"] = %true
  if m.relPath.len > 0: result["relPath"] = %m.relPath

proc checkDisk(d: DiskState): bool =
  d.stamp.len <= 64 and d.size >= 0 and saneMtime(d.mtime) and (d.sha1.len == 0 or isSha1(d.sha1))

proc validManifest*(m: RecoveryManifest): string =
  ## "" when `m` is a whole, consistent copy, else what is wrong. The writer
  ## checks a copy with it before publishing and the reader every manifest
  ## it reads, so nothing published is ever rejected: the session id, a unit
  ## name of at most `MaxUnitLen` (or relative path of at most
  ## `MaxRelativePathLen` for folder copies), a generation, absolute paths, a
  ## time that is a time, the payload names this session, unit and generation
  ## have (with a size and SHA-1), at least one text, and the disk states.
  if not isSessionId(m.session): return "not a session id"
  if m.isFolder:
    if m.unit.len == 0 or m.unit.len > MaxRelativePathLen:
      return "the unit path is too long for a recovery copy"
    if m.relPath.len > MaxRelativePathLen:
      return "the relative path is too long for a recovery copy"
    if '\0' in m.unit or '\0' in m.relPath:
      return "the unit path contains a NUL byte"
  else:
    if m.relPath.len > 0: return "relative path set on a non-folder copy"
    if m.unit.len == 0 or m.unit.len > MaxUnitLen: return "the unit name is too long for a recovery copy"
  if m.gen < 1 or m.gen > high(int32): return "not a generation"
  if m.nimFile.len == 0 or m.nimFile.len > MaxPathLen or not m.nimFile.isAbsolute:
    return "not a path of the unit"
  if m.formFile.len > MaxPathLen or (m.formFile.len > 0 and not m.formFile.isAbsolute):
    return "not a path of the form"
  if not saneTime(m.time): return "not a time"
  if not (m.code.present or m.form.present): return "no text"
  if m.form.present and m.formFile.len == 0: return "a form text without a form"
  let key = m.storageUnit
  for (p, ext) in [(m.code, ".nim"), (m.form, ".nif")]:
    if p.present:
      if p.file notin [payloadName(m.session, storageUnitId(key, m.isFolder), m.gen, ext),
                       payloadName(m.session, legacyStorageUnitId(key, m.isFolder), m.gen, ext)] or
         p.size < 0 or not isSha1(p.sha1):
        return "a text without its file"
    elif p.file.len > 0 or p.size != 0 or p.sha1.len > 0:
      return "a file of a text that is not there"
  if not (checkDisk(m.nimDisk) and checkDisk(m.formDisk)): return "not a state of a file"

proc parseManifest*(text: string, m: var RecoveryManifest): bool =
  ## False when `text` is not a manifest whose every field has its type and
  ## that `validManifest` accepts (a damaged or foreign file is skipped,
  ## never trusted).
  if text.len > MaxManifestBytes: return false
  try:
    let j = parseJson(text)
    if j.kind != JObject: return false
    let v = j{"version"}
    if v == nil or v.kind != JInt or v.num != ManifestVersion: return false
    m.isFolder = false
    m.relPath = ""
    if j.hasKey("isFolder"):
      if j["isFolder"].kind != JBool: return false
      m.isFolder = j["isFolder"].bval
    if j.hasKey("relPath"):
      if j["relPath"].kind != JString: return false
      m.relPath = j["relPath"].str
    var gen: int64
    if not (strField(j, "session", m.session) and strField(j, "unit", m.unit) and
            intField(j, "gen", gen) and strField(j, "nimFile", m.nimFile) and
            strField(j, "formFile", m.formFile) and floatField(j, "time", m.time) and
            toPayload(j{"code"}, m.code) and toPayload(j{"form"}, m.form) and
            toDiskState(j{"nimDisk"}, m.nimDisk) and toDiskState(j{"formDisk"}, m.formDisk)):
      return false
    if gen < 1 or gen > high(int32): return false
    m.gen = gen.int
    validManifest(m).len == 0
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

proc copyPrefix(name: string): string =
  ## `<session>.<unit>` of a manifest (`.json`) or payload (`.<gen>.nim|.nif`)
  ## name ("" for anything else).
  if name.endsWith(".json"): return name[0 ..< name.len - 5]
  if name.endsWith(".nim") or name.endsWith(".nif"):
    let stem = name[0 ..< name.len - 4]
    let dot = stem.rfind('.')
    if dot > 0 and stem[dot + 1 .. ^1].len > 0 and allCharsInSet(stem[dot + 1 .. ^1], Digits):
      return stem[0 ..< dot]

proc payloadGen(name, prefix: string): int =
  ## The generation of `name` when it is a payload of the copy `prefix`, else 0.
  if name.endsWith(".json") or copyPrefix(name) != prefix: return 0
  let digits = name[prefix.len + 1 ..< name.len - 4]
  if digits.len > 9: return 0
  try: parseInt(digits) except ValueError: 0

proc payloadsBelow(dir, prefix: string, gen: int): seq[string] =
  ## The payloads of the copy `prefix` in `dir` with a generation below `gen`.
  for kind, path in walkDir(dir):
    if kind != pcFile: continue
    let name = path.extractFilename
    let g = payloadGen(name, prefix)
    if g > 0 and g < gen: result.add name

proc writeRecovery*(dir: string, m: var RecoveryManifest, code, form: string): bool {.discardable.} =
  ## Publishes a new copy of `m.unit` for `m.session` (generation `m.gen`):
  ## the payloads first (new files), then the manifest (atomically). The copy
  ## it replaces stays as the older one; the ones before that go, once the
  ## folder is synced (`syncDir`: the new names are on disk, or the system
  ## cannot tell, and then the older copy is what a lost update falls back
  ## to). On an error nothing of the new copy stays and the copy before is
  ## still whole. Raises on a write error; false when the copy is written but
  ## the folder sync failed (it may not survive a power loss: what it was to
  ## replace must stay).
  privateStore(dir, 2)
  if m.isFolder and m.relPath.len == 0:
    m.relPath = toPosixPath(m.unit)
  let key = m.storageUnit
  let mp = manifestPath(dir, m.session, key, m.isFolder)
  var old: RecoveryManifest
  let hadOld = fileExists(mp) and readManifest(mp, old)
  for (p, text, ext) in [(addr m.code, code, ".nim"), (addr m.form, form, ".nif")]:
    if p[].present:
      p[].file = payloadName(m.session, storedId(dir, m.session, key, m.isFolder), m.gen, ext)
      p[].size = text.len
      p[].sha1 = sha1Hex(text)
    else:
      p[] = Payload()
  let why = validManifest(m)              # what the reader would reject is not published
  if why.len > 0: raise newException(IOError, "cannot copy " & m.unit & ": " & why)
  var written: seq[string]
  try:
    for (p, text) in [(m.code, code), (m.form, form)]:
      if p.present:
        writePrivateFile(dir / p.file, text)
        written.add p.file
    writePrivateFile(mp, $m.toJson & "\n")
  except CatchableError:
    for f in written: discard removeQuietly(dir / f)
    raise
  result = syncDir(dir)
  if result and hadOld:
    for f in payloadsBelow(dir, copyPrefix(mp.extractFilename), old.gen):
      discard removeQuietly(dir / f)

proc removeRecovery*(dir: string, m: RecoveryManifest): bool {.discardable.} =
  ## Deletes the copy `m` (its manifest first, then its payloads, the older
  ## copy's too, and its adopted mark); true when nothing of it is left. The
  ## folder goes too once it is empty.
  if not isStoreDir(dir, 2): return not dirExists(dir)
  let key = m.storageUnit
  let mp = manifestPath(dir, m.session, key, m.isFolder)
  let mark = adoptedPath(dir, m.session, key, m.isFolder)   # before the manifest, which tells its name, goes
  var cur: RecoveryManifest
  var files = m.payloadFiles
  if readManifest(mp, cur) and cur.session == m.session:
    for f in cur.payloadFiles:
      if f notin files: files.add f
  for f in payloadsBelow(dir, copyPrefix(mp.extractFilename), high(int32)):
    if f notin files: files.add f
  result = true
  discard removeQuietly(mp)
  if fileExists(mp): result = false
  for f in files:
    discard removeQuietly(dir / f)
    if fileExists(dir / f): result = false
  discard removeQuietly(mark)
  discard removeEmptyDir(dir)

proc removeSessionCopy*(dir, session, unit: string, isFolder = false): bool {.discardable.} =
  ## Deletes the copy of `unit` that `session` wrote (true when nothing of it is left).
  var m = RecoveryManifest(session: session, unit: unit, isFolder: isFolder)
  removeRecovery(dir, m)

proc listRecovery*(dir: string, all = false): seq[RecoveryManifest] =
  ## The copies in `dir` of sessions that are no longer running and that no
  ## running window holds (`markAdopted`; with `all`, every copy), oldest
  ## first; unreadable ones are skipped.
  if not isStoreDir(dir, 2): return
  for kind, path in walkDir(dir):
    if kind != pcFile or not path.endsWith(".json"): continue
    var m: RecoveryManifest
    if not readManifest(path, m): continue
    let key = m.storageUnit
    if manifestPath(dir, m.session, key, m.isFolder).extractFilename != path.extractFilename: continue
    if not all and (sessionAlive(dir, m.session) or adoptedBy(dir, m.session, key, m.isFolder).len > 0):
      continue
    m.dir = dir
    result.add m
  for i in 1 ..< result.len:
    var j = i
    while j > 0 and result[j - 1].time > result[j].time:
      swap(result[j - 1], result[j])
      dec j

const QuarantineDays* = 30   ## what the sweep cannot use is kept this long


proc readPayload*(dir: string, p: Payload, text: var string): string

proc copyWhole(dir: string, m: RecoveryManifest): bool =
  ## Every text of the copy `m` is in its file, as written.
  for p in [m.code, m.form]:
    if p.present:
      var text: string
      if readPayload(dir, p, text).len > 0: return false
  true

const TmpDays* = 1          ## a temporary file a crash left is deleted after this

proc sweepDeadSessions*(dir: string, now = getTime()): int =
  ## Tidies what sessions that are no longer running left besides their
  ## copies; a copy counts when `listRecovery` would read it (a manifest
  ## under its own name). Payloads of a generation older than the copy's,
  ## temporary files older than `TmpDays`, adopted marks of copies that are
  ## gone and markers of sessions with nothing left are deleted; an older
  ## generation only when the copy is whole (else the copy, with all it
  ## has, is put aside). Nothing
  ## else that may hold the only text of something is: a manifest that
  ## cannot be read, its payloads, and payloads of no copy or of a newer
  ## generation (one written, but not published, before a crash) go to
  ## `quarantine/`, where they are deleted `QuarantineDays` after they came.
  ## Gives how many files were deleted.
  if not isStoreDir(dir, 2): return
  var names: seq[string]
  for kind, path in walkDir(dir):
    if kind == pcFile: names.add path.extractFilename
  var alive: seq[(string, bool)]
  proc live(session: string): bool =
    for (s, l) in alive:
      if s == session: return l
    result = sessionAlive(dir, session)
    alive.add (session, result)
  proc ofDeadSession(name: string): bool =
    name.len > 17 and name[16] == '.' and isSessionId(name[0 ..< 16]) and not live(name[0 ..< 16])
  var published: Table[string, int]  # copy prefix -> its generation
  var keep: HashSet[string]           # the manifests and payloads of the copies
  for name in names:
    if not name.endsWith(".json") or not ofDeadSession(name): continue
    var m: RecoveryManifest
    if readManifest(dir / name, m) and
       manifestPath(dir, m.session, m.storageUnit, m.isFolder).extractFilename == name:
      let prefix = copyPrefix(name)
      # an older generation goes only when the copy is whole: else the
      # copy, and all it has, is put aside (the older text with it)
      var hasOlder = false
      for n in names:
        let g = payloadGen(n, prefix)
        if g > 0 and g < m.gen: hasOlder = true
      if hasOlder and not copyWhole(dir, m): continue
      published[prefix] = m.gen
      keep.incl name
      for f in m.payloadFiles: keep.incl f
  let tmpCutoff = now - initDuration(days = TmpDays)
  var quarantine: seq[string]
  for name in names:
    if not ofDeadSession(name) or name in keep: continue
    if name.endsWith(".tmp"):          # a write a crash cut short
      try:
        if getLastModificationTime(dir / name) < tmpCutoff and removeQuietly(dir / name): inc result
      except OSError: discard
      continue
    let prefix = copyPrefix(name)
    if prefix.len == 0: continue       # a marker, an adopted mark
    let g = payloadGen(name, prefix)
    if g > 0 and g < published.getOrDefault(prefix, 0):
      if removeQuietly(dir / name): inc result         # older than the copy
    else:
      quarantine.add name
  if quarantine.len > 0:
    try:
      let q = dir / "quarantine"
      privateDir q
      for name in quarantine:
        try:
          moveFile(dir / name, q / name)
          # aged from now: a file keeps the time it was written
          try: setLastModificationTime(q / name, now)
          except OSError: moveFile(q / name, dir / name)
        except OSError: discard
    except CatchableError: discard
  for name in names:                   # adopted marks of copies that are gone
    if name.endsWith(".adopted") and ofDeadSession(name) and
       not fileExists(dir / name[0 ..< name.len - 8] & ".json"):
      if removeQuietly(dir / name): inc result
  for name in names:                   # markers of sessions with nothing left
    if not name.endsWith(".session") or name.len != 24 or not isSessionId(name[0 ..< 16]): continue
    let session = name[0 ..< 16]
    if live(session): continue
    var left = false
    for kind, path in walkDir(dir):
      let n = path.extractFilename
      if kind == pcFile and n.startsWith(session & ".") and not n.endsWith(".session"): left = true
    if not left and removeQuietly(dir / name): inc result
  let q = dir / "quarantine"
  if isStoreDir(q, 3):
    let cutoff = now - initDuration(days = QuarantineDays)
    for kind, path in walkDir(q):
      if kind != pcFile: continue
      try:
        if getLastModificationTime(path) < cutoff and removeQuietly(path): inc result
      except OSError: discard
    discard removeEmptyDir(q)
  discard removeEmptyDir(dir)

# ------------------------------------------------------- Save Project As

type
  Former* = object
    ## The key a project had before a Save Project As (`<old key>.former` in
    ## the recovery folder of the new one).
    dir*: string             ## the recovery folder of that key
    key*: string
    oldName*, newName*: string ## the program unit's name then and after
    file*: string            ## the redirect itself

proc addFormer*(newDir, oldDir, oldName, newName: string) =
  ## The project of `oldDir` is the one of `newDir` now: the copies kept in
  ## `oldDir` (and written there by other windows still on the old name)
  ## stay where they are, and are the project's (`projectDirs`). Raises when
  ## it cannot be written.
  privateStore(newDir, 2)
  writePrivateFile(newDir / oldDir.extractFilename & ".former", oldName & "\n" & newName & "\n")

proc formers*(dir: string): seq[Former] =
  ## The keys the project of `dir` had before it (the last rename only).
  if not isStoreDir(dir, 2): return
  for kind, path in walkDir(dir):
    let name = path.extractFilename
    if kind != pcFile or not name.endsWith(".former"): continue
    let key = name[0 ..< name.len - 7]
    if key.len != 40 or not allCharsInSet(key, {'0'..'9', 'a'..'f'}): continue
    var text: string
    try:
      if symlinkExists(path) or getFileSize(path) > 2 * MaxUnitLen + 4: continue
      text = readFile(path)
    except CatchableError: continue
    let lines = text.splitLines
    if lines.len < 2 or lines[0].len == 0 or lines[1].len == 0: continue
    result.add Former(dir: dir.parentDir / key, key: key, oldName: lines[0],
                      newName: lines[1], file: path)

proc projectDirs*(dir: string): seq[string] =
  ## `dir` and the recovery folders of every key its project had before
  ## (through every Save Project As), each once, nearest first.
  result = @[dir]
  var i = 0
  while i < result.len and result.len < 64:
    for f in formers(result[i]):
      if f.dir notin result: result.add f.dir
    inc i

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
