## Shared by the tests that run a built program: sets the headless SDL drivers
## in this process (inherited by the child) instead of using a `VAR=x cmd`
## shell prefix, which cmd.exe does not understand.
import std/[os, osproc]

proc headlessCmd*(cmd: string): tuple[output: string, exitCode: int] =
  if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
  putEnv("SDL_RENDER_DRIVER", "software")
  execCmdEx(cmd)   # stderr is merged into the output by default

proc removeSmokeProjects*(root: string) =
  ## Windows may briefly retain an executable after the smoke process exits.
  ## Retry sharing/lock violations only. Persistent failures still fail CI.
  when defined(windows):
    for delay in [25, 50, 100, 200, 400, 800]:
      try:
        removeDir(root)
        return
      except OSError as err:
        if err.errorCode notin [32'i32, 33'i32]: raise
        sleep(delay)
  removeDir(root)
