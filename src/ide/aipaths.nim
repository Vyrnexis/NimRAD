## Project-scoped AI file policy, TOCTOU-resistant context reader, and
## common secret redaction. No shell execution or external dependencies.

when defined(nimradNoAi):
  {.error: "AI-free builds must not import aipaths".}

import std/[os, strutils]
import ./gitignore
when defined(posix):
  import std/posix

const
  MaxContextBytes* = 64 * 1024
  MaxIgnoreBytes = 64 * 1024
  MaxIgnoreRules = 1024
  MaxIgnorePatternLen = 512
  AiIgnoreName = ".aiignore"
  RedactedMarker = "[REDACTED]"
  RedactedKeyMarker = "[REDACTED PRIVATE KEY]"

when defined(posix):
  let
    oNoFollow {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint
    oDirectory {.importc: "O_DIRECTORY", header: "<fcntl.h>".}: cint
    oCloExec {.importc: "O_CLOEXEC", header: "<fcntl.h>".}: cint
    atSymlinkNoFollow {.importc: "AT_SYMLINK_NOFOLLOW", header: "<fcntl.h>".}: cint

  proc cOpenAt(dirfd: cint, pathname: cstring, flags: cint): cint {.
    importc: "openat", header: "<fcntl.h>", varargs.}
  proc cFstatAt(dirfd: cint, pathname: cstring, st: ptr Stat, flags: cint): cint {.
    importc: "fstatat", header: "<sys/stat.h>".}

type
  IgnoreScope = object
    valid: bool
    rules: IgnoreFile

  DirFrame = object
    fd: cint
    name: string
    scope: IgnoreScope

# ------------------------------------------------------------------ path text

func normalizeSeps(s: string): string =
  result = s.replace('\\', '/')

func isAbsPosix(p: string): bool =
  result = p.len > 0 and p[0] == '/'

func splitRawSegments(p: string): seq[string] =
  result = @[]
  var start = 0
  while start < p.len:
    while start < p.len and p[start] == '/':
      inc start
    if start >= p.len:
      break
    var stop = start
    while stop < p.len and p[stop] != '/':
      inc stop
    result.add(p[start..<stop])
    start = stop

func stripRootPrefix(pathNorm, rootNorm: string, tail: var seq[string]): bool =
  result = false
  tail = @[]
  if not isAbsPosix(pathNorm) or not isAbsPosix(rootNorm):
    return
  let rootSegs = splitRawSegments(rootNorm)
  let pathSegs = splitRawSegments(pathNorm)
  if pathSegs.len < rootSegs.len:
    return
  for i in 0..<rootSegs.len:
    if pathSegs[i] != rootSegs[i]:
      return
  for i in rootSegs.len..<pathSegs.len:
    tail.add(pathSegs[i])
  result = true

# ------------------------------------------------------- sensitive names/dirs

const
  SensitiveDirs = [
    ".git", ".hg", ".svn", ".ssh", ".gnupg", ".gpg",
    ".aws", ".azure", ".gcp", ".kube", ".docker", ".pki",
    ".password-store", ".secrets", ".terraform", ".env",
    ".vault-token", ".netrc"
  ]

  SensitiveExactFiles = [
    ".aiignore", ".env", ".envrc", ".npmrc", ".pypirc", ".netrc", ".git-credentials",
    ".pgpass", ".my.cnf", ".htpasswd", ".vault-token", ".dockercfg",
    ".boto", ".s3cfg", ".kubeconfig", "kubeconfig", "authorized_keys",
    "shadow", "gshadow", "master.key", "private.key", "privkey.pem",
    "server.key", "cookies.sqlite", "cookies.txt",
    "service-account.json", "service_account.json",
    "client_secret.json", "client_secrets.json",
    "client-secret.json", "client-secrets.json"
  ]

  SensitiveExts = [
    ".pem", ".key", ".p12", ".pfx", ".jks", ".keystore", ".kdbx",
    ".gpg", ".pgp", ".ppk", ".ovpn", ".tfstate", ".tfvars", ".env",
    ".der", ".p8", ".age", ".csr", ".netrc"
  ]

  SensitiveDataExts = [
    ".json", ".yaml", ".yml", ".toml", ".ini", ".cfg", ".conf",
    ".xml", ".txt", ".properties", ".env", ".hcl", ".bak"
  ]

  SensitiveDataBases = [
    "secret", "secrets", "credential", "credentials",
    "service-account", "service_account",
    "client-secret", "client_secret", "client-secrets", "client_secrets",
    "token", "tokens", "auth", "cookies"
  ]

  SshKeyPrefixes = [
    "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519", "id_xmss"
  ]

  BackupSuffixes = [
    ".bak", ".old", ".orig", ".tmp", ".swp", ".swo", ".backup"
  ]

func stripBackupSuffixes(lowerName: string): string =
  result = lowerName
  var changed = true
  while changed and result.len > 0:
    changed = false
    if result[^1] == '~':
      result.setLen(result.len - 1)
      changed = true
    else:
      for sfx in BackupSuffixes:
        if result.len > sfx.len and result.endsWith(sfx):
          result.setLen(result.len - sfx.len)
          changed = true
          break

func isSensitiveDir(name: string): bool =
  let low = name.toLowerAscii()
  result = low in SensitiveDirs

func isSensitiveKeyPrefix(low: string): bool =
  result = false
  for pfx in SshKeyPrefixes:
    if low == pfx:
      return true
    if low.len > pfx.len and low.startsWith(pfx) and
        low[pfx.len] in {'.', '_', '-'}:
      return true

func isSensitiveFile(name: string): bool =
  result = false
  let low = name.toLowerAscii()
  if low.len == 0:
    return true
  if low in SensitiveDirs:
    return true
  let base = stripBackupSuffixes(low)
  for candidate in [low, base]:
    if candidate.len == 0:
      return true
    if candidate in SensitiveExactFiles:
      return true
    if candidate.startsWith(".env.") or isSensitiveKeyPrefix(candidate):
      return true
    for ext in SensitiveExts:
      if candidate.endsWith(ext):
        return true
    if candidate.endsWith("_rsa") or candidate.endsWith("_ed25519") or
        candidate.endsWith("_ecdsa") or candidate.endsWith("_dsa"):
      return true
    for dataExt in SensitiveDataExts:
      if candidate.endsWith(dataExt):
        let stem = candidate[0 ..< candidate.len - dataExt.len]
        if stem in SensitiveDataBases or stem.endsWith(".secret") or
            stem.endsWith(".secrets") or stem.endsWith("_secret") or
            stem.endsWith("_secrets") or stem.endsWith("-secret") or
            stem.endsWith("-secrets"):
          return true

# --------------------------------------------------------- .aiignore globbing

func validateClassSpec(spec: string): bool =
  result = false
  if spec.len == 0:
    return
  var i = 0
  while i < spec.len:
    var lo = spec[i]
    if lo == '\\':
      if i + 1 >= spec.len:
        return
      lo = spec[i + 1]
      i += 2
    else:
      inc i
    if i + 1 < spec.len and spec[i] == '-':
      var hi = spec[i + 1]
      if hi == '\\':
        if i + 2 >= spec.len:
          return
        hi = spec[i + 2]
        i += 3
      else:
        i += 2
      if ord(lo) > ord(hi):
        return
  result = true

proc parseIgnoreContent(raw, dir: string): IgnoreScope =
  let content = if raw.startsWith("\xEF\xBB\xBF"): raw[3..^1] else: raw
  # The Git parser is deliberately forgiving. Reject malformed exclusions
  # before applying its matching semantics to a permission decision.
  result = IgnoreScope()
  if '\0' in content or "[[:" in content: return
  var count = 0
  for line in content.splitLines():
    if line.len == 0 or line[0] == '#': continue
    inc count
    if count > MaxIgnoreRules or line.len > MaxIgnorePatternLen or
        line.strip() in ["!", "/", "!/"]: return
    var i = 0
    while i < line.len:
      if line[i] == '\\':
        inc i
        if i == line.len: return
      elif line[i] == '[':
        inc i
        if i < line.len and line[i] in {'!', '^'}: inc i
        let start = i
        while i < line.len and line[i] != ']':
          if line[i] == '\\': inc i
          inc i
        if i >= line.len or not validateClassSpec(line[start..<i]): return
      inc i
  result = IgnoreScope(valid: true, rules: parseIgnore(content, dir))

proc relativeKey(stack: openArray[DirFrame], entry: string): string =
  result = ""
  for frame in stack:
    if frame.name.len > 0: result.add(frame.name & "/")
  result.add(entry)

proc isIgnoredByScopes(stack: openArray[DirFrame], entryName: string, isDir: bool): bool =
  var ignores: Ignores = @[]
  for frame in stack:
    if frame.scope.rules != nil: ignores.add(frame.scope.rules)
  result = ignores.len > 0 and ignores.isIgnored(relativeKey(stack, entryName), isDir)

# ------------------------------------------------------- POSIX safe traversal

when defined(posix):
  proc readFdBounded(fd: cint, maxBytes: int, data: var string,
      truncated: var bool): bool =
    result = false
    truncated = false
    data = ""
    let readCap = maxBytes + 1
    var buf = newString(readCap)
    var total = 0
    while total < readCap:
      let n = read(fd, addr buf[total], readCap - total)
      if n > 0:
        total += n
      elif n == 0:
        break
      elif errno == EINTR:
        discard
      else:
        return
    if total > maxBytes:
      truncated = true
      buf.setLen(maxBytes)
    else:
      buf.setLen(total)
    data = move buf
    result = true

  proc loadIgnoreFromDir(dirFd: cint, dir = ""): IgnoreScope =
    result = IgnoreScope(valid: false, rules: nil)
    let flags = O_RDONLY or oNoFollow or O_NONBLOCK or oCloExec
    let fd = cOpenAt(dirFd, AiIgnoreName.cstring, flags)
    if fd < 0:
      if errno == ENOENT:
        return IgnoreScope(valid: true, rules: nil)
      return
    defer:
      discard close(fd)
    var st = default(Stat)
    if fstat(fd, st) != 0 or not S_ISREG(st.st_mode):
      return
    var content = ""
    var truncated = false
    if not readFdBounded(fd, MaxIgnoreBytes, content, truncated) or truncated:
      return
    result = parseIgnoreContent(content, dir)

  proc resolveRootPathFromFd(rootFd: cint, fallbackRoot: string): string =
    result = ""
    when defined(linux):
      let linkPath = "/proc/self/fd/" & $rootFd
      var buf = newString(4096)
      let n = readlink(linkPath.cstring, buf.cstring, buf.len - 1)
      if n > 0:
        buf.setLen(n)
        if buf.len > 0 and buf[0] == '/':
          return buf
    var resolved = newString(4096)
    let p = realpath(fallbackRoot.cstring, resolved.cstring)
    if p != nil:
      result = $p

  proc closeStack(stack: var seq[DirFrame]) =
    for i in countdown(stack.high, 0):
      if stack[i].fd >= 0:
        discard close(stack[i].fd)
        stack[i].fd = -1
    stack.setLen(0)

  proc extractTail(rootFd: cint, rootNorm, pathNorm: string,
      tail: var seq[string]): bool =
    result = false
    tail = @[]
    if not isAbsPosix(pathNorm):
      tail = splitRawSegments(pathNorm)
      return tail.len > 0
    let canonRoot = resolveRootPathFromFd(rootFd, rootNorm)
    if canonRoot.len > 0 and stripRootPrefix(pathNorm, canonRoot, tail):
      return tail.len > 0
    let absRoot = normalizedPath(absolutePath(rootNorm)).normalizeSeps()
    if stripRootPrefix(pathNorm, absRoot, tail):
      return tail.len > 0

  proc openCheckedTarget(root, path: string, wantFile: bool,
      fileFd: var cint): bool =
    result = false
    fileFd = -1
    if root.len == 0 or path.len == 0 or '\0' in root or '\0' in path:
      return
    if '\\' in root or '\\' in path: return
    let rootNorm = normalizeSeps(root)
    let pathNorm = normalizeSeps(path)
    if wantFile and pathNorm.endsWith('/'):
      return
    let rootFd = open(rootNorm.cstring, O_RDONLY or oDirectory or oCloExec)
    if rootFd < 0:
      return
    var stack: seq[DirFrame] = @[DirFrame(fd: rootFd, name: "", scope: loadIgnoreFromDir(rootFd))]
    defer:
      closeStack(stack)
    if not stack[0].scope.valid:
      return
    var tail: seq[string] = @[]
    if not extractTail(rootFd, rootNorm, pathNorm, tail):
      return
    let lastRaw = tail[^1]
    if wantFile and (lastRaw == "." or lastRaw == ".."):
      return
    var inNonExisting = false
    var i = 0
    while i < tail.len:
      let seg = tail[i]
      let isLast = i == tail.len - 1
      if seg == ".":
        if isLast and stack.len <= 1:
          return
        inc i
      elif seg == "..":
        if inNonExisting or stack.len <= 1:
          return
        discard close(stack[^1].fd)
        stack.setLen(stack.len - 1)
        if isLast and stack.len <= 1:
          return
        inc i
      elif not isLast:
        if isSensitiveDir(seg):
          return
        if isIgnoredByScopes(stack, seg, isDir = true):
          return
        if not inNonExisting:
          let childFd = cOpenAt(stack[^1].fd, seg.cstring,
            O_RDONLY or oDirectory or oNoFollow or oCloExec)
          if childFd < 0:
            if errno == ENOENT:
              if wantFile:
                return
              inNonExisting = true
              stack.add(DirFrame(fd: -1, name: seg, scope: IgnoreScope(valid: true, rules: nil)))
            else:
              return
          else:
            let scope = loadIgnoreFromDir(childFd, relativeKey(stack, seg))
            if not scope.valid:
              discard close(childFd)
              return
            stack.add(DirFrame(fd: childFd, name: seg, scope: scope))
        else:
          stack.add(DirFrame(fd: -1, name: seg, scope: IgnoreScope(valid: true, rules: nil)))
        inc i
      else:
        if isSensitiveFile(seg):
          return
        if inNonExisting:
          if wantFile:
            return
          if isIgnoredByScopes(stack, seg, isDir = false):
            return
          return true
        let curFd = stack[^1].fd
        var st = default(Stat)
        if cFstatAt(curFd, seg.cstring, addr st, atSymlinkNoFollow) != 0:
          if errno == ENOENT and not wantFile:
            if isIgnoredByScopes(stack, seg, isDir = false):
              return
            return true
          return
        if S_ISLNK(st.st_mode):
          return
        if S_ISDIR(st.st_mode):
          if wantFile:
            return
          if isIgnoredByScopes(stack, seg, isDir = true):
            return
          return true
        if not S_ISREG(st.st_mode) or st.st_nlink != 1:
          return
        if isIgnoredByScopes(stack, seg, isDir = false):
          return
        if not wantFile:
          return true
        let fd = cOpenAt(curFd, seg.cstring,
          O_RDONLY or oNoFollow or O_NONBLOCK or oCloExec)
        if fd < 0:
          return
        var st2 = default(Stat)
        if fstat(fd, st2) != 0 or not S_ISREG(st2.st_mode) or st2.st_nlink != 1:
          discard close(fd)
          return
        fileFd = fd
        return true
    result = false

proc allowedPath*(root, path: string): bool =
  ## Return true when `path` (absolute or relative to `root`) stays inside
  ## `root` without crossing symlinks, special files, sensitive names/dirs,
  ## or `.aiignore` rules. Allows nonexisting leaves (e.g. unsaved buffers).
  ## Fails closed on errors or malformed `.aiignore` files.
  result = false
  when defined(posix):
    try:
      var unusedFd: cint = -1
      result = openCheckedTarget(root, path, wantFile = false, unusedFd)
    except OSError, ValueError:
      result = false

proc readContextFile*(root, path: string, empty = ""): string =
  ## Read up to `MaxContextBytes` (64 KiB) from an allowed regular file inside
  ## `root`. Returns `""` on any denial, error, symlink, special file, or
  ## non-regular target. Uses descriptor-relative `openat` + `O_NOFOLLOW` on
  ## POSIX to prevent symlink escapes and TOCTOU swaps.
  result = ""
  when defined(posix):
    try:
      var fd: cint = -1
      if not openCheckedTarget(root, path, wantFile = true, fd):
        return ""
      defer:
        discard close(fd)
      var data = ""
      var truncated = false
      if readFdBounded(fd, MaxContextBytes, data, truncated):
        if data.len == 0: return empty
        if truncated:
          var i = data.high
          while i > 0 and (ord(data[i]) and 0xc0) == 0x80: dec i
          let first = ord(data[i])
          let width = if first >= 240: 4 elif first >= 224: 3 elif first >= 192: 2 else: 1
          if data.len - i < width: data.setLen(i)
        result = move data
    except OSError, ValueError:
      result = ""

# ----------------------------------------------------------- secret redaction

func isIdentChar(c: char): bool =
  result = c in {'a'..'z', 'A'..'Z', '0'..'9', '_'}

func isTokenChar(c: char): bool =
  result = c in {'a'..'z', 'A'..'Z', '0'..'9', '_', '-', '.', '+', '/', '='}

func isKeyChar(c: char): bool =
  result = c in {'a'..'z', 'A'..'Z', '0'..'9', '_', '-'}

func isHorizSpace(c: char): bool =
  result = c in {' ', '\t'}

const
  SensitiveExactKeys = [
    "password", "passwd", "pwd", "passphrase", "secret",
    "clientsecret", "apisecret", "appsecret", "sharedsecret",
    "webhooksecret", "jwtsecret", "apikey", "accesstoken",
    "refreshtoken", "authtoken", "idtoken", "bearertoken",
    "sessiontoken", "csrftoken", "githubtoken", "gitlabtoken",
    "slacktoken", "npmtoken", "pypitoken", "hftoken",
    "openaikey", "anthropickey", "geminikey",
    "awssecretaccesskey", "awssessiontoken",
    "privatekey", "signingkey", "encryptionkey", "masterkey",
    "token", "authorization", "proxyauthorization",
    "xapikey", "xauthtoken", "cookie", "setcookie",
    "credentials", "connectionstring"
  ]

  SensitiveKeySuffixes = [
    "password", "passwd", "passphrase", "secret", "apikey",
    "apisecret", "secretkey", "privatekey", "signingkey",
    "encryptionkey", "accesstoken", "refreshtoken", "authtoken",
    "bearertoken", "sessiontoken", "idtoken", "apitoken",
    "secretaccesskey", "credentials", "connectionstring",
    "clientsecret"
  ]

  SafeTypeWords = [
    "string", "cstring", "int", "int8", "int16", "int32", "int64",
    "uint", "uint8", "uint16", "uint32", "uint64", "float", "float32",
    "float64", "bool", "char", "auto", "void", "any", "nil", "null",
    "true", "false", "none", "some", "seq", "table", "option", "object",
    "result", "self"
  ]

func isSensitiveKeyName(rawKey: string): bool =
  var compact = newStringOfCap(rawKey.len)
  for c in rawKey:
    if c notin {'_', '-'}:
      compact.add(toLowerAscii(c))
  if compact.len == 0:
    return false
  if compact in SensitiveExactKeys:
    return true
  for sfx in SensitiveKeySuffixes:
    if compact.len > sfx.len and compact.endsWith(sfx):
      return true
  result = false

func hasSuffixWord(rawKey, word: string): bool =
  ## True when `rawKey` ends with `word` (case-insensitive) at a word boundary
  ## (`_`, `-`, start of key, or camelCase uppercase boundary).
  if rawKey.len < word.len:
    return false
  let start = rawKey.len - word.len
  for j in 0..<word.len:
    if toLowerAscii(rawKey[start + j]) != word[j]:
      return false
  if start == 0:
    return true
  let prev = rawKey[start - 1]
  if prev in {'_', '-'}:
    return true
  result = rawKey[start] in {'A'..'Z'} and prev in {'a'..'z', '0'..'9'}

func isSoftSensitiveKeyName(rawKey: string): bool =
  ## Keys like `DISCORD_TOKEN`, `telegramToken`, `DB_PASS`, `dbPass` that should
  ## be redacted when assigned a string literal or as an uppercase env variable,
  ## without masking ordinary code like `nextToken = lexer.next`.
  result = hasSuffixWord(rawKey, "token") or hasSuffixWord(rawKey, "pass")

func redactPrivateKeys(text: string): string =
  result = newStringOfCap(text.len)
  var i = 0
  while i < text.len:
    let start = text.find("-----BEGIN ", i)
    if start < 0:
      result.add(text[i..^1])
      break
    let dashEnd = text.find("-----", start + 11)
    if dashEnd < 0:
      result.add(text[i..^1])
      break
    let label = text[(start + 11)..<dashEnd]
    if "PRIVATE KEY" notin label:
      result.add(text[i..<(dashEnd + 5)])
      i = dashEnd + 5
    else:
      result.add(text[i..<start])
      result.add(RedactedKeyMarker)
      let endMarker = text.find("-----END ", dashEnd + 5)
      if endMarker < 0:
        break
      let endDash = text.find("-----", endMarker + 9)
      if endDash < 0:
        break
      i = endDash + 5
      result.add(repeat('\n', text[start..<i].count('\n')))

func redactUrlCredentials(text: string): string =
  result = newStringOfCap(text.len)
  var i = 0
  while i < text.len:
    let sep = text.find("://", i)
    if sep < 0:
      result.add(text[i..^1])
      break
    let authorityStart = sep + 3
    var authorityEnd = authorityStart
    while authorityEnd < text.len and
        text[authorityEnd] notin {'/', '?', '#', ' ', '\t', '\r', '\n', '"', '\''}:
      inc authorityEnd
    # The last "@" ends the user information: a password may hold one itself.
    var atPos = authorityEnd - 1
    while atPos >= authorityStart and text[atPos] != '@': dec atPos
    var colonPos = -1
    for j in authorityStart..<atPos:
      if text[j] == ':':
        colonPos = j
        break
    if colonPos >= authorityStart and atPos > colonPos + 1:
      result.add(text[i..colonPos])
      result.add(RedactedMarker)
      result.add(text[atPos..<authorityEnd])
      i = authorityEnd
    elif atPos > authorityStart:
      let userinfo = text[authorityStart..<atPos]
      if userinfo != RedactedMarker and userinfo.len >= 8:
        result.add(text[i..<authorityStart])
        result.add(RedactedMarker)
        result.add(text[atPos..<authorityEnd])
        i = authorityEnd
      else:
        result.add(text[i..<authorityEnd])
        i = authorityEnd
    else:
      result.add(text[i..<authorityEnd])
      i = authorityEnd

func startsWithIgnoreCase(text: string, pos: int, needle: string): bool =
  if pos + needle.len > text.len:
    return false
  for j in 0..<needle.len:
    if toLowerAscii(text[pos + j]) != toLowerAscii(needle[j]):
      return false
  result = true

func redactBearerAndBasic(text: string): string =
  result = newStringOfCap(text.len)
  var i = 0
  while i < text.len:
    if (i == 0 or not isIdentChar(text[i - 1])) and
        (startsWithIgnoreCase(text, i, "bearer ") or startsWithIgnoreCase(text, i, "basic ")):
      let isBearer = startsWithIgnoreCase(text, i, "bearer ")
      let schemeLen = if isBearer: 7 else: 6
      let valStart = i + schemeLen
      var valEnd = valStart
      while valEnd < text.len and isHorizSpace(text[valEnd]):
        inc valEnd
      let tokStart = valEnd
      while valEnd < text.len and isTokenChar(text[valEnd]):
        inc valEnd
      let tok = text[tokStart..<valEnd]
      let minLen = if isBearer: 12 else: 8
      if tok.len >= minLen and tok != RedactedMarker:
        result.add(text[i..<tokStart])
        result.add(RedactedMarker)
        i = valEnd
        continue
    result.add(text[i])
    inc i

func startsAt(text: string, pos: int, needle: string): bool =
  if pos + needle.len > text.len:
    return false
  for j in 0..<needle.len:
    if text[pos + j] != needle[j]:
      return false
  result = true

func isAuthSchemeRedacted(text: string, sep: char, lowVal: string, vEnd: int): bool =
  result = false
  if sep != ':' or (lowVal != "bearer" and lowVal != "basic"):
    return
  var q = vEnd
  while q < text.len and isHorizSpace(text[q]):
    inc q
  result = q > vEnd and startsAt(text, q, RedactedMarker)

func isAlreadyRedactedAt(text: string, pos: int): bool =
  result = startsAt(text, pos, RedactedMarker) or startsAt(text, pos, RedactedKeyMarker)

func isUpperEnvKey(rawKey: string): bool =
  var hasLetter = false
  for c in rawKey:
    if c in {'a'..'z'}:
      return false
    if c in {'A'..'Z'}:
      hasLetter = true
  result = hasLetter

func redactKeyValues(text: string): string =
  result = newStringOfCap(text.len)
  var i = 0
  while i < text.len:
    if i > 0 and isKeyChar(text[i - 1]):
      result.add(text[i])
      inc i
      continue
    var keyQuote = ""
    var keyStart = i
    if startsAt(text, i, "\\\""):
      keyQuote = "\\\""
      keyStart = i + 2
    elif text[i] in {'"', '\''}:
      keyQuote = $text[i]
      keyStart = i + 1
    var keyEnd = keyStart
    while keyEnd < text.len and isKeyChar(text[keyEnd]):
      inc keyEnd
    var afterKey = keyEnd
    if keyQuote.len > 0:
      if keyEnd == keyStart or not startsAt(text, keyEnd, keyQuote):
        result.add(text[i])
        inc i
        continue
      afterKey = keyEnd + keyQuote.len
    if keyEnd == keyStart:
      result.add(text[i])
      inc i
      continue
    let rawKey = text[keyStart..<keyEnd]
    let strictKey = isSensitiveKeyName(rawKey)
    let softKey = not strictKey and isSoftSensitiveKeyName(rawKey)
    if not strictKey and not softKey:
      result.add(text[i])
      inc i
      continue
    var p = afterKey
    if p < text.len and text[p] == '*': inc p
    while p < text.len and isHorizSpace(text[p]):
      inc p
    if p >= text.len or text[p] notin {'=', ':'}:
      result.add(text[i])
      inc i
      continue
    var sep = text[p]
    if sep == '=' and p + 1 < text.len and text[p + 1] == '=':
      result.add(text[i])
      inc i
      continue
    if sep == ':' and p + 1 < text.len and text[p + 1] == ':':
      result.add(text[i])
      inc i
      continue
    inc p
    while p < text.len and isHorizSpace(text[p]):
      inc p
    if p >= text.len or text[p] in {'\r', '\n'}:
      result.add(text[i])
      inc i
      continue
    if sep == ':':
      var j = p
      while j < text.len and text[j] in IdentChars: inc j
      while j < text.len and isHorizSpace(text[j]): inc j
      if j < text.len and text[j] == '=':
        sep = '='
        p = j + 1
        while p < text.len and isHorizSpace(text[p]): inc p
        if p >= text.len:
          result.add(text[i..^1])
          break
    # Nim raw and prefixed literals (r"…", fmt"…"): the value starts at the quote.
    var quoteAt = p
    while quoteAt < text.len and text[quoteAt] in IdentChars: inc quoteAt
    let prefixed = quoteAt > p and quoteAt < text.len and text[quoteAt] == '"'
    if prefixed: p = quoteAt
    if startsAt(text, p, "\\\""):
      var vEnd = p + 2
      var closed = false
      while vEnd < text.len and text[vEnd] notin {'\r', '\n'}:
        if startsAt(text, vEnd, "\\\""):
          closed = true
          break
        elif text[vEnd] == '\\' and vEnd + 1 < text.len:
          vEnd += 2
        else:
          inc vEnd
      if not closed:
        result.add(text[i..<(p + 2)] & RedactedMarker)
        i = vEnd
        continue
      if vEnd > p + 2:
        let val = text[(p + 2)..<vEnd]
        if val != RedactedMarker and val != RedactedKeyMarker:
          result.add(text[i..<(p + 2)])
          result.add(RedactedMarker)
          result.add("\\\"")
          i = vEnd + 2
          continue
      result.add(text[i])
      inc i
      continue
    let triple = repeat('"', 3)
    if startsAt(text, p, triple):
      let stop = text.find(triple, p + 3)
      result.add(text[i..<p + 3] & RedactedMarker)
      if stop < 0: break
      result.add(repeat('\n', text[p..<stop].count('\n')) & triple)
      i = stop + 3
      continue
    if text[p] in {'"', '\''}:
      let q = text[p]
      var vEnd = p + 1
      var closed = false
      while vEnd < text.len and text[vEnd] notin {'\r', '\n'}:
        if text[vEnd] == '\\' and vEnd + 1 < text.len and not prefixed:
          vEnd += 2
        elif prefixed and text[vEnd] == q and vEnd + 1 < text.len and text[vEnd + 1] == q:
          vEnd += 2  # A doubled quote stands for one in a raw literal.
        elif text[vEnd] == q:
          closed = true
          break
        else:
          inc vEnd
      if not closed:
        result.add(text[i..p] & RedactedMarker)
        i = vEnd
        continue
      if vEnd > p + 1:
        let val = text[(p + 1)..<vEnd]
        if val != RedactedMarker and val != RedactedKeyMarker:
          result.add(text[i..p])
          result.add(RedactedMarker)
          result.add(q)
          i = vEnd + 1
          continue
      result.add(text[i])
      inc i
    else:
      var vEnd = p
      while vEnd < text.len and
          text[vEnd] notin {' ', '\t', '\r', '\n', ',', ';', '(', ')', ']', '}', '#', '"', '\''}:
        inc vEnd
      let val = text[p..<vEnd]
      let lowVal = val.toLowerAscii()
      let isCall = vEnd < text.len and text[vEnd] == '(' and not isUpperEnvKey(rawKey)
      let isSafeType = sep == ':' and lowVal in SafeTypeWords
      let isAuthScheme = isAuthSchemeRedacted(text, sep, lowVal, vEnd)
      let isBoolOrNil = lowVal in ["true", "false", "nil", "null", "none"]
      let isAlready = isAlreadyRedactedAt(text, p)
      let isEnvRef = val.startsWith('$')
      let minLen = if isUpperEnvKey(rawKey): 1 elif sep == ':': 6 else: 4
      let softAllowed = not softKey or isUpperEnvKey(rawKey)
      if softAllowed and val.len >= minLen and not isCall and not isSafeType and
          not isAuthScheme and not isBoolOrNil and not isAlready and not isEnvRef:
        result.add(text[i..<p])
        result.add(RedactedMarker)
        i = vEnd
      else:
        result.add(text[i])
        inc i

type
  TokenPrefixRule = object
    prefix: string
    minTotalLen: int
    alnumOnly: bool
    allowDash: bool

const TokenPrefixes = [
  TokenPrefixRule(prefix: "sk-proj-", minTotalLen: 20, alnumOnly: false, allowDash: true),
  TokenPrefixRule(prefix: "sk-ant-", minTotalLen: 19, alnumOnly: false, allowDash: true),
  TokenPrefixRule(prefix: "sk_live_", minTotalLen: 24, alnumOnly: true, allowDash: false),
  TokenPrefixRule(prefix: "rk_live_", minTotalLen: 24, alnumOnly: true, allowDash: false),
  TokenPrefixRule(prefix: "sk_test_", minTotalLen: 24, alnumOnly: true, allowDash: false),
  TokenPrefixRule(prefix: "sk-", minTotalLen: 23, alnumOnly: false, allowDash: true),
  TokenPrefixRule(prefix: "AKIA", minTotalLen: 20, alnumOnly: true, allowDash: false),
  TokenPrefixRule(prefix: "ASIA", minTotalLen: 20, alnumOnly: true, allowDash: false),
  TokenPrefixRule(prefix: "ABIA", minTotalLen: 20, alnumOnly: true, allowDash: false),
  TokenPrefixRule(prefix: "ACCA", minTotalLen: 20, alnumOnly: true, allowDash: false),
  TokenPrefixRule(prefix: "github_pat_", minTotalLen: 31, alnumOnly: false, allowDash: false),
  TokenPrefixRule(prefix: "ghp_", minTotalLen: 24, alnumOnly: true, allowDash: false),
  TokenPrefixRule(prefix: "gho_", minTotalLen: 24, alnumOnly: true, allowDash: false),
  TokenPrefixRule(prefix: "ghu_", minTotalLen: 24, alnumOnly: true, allowDash: false),
  TokenPrefixRule(prefix: "ghs_", minTotalLen: 24, alnumOnly: true, allowDash: false),
  TokenPrefixRule(prefix: "ghr_", minTotalLen: 24, alnumOnly: true, allowDash: false),
  TokenPrefixRule(prefix: "glpat-", minTotalLen: 22, alnumOnly: false, allowDash: true),
  TokenPrefixRule(prefix: "AIza", minTotalLen: 34, alnumOnly: false, allowDash: true),
  TokenPrefixRule(prefix: "xoxb-", minTotalLen: 15, alnumOnly: false, allowDash: true),
  TokenPrefixRule(prefix: "xoxa-", minTotalLen: 15, alnumOnly: false, allowDash: true),
  TokenPrefixRule(prefix: "xoxp-", minTotalLen: 15, alnumOnly: false, allowDash: true),
  TokenPrefixRule(prefix: "xoxr-", minTotalLen: 15, alnumOnly: false, allowDash: true),
  TokenPrefixRule(prefix: "xoxs-", minTotalLen: 15, alnumOnly: false, allowDash: true),
  TokenPrefixRule(prefix: "xapp-", minTotalLen: 15, alnumOnly: false, allowDash: true),
  TokenPrefixRule(prefix: "hf_", minTotalLen: 23, alnumOnly: true, allowDash: false),
  TokenPrefixRule(prefix: "npm_", minTotalLen: 24, alnumOnly: true, allowDash: false),
  TokenPrefixRule(prefix: "pypi-", minTotalLen: 25, alnumOnly: false, allowDash: true)
]

func isBase64UrlChar(c: char): bool =
  result = c in {'a'..'z', 'A'..'Z', '0'..'9', '_', '-'}

func startsWithEyJ(text: string, pos: int): bool =
  result = pos + 2 < text.len and
    text[pos] == 'e' and text[pos + 1] == 'y' and text[pos + 2] == 'J'

func matchJwtAt(text: string, pos: int): int =
  result = 0
  if pos + 32 > text.len or not startsWithEyJ(text, pos):
    return
  var p = pos
  var segs = 0
  while segs < 3:
    let segStart = p
    while p < text.len and isBase64UrlChar(text[p]):
      inc p
    if p - segStart < 8:
      return 0
    if segs == 1 and not startsWithEyJ(text, segStart):
      return 0
    inc segs
    if segs < 3:
      if p >= text.len or text[p] != '.':
        return 0
      inc p
  result = p

func redactTokenPrefixes(text: string): string =
  result = newStringOfCap(text.len)
  var i = 0
  while i < text.len:
    let boundary = i == 0 or not isIdentChar(text[i - 1])
    if boundary:
      let jwtEnd = matchJwtAt(text, i)
      if jwtEnd > i:
        result.add(RedactedMarker)
        i = jwtEnd
        continue
      var matchedEnd = -1
      for rule in TokenPrefixes:
        if text.startsAt(i, rule.prefix):
          var p = i + rule.prefix.len
          while p < text.len:
            let c = text[p]
            let ok = if rule.alnumOnly:
                c in {'a'..'z', 'A'..'Z', '0'..'9'}
              elif rule.allowDash:
                c in {'a'..'z', 'A'..'Z', '0'..'9', '_', '-'}
              else:
                c in {'a'..'z', 'A'..'Z', '0'..'9', '_'}
            if not ok:
              break
            inc p
          if p - i >= rule.minTotalLen:
            matchedEnd = p
            break
      if matchedEnd > i:
        result.add(RedactedMarker)
        i = matchedEnd
        continue
    result.add(text[i])
    inc i

func redactContext*(text: string): string =
  ## Mask common secrets (private keys, URL credentials, Authorization tokens,
  ## sensitive key/value assignments, JWTs, and known API key prefixes).
  ## Redaction is best-effort and cannot detect every secret.
  if text.len == 0:
    return ""
  result = redactPrivateKeys(text)
  result = redactUrlCredentials(result)
  result = redactBearerAndBasic(result)
  result = redactKeyValues(result)
  result = redactTokenPrefixes(result)
