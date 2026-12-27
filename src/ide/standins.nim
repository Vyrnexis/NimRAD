## Stand-ins for component classes that only the user's program has
## (`Badge = ref object of Panel` in a unit, or a class of the project's
## `classImports`), so that the designer can show a form that uses them. Call
## `ensureStandIns` before objects are built from form file text in the IDE.
##
## A stand-in behaves like the nearest nimvcl class of the declaration and keeps
## what that class cannot take, so saving loses nothing (see nimvcl's
## `registerStandIn`). A class that is neither declared nor listed stays unknown:
## it is most likely a typo, and the loader says so.

import std/[os, sets, sequtils, tables]
import nimvcl/dsl/[nfmsyntax, nifform, props]
import ./project

const
  MaxFormDepth = 16
    ## Ancestors and frames followed, as deep as nimvcl's loader goes.
  PlainNonVisual = "Notifier"
    ## The base of a non-visual class whose source does not tell: a component
    ## that does nothing until it is called.

proc baseOf(name: string, node: NfmNode, parents: Table[string, string]): ClassInfo =
  ## The nimvcl class that `name` is of, following the classes of the project;
  ## nil when it cannot stand in for one. A class whose source is not found is
  ## a `Panel`, or non-visual when the form gives it a place among the tiles.
  var cur = name
  var seen = initHashSet[string]()
  while cur in parents and not seen.containsOrIncl(cur):
    let up = parents[cur]
    if up.len == 0: break
    if up == "RootObj": return nil             # not a component
    let ci = classByName(up)
    if ci != nil and not ci.isStandIn:
      # a form or data module is never an object on a form
      for no in ["Form", "DataModule"]:
        if ci.isA(classByName(no)): return nil
      return ci
    cur = up
  let tile = node.children.len == 0 and
             node.props.anyIt(it.name in ["designLeft", "designTop"])
  classByName(if tile: PlainNonVisual else: "Panel")

proc register(name: string, base: ClassInfo) =
  if base == nil: return
  try: discard registerStandIn(name, base)
  except PropError:
    # an abstract base with nothing to create (`Component`, `Control`)
    var c = base
    while c != nil and c.name != "Control": c = c.parent
    discard registerStandIn(name, classByName(if c != nil: "Panel" else: PlainNonVisual))

type Scan = object
  project: Project
  parents: Table[string, string]
  loaded: bool                   ## `parents` is filled: only when a class is unknown
  done: HashSet[string]          ## class names looked at
  files: HashSet[string]

proc scanFile(s: var Scan, path: string, depth: int)

proc scanNode(s: var Scan, node: NfmNode) =
  let name = node.className
  let known = classByName(name)
  if known != nil and not known.isStandIn: return
  if s.done.containsOrIncl(name): return
  if not s.loaded:
    s.parents = s.project.classParents
    s.loaded = true
  # a stand-in of before is made again: the declaration may have changed
  if name in s.parents or s.project.classImports.anyIt(it[0] == name):
    register(name, baseOf(name, node, s.parents))

proc scanForm(s: var Scan, root: NfmNode, formPath: string, depth: int) =
  let dir = formPath.parentDir
  # the ancestor first: it says where the inherited objects are
  if root.inherited and root.ancestor.len > 0:
    s.scanFile(if root.ancestor.isAbsolute: root.ancestor else: dir / root.ancestor, depth + 1)
  for n in walk(root):
    if n.frameSource.len > 0:    # a linked frame: its class is not looked up
      s.scanFile(if n.frameSource.isAbsolute: n.frameSource else: dir / n.frameSource,
                 depth + 1)
    elif n != root: s.scanNode(n)
    for item in n.overrides: s.scanNode(item)

proc scanFile(s: var Scan, path: string, depth: int) =
  if depth > MaxFormDepth or not fileExists(path): return
  if s.files.containsOrIncl(normalizedPath(path)): return
  try: s.scanForm(parseFormText(readFile(path), path), path, depth)
  except CatchableError: discard             # the loader reports it

proc ensureStandIns*(p: Project, root: NfmNode, formPath: string) =
  ## Registers a stand-in for every unknown class of the form `root`, its
  ## ancestors and its frames. `formPath` is where the form file is: relative
  ## paths in it start there.
  var s = Scan(project: p)
  s.scanForm(root, formPath, 0)

proc ensureStandIns*(p: Project, text, formPath: string) =
  ## The same for form file text; text that does not parse needs none.
  try: p.ensureStandIns(parseFormText(text, formPath), formPath)
  except CatchableError: discard

proc ensureStandInsOfFile*(p: Project, formPath: string) =
  var s = Scan(project: p)
  s.scanFile(formPath, 0)
