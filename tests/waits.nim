## Shared by the tests that wait for a worker, a process or a timer.
##
## A shared CI machine can stall for seconds, so never wait "about as long as it
## takes here": `waitUntil` returns as soon as the condition holds, and its limit
## only ends a test that hangs. To prove that something did not wait for a slow
## helper, let the helper take far longer than the limit that is checked.
import std/[monotimes, times]
import nimvcl

proc waitUntil*(cond: proc(): bool, seconds = 60.0): bool =
  ## Runs the UI until `cond` holds; false when it does not within `seconds`.
  let deadline = getMonoTime() + initDuration(milliseconds = int(seconds * 1000))
  while not cond():
    if getMonoTime() > deadline: return false
    Application.processMessages(10)
  true

proc pumpFor*(seconds: float) =
  ## Runs the UI for a fixed time: a chance for something unwanted to happen.
  discard waitUntil(proc(): bool = false, seconds)
