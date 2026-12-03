#!/usr/bin/env bash
# Send the current HEAD to the kcheck seat and wait for its verdict.
# Usage: kcheck.sh <seat> [room] [doing label]
# Env: KCHECK_TIMEOUT  seconds to wait (default 1500)
# Exit: 0 PASS, 1 FAIL, 2 nothing usable sent, 3 sent but no verdict seen
set -u -o pipefail

if [ $# -lt 1 ] || [ -z "$1" ]; then
  echo "usage: kcheck.sh <seat> [room] [doing label]" >&2
  exit 2
fi
seat=$1
room=${2:-heeler-cmux}
doing=${3:-}
limit=${KCHECK_TIMEOUT:-1500}

sha=$(git rev-parse --verify HEAD) || exit 2
dirty=$(git status --porcelain) || exit 2
if [ -n "$dirty" ]; then
  echo "worktree has uncommitted or untracked files; kcheck builds only the commit:" >&2
  printf '%s\n' "$dirty" >&2
  exit 2
fi

if [ -n "$doing" ]; then
  sent=$(printf 'compile-check %s\n' "$sha" | swarm --room "$room" send --from "$seat" --to kcheck --doing "$doing" - 2>&1)
else
  sent=$(printf 'compile-check %s\n' "$sha" | swarm --room "$room" send --from "$seat" --to kcheck - 2>&1)
fi
status=$?
printf '%s\n' "$sent"
if [ $status -ne 0 ]; then
  echo "swarm send failed" >&2
  exit 2
fi

id=$(printf '%s\n' "$sent" | grep -Eo 'sent [0-9]+-[0-9]+' | head -n 1 | cut -d ' ' -f 2)
if [ -z "$id" ]; then
  echo "sent compile-check $sha but found no message id; check room $room by hand" >&2
  exit 3
fi
echo "waiting up to ${limit}s for kcheck on $sha (message $id)"

deadline=$((SECONDS + limit))
while [ "$SECONDS" -lt "$deadline" ]; do
  left=$((deadline - SECONDS))
  reply=$(swarm --room "$room" wait --as "$seat" --timeout "$left" 2>&1)
  [ -n "$reply" ] && printf '%s\n' "$reply"
  verdict=$(printf '%s\n' "$reply" | grep -Eo "compile-check $sha: (PASS|FAIL)" | tail -n 1)
  case "$verdict" in
    *PASS) echo "VERDICT PASS $sha"; exit 0 ;;
    *FAIL) echo "VERDICT FAIL $sha"; exit 1 ;;
  esac
done
echo "NO VERDICT for $sha; check room $room before resending (message $id)" >&2
exit 3
