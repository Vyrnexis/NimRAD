#!/usr/bin/env bash
# Build this checkout as `nimrad-dev`, next to the installed `nimrad`, which it
# leaves alone. It uses the nimvcl checkout beside this one (see config.nims),
# and so do the projects built in it.
# Usage: scripts/build_dev.sh [extra nim flags...]
# NIMRAD_DEV_DIR sets the target folder (default: ~/.nimble/bin).
set -euo pipefail
cd "$(dirname "$0")/.."
target="${NIMRAD_DEV_DIR:-$HOME/.nimble/bin}"
if [ ! -f ../nimvcl/src/nimvcl.nim ]; then
  echo "build_dev.sh: no nimvcl checkout next to $(pwd)" >&2
  exit 1
fi
mkdir -p build/dev "$target"
nim c -d:release --hints:off --nimcache:build/dev/nimcache -o:build/dev/nimrad-dev "$@" src/nimrad.nim
install -m 755 build/dev/nimrad-dev "$target/nimrad-dev"      # replaces it even while it runs
echo "built $target/nimrad-dev ($(git rev-parse --short HEAD), nimvcl $(git -C ../nimvcl rev-parse --short HEAD))"
