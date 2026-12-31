import std/[os, strutils, unittest]
from std/unicode import validateUtf8
when defined(posix):
  import std/posix
import ide/[aihistory, projlock, sha1hex]

proc withTempDir(name: string, body: proc(tmp: string)) =
  let tmp = getTempDir() / ("nimrad_aihistory_" & name & "_" & $getCurrentProcessId())
  removeDir(tmp)
  createDir(tmp)
  try:
    body(tmp)
  finally:
    removeDir(tmp)

proc historyFilePath(base, project, id: string): string =
  result = base / "ai-history" / projectKey(project) / (id & ".nif")

suite "aihistory":
  test "create, append, load, and special character round-trip":
    withTempDir("basic") do (tmp: string):
      let base = tmp / "state"
      let proj = tmp / "proj"
      createDir(proj)

      var h = History()
      saveTurn(base, proj, h, "hello \"world\"\nline2\t\\path\x01\x7f", "reply (ok) café 🚀")
      check h.id.len == 32
      check h.turns.len == 1

      saveTurn(base, proj, h, "second prompt", "second\r\nanswer")
      check h.turns.len == 2

      let loaded = loadHistory(base, proj, h.id)
      check loaded.id == h.id
      check loaded.turns == h.turns

      let path = historyFilePath(base, proj, h.id)
      check fileExists(path)
      let lines = readFile(path).splitLines()
      # Two record lines + trailing empty string after final '\n'
      check lines.len == 3
      check lines[0].startsWith("(turn 0 ")
      check lines[1].startsWith("(turn 1 ")
      check lines[2] == ""

      when defined(posix):
        let fMode = getFilePermissions(path)
        check fpGroupRead notin fMode
        check fpOthersRead notin fMode
        check fpGroupWrite notin fMode
        check fpOthersWrite notin fMode

  test "empty id with fork turns creates new history":
    withTempDir("fork") do (tmp: string):
      let base = tmp / "state"
      let proj = tmp / "proj"
      createDir(proj)

      var forked = History(
        id: "",
        turns: @[
          (prompt: "p0", answer: "a0"),
          (prompt: "p1", answer: "a1")
        ]
      )
      saveTurn(base, proj, forked, "p2", "a2")
      check forked.id.len == 32
      check forked.turns.len == 3

      let loaded = loadHistory(base, proj, forked.id)
      check loaded.id == forked.id
      check loaded.turns.len == 3
      check loaded.turns[0] == (prompt: "p0", answer: "a0")
      check loaded.turns[1] == (prompt: "p1", answer: "a1")
      check loaded.turns[2] == (prompt: "p2", answer: "a2")

  test "per-project isolation":
    withTempDir("isolation") do (tmp: string):
      let base = tmp / "state"
      let projA = tmp / "projA"
      let projB = tmp / "projB"
      createDir(projA)
      createDir(projB)

      var h = History()
      saveTurn(base, projA, h, "alpha secret", "alpha answer")

      expect IOError:
        discard loadHistory(base, projB, h.id)
      check searchHistory(base, projB, "alpha") == ""
      check searchHistory(base, projA, "alpha").contains(h.id)

  test "search returns plain ids and snippets":
    withTempDir("search") do (tmp: string):
      let base = tmp / "state"
      let proj = tmp / "proj"
      createDir(proj)

      var h1 = History()
      saveTurn(base, proj, h1, "How do I configure NimRAD?", "Use config.nims for paths.")
      var h2 = History()
      saveTurn(base, proj, h2, "unrelated topic", "nothing here")

      let hitPrompt = searchHistory(base, proj, "nimrad")
      check hitPrompt.contains(h1.id & ": ")
      check not hitPrompt.contains(h2.id)

      let hitAnswer = searchHistory(base, proj, "CONFIG.NIMS")
      check hitAnswer.contains(h1.id & ": ")
      check hitAnswer.toLowerAscii().contains("config.nims")

      let allRes = searchHistory(base, proj, "")
      check allRes.contains(h1.id & ": ")
      check allRes.contains(h2.id & ": ")

      check searchHistory(base, proj, "nonexistent-needle-xyz") == ""

      # Snippet cuts must not split a UTF-8 character.
      var h3 = History()
      saveTurn(base, proj, h3, "x" & repeat("é", 60) & "needle" & repeat("é", 60), "ok")
      for query in ["", "needle"]:
        check validateUtf8(searchHistory(base, proj, query)) == -1

  test "validation rejects bad ids, paths, unloaded handles, and oversized fields":
    withTempDir("validate") do (tmp: string):
      let base = tmp / "state"
      let proj = tmp / "proj"
      createDir(proj)

      for badId in ["", "../escape", "a/b", "a\\b", "Upper", "-dash", ".hidden",
                    repeat("a", MaxIdLen + 1)]:
        expect ValueError:
          discard loadHistory(base, proj, badId)

      expect ValueError:
        var h = History()
        saveTurn("", proj, h, "p", "a")
      expect ValueError:
        var h = History()
        saveTurn(base, "", h, "p", "a")
      expect ValueError:
        var h = History()
        saveTurn(base, "proj\0bad", h, "p", "a")

      expect ValueError:
        var h = History()
        saveTurn(base, proj, h, repeat("x", MaxFieldBytes + 1), "a")

      var fabricated = History(id: "abc123")
      expect IOError:
        saveTurn(base, proj, fabricated, "p", "a")
      expect IOError:
        deleteHistory(base, proj, fabricated)

      var tooMany = History()
      for i in 0 ..< MaxTurns:
        tooMany.turns.add((prompt: "p", answer: "a"))
      expect ValueError:
        saveTurn(base, proj, tooMany, "overflow", "a")

  test "partial write and corruption handling":
    withTempDir("corrupt") do (tmp: string):
      let base = tmp / "state"
      let proj = tmp / "proj"
      createDir(proj)

      var h = History()
      saveTurn(base, proj, h, "first", "one")
      saveTurn(base, proj, h, "second", "two")
      let path = historyFilePath(base, proj, h.id)
      let clean = readFile(path)

      # Truncated trailing line without newline -> valid prefix preserved and repaired on save.
      writeFile(path, clean & "(turn 2 \"partial")
      var recovered = loadHistory(base, proj, h.id)
      check recovered.turns.len == 2
      saveTurn(base, proj, recovered, "third", "three")
      let reloaded = loadHistory(base, proj, h.id)
      check reloaded.turns.len == 3
      check reloaded.turns[2] == (prompt: "third", answer: "three")

      # Corrupt trailing line with newline (bad checksum) -> valid prefix preserved.
      writeFile(path, readFile(path) & "(turn 3 \"bad\" \"val\" \"0000000000000000\")\n")
      let recovered2 = loadHistory(base, proj, h.id)
      check recovered2.turns.len == 3

      # Corrupt first record -> raises IOError; search skips it.
      let corruptPath = path.parentDir / "bad001.nif"
      writeFile(corruptPath, "not a nif record\n")
      expect IOError:
        discard loadHistory(base, proj, "bad001")
      let sr = searchHistory(base, proj, "first")
      check sr.contains(h.id & ": ")
      check not sr.contains("bad001")

      # Corrupt middle record -> raises IOError.
      let lines = clean.splitLines()
      writeFile(path, "(turn 0 \"tampered\" \"one\" \"0000000000000000\")\n" & lines[1] & "\n")
      expect IOError:
        discard loadHistory(base, proj, h.id)

  test "pagination and confirmed removal of damaged history":
    withTempDir("pages") do (tmp: string):
      let proj = tmp / "project"
      createDir(proj)
      var h = History()
      for i in 0..20:
        h = History()
        saveTurn(tmp, proj, h, "question " & $i, "answer")
      check "/history +20" in searchHistory(tmp, proj, "")
      check searchHistory(tmp, proj, "", offset = 20).count(": ") == 1
      let path = historyFilePath(tmp, proj, h.id)
      writeFile(path, "damaged")
      check "unreadable" in searchHistory(tmp, proj, "") & searchHistory(tmp, proj, "", offset = 20)
      let damaged = loadHistory(tmp, proj, h.id, forDeletion = true)
      check damaged.damaged
      deleteHistory(tmp, proj, damaged)
      check not fileExists(path)

  test "multi-window stale append and delete protection":
    withTempDir("stale") do (tmp: string):
      let base = tmp / "state"
      let proj = tmp / "proj"
      createDir(proj)

      var h1 = History()
      saveTurn(base, proj, h1, "p0", "a0")
      var h2 = loadHistory(base, proj, h1.id)
      var lock = lockStore(historyFilePath(base, proj, h1.id).parentDir())
      expect IOError: saveTurn(base, proj, h2, "locked", "write")
      expect IOError: deleteHistory(base, proj, h2)
      expect IOError: savePlan(base, proj, h2.id, "locked")
      lock.release()
      savePlan(base, proj, h2.id, "plan")
      check loadPlan(base, proj, h2.id) == "plan"

      # Window 1 appends; window 2 stale append and stale delete must fail.
      saveTurn(base, proj, h1, "p1", "a1")
      expect IOError:
        saveTurn(base, proj, h2, "stale", "write")
      expect IOError:
        deleteHistory(base, proj, h2)

      let after = loadHistory(base, proj, h1.id)
      check after.turns.len == 2
      check after.turns[1] == (prompt: "p1", answer: "a1")

      # Reload window 2, window 1 deletes, then window 2 stale ops fail.
      h2 = loadHistory(base, proj, h1.id)
      deleteHistory(base, proj, h1)
      expect IOError:
        saveTurn(base, proj, h2, "after-delete", "a")
      expect IOError:
        deleteHistory(base, proj, h2)

      # Recreating a file with the same ID must not be deleted by stale h2.
      let path = historyFilePath(base, proj, h1.id)
      writeFile(path, "(turn 0 \"fresh\" \"copy\" \"0000000000000000\")\n")
      expect IOError:
        deleteHistory(base, proj, h2)
      check fileExists(path)

  when defined(posix):
    test "rejects symlinks at every level":
      withTempDir("symlink") do (tmp: string):
        let base = tmp / "state"
        let proj = tmp / "proj"
        let target = tmp / "target"
        createDir(proj)
        createDir(target)

        # Symlinked history file.
        var h = History()
        saveTurn(base, proj, h, "hello", "world")
        let pDir = historyFilePath(base, proj, h.id).parentDir
        let realTarget = target / "real.nif"
        writeFile(realTarget, readFile(historyFilePath(base, proj, h.id)))
        let linkFile = pDir / "linked01.nif"
        createSymlink(realTarget, linkFile)
        expect IOError:
          discard loadHistory(base, proj, "linked01")
        check not searchHistory(base, proj, "hello").contains("linked01")

        # Symlinked base directory.
        let symBase = tmp / "symbase"
        createSymlink(base, symBase)
        expect IOError:
          discard loadHistory(symBase, proj, h.id)
        expect IOError:
          discard searchHistory(symBase, proj, "hello")
        expect IOError:
          var hNew = History()
          saveTurn(symBase, proj, hNew, "x", "y")
        expect IOError:
          deleteHistory(symBase, proj, h)

        # Symlinked store directory.
        let base2 = tmp / "state2"
        createDir(base2)
        createSymlink(target, base2 / "ai-history")
        expect IOError:
          var hNew = History()
          saveTurn(base2, proj, hNew, "x", "y")
        expect IOError:
          discard searchHistory(base2, proj, "x")
