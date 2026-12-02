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
  local best="" bestfree=0 b free
  for b in build-host-1 build-host-2 build-host-3 build-host-4; do
    free=$(ssh -o BatchMode=yes -o ConnectTimeout=5 "$b" 'vm_stat' 2>/dev/null | awk '/Pages free|Pages inactive/{s+=$NF}END{printf "%d", s*16384/1073741824}')
    [ -n "$free" ] && [ "$free" -gt "$bestfree" ] && { best=$b; bestfree=$free; }
  done
  [ "$bestfree" -ge 60 ] || { echo "KCHECK-NO-BOX (best $best has ${bestfree} GiB free)"; return 1; }
  echo "$best"
}
BOX=${2:-$(pick_box)} || { echo "$BOX"; exit 3; }
echo "KCHECK $short on $BOX"
scp -q "$HERE/kcheck-remote.sh" "$BOX:build/kcheck-remote.sh" 2>/dev/null || ssh -o BatchMode=yes "$BOX" 'mkdir -p ~/build' && scp -q "$HERE/kcheck-remote.sh" "$BOX:build/kcheck-remote.sh" || exit 4
git -C "$REPO" archive "$full" | ssh -o BatchMode=yes "$BOX" "mkdir -p ~/build/kcheck && rm -rf ~/build/kcheck/in-$short && mkdir -p ~/build/kcheck/in-$short && tar -x -C ~/build/kcheck/in-$short" || exit 4
ssh -o BatchMode=yes "$BOX" "bash ~/build/kcheck-remote.sh $short"
