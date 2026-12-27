## NimRAD, a Delphi 7-like RAD IDE for Nim built on nimvcl.
##
## Usage:
##
##     nimrad                 start the IDE (opens the last project or folder)
##     nimrad --project PATH  start the IDE with project file or folder PATH
##     nimrad FILE.nimproj    the same (what a file association passes)
##     nimrad FILE.nim        open a source file with the folder it belongs to
##     nimrad FILE:LINE:COL   the same, with the caret there (also `FILE(LINE, COL)`)
##     nimrad DIR             open an existing directory as a folder project (e.g. `.`)
##     nimrad --new-window    do not use a window that is already open
##     nimrad --version       print the version
##     nimrad --nimvcl-path   print the nimvcl source folder projects are built with
##
## When a running window already has the project or folder (or, for a file, one
## that contains it), the command hands it over and exits (`ide/cliipc`).
##
## The scripted session that makes the screenshots of the documentation is not
## part of the program: see `scripts/docshots.nim`.

import std/os
import nimvcl
when defined(linux): import ide/ideaccessibility
import ide/[mainform, nimvclpath, ideconfig, ideform, toolchain, cliipc]

const usage = """NimRAD
  nimrad                start the IDE
  nimrad --project PATH start the IDE and open project file or folder PATH
  nimrad FILE.nimproj   the same (.nimproj file)
  nimrad FILE.nim       open a source file with the folder it belongs to
  nimrad FILE:LINE:COL  the same, with the caret there
  nimrad DIR            open an existing directory as a folder project (e.g. .)
  nimrad --new-window   do not use a window that is already open
  nimrad --version      print the version
  nimrad --nimvcl-path  print where nimvcl's source is found

A window that already has the project, folder or file is used when there is one."""

proc main() =
  let args = commandLineParams()
  if "-h" in args or "--help" in args:
    echo usage
  elif "--version" in args:
    echo "NimRAD ", AppVersion
  elif args.len >= 1 and args[0] == "--nimvcl-path":
    let p = detectNimvclSrc()
    if p.len == 0:
      stderr.writeLine NimvclNotFound
      quit 1
    echo p
  else:
    let problems = commandLineProblems(args)
    if problems.len > 0:
      for problem in problems: stderr.writeLine "nimrad: " & problem
      stderr.writeLine "see nimrad --help"
      quit 2
    var (project, line, col) = cliTarget(args)
    # first: a window that takes it makes the rest of the start unnecessary
    if project.len > 0 and "--new-window" notin args and
        askRunningWindow(absolutePath(project), line, col, getEnv("XDG_ACTIVATION_TOKEN")):
      return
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
    # before `startup`, whose questions (trust) can wait long: the window is there.
    # Files are refused while one is up; a shutdown hook stops the server
    startCliServer(ide)
    ide.startup(project = project, line = line, col = col)
    when defined(linux):
      let bridge = if getEnv("NIMRAD_ATSPI") == "1": ide.publishAccessibility() else: nil
      defer: bridge.close()
    Application.run(ide)

main()
