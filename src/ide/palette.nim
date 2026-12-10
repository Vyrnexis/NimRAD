## The Tool Palette: a vertical, searchable category tree (Standard, Additional,
## Views, System) with one node per component class, like the Tool Palette of
## RAD Studio. It sits in a dock panel (`root`: the filter edit and the tree).
##
## A click on a class selects it (`onPick(className)`: the main form calls the
## active unit editor's `beginCreate`); a click on the selected class again,
## Esc in the tree, or `reset`, goes back to the pointer (`onCancel`). Only
## classes that the property registry knows are offered.
##
## The filter edit above the tree searches every category at once: while it
## holds text only the matching classes are shown (under their expanded
## category) and the first one is highlighted. Down / Up move the highlight,
## Enter calls `onDrop(className)` (`onPick` without one), Esc clears the
## filter, which brings the whole tree back, and calls `onLeave`.

import std/[tables, strutils]
import nimvcl
import nimvcl/dsl/[props, props_std]
import ./icons

type
  PaletteTab* = tuple[name: string, classes: seq[string]]

  ComponentPalette* = ref object
    root*: Panel                         ## the filter edit and the tree: the dock panel's content
    filter*: Edit
    tree*: TreeView
    onDrop*: proc(className: string)     ## Enter in the filter on the highlighted class
    onLeave*: proc()                     ## Esc: the filter was cleared, focus goes back
    highlighted*: string                 ## the class Enter acts on
    onPick*: proc(className: string)
    onCancel*: proc()
    picked*: string                      ## the selected class, "" for the pointer
    nodes: seq[(string, TreeNode)]       ## the class nodes now in the tree, in tab order
    iconIndex: Table[string, int]
    building: bool                       ## the tree is being rebuilt: its events are ignored

const paletteTabs*: array[4, PaletteTab] = [
  ("Standard", @["Label", "Edit", "Memo", "Button", "CheckBox", "RadioButton",
                 "ToggleSwitch", "SegmentedControl", "ListBox",
                 "ComboBox", "ScrollBar", "GroupBox", "Panel", "MainMenu", "PopupMenu"]),
  ("Additional", @["Bevel", "Image", "PaintBox", "SpinEdit", "TrackBar", "ProgressBar",
                   "ScrollBox", "Splitter", "StatusBar", "ToolBar", "PageControl",
                   "StringGrid", "DrawGrid"]),
  ("Views", @["TreeView", "ListView", "CodeEdit", "RichView"]),
  ("System", @["Timer", "ImageList", "ActionList"])]

# Words that find a class in the filter besides its name (the hint is the name).
const classKeywords* = [
  ("Label", "text caption static"), ("Edit", "text box input field single line"),
  ("Memo", "multiline text box multi line"), ("Button", "push click command"),
  ("CheckBox", "check tick toggle option"), ("RadioButton", "radio option choice"),
  ("ToggleSwitch", "toggle switch pill on off bool"),
  ("SegmentedControl", "segmented selector choice bar"),
  ("ListBox", "list items choices"), ("ComboBox", "combo dropdown drop down list choice"),
  ("ScrollBar", "scroll slider"), ("GroupBox", "group frame container caption"),
  ("Panel", "container group box"), ("MainMenu", "menu bar"),
  ("PopupMenu", "context menu right click"), ("Bevel", "line border frame"),
  ("Image", "picture bitmap graphic png"), ("PaintBox", "draw canvas custom paint"),
  ("SpinEdit", "number spin updown integer"), ("TrackBar", "slider range"),
  ("ProgressBar", "progress bar percent"), ("ScrollBox", "scroll container"),
  ("Splitter", "resize divider"), ("StatusBar", "status panels bottom"),
  ("ToolBar", "tool strip icons"), ("PageControl", "tabs pages notebook tab sheet"),
  ("StringGrid", "table grid cells rows columns"), ("DrawGrid", "table grid custom cells"),
  ("TreeView", "tree nodes hierarchy"), ("ListView", "list report icons columns")]

proc keywordsOf*(className: string): string =
  ## The extra search words of a class ("" when it has none).
  for (n, k) in classKeywords:
    if n == className: return k
  case className
  of "CodeEdit": "code editor source syntax"
  of "RichView": "rich document markdown text links viewer"
  of "Timer": "interval tick"
  of "ImageList": "images icons pictures"
  of "ActionList": "actions commands"
  else: ""

proc known*(className: string): bool = classByName(className) != nil

proc classes*(p: ComponentPalette): seq[string] =
  ## Every class the palette offers, in tab order.
  for tab in paletteTabs:
    for cls in tab.classes:
      if cls.known: result.add cls

const filterHeight* = 24'f32          ## the filter edit above the tree

func filtering*(p: ComponentPalette): bool = p.filter.text.strip.len > 0

proc matches*(p: ComponentPalette): seq[string] =
  ## The classes the tree shows now (all of them without a filter), in tab order.
  for (n, node) in p.nodes: result.add n

proc nodeOf(p: ComponentPalette, className: string): TreeNode =
  for (n, node) in p.nodes:
    if n == className: return node

proc highlight(p: ComponentPalette, className: string) =
  ## Moves the highlight (the tree's selection) to `className`.
  p.highlighted = className
  let node = p.nodeOf(className)
  if node != nil and p.tree.selected != node:
    p.tree.selected = node
    discard p.tree.ensureVisible(node)

proc reset*(p: ComponentPalette) =
  ## Back to the pointer (does not call `onCancel`).
  if p.picked.len == 0: return
  p.picked = ""
  if not p.filtering:
    p.highlighted = ""
    p.tree.clearSelection()

proc pick*(p: ComponentPalette, className: string) =
  ## What a click on `className` does ("" = the pointer).
  if className.len == 0 or className == p.picked:
    let wasPicking = p.picked.len > 0
    p.reset()
    if wasPicking and p.onCancel != nil: p.onCancel()
  elif className.known:
    p.picked = className
    p.highlight(className)
    if p.onPick != nil: p.onPick(className)

proc buttonRect*(p: ComponentPalette, className: string): RectF =
  ## Where the class's row is, in form coordinates (tests and screenshots);
  ## empty when the filter hides it.
  let node = p.nodeOf(className)
  if node == nil: return
  discard p.tree.ensureVisible(node)
  let r = p.tree.nodeRect(node)
  let l = p.tree.labelRect(node)
  let o = p.tree.clientToForm(pointF(l.x, r.y))
  rectF(o.x, o.y, l.w, r.h)

proc rebuild(p: ComponentPalette) =
  ## Fills the tree with the categories and the classes that fit the filter.
  let q = p.filter.text.strip.toLowerAscii
  p.building = true
  p.tree.beginUpdate()
  p.tree.items.clear()
  p.nodes.setLen 0
  for tab in paletteTabs:
    var cat: TreeNode = nil
    for cls in tab.classes:
      if not cls.known: continue
      if q.len > 0 and q notin cls.toLowerAscii and q notin cls.keywordsOf: continue
      if cat == nil:
        cat = p.tree.items.addChild(nil, tab.name)
        cat.tag = 1                                  # a category, not a class
      let leaf = cat.addChild(cls)
      leaf.imageIndex = p.iconIndex.iconOf(cls)
      leaf.selectedIndex = leaf.imageIndex
      p.nodes.add (cls, leaf)
    if cat != nil: cat.expanded = true
  p.tree.endUpdate()
  p.building = false

proc applyFilter*(p: ComponentPalette) =
  ## Shows the classes that contain the filter text (case-insensitive, in the
  ## class name or its search words, see `classKeywords`), or the whole tree
  ## again when the text is empty.
  let before = p.highlighted
  p.rebuild()
  let m = p.matches
  if p.filtering:
    p.highlight(if before in m: before elif m.len > 0: m[0] else: "")
  else:
    p.highlighted = ""
    if p.picked.len > 0: p.highlight(p.picked)

proc moveHighlight*(p: ComponentPalette, delta: int) =
  let m = p.matches
  if m.len == 0: return
  var i = m.find(p.highlighted)
  i = if i < 0: (if delta > 0: 0 else: m.len - 1) else: (i + delta + m.len) mod m.len
  p.highlight(m[i])

proc clearFilter*(p: ComponentPalette) =
  p.filter.text = ""
  p.applyFilter()

proc focusFilter*(p: ComponentPalette) =
  p.filter.setFocus()
  p.filter.selectAll()

proc classAt(p: ComponentPalette, node: TreeNode): string =
  ## The class of a node ("" for a category or nil).
  if node != nil and node.tag == 0: node.text else: ""

proc newComponentPalette*(parent: Container, ide: ImageList, paletteImages: ImageList,
                          index: Table[string, int]): ComponentPalette =
  ## `ide` is kept for the call's compatibility (the pointer is a key, no longer
  ## a button); the class icons come from `makePaletteIcons`.
  result = ComponentPalette(iconIndex: index)
  let p = result
  p.root = newPanel(parent)
  p.root.borderStyle = pbNone
  p.filter = newEdit(p.root)
  p.filter.align = alTop
  p.filter.height = filterHeight
  p.filter.placeholder = "Filter components..."
  p.tree = newTreeView(p.root)
  p.tree.align = alClient
  p.tree.readOnly = true
  p.tree.images = paletteImages
  p.tree.showLines = false
  p.rebuild()
  p.tree.onChange = proc(sender: Control, node: TreeNode) =
    let cls = p.classAt(node)
    if not p.building and cls.len > 0: p.highlighted = cls
  p.tree.onMouseDown = proc(sender: Control, button: MouseButton, shift: ShiftState,
                            x, y: float32) =
    if button != mbLeft or ssDouble in shift: return    # the first click of a double click picked
    let (node, part) = p.tree.hitTestAt(pointF(x, y))
    let cls = p.classAt(node)
    if cls.len > 0 and part in {thIcon, thLabel}: p.pick(cls)
  p.tree.onKeyDown = proc(sender: Control, key: var Key, shift: ShiftState) =
    if shift != {}: return
    if key == keyEnter:
      let cls = p.classAt(p.tree.selected)
      if cls.len == 0: return
      p.pick(cls)
    elif key == keyEscape:
      p.pick("")
    else: return
    key = Key(0)
  p.filter.onChange = proc(sender: Control) = p.applyFilter()
  p.filter.onKeyDown = proc(sender: Control, key: var Key, shift: ShiftState) =
    if shift != {}: return
    if key == keyDown: p.moveHighlight(1)
    elif key == keyUp: p.moveHighlight(-1)
    elif key == keyEnter:
      if p.highlighted.len > 0:
        if p.onDrop != nil: p.onDrop(p.highlighted)
        elif p.onPick != nil: p.pick(p.highlighted)
    elif key == keyEscape:
      p.clearFilter()
      if p.onLeave != nil: p.onLeave()
    else: return
    key = Key(0)
