---
name: kcheck-compile-check-handoff
description: Use in the Heeler repo when a committed head needs a remote compile verdict from the kcheck seat. Covers sending compile-check with the full SHA to swarm room heeler-cmux, waiting for PASS or FAIL, and relaying the result to coordinator and verifier-sol. Use before posting a new head for review or a Studio batch.
---

# kcheck compile-check handoff

`kcheck` builds the app and test targets of one commit on a Studio. It does not run tests. Room `heeler-cmux` may have rolled (to `heeler-cmux-2` on 2026-12-03); `swarm` follows the move.

## Inputs

| Input | Example | Source |
|---|---|---|
| seat | `push`, `notify`, `wiring2` | your swarm seat id |
| room | `heeler-cmux` | the track brief |
| worktree | `.claude/worktrees/<seat worktree>` | your own worktree |
| head SHA | 40 hex characters | `git rev-parse HEAD` |
| report recipients | `coordinator,verifier-sol` | the track brief or room |
| topic (optional) | `scroll48` | your track |

## Steps

1. Commit the change on your branch in your own worktree.
2. Confirm the commit landed with `git log -1 --oneline` and `git status --short`. A commit can be rejected by a hook, which leaves HEAD at the old SHA.
3. Run the wrapper from the worktree, in the background, with a tool timeout longer than the wait (1560000 ms for the default 1500 s):

       bash <skill dir>/scripts/kcheck.sh <seat> heeler-cmux "<short doing label>"

4. Read the output when the task completes.
5. Act on the exit code (table below).
6. Report the verdict to the recipients.

| Exit | Meaning | Next action |
|---|---|---|
| 0 | PASS for this SHA | report it |
| 1 | FAIL for this SHA | read the diagnostics, see below |
| 2 | nothing usable was sent | fix the stated cause, run again |
| 3 | sent, no verdict seen | check the room before sending again |
| 4 | sent, but `swarm wait` failed 3 times in a row (Redis down, seat not joined) | fix swarm, then check the room before sending again |

## Manual form

    sha=$(git rev-parse HEAD)
    printf '%s\n' "compile-check $sha" | swarm --room heeler-cmux send --from <seat> --to kcheck -
    swarm --room heeler-cmux wait --as <seat> --timeout 1500

Repeat the wait until a line reads `compile-check <full sha>: PASS` or `FAIL`. Do not add `--reply-to` or `--kind`: both move your read cursor past messages they skip, so a coordinator message sent during the wait is lost. The wrapper prints every message it receives; read them all.

The message body is `compile-check <full sha>` and nothing else. Take the SHA from `git rev-parse`, never from memory.

The commit does not need to be pushed. `kcheck` reads the commit from the shared repo, so uncommitted edits are not built.

## Checks

A PASS reply looks like this:

    compile-check <full sha>: PASS
    KCHECK <short sha> on studio2
    KCHECK-EXIT 0 in 145 s
    ** TEST BUILD SUCCEEDED **

- The SHA in the verdict line equals the SHA you sent. Replies for older heads can arrive later, because checks queue.
- A completed background wait is not a verdict. Read the verdict line.
- Checks have taken about 1 to 4 minutes, and about 8 minutes each with a queue.
- A verdict posted to the room may also reach you as a new board post. Do not report it twice.

## On FAIL or silence

Read the reply and the lines under it:

    swarm --room heeler-cmux tail -n 80 | grep -A14 "compile-check <full sha>: "

- Compiler diagnostics: fix them, commit, and send the new SHA.
- A bare or near-instant FAIL with no compiler output has been a fault in the bot itself (it could not reach the Studios). Tell `coordinator`, and resend the same SHA once the cause is fixed.
- No verdict: look in the room for a queued or late reply (`swarm --room heeler-cmux tail -n 80`). Wait again before sending a duplicate.

Do not work around a blocked local build by leaving the sandbox. `kcheck` is the compile route.

## Report

    printf '%s\n' 'kcheck PASS <full sha> (<branch>, <studio>, <n> s, TEST BUILD SUCCEEDED). <what changed since the last reviewed head>. <what still needs a test run>.' | swarm --room heeler-cmux send --from <seat> --to coordinator,verifier-sol --topic <topic> -

- State that tests have not run unless a Studio batch ran them.
- Name the head this one supersedes, if any.
- For a FAIL you cannot fix now, post the SHA and the first diagnostic.
- Confirm that send printed `sent <id> to room=...`.
