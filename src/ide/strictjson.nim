## Strict JSON for model replies. Duplicate keys, unpaired surrogates, NUL and
## trailing data are errors, so what was validated is exactly what was sent.

when defined(nimradNoAi):
  {.error: "AI-free builds must not import strictjson".}

import std/[math, sets, strutils]
from std/unicode import Rune, toUTF8

const MaxJsonDepth = 32

type
  JKind* = enum
    jkNull, jkBool, jkInt, jkFloat, jkString, jkArray, jkObject

  JVal* = ref object
    case kind*: JKind
    of jkNull:
      discard
    of jkBool:
      bVal*: bool
    of jkInt:
      iVal*: int64
    of jkFloat:
      fVal*: float64
    of jkString:
      sVal*: string
    of jkArray:
      elems*: seq[JVal]
    of jkObject:
      keys*: seq[string]
      vals*: seq[JVal]

func jIndex(o: JVal, key: string): int =
  result = -1
  if o == nil or o.kind != jkObject:
    return
  for i, k in o.keys:
    if k == key:
      return i

func jGet*(o: JVal, key: string): JVal =
  let idx = o.jIndex(key)
  if idx >= 0: o.vals[idx] else: nil

proc parseHex4(s: string, pos: var int): int =
  if pos + 4 > s.len:
    raise newException(ValueError, "Incomplete unicode escape")
  result = 0
  for _ in 0 ..< 4:
    let c = s[pos]
    inc pos
    result = result shl 4
    if c in '0'..'9': result = result or (ord(c) - ord('0'))
    elif c in 'a'..'f': result = result or (ord(c) - ord('a') + 10)
    elif c in 'A'..'F': result = result or (ord(c) - ord('A') + 10)
    else: raise newException(ValueError, "Invalid hex digit in unicode escape")

proc skipWs(s: string, pos: var int) =
  while pos < s.len and s[pos] in {' ', '\t', '\r', '\n'}:
    inc pos

proc parseJsonString(s: string, pos: var int): string =
  if pos >= s.len or s[pos] != '"':
    raise newException(ValueError, "Expected JSON string")
  inc pos
  result = ""
  while pos < s.len:
    let c = s[pos]
    inc pos
    if c == '"':
      return
    if ord(c) < 0x20:
      raise newException(ValueError, "Unescaped control character in JSON string")
    if c == '\\':
      if pos >= s.len:
        raise newException(ValueError, "Unterminated escape in JSON string")
      let esc = s[pos]
      inc pos
      case esc
      of '"': result.add('"')
      of '\\': result.add('\\')
      of '/': result.add('/')
      of 'b': result.add('\b')
      of 'f': result.add('\f')
      of 'n': result.add('\n')
      of 'r': result.add('\r')
      of 't': result.add('\t')
      of 'u':
        let code = parseHex4(s, pos)
        if code == 0:
          raise newException(ValueError, "NUL escape not allowed")
        elif code in 0xD800..0xDBFF:
          if pos + 2 > s.len or s[pos] != '\\' or s[pos + 1] != 'u':
            raise newException(ValueError, "Unpaired high surrogate")
          pos += 2
          let low = parseHex4(s, pos)
          if low notin 0xDC00..0xDFFF:
            raise newException(ValueError, "Invalid low surrogate")
          let cp = 0x10000 + ((code - 0xD800) shl 10) + (low - 0xDC00)
          result.add(toUTF8(Rune(cp)))
        elif code in 0xDC00..0xDFFF:
          raise newException(ValueError, "Unpaired low surrogate")
        else:
          result.add(toUTF8(Rune(code)))
      else:
        raise newException(ValueError, "Invalid escape sequence in JSON string")
    else:
      result.add(c)
  raise newException(ValueError, "Unterminated JSON string")

proc parseJsonNumber(s: string, pos: var int): JVal =
  let start = pos
  if pos < s.len and s[pos] == '-':
    inc pos
  if pos >= s.len:
    raise newException(ValueError, "Invalid JSON number")
  if s[pos] == '0':
    inc pos
    if pos < s.len and s[pos] in '0'..'9':
      raise newException(ValueError, "Leading zero not allowed in JSON number")
  elif s[pos] in '1'..'9':
    while pos < s.len and s[pos] in '0'..'9':
      inc pos
  else:
    raise newException(ValueError, "Invalid JSON number")
  var isFloat = false
  if pos < s.len and s[pos] == '.':
    isFloat = true
    inc pos
    if pos >= s.len or s[pos] notin '0'..'9':
      raise newException(ValueError, "Invalid fractional part in JSON number")
    while pos < s.len and s[pos] in '0'..'9':
      inc pos
  if pos < s.len and s[pos] in {'e', 'E'}:
    isFloat = true
    inc pos
    if pos < s.len and s[pos] in {'+', '-'}:
      inc pos
    if pos >= s.len or s[pos] notin '0'..'9':
      raise newException(ValueError, "Invalid exponent in JSON number")
    while pos < s.len and s[pos] in '0'..'9':
      inc pos
  let raw = s[start ..< pos]
  if isFloat:
    let f = try: parseFloat(raw)
            except ValueError:
              raise newException(ValueError, "Invalid floating-point number: " & raw)
    if classify(f) in {fcNaN, fcInf, fcNegInf}:
      raise newException(ValueError, "Non-finite number: " & raw)
    result = JVal(kind: jkFloat, fVal: f)
  else:
    let i = try: parseBiggestInt(raw)
            except ValueError:
              raise newException(ValueError, "Integer out of range: " & raw)
    result = JVal(kind: jkInt, iVal: i)

proc parseJsonValue(s: string, pos: var int, depth: int): JVal =
  if depth > MaxJsonDepth:
    raise newException(ValueError, "JSON exceeds maximum nesting depth")
  skipWs(s, pos)
  if pos >= s.len:
    raise newException(ValueError, "Unexpected end of JSON")
  case s[pos]
  of '{':
    inc pos
    skipWs(s, pos)
    var obj = JVal(kind: jkObject)
    var seen = initHashSet[string]()
    if pos < s.len and s[pos] == '}':
      inc pos
      return obj
    while true:
      let key = parseJsonString(s, pos)
      if seen.containsOrIncl(key):
        raise newException(ValueError, "Duplicate JSON key: " & key)
      skipWs(s, pos)
      if pos >= s.len or s[pos] != ':':
        raise newException(ValueError, "Expected ':' after JSON key: " & key)
      inc pos
      let val = parseJsonValue(s, pos, depth + 1)
      obj.keys.add(key)
      obj.vals.add(val)
      skipWs(s, pos)
      if pos >= s.len:
        raise newException(ValueError, "Unterminated JSON object")
      if s[pos] == ',':
        inc pos
        skipWs(s, pos)
      elif s[pos] == '}':
        inc pos
        break
      else:
        raise newException(ValueError, "Expected ',' or '}' in JSON object")
    result = obj
  of '[':
    inc pos
    skipWs(s, pos)
    var arr = JVal(kind: jkArray)
    if pos < s.len and s[pos] == ']':
      inc pos
      return arr
    while true:
      arr.elems.add(parseJsonValue(s, pos, depth + 1))
      skipWs(s, pos)
      if pos >= s.len:
        raise newException(ValueError, "Unterminated JSON array")
      if s[pos] == ',':
        inc pos
        skipWs(s, pos)
      elif s[pos] == ']':
        inc pos
        break
      else:
        raise newException(ValueError, "Expected ',' or ']' in JSON array")
    result = arr
  of '"':
    result = JVal(kind: jkString, sVal: parseJsonString(s, pos))
  of '-', '0'..'9':
    result = parseJsonNumber(s, pos)
  of 't':
    if s.continuesWith("true", pos):
      pos += 4
      result = JVal(kind: jkBool, bVal: true)
    else:
      raise newException(ValueError, "Invalid JSON literal")
  of 'f':
    if s.continuesWith("false", pos):
      pos += 5
      result = JVal(kind: jkBool, bVal: false)
    else:
      raise newException(ValueError, "Invalid JSON literal")
  of 'n':
    if s.continuesWith("null", pos):
      pos += 4
      result = JVal(kind: jkNull)
    else:
      raise newException(ValueError, "Invalid JSON literal")
  else:
    raise newException(ValueError, "Unexpected character JSON")

proc parseJson*(text: string): JVal =
  ## One complete value. The caller bounds the size and checks the encoding.
  var pos = 0
  result = parseJsonValue(text, pos, 0)
  skipWs(text, pos)
  if pos != text.len:
    raise newException(ValueError, "Trailing data after JSON")
