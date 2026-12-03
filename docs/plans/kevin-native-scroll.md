# Native scrolling for cmux terminal panes (build 49 plan)

Status: plan for the user's review. No product code yet. Branch `kevin/scroll49`, from `kevin/build48-rc`.

Sam, on build 48: "smooth scrolling is still really not perfect... nowhere near pixel smooth. It doesn't feel
like any other menu on the phone."

## Recommendation

1. Run Claude Code and Antigravity inline (section C). It costs a setting each and puts their history where
   the phone can load it.
2. Build one native history view (section A) over rows the phone holds, and spike it behind a setting.
3. Decide on stitching for full-screen programs (section B) only after the Mac's frames are captured and an
   offline stitcher shows how often matches hold.

The probe that produces the missing measurements is committed. I could not run it, because my sandbox cannot
reach the DEV cmux socket. The coordinator runs it on the Mac.

## Why build 48 cannot get there

```
finger -> pan -> wheel event -> Mac (cmux) -> program redraws -> replay poll -> grid -> Ghostty paints
 0 ms     1 per 16 ms or more    uplink       38 to 139 ms (730 first)    15 Hz       next frame
```

On the alternate screen the phone holds one screen of rows and nothing else (ADR 0017, line 47). Every row the
finger reveals comes from the Mac. The build 48 slide driver hides the delay by moving the picture with the
finger and swapping rows in when a frame shows them. It cannot show a row the phone has never held, so a fast
drag still waits on the Mac, and each swap is a chance to jump. Native feel needs the rows on the phone before
the finger asks for them.

## What is already true

Check the cmux version before you rely on a measured row.

| Fact | Source | Known by |
|---|---|---|
| The phone terminal is Ghostty, fed VT bytes that `CmuxGridEncoder` builds from each replay grid | `CmuxPaneAttach.swift:631-635`, `CmuxGridEncoder.swift:1-15` | read |
| On the primary screen, scrollback the Mac gained is pushed into Ghostty's history line by line | `CmuxGridEncoder.swift:5-10`, `:168` | read |
| Every replay asks `anchor` `screen` and `max_scrollback_rows` 240 | `CmuxHostLoop+Script.swift:76`, `:509-510` | read |
| `max_scrollback_rows` 0 and 50 are honored. The grid carries `scrollback_rows`, `history_rows` and `row_space_revision` | `docs/research/cmux-socket-observations.md:156-170` | measured, 869 history rows, cmux 0.65.2 |
| A replay averaged 16 ms and 30 KB of JSON | same file, "Screens" | measured |
| Normal-screen drags run Ghostty scrollback actions in whole rows from a pan. The alternate screen gets SGR wheel events | ADR 0004, lines 65-68 | read |
| The alternate screen has no scrollback | ADR 0017 line 47 | read |
| One SGR wheel event moves at most one row. Claude paints 38 to 139 ms later, and 730 ms after idle. Bunched events accelerate: 1, 2, 3 and 5 units moved 3, 8, 16 and about 29 rows | observations lines 117-121 | measured, Claude Code 2.1.334, 52x37 |
| The app accepts a frame of up to 100,000 history rows and 1,000 rows | `CmuxGrid.swift`, `Limits` | read |
| `RowShiftMatcher` reads a shift of up to 12 rows from two row lists and needs 2 unique matching rows | `TerminalTouchScroll.swift:484-516`, driver `maximumShift` | read |
| `TerminalPinnedBands.between(old:new:)` finds pinned top and bottom bands | `TerminalScrollSlide.swift:89-100` | read |
| The Node Helper calls no grid or scrollback method. Only the Python host loop reads replays | `plugin/helper/cmux/*`, `CmuxHostLoop+Script.swift` | read |
| Dialog detection already works on the primary screen, but only while the viewport is at the live bottom | `TerminalDialogInteraction.swift:133` | read |

## Still to measure

`scripts/cmux-scrollback-probe.py`. Its row, grid, seam and socket-name helpers are checked offline (wide and
combining glyphs, a style-only change, a revision-only change), and it has not run against cmux. Both modes
refuse any socket not named `cmux-debug*`.

```
/usr/bin/python3 scripts/cmux-scrollback-probe.py history --socket /tmp/cmux-debug-<tag>.sock
/usr/bin/python3 scripts/cmux-scrollback-probe.py frames  --socket ... --surface <uuid> --out idle.jsonl
/usr/bin/python3 scripts/cmux-scrollback-probe.py frames  --socket ... --surface <uuid> --wheel 60 --confirm-fixture --out claude-up.jsonl
```

`history` creates one unfocused workspace named `heeler-spike-scrollback-*`, prints numbered lines and closes it.
`frames` reads, and with `--wheel` also sends wheel events. The probe refuses `--wheel` without
`--confirm-fixture`: run it only on a dedicated DEV pane made for the test, because the program redraws and a
real session scrolls. The output holds that pane's screen text, so keep the file private.

What the probe records, so a stitcher can be built from it:

- `history`: requested and returned depth, round trip, size, `history_rows`, `row_space_revision`, contiguity,
  the seam (the last scrollback number plus one against the first numbered live row), the growth after 50
  lines, and the gap after 600 lines printed between two replays.
- `frames`: a baseline frame before the first wheel, then every frame that differs in geometry, screen, cursor,
  any revision field or the raw `row_spans` (so a style-only redraw counts), each with its spans and its
  cell-column text. Wheel lines carry the time each was really sent and the input call's round trip. The poll is
  serial (one replay, then at most one wheel per turn), so `replay_ms` and the wheel cadence describe this
  loop, not cmux or the phone.

| # | Question | Mode | A pass looks like |
|---|---|---|---|
| M1 | Does a replay return 1,000, 5,000 and 20,000 scrollback rows or clamp, and at what round trip and size | `history` | returned equals asked up to the app's cap, with cost roughly linear |
| M2 | Are the scrollback rows contiguous, newest last, and does the live viewport continue them | `history` | `contiguous True`, `seam ok` |
| M3 | Does `history_rows` grow by exactly the lines printed, with `row_space_revision` steady, and what does a 600-line gap look like | `history` | grew by 50 or 51, revision unchanged, the gap equals the rows missed |
| M4 | What does Claude Code (full-screen) show frame to frame under 60 wheel events | `frames` on a dedicated DEV Claude pane | `history_rows` flat on the alternate screen, shifts of 1 to 3 rows per frame |
| M5 | The same for Antigravity in `always` mode, and for both after a resize | `frames` | the same |
| M6 | Does a shell pane's scrollback survive `clear`, a resize and `less` | by hand, after `history` | recorded, not assumed |

## The shape of the answer

```
 Mac (cmux)     shell scrollback, or the program's redraws
      |
      |  history load once, then increments (A) or frames (B)
      v
 RowStore       styled rows by absolute index, about 5,000 rows
      |
      v
 History view   UIScrollView over row tiles (CoreText)
                native deceleration, rubber band, 120 Hz
                pinned bands stay live from Ghostty
      |
      |  at the bottom edge it hands back
      v
 Ghostty (live) the real terminal: cursor, input, selection
```

One renderer, the history view, serves A and B. Only the way rows reach the `RowStore` differs.

### Why an own renderer, and not Ghostty's history

Ghostty scrolls by whole-row actions (ADR 0004) and draws on its own thread, so each step carries the one-frame
mismatch the slide driver measured (G2px lag 1). The slide transform fixes the sub-row part, but the finger, the
transform and Ghostty's frame are three clocks. A `UIScrollView` over tiles has one: Core Animation moves the
layer on the render server, so deceleration, rubber band, the scroll indicator and 120 Hz come from UIKit like
any list on the phone.

The price: tiles must look like Ghostty's rows (same font, size, palette and wide cells), and scrolled-back text
loses Ghostty's selection and link handling until it is built again.

Rejected: keep Ghostty's history and make the slide transform smarter. It leaves the three clocks.

## A. Inline programs: the history is real scrollback

Applies on the primary screen: shells, Antigravity in its default inline mode, and Claude Code after `/tui default`.

1. **Load once.** On the first scroll, or on attach in the background, the host loop sends a replay with
   `max_scrollback_rows` = N and emits one `history` event with the rows, `history_rows` (the absolute index of
   the newest) and `row_space_revision`. Start at N = 2,000. Raise it to 5,000 when M1 gives the cost. The 240-row
   poll stays as it is.
2. **Follow increments.** Each poll grid carries `history_rows`. The new rows are the difference, and the
   grid's 240 scrollback rows hold them. The store appends by absolute index, so no row is stored twice. A
   difference over 240 means reload.
3. **Invalidate** on a changed `row_space_revision` or column count (rows rewrap), on a switch to or from the
   alternate screen, and on attach to another surface. Drop the store and reload.
4. **Merge rule.** Every `history` reply and every poll grid is tagged with the attach generation, the
   `row_space_revision` and the `history_rows` it was read at. The store holds one (generation, revision) pair,
   and a reply for any other pair is dropped. Inside the pair, rows are keyed by absolute index, and a stored
   row is never overwritten by a reply whose `history_rows` is lower than the one that stored it, so a slow
   bulk reply cannot undo newer rows from a poll. A poll that leaves a gap (its first scrollback index is more
   than one past the store's newest) starts a reload instead of a merge. The seam between the last scrollback
   row and the first live row must be contiguous in the same pair. M2 checks that it is.
5. **Render.** `HistoryScrollView`: `contentSize` is (stored rows + live rows) x row height. Tiles of 16 rows are
   drawn with CoreText from the styled runs, one layer each, one screen ahead of the viewport on a background
   queue, and kept one screen behind. At the bottom edge the view hides and the live surface shows. The first
   pixel of scrolling up shows the view at the offset that matches the live screen, so nothing jumps (failure
   matrix row 13, phone check 3).
6. **Not in v1:** text selection and link taps inside history, and search.

Spike, behind a setting "Native scrollback (experimental)", off by default:

- primary screen only, N = 2,000;
- a snapshot at scroll start, with no increments while scrolled;
- tiles in plain CoreText with the 16 ANSI colors, bold and inverse;
- done when it scrolls a 2,000-line `seq` output and passes the phone check against a native list.

## B. Full-screen programs: stitch a local history

A program on the alternate screen owns its history, so nothing exists to download. What exists is every screen
it has drawn. Each scroll step shows a shifted viewport, and `RowShiftMatcher` already measures the shift.

1. **Canvas.** The `RowStore` holds an ordered list of rows placed in canvas space. The first live frame places
   the scrolling rows at position 0. Pinned bands (`TerminalPinnedBands`: a header, Claude's input box and status)
   are never stored. They stay live.
2. **Learn.** On each frame during a scroll, match the new scrolling rows against the canvas at the last placed
   position, shift by the measured offset, place the frame and add the rows the canvas lacked. A row that
   differs from the canvas at the same place is replaced, because the program redrew it. If more than a quarter
   of the rows differ, drop the canvas.
3. **Scroll.** Inside the canvas, scrolling is local: the same `UIScrollView` as A, with the pinned strips taken
   from the live surface. The first pass up through unseen history cannot be local, and it is what builds the
   canvas.
4. **Prefetch.** When the visible top is within one screen of the canvas top, the app sends wheel events ahead
   of the finger. Frames must overlap by at least 2 unique rows to match, so a step moves at most half the
   scrolling height (about 14 rows at 52x37). Bunched events move 3 to 29 rows (measured), so the prefetch
   paces itself from the shift it measures per frame. The Mac's own view scrolls while it runs.
5. **Invalidate** on resize, on `clear`, on the program leaving the alternate screen, and when a live frame at
   the bottom differs from the canvas by more than the streaming tail (the last rows the agent is still writing).
6. **Reach.** The canvas holds only what was scrolled to. Walking to the top once in the background would cost
   minutes of wheel events on a 3,000-row conversation and would scroll the Mac's window. It stays off, and
   becomes a user action ("Load history") only if built at all.

Decision point after M4 and M5. If the captured frames show matches failing often (repeated rows such as rules
and blank lines, streaming rows, spinners), B is a stitcher with visible gaps. Then the better answer for Claude
Code is section C, or the Chat timeline, which already reads the transcript.

## C. The cheaper route: run the programs inline

Yes. Both programs can run on the primary screen, so section A covers them. The facts below come from public
docs and changelogs read by a research pass. I could not run `claude --help` here, so none of it is checked on
this Mac, and the Claude Code version that introduced the full-screen default is unresolved.

| Program | Setting | Where | Effect | Source |
|---|---|---|---|---|
| Claude Code | `/tui default`, or `/tui classic` (2.1.327 and later) | in a session | saves `tui: "default"` and relaunches in the main-screen renderer | [fullscreen docs](https://code.claude.com/docs/en/fullscreen) |
| Claude Code | `"tui": "default"` | any settings file | the same, for every session | [settings reference](https://code.claude.com/docs/en/settings-reference.md#tui) |
| Claude Code | `CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN=1` | environment | forces the classic renderer, and wins over `CLAUDE_CODE_NO_FLICKER` and `tui` | [env vars](https://code.claude.com/docs/en/env-vars) |
| Claude Code | `CLAUDE_CODE_NO_FLICKER=0` | environment | classic for the session | [fullscreen docs](https://code.claude.com/docs/en/fullscreen) |
| Antigravity | `altScreenMode`: `default` (inline), `always`, `never` | `~/.gemini/antigravity-cli/settings.json`, or `/config`, "Rendering Mode" | `never` or `default` keeps the conversation in the terminal's scrollback | [settings](https://www.antigravity.google/docs/settings?tab=cli) |
| Antigravity | `clearScrollbackOnResize` (default `true`) | same file | inline mode clears scrollback when the CLI redraws, so set it `false` for phone use | same |

What changes in the UI, Claude Code classic against full-screen:

| | Full-screen | Classic (inline) |
|---|---|---|
| Input box | fixed at the bottom | moves as output streams |
| Conversation | virtualized inside the program | in the terminal's scrollback |
| Mouse | captured by the program | not captured |
| Flicker | none by design | can flash, and the scroll position can jump during streaming, worse under tmux before 3.6 |

Risks, both from the issue trackers:

- Classic mode lost lines from long-session scrollback until 2.1.333 (changelog fix).
- Antigravity's inline redraw has erased reprinted lines (fixed in 1.5.20), and `clearScrollbackOnResize` clears
  history on a resize. A phone attach that resizes the pane then costs the history. That needs a measurement
  (M6) before inline Antigravity is trusted.

Does Kevin's Chat and question parsing still work? Chat reads the transcript, not the terminal, so it does not
depend on the mode (unverified here). Terminal dialog detection reads the live grid, and it already accepts the
primary screen when the viewport is at the bottom (`TerminalDialogInteraction.swift:133`). Two checks remain:
that Claude's `AskUserQuestion` and "Heads up" rows land in the last screen of an inline pane, and that the
input row is where the tap and caret code expect it, since classic mode does not pin it to the bottom.

Open: who sets the mode. The app can show the settings and offer a one-line command, but it should not edit
the owner's Claude or Antigravity settings itself.

## Failure matrix

| # | State or input | What happens | How it can fail | What the user sees |
|---|---|---|---|---|
| 1 | Scroll starts before the history load answers | the view uses the 240 rows Ghostty holds | 5,000 rows cost about 20x a 240-row replay | the 240 rows scroll at once. More rows join above when the load lands, with the offset kept by absolute index |
| 2 | The load is larger than the link allows | cap from M1, ask in chunks of 1,000 | a chunk is lost | older rows missing, newer ones fine, retried on the next scroll |
| 3 | The program prints while the user is scrolled up | rows append and the offset holds | `history_rows` jumps by more than 240 | the view holds still, a "latest" chip returns to the bottom, the store reloads |
| 4 | `row_space_revision` changes | drop the store and reload | the reload fails | the live surface shows, and the history view stays off until the load lands |
| 5 | Resize or rotation | columns change, rows rewrap | tiles drawn at the old width | store dropped, tiles redrawn after the new grid |
| 6 | Alternate screen entered | A's store is kept for the return, and B starts its own canvas | the two sources mix | scrolling follows the active screen's source |
| 7 | Alternate screen left | the canvas is dropped, and A's store is checked against `row_space_revision` | stale rows | no stale rows shown |
| 8 | A B frame matches nowhere (`.unmatched`, `.ambiguous`) | the frame is placed at the last position and adds no rows | repeated rows (rules, blank lines) vote ambiguous | the canvas stops growing, and scrolling past it falls back to build 48 behavior |
| 9 | A B frame differs from the canvas at the same place | those rows are replaced | a spinner, or a misread shift | one row flickers. Over a quarter of rows differing drops the canvas |
| 10 | A pinned band is misdetected (the input box grows to 3 rows) | the canvas takes a band row as content | band rows scroll with the finger | wrong rows in history. Bands are re-measured every frame, and canvas rows inside a changed band are removed |
| 11 | Font size or theme changes | tiles use old metrics | rows no longer align with Ghostty's at the handoff | store kept, tiles redrawn |
| 12 | Memory pressure | drop tiles first, then rows far from the viewport | the store is lost | rows reload on demand (A) or the canvas rebuilds (B) |
| 13 | Handoff at the bottom edge | the history view's last row equals the live surface's | metrics differ by a point | a visible one-row jump at the bottom. The phone check catches it |
| 14 | The Host Helper or loop is older than the app (no `history` event) | the spike is not offered | none | the setting is hidden |
| 15 | Wide, emoji and combining cells | tile drawing uses the encoder's width table | misaligned columns | row widths are checked against `CmuxCellWidth` in tests |
| 16 | The user taps while a flick glides | the tap stops the glide and sends no key | the tap reaches the program | the same rule as build 48 (`haltMomentum`) |
| 17 | Inline Antigravity clears its scrollback on a phone resize | the store is dropped and reloaded | the Mac has no history left to load | scrolling up shows only the new rows. M6 measures it, and C advises `clearScrollbackOnResize: false` |

## Phone check

Side by side with a native list, on the phone, at 120 Hz, with the same finger.

1. A debug "Scroll lab" screen with two panes: the history view over 5,000 rows, and a plain `UITableView` of the
   same rows at the same height. The same moves on each: slow drag, fast flick, rubber band at the top, a touch
   to stop.
2. Record the screen for what was presented, and read hitch time per second from Instruments (Animation
   Hitches). A `CADisplayLink` interval log shows only when the main thread was scheduled, so use it as a proxy
   for main-thread load and never as proof that a frame was presented. Pass: the history view's hitch time is within 2 ms/s of the table's, no frame
   takes over 25 ms, and no blank tile shows in a 100-flick run.
3. Handoff test: scroll up one row and back. Screenshot the first and last frames. At the bottom edge the live
   surface and the history view compare equal, within 1 level on text rows.
4. the user's own check on build 49: the same flick on a shell pane and on a Claude pane, against Messages or Notes.

## Order of work and cost

| Step | What | Cost |
|---|---|---|
| 0 | The coordinator runs the probe: M1 to M6 | about 20 minutes of the coordinator's time |
| 1 | Sam reviews this plan | his call |
| 2 | `RowStore`, the history view and the Scroll lab, fed by a `history` event: the A spike behind the setting | about 1 day once M1 gives N |
| 3 | The phone check of the spike against the native list | Sam, 10 minutes |
| 4 | An offline stitcher over the captured frames (M4, M5) as a pure test, before any UI | half a day |
| 5 | B in the same view, if step 4 shows matches hold | 1 to 2 days |
| 6 | C: the settings and one-line commands in the app, if Sam wants them | an afternoon |

## Questions for Sam

1. May the first pass through unseen history scroll the build 48 way while the canvas builds? That is the only
   way B works without a Mac round trip.
2. Is losing text selection inside scrolled-back history acceptable for the spike?
3. Should Kevin only show the Claude Code and Antigravity inline settings, or may it write them on the Mac?
