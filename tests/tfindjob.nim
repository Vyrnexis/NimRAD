import std/[assertions, monotimes, os, strutils, tempfiles, times]
import nimvcl
import ide/[findjob, findinfiles, project]

proc drain() =
  let deadline = getMonoTime() + initDuration(seconds = 60)
  while findJobRunning() and getMonoTime() < deadline:
    Application.processMessages(5)
  doAssert not findJobRunning()

proc exercise() =
  Application.init()
  let dir = createTempDir("nimrad-find-worker-", "")
  defer: removeDir(dir)
  defer: shutdownFindJob()
  let p = Project(filePath: dir / "app.nimproj", mainFile: "main.nim", outputDir: "build")
  writeFile(p.mainPath, "on disk")
  var input = searchInput(p, FindOptions(text: "snapshot", scope: fsFolder), true)
  input.addBuffer(p.mainPath, "snapshot snapshot", skCode)
  let ui = getThreadId()
  var replies = 0
  proc done(r: FindResult) =
    doAssert getThreadId() == ui
    doAssert r.error.len == 0 and r.hits.len == 1 and r.sources[0].spans.len == 2
    doAssert r.sources[0].original == "snapshot snapshot"
    inc replies
  proc stale(r: FindResult) =
    doAssert false, "cancelled reply reached the UI"

  for i in 0 ..< 20: startFindJob(input, stale)
  startFindJob(input, done)
  doAssert findJobRunning() and replies == 0
  drain()
  doAssert replies == 1
  startFindJob(input, stale)
  cancelFindJob()
  drain()
  startFindJob(input, stale)
  shutdownFindJob()
  doAssert not findJobRunning()
  startFindJob(input, done)
  drain()  # also delivers the old wakeup after shutdown
  doAssert replies == 2
  startFindJob(searchInput(p, FindOptions(text: "(", regex: true)), proc(r: FindResult) =
    doAssert "bad regular expression" in r.error
    inc replies)
  drain()
  doAssert replies == 3

exercise()
