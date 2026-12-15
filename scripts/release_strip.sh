#!/usr/bin/env bash
# Build a stripped Linux release binary of NimRAD with separate debug symbols.
# Usage: scripts/release_strip.sh [outdir] [extra nim flags...]
# Default outdir: build/release
# Produces <outdir>/nimrad and <outdir>/nimrad.debug (linked via .gnu_debuglink).
set -euo pipefail
cd "$(dirname "$0")/.."

if [ "$(uname -s)" != "Linux" ]; then
  echo "release_strip.sh: Linux ELF objcopy/strip required" >&2
  exit 1
fi

outdir="build/release"
if [ $# -ge 1 ] && [[ "$1" != -* ]]; then
  outdir="$1"
  shift
fi

mkdir -p "$outdir"
nim c -d:release --hints:off --outdir:"$outdir" --nimcache:"$outdir/nimcache" "$@" src/nimrad.nim

bin="$outdir/nimrad"
before=$(stat -c '%s' "$bin")

(
  cd "$outdir"
  objcopy --only-keep-debug nimrad nimrad.debug
  strip --strip-unneeded nimrad
  objcopy --remove-section=.gnu_debuglink nimrad 2>/dev/null || true
  objcopy --add-gnu-debuglink=nimrad.debug nimrad
)

after=$(stat -c '%s' "$bin")
dbg="$outdir/nimrad.debug"
dbg_size=$(stat -c '%s' "$dbg")
saved=$((before - after))
pct=$((saved * 100 / before))
echo "nimrad: ${before} -> ${after} bytes (-${saved} bytes, -${pct}%), debug symbols: ${dbg_size} bytes ($dbg)"
