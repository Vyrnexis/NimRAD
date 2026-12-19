## Config files that define `release` or `danger` behind a Debug profile's back.
import std/[assertions, os, strutils, tempfiles]
import ide/[project, buildprofiles, configscan]

# the lines that define the build mode, in the spellings of nim.cfg and NimScript
for line in ["-d:release", "--define:release", "define:release", "d:danger", "--define: danger",
             "  -d:Release  # fast", "switch(\"define\", \"release\")", "switch(\"d\", \"danger\")",
             "switch(\"define\", \"release\") # on", "--d:release", "define = \"release\"".replace(" = ", ":"),
             "-d:release=false", "switch \"define\", \"release\"", "switch \"d\", \"danger\"",
             "when defined(linux): switch(\"d\", \"release\")", "if defined(x): switch \"define\", \"release\"",
             "when defined(x): --define:release", "when defined(x): -d:release",
             "echo 1; switch(\"define\", \"release\")", "@if linux: -d:release"]:
  doAssert line.definesModeInLine, line
# the lines that do not
for line in ["", "# -d:release", "-d:debug", "--opt:speed", "switch(\"opt\", \"speed\")", "-d:releases",
             "switch(\"nimcache\", \"x\")", "--nimcache:\"build/cache\"", "-d:foo=release",
             "switch(\"define\", \"foo\")", "echo \"-d:release\"", "--outdir:out", "@if release:",
             "switch \"define\", \"foo\"", "when defined(x): switch(\"opt\", \"speed\")", "myswitch(\"d\", \"release\")",
             "when defined(release):"]:
  doAssert not line.definesModeInLine, line

let root = createTempDir("nimrad-configscan-", "")
createDir root / "proj"
writeFile(root / "proj" / "app.nim", "echo 1\n")
let p = Project(filePath: root / "proj" / "app.nimproj", name: "app", mainFile: "app.nim", outputDir: "build")
doAssert p.configModeDefines.len == 0
doAssert p.configOverrideNotes(defaultDebugProfile()).len == 0

# nimcache, output folder and so on are overridden by NimRAD's own arguments: nothing to say
writeFile(root / "proj" / "nim.cfg", "--nimcache:\"x\"\n--outdir:\"y\"\n-o:\"z\"\n")
doAssert p.configOverrideNotes(defaultDebugProfile()).len == 0

writeFile(root / "proj" / "nim.cfg", "# comment\n--hints:off\n-d:release\n")
writeFile(root / "proj" / "config.nims", "switch(\"define\", \"danger\")\n")
writeFile(root / "proj" / "app.nims", "# --define:release\nswitch(\"opt\", \"speed\")\n")
writeFile(root / "nim.cfg", "define:release\n")                        # a folder above the project
let hits = p.configModeDefines
doAssert hits.len == 3, $hits
doAssert hits[0].file == root / "nim.cfg" and hits[0].line == 1
doAssert hits[1].file == root / "proj" / "nim.cfg" and hits[1].line == 3 and hits[1].text == "-d:release"
doAssert hits[2].file == root / "proj" / "config.nims"
let notes = p.configOverrideNotes(defaultDebugProfile())
doAssert notes.len == 3
doAssert "may enable release mode" in notes[1] and "'nim.cfg' line 3" in notes[1] and "Debug" in notes[1]
doAssert "does not evaluate" notin notes[1]          # no condition around that line
# the Release and Custom profiles are not told: the mode is theirs
doAssert p.configOverrideNotes(defaultReleaseProfile()).len == 0
doAssert p.configOverrideNotes(BuildProfile(id: "c", name: "C", buildMode: bmCustom)).len == 0
# the files named after the program are read as well
removeFile root / "nim.cfg"
removeFile root / "proj" / "nim.cfg"
removeFile root / "proj" / "config.nims"
writeFile(root / "proj" / "app.nim.cfg", "-d:danger\n")
writeFile(root / "proj" / "app.nims", "--d:release\n")
doAssert p.configModeDefines.len == 2
# a define inside a condition NimRAD does not evaluate says so and names it
writeFile(root / "proj" / "nim.cfg", "@if windows:\n  -d:release\n@end\n-d:danger\n")
writeFile(root / "proj" / "config.nims", "when defined(macosx) and not defined(ci):\n  switch(\"define\", \"release\")\nelse:\n  --define:danger\nswitch(\"define\", \"danger\")\n")
removeFile root / "proj" / "app.nim.cfg"
removeFile root / "proj" / "app.nims"
let cond = p.configModeDefines
doAssert cond.len == 5, $cond
doAssert cond[0].condition == "@if windows" and cond[0].line == 2, $cond[0]
doAssert cond[1].condition == "" and cond[1].line == 4, $cond[1]
doAssert cond[2].condition == "when defined(macosx) and not defined(ci)", $cond[2]
doAssert cond[3].condition.startsWith("else (after when defined(macosx)"), $cond[3]
doAssert cond[4].condition == "" and cond[4].line == 5, $cond[4]
let condNotes = p.configOverrideNotes(defaultDebugProfile())
doAssert "may enable release mode if its condition holds (@if windows;" in condNotes[0], condNotes[0]
doAssert "if its condition" notin condNotes[1]
removeDir root
