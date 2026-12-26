#!/usr/bin/env bash
# Run the test suite of the current commit in a Windows virtual machine over SSH,
# with the commit of the nimvcl checkout next to this one.
# Usage: scripts/test_windows.sh [test or group names, e.g. ide_folders]     (default: all)
# Uncommitted changes are not sent. Needs, in C:\nimvcl-test of the machine, what
# nimvcl's scripts/test_windows.sh needs: sdl\ (the SDL DLLs) and nimble\ (the packages).
#   WIN_VM    libvirt name of the machine (default: win11), to find its address
#   WIN_HOST  user@address, instead of looking it up
#   WIN_KEY   SSH key (default: ~/.ssh/id_win11_vm)
set -euo pipefail
cd "$(dirname "$0")/.."
nimvcl="$(cd ../nimvcl && pwd -P)"
key="${WIN_KEY:-$HOME/.ssh/id_win11_vm}"
if [ -z "${WIN_HOST:-}" ]; then
  addr=$(virsh -c qemu:///system domifaddr "${WIN_VM:-win11}" | grep -oE '([0-9]+\.){3}[0-9]+' | head -1 || true)
  [ -n "$addr" ] || { echo "The virtual machine is not running" >&2; exit 2; }
  WIN_HOST="$USER@$addr"
fi
opts=(-q -i "$key" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=8)
out="build/windows"; rm -rf "$out"; mkdir -p "$out"

# Encoded, so neither cmd.exe nor the login shell changes the quoting.
remote() {
  ssh "${opts[@]}" "$WIN_HOST" "powershell -NoProfile -OutputFormat Text -EncodedCommand $(
    printf '%s' "\$ProgressPreference='SilentlyContinue'; $1" | iconv -t UTF-16LE | base64 -w0)" 2>&1
}

# Both checkouts in a folder of their own: nimvcl's script uses another one.
remote "New-Item -ItemType Directory -Force C:\\nimvcl-test\\rad\\tmp | Out-Null" > "$out/setup.log"
send() { # name, folder
  local sha; sha=$(git -C "$2" rev-parse HEAD)
  git -C "$2" bundle create -q "$PWD/$out/$1.bundle" HEAD
  scp "${opts[@]}" "$out/$1.bundle" "$WIN_HOST:C:/nimvcl-test/rad/$1.bundle"
  remote "cd C:\\nimvcl-test\\rad
if (!(Test-Path $1)) { git init -q $1 }
cd $1
git fetch -q ..\\$1.bundle HEAD; git checkout -q --detach $sha
if (Test-Path build\\tests) { Remove-Item -Recurse -Force build\\tests }
git rev-parse HEAD" >> "$out/setup.log" || true
  grep -q "$sha" "$out/setup.log" || { cat "$out/setup.log" >&2; exit 2; }
}
send nimvcl "$nimvcl"
send NimRAD "$PWD"

# One compiler per part: most tests build the whole IDE, and the machine has 8 GB.
parts="${WIN_PARTS:-4}"; [ $# -gt 0 ] && parts=1
pids=()
for ((i = 1; i <= parts; i++)); do
  # TEMP without a short (8.3) name in it: tests compare it with resolved paths
  remote "\$env:NIMBLE_DIR='C:\\nimvcl-test\\nimble'
\$env:PATH='C:\\nimvcl-test\\sdl;'+\$env:PATH
\$env:TEMP='C:\\nimvcl-test\\rad\\tmp'; \$env:TMP=\$env:TEMP
\$env:TEST_SHARD='$i/$parts'; \$env:TEST_JOBS='1'; \$env:CI='1'
cd C:\\nimvcl-test\\rad\\NimRAD
& 'C:\\Program Files\\Git\\bin\\bash.exe' scripts/test.sh $*
\"finished \$LASTEXITCODE\"" > "$out/part$i.log" &
  pids+=("$!")
done
for p in "${pids[@]}"; do wait "$p" || true; done

fail=0
for ((i = 1; i <= parts; i++)); do
  # a lost connection leaves no "finished" line and must not pass
  grep -q '^finished 0' "$out/part$i.log" || { fail=1; echo "part $i failed"; }
done
echo "Windows: $(cat "$out"/part*.log | grep -c '^ok' || true) passed"
grep -hE '^(FAIL|TIMEOUT)' "$out"/part*.log || true
[ "$fail" = 0 ] || echo "Logs: $out/part*.log"
exit "$fail"
