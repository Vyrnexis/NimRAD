## A stand-in for nimsuggest, compiled by tests/tnimsuggest.nim (a real
## executable, so the same tests run on Windows, macOS and Linux). Started like
## nimsuggest (`--stdin [options] <project>`). What it does comes from its own
## file name:
##
## - `answers` (or anything else): answers `def`, `sug`, `con` and `use`;
## - `silent`: reads commands and never answers;
## - `crashes`: crashes on the first command.
##
## It writes nimsuggest's banner, and a Windows-style `> ` prompt before
## reading each command (on every OS, so `stripPrompt` is always exercised).
## Next to the executable it appends "start <args>" to `starts.log` and every
## command (plus whether its dirty file existed) to `commands.log`. A `def`
## points to the place in `def-target.txt` (`file<TAB>line<TAB>col`) when
## that file exists, else to the position asked about. A `sug` answers
## `fakeAlpha`, `fakeAlbum` and `lineText`, whose signature is the text of the
## line asked about (from the dirty file when there is one).

import std/[os, strutils]

let exe = getAppFilename()
let dir = exe.parentDir
let mode = exe.extractFilename.changeFileExt("")

proc logTo(name, line: string) =
  let f = open(dir / name, fmAppend)
  f.writeLine(line)
  f.close()

logTo("starts.log", "start " & commandLineParams().join(" "))

proc crash() =
  stdout.write "SIGSEGV: Illegal storage access. (Attempt to read from nil?)\n"
  stdout.flushFile()
  quit 1

proc prompt() =
  stdout.write "> "
  stdout.flushFile()

proc answer(cmd: string) =
  let sp = cmd.find(' ')
  if sp < 0:
    stdout.write "\n"
    return
  let verb = cmd[0 ..< sp]
  let rest = cmd[sp + 1 .. ^1]
  let q1 = rest.find('"')
  let q2 = rest.find('"', q1 + 1)
  let file = rest[q1 + 1 ..< q2]
  var dirty = ""
  var after = q2 + 1
  if rest.continuesWith(";\"", after):
    let q4 = rest.find('"', after + 2)
    dirty = rest[after + 2 ..< q4]
    after = q4 + 1
  let nums = rest[after + 1 .. ^1].split(':')
  let line = parseInt(nums[0])
  let col = parseInt(nums[1])
  logTo("commands.log", "dirty-exists=" & $(dirty.len > 0 and fileExists(dirty)))
  let text = try: readFile(if dirty.len > 0: dirty else: file) except IOError: ""
  let lines = text.splitLines
  let lineText = if line - 1 in 0 ..< lines.len: lines[line - 1].replace('\t', ' ') else: ""
  case verb
  of "def":
    var (tf, tl, tc) = (file, $line, $col)
    if fileExists(dir / "def-target.txt"):
      let t = readFile(dir / "def-target.txt").strip.split('\t')
      (tf, tl, tc) = (t[0], t[1], t[2])
    stdout.write "def\tskProc\tfake.target\tproc (x: int): int\t" & tf & "\t" & tl & "\t" &
                 tc & "\t" & escape("Finds \"it\".\nSecond line.") & "\t100\n"
  of "sug":
    stdout.write "sug\tskProc\tfake.fakeAlpha\tproc (a: int)\t" & file & "\t1\t5\t\"\"\t100\tPrefix\n"
    stdout.write "sug\tskProc\tfake.fakeAlbum\tproc ()\t" & file & "\t2\t5\t\"\"\t90\tPrefix\n"
    stdout.write "sug\tskVar\tfake.lineText\t" & lineText & "\t" & file & "\t" & $line & "\t" &
                 $col & "\t\"\"\t80\tPrefix\n"
  of "con":
    stdout.write "con\tskProc\tfake.call\tproc (a: int, b: string)\t" & file & "\t3\t5\t\"\"\t100\n"
    stdout.write "con\tskProc\tfake.call\tproc (s: string)\t" & file & "\t4\t5\t\"\"\t100\n"
  of "use":
    stdout.write "use\tskProc\tfake.target\tproc (x: int): int\t" & file & "\t" & $line & "\t" &
                 $col & "\t\"\"\t100\n"
    stdout.write "use\tskProc\tfake.target\tproc (x: int): int\t" & file & "\t" & $(line + 1) &
                 "\t" & $col & "\t\"\"\t100\n"
    stdout.write "use\tskVar\tfake.lineText\t" & lineText & "\t" & file & "\t" & $(line + 2) &
                 "\t" & $col & "\t\"\"\t100\n"
  else: discard
  stdout.write "\n"

stdout.write "usage: sug|con|def|use|dus|chk|mod|highlight|outline|known|project file.nim[:line[:column]]\n"
stdout.write "type 'quit' to quit\n"
stdout.write "type 'debug' to toggle debug mode on/off\n"
stdout.flushFile()

var cmd: string
prompt()
while stdin.readLine(cmd):
  cmd = cmd.strip(leading = false, chars = {'\r'})
  if cmd == "quit": quit 0
  logTo("commands.log", cmd)
  case mode
  of "silent": discard
  of "crashes": crash()
  else: answer(cmd)
  prompt()
