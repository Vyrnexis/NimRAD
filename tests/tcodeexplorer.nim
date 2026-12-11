## The Code Explorer: the context menu (Jump to Symbol, Copy Symbol Name,
## Refresh) follows the selected node.
import std/[unittest, os]
import nimvcl
import ide/[codeexplorer, codeoutline, icons]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

Application.init()
let host = newForm(nil, 400, 400)
let x = newCodeExplorer(host, makeIdeIcons())

proc popup() = x.menu.onPopup(x.menu)

proc group(): TreeNode =
  for n in x.tree.items.topNodes: return n      # Types (1) comes first

suite "Code Explorer context menu":
  setup:
    x.onJump = nil
    x.onRefresh = nil
    x.setItems(@[OutlineItem(kind: okProc, name: "foo", line: 3, exported: true),
                 OutlineItem(kind: okType, name: "Bar", line: 7)])

  test "a group node enables Refresh only":
    x.onRefresh = proc() = discard
    x.tree.selected = group()
    popup()
    check not x.menu.items[0].enabled
    check not x.menu.items[1].enabled
    check x.menu.items[3].enabled

  test "a symbol node enables Jump and Copy; Refresh follows onRefresh":
    var jumped = 0
    x.onJump = proc(line: int) = jumped = line
    let sym = group().children[0]
    x.tree.selected = sym
    popup()
    check x.menu.items[0].enabled
    check x.menu.items[1].enabled
    check not x.menu.items[3].enabled
    x.menu.items[0].click()
    check jumped == x.items[sym.tag].line
    x.menu.items[1].click()
    check Application.clipboard == x.items[sym.tag].name

  test "Refresh calls onRefresh":
    var n = 0
    x.onRefresh = proc() = inc n
    popup()
    x.menu.items[3].click()
    check n == 1
