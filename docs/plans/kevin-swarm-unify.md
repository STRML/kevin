# One swarm UI, two data sources

Status: plan reviewed by verifier-sol (66ba0b52d), changes applied below. Step 2 is built (`SwarmContent`). Owner: notify. Base: `kevin/int51`.

Goal: the Chat swarm sheet and the Swarms tab become one component, `SwarmView`, with one header, one set of pages and full width at every screen size. the user's build 51 report: the tab "has completely different ui", with the system nav bar where the sheet has the glass capsule header, and the sheet does not span the Duo outer screen.

## What exists

```
Chat swarm sheet (Chat/Swarm/ChatSwarmSheet.swift)    Swarms tab (Swarm/, SwarmHive/)
  NavigationStack, stock toolbar "Done"                 custom HStack header, Console tabMenu
  Picker: Board | Members | Overview                    SwarmRoomBar: Hive | Cards | Board
  Board    native post list, filters, post reader       Hive   native hexes (SwarmNativeHiveView)
  Members  native member rows, worker peek             Cards  native cards (SwarmNativeCardsView)
  Overview agy narrator, alerts, updates               Board  swarm CLI TUI in a PTY
  data: AgySwarmSnapshot (brain files)                 data: SwarmRoomsClient (roster, tail) over SSH exec
```

Everything is native except the tab's Board.

## Target

```
              SwarmView(source, chrome)
  header: capsule (back or close, room title, room picker, ...)
  pages : Board | Members | Hive          (Overview where the source has one)
                       |
               SwarmSource (adapter protocol)
              /                         \
   AgySwarmSource                  RoomsSwarmSource
   AgySwarmSnapshot                SwarmRoomsClient: roster, recent, watch
   sheet, chrome .sheet            tab, chrome .screen; "Open in terminal" in the ... menu
```

The Chat presents `SwarmView` as a sheet over its agy source. The tab shows the same view full screen over a CLI room. A visual change lands once.

## Neutral model

Ids are scoped to their source: agy links use a numeric `seq`, CLI posts use Redis stream strings.

- `SwarmPostID`: `.seq(Int)` or `.stream(String)`.
- `SwarmPost`: id, author, recipient summary, text, time, channel (optional), done and stall marks, cited ids.
- `SwarmMemberCard`: id, name, status (working, waiting, blocked, gone, retired), role, model, task, last post (optional) and source extras. The agy source adds steps, unread and failure. The CLI source adds track, harness and verified.
- The hive is `SwarmHive(members:)` as today, built from the cards' members.
- `SwarmCapabilities` lists what a source offers: `overview`, `memberPeek` (worker sub-conversation), `citations`, `filters`, `posting`, `olderPosts` (`.none` or `.boundedExpansion`), `liveTail`, `terminal`. A page or control that needs a missing capability is not shown.

| | agy source | CLI room source |
|---|---|---|
| Board posts | all, ordered by `seq` | first 100 (`recent`); more only by raising `-n` up to a ceiling of 500, which re-reads the newest rows because there is no cursor; or live through `watch` |
| Filters and counts | done, stall and sender chips | computed over the loaded posts, and labelled as counts of loaded posts |
| Post reader and citations | yes, by `seq` | reader yes; citations only where a body names an id the source can resolve |
| Members | name, status, steps, unread, failure, role | state, doing, role, track, model, harness, verified |
| Member peek | worker sub-conversation | none |
| Overview | narrator, alerts, updates | none, and the page is not offered |
| Posting | none today | `post(room:recipients:body:)` exists; capability on, UI later |
| Interactive TUI | none | "Open in terminal" runs `swarm board` |

## CLI Board contract

- Posts merge by stream id. A tail read and a live `watch` overlap, and the overlap dedupes on the id.
- Expanding raises `-n` from 100 toward the ceiling (500). The newest rows come back again and dedupe. The reader keeps the visible anchor post in place when older posts arrive above it.
- `SwarmRoomMessage` decodes only `id`, `from`, `to` and `body` today. `SwarmPost.time` and the done and stall marks are optional until the adapter has reliable fields; the Board shows them only when present.
- A room's identity is the backend, the Host, the room name and whether it is live or an archive. Archives keep the PTY board.

## Header

Reuse `AgentDetailHeader` and its generic pieces: `AgentDetailHeaderBackButton`, `headerGlass`, `AgentDetailHeaderBackdrop`, `AgentDetailHeaderAction`, `AgentDetailHeaderTrailingControls`. `MissingAgentProgressView` already uses the header without session controls, so its tie to an agent is optional. One addition: a text-only `AgentDetailHeaderTitle`, because today it needs a kind, directory and connection, or an agent. The sheet keeps a visible Close. The tab keeps the Console Tabs picker on the Rooms list when the tab bar is unavailable, Back inside a room goes to Rooms, and Back inside the full-screen terminal board returns to the room (taps's decision). Every destination stays reachable with the keyboard up. The ... menu holds the Host picker, the room picker and Open in terminal. There is no system nav bar and no blue tint.

## Width

The root of `SwarmView` is `.frame(maxWidth: .infinity)` with 16 pt margins. Above phone widths it centres under a readable cap (the 960 pt content cap Chat already uses).

The Duo bug: content is laid out about 374 pt wide in a 450 pt sheet, and the section control, board list and nav title all end at the same edge. The cause is not found. `SwarmSheetWidthTests` is the red test: it measures the sheet, section control and board list at 466x678, 390x844 and 440x956, and with the window resized under an open sheet in both directions. Step 1 fixes the bug from its numbers.

## Room safety

One source instance exists per room identity (see the contract above). Each selection bumps a generation counter, and every load and watch carries the generation it started under; a result from an older generation is dropped. Switching or dismissing cancels the old watch. Test: A then B then A again with the first read of A released last, and check the room shows only the final A's posts.

## Steps

Each step is its own commit and gets a kcheck.

1. Width fix, from the `SwarmSheetWidthTests` numbers. 1 to 2 hours once the numbers exist.
2. Neutral models, the `SwarmSource` protocol and `AgySwarmSource` over the existing snapshot, with tests and no visible change. About 3 hours.
3. `SwarmView` pages extracted from the sheet over the neutral model. The sheet becomes `SwarmView(.sheet)` and keeps its board list, measured-height cache and post reader. Existing sheet tests are re-pointed. About a day.
4. `RoomsSwarmSource` (roster, recent with bounded expansion, optional watch). The tab shows `SwarmView(.screen)`, Board for CLI rooms is the native list, the room picker becomes a header menu, and the PTY board moves behind Open in terminal. About a day.
5. Delete what is then unreachable: `SwarmRoomBar`'s mode picker, the mode routing in `SwarmTabStore`, the nav chrome in `SwarmsTabView`, and `SwarmNativeCardsView` as a separate type (its card becomes the Members page). The `swarm board` launch stays for Open in terminal and for archives, with its keyboard tests. About 2 hours.

## Tests

- Kept: `SwarmTabStoreTests`, `SwarmRoomsClientTests`, `SwarmRoomPickerStoreTests`, `SwarmHiveModelTests`, `SwarmBoardKeyboardTests` (the PTY board stays), `SwarmTerminalStoreTests`.
- Re-pointed to `SwarmView`, same fixtures and budgets: the `AgySwarmTests` mounts, `SwarmSheetSoakTests`, `SwarmSheetPerfTests`, `SwarmSheetAccumulationTests`.
- Reshaped: `SwarmCardsTests` becomes the Members tests, and its whole-tab test covers Board, Members, Hive and the Open in terminal route.
- New: the same layout at 466x678 and 390x844 for both sources, an iPad readable-width check, a room switch with a pending load, and a source without a capability hiding that control.

## Acceptance

Paired captures of the sheet and the tab at 466x678, at 390x844 and on an iPad, all showing the same header and full width.

## Open questions

- Where the Agy Overview goes if the shared picker is Board, Members, Hive. Proposal: a fourth page, offered only where the source has an overview. Coordinator to confirm.

- Archived rooms: `tail` takes `--archive`, so a native Board is plausible. Verify in the CLI before step 4; until then archives keep the PTY board.
- Posting from the native Board is outside steps 1 to 5.
- Overview for CLI rooms is not offered: the roster and tail carry no narrator data.
