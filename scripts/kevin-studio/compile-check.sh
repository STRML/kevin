#!/bin/bash
# compile-check.sh <commit> [studioN]: compile Kevin at <commit> on a Studio beside its live server and print the errors.
# It runs through Latch as batch work (8 cores, 24 GiB reserved) at low priority, never inside a borrow, so a seat can
# see real compiler errors before review. Sam approved compile checks beside the server on any Studio (2026-12-01).
# Each box keeps one check tree (~/build/kcheck/tree), its own package cache and DerivedData, so repeat checks are
# incremental: files are copied by checksum and keep their timestamps when unchanged.
set -u
REPO=${KEVIN_REPO:-/Users/dev/git/forks/Heeler}
full=$(git -C "$REPO" rev-parse --verify "${1:?commit}^{commit}") || exit 2
short=${full:0:9}
pick_box() {
  local best="" bestfree=0 b free
  for b in build-host-1 build-host-2 build-host-3 build-host-4; do
    free=$(ssh -o BatchMode=yes -o ConnectTimeout=5 "$b" 'vm_stat' 2>/dev/null | awk '/Pages free|Pages inactive/{s+=$NF}END{printf "%d", s*16384/1073741824}')
    [ -n "$free" ] && [ "$free" -gt "$bestfree" ] && { best=$b; bestfree=$free; }
  done
  [ "$bestfree" -ge 60 ] || { echo "KCHECK-NO-BOX (best $best has ${bestfree} GiB free)" >&2; return 1; }
  echo "$best"
}
BOX=${2:-$(pick_box)} || exit 3
echo "KCHECK $short on $BOX"
git -C "$REPO" archive "$full" | ssh -o BatchMode=yes "$BOX" "rm -rf ~/build/kcheck/in && mkdir -p ~/build/kcheck/in ~/build/kcheck/tree && tar -x -C ~/build/kcheck/in && rsync -rlc --delete --exclude .ci ~/build/kcheck/in/ ~/build/kcheck/tree/" || exit 4
ssh -o BatchMode=yes "$BOX" bash -s "$short" <<'REMOTE'
short=$1; T=~/build/kcheck/tree; L=~/build/kcheck/$short.log; cd "$T" || exit 5
S=$(date +%s)
/usr/bin/lockf -k ~/build/kcheck/lock ~/.local/bin/latch schedule --mode batch --cpu 8 --memory-mib 24576 --name "kcheck-$short" --timeout 1800 -- \
  /usr/bin/nice -n 10 xcodebuild build-for-testing -project Heeler.xcodeproj -scheme Heeler -destination 'generic/platform=iOS Simulator' -jobs 8 \
  -derivedDataPath ~/build/kcheck/dd -clonedSourcePackagesDirPath ~/build/kevin-spm ARCHS=arm64 ONLY_ACTIVE_ARCH=YES COMPILER_INDEX_STORE_ENABLE=NO > "$L" 2>&1
rc=$?
echo "KCHECK-EXIT $rc in $(( $(date +%s)-S )) s"
grep -E "\.swift:[0-9]+:[0-9]+: error|error: |BUILD (SUCC|FAIL)|TEST BUILD (SUCC|FAIL)" "$L" | sed -E "s#.*/kcheck/tree/##" | sort -u | head -30
REMOTE
