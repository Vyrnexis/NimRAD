#!/usr/bin/env bash
# Run the whole test suite headless.
# Usage: scripts/test.sh [extra nim flags, e.g. -d:release]
# Each run builds into its own folder (build/tests/run-<pid>) with its own
# compiler cache, so two runs at the same time cannot clash. The folder is
# removed when all tests pass and kept (with logs) when one fails.
set -u
set -m 2>/dev/null || true
cd "$(dirname "$0")/.."
export SDL_VIDEO_DRIVER="${SDL_VIDEO_DRIVER:-offscreen}" SDL_RENDER_DRIVER="${SDL_RENDER_DRIVER:-software}"
out="build/tests/run-$$"
mkdir -p "$out"
flags=(--hints:off --warnings:off "$@" --outdir:"$out" --nimcache:"$out/cache")
fail=0
child=""
interrupted=0
# seconds one test program (build + run) may take; TEST_TIMEOUT overrides
test_timeout="${TEST_TIMEOUT:-900}"

stop_child() {
  local pid="$child"
  child=""
  [ -n "$pid" ] || return 0
  # Kill the child's process group (nim + gcc/cc1 + running test) when job
  # control placed it in its own group; fall back to the direct PID elsewhere.
  kill -TERM -- -"$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
  local i=0
  while [ $i -lt 20 ] && { kill -0 -- -"$pid" 2>/dev/null || kill -0 "$pid" 2>/dev/null; }; do
    sleep 0.05
    i=$((i + 1))
  done
  kill -KILL -- -"$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
}

cleanup_on_signal() {
  local sig="$1" code="$2"
  trap - INT TERM HUP
  interrupted=1
  stop_child
  if [ "$fail" = 0 ]; then
    rm -rf "$out"
  else
    rm -rf "$out/cache"
    echo "Interrupted ($sig); failed logs preserved in $out" >&2
  fi
  exit "$code"
}

trap 'cleanup_on_signal INT 130' INT
trap 'cleanup_on_signal TERM 143' TERM
trap 'cleanup_on_signal HUP 129' HUP

for f in tests/t*.nim; do
  name=$(basename "$f" .nim)
  nim c "${flags[@]}" -r "$f" < /dev/null > "$out/$name.log" 2>&1 &
  child=$!
  # A test that hangs must name itself instead of holding the whole run until
  # the CI job times out. Polling keeps this portable (macOS has no `timeout`).
  waited=0
  timed_out=0
  while kill -0 "$child" 2>/dev/null; do
    if [ "$waited" -ge "$test_timeout" ]; then
      timed_out=1
      echo "TIMEOUT $name after ${test_timeout}s; processes:"
      ps -ax -o pid,ppid,stat,etime,command 2>/dev/null | grep -v 'ps -ax' | tail -n 40
      echo "----- last 40 lines of $name.log -----"; tail -n 40 "$out/$name.log"
      stop_child
      break
    fi
    sleep 1
    waited=$((waited + 1))
  done
  if [ "$timed_out" = 1 ]; then
    child=""
    echo "FAIL  $name  (timed out; see $out/$name.log)"; fail=1
  elif wait "$child"; then
    child=""
    echo "ok    $name"
  else
    child=""
    [ "$interrupted" = 0 ] || break
    echo "FAIL  $name  (see $out/$name.log)"; fail=1
    # CI keeps no artifacts: show why it failed (the failed checks and the end)
    if [ -n "${CI:-}" ]; then
      grep -n -B2 -A12 '\[FAILED\]\|Check failed\|Error:' "$out/$name.log" | head -80
      echo "----- last 40 lines of $name.log -----"; tail -n 40 "$out/$name.log"
    fi
  fi
done
if [ "$fail" = 0 ]; then rm -rf "$out"; fi
exit "$fail"
