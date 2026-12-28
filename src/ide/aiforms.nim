## Read-only A3 live form snapshots and component schema metadata.
##
## Both entry points return deterministic JSON strings, or `""` when AI is
## disabled, the project or path is untrusted/out-of-scope, or the target is
## missing. No form files are read and no project code is executed or
## instantiated.

when defined(nimradNoAi):
  {.error: "AI-free builds must not import aiforms".}

import std/[json, math, os, strutils]
import nimvcl
import nimvcl/dsl/[props, props_std]
import ./[aipaths, fileio, formfile, ideform, palette, project, uniteditor]

const
  FormSnapshotSchemaVersion* = 1
  MaxSnapshotComponents* = 512
  MaxSnapshotTextBytes* = 8192
  MaxPropStringBytes* = 4096
  MaxCollectionStringItems* = 256
  AlwaysIncludeProps = [
    "left", "top", "width", "height", "align", "anchors",
    "margins", "padding", "constraints", "tabOrder", "tabStop"
  ]

# --------------------------------------------------------- pure helpers

func propKindName(kind: PropKind): string =
  case kind
  of pkBool: "bool"
  of pkInt: "int"
  of pkFloat: "float"
  of pkString: "string"
  of pkEnum: "enum"
  of pkSet: "set"
  of pkColor: "color"
  of pkFont: "font"
  of pkSpacing: "spacing"
  of pkConstraints: "constraints"
  of pkObject: "object"
  of pkImage: "image"
  of pkImages: "images"
  of pkStrings: "strings"
  of pkCollection: "collection"
  of pkEvent: "event"

func utf8BoundaryAtOrBefore(s: string, limit: int): int =
  result = clamp(limit, 0, s.len)
  while result > 0 and result < s.len and (ord(s[result]) and 0xC0) == 0x80:
    dec result

func boundString(raw: string, maxBytes: int): tuple[text: string, truncated: bool] =
  let s = redactContext(raw)
  if s.len <= maxBytes:
    result = (s, false)
  else:
    let cut = utf8BoundaryAtOrBefore(s, maxBytes)
    result = (s[0 ..< cut], true)

func floatToJson(f: float): JsonNode =
  case classify(f)
  of fcNormal, fcSubnormal, fcZero, fcNegZero:
    result = %f
  of fcNaN, fcInf, fcNegInf:
    result = %($f)

func spacingToJson(s: Spacing): JsonNode =
  result = %*{
    "left": floatToJson(float(s.left)),
    "top": floatToJson(float(s.top)),
    "right": floatToJson(float(s.right)),
    "bottom": floatToJson(float(s.bottom))
  }

func constraintsToJson(c: SizeConstraints): JsonNode =
  result = %*{
    "minWidth": floatToJson(float(c.minWidth)),
    "minHeight": floatToJson(float(c.minHeight)),
    "maxWidth": floatToJson(float(c.maxWidth)),
    "maxHeight": floatToJson(float(c.maxHeight))
  }

func setToJson(p: PropInfo, bits: int64): JsonNode =
  result = newJArray()
  for i, name in p.enumNames:
    if hasBit(bits, i):
      result.add(%name)

func fontStyleToJson(style: set[FontStyle]): JsonNode =
  result = newJArray()
  for fs in FontStyle:
    if fs in style:
      result.add(%($fs))

func propValueToJson(p: PropInfo, v: PropValue, rootAlias: Obj,
    rootName: string): tuple[node: JsonNode, truncated: bool] =
  result = (newJNull(), false)
  case v.kind
  of pkBool:
    result.node = %v.b
  of pkInt, pkCollection:
    result.node = %v.i
  of pkFloat:
    result.node = floatToJson(v.f)
  of pkString:
    let b = boundString(v.s, MaxPropStringBytes)
    result = (%b.text, b.truncated)
  of pkEnum:
    result.node = %p.enumName(v.i)
  of pkSet:
    result.node = setToJson(p, v.bits)
  of pkColor:
    result.node = %v.color.toHex()
  of pkFont:
    let fam = boundString(v.font.family, MaxPropStringBytes)
    result = (%*{
      "family": fam.text,
      "size": floatToJson(float(v.font.size)),
      "style": fontStyleToJson(v.font.style),
      "color": v.font.color.toHex()
    }, fam.truncated)
  of pkSpacing:
    result.node = spacingToJson(v.spacing)
  of pkConstraints:
    result.node = constraintsToJson(v.cons)
  of pkObject:
    if v.obj == nil:
      result.node = newJNull()
    elif rootAlias != nil and v.obj == rootAlias:
      result.node = %rootName
    else:
      let nm = objectName(v.obj)
      result.node = %(if nm.len > 0: nm else: v.objName)
  of pkImage:
    if v.image == nil:
      result.node = newJNull()
    else:
      result.node = %*{
        "kind": "image",
        "width": v.image.width,
        "height": v.image.height
      }
  of pkImages:
    result.node = %*{
      "kind": "images",
      "count": v.imgs.len
    }
  of pkStrings:
    let arr = newJArray()
    let safeLines = redactContext(v.strs.join("\n")).splitLines()
    var cut = v.strs.len > MaxCollectionStringItems
    let limit = min(safeLines.len, MaxCollectionStringItems)
    for i in 0 ..< limit:
      let b = boundString(safeLines[i], MaxPropStringBytes)
      arr.add(%b.text)
      if b.truncated: cut = true
    result = (arr, cut)
  of pkEvent:
    result.node = %v.handler

# --------------------------------------------------------- trust & lookup

proc aiReadAllowed(ide: IdeForm): bool =
  result = ide != nil and ide.settings.aiEnabled and ide.programsAllowed()

proc findOpenForm(ide: IdeForm, path: string): UnitEditor =
  ## Exact string match against the `.nif` file of an open non-external editor
  ## belonging to the current project. Never reads from disk.
  result = nil
  for ed in ide.editors:
    if ed == nil or ed.isExternal or not ed.isForm or ed.project != ide.project:
      continue
    for watched in ed.watchedFiles():
      if isFormFile(watched) and watched == path:
        return ed

proc allowedFormPath(ide: IdeForm, path: string): bool =
  ## Rejects relative paths, NUL bytes, non-`.nif` paths, symlink escapes
  ## outside the active project, and restricted folders.
  result = false
  if path.len == 0 or '\0' in path or not path.isAbsolute() or not isFormFile(path):
    return
  if not ide.fileTrusted(path):
    return
  result = isInside(path, ide.project.dir()) and allowedPath(ide.project.dir(), path)

# --------------------------------------------------------- schema metadata

proc defaultEventOfClass(ci: ClassInfo): string =
  result = ""
  if ci == nil:
    return
  var c = ci
  while c != nil:
    if c.defaultEvent.len > 0:
      let p = ci.findProp(c.defaultEvent)
      if p != nil and p.kind == pkEvent:
        return c.defaultEvent
    c = c.parent
  for ev in ["onClick", "onChange", "onTimer", "onExecute"]:
    let p = ci.findProp(ev)
    if p != nil and p.kind == pkEvent:
      return ev
  for p in ci.propsOf():
    if p.kind == pkEvent:
      return p.name

proc componentSchema*(ide: IdeForm, name: string): string =
  ## Returns JSON schema metadata for a registered component class (including
  ## stand-ins for project-defined controls) without instantiating project code.
  ## Returns `""` when AI is disabled, the project is untrusted, or `name` is
  ## empty or unknown.
  result = ""
  if not ide.aiReadAllowed() or name.len == 0:
    return
  let ci = classByName(name)
  if ci == nil:
    return
  let compBase = classByName("Component")
  let ancestors = newJArray()
  var anc = ci.parent
  while anc != nil:
    ancestors.add(%anc.name)
    anc = anc.parent
  let properties = newJArray()
  let events = newJArray()
  for p in ci.propsOf():
    if p.kind == pkEvent:
      let params = newJArray()
      for ep in p.params:
        params.add(%*{"name": ep.name, "type": ep.typeName})
      let ev = %*{
        "name": p.name,
        "type": p.typeName,
        "params": params,
        "returnType": p.returnType,
        "stored": p.stored,
        "declaredIn": if p.declaredIn != nil: p.declaredIn.name else: ""
      }
      if p.hidden:
        ev["hidden"] = %true
      events.add(ev)
    else:
      let entry = %*{
        "name": p.name,
        "kind": propKindName(p.kind),
        "type": p.typeName,
        "category": categoryName(p.category),
        "stored": p.stored,
        "declaredIn": if p.declaredIn != nil: p.declaredIn.name else: ""
      }
      if p.hidden:
        entry["hidden"] = %true
      if p.defaultWhen.len > 0:
        entry["defaultWhen"] = %p.defaultWhen
      if p.kind in {pkEnum, pkSet}:
        let vals = newJArray()
        for en in p.enumNames:
          vals.add(%en)
        entry["values"] = vals
      if p.kind == pkCollection and p.coll != nil:
        entry["childClass"] = %p.coll.childClass
        entry["reorderable"] = %(p.coll.move != nil)
      properties.add(entry)
  let inPalette = ide.palette != nil and ci.name in ide.palette.classes()
  let payload = %*{
    "schemaVersion": FormSnapshotSchemaVersion,
    "name": ci.name,
    "nimType": ci.nimType,
    "parent": if ci.parent != nil: ci.parent.name else: "",
    "ancestors": ancestors,
    "abstract": ci.abstract,
    "standIn": ci.isStandIn(),
    "component": compBase != nil and ci.isA(compBase),
    "inPalette": inPalette,
    "defaultEvent": defaultEventOfClass(ci),
    "properties": properties,
    "events": events
  }
  if name != ci.name:
    payload["requestedName"] = %name
  result = $payload

# --------------------------------------------------------- live snapshots

proc serializeComponent(c: Component, depth: int, parentName: string,
    rootAlias: Obj, rootName: string): tuple[node: JsonNode, truncated: bool] =
  result = (newJObject(), false)
  let o = Obj(c)
  let ci = classOf(o)
  let propsObj = newJObject()
  let eventsObj = newJObject()
  var truncated = false
  if ci != nil:
    for p in ci.propsOf():
      if p.kind == pkEvent:
        let handler = handlerNameOf(o, p.name)
        if handler.len > 0:
          eventsObj[p.name] = %handler
        continue
      if not p.stored and p.kind != pkCollection:
        continue
      let always = p.name in AlwaysIncludeProps
      var includeProp = always or p.kind == pkCollection
      if not includeProp:
        try:
          includeProp = not isDefault(o, p)
        except CatchableError:
          includeProp = false
      if not includeProp:
        continue
      try:
        let v = p.get(o)
        let conv = propValueToJson(p, v, rootAlias, rootName)
        propsObj[p.name] = conv.node
        if conv.truncated: truncated = true
      except CatchableError:
        discard
  let node = %*{
    "name": c.name,
    "class": if ci != nil: ci.name else: "",
    "depth": depth,
    "parent": parentName,
    "props": propsObj,
    "events": eventsObj
  }
  if ci != nil and ci.isStandIn():
    node["standIn"] = %true
    if ci.parent != nil:
      node["baseClass"] = %ci.parent.name
    let kept = unknownProps(o)
    if kept.len > 0:
      let keptObj = newJObject()
      for (k, val) in kept:
        let b = boundString(val, MaxPropStringBytes)
        keptObj[k] = %b.text
        if b.truncated: truncated = true
      node["keptProps"] = keptObj
  if c of Frame and Frame(c).sourceNif.len > 0:
    node["frameSource"] = %Frame(c).sourceNif
  if isNestedLinkedDescendant(c):
    node["readOnly"] = %true
  result = (node, truncated)

proc formSnapshot*(ide: IdeForm, path: string): string =
  ## Returns a read-only JSON snapshot of an open live form matched strictly by
  ## exact absolute `.nif` path (no form file reads or project code execution).
  ## Returns `""` when AI is disabled, the project or path is disallowed, or no
  ## open project form editor matches `path` exactly.
  result = ""
  if not ide.aiReadAllowed():
    return
  if not ide.allowedFormPath(path):
    return
  let ed = ide.findOpenForm(path)
  if ed == nil:
    return
  let textPending = ed.textPending()
  let hasDesigner = ed.hasDesigner()
  let inherited = ed.isInherited()
  let payload = %*{
    "schemaVersion": FormSnapshotSchemaVersion,
    "path": path,
    "unit": ed.unitName,
    "hasDesigner": hasDesigner,
    "designGen": ed.designGen(),
    "designModified": ed.designModified(),
    "textPending": textPending,
    "designAheadOfText": ed.designAheadOfText(),
    "inherited": inherited,
    "dataModule": ed.isDataModule(),
    "truncated": false
  }
  if ed.loadError.len > 0:
    payload["loadError"] = %ed.loadError
  var truncated = false
  if hasDesigner:
    let tree = ed.componentTree()
    # The live tree can include properties originating in other NIF files.
    # Refuse a composite snapshot if those sources are excluded.
    for (comp, _) in tree:
      if comp == nil: continue
      if comp.ancestorPath.len > 0 and not ide.allowedFormPath(comp.ancestorPath): return
      if comp of Frame and Frame(comp).sourceNif.len > 0:
        if isNestedLinkedDescendant(comp): return
        let source = absolutePath(Frame(comp).sourceNif, path.parentDir())
        if not ide.allowedFormPath(source): return
    let rootName = if tree.len > 0 and tree[0][0] != nil: tree[0][0].name else: ""
    let rootAlias = Obj(ed.designedForm())
    if tree.len > 0 and tree[0][0] != nil and tree[0][0].ancestorFile.len > 0:
      payload["ancestorFile"] = %tree[0][0].ancestorFile
    let comps = newJArray()
    var parents: seq[string] = @[]
    let limit = min(tree.len, MaxSnapshotComponents)
    if tree.len > MaxSnapshotComponents:
      truncated = true
      payload["componentsTruncated"] = %true
    for i in 0 ..< limit:
      let (comp, depth) = tree[i]
      if comp == nil:
        continue
      if parents.len > depth:
        parents.setLen(depth)
      let parentName = if depth > 0 and depth - 1 < parents.len: parents[depth - 1] else: ""
      parents.add(comp.name)
      let ser = serializeComponent(comp, depth, parentName, rootAlias, rootName)
      comps.add(ser.node)
      if ser.truncated:
        truncated = true
    payload["components"] = comps
    let sel = newJArray()
    for s in ed.selection():
      if s != nil:
        sel.add(%s.name)
    payload["selected"] = sel
  if textPending and ed.formText() != nil:
    let raw = ed.formText().text.replace("\r\n", "\n")
    let b = boundString(raw, MaxSnapshotTextBytes)
    payload["pendingText"] = %b.text
    if b.truncated:
      truncated = true
      payload["pendingTextTruncated"] = %true
  elif not hasDesigner:
    let pending = ed.pendingFormText()
    if pending.len > 0:
      let b = boundString(pending, MaxSnapshotTextBytes)
      payload["pendingText"] = %b.text
      if b.truncated:
        truncated = true
        payload["pendingTextTruncated"] = %true
  # A second serialized copy of the live design would bypass property redaction.
  if truncated: payload["truncated"] = %true
  result = $payload
  if result.len > 16384:
    payload["truncated"] = %true
    let components = payload{"components"}
    if components != nil:
      while components.len > 0 and result.len > 16384:
        components.elems.setLen(components.len div 2)
        result = $payload
    if result.len > 16384: result = ""
