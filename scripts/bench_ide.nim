## Headless performance benchmark suite for key NimRAD IDE workloads.
##
## Usage:
##   SDL_VIDEO_DRIVER=offscreen SDL_RENDER_DRIVER=software \
##     nim c -d:release --hints:off --outdir:build/bench -r scripts/bench_ide.nim [--check]

import std/[algorithm, os, strutils, tempfiles, times, monotimes]
import nimvcl
import nimvcl/dsl/nfm
import nimvcl/controls/[inspector, codeedit]
import ide/[fuzzy, mainform, quickopen, session, uniteditor]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

type
  BenchResult = object
    name: string
    elapsedMs: float
    budgetMs: float
    detail: string

proc elapsedMsSince(t0: MonoTime): float =
  float((getMonoTime() - t0).inMicroseconds) / 1000.0

proc generateNifForm(numControls: int): string =
  result = "(.nif27)\n(form :BenchForm Form\n  (width 1024)\n  (height 768)\n  (caption \"Benchmark Form\")\n"
  for i in 0 ..< numControls:
    let col = i mod 8
    let row = i div 8
    let x = 16 + col * 120
    let y = 16 + row * 32
    case i mod 4
    of 0:
      result.add "  (object :lbl" & $i & " Label\n"
      result.add "    (left " & $x & ")\n"
      result.add "    (top " & $y & ")\n"
      result.add "    (width 100)\n"
      result.add "    (height 24)\n"
      result.add "    (caption \"Label " & $i & "\"))\n"
    of 1:
      result.add "  (object :edt" & $i & " Edit\n"
      result.add "    (left " & $x & ")\n"
      result.add "    (top " & $y & ")\n"
      result.add "    (width 110)\n"
      result.add "    (height 24)\n"
      result.add "    (text \"value_" & $i & "\"))\n"
    of 2:
      result.add "  (object :btn" & $i & " Button\n"
      result.add "    (left " & $x & ")\n"
      result.add "    (top " & $y & ")\n"
      result.add "    (width 100)\n"
      result.add "    (height 26)\n"
      result.add "    (caption \"Action " & $i & "\"))\n"
    else:
      result.add "  (object :chk" & $i & " CheckBox\n"
      result.add "    (left " & $x & ")\n"
      result.add "    (top " & $y & ")\n"
      result.add "    (width 110)\n"
      result.add "    (height 24)\n"
      result.add "    (caption \"Option " & $i & "\"))\n"
  result.add ")\n"

proc generateNimSource(targetLines: int): string =
  var lines = newSeqOfCap[string](targetLines)
  lines.add "## Generated benchmark Nim unit"
  lines.add "import std/[strutils, sequtils, tables, os]"
  lines.add ""
  lines.add "type"
  lines.add "  BenchItem* = object"
  lines.add "    id*: int"
  lines.add "    name*: string"
  lines.add "    active*: bool"
  lines.add ""
  var procIdx = 0
  while lines.len < targetLines:
    lines.add "proc computeItem" & $procIdx & "*(items: seq[BenchItem], factor: int): int ="
    lines.add "  ## Computes weighted score for benchmark item batch " & $procIdx
    lines.add "  var acc = 0"
    lines.add "  for i, it in items:"
    lines.add "    if it.active and it.name.len > 0:"
    lines.add "      acc += (it.id + i) * factor"
    lines.add "    else:"
    lines.add "      acc -= 1"
    lines.add "  result = acc"
    lines.add ""
    inc procIdx
  if lines.len > targetLines:
    lines.setLen(targetLines)
  lines.join("\n")

proc generateFuzzyCorpus(numItems: int): seq[string] =
  const prefixes = ["src/ide/", "src/controls/", "src/dialogs/", "tests/unit/", "scripts/tools/"]
  const stems = ["MainForm", "ObjectInspector", "UnitEditor", "CodeInsight",
                 "QuickOpen", "ProjectTree", "SymbolIndex", "BuildController",
                 "FormDesigner", "TerminalPanel"]
  result = newSeqOfCap[string](numItems)
  for i in 0 ..< numItems:
    let p = prefixes[i mod prefixes.len]
    let s = stems[(i div prefixes.len) mod stems.len]
    result.add p & "mod" & $(i mod 37) & "/" & s & $i & ".nim"

proc generateFuzzyQueries(numQueries: int): seq[string] =
  const baseQueries = [
    "MainForm", "oi", "ue", "ci", "qo", "pt", "si", "bc", "fd", "tp",
    "ide/main", "ctrl/insp", "mod12/Unit", "form.nim", "sym42", "quick",
    "build", "term", "CodeEdit", "TreeView"
  ]
  result = newSeqOfCap[string](numQueries)
  for i in 0 ..< numQueries:
    result.add baseQueries[i mod baseQueries.len]

proc generateQuickOpenProject(root: string, numFiles, numUnits, ignoredFiles: int): string =
  ## Creates a synthetic NimRAD project with `numFiles` `.nim` files in nested
  ## folders, `numUnits` registered project units, and an ignored `node_modules`
  ## tree with `ignoredFiles` files. Returns the `.nimproj` path.
  removeDir root
  createDir root
  writeFile(root / ".gitignore", "node_modules/\nbuild/\n*.tmp.nim\n")
  createDir(root / "build")
  writeFile(root / "build" / "stale.nim", "proc stale*() = discard\n")

  var unitBody = ""
  for k in 0 ..< 12:
    unitBody.add "proc helperStep" & $k & "*(a, b: int): int =\n"
    unitBody.add "  let tmp = a + b\n"
    unitBody.add "  result = tmp * " & $(k + 1) & "\n\n"

  var unitEntries = newSeqOfCap[string](numUnits)
  for i in 0 ..< numFiles:
    let pkg = i div 100
    let sub = (i div 10) mod 10
    let dir = root / "src" / ("pkg" & $pkg) / ("sub" & $sub)
    createDir(dir)
    let rel = "src/pkg" & $pkg & "/sub" & $sub & "/mod_" & $i & ".nim"
    var code = "## generated module " & $i & "\n"
    code.add "type\n  ItemRecord" & $i & "* = object\n    id*: int\n\n"
    code.add "proc computeValue" & $i & "*(x: int): int = x + 1\n\n"
    if i < numUnits:
      code.add unitBody
      unitEntries.add """{"name": "mod_""" & $i & """", "nim": """" & rel & """", "nfm": "", "isForm": false}"""
    writeFile(root / rel, code)

  writeFile(root / "benchproj.nim", "## main entry\necho \"bench\"\n")
  result = root / "benchproj.nimproj"
  writeFile(result, """{
  "formatVersion": 1,
  "name": "benchproj",
  "mainFile": "benchproj.nim",
  "outputDir": "build",
  "units": [""" & unitEntries.join(",\n    ") & """]
}""")

  let nPkgs = 50
  let perPkg = max(1, ignoredFiles div nPkgs)
  for pkg in 0 ..< nPkgs:
    let ndir = root / "node_modules" / ("dep" & $pkg) / "lib"
    createDir(ndir)
    for f in 0 ..< perPkg:
      writeFile(ndir / ("ignored_" & $f & ".nim"), "proc ignored" & $f & "*() = discard\n")

proc padRight(s: string, width: int): string =
  if s.len >= width: return s
  s & repeat(' ', width - s.len)

proc padLeft(s: string, width: int): string =
  if s.len >= width: return s
  repeat(' ', width - s.len) & s

proc typingLatency(): BenchResult =
  # Match the review probe: real change and caret hooks, excluding paint,
  # idle work and server responses. Only the first edit is a warm-up.
  let root = createTempDir("nimrad-typing-", "")
  defer: removeDir(root)
  putEnv("XDG_CONFIG_HOME", root)
  let ide = newIdeForm(settingsFile = root / "settings.json")
  ide.settings.lspEnabled = false
  ide.showWindow(1360, 860)
  ide.askSave = proc(name: string): SaveChoice = scDiscard
  doAssert ide.newApplication(root / "Bench", "Bench")
  let unit = ide.activeEditor
  doAssert unit.isForm
  unit.showCode()
  let code = unit.code
  ide.activeControl = code
  var src = ""
  for i in 0 ..< 3000:
    src.add "proc compute" & $i & "*(value: int): int =\n" &
      "  let doubled = value * 2\n  let offset = doubled + 1\n  result = offset\n\n"
  src.add "let finalValue = 42"
  code.text = src
  doAssert code.lineCount == 15_001
  code.caretPos = (15_000, "let final".len)
  var samples: array[20, float]
  doAssert code.replaceRange(code.caretPos, code.caretPos, "x")
  for sample in samples.mitems:
    let pos = code.caretPos
    let start = getMonoTime()
    let changed = code.replaceRange(pos, pos, "x")
    sample = elapsedMsSince(start)
    doAssert changed
  samples.sort()
  result = BenchResult(name: "Typing at end of 15,001-line file (p95)",
                       elapsedMs: samples[18], budgetMs: 10.0,
                       detail: "20 single-char edits")
  ide.close()

proc main() =
  let checkBudgets = "--check" in commandLineParams()

  Application.init()
  let host = newForm(nil, 1200, 800)
  host.show()
  host.syncMetrics()

  var results: seq[BenchResult] = @[]

  # 1. Large .nif form parse & load (200 controls)
  let nifText = generateNifForm(200)
  var loadedForm: Form
  let t1 = getMonoTime()
  loadedForm = loadNfm(nifText, nil, newNfmOptions(strict = true), "bench.nif")
  let ms1 = elapsedMsSince(t1)
  doAssert loadedForm != nil and loadedForm.componentCount >= 200,
    "Expected >= 200 components, got " & $loadedForm.componentCount
  results.add BenchResult(
    name: "Large .nif parse & load (200 controls)",
    elapsedMs: ms1,
    budgetMs: 250.0,
    detail: $loadedForm.componentCount & " components"
  )

  # 2. ObjectInspector bind & property refresh (200-control form, 50 refreshes)
  let insp = newObjectInspector(host)
  insp.align = alRight
  insp.width = 300
  var targets: seq[Component] = @[Component(loadedForm)]
  for c in loadedForm.components:
    targets.add c
  discard host.paintIfDirty()

  let t2 = getMonoTime()
  for i in 0 ..< 50:
    insp.inspect(targets[i mod targets.len])
    insp.refresh()
  discard host.paintIfDirty()
  let ms2 = elapsedMsSince(t2)
  results.add BenchResult(
    name: "ObjectInspector bind & refresh (50x)",
    elapsedMs: ms2,
    budgetMs: 250.0,
    detail: "50 binds + refreshes"
  )

  # 3. CodeEdit buffer load & Nim syntax highlight (5,000-line Nim unit)
  let nimSrc = generateNimSource(5000)
  let ed = newCodeEdit(host)
  ed.align = alClient
  ed.language = "nim"
  discard host.paintIfDirty()

  let t3 = getMonoTime()
  ed.text = nimSrc
  discard host.paintIfDirty()
  let ms3 = elapsedMsSince(t3)
  doAssert ed.lineCount == 5000, "Expected 5000 lines, got " & $ed.lineCount
  results.add BenchResult(
    name: "CodeEdit load & Nim highlight (5,000 lines)",
    elapsedMs: ms3,
    budgetMs: 500.0,
    detail: $ed.lineCount & " lines"
  )

  # 4. Fuzzy palette/quick-open search (1,000 items, 500 queries)
  let items = generateFuzzyCorpus(1000)
  let queries = generateFuzzyQueries(500)
  var matchCount = 0
  var scoreSum = 0

  let t4 = getMonoTime()
  for q in queries:
    for item in items:
      let m = pathMatch(q, item)
      if m.ok:
        inc matchCount
        scoreSum += m.score
  let ms4 = elapsedMsSince(t4)
  doAssert matchCount > 0 and scoreSum != 0
  results.add BenchResult(
    name: "Fuzzy quick-open search (1,000 x 500)",
    elapsedMs: ms4,
    budgetMs: 500.0,
    detail: $matchCount & " matches"
  )

  # 5. Quick Open cold: first results on 5,000-file project
  let qoRoot = getTempDir() / ("nimrad-bench-qo-" & $getCurrentProcessId())
  let projPath = generateQuickOpenProject(qoRoot, 5000, 200, 5000)
  var rows0, rows1: seq[string]
  var ms5 = 0.0
  putEnv("XDG_CONFIG_HOME", qoRoot)      # locks and histories: not among the user's own
  let ide = newIdeForm(settingsFile = qoRoot / "settings.json")
  ide.trustUnknown = true            # the project is made here: no question
  try:
    ide.lsp.autoStart = false
    ide.show()
    ide.syncMetrics()
    ide.showError = proc(text: string) = discard
    doAssert ide.openProject(projPath)
    resetAutoComplete()
    ide.askQuickOpen = proc(initialQuery: string,
                            search: proc(q: string): seq[QuickOpenItem]): tuple[ok: bool, item: QuickOpenItem] =
      for it in search(initialQuery):
        rows0.add formatQuickRow(it)
      for it in search("compute"):
        rows1.add formatQuickRow(it)
      (false, QuickOpenItem())
    let t5 = getMonoTime()
    discard ide.openQuickOpen("")
    ms5 = elapsedMsSince(t5)
    discard ide.closeProject()
  finally:
    removeDir(qoRoot)
  doAssert rows0.len == 100 and rows1.len == 100
  results.add BenchResult(
    name: "Quick Open cold: first results on 5,000-file project",
    elapsedMs: ms5,
    budgetMs: 100.0,
    detail: $rows0.len & "+" & $rows1.len & " visible rows"
  )
  results.add typingLatency()

  # Print aligned Markdown table
  let wName = 54
  let wTime = 11
  let wBudget = 11
  let wStatus = 8
  let wDetail = 24

  echo "| " & padRight("Benchmark", wName) &
       " | " & padLeft("Time (ms)", wTime) &
       " | " & padLeft("Budget (ms)", wBudget) &
       " | " & padRight("Status", wStatus) &
       " | " & padRight("Detail", wDetail) & " |"
  echo "| " & repeat('-', wName) &
       " | " & repeat('-', wTime - 1) & ":" &
       " | " & repeat('-', wBudget - 1) & ":" &
       " | " & repeat('-', wStatus) &
       " | " & repeat('-', wDetail) & " |"

  var failed = false
  for r in results:
    let ok = r.elapsedMs <= r.budgetMs
    if not ok:
      failed = true
    let status = if ok: "PASS" else: "FAIL"
    echo "| " & padRight(r.name, wName) &
         " | " & padLeft(formatFloat(r.elapsedMs, ffDecimal, 2), wTime) &
         " | " & padLeft(formatFloat(r.budgetMs, ffDecimal, 2), wBudget) &
         " | " & padRight(status, wStatus) &
         " | " & padRight(r.detail, wDetail) & " |"

  if checkBudgets and failed:
    quit(1)

main()
