import std/[os, unittest, algorithm, sequtils, strutils, times]
import ide/[gitignore, project, findinfiles]

proc ignored(patterns, key: string; isDir = false): bool =
  let f = parseIgnore(patterns, "")
  f != nil and isIgnored(@[f], key, isDir)

suite "gitignore patterns":
  test "comments, blanks, spaces and escapes":
    check parseIgnore("", "") == nil
    check parseIgnore("# comment\n\n   \n", "") == nil
    check ignored("\\#hash", "#hash")
    check ignored("trail   ", "trail")
    check ignored("trail\\ ", "trail ")
    check not ignored("trail\\ ", "trail")
    check ignored("bs\\\\   ", "bs\\")
    check ignored("crlf.log\r\n", "crlf.log")

  test "unanchored names match at any depth":
    check ignored("node_modules", "node_modules", isDir = true)
    check ignored("node_modules", "web/app/node_modules", isDir = true)
    check ignored("*.log", "a.log")
    check ignored("*.log", "deep/er/b.log")
    check not ignored("*.log", "a.log.txt")
    check not ignored("*.log", "logs")

  test "leading or middle slash anchors":
    check ignored("/build", "build", isDir = true)
    check not ignored("/build", "src/build", isDir = true)
    check ignored("doc/*.txt", "doc/a.txt")
    check not ignored("doc/*.txt", "doc/sub/a.txt")
    check not ignored("doc/*.txt", "x/doc/a.txt")

  test "many `**` in one pattern take no time":
    let deep = repeat("a/", 60) & "y"
    let t = epochTime()
    check not ignored(repeat("**/a/", 12) & "x", deep)
    check ignored(repeat("**/a/", 12) & "y", deep)
    check ignored("a/**/b/**/c", "a/b/x/b/z/c")
    check not ignored("a/**/b/**/c", "a/x/z/c")
    check ignored("a/**/b/**", "a/b/c")
    check not ignored("a/**/b/**", "a/b")
    check epochTime() - t < 2

  test "trailing slash matches directories only":
    check ignored("out/", "out", isDir = true)
    check ignored("out/", "src/out", isDir = true)
    check not ignored("out/", "out")
    check ignored("/out/", "out", isDir = true)

  test "wildcards and character classes":
    check ignored("?.c", "a.c")
    check not ignored("?.c", "ab.c")
    check not ignored("a*", "a/b")
    check ignored("[abc].nim", "b.nim")
    check not ignored("[abc].nim", "d.nim")
    check ignored("[!abc].nim", "d.nim")
    check ignored("[^abc].nim", "d.nim")
    check ignored("file[0-9].txt", "file7.txt")
    check not ignored("file[0-9].txt", "filex.txt")
    check ignored("[]x].md", "].md")
    check ignored("a[.md", "a[.md")
    check ignored("\\*star", "*star")
    check not ignored("\\*star", "xstar")
    check ignored("*.min.*", "app.min.js")

  test "double stars":
    check ignored("**/logs", "logs", isDir = true)
    check ignored("**/logs", "a/b/logs", isDir = true)
    check ignored("**/logs/debug.log", "x/logs/debug.log")
    check ignored("a/**/b", "a/b")
    check ignored("a/**/b", "a/x/y/b")
    check not ignored("a/**/b", "c/a/b")
    check ignored("abc/**", "abc/x")
    check ignored("abc/**", "abc/x/y")
    check not ignored("abc/**", "abc", isDir = true)
    check ignored("/**/", "sub", isDir = true)
    check ignored("foo**bar", "fooxbar")

  test "negation and last match wins":
    check not ignored("*.log\n!keep.log", "keep.log")
    check ignored("*.log\n!keep.log", "other.log")
    check ignored("!keep.log\n*.log", "keep.log")
    check ignored("\\!bang", "!bang")

  test "case sensitivity by platform":
    when defined(windows) or defined(macosx):
      check ignored("*.LOG", "a.log")
      check ignored("Build/", "build", isDir = true)
    else:
      check not ignored("*.LOG", "a.log")

  test "deeper ignore file overrides outer and scopes to its folder":
    let top = parseIgnore("*.tmp", "")
    let sub = parseIgnore("!keep.tmp\n/local", "pkg")
    check isIgnored(@[top, sub], "pkg/x.tmp", false)
    check not isIgnored(@[top, sub], "pkg/keep.tmp", false)
    check isIgnored(@[top], "keep.tmp", false)
    check isIgnored(@[top, sub], "pkg/local", false)
    check not isIgnored(@[top, sub], "local", false)
    check not isIgnored(@[top, sub], "pkg2/local", false)
    check not isIgnored(@[top, sub], "pkgx", false)

let base = expandFilename(getTempDir()) / ("nimrad-tgitignore-" & $getCurrentProcessId())

proc make(root: string; files: openArray[(string, string)]) =
  for (rel, text) in files:
    createDir(parentDir(root / rel))
    writeFile(root / rel, text)

proc projFiles(ws: string): seq[string] =
  let p = Project(filePath: ws / "app.nimproj", name: "app", mainFile: "main.nim")
  result = p.projectFiles(fsFolder).mapIt(it.relativePath(ws).replace('\\', '/'))
  result.sort()

removeDir(base)

suite "gitignore repo and workspace rules":
  test "repo .gitignore, nested .gitignore, and info/exclude":
    let ws = base / "repo"
    createDir(ws / ".git" / "info")
    make(ws, {
      ".git/info/exclude": "secret.nim\n",
      ".gitignore": "node_modules/\n/build\n*.gen.nim\n!keep.gen.nim\n",
      "main.nim": "", "secret.nim": "", "a.gen.nim": "", "keep.gen.nim": "",
      "node_modules/x/index.nim": "", "build/out.nim": "",
      "src/build/kept.nim": "",
      "src/.gitignore": "gen/\n!*.gen.nim\n",
      "src/gen/g.nim": "", "src/b.gen.nim": "", "src/c.nim": "",
      "web/node_modules/y.nim": "", "web/app.nim": ""})
    check projFiles(ws) == sorted(@[
      "keep.gen.nim", "main.nim", "src/b.gen.nim", "src/build/kept.nim",
      "src/c.nim", "web/app.nim"])

  test "file inside ignored directory cannot be re-included":
    let ws = base / "noback"
    createDir(ws / ".git")
    make(ws, {".gitignore": "dist/\n!dist/keep.nim\n", "dist/keep.nim": "", "a.nim": ""})
    check projFiles(ws) == @["a.nim"]

  test "trailing /** ignores contents so negation can re-include":
    let ws = base / "inside"
    createDir(ws / ".git")
    make(ws, {".gitignore": "abc/**\n!abc/keep.nim\n", "abc/keep.nim": "", "abc/drop.nim": ""})
    check projFiles(ws) == @["abc/keep.nim"]

  test "no repository: .gitignore still applies":
    let ws = base / "plain"
    make(ws, {".gitignore": "*.gen.nim\n", "a.gen.nim": "", "a.nim": ""})
    check projFiles(ws) == @["a.nim"]

  test "workspace inside parent repo inherits parent rules and info/exclude":
    let repo = base / "outer"
    createDir(repo / ".git" / "info")
    make(repo, {
      ".git/info/exclude": "*.bak.nim\n",
      ".gitignore": "*.tmp.nim\n/proj/top-only.nim\nproj/vendor/\n",
      "proj/.gitignore": "*.gen.nim\n",
      "proj/a.nim": "", "proj/a.tmp.nim": "", "proj/a.gen.nim": "", "proj/a.bak.nim": "",
      "proj/top-only.nim": "", "proj/vendor/v.nim": "", "proj/sub/top-only.nim": ""})
    check projFiles(repo / "proj") == @["a.nim", "sub/top-only.nim"]

  test "enclosing repo ignoring workspace root drops parent rules":
    let home = base / "home"
    createDir(home / ".git")
    make(home, {".gitignore": "*\n!.gitignore\n", "proj/a.nim": "", "proj/b.nim": ""})
    check projFiles(home / "proj") == @["a.nim", "b.nim"]

  test "nested .git resets outer rules and applies its own exclude":
    let ws = base / "nested"
    createDir(ws / ".git")
    createDir(ws / "lib" / ".git" / "info")
    make(ws, {
      ".gitignore": "*.gen.nim\n",
      "lib/.git/info/exclude": "*.skip.nim\n",
      "lib/notes.gen.nim": "", "lib/x.skip.nim": "", "lib/lib.nim": "", "top.gen.nim": ""})
    check projFiles(ws) == @["lib/lib.nim", "lib/notes.gen.nim"]

  test "worktree .git file resolves commondir info/exclude":
    let main = base / "wt-main"
    createDir(main / ".git" / "info")
    createDir(main / ".git" / "worktrees" / "wt")
    writeFile(main / ".git" / "info" / "exclude", "*.skip.nim\n")
    writeFile(main / ".git" / "worktrees" / "wt" / "commondir", "../..\n")
    let wt = base / "wt"
    make(wt, {".git": "gitdir: " & main / ".git" / "worktrees" / "wt" & "\n",
              "x.skip.nim": "", "x.nim": ""})
    check projFiles(wt) == @["x.nim"]

removeDir(base)
