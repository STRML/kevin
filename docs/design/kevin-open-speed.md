# Opening a Chat from a notification: speed and signal

Report on build 48: opening a Chat from a notification takes 3 to 5 seconds to update, even on the local network, and the screen gives too little sign that it is loading. The targets are saved rows on screen within 100 ms of the tap and current content within 1 s on a warm local network.

## Where the time can go

`ChatOpenTrace` writes one `open.stage` event per stage to the perf trace (launch with `--perf-trace`). Each carries `ms` since the tap. The stages are `sceneActive`, `routed`, `hostUsable`, `shown`, `restored`, `agentRefreshed`, `read`, `firstLayout` and `current`. A trace with no `hostUsable` means the connection was reused.

The code has three serial waits that could account for the delay. None is measured yet, so the table at the end stays empty until a run fills it.

1. A connection that died while the app was away is found by the foreground probe, which waits up to 5 s (`foregroundRevalidationTimeout`, in each Session type) before it replaces the link.
2. `AgentChatStore.show` always asks for a fresh Agent record (`needsAgentRefresh`), and `step()` awaits that network read before `engine.open` starts its own reads: `files.status`, a head read, then a tail read.
3. `show` waits for the previous loop's save (`finishing`) before the next loop starts.

Saved rows already come from disk before any network read (`restoreIfNeeded`). The cached-first target is therefore a matter of proving it and showing a signal while the network catches up.

## Failure matrix

| # | State | What the code does | How it can fail | What the person sees |
|---|---|---|---|---|
| 1 | Reopen with a saved copy, transport never answers | Rows restore from disk at once | Restore waits on the network | Saved rows plus "Updating…", which stays |
| 2 | Transport answers | The first current read applies | The bar never clears | The bar reads "Up to date" for 1.5 s, then goes |
| 3 | Link is down, the read fails | The Host reconnect runs | The bar claims "Up to date" after a failed read | "Reconnecting to Host…" with elapsed seconds |
| 4 | Socket died while backgrounded | The foreground probe times out and replaces the link | The probe waits the full 5 s | The probe gives up at max(1.5 s, 6 x last latency), capped at 5 s |
| 5 | Slow but healthy link | The probe answers late | A short timeout replaces a good link | The timeout never drops below 1.5 s and grows with measured latency |
| 6 | Agent record and transcript both needed | Both reads start together | One fails and loses the other's rows | Each result applies on its own; a failed record read reports its own failure |
| 7 | The record names another session | The open that started is dropped | Rows for the old session get applied | The engine rebinds and opens once more |
| 8 | Leave the Chat during catch-up | The loop stops | The bar is still on at the next visit | The bar state clears on hide |
| 9 | No saved copy | The first read has nothing to show | A bar over an empty list | Only the existing loading placeholder |
| 10 | Second tap while an open runs | The trace restarts for the new Agent | Marks from the first leak into the second | The timeline resets (`ChatOpenTimelineTests`) |
| 11 | A tap makes the Chat's store on the spot, over saved rows | `show` runs with no rows, so it sees no saved copy, and the rows land from disk in the first step | The rows are on screen and nothing says the Chat is catching up | `restoreIfNeeded` calls `ChatCatchUp.savedCopyAppeared` when it applies rows to a shown Chat; `AgentChatStoreTests` covers a Chat with and without a saved copy |

Rows 1 to 3, 8 and 9 become `ChatCatchUpTests`. Rows 4 and 5 become `ForegroundProbePolicyTests`. Rows 6 and 7 become `AgentChatStoreTests` cases.
