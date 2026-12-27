## Keeps a `TreeView` where the user has it when its nodes are built again.
## Rows are remembered by a caller-given key, never by index, because a rebuild
## may add or remove rows above the view.

import std/tables
import nimvcl

type
  ScrollAnchor* = object
    keys: seq[string]      ## the first visible row, then the rows following it
    x, y, offset: float64  ## `offset`: how far the first row is scrolled out

  NodeKey* = proc(n: TreeNode): string

proc addVisible(n: TreeNode, rows: var seq[TreeNode]) =
  rows.add n
  if n.expanded:
    for child in n.children: child.addVisible(rows)

proc visibleNodes(tv: TreeView): seq[TreeNode] =
  ## The rows in order: nodes whose parents are all expanded.
  result = @[]
  for n in tv.items.topNodes: n.addVisible(result)

proc scrollAnchor*(tv: TreeView, keyOf: NodeKey): ScrollAnchor =
  ## Call before the nodes are cleared.
  result = ScrollAnchor(x: tv.scrollPosX, y: tv.scrollPosY)
  let ih = float64(tv.itemHeight)
  let top = int(result.y / ih)
  result.offset = result.y - float64(top) * ih
  let rows = tv.visibleNodes()
  for i in top ..< rows.len: result.keys.add keyOf(rows[i])

proc restoreScroll*(tv: TreeView, a: ScrollAnchor, keyOf: NodeKey) =
  ## Call after the rebuild and after the selection is set (which scrolls to it):
  ## puts the first remembered row that still exists back at the top. With none
  ## left the old pixel position is used.
  let rows = tv.visibleNodes()
  var rowOf = initTable[string, int]()
  for i, n in rows: rowOf[keyOf(n)] = i
  for k, key in a.keys:
    if key in rowOf:
      let offset = if k == 0: a.offset else: 0.0
      tv.scrollTo(a.x, float64(rowOf[key]) * float64(tv.itemHeight) + offset)
      return
  tv.scrollTo(a.x, a.y)
