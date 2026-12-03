#!/bin/bash
# compile-check.sh <commit> [studioN]: compile Kevin at <commit> on a Studio beside its live server and print the errors.
# It runs through Latch as batch work (8 cores, 24 GiB reserved) at low priority, never inside a borrow, so a seat can
# see real compiler errors before review. Sam approved compile checks beside the server on any Studio (2026-12-01).
# Each box keeps one check tree and DerivedData under ~/build/kcheck, so repeat checks are incremental; checks on one
# box queue behind its lock (kcheck-remote.sh).
set -u
REPO=${KEVIN_REPO:-/Users/dev/git/forks/Heeler}
HERE=$(cd "$(dirname "$0")" && pwd)
full=$(git -C "$REPO" rev-parse --verify "${1:?commit}^{commit}") || exit 2
short=${full:0:9}
pick_box() {
  # Fewest checks already running on the box first, then the most free memory. Only group A boxes by default:
  # Kevin test batches borrow group B (build-host-3), and a check queued there would block its return.
  local best="" bestfree=0 bestbusy=99 b out free busy
  for b in ${KCHECK_BOXES:-build-host-1 build-host-2}; do
    out=$(ssh -o BatchMode=yes -o ConnectTimeout=5 "$b" 'vm_stat | awk "/Pages free|Pages inactive/{s+=\$NF}END{printf \"%d \", s*16384/1073741824}"; pgrep -f kcheck-remote.sh | wc -l' 2>/dev/null) || continue
    free=${out%% *}; busy=$(echo "${out#* }" | tr -d ' ')
    [ -n "$free" ] && [ "$free" -ge 40 ] || continue
    if [ "$busy" -lt "$bestbusy" ] || { [ "$busy" -eq "$bestbusy" ] && [ "$free" -gt "$bestfree" ]; }; then best=$b; bestfree=$free; bestbusy=$busy; fi
  done
  [ -n "$best" ] || { echo "KCHECK-NO-BOX (no group A Studio with 40 GiB free; retry in a few minutes)"; return 1; }
  echo "$best"
}
BOX=${2:-$(pick_box)} || { echo "$BOX"; exit 3; }
echo "KCHECK $short on $BOX"
scp -q "$HERE/kcheck-remote.sh" "$BOX:build/kcheck-remote.sh" 2>/dev/null || ssh -o BatchMode=yes "$BOX" 'mkdir -p ~/build' && scp -q "$HERE/kcheck-remote.sh" "$BOX:build/kcheck-remote.sh" || exit 4
git -C "$REPO" archive "$full" | ssh -o BatchMode=yes "$BOX" "mkdir -p ~/build/kcheck && rm -rf ~/build/kcheck/in-$short && mkdir -p ~/build/kcheck/in-$short && tar -x -C ~/build/kcheck/in-$short" || exit 4
ssh -o BatchMode=yes "$BOX" "bash ~/build/kcheck-remote.sh $short"
