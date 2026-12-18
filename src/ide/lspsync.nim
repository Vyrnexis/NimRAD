## Capability negotiation and minimal UTF-8-safe, UTF-16-positioned incremental
## `textDocument/didChange` computation for `lspclient`.
##
## No UI, no threads and no process handling: pure protocol/data helpers that
## can be unit-tested and benchmarked directly.

import std/json
import ./lspproto

type
  LspSyncKind* = enum
    lskNone = 0        ## TextDocumentSyncKind.None (0): do not send didChange
    lskFull = 1        ## TextDocumentSyncKind.Full (1): send full document text
    lskIncremental = 2 ## TextDocumentSyncKind.Incremental (2): send range delta

  LspSyncCaps* = object
    openClose*: bool   ## whether didOpen / didClose notifications should be sent
    change*: LspSyncKind
    save*: bool        ## whether didSave notifications should be sent
    saveIncludeText*: bool ## whether didSave should include document text

  LspPos* = object
    line*: int         ## 0-based line index
    character*: int    ## 0-based UTF-16 code unit column

  LspRange* = object
    startPos*: LspPos
    endPos*: LspPos

  LspIncrementalChange* = object
    range*: LspRange
    text*: string

proc defaultSyncCaps*(): LspSyncCaps =
  ## Legacy-compatible default used before `initialize` completes or when a
  ## server omits `capabilities.textDocumentSync`.
  LspSyncCaps(openClose: true, change: lskFull, save: true, saveIncludeText: true)

proc parseSyncKindInt(v: int): LspSyncKind =
  case v
  of 0: lskNone
  of 1: lskFull
  of 2: lskIncremental
  else: lskFull

proc parseSyncCaps*(initResult: JsonNode): LspSyncCaps =
  ## Parses `ServerCapabilities.textDocumentSync` from an `initialize` result.
  ## Supports numeric `TextDocumentSyncKind` (`0`/`1`/`2`) and object
  ## `TextDocumentSyncOptions` (`{openClose, change, save, ...}`). Missing or
  ## null `capabilities`/`textDocumentSync` falls back to full sync for legacy
  ## server compatibility; an object that omits `change`, `openClose`, or `save`
  ## defaults them to `lskNone` / `false` per the LSP specification.
  result = defaultSyncCaps()
  if initResult == nil or initResult.kind != JObject: return
  let caps = initResult{"capabilities"}
  if caps == nil or caps.kind != JObject: return
  let sync = caps{"textDocumentSync"}
  if sync == nil or sync.kind == JNull: return
  case sync.kind
  of JInt:
    let kind = parseSyncKindInt(sync.getInt)
    let active = kind != lskNone
    result = LspSyncCaps(openClose: active, change: kind,
                         save: active, saveIncludeText: active)
  of JObject:
    let changeNode = sync{"change"}
    let kind =
      if changeNode == nil or changeNode.kind == JNull: lskNone
      elif changeNode.kind == JInt: parseSyncKindInt(changeNode.getInt)
      else: lskFull
    let openCloseNode = sync{"openClose"}
    let openClose = openCloseNode != nil and openCloseNode.kind == JBool and openCloseNode.getBool
    let saveNode = sync{"save"}
    var save = false
    var saveIncludeText = false
    if saveNode != nil:
      case saveNode.kind
      of JBool:
        save = saveNode.getBool
      of JObject:
        save = true
        let incNode = saveNode{"includeText"}
        saveIncludeText = incNode != nil and incNode.kind == JBool and incNode.getBool
      else: discard
    result = LspSyncCaps(openClose: openClose, change: kind,
                         save: save, saveIncludeText: saveIncludeText)
  else:
    result = defaultSyncCaps()

proc isUtf8Cont(c: char): bool {.inline.} =
  (ord(c) and 0xC0) == 0x80

proc utf8SeqLen(s: string, i, stop: int): int {.inline.} =
  ## Byte length of the UTF-8 sequence at `i` within `s[0 ..< stop]`.
  ## Invalid or truncated sequences advance by 1 byte so scanning never
  ## overshoots `stop` or consumes a following ASCII byte.
  let b = ord(s[i])
  if b < 0x80: return 1
  let expected =
    if b >= 0xC2 and b <= 0xDF: 2
    elif b >= 0xE0 and b <= 0xEF: 3
    elif b >= 0xF0 and b <= 0xF4: 4
    else: return 1
  if i + expected > stop: return 1
  for k in 1 ..< expected:
    if not isUtf8Cont(s[i + k]): return 1
  expected

proc utf16LenSlice(s: string, first, stop: int): int =
  ## Number of UTF-16 code units in `s[first ..< stop]`.
  var i = first
  while i < stop:
    let b = ord(s[i])
    if b < 0x80:
      inc i
      inc result
    else:
      let n = utf8SeqLen(s, i, stop)
      i += n
      result += (if n == 4: 2 else: 1)

proc computeIncrementalChange*(oldText, newText: string): LspIncrementalChange =
  ## Computes one minimal UTF-8-safe replacement range transforming `oldText`
  ## into `newText`, using 0-based lines and UTF-16 code unit columns while
  ## preserving `\r\n` line terminator boundaries.
  let minLen = min(oldText.len, newText.len)
  var prefix = 0
  while prefix < minLen and oldText[prefix] == newText[prefix]:
    inc prefix

  if prefix == oldText.len and prefix == newText.len:
    return LspIncrementalChange(
      range: LspRange(startPos: LspPos(line: 0, character: 0),
                      endPos: LspPos(line: 0, character: 0)),
      text: "")

  # Back up `prefix` so it never splits a multi-byte UTF-8 sequence or CRLF.
  while prefix > 0:
    let splitUtf8 =
      (prefix < oldText.len and isUtf8Cont(oldText[prefix])) or
      (prefix < newText.len and isUtf8Cont(newText[prefix]))
    let splitCrlf =
      oldText[prefix - 1] == '\r' and
      ((prefix < oldText.len and oldText[prefix] == '\n') or
       (prefix < newText.len and newText[prefix] == '\n'))
    if splitUtf8 or splitCrlf:
      dec prefix
    else:
      break

  # Find longest common suffix without overlapping `prefix`.
  var oldEnd = oldText.len
  var newEnd = newText.len
  while oldEnd > prefix and newEnd > prefix and
        oldText[oldEnd - 1] == newText[newEnd - 1]:
    dec oldEnd
    dec newEnd

  # Advance `oldEnd`/`newEnd` together so the suffix never starts inside a
  # multi-byte UTF-8 sequence or between `\r` and `\n`.
  while oldEnd < oldText.len and newEnd < newText.len:
    let splitUtf8 = isUtf8Cont(oldText[oldEnd])
    let splitCrlf =
      oldText[oldEnd] == '\n' and
      ((oldEnd > 0 and oldText[oldEnd - 1] == '\r') or
       (newEnd > 0 and newText[newEnd - 1] == '\r'))
    if splitUtf8 or splitCrlf:
      inc oldEnd
      inc newEnd
    else:
      break

  # Compute 0-based (line, UTF-16 col) for `prefix` in `oldText`.
  var line = 0
  var lineStart = 0
  var i = 0
  while i < prefix:
    let c = oldText[i]
    if c == '\n':
      inc line
      inc i
      lineStart = i
    elif c == '\r':
      inc line
      if i + 1 < prefix and oldText[i + 1] == '\n':
        i += 2
      else:
        inc i
      lineStart = i
    else:
      inc i
  let startPos = LspPos(line: line, character: utf16LenSlice(oldText, lineStart, prefix))

  # Compute 0-based (line, UTF-16 col) for `oldEnd` in `oldText`.
  var endPos = startPos
  if oldEnd > prefix:
    var breaks = 0
    var lastLineStart = -1
    var j = prefix
    while j < oldEnd:
      let c = oldText[j]
      if c == '\n':
        inc breaks
        inc j
        lastLineStart = j
      elif c == '\r':
        inc breaks
        if j + 1 < oldEnd and oldText[j + 1] == '\n':
          j += 2
        else:
          inc j
        lastLineStart = j
      else:
        inc j
    if breaks == 0:
      endPos = LspPos(line: startPos.line,
                      character: startPos.character + utf16LenSlice(oldText, prefix, oldEnd))
    else:
      endPos = LspPos(line: startPos.line + breaks,
                      character: utf16LenSlice(oldText, lastLineStart, oldEnd))

  LspIncrementalChange(
    range: LspRange(startPos: startPos, endPos: endPos),
    text: newText[prefix ..< newEnd])

proc makeFullChangeParams*(file: string, version: int, text: string): JsonNode =
  ## Builds a full-document `textDocument/didChange` parameter object.
  %*{"textDocument": {"uri": pathToUri(file), "version": version},
     "contentChanges": [{"text": text}]}

proc makeIncrementalChangeParams*(file: string, version: int,
                                  change: LspIncrementalChange): JsonNode =
  ## Builds an incremental `textDocument/didChange` parameter object.
  %*{"textDocument": {"uri": pathToUri(file), "version": version},
     "contentChanges": [{
       "range": {
         "start": {"line": change.range.startPos.line,
                   "character": change.range.startPos.character},
         "end": {"line": change.range.endPos.line,
                 "character": change.range.endPos.character}
       },
       "text": change.text
     }]}

proc makeDidChangeParams*(file: string, version: int, oldText, newText: string,
                          kind: LspSyncKind): JsonNode =
  ## Builds `textDocument/didChange` params according to `kind`.
  ## Returns `nil` when `kind == lskNone`.
  case kind
  of lskNone: nil
  of lskFull: makeFullChangeParams(file, version, newText)
  of lskIncremental:
    makeIncrementalChangeParams(file, version, computeIncrementalChange(oldText, newText))
