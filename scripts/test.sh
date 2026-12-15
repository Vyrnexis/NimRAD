#!/usr/bin/env bash
# Run the whole test suite headless.
# Usage: scripts/test.sh [extra nim flags, e.g. -d:release]
# Each run builds into its own folder (build/tests/run-<pid>) with its own
# compiler cache, so two runs at the same time cannot clash. The folder is
# removed when all tests pass and kept (with logs) when one fails.
set -u
cd "$(dirname "$0")/.."
export SDL_VIDEO_DRIVER="${SDL_VIDEO_DRIVER:-offscreen}" SDL_RENDER_DRIVER="${SDL_RENDER_DRIVER:-software}"
out="build/tests/run-$$"
mkdir -p "$out"
flags=(--hints:off --warnings:off "$@" --outdir:"$out" --nimcache:"$out/cache")
fail=0
for f in tests/t*.nim; do
  name=$(basename "$f" .nim)
  if nim c "${flags[@]}" -r "$f" > "$out/$name.log" 2>&1; then
    echo "ok    $name"
  else
    echo "FAIL  $name  (see $out/$name.log)"; fail=1
    # CI keeps no artifacts: show why it failed (the failed checks and the end)
    if [ -n "${CI:-}" ]; then
      grep -n -B2 -A12 '\[FAILED\]\|Check failed\|Error:' "$out/$name.log" | head -80
      echo "----- last 40 lines of $name.log -----"; tail -n 40 "$out/$name.log"
    fi
  fi
done
if [ $fail = 0 ]; then rm -rf "$out"; fi
exit $fail
