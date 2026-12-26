#!/usr/bin/env bash
# Run the whole test suite headless (in parallel by default).
# Usage: scripts/test.sh [extra nim flags, e.g. -d:release] [test names, e.g. targs]
# tests/groups.txt names related IDE tests that are built into one program: each
# links the whole IDE, so that saves most of the time. A test given by name is
# built on its own; the name of a group runs that group.
# Set TEST_JOBS=N to control concurrency (default: CPU count; TEST_JOBS=1 for serial).
# Set TEST_TIMEOUT=N to override per-test timeout in seconds (default: 900).
# Set TEST_SHARD=I/N to run only part I of N (CI splits the suite over machines).
# tests/times.txt holds how long each program takes; the parts are split by it.
# Each worker slot reuses its own nimcache (build/tests/run-<pid>/cache-w<N>),
# so parallel workers never clash while still sharing compiled stdlib/nimvcl objects.
# Logs are kept on failure and removed when all tests pass.
set -u
cd "$(dirname "$0")/.."
export SDL_VIDEO_DRIVER="${SDL_VIDEO_DRIVER:-offscreen}" SDL_RENDER_DRIVER="${SDL_RENDER_DRIVER:-software}"
out="build/tests/run-$$"
mkdir -p "$out"
jobs="${TEST_JOBS:-$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo "${NUMBER_OF_PROCESSORS:-4}")}"
case "$jobs" in ''|*[!0-9]*|0) jobs=4 ;; esac
test_timeout="${TEST_TIMEOUT:-900}"
shard="${TEST_SHARD:-1/1}"
if ! [[ "$shard" =~ ^([1-9][0-9]?)/([1-9][0-9]?)$ ]] || ((BASH_REMATCH[1] > BASH_REMATCH[2])); then
  echo "TEST_SHARD must be I/N with 1 <= I <= N, not '$shard'" >&2; exit 2
fi
shard_index="${BASH_REMATCH[1]}" shard_count="${BASH_REMATCH[2]}"

nimflags=(); names=()
for a in "$@"; do
  case "$a" in -*) nimflags+=("$a");; *) names+=("$(basename "$a" .nim)");; esac
done
base_flags=(--hints:off --warnings:off -d:nimradTrustAll ${nimflags[@]+"${nimflags[@]}"} --outdir:"$out")

pids=()
interrupted=0

cleanup_on_signal() {
  local sig="$1" code="$2"
  trap - INT TERM HUP
  interrupted=1
  for p in "${pids[@]}"; do
    kill -TERM "$p" 2>/dev/null || true
  done
  sleep 0.2
  for p in "${pids[@]}"; do
    kill -KILL "$p" 2>/dev/null || true
  done
  rm -rf "$out"/cache-w*
  echo "Interrupted ($sig); partial logs preserved in $out" >&2
  exit "$code"
}

trap 'cleanup_on_signal INT 130' INT
trap 'cleanup_on_signal TERM 143' TERM
trap 'cleanup_on_signal HUP 129' HUP

wanted() {
  [ ${#names[@]} = 0 ] && return 0
  local n; for n in "${names[@]}"; do [ "$n" = "$1" ] && return 0; done
  return 1
}

# The members of group $1, or of all groups.
members_of() {
  sed -e 's/#.*//' -e 's/\r$//' tests/groups.txt | awk -F: -v g="${1:-}" 'NF == 2 && (g == "" || $1 == g) { print $2 }'
}

# Writes the program of a group: importing a test file runs it. Imports run before
# the code of the program, so the step before each file is a module too.
write_group() {
  local name="$1" t
  mkdir -p "$out/groups"
  for t in $(members_of "$name"); do
    printf 'import "../../../../tests/groupstep"\nnextTestFile("%s")\n' "$t" > "$out/groups/before_$t.nim"
    printf 'import "before_%s"\nimport "../../../../tests/%s"\n' "$t" "$t"
  done > "$out/groups/$name.nim"
  echo "echo \"$group_end\"" >> "$out/groups/$name.nim"
}
group_end="every file of the group ran"

group_note() {
  if [[ "$1" == "$out"/groups/* ]]; then echo "  ($(echo $(members_of "$2")))"; fi
}

run_one() {
  local f="$1" cache="$2"
  local name; name=$(basename "$f" .nim)
  local log="$out/$name.log"

  nim c "${base_flags[@]}" --nimcache:"$cache" -r "$f" < /dev/null > "$log" 2>&1 &
  local child=$!
  local waited=0 timed_out=0 started=$SECONDS
  while kill -0 "$child" 2>/dev/null; do
    if [ "$waited" -ge "$test_timeout" ]; then
      timed_out=1
      echo "TIMEOUT $name after ${test_timeout}s"
      echo "----- last 40 lines of $name.log -----"; tail -n 40 "$log"
      kill -TERM "$child" 2>/dev/null || true
      sleep 0.2
      kill -KILL "$child" 2>/dev/null || true
      break
    fi
    sleep 1
    waited=$((waited + 1))
  done

  if [ "$timed_out" = 1 ]; then
    echo "FAIL  $name  (timed out; see $log)"
    return 1
  elif wait "$child" && { [[ "$f" != "$out"/groups/* ]] || grep -q "^$group_end" "$log"; }; then
    # (a file that calls quit(0) would hide the rest of its group)
    echo "ok    $name $((SECONDS - started))s$(group_note "$f" "$name")"
    return 0
  else
    echo "FAIL  $name  (see $log)"
    if [ -n "${CI:-}" ]; then
      grep -n -B2 -A12 '\[FAILED\]\|Check failed\|Error:' "$log" | head -80
      echo "----- last 40 lines of $name.log -----"; tail -n 40 "$log"
    fi
    return 1
  fi
}

grouped=" $(echo $(members_of)) "
for t in $grouped; do
  [ -f "tests/$t.nim" ] || { echo "tests/groups.txt: no tests/$t.nim" >&2; exit 2; }
done
twice=$(echo $grouped | tr ' ' '\n' | sort | uniq -d)
[ -z "$twice" ] || { echo "tests/groups.txt: in two groups:" $twice >&2; exit 2; }

# Reads "name path" lines and prints the paths of this part, longest first. Each
# program goes to the part with the least work so far; every machine computes the
# same split, so each program runs exactly once.
pick_shard() {
  awk '{ sub(/\r$/, ""); sub(/#.*/, "") }
       timing { if (NF == 2) seconds[$1] = $2; next }
       NF == 2 { print ($1 in seconds ? seconds[$1] : 20), $1, $2 }' timing=1 tests/times.txt timing=0 - |
    LC_ALL=C sort -k1,1nr -k2,2 |
    awk -v me="$shard_index" -v parts="$shard_count" '{
      least = 1
      for (i = 2; i <= parts; i++) if (load[i] + 0 < load[least] + 0) least = i
      load[least] += $1
      if (least == me) print $3
    }'
}

list_programs() {
  local name f
  for name in $(sed -e 's/#.*//' tests/groups.txt | awk -F: 'NF == 2 { print $1 }'); do
    wanted "$name" || continue
    write_group "$name"
    echo "$name $out/groups/$name.nim"
  done
  for f in tests/t*.nim; do
    name=$(basename "$f" .nim)
    wanted "$name" || continue
    [ ${#names[@]} = 0 ] && [[ "$grouped" == *" $name "* ]] && continue
    echo "$name $f"
  done
}

selected=()
while read -r f; do selected+=("$f"); done < <(list_programs | pick_shard)

count=${#selected[@]}
if [ "$count" = 0 ]; then echo "No tests selected" >&2; rm -rf "$out"; exit 2; fi
[ "$jobs" -gt "$count" ] && jobs="$count"

fail=0
if [ "$jobs" -le 1 ]; then
  for f in "${selected[@]}"; do
    run_one "$f" "$out/cache-w0" || fail=1
  done
else
  run_worker() {
    local slot="$1" wfail=0 i
    local cache="$out/cache-w$slot"
    for ((i = 0; i < count; i++)); do
      # a free worker takes the next program; only one mkdir of a name succeeds
      mkdir "$out/taken-$i" 2>/dev/null || continue
      run_one "${selected[$i]}" "$cache" || wfail=1
    done
    rm -rf "$cache"
    return $wfail
  }
  for ((slot = 0; slot < jobs; slot++)); do
    run_worker "$slot" &
    pids+=("$!")
  done
  for p in "${pids[@]}"; do
    wait "$p" || fail=1
  done
  rmdir "$out"/taken-*
fi

if [ "$fail" = 0 ] && [ "$interrupted" = 0 ]; then rm -rf "$out"; fi
exit $fail
