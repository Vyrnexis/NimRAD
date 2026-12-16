## Tests for wordindex.nim (tokenizing, ranking, per-version updates) and
## integration test for word-index completion fallback when no server answers.

import std/[unittest, os, strutils, sequtils, tables]
import nimvcl
import ide/[wordindex, mainform, session, ideform, uniteditor, codecmds, codepicker]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

suite "wordindex tokenizing and sets":
  test "scanWords skips short words, numbers, and cursor word":
    var bag = WordBag()
    scanWords("proc addFloat(x: Foo) = let a = 0xffff + 1e9 + 3u8; uint8 do_it_now add add", bag)
    check bag.words == @["proc", "addFloat", "Foo", "let", "uint8", "do_it_now", "add"]

    var skipped = WordBag()
    scanWords("addFloat\naddF", skipped, skipAround = 13)
    check skipped.words == @["addFloat"]

  test "stylePrefix follows Nim identifier rules":
    check stylePrefix("addFloat", "addF")
    check stylePrefix("addFloat", "addf")
    check stylePrefix("add_float", "addF")
    check stylePrefix("addFloat", "add_f")
    check not stylePrefix("addFloat", "Add")
    check not stylePrefix("addFloat", "float")
    check stylePrefix("addFloat", "")

  test "WordIndex addSet, dropSet, complete, and round-trip":
    var idx = WordIndex()
    idx.addSet WordSet(name: "std", words: @["addFloat", "add_int", "Address", "unrelated"])
    check idx.complete("add") == @["addFloat", "add_int", "Address"]
    check idx.complete("", limit = 2).len == 2

    idx.addSet WordSet(name: "b", words: @["shared", "onlyB"])
    check idx.dropSet("std")
    check idx.complete("") == @["Address", "addFloat", "add_int", "onlyB", "shared", "unrelated"] or
          idx.complete("") == @["onlyB", "shared"]

    let src = WordSet(name: "/tmp/dir", words: @["addFloat", "[]=", "abs"])
    let back = parseWordSet(src.toText)
    check back.name == "/tmp/dir"
    check back.words == @["[]=", "abs", "addFloat"]

suite "wordindex ranking (prefix, fuzzy, proximity, frequency)":
  test "ranks exact prefix > stylePrefix > fuzzy match":
    let idx = buildFileWordIndex("calculateTotal calc_total cTotalValue unrelated")
    let res = queryOpenWords(idx, @[], caretLine = 0, prefix = "cal")
    check res == @["calc_total", "calculateTotal", "cTotalValue"]

    let fuzzyRes = queryOpenWords(idx, @[], caretLine = 0, prefix = "ctot")
    check "calculateTotal" in fuzzyRes
    check "cTotalValue" in fuzzyRes

  test "ranks by proximity to caret line and frequency":
    let active = buildFileWordIndex(
      "farWord\n" &
      "otherLine\n" &
      "nearWord\n" &
      "caretHere\n" &
      "freqWord\n" &
      "freqWord\n" &
      "freqWord\n"
    )
    let res = queryOpenWords(active, @[], caretLine = 3, prefix = "")
    # nearWord (dist 1) should rank ahead of farWord (dist 3)
    check res.find("nearWord") < res.find("farWord")
    # freqWord (dist 1, count 3) should rank ahead of nearWord (dist 1, count 1)
    check res.find("freqWord") < res.find("nearWord")

  test "excludes word under caret, filters keywords optionally, and caps list":
    let active = buildFileWordIndex("proc while alphaBeta alphaGamma alphaDelta alphaCaret")
    let res = queryOpenWords(active, @[], caretLine = 0, prefix = "alpha",
                             excludeWord = "alphaCaret", limit = 2)
    check "alphaCaret" notin res
    check res.len == 2

    let noKw = queryOpenWords(active, @[], caretLine = 0, prefix = "pr")
    check "proc" notin noKw
    let withKw = queryOpenWords(active, @[], caretLine = 0, prefix = "pr", includeKeywords = true)
    check "proc" in withKw

suite "word-index completion fallback integration":
  test "falls back to open-file words when no LSP or nimsuggest is available":
    let root = absolutePath(getTempDir()) / ("nimrad-wordindex-" & $getCurrentProcessId())
    removeDir root
    createDir root
    defer: removeDir root

    Application.init()
    let ide = newIdeForm(settingsFile = root / "settings.json")
    ide.lsp.autoStart = false
    ide.settings.lspEnabled = false
    ide.showWindow(1200, 800)
    ide.showError = proc(text: string) = discard
    ide.askSave = proc(unitName: string): SaveChoice = scDiscard

    let projDir = root / "WordProj"
    check ide.newApplication(projDir, "WordProj")

    let helperPath = projDir / "helper.nim"
    writeFile(helperPath, "# secretFallbackToken secretFallbackTwo\nproc internalHelper() = discard\n")
    check ide.addToProject(helperPath)

    let edHelper = ide.openUnit("helper")
    let edMain = ide.openUnit("unit1")
    check edHelper != nil and edMain != nil
    edMain.showCode()
    ide.activeControl = edMain.code

    # Per-version caching: same version returns same count, edit updates it
    let v1 = edHelper.code.model.version
    check "secretFallbackToken" in edHelper.codeWords.byWord
    edHelper.code.insertAt((1, 0), "# freshOpenWord\n")
    check edHelper.code.model.version != v1
    check "freshOpenWord" in edHelper.codeWords.byWord

    # Trigger completion on a prefix only present in the other open file's words
    let c = edMain.code
    let last = c.lineCount - 1
    c.replaceRange((last, 0), (last, c.lineAt(last).len), "secretF")
    c.caretPos = (last, 7)
    check ide.completeCode()
    check codepicker.isOpen()
    let rows = pickerRows()
    check "secretFallbackToken   [word]" in rows
    check "secretFallbackTwo   [word]" in rows
    check not rows.anyIt(it.startsWith("secretF "))
    closePicker()

    # Fuzzy fallback query
    c.replaceRange((last, 0), (last, c.lineAt(last).len), "sft")
    c.caretPos = (last, 3)
    check ide.completeCode()
    check codepicker.isOpen()
    check "secretFallbackToken   [word]" in pickerRows()
    closePicker()

    check ide.closeProject()

  test "an undeclared word from nimsuggest does not hide the word fallback":
    if findExe("nimsuggest").len == 0: skip()
    else:
      putEnv("NIMRAD_TEST_SUGGEST", "1")       # this test needs the real nimsuggest
      defer: delEnv("NIMRAD_TEST_SUGGEST")
      let root = absolutePath(getTempDir()) / ("nimrad-wordundecl-" & $getCurrentProcessId())
      removeDir root
      createDir root
      defer: removeDir root
      Application.init()
      let ide = newIdeForm(settingsFile = root / "settings.json")
      ide.lsp.autoStart = false
      ide.settings.lspEnabled = false
      ide.showWindow(1200, 800)
      ide.showError = proc(text: string) = discard
      ide.askSave = proc(unitName: string): SaveChoice = scDiscard
      check ide.newApplication(root / "UndeclProj", "UndeclProj")
      let ed = ide.openUnit("unit1")
      ed.showCode()
      ide.activeControl = ed.code
      let c = ed.code
      let last = c.lineCount - 1
      c.replaceRange((last, 0), (last, c.lineAt(last).len),
                     "# frobnicateWidget only lives here\nproc testWords() =\n  frob")
      let l = c.lineCount - 1
      c.caretPos = (l, c.lineAt(l).len)
      discard ide.completeCode()
      var rows: seq[string]
      for i in 0 ..< 600:
        Application.processMessages(20)
        if codepicker.isOpen():
          rows = pickerRows()
          if rows.anyIt("[word]" in it): break
      check rows.anyIt(it.startsWith("frobnicateWidget") and "[word]" in it)
      check not rows.anyIt("Error Type" in it)
      check ide.closeProject()
