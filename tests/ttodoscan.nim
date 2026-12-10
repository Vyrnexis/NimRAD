import std/unittest
import ide/todoscan

suite "todo comments":
  test "markers, priority, text":
    let r = scanTodos("let a = 1  # TODO: write tests\n# FIXME 2: crash\n#NOTE plain\nx # TODO\n")
    check r.len == 4
    check r[0].marker == "TODO" and r[0].text == "write tests" and r[0].line == 1 and r[0].priority == 0
    check r[1].marker == "FIXME" and r[1].priority == 2 and r[1].text == "crash" and r[1].line == 2
    check r[2].marker == "NOTE" and r[2].text == "plain"
    check r[3].text == "" and r[3].line == 4
  test "owner and Delphi syntax":
    let r = scanTodos("# TODO(me): a\n#[ TODO -oBob -cUI : b ]#\n## HACK - c\n")
    check r[0].owner == "me" and r[0].text == "a"
    check r[1].owner == "Bob" and r[1].category == "UI" and r[1].text == "b"
    check r[2].marker == "HACK" and r[2].text == "c"
  test "strings, other words and lower case are no markers":
    check scanTodos("let s = \"# TODO: no\"\n# TODOS later\n# NOTEBOOK\n# todo: lower\n# see TODO\n").len == 0
    check scanTodos("let s = \"\"\"\n# TODO: inside\n\"\"\"\n").len == 0
  test "multi-line block comments":
    let r = scanTodos("#[\nTODO: one\nplain\n]#\nproc f() = discard\n")
    check r.len == 1 and r[0].line == 2 and r[0].text == "one"
  test "priorities are positive numbers that fit":
    let r = scanTodos("# TODO 99999999999999999999 huge\n# TODO -1 a\n# TODO 0 b\n# TODO +2 c\n# TODO 3 d\n")
    check r.len == 5
    for i in 0 .. 3: check r[i].priority == 0
    check r[0].text == "99999999999999999999 huge"
    check r[3].text == "+2 c"
    check r[4].priority == 3 and r[4].text == "d"
  test "owner and category stop at a colon":
    let r = scanTodos("# TODO -oBob: a\n# TODO -oAnn -cUI:b\n")
    check r[0].owner == "Bob" and r[0].text == "a"
    check r[1].owner == "Ann" and r[1].category == "UI" and r[1].text == "b"
  test "only the block comment openers are stripped":
    check scanTodos("# [TODO] no\n#[ [NOTE] no ]#\n#[\n[HACK] no\n]#\n").len == 0
    let r = scanTodos("#[TODO: a]#\n##[ FIXME: b ]#\n##[ TODO: fix ]##\n")
    check r.len == 3 and r[0].text == "a" and r[1].marker == "FIXME"
    check r[2].marker == "TODO" and r[2].text == "fix"
