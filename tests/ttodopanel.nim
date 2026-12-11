## The To-Do panel: rows, jump callback and the context menu.
import std/[unittest, os]
import nimvcl
import ide/[todopanel, todoscan]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

Application.init()
let host = newForm(nil, 700, 400)
host.show()
let panel = newTodoPanel(host)
host.syncMetrics()

proc entry(text, file: string, line: int): TodoEntry =
  TodoEntry(item: TodoItem(marker: "TODO", text: text, line: line), unitName: "u", file: file)

proc popupOf(): PopupMenu =
  let pm = panel.list.popupMenu
  doAssert pm != nil
  pm.onPopup(pm)
  pm

suite "To-Do panel":
  test "rows follow the entries":
    panel.setEntries(@[entry("first", "/p/a.nim", 3), entry("second", "/p/b.nim", 9)])
    check panel.list.items.count == 2

  test "context menu: Jump to Item, Copy Item, separator, Refresh":
    let pm = panel.list.popupMenu
    check pm != nil
    check pm.items.count == 4
    check pm.items[0].caption == "&Jump to Item"
    check pm.items[1].caption == "&Copy Item"
    check pm.items[2].isSeparator
    check pm.items[3].caption == "&Refresh"

  test "enabled states follow the selection and the callbacks":
    panel.setEntries(@[entry("first", "/p/a.nim", 3), entry("second", "/p/b.nim", 9)])
    panel.list.itemIndex = -1
    panel.onJump = nil
    panel.onRefresh = nil
    var pm = popupOf()
    check not pm.items[0].enabled
    check not pm.items[1].enabled
    check not pm.items[3].enabled
    panel.onRefresh = proc() = discard
    panel.list.itemIndex = 1
    pm = popupOf()
    check not pm.items[0].enabled          # no jump callback
    check pm.items[1].enabled
    check pm.items[3].enabled
    panel.onJump = proc(file: string, line: int) = discard
    pm = popupOf()
    check pm.items[0].enabled

  test "Jump, Copy and Refresh act":
    panel.setEntries(@[entry("first", "/p/a.nim", 3), entry("second", "/p/b.nim", 9)])
    var jumped: seq[string]
    var refreshed = 0
    panel.onJump = proc(file: string, line: int) = jumped.add file.extractFilename & ":" & $line
    panel.onRefresh = proc() = inc refreshed
    panel.list.itemIndex = 1
    let pm = popupOf()
    pm.items[0].click()
    check jumped == @["b.nim:9"]
    pm.items[1].click()
    check Application.clipboard == "TODO: second"
    pm.items[3].click()
    check refreshed == 1
