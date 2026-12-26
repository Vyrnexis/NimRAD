## NimRAD, a Delphi 7-like RAD IDE for Nim built on nimvcl.
##
## Usage:
##
##     nimrad                 start the IDE (opens the last project or folder)
##     nimrad --project PATH  start the IDE with project file or folder PATH
##     nimrad FILE.nimproj    the same (what a file association passes)
##     nimrad FILE.nim        open a source file with the folder it belongs to
##     nimrad DIR             open an existing directory as a folder project (e.g. `.`)
##     nimrad --nimvcl-path   print the nimvcl source folder projects are built with
##
## The scripted session that makes the screenshots of the documentation is not
## part of the program: see `scripts/docshots.nim`.

import std/os
import nimvcl
when defined(linux): import ide/ideaccessibility
import ide/[mainform, nimvclpath, ideconfig, toolchain]

const usage = """NimRAD
  nimrad                start the IDE
  nimrad --project PATH start the IDE and open project file or folder PATH
  nimrad FILE.nimproj   the same (.nimproj file)
  nimrad FILE.nim       open a source file with the folder it belongs to
  nimrad DIR            open an existing directory as a folder project (e.g. .)
  nimrad --nimvcl-path  print where nimvcl's source is found"""

proc main() =
  let args = commandLineParams()
  if args.len >= 1 and args[0] in ["-h", "--help"]:
    echo usage
  elif args.len >= 1 and args[0] == "--nimvcl-path":
    let p = detectNimvclSrc()
    if p.len == 0:
      stderr.writeLine NimvclNotFound
      quit 1
    echo p
  else:
    for problem in commandLineProblems(args): stderr.writeLine "nimrad: " & problem
    var project = projectArg(args)
    when defined(windows):
      # Windows looks for programs in the current folder first: after `nimrad .` a
      # nim.exe or git.exe in there would run before the question about its trust
      if project.len > 0: project = absolutePath(project)
      try: setCurrentDir(getHomeDir())
      except OSError: discard
    discard migrateLegacySettings()
    warmToolchain()                  # `nim dump` runs in the background, not on first use
    Application.init()
    Application.appId = "org.vyrnexis.nimrad"
    let ide = newIdeForm()
    ide.installErrorHandler()        # an unhandled error is reported, the work stays
    ide.startup(project = project)
    when defined(linux):
      let bridge = if getEnv("NIMRAD_ATSPI") == "1": ide.publishAccessibility() else: nil
      defer: bridge.close()
    Application.run(ide)

main()
