## Pure offline A5 native NIF design proposal engine.
##
## Parses, validates, and merges either a complete native `.nif` form proposal
## or structured incremental edits against registered `nimvcl` component
## metadata and the accompanying Nim unit source. Performs no filesystem I/O,
## no UI or live-editor access, and never executes or instantiates project code.

when defined(nimradNoAi):
  {.error: "AI-free builds must not import aidesignproposal".}

import std/[math, sets, strutils, tables]
from std/unicode import Rune, toUTF8, validateUtf8
import nimvcl
import nimvcl/controls/nimlexer
import nimvcl/dsl/[nfmsyntax, nifform, props, props_std]
import ./[codegen, nimsource, unitimports]

const
  MaxNifBytes* = 64 * 1024
  MaxCodeBytes* = 64 * 1024
  MaxReplyBytes* = 64 * 1024
  MaxEdits* = 64
  MaxComponents* = 512
  MaxPropsPerEdit* = 64
  MaxPropsPerNode* = 128
  MaxTotalProps* = 4096
  MaxListItems* = 256
  MaxStringBytes* = 4096
  MaxJsonDepth* = 32
  MaxTreeDepth* = 64
  MaxHandlersAdded* = 64

  StructuralPropNames = [
    "name", "ancestor", "frameSource", "override", "object", "inherited", "form"
  ]

  ReservedFormatWords = ["end", "object", "inherited", "true", "false"]

  NonNegativeFloatProps = [
    "width", "height",
    "margins.left", "margins.top", "margins.right", "margins.bottom",
    "padding.left", "padding.top", "padding.right", "padding.bottom",
    "constraints.minWidth", "constraints.minHeight",
    "constraints.maxWidth", "constraints.maxHeight"
  ]

  StrictNoChildClasses = [
    "RadioGroup", "CheckGroup", "FileNameEdit", "DirectoryEdit",
    "FloatSpinEdit", "DateEdit", "TimeEdit", "SearchEdit",
    "SpinEdit", "ComboBox", "ColorPicker", "FindBar"
  ]

  CollectionOnlyRules = [
    ("StatusPanel", @["StatusBar"]),
    ("ListColumn", @["ListView"]),
    ("TreeColumn", @["TreeView"]),
    ("MenuItem", @["MainMenu", "PopupMenu", "MenuItem"]),
    ("Action", @["ActionList"]),
    ("TabSheet", @["PageControl"])
  ]

  StrictCollectionParents = [
    ("StatusBar", "StatusPanel"),
    ("ListView", "ListColumn"),
    ("TreeView", "TreeColumn"),
    ("MainMenu", "MenuItem"),
    ("PopupMenu", "MenuItem"),
    ("MenuItem", "MenuItem"),
    ("ActionList", "Action"),
    ("PageControl", "TabSheet")
  ]

  CompositeKinds = {pkFont, pkSpacing, pkConstraints}

# ------------------------------------------------------------- strict JSON

type
  JKind = enum
    jkNull, jkBool, jkInt, jkFloat, jkString, jkArray, jkObject

  JVal = ref object
    case kind: JKind
    of jkNull:
      discard
    of jkBool:
      bVal: bool
    of jkInt:
      iVal: int64
    of jkFloat:
      fVal: float64
    of jkString:
      sVal: string
    of jkArray:
      elems: seq[JVal]
    of jkObject:
      keys: seq[string]
      vals: seq[JVal]

func jIndex(o: JVal, key: string): int =
  result = -1
  if o == nil or o.kind != jkObject:
    return
  for i, k in o.keys:
    if k == key:
      return i

func jGet(o: JVal, key: string): JVal =
  let idx = o.jIndex(key)
  if idx >= 0: o.vals[idx] else: nil

proc parseHex4(s: string, pos: var int): int =
  if pos + 4 > s.len:
    raise newException(ValueError, "Incomplete unicode escape in design reply")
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
    raise newException(ValueError, "Expected JSON string in design reply")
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
          raise newException(ValueError, "NUL escape not allowed in design reply")
        elif code in 0xD800..0xDBFF:
          if pos + 2 > s.len or s[pos] != '\\' or s[pos + 1] != 'u':
            raise newException(ValueError, "Unpaired high surrogate in design reply")
          pos += 2
          let low = parseHex4(s, pos)
          if low notin 0xDC00..0xDFFF:
            raise newException(ValueError, "Invalid low surrogate in design reply")
          let cp = 0x10000 + ((code - 0xD800) shl 10) + (low - 0xDC00)
          result.add(toUTF8(Rune(cp)))
        elif code in 0xDC00..0xDFFF:
          raise newException(ValueError, "Unpaired low surrogate in design reply")
        else:
          result.add(toUTF8(Rune(code)))
      else:
        raise newException(ValueError, "Invalid escape sequence in JSON string")
    else:
      result.add(c)
  raise newException(ValueError, "Unterminated JSON string in design reply")

proc parseJsonNumber(s: string, pos: var int): JVal =
  let start = pos
  if pos < s.len and s[pos] == '-':
    inc pos
  if pos >= s.len:
    raise newException(ValueError, "Invalid JSON number in design reply")
  if s[pos] == '0':
    inc pos
    if pos < s.len and s[pos] in '0'..'9':
      raise newException(ValueError, "Leading zero not allowed in JSON number")
  elif s[pos] in '1'..'9':
    while pos < s.len and s[pos] in '0'..'9':
      inc pos
  else:
    raise newException(ValueError, "Invalid JSON number in design reply")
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
      raise newException(ValueError, "Non-finite number in design reply: " & raw)
    result = JVal(kind: jkFloat, fVal: f)
  else:
    let i = try: parseBiggestInt(raw)
            except ValueError:
              raise newException(ValueError, "Integer out of range: " & raw)
    result = JVal(kind: jkInt, iVal: i)

proc parseJsonValue(s: string, pos: var int, depth: int): JVal =
  if depth > MaxJsonDepth:
    raise newException(ValueError, "Design reply JSON exceeds maximum nesting depth")
  skipWs(s, pos)
  if pos >= s.len:
    raise newException(ValueError, "Unexpected end of JSON in design reply")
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
        raise newException(ValueError, "Duplicate JSON key in design reply: " & key)
      skipWs(s, pos)
      if pos >= s.len or s[pos] != ':':
        raise newException(ValueError, "Expected ':' after JSON key: " & key)
      inc pos
      let val = parseJsonValue(s, pos, depth + 1)
      obj.keys.add(key)
      obj.vals.add(val)
      skipWs(s, pos)
      if pos >= s.len:
        raise newException(ValueError, "Unterminated JSON object in design reply")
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
        raise newException(ValueError, "Unterminated JSON array in design reply")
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
      raise newException(ValueError, "Invalid JSON literal in design reply")
  of 'f':
    if s.continuesWith("false", pos):
      pos += 5
      result = JVal(kind: jkBool, bVal: false)
    else:
      raise newException(ValueError, "Invalid JSON literal in design reply")
  of 'n':
    if s.continuesWith("null", pos):
      pos += 4
      result = JVal(kind: jkNull)
    else:
      raise newException(ValueError, "Invalid JSON literal in design reply")
  else:
    raise newException(ValueError, "Unexpected character in design reply JSON")

proc checkTextUtf8(s, label: string, maxBytes: int, allowEmpty = false) =
  if not allowEmpty and s.len == 0:
    raise newException(ValueError, label & " is empty")
  if s.len > maxBytes:
    raise newException(ValueError, label & " exceeds size limit")
  if '\0' in s or validateUtf8(s) != -1:
    raise newException(ValueError, label & " must be valid UTF-8 without NUL bytes")

proc parseStrictJson(reply: string): JVal =
  checkTextUtf8(reply, "Design reply", MaxReplyBytes)
  var pos = 0
  result = parseJsonValue(reply, pos, 0)
  skipWs(reply, pos)
  if pos != reply.len:
    raise newException(ValueError, "Trailing data after JSON in design reply")
  if result.kind != jkObject:
    raise newException(ValueError, "Design reply must be a JSON object")

# ------------------------------------------------------- scalar validation

proc parseSafeInt(s: string): int =
  result = 0
  if s.len == 0:
    raise newException(ValueError, "Empty integer value")
  var neg = false
  var i = 0
  if s[0] == '-':
    neg = true
    i = 1
  elif s[0] == '+':
    i = 1
  if i + 2 <= s.len and s[i] == '0' and s[i + 1] in {'x', 'X', 'o', 'O', 'b', 'B'}:
    let radix = case s[i + 1]
      of 'x', 'X': 16'u64
      of 'o', 'O': 8'u64
      else: 2'u64
    var u = 0'u64
    var digits = 0
    for ch in s[i + 2 .. ^1]:
      if ch != '_':
        let d = case ch
          of '0'..'9': uint64(ord(ch) - ord('0'))
          of 'a'..'f': uint64(ord(ch) - ord('a') + 10)
          of 'A'..'F': uint64(ord(ch) - ord('A') + 10)
          else: 99'u64
        if d >= radix:
          raise newException(ValueError, "Invalid integer digit: " & $ch)
        if u > (high(uint64) - d) div radix:
          raise newException(ValueError, "Integer overflow: " & s)
        u = u * radix + d
        inc digits
    if digits == 0:
      raise newException(ValueError, "Invalid integer literal: " & s)
    if neg:
      if u > uint64(high(int)) + 1'u64:
        raise newException(ValueError, "Integer overflow: " & s)
      if u == uint64(high(int)) + 1'u64:
        return low(int)
      return -int(u)
    if u > uint64(high(int)):
      raise newException(ValueError, "Integer overflow: " & s)
    return int(u)
  try:
    result = parseInt(s)
  except ValueError:
    raise newException(ValueError, "Invalid or out-of-range integer: " & s)

func normalizeHexColor(s: string): string =
  result = ""
  if s.len notin [4, 5, 7, 9] or s[0] != '#':
    return
  for i in 1 ..< s.len:
    if s[i] notin {'0'..'9', 'a'..'f', 'A'..'F'}:
      return
  let lowHex = s[1 .. ^1].toLowerAscii()
  if s.len <= 5:
    result = "#"
    for ch in lowHex:
      result.add(ch)
      result.add(ch)
  else:
    result = "#" & lowHex

func isSafeRelativeImagePath(p: string): bool =
  result = false
  if p.len == 0 or '\0' in p or '\r' in p or '\n' in p or '\\' in p:
    return
  if p.startsWith("/") or (p.len >= 2 and p[1] == ':'):
    return
  for seg in p.split('/'):
    if seg.len == 0 or seg == "." or seg == "..":
      return
  result = true

proc validateNewComponentName(name: string) =
  if name.len == 0 or not isValidIdent(name) or name in ReservedFormatWords:
    raise newException(ValueError, "Invalid component name: " & name)
  if isReservedFieldName(name):
    raise newException(ValueError, "Component name is reserved: " & name)

proc validateNewHandlerName(name: string) =
  if name.len == 0 or not isValidIdent(name) or not validHandlerName(name):
    raise newException(ValueError, "Invalid event handler name: " & name)

proc checkLeadingDirectives(text, label: string) =
  var s = text
  if s.startsWith("\xEF\xBB\xBF"):
    s = s.substr(3)
  var pos = 0
  while true:
    while pos < s.len and s[pos] in {' ', '\t', '\r', '\n'}:
      inc pos
    if not s.continuesWith("(.", pos):
      break
    let close = s.find(')', pos + 2)
    if close < 0:
      raise newException(ValueError, label & ": unterminated NIF directive")
    let dir = s[pos .. close]
    if dir != "(.nif27)":
      raise newException(ValueError, label & ": unsupported NIF directive " & dir)
    pos = close + 1

proc checkLooksNativeNif(text, label: string) =
  var s = text
  if s.startsWith("\xEF\xBB\xBF"):
    s = s.substr(3)
  let trimmed = s.strip()
  if trimmed.len == 0:
    raise newException(ValueError, label & " is empty")
  if trimmed.startsWith("object ") or trimmed.startsWith("inherited ") or
     trimmed.startsWith("<"):
    raise newException(ValueError, label & ": only native NIF (.nif) forms are supported")
  checkLeadingDirectives(s, label)

# ------------------------------------------------------- tree & metadata

proc cloneValue(v: NfmValue): NfmValue =
  NfmValue(kind: v.kind, text: v.text, items: v.items, line: v.line, col: v.col)

proc cloneNode(n: NfmNode): NfmNode =
  result = NfmNode(
    name: n.name,
    className: n.className,
    frameSource: n.frameSource,
    line: n.line,
    col: n.col,
    inherited: n.inherited,
    ancestor: n.ancestor
  )
  for p in n.props:
    result.props.add(NfmProp(name: p.name, value: cloneValue(p.value),
                             line: p.line, col: p.col))
  for o in n.overrides:
    result.overrides.add(cloneNode(o))
  for c in n.children:
    result.children.add(cloneNode(c))

proc parseAndCheckNif(text, label: string): NfmNode =
  result = nil
  checkTextUtf8(text, label, MaxNifBytes)
  checkLooksNativeNif(text, label)
  try:
    result = parseFormText(text, label & ".nif")
  except NfmError as ex:
    raise newException(ValueError, label & ": invalid NIF form: " & ex.msg)
  if result == nil or result.name.len == 0:
    raise newException(ValueError, label & ": root form must have a name")
  if result.inherited or result.ancestor.len > 0:
    raise newException(ValueError,
      label & ": inherited forms are not supported without ancestor source resolution")

func isCollectionOnlyChild(childName: string): tuple[restricted: bool, allowed: seq[string]] =
  result = (false, @[])
  for (c, parents) in CollectionOnlyRules:
    if c == childName:
      return (true, parents)

func strictCollectionChild(parentName: string): string =
  result = ""
  for (p, child) in StrictCollectionParents:
    if p == parentName:
      return child

proc canContain(parentCi, childCi: ClassInfo, isNewChild: bool): tuple[ok: bool, reason: string] =
  result = (false, "")
  if parentCi == nil or childCi == nil:
    return (false, "Unknown parent or child class")
  if isNewChild and childCi.abstract:
    return (false, "Cannot add abstract class '" & childCi.name & "'")
  if childCi.name in ["Form", "DataModule"]:
    return (false, "Cannot nest '" & childCi.name & "' inside another form")
  if isNewChild and childCi.name == "Frame":
    return (false, "Adding Frame instances is not supported without frame source resolution")
  if parentCi.name in StrictNoChildClasses:
    return (false, "Class '" & parentCi.name & "' cannot contain child components")
  let strictChild = strictCollectionChild(parentCi.name)
  if strictChild.len > 0:
    let expected = classByName(strictChild)
    if expected != nil and childCi.isA(expected):
      return (true, "")
    return (false, "Class '" & parentCi.name & "' only accepts '" & strictChild & "' children")
  let collRule = isCollectionOnlyChild(childCi.name)
  if collRule.restricted:
    var matched = false
    for pName in collRule.allowed:
      let pBase = classByName(pName)
      if pBase != nil and parentCi.isA(pBase):
        matched = true
    if matched:
      return (true, "")
    return (false, "Class '" & childCi.name & "' cannot be placed inside '" & parentCi.name & "'")
  let compBase = classByName("Component")
  let ctrlBase = classByName("Control")
  let contBase = classByName("Container")
  let dmBase = classByName("DataModule")
  if dmBase != nil and parentCi.isA(dmBase):
    if compBase != nil and childCi.isA(compBase) and
       (ctrlBase == nil or not childCi.isA(ctrlBase)):
      return (true, "")
    return (false, "DataModule only accepts non-visual components, not '" & childCi.name & "'")
  if contBase != nil and parentCi.isA(contBase):
    if (ctrlBase != nil and childCi.isA(ctrlBase)) or
       (compBase != nil and childCi.isA(compBase)):
      return (true, "")
    return (false, "Class '" & childCi.name & "' cannot be placed inside '" & parentCi.name & "'")
  result = (false, "Class '" & parentCi.name & "' cannot contain child class '" & childCi.name & "'")

proc basePropOf(ci: ClassInfo, propName: string): tuple[baseName: string, baseInfo: PropInfo] =
  let dot = propName.find('.')
  let baseName = if dot >= 0: propName[0 ..< dot] else: propName
  result = (baseName, ci.findProp(baseName))

proc checkPropAllowedForEdit(ci: ClassInfo, propName: string): PropInfo =
  if propName.len == 0 or propName in StructuralPropNames:
    raise newException(ValueError, "Property '" & propName & "' cannot be set directly")
  if propName == "designLeft" or propName == "designTop":
    let ctrlBase = classByName("Control")
    if ctrlBase != nil and ci.isA(ctrlBase):
      raise newException(ValueError, "Property '" & propName & "' is only valid for non-visual components")
    return nil
  let (baseName, baseInfo) = basePropOf(ci, propName)
  if baseName in StructuralPropNames:
    raise newException(ValueError, "Property '" & propName & "' cannot be set directly")
  if baseInfo == nil:
    raise newException(ValueError,
      "Class '" & ci.name & "' has no registered property '" & propName & "'")
  let info = ci.findProp(propName)
  if info == nil:
    raise newException(ValueError,
      "Class '" & ci.name & "' has no registered property '" & propName & "'")
  if '.' in propName and baseInfo.kind == pkSet:
    raise newException(ValueError,
      "Set property '" & baseName & "' must be specified as a set array, not '" & propName & "'")
  if '.' in propName and baseInfo.kind == pkFont:
    let sub = propName[baseName.len + 1 .. ^1]
    if '.' in sub:
      raise newException(ValueError,
        "Font sub-property '" & propName & "' must be specified directly under 'font'")
  if info.kind in {pkImage, pkImages}:
    raise newException(ValueError,
      "Image property '" & propName & "' is not supported in offline design proposals")
  if info.kind == pkCollection:
    raise newException(ValueError,
      "Collection property '" & propName & "' must be modified via child components")
  if info.kind in CompositeKinds:
    raise newException(ValueError,
      "Composite property '" & propName & "' must be set via its sub-properties")
  if baseInfo.kind != pkEvent and not baseInfo.stored:
    raise newException(ValueError,
      "Property '" & propName & "' on class '" & ci.name & "' is not stored in NIF forms")
  result = info

proc checkFloatBounds(propName: string, info: PropInfo, f: float) =
  if classify(f) in {fcNaN, fcInf, fcNegInf} or not info.takesFloat(f):
    raise newException(ValueError, "Property '" & propName & "' requires a finite number")
  if propName in NonNegativeFloatProps and f < 0.0:
    raise newException(ValueError, "Property '" & propName & "' cannot be negative")
  if propName == "font.size" and f <= 0.0:
    raise newException(ValueError, "Property 'font.size' must be positive")
  if propName == "opacity" and (f < 0.0 or f > 1.0):
    raise newException(ValueError, "Property 'opacity' must be between 0 and 1")

proc canonicalFloatValue(f: float): NfmValue =
  let txt = formatNumber(f)
  NfmValue(kind: (if '.' in txt or 'e' in txt or 'E' in txt: nvFloat else: nvInt), text: txt)

type
  NodeEntry = tuple[node: NfmNode, parent: string, ci: ClassInfo]
  TreeInfo = object
    byName: Table[string, NodeEntry]
    byStyle: Table[string, string]
    count: int
    totalProps: int

proc visitTreeNode(n: NfmNode, parentName: string, parentCi: ClassInfo,
                   depth: int, label: string, isOriginal: bool,
                   info: var TreeInfo) =
  if depth > MaxTreeDepth:
    raise newException(ValueError, label & ": component tree exceeds maximum depth")
  if info.count >= MaxComponents:
    raise newException(ValueError, label & ": component tree exceeds maximum component count")
  inc info.count
  if n.inherited:
    raise newException(ValueError,
      label & ": inherited nodes are not supported without ancestor source resolution")
  if n.frameSource.len > 0 or n.overrides.len > 0:
    raise newException(ValueError,
      label & ": linked frames (frameSource/override) are not supported offline")
  let ci = classByName(n.className)
  if ci == nil:
    raise newException(ValueError,
      label & ": unknown or unregistered class '" & n.className & "'")
  if parentCi != nil:
    let cont = canContain(parentCi, ci, isNewChild = false)
    if not cont.ok:
      raise newException(ValueError, label & ": " & cont.reason)
  elif ci.abstract:
    raise newException(ValueError, label & ": root class '" & ci.name & "' is abstract")
  if n.name.len > 0:
    let key = styleKey(n.name)
    if key in info.byStyle:
      raise newException(ValueError,
        label & ": duplicate or style-clashing component name '" & n.name & "'")
    info.byStyle[key] = n.name
    info.byName[n.name] = (node: n, parent: parentName, ci: ci)
  if n.props.len > MaxPropsPerNode:
    raise newException(ValueError,
      label & ": node '" & n.name & "' exceeds maximum property count")
  info.totalProps += n.props.len
  if info.totalProps > MaxTotalProps:
    raise newException(ValueError, label & ": form exceeds maximum total property count")
  var seenProps = initHashSet[string]()
  for p in n.props:
    if seenProps.containsOrIncl(p.name):
      raise newException(ValueError,
        label & ": duplicate property '" & p.name & "' on '" & n.name & "'")
    let propMeta = ci.findProp(p.name)
    if propMeta != nil and propMeta.kind == pkImage:
      if p.value.kind != nvString or
         (p.value.text.len > 0 and not isSafeRelativeImagePath(p.value.text)):
        raise newException(ValueError,
          label & ": unsafe image path on '" & n.name & "." & p.name & "'")
    elif propMeta != nil and propMeta.kind == pkImages:
      if p.value.kind != nvList:
        raise newException(ValueError,
          label & ": invalid images list on '" & n.name & "." & p.name & "'")
      for item in p.value.items:
        if item.len > 0 and not isSafeRelativeImagePath(item):
          raise newException(ValueError,
            label & ": unsafe image path in '" & n.name & "." & p.name & "'")
    if not isOriginal and propMeta == nil and not ci.isStandIn() and
       p.name notin ["designLeft", "designTop"]:
      raise newException(ValueError,
        label & ": unknown property '" & p.name & "' on class '" & ci.name & "'")
  for ch in n.children:
    visitTreeNode(ch, n.name, ci, depth + 1, label, isOriginal, info)

proc validateTreeStructure(root: NfmNode, label: string, isOriginal: bool): TreeInfo =
  result = TreeInfo(
    byName: initTable[string, NodeEntry](),
    byStyle: initTable[string, string](),
    count: 0,
    totalProps: 0
  )
  visitTreeNode(root, "", nil, 0, label, isOriginal, result)

# ------------------------------------------------------- code inspection

type
  ParsedParam = object
    typeKey: string
    isVar: bool

  ParsedSig = object
    firstTypeKey: string
    firstIsVar: bool
    params: seq[ParsedParam]
    retKey: string

  CodeInfo = object
    hasLoadForm: bool
    loadFormType: string
    loadFormPath: string
    formFields: HashSet[string]
    procsByKey: Table[string, seq[ParsedSig]]
    otherDecls: HashSet[string]

func normTypeStr(raw: string): tuple[isVar: bool, key: string] =
  var t = raw.strip()
  var isVar = false
  if t.startsWith("var ") or t.startsWith("var\t"):
    isVar = true
    t = t[4 .. ^1].strip()
  let compact = t.replace(" ", "").replace("\t", "")
  result = (isVar: isVar, key: styleKey(compact))

proc parseParamList(raw: string): seq[tuple[name: string, typ: string]] =
  result = @[]
  for seg in splitParams(raw):
    let colon = seg.find(':')
    if colon > 0:
      let namesPart = seg[0 ..< colon].strip()
      var typePart = seg[colon + 1 .. ^1].strip()
      let eq = typePart.find('=')
      if eq >= 0:
        typePart = typePart[0 ..< eq].strip()
      for nm in namesPart.split(','):
        let clean = nm.strip()
        if clean.len > 0:
          result.add((clean, typePart))

proc expectedEventSig(formType: string, p: PropInfo): ParsedSig =
  result = ParsedSig(
    firstTypeKey: styleKey(formType),
    firstIsVar: false,
    params: @[],
    retKey: normTypeStr(p.returnType).key
  )
  for ep in p.params:
    let nt = normTypeStr(ep.typeName)
    result.params.add(ParsedParam(typeKey: nt.key, isVar: nt.isVar))

func sigCompatible(actual, expected: ParsedSig): bool =
  if actual.firstTypeKey != expected.firstTypeKey or actual.firstIsVar != expected.firstIsVar:
    return false
  if actual.params.len != expected.params.len:
    return false
  if actual.retKey != expected.retKey:
    return false
  for i in 0 ..< actual.params.len:
    if actual.params[i].typeKey != expected.params[i].typeKey or
       actual.params[i].isVar != expected.params[i].isVar:
      return false
  result = true

proc bodyEndLine(lines: seq[string], cls: openArray[LineClass], first: int): int =
  result = first
  var topComment = false
  for k in first + 1 ..< cls.len:
    if cls[k] == lcInside and topComment:
      discard
    else:
      topComment = cls[k] == lcComment and lines[k].len > 0 and lines[k][0] == '#'
      if cls[k] == lcBlank:
        discard
      elif cls[k] == lcInside or (lines[k].len > 0 and lines[k][0] in {' ', '\t'}):
        result = k
      elif cls[k] != lcComment:
        break

proc stripInlineComment(line: string, state: var int, h: NimHighlighter): string =
  var toks: seq[Token] = @[]
  let inside = state != 0
  state = h.lexLine(line, state, toks)
  if inside:
    return ""
  for t in toks:
    if t.kind in {tkComment, tkDocComment}:
      return line[0 ..< t.start]
  result = line

proc extractQuotedLit(s: string): string =
  result = ""
  let q = s.find('"')
  if q < 0:
    return
  var i = q + 1
  while i < s.len:
    if s[i] == '\\' and i + 1 < s.len:
      result.add(s[i + 1])
      i += 2
    elif s[i] == '"':
      return
    else:
      result.add(s[i])
      inc i

proc inspectCode(src: string): CodeInfo =
  result = CodeInfo(
    hasLoadForm: false,
    loadFormType: "",
    loadFormPath: "",
    formFields: initHashSet[string](),
    procsByKey: initTable[string, seq[ParsedSig]](),
    otherDecls: initHashSet[string]()
  )
  if src.len == 0:
    return
  var rawLines = src.split('\n')
  for i in 0 ..< rawLines.len:
    rawLines[i] = rawLines[i].trimCr()
  if rawLines.len > 0 and rawLines[^1].len == 0:
    rawLines.setLen(rawLines.len - 1)
  let cls = classifyLines(rawLines)
  let h = newNimHighlighter()
  var state = 0
  var codeLines = newSeq[string](rawLines.len)
  for i, l in rawLines:
    codeLines[i] = stripInlineComment(l, state, h)

  var i = 0
  while i < rawLines.len:
    if cls[i] != lcCode:
      inc i
    else:
      let l = rawLines[i]
      let stripped = codeLines[i].strip()
      if l.startsWith("loadForm") and identAt(l, 0) == "loadForm":
        let last = bodyEndLine(rawLines, cls, i)
        var hdr = stripped
        var j = i
        while hdr.find('"') < 0 and j + 1 <= last and j < i + 4:
          inc j
          hdr.add(" " & codeLines[j].strip())
        var p = "loadForm".len
        while p < hdr.len and hdr[p] in {' ', '\t', '('}:
          inc p
        let formType = identAt(hdr, p)
        let formPath = extractQuotedLit(hdr)
        if result.hasLoadForm:
          raise newException(ValueError, "Multiple loadForm declarations are not supported")
        result.hasLoadForm = true
        result.loadFormType = formType
        result.loadFormPath = formPath
        if isNfmFile(formPath):
          raise newException(ValueError,
            "Unit references retired .nfm form file: " & formPath)
        # Collect user-declared `var` fields inside `loadForm Form1, "unit1.nif":`
        var inVar = false
        for k in i + 1 .. last:
          if cls[k] == lcCode:
            let cl = codeLines[k].strip()
            if cl == "var":
              inVar = true
            elif cl.startsWith("var "):
              inVar = true
              let after = cl[4 .. ^1].strip()
              let colon = after.find(':')
              if colon > 0:
                for nm in after[0 ..< colon].split(','):
                  var clean = nm.strip()
                  clean.removeSuffix('*')
                  if clean.len > 0:
                    result.formFields.incl(styleKey(clean))
            elif inVar:
              let colon = cl.find(':')
              if colon > 0:
                for nm in cl[0 ..< colon].split(','):
                  var clean = nm.strip()
                  clean.removeSuffix('*')
                  if clean.len > 0:
                    result.formFields.incl(styleKey(clean))
        i = last + 1
      else:
        var matchedProc = 0
        for kw in ["proc ", "func ", "method "]:
          if l.startsWith(kw):
            matchedProc = kw.len
        if matchedProc > 0:
          var p = matchedProc
          while p < l.len and l[p] == ' ':
            inc p
          let name = identAt(l, p)
          p += name.len
          if p < l.len and l[p] == '*':
            inc p
          var hdr = codeLines[i][min(p, codeLines[i].len) .. ^1]
          var j = i
          while hdr.find(')') < 0 and hdr.find('=') < 0 and
                j + 1 < rawLines.len and j < i + 6:
            inc j
            hdr.add(" " & codeLines[j].strip())
          let last = bodyEndLine(rawLines, cls, i)
          let lp = hdr.find('(')
          var sig = ParsedSig(firstTypeKey: "", firstIsVar: false, params: @[], retKey: "")
          if lp >= 0:
            var depth = 0
            var rp = -1
            for k in lp ..< hdr.len:
              case hdr[k]
              of '(', '[', '{': inc depth
              of ')', ']', '}':
                dec depth
                if depth == 0:
                  rp = k
                  break
              else: discard
            if rp > lp:
              let parsedParams = parseParamList(hdr[lp + 1 ..< rp])
              if parsedParams.len > 0:
                let first = normTypeStr(parsedParams[0].typ)
                sig.firstTypeKey = first.key
                sig.firstIsVar = first.isVar
                for idx in 1 ..< parsedParams.len:
                  let pt = normTypeStr(parsedParams[idx].typ)
                  sig.params.add(ParsedParam(typeKey: pt.key, isVar: pt.isVar))
              var tail = hdr[rp + 1 .. ^1].strip()
              if tail.startsWith(":"):
                tail = tail[1 .. ^1].strip()
                var stopIdx = tail.len
                for ch in ['=', '{']:
                  let pos = tail.find(ch)
                  if pos >= 0 and pos < stopIdx:
                    stopIdx = pos
                sig.retKey = normTypeStr(tail[0 ..< stopIdx]).key
          if name.len > 0:
            let key = styleKey(name)
            result.procsByKey.mgetOrPut(key, @[]).add(sig)
          i = last + 1
        else:
          for kw in ["template ", "macro ", "iterator ", "converter "]:
            if l.startsWith(kw):
              var p = kw.len
              while p < l.len and l[p] == ' ':
                inc p
              let name = identAt(l, p)
              if name.len > 0:
                result.otherDecls.incl(styleKey(name))
          inc i

proc checkHandlerSignature(codeInfo: CodeInfo, formType, className, eventName: string,
                           prop: PropInfo, handlerName: string,
                           pendingHandlers: var Table[string, tuple[className, eventName: string, sig: ParsedSig]]) =
  let key = styleKey(handlerName)
  if key in codeInfo.otherDecls:
    raise newException(ValueError,
      "Event handler '" & handlerName & "' collides with a non-proc declaration")
  let expected = expectedEventSig(formType, prop)
  if codeInfo.procsByKey.hasKey(key):
    let defs = codeInfo.procsByKey[key]
    if defs.len != 1:
      raise newException(ValueError,
        "Event handler '" & handlerName & "' is overloaded in unit source")
    if not sigCompatible(defs[0], expected):
      raise newException(ValueError,
        "Existing proc '" & handlerName & "' does not match signature for " &
        className & "." & eventName)
    return
  if pendingHandlers.hasKey(key):
    let prev = pendingHandlers[key]
    if not sigCompatible(prev.sig, expected):
      raise newException(ValueError,
        "Handler '" & handlerName & "' is bound to incompatible events: " &
        prev.className & "." & prev.eventName & " and " & className & "." & eventName)
  else:
    pendingHandlers[key] = (className: className, eventName: eventName, sig: expected)

# ------------------------------------------------- value conversion checks

proc validateNfmValue(info: PropInfo, propName: string, v: NfmValue,
                      nodesByName: Table[string, tuple[node: NfmNode, parent: string, ci: ClassInfo]]) =
  case info.kind
  of pkBool:
    if v.kind != nvBool or v.text notin ["true", "false"]:
      raise newException(ValueError, "Property '" & propName & "' expects a bool")
  of pkInt:
    if v.kind != nvInt:
      raise newException(ValueError, "Property '" & propName & "' expects an integer")
    discard parseSafeInt(v.text)
  of pkFloat:
    if v.kind notin {nvInt, nvFloat}:
      raise newException(ValueError, "Property '" & propName & "' expects a number")
    let f = if v.kind == nvInt: float(parseSafeInt(v.text))
            else:
              try: parseFloat(v.text)
              except ValueError:
                raise newException(ValueError, "Invalid float for '" & propName & "': " & v.text)
    checkFloatBounds(propName, info, f)
  of pkString:
    if v.kind != nvString:
      raise newException(ValueError, "Property '" & propName & "' expects a string")
    checkTextUtf8(v.text, "Property '" & propName & "'", MaxStringBytes, allowEmpty = true)
  of pkEnum:
    if v.kind != nvIdent or info.enumValue(v.text) < 0:
      raise newException(ValueError,
        "Invalid enum value '" & v.text & "' for property '" & propName & "'")
  of pkSet:
    if v.kind != nvSet:
      raise newException(ValueError, "Property '" & propName & "' expects a set")
    var seen = initHashSet[string]()
    for it in v.items:
      if info.enumValue(it) < 0:
        raise newException(ValueError,
          "Invalid set element '" & it & "' for property '" & propName & "'")
      if seen.containsOrIncl(it):
        raise newException(ValueError,
          "Duplicate set element '" & it & "' for property '" & propName & "'")
  of pkColor:
    if v.kind != nvColor or normalizeHexColor(v.text).len == 0:
      raise newException(ValueError,
        "Invalid colour '" & v.text & "' for property '" & propName & "'")
  of pkStrings:
    if v.kind != nvList:
      raise newException(ValueError, "Property '" & propName & "' expects a string list")
    if v.items.len > MaxListItems:
      raise newException(ValueError, "Property '" & propName & "' list exceeds item limit")
    for it in v.items:
      checkTextUtf8(it, "Item in '" & propName & "'", MaxStringBytes, allowEmpty = true)
  of pkObject:
    if v.kind != nvIdent:
      raise newException(ValueError, "Property '" & propName & "' expects an object reference")
    if v.text != "nil":
      if not nodesByName.hasKey(v.text):
        raise newException(ValueError,
          "Referenced object '" & v.text & "' for '" & propName & "' does not exist")
      let targetCi = nodesByName[v.text].ci
      let expectedCi = classByName(info.typeName)
      if expectedCi != nil and not targetCi.isA(expectedCi):
        raise newException(ValueError,
          "Object '" & v.text & "' (" & targetCi.name & ") is not compatible with '" &
          propName & "' (" & expectedCi.name & ")")
  of pkEvent:
    if v.kind != nvIdent:
      raise newException(ValueError, "Event '" & propName & "' expects a handler identifier")
  of pkImage, pkImages:
    raise newException(ValueError,
      "Image property '" & propName & "' is not supported in offline design proposals")
  of pkCollection:
    raise newException(ValueError,
      "Collection property '" & propName & "' must be specified via child objects")
  of pkFont, pkSpacing, pkConstraints:
    raise newException(ValueError,
      "Composite property '" & propName & "' must be specified via its sub-properties")

proc jsonToNfmValue(info: PropInfo, propName: string, jv: JVal,
                    nodesByName: Table[string, tuple[node: NfmNode, parent: string, ci: ClassInfo]]): NfmValue =
  case info.kind
  of pkBool:
    if jv.kind != jkBool:
      raise newException(ValueError, "Property '" & propName & "' expects a boolean")
    result = nfmBool(jv.bVal)
  of pkInt:
    if jv.kind != jkInt:
      raise newException(ValueError, "Property '" & propName & "' expects an integer")
    if jv.iVal < int64(low(int)) or jv.iVal > int64(high(int)):
      raise newException(ValueError, "Integer out of range for property '" & propName & "'")
    result = nfmInt(jv.iVal)
  of pkFloat:
    var f: float
    if jv.kind == jkInt:
      f = float(jv.iVal)
    elif jv.kind == jkFloat:
      f = jv.fVal
    else:
      raise newException(ValueError, "Property '" & propName & "' expects a number")
    checkFloatBounds(propName, info, f)
    result = canonicalFloatValue(f)
  of pkString:
    if jv.kind != jkString:
      raise newException(ValueError, "Property '" & propName & "' expects a string")
    checkTextUtf8(jv.sVal, "Property '" & propName & "'", MaxStringBytes, allowEmpty = true)
    result = nfmString(jv.sVal)
  of pkEnum:
    if jv.kind != jkString or info.enumValue(jv.sVal) < 0:
      raise newException(ValueError,
        "Invalid enum value for property '" & propName & "'")
    result = nfmIdent(jv.sVal)
  of pkSet:
    if jv.kind != jkArray:
      raise newException(ValueError, "Property '" & propName & "' expects an array of enum names")
    var items: seq[string] = @[]
    var seen = initHashSet[string]()
    for el in jv.elems:
      if el.kind != jkString or info.enumValue(el.sVal) < 0:
        raise newException(ValueError,
          "Invalid set element for property '" & propName & "'")
      if seen.containsOrIncl(el.sVal):
        raise newException(ValueError,
          "Duplicate set element '" & el.sVal & "' for property '" & propName & "'")
      items.add(el.sVal)
    result = NfmValue(kind: nvSet, items: items)
  of pkColor:
    if jv.kind != jkString:
      raise newException(ValueError, "Property '" & propName & "' expects a hex colour string")
    let norm = normalizeHexColor(jv.sVal)
    if norm.len == 0:
      raise newException(ValueError,
        "Invalid hex colour '" & jv.sVal & "' for property '" & propName & "'")
    result = NfmValue(kind: nvColor, text: norm)
  of pkStrings:
    if jv.kind != jkArray:
      raise newException(ValueError, "Property '" & propName & "' expects a string array")
    if jv.elems.len > MaxListItems:
      raise newException(ValueError, "Property '" & propName & "' list exceeds item limit")
    var items: seq[string] = @[]
    for el in jv.elems:
      if el.kind != jkString:
        raise newException(ValueError, "Property '" & propName & "' items must be strings")
      checkTextUtf8(el.sVal, "Item in '" & propName & "'", MaxStringBytes, allowEmpty = true)
      items.add(el.sVal)
    result = NfmValue(kind: nvList, items: items)
  of pkObject:
    if jv.kind == jkNull:
      result = nfmIdent("nil")
    elif jv.kind == jkString:
      if jv.sVal == "nil":
        result = nfmIdent("nil")
      else:
        if not nodesByName.hasKey(jv.sVal):
          raise newException(ValueError,
            "Referenced object '" & jv.sVal & "' for '" & propName & "' does not exist")
        let targetCi = nodesByName[jv.sVal].ci
        let expectedCi = classByName(info.typeName)
        if expectedCi != nil and not targetCi.isA(expectedCi):
          raise newException(ValueError,
            "Object '" & jv.sVal & "' (" & targetCi.name & ") is not compatible with '" &
            propName & "' (" & expectedCi.name & ")")
        result = nfmIdent(jv.sVal)
    else:
      raise newException(ValueError,
        "Property '" & propName & "' expects an object name string or null")
  of pkEvent:
    if jv.kind != jkString:
      raise newException(ValueError, "Event '" & propName & "' expects a handler name string")
    validateNewHandlerName(jv.sVal)
    result = nfmIdent(jv.sVal)
  of pkImage, pkImages:
    raise newException(ValueError,
      "Image property '" & propName & "' is not supported in offline design proposals")
  of pkCollection:
    raise newException(ValueError,
      "Collection property '" & propName & "' must be modified via child components")
  of pkFont, pkSpacing, pkConstraints:
    raise newException(ValueError,
      "Composite property '" & propName & "' must be specified via its sub-properties")

func findPropIdx(node: NfmNode, propName: string): int =
  result = -1
  for i, p in node.props:
    if p.name == propName:
      return i

func sameNfmValue(a, b: NfmValue): bool =
  if a.kind == b.kind and a.text == b.text and a.items == b.items:
    return true
  if a.kind == nvColor and b.kind == nvColor:
    let na = normalizeHexColor(a.text)
    let nb = normalizeHexColor(b.text)
    if na.len > 0 and na == nb:
      return true
  if a.kind in {nvInt, nvFloat} and b.kind in {nvInt, nvFloat}:
    try:
      let fa = if a.kind == nvInt: float(parseSafeInt(a.text)) else: parseFloat(a.text)
      let fb = if b.kind == nvInt: float(parseSafeInt(b.text)) else: parseFloat(b.text)
      if classify(fa) notin {fcNaN, fcInf, fcNegInf} and fa == fb:
        return true
    except ValueError:
      discard
  result = false

proc flattenPropsObject(propsObj: JVal, ci: ClassInfo): seq[tuple[name: string, val: JVal]] =
  result = @[]
  if propsObj.kind != jkObject:
    raise newException(ValueError, "'props' must be a JSON object")
  if propsObj.keys.len > MaxPropsPerEdit:
    raise newException(ValueError, "Edit 'props' exceeds maximum property count")
  var seen = initHashSet[string]()
  for i in 0 ..< propsObj.keys.len:
    let key = propsObj.keys[i]
    let val = propsObj.vals[i]
    if val.kind == jkObject:
      let baseInfo = ci.findProp(key)
      if baseInfo == nil or baseInfo.kind notin CompositeKinds:
        raise newException(ValueError,
          "Nested object value is only supported for composite properties, not '" & key & "'")
      if val.keys.len == 0:
        raise newException(ValueError,
          "Composite property object '" & key & "' must not be empty")
      for j in 0 ..< val.keys.len:
        let fullKey = key & "." & val.keys[j]
        if seen.containsOrIncl(fullKey):
          raise newException(ValueError, "Duplicate property in edit: " & fullKey)
        result.add((fullKey, val.vals[j]))
    else:
      if seen.containsOrIncl(key):
        raise newException(ValueError, "Duplicate property in edit: " & key)
      result.add((key, val))

# ------------------------------------------------------- proposal summary

type ProposalChange = object
  added: seq[string]
  modifiedNodes: HashSet[string]
  modifiedPropCount: int
  addedHandlers: seq[string]
  importsSynced: bool

proc formatSummary(ch: ProposalChange): string =
  var parts: seq[string] = @[]
  if ch.added.len > 0:
    parts.add("Added " & ch.added.join(", "))
  if ch.modifiedNodes.len > 0:
    parts.add("updated " & $ch.modifiedPropCount &
      (if ch.modifiedPropCount == 1: " property on " else: " properties on ") &
      $ch.modifiedNodes.len &
      (if ch.modifiedNodes.len == 1: " component" else: " components"))
  if ch.addedHandlers.len > 0:
    parts.add("generated " &
      (if ch.addedHandlers.len == 1: "handler " else: "handlers ") &
      ch.addedHandlers.join(", "))
  if ch.importsSynced:
    parts.add("synced imports")
  if parts.len == 0:
    result = "No changes."
  else:
    result = parts.join("; ") & "."

# ------------------------------------------------- apply complete NIF reply

proc walkUnnamed(n: NfmNode, parentName: string,
                 acc: var Table[string, seq[NfmNode]]) =
  if n.name.len == 0:
    let key = parentName & "/" & n.className
    acc.mgetOrPut(key, @[]).add(n)
  for c in n.children:
    walkUnnamed(c, n.name, acc)

proc unnamedMap(root: NfmNode): Table[string, seq[NfmNode]] =
  result = initTable[string, seq[NfmNode]]()
  walkUnnamed(root, "", result)

proc applyCompleteNif(origRoot: NfmNode,
                      origInfo: TreeInfo,
                      codeInfo: CodeInfo,
                      formType: string,
                      nifText: string): tuple[root: NfmNode, change: ProposalChange] =
  let propRoot = parseAndCheckNif(nifText, "Proposed NIF")
  if propRoot.name != origRoot.name:
    raise newException(ValueError,
      "Proposed NIF cannot rename root form '" & origRoot.name & "' to '" & propRoot.name & "'")
  if propRoot.className != origRoot.className:
    raise newException(ValueError,
      "Proposed NIF cannot change root class '" & origRoot.className & "' to '" &
      propRoot.className & "'")
  let propInfo = validateTreeStructure(propRoot, "Proposed NIF", isOriginal = false)

  # Preserve every existing named component, class, parent, property, and event handler.
  for origName, origEntry in origInfo.byName:
    if not propInfo.byName.hasKey(origName):
      raise newException(ValueError,
        "Proposed NIF removes or renames existing component '" & origName & "'")
    let propEntry = propInfo.byName[origName]
    if propEntry.ci.name != origEntry.ci.name:
      raise newException(ValueError,
        "Proposed NIF changes class of '" & origName & "' from '" &
        origEntry.ci.name & "' to '" & propEntry.ci.name & "'")
    if propEntry.parent != origEntry.parent:
      raise newException(ValueError,
        "Proposed NIF reparents existing component '" & origName & "'")
    for op in origEntry.node.props:
      let pi = findPropIdx(propEntry.node, op.name)
      if pi < 0:
        raise newException(ValueError,
          "Proposed NIF removes existing property '" & op.name & "' from '" & origName & "'")
      let pp = propEntry.node.props[pi]
      let pMeta = origEntry.ci.findProp(op.name)
      let isEvent = (pMeta != nil and pMeta.kind == pkEvent) or
        (op.name.len > 2 and op.name.startsWith("on") and op.name[2] in {'A'..'Z'})
      if isEvent:
        if op.value.kind != pp.value.kind or op.value.text != pp.value.text:
          raise newException(ValueError,
            "Proposed NIF modifies existing event handler '" & op.name & "' on '" & origName & "'")
      elif pMeta != nil and pMeta.kind in {pkImage, pkImages}:
        if not sameNfmValue(op.value, pp.value):
          raise newException(ValueError,
            "Proposed NIF modifies image property '" & op.name & "' on '" & origName & "'")
      elif pMeta == nil and origEntry.ci.isStandIn():
        if not sameNfmValue(op.value, pp.value):
          raise newException(ValueError,
            "Proposed NIF modifies custom property '" & op.name & "' on '" & origName & "'")

  # Preserve existing unnamed collection items too. They cannot be told apart
  # from additions, so a new one would skip the checks and the summary below.
  let origUnnamed = unnamedMap(origRoot)
  let propUnnamed = unnamedMap(propRoot)
  for key, propList in propUnnamed:
    let origList = origUnnamed.getOrDefault(key, @[])
    if propList.len > origList.len:
      raise newException(ValueError, "New components need a name, under '" & key & "'")
    for idx in 0 ..< propList.len:
      if propList[idx].props.len > origList[idx].props.len:
        raise newException(ValueError,
          "Proposed NIF adds properties to the unnamed component '" & key & "'")
  for key, origList in origUnnamed:
    let propList = propUnnamed.getOrDefault(key, @[])
    if propList.len < origList.len:
      raise newException(ValueError,
        "Proposed NIF removes existing unnamed component under '" & key & "'")
    for idx in 0 ..< origList.len:
      for op in origList[idx].props:
        let pi = findPropIdx(propList[idx], op.name)
        if pi < 0:
          raise newException(ValueError,
            "Proposed NIF removes existing property '" & op.name & "' from '" & key & "'")
        if not sameNfmValue(op.value, propList[idx].props[pi].value):
          raise newException(ValueError,
            "Proposed NIF modifies existing property '" & op.name & "' on '" & key & "'")

  var change = ProposalChange(
    added: @[],
    modifiedNodes: initHashSet[string](),
    modifiedPropCount: 0,
    addedHandlers: @[],
    importsSynced: false
  )
  var pendingHandlers = initTable[string, tuple[className, eventName: string, sig: ParsedSig]]()

  # Validate every new component and every new/changed property against registered metadata.
  for name, entry in propInfo.byName:
    let isNew = not origInfo.byName.hasKey(name)
    if isNew:
      validateNewComponentName(name)
      if styleKey(name) in codeInfo.formFields:
        raise newException(ValueError,
          "New component name '" & name & "' conflicts with an existing loadForm field")
      let parentEntry = propInfo.byName.getOrDefault(entry.parent)
      if parentEntry.ci != nil:
        let cont = canContain(parentEntry.ci, entry.ci, isNewChild = true)
        if not cont.ok:
          raise newException(ValueError, cont.reason)
      change.added.add(entry.ci.name & " " & name & " (" & entry.parent & ")")
    let origEntry = origInfo.byName.getOrDefault(name)
    for p in entry.node.props:
      var unchanged = false
      if not isNew:
        let oi = findPropIdx(origEntry.node, p.name)
        if oi >= 0 and sameNfmValue(origEntry.node.props[oi].value, p.value):
          unchanged = true
      if unchanged:
        let pMeta = entry.ci.findProp(p.name)
        if pMeta != nil and pMeta.kind == pkEvent and p.value.kind == nvIdent:
          let key = styleKey(p.value.text)
          if not codeInfo.procsByKey.hasKey(key) and not pendingHandlers.hasKey(key):
            pendingHandlers[key] = (
              className: entry.ci.name,
              eventName: p.name,
              sig: expectedEventSig(formType, pMeta)
            )
      else:
        let info = checkPropAllowedForEdit(entry.ci, p.name)
        if info == nil:
          # designLeft / designTop on non-visual component
          if p.value.kind != nvInt:
            raise newException(ValueError,
              "Property '" & p.name & "' on '" & name & "' expects an integer")
          discard parseSafeInt(p.value.text)
        else:
          validateNfmValue(info, p.name, p.value, propInfo.byName)
          if info.kind == pkEvent:
            validateNewHandlerName(p.value.text)
            checkHandlerSignature(codeInfo, formType, entry.ci.name, p.name,
                                  info, p.value.text, pendingHandlers)
        if not isNew:
          change.modifiedNodes.incl(name)
          inc change.modifiedPropCount

  result = (root: propRoot, change: change)

# ------------------------------------------------ apply structured edits

proc applyStructuredEdits(origRoot: NfmNode,
                          origInfo: TreeInfo,
                          codeInfo: CodeInfo,
                          formType: string,
                          editsArr: JVal): tuple[root: NfmNode, change: ProposalChange] =
  if editsArr.kind != jkArray:
    raise newException(ValueError, "Proposal 'edits' must be a JSON array")
  if editsArr.elems.len == 0 or editsArr.elems.len > MaxEdits:
    raise newException(ValueError,
      "Proposal 'edits' must contain between 1 and " & $MaxEdits & " operations")

  let root = cloneNode(origRoot)
  var nodesByName = initTable[string, tuple[node: NfmNode, parent: string, ci: ClassInfo]]()
  var namesByStyle = initTable[string, string]()
  var nodeCount = 0
  var totalProps = 0
  var depthByName = initTable[string, int]()

  proc indexCloned(n: NfmNode, parentName: string, depth: int) =
    inc nodeCount
    totalProps += n.props.len
    if n.name.len > 0:
      let ci = classByName(n.className)
      nodesByName[n.name] = (node: n, parent: parentName, ci: ci)
      namesByStyle[styleKey(n.name)] = n.name
      depthByName[n.name] = depth
    for c in n.children:
      indexCloned(c, n.name, depth + 1)

  indexCloned(root, "", 0)

  var pendingHandlers = initTable[string, tuple[className, eventName: string, sig: ParsedSig]]()
  var change = ProposalChange(
    added: @[],
    modifiedNodes: initHashSet[string](),
    modifiedPropCount: 0,
    addedHandlers: @[],
    importsSynced: false
  )
  var newlyAdded = initHashSet[string]()

  proc applyPropsToNode(node: NfmNode, ci: ClassInfo, propsVal: JVal, isNewlyAdded: bool) =
    let items = flattenPropsObject(propsVal, ci)
    for (propName, jv) in items:
      let existingIdx = findPropIdx(node, propName)
      var unchangedEvent = false
      if existingIdx >= 0 and node.props[existingIdx].value.kind == nvIdent:
        let existingMeta = ci.findProp(propName)
        let isEvent = (existingMeta != nil and existingMeta.kind == pkEvent) or
          (propName.len > 2 and propName.startsWith("on") and propName[2] in {'A'..'Z'})
        if isEvent:
          if jv.kind != jkString or jv.sVal != node.props[existingIdx].value.text:
            raise newException(ValueError,
              "Cannot replace or clear existing event handler '" & propName &
              "' on '" & node.name & "'")
          unchangedEvent = true
      if not unchangedEvent:
        let info = checkPropAllowedForEdit(ci, propName)
        var newVal = NfmValue()
        if info == nil:
          if jv.kind != jkInt:
            raise newException(ValueError,
              "Property '" & propName & "' on '" & node.name & "' expects an integer")
          if jv.iVal < int64(low(int)) or jv.iVal > int64(high(int)):
            raise newException(ValueError, "Integer out of range for '" & propName & "'")
          newVal = nfmInt(jv.iVal)
        else:
          newVal = jsonToNfmValue(info, propName, jv, nodesByName)
          if info.kind == pkEvent:
            checkHandlerSignature(codeInfo, formType, ci.name, propName,
                                  info, newVal.text, pendingHandlers)
        if existingIdx >= 0:
          if not sameNfmValue(node.props[existingIdx].value, newVal):
            node.props[existingIdx].value = newVal
            if not isNewlyAdded:
              change.modifiedNodes.incl(node.name)
              inc change.modifiedPropCount
        else:
          if node.props.len >= MaxPropsPerNode:
            raise newException(ValueError,
              "Component '" & node.name & "' exceeds maximum property count")
          if totalProps >= MaxTotalProps:
            raise newException(ValueError, "Form exceeds maximum total property count")
          node.props.add(NfmProp(name: propName, value: newVal))
          inc totalProps
          if not isNewlyAdded:
            change.modifiedNodes.incl(node.name)
            inc change.modifiedPropCount

  for op in editsArr.elems:
    if op.kind != jkObject:
      raise newException(ValueError, "Each edit operation must be a JSON object")
    let addVal = op.jGet("add")
    if addVal != nil:
      for k in op.keys:
        if k notin ["add", "parent", "name", "props"]:
          raise newException(ValueError, "Unexpected key in add edit: " & k)
      let parentVal = op.jGet("parent")
      let nameVal = op.jGet("name")
      let propsVal = op.jGet("props")
      if addVal.kind != jkString:
        raise newException(ValueError, "'add' must be a class name string")
      if parentVal == nil or parentVal.kind != jkString:
        raise newException(ValueError, "Add edit requires string 'parent'")
      if nameVal == nil or nameVal.kind != jkString:
        raise newException(ValueError, "Add edit requires string 'name'")
      let className = addVal.sVal
      let parentName = parentVal.sVal
      let newName = nameVal.sVal
      let ci = classByName(className)
      if ci == nil:
        raise newException(ValueError, "Unknown or unregistered class: " & className)
      validateNewComponentName(newName)
      let key = styleKey(newName)
      if key in namesByStyle:
        raise newException(ValueError,
          "Component name '" & newName & "' clashes with existing '" & namesByStyle[key] & "'")
      if key in codeInfo.formFields:
        raise newException(ValueError,
          "Component name '" & newName & "' clashes with an existing loadForm field")
      if not nodesByName.hasKey(parentName):
        raise newException(ValueError, "Target parent '" & parentName & "' does not exist")
      let parentEntry = nodesByName[parentName]
      let parentDepth = depthByName.getOrDefault(parentName, 0)
      if parentDepth + 1 > MaxTreeDepth:
        raise newException(ValueError, "Component tree exceeds maximum depth")
      if nodeCount >= MaxComponents:
        raise newException(ValueError, "Component tree exceeds maximum component count")
      let cont = canContain(parentEntry.ci, ci, isNewChild = true)
      if not cont.ok:
        raise newException(ValueError, cont.reason)
      let newNode = newNfmNode(newName, ci.name)
      parentEntry.node.children.add(newNode)
      inc nodeCount
      nodesByName[newName] = (node: newNode, parent: parentName, ci: ci)
      namesByStyle[key] = newName
      depthByName[newName] = parentDepth + 1
      newlyAdded.incl(newName)
      change.added.add(ci.name & " " & newName & " (" & parentName & ")")
      if propsVal != nil:
        applyPropsToNode(newNode, ci, propsVal, isNewlyAdded = true)
    else:
      for k in op.keys:
        if k notin ["name", "props"]:
          raise newException(ValueError, "Unexpected key in modify edit: " & k)
      let nameVal = op.jGet("name")
      let propsVal = op.jGet("props")
      if nameVal == nil or nameVal.kind != jkString:
        raise newException(ValueError, "Modify edit requires string 'name'")
      if propsVal == nil or propsVal.kind != jkObject or propsVal.keys.len == 0:
        raise newException(ValueError, "Modify edit requires non-empty object 'props'")
      let targetName = nameVal.sVal
      if not nodesByName.hasKey(targetName):
        raise newException(ValueError, "Target component '" & targetName & "' does not exist")
      let entry = nodesByName[targetName]
      applyPropsToNode(entry.node, entry.ci, propsVal, isNewlyAdded = targetName in newlyAdded)

  result = (root: root, change: change)

# ------------------------------------------------------- code generation

proc walkEventsForCodegen(n: NfmNode, formType: string,
                          code: var string, change: var ProposalChange) =
  let ci = classByName(n.className)
  if ci != nil:
    for p in n.props:
      let info = ci.findProp(p.name)
      if info != nil and info.kind == pkEvent and p.value.kind == nvIdent:
        let handlerName = p.value.text
        if not hasProc(code, handlerName):
          if change.addedHandlers.len >= MaxHandlersAdded:
            raise newException(ValueError, "Proposal exceeds maximum generated handler count")
          let stub = ensureHandlerFor(code, formType, ci.name, info.name, handlerName)
          if stub.inserted:
            code = stub.text
            change.addedHandlers.add(handlerName)
  for c in n.children:
    walkEventsForCodegen(c, formType, code, change)

proc generateCode(origCode, formType, nifText: string, root: NfmNode,
                  change: var ProposalChange): string =
  result = origCode
  let importAll = ImportAllTag in origCode or LegacyImportAllTag in origCode
  let synced = syncFromNfm(result, nifText, importAll = importAll)
  if synced != result:
    result = synced
    change.importsSynced = true
  walkEventsForCodegen(root, formType, result, change)

# ------------------------------------------------------------ public API

proc checkDesignReply*(reply: string) {.gcsafe.} =
  ## Parse untrusted wire data before dispatch to the IDE. Registry access and
  ## validation against the current editor belong to the IDE thread.
  let payload = parseStrictJson(reply)
  if payload.keys.len != 1:
    raise newException(ValueError, "Expected one proposal")
  case payload.keys[0]
  of "nif":
    if payload.vals[0].kind != jkString:
      raise newException(ValueError, "Expected native NIF text")
    discard parseAndCheckNif(payload.vals[0].sVal, "Proposed NIF")
  of "edits":
    let edits = payload.vals[0]
    if edits.kind != jkArray or edits.elems.len notin 1..MaxEdits:
      raise newException(ValueError, "Expected 1 to 64 edits")
  else: raise newException(ValueError, "Unknown design proposal")

proc prepareDesign*(originalNif, originalCode, reply: string):
    tuple[nif, code, summary: string] =
  ## Validate a native NIF design proposal (`{"nif": "..."}` or `{"edits": [...]}`)
  ## against `originalNif`, `originalCode`, and registered `nimvcl` metadata.
  ## Returns the canonical NIF text, updated Nim unit source (synced control
  ## imports and generated event handler stubs), and a concise change summary.
  ## Raises `ValueError` on any invalid, unsupported, unsafe, or non-preserving input.
  let origRoot = parseAndCheckNif(originalNif, "Original NIF")
  checkTextUtf8(originalCode, "Original code", MaxCodeBytes, allowEmpty = true)
  let origInfo = validateTreeStructure(origRoot, "Original NIF", isOriginal = true)
  let codeInfo = inspectCode(originalCode)
  if codeInfo.hasLoadForm and not sameIdent(codeInfo.loadFormType, origRoot.name):
    raise newException(ValueError,
      "Unit loadForm type '" & codeInfo.loadFormType &
      "' does not match form root '" & origRoot.name & "'")
  let formType = if codeInfo.hasLoadForm: codeInfo.loadFormType else: origRoot.name

  let payload = parseStrictJson(reply)
  if payload.keys.len != 1:
    raise newException(ValueError,
      "Design reply must contain exactly one top-level key: 'nif' or 'edits'")

  var applied: tuple[root: NfmNode, change: ProposalChange]
  let mode = payload.keys[0]
  case mode
  of "nif":
    let nifVal = payload.vals[0]
    if nifVal.kind != jkString:
      raise newException(ValueError, "Proposal 'nif' must be a string")
    applied = applyCompleteNif(origRoot, origInfo, codeInfo, formType, nifVal.sVal)
  of "edits":
    applied = applyStructuredEdits(origRoot, origInfo, codeInfo, formType, payload.vals[0])
  else:
    raise newException(ValueError,
      "Design reply must contain either 'nif' or 'edits', got '" & mode & "'")

  let outNif = try: writeNifForm(applied.root)
               except NfmError as ex:
                 raise newException(ValueError, "Failed to serialize proposed NIF: " & ex.msg)
  if outNif.len > MaxNifBytes:
    raise newException(ValueError, "Proposed NIF exceeds size limit")
  # Verify serialized NIF parses back cleanly.
  discard parseAndCheckNif(outNif, "Serialized NIF")

  var change = applied.change
  let outCode = generateCode(originalCode, formType, outNif, applied.root, change)
  if outCode.len > MaxCodeBytes:
    raise newException(ValueError, "Generated unit code exceeds size limit")
  result = (nif: outNif, code: outCode, summary: formatSummary(change))
