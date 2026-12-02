# cmux socket observations

cmux 0.65.2 (111), commit `9d01f956c`, recorded 2026-12-01. Check that a fact still holds before you apply it to a newer
cmux.

Each fact says how it is known:

- **measured**: `scripts/cmux-probe-keys.py` on a tagged cmux DEV app of the same version, socket mode `allowAll`, or
  the live suite or `scripts/cmux-overlap-probe.py` where the text names it.
- **captured**: a request and response against a live cmux, from the design spike.
- **source**: read in cmux's source at `9d01f956c`, and not observed running.
- **unverified**: none of these.

The probe has not run over sshd. The live suite reaches a DEV app through a loopback sshd. Nothing here has been
measured on the owner's everyday cmux. `--fixtures <directory>` makes the probe save replays for the grid encoder's
tests.

## Socket and access

| Fact | Known by |
|---|---|
| The default socket is `~/.local/state/cmux/cmux.sock`, and `CMUX_SOCKET_PATH` overrides it | source |
| Modes are `off`, `cmuxOnly` (default), `automation`, `password` and `allowAll`, set by `automation.socketControlMode` | source |
| `automation` admits any process of the same user, which includes a login over sshd | source |
| A refused client reads `ERROR: Access denied - only processes started inside cmux can connect`, then end of file | source |
| Password mode answers each request with the error code `auth_required` | source |
| One request per line, `{"id","method","params"}`. One reply per line, `{"id","ok","result"}` or `{"id","ok":false,"error":{"code","message"}}` | captured |
| `mobile.events.subscribe` answers `method_not_found` | captured |
| Access from sshd to a cmux in `automation` mode | unverified |

A missing socket file, or one nothing listens on, reads as `not_running`. A refusal line reads as `refused`, and any
other failure to connect as `socket_error` with the system's text.

To check sshd access, run this once the owner allows it:

```sh
scripts/cmux-probe-keys.py --program | ssh <host> /usr/bin/python3 -I - probe kevin
```

A `connected` line means that cmux admits sshd. `unavailable` with `refused` means that the mode is still `cmuxOnly`.
The loop names the mode to set and never changes it. cmux's Settings call it **Socket Control Mode**, and the value
**Automation mode** (source).

## Typing

`mobile.terminal.input` takes `text` only, and `{bytes}` answers `invalid_params`, `Missing text` (measured). cmux
parses the text before the program receives it. A line break becomes one CR, so a trailing `\r` runs the line (measured,
five times). One capture in the design spike's table did not run it, and the measurement did not reproduce that.

What a program with bracketed paste on and a legacy keyboard received (measured):

| Sent | Received (hex) |
|---|---|
| input `a`, `é漢👩‍💻é` | the same UTF-8 |
| input `\r`, `\n`, `\r\n` | `0d` |
| input tab, `\x1b`, `\x7f`, `\x03`, `\x12` | `09`, `1b`, `7f`, `03`, `12` |
| input `\x1b[A`, `\x1b[Z` | the same bytes, which this reader cannot tell from other input: see below |
| input `one\ntwo` | `one`, `0d`, `two` |
| paste `one\ntwo`, `submit_key: "none"` | bracketed, with `0a` kept and nothing submitted |
| `send_key` enter, escape, tab, shift+tab | `0d`, `1b`, `09`, `1b5b5a` |
| `send_key` shift+enter, alt+enter, ctrl+enter | `CSI 27;2;13~`, `1b0d`, `CSI 27;5;13~` |
| `send_key` backspace, delete, arrows, home, end, page keys | `7f` and the usual CSI sequences |
| `send_key` ctrl+a to ctrl+z, except i and m | the control byte |
| `send_key` ctrl+i, ctrl+m | `CSI 105;5u`, `CSI 109;5u`, even on a legacy keyboard |

With kitty keyboard flags 1 the same program received `CSI 13;2u`, `13;3u` and `13;5u` for the modified Enters,
`CSI 27u` for Escape, `CSI 9;2u` for Shift-Tab and `CSI 99;5u` for Ctrl-C. Enter, Tab and a typed `\r` stayed single
bytes (measured).

**Do not send an escape sequence as input text.** cmux reads the text and turns most of them into an Escape key press
followed by literal characters. A legacy keyboard receives the same bytes either way, so the table above did not show
it.

| Input text holding ESC | cmux does | Known by |
|---|---|---|
| `ESC [` or `ESC O`, then `A`, `B`, `C`, `D`, `H` or `F` | presses that arrow, Home or End | source |
| `ESC [ 1~`, `3~`, `4~`, `5~`, `6~` | presses Home, Delete, End, Page Up or Page Down | source |
| `ESC`, then Backspace | presses Alt-Backspace | source |
| A terminal report such as a cursor position, or a complete OSC, DCS, SOS, PM or APC string | passes the bytes | source |
| F1, F5, F12, Shift-F5, Insert, Ctrl-Home, Shift-End, Ctrl-Page Up, Alt-period | presses Escape, then types the rest | measured with the kitty keyboard, reported by the coordinator |
| Any other sequence | presses Escape, then types the rest | source |

`0x1F` and `0x1E` (Ctrl-_ and Ctrl-^) arrive intact (measured, the same report).

The method `mobile.terminal.paste` submits by default and turns Return into Ctrl-Return for a multi-line paste into
Claude Code (source). Its reply says `delivery`, `delivered` or `queued`, where `input` says `queued` (source).

The key names live in `CmuxHostLoop+Script.swift`: `KEYS`, the modifiers over `MODIFIABLE`, and `TYPED_KEYS`. cmux
can press a modifier with Enter, Escape, Tab, Space, Backspace, Delete, an arrow, a backslash or a letter. It names no
function key and no modified Home, End or Page key (source), so the loop refuses those. The loop types Ctrl-I and
Ctrl-M as tab and CR, and Ctrl-] as its byte, because cmux names no Ctrl-]. Shift-Left, Alt-letters, modified arrows
and the typed Ctrl-] are **unverified**.

Without `surface_id`, a request acts on the focused terminal (source). The loop refuses anything but a UUID.

## Scrolling and clicks

The coordinator measured these on a DEV app of 0.65.2, both called without a `client_id` (measured, reported). Whether
cmux refuses a disconnected viewer for either is **unverified**.

| Request | What happened |
|---|---|
| `mobile.terminal.scroll` `{surface_id, delta_lines, col, row}` | `ok`. A positive `delta_lines` is toward older |
| the same on the alternate screen with mouse reporting | each whole unit sent 3 wheel events at that cell. 0.1 and 1/3 sent 3 as well, and 1000 sent 3000 |
| the same on the normal screen | 1 unit moved the pane's own view 3 rows, the Mac's view with it, and -100 went back to the end |
| `mobile.terminal.mouse` `{surface_id, col, row}` | one press and release at that cell, counted from 0 |

In cmux's source, a wheel on an alternate screen whose program reads no mouse becomes arrow keys when mode 1007 is on,
which can move a selection in a dialog (source, read in a September build by another reviewer; **unverified**). The
loop's `scroll` command asks about a disconnect first, as for input, then reads the pane's modes, and refuses with
`no_mouse` unless the alternate screen is active with 1000, 1002 or 1003 on. It sends at most 10 units. A `click` command presses and releases at one cell through `mobile.terminal.mouse`, after the
same disconnect question and a fresh read of the modes, on either screen, and refuses with `no_mouse` unless 1000, 1002
or 1003 is on. A click can choose an option, so the app decides when to send one.

### Wheel events, pacing and the faster poll (build 47)

Measured by the coordinator on DEV 0.65.2 with Claude Code 2.1.334, 52 x 37 (measured, reported): `scroll` of 1, 2, 3 and 5
units moved 3, 8, 16 and about 29 rows, because Claude accelerates bunched wheel events. One SGR wheel event
(`ESC[<64;col;rowM` up, `65` down, through `mobile.terminal.input`) moves at most one row, about two in three move one,
and paints 38 to 139 ms later, a first one after idle up to 730 ms. Twelve events 8 ms apart moved 17 to 22 rows.

| What the loop does | Why |
|---|---|
| `wheel` `{direction, column, row, wheel_seq?}` sends one SGR event, 1-based on the wire, through `mobile.terminal.input` | one event a command cannot be bunched |
| it is **off** until cmux is known not to queue a wheel: the inventory carries `wheel: false`, and the command answers `unavailable` | an input call can answer `queued`, which a wheel must never be |
| order: viewer check (`viewport` RPC), then a fresh replay with anchor `screen`, then the deadline, then the reservation, then the input | the gate reads the pane as the event leaves; the few ms left between replay and input are accepted: a stray mouse escape at a shell prompt |
| gate: alternate screen, the echoed anchor `screen`, a mode of 1000, 1002 or 1003 on and not ANSI, the cell inside the replay's columns and rows; `no_mouse` otherwise, `no_sgr` if tracking is on but 1006 is not | `no_sgr` is the one refusal a legacy `scroll` may stand in for |
| a reservation file per surface under an `flock` that is never waited for; a wheel less than 16 ms after the last, either direction, from any loop of the Mac, is `paced` | a lost answer still counts as an attempt; it bounds when wheels are dispatched, not the order they reach cmux in |
| `scroll`, `click` and `wheel` answer `delivery` (`sent` or `queued`) and `after_seq`, the screens sent when the command was dispatched | a screen of that number or lower cannot show the command; a later one may, or may not |
| after a `scroll` or `wheel` the attachment is replayed at once (the first time) and every 33 ms for 0.5 s, and sends a changed screen at most every 50 ms, holding the last change back rather than losing it; a `settle` is never held; one attachment is boosted at a time | Claude paints 38 to 139 ms later; a replay is 10 to 22 ms of the loop's one thread |
| a turn of the loop dispatches at most 4 commands, reads what arrived meanwhile without waiting, and polls the most overdue attachment once | a key that arrives during a wheel is served before the next poll, under normal call and link times |

`mobile.events.subscribe` and the pushed `terminal.render_grid` and `terminal.bytes` events are served by cmux's mobile
host service to a paired phone after ticket authorization. The Unix control socket lists the method in its capabilities but
answers `method_not_found` (captured on 0.65.2; no handler in the source read). `events.stream` carries lifecycle,
agent-hook and command events, no terminal output. So the loop polls replays.

## Screens

| Fact | Known by |
|---|---|
| A new pane's replay can be `ok` with no `render_grid` | captured |
| Without a grid, cmux can send `snapshot_data_b64` or `data_b64` instead | source |
| The first replay that names a size can answer `viewport_transition`, with the size taken all the same | measured |
| A closed or unknown surface answers `not_found`, `Terminal surface not found` | captured for an unknown id |
| Between replays of an idle pane only `render_revision` and `terminal_theme_revision` differ | measured |
| A replay averaged 16 ms and 30 KB of JSON | measured |
| Resolving a terminal that was never shown on the Mac starts it | source |
| Replaying a hibernated agent's terminal resumes the agent | source |

The loop emits a grid when it differs from the last one in anything but those two fields, `state_seq` and the other
capture counters. It sends grids verbatim. A 111×37 grid is 12.5 to 15.3 KB of compact JSON, and the two themes are
5.5 KB of that (captured), so a busy pane at 15 Hz could reach about 230 KB/s. Omitting unchanged themes would save
more than a third.

## Which rows a replay holds

The coordinator measured these on a DEV app of 0.65.2 with 869 rows of history (measured, reported).

| Request or case | What happened |
|---|---|
| A replay with `anchor` `screen`, after the Mac scrolled 10, 30 and 300 units | the rows of the unscrolled grid, the live cursor, and `anchor` `screen` echoed |
| The same with `max_scrollback_rows` 0 or 50 | honored |
| A plain replay after it | unchanged, so the request does not move the Mac |
| A plain replay while the Mac was scrolled | different rows each time |
| Plain and sized replays | both 240 `scrollback_rows`, `row_space_revision` 1 |
| A scroll of 2 on the alternate screen with no mouse mode | the program received 6 Up arrows |

Every replay the loop sends asks `anchor` `screen` and `max_scrollback_rows` 240. A grid in which cmux echoes no anchor
is passed on as `viewport`, which the app does not take for the live screen.

## Pane size

| Fact | Known by |
|---|---|
| `mobile.terminal.viewport` with `client_id` holds that client's size until it is cleared | captured (set and clear), source |
| The same fields on `mobile.terminal.replay` name a participant that lapses 5 s after its last renewal | measured |
| The pane **had not returned 7 s after the last renewal**, with the participant already gone. It went from 50×20 back to 113×40 once the size was named again and cleared | measured, one reading |
| An expired size is dropped about 6 s after the last renewal, and the pane is restored 3 s after that, through the governor that damps resizes. A clear restores at once | source. The probe watches for 30 more seconds |
| Clearing a name cmux no longer knows changes nothing | source. The probe measures it |
| cmux keeps sizes per surface and per `client_id`, and closing a control socket releases nothing | source |
| cmux clamps columns to 20–300 and rows to 5–120 | source |
| The policy shown is `smallest` over the Mac and the phone | measured |
| On the control socket, only `mobile.terminal.viewport` refuses a device the Mac disconnected, with `detached`, whether it sets a size, clears one or names none. Input, paste, replay and `send_key` are not gated there | source, and measured as the table of one run below shows |
| `terminal.participant.disconnect` with `participant_id` `mobile:<client_id>` disconnects a viewer that has sized the pane | measured, overlap probe |
| After that disconnect, `mobile.terminal.viewport` with that `client_id` and no size answers `detached`, `This device was disconnected from the terminal. Reattach to continue.` | measured, overlap probe |
| For a `client_id` that never sized the pane, the disconnect answers `not_found`, `Participant not found`. The viewport request with no size answers `ok` with the pane's columns and rows, before and after | measured, overlap probe |
| cmux disconnects only a participant that is attached, which a viewer becomes by sizing the pane | source, and the row above |
| A disconnect lasts until `mobile.terminal.reattach` or until the terminal closes | source |
| `mobile.terminal.viewport` with a `client_id` and no size changes nothing | source |

The loop does not rely on that expiry, and gives each size back itself. Unless it renewed the size in the last 4 s, it
first asks whether the viewer was disconnected, then names it again at the size the pane has then, so a pane cmux
already restored does not move. It then clears it. A size that no record names is gone, and clearing it asks nothing.
It does that on detach, takeover, exit, end of input and signals, on the next cmux connection after a lost one, and for
each size the app's ledger asks it to clear. Neither the app nor the loop drops a detach or a clear for being late.

A loop that is killed cannot do any of that. With its first size it forks a watcher into a session of its own, holding
none of the exec's pipes. The watcher reads the held sizes from the loop and, when that pipe closes, restores what is
left, trying again for about 45 s while cmux does not answer. If a Mac ends the watcher with the SSH session, cmux's
expiry and the next connection's ledger are what is left. The watcher over sshd is **unverified**: check it by running
`kill -9` on the remote loop over real ssh, then again by killing the ssh client. Locally, the overlap probe saw the
pane back 0.6 s after `kill -9` of a loop, and 0.58 s after `SIGKILL` to its whole process group, which only stands in
for sshd ending a session (measured, one run).

Each attachment sizes the pane under its own client id, `kevin-<install>-<attachment>`, so one viewer can neither
renew nor clear another's size. Under `smallest`, two live sizes would give the minimum. The loops on one Mac
therefore name the viewer that took the size last in `~/.cache/kevin-cmux/claim-<surface>`, and every other one stops
renewing and clears its own size. Only a viewport command with `take` takes it. A viewport command without `take`
resizes the owner's size and is refused with `not_owner` from anybody else, and typing never takes it. Under `smallest`, a phone larger than the Mac window does not enlarge the pane.

Because the socket does not gate input, the loop asks `mobile.terminal.viewport` with no size before every input,
paste, key, close, settle and resize, and once a second. A `detached` answer ends the attachment, and the terminal
stays refused to that install until the user reopens it. A disconnect that lands between the question and the key is
not caught.

The loop can leave before it hears of a disconnect. Before it names a size, it records
`sized-<surface>-<name>` in the same directory, and removes the record once the size is known to be gone. A
`detached` answer to a clear, from a loop or its watcher, refuses the terminal as above. An attach first asks cmux
about every recorded name, and gives back the sizes an earlier exec left. Reopening removes the records, so an old
disconnect cannot end the new attachment.

The overlap probe ran the loop of `a77a91b16` on a DEV app. It stopped one loop, started a second, and disconnected the
first loop's size. The second refused an attach, then attached with reopen, and the first revoked nothing when it
resumed (measured, one run).

The coordinator then disconnected a viewer that had sized a 111×37 pane, and sent each request below (measured, one
run on a DEV app of 0.65.2).

| Request after the disconnect | Answer |
|---|---|
| `mobile.terminal.input` with the viewer's `client_id` | `ok`, and the text appeared |
| `mobile.terminal.paste` with it | `ok`, and the text appeared |
| `surface.send_key` of `left`, which names no client | `ok` |
| `mobile.terminal.replay` with no `client_id` | `ok` |
| `mobile.terminal.replay` with the `client_id` and no size | `invalid_params` |
| `mobile.terminal.replay` with the `client_id` and a size | `viewport_transition`. The viewer was not listed and the pane stayed 111×37. Not retried |
| `mobile.terminal.viewport` with the `client_id` and a size | `detached` |

Of what the loop sends, the viewport request with no size is therefore what stops typing after a disconnect. A
disconnect can still land between that question and the key. What a clear answers after a disconnect is read in source
only.

The same directory holds `exec-<install>`, which retires an earlier loop of one install. A loop acts on a command only
while that file names it, and takes nothing more once it is told to stop or its output is gone. A retired loop reads
the file before each poll, renews nothing and leaves. It gives its sizes back, and leaves any disconnect it hears of to its successor,
since the user may have reopened the terminal meanwhile. In the overlap probe a replaced loop had exited 0.17 s after
its successor was started, and a resumed one 0.89 s after it resumed (measured, one run).

### A silent link

The coordinator ran the live suite against a tagged cmux DEV app through a loopback sshd, with app `331d978be` and the
suite from `9b7ae50bd`. Those builds carry an earlier loop than this text describes. After a reset connection the pane
was back in 0.2 s. After a link that stayed open and passed nothing, it was back in 29.9 s (both measured, one reported
run).

The loop's silence limit accounts for the 29.9 s. The loop leaves 30 s after the last input it read, and the app pings
every 5 s. Until the loop leaves, it renews the size every second, so cmux's own expiry does not start.

**Deferred** and not built: give the size back sooner, in two stages.

1. Make the loop read any waiting input before it judges silence. Today it judges first, and cmux calls of up to 5 s
   each can delay the read, so unread pings would count as silence at 12 s.
2. After 12 s without input (two missed pings and a margin), stop renewing and give the size back. Keep the loop and
   its attachments, and keep the exit at 30 s. When input returns, size the pane again unless another viewer has
   claimed it.

The pane would then return about 7 to 12 s after the link goes silent. A false release would cost two resizes of the
Mac pane and no key, attachment or session. A phone in the background would get the same early return.

## Summaries

The Host Helper writes one line about each pane for the app to show under its name, in `cmux/summaries.json` in its own
directory: `~/Library/Application Support/kevin/host-helper` on a Mac, else `$XDG_DATA_HOME` or `~/.local/share` under
the same `kevin/host-helper`. The loop does not read transcripts. It passes the line on as `summary` (`k`, `text`, `at`)
on that pane's row of the inventory.

| Rule in the loop | Why |
|---|---|
| The file is opened without following a link, must be a regular file of this user, 256 KB at most, and version 1 | the Helper's folder is writable by its user only, but a link or a pipe there must not be followed |
| Its `boot` must be the boot cmux reports now, or no pane has a summary | a file from before a restart describes panes that may be gone |
| An entry is left out alone unless `k` is `ask`, `said`, `prompt` or `error`, its text is one plain line of 700 bytes at most, and `at` is a number | the text is another program's |
| The file is looked at once a second, and read only when it has changed | a Mac with many panes |
| The file's `wrote`, whole epoch milliseconds, must be at most 90 s old and at most 5 s ahead, so the Helper rewrites it every 30 s while it runs | a Helper that stopped or was killed leaves its last words |
| When a pane's foreground process changes, its line is withheld until the Helper's words for it change | a new program in the same pane must not show the last one's line |
| A summary changing alone is sent at most once in 2 s, but one that is withdrawn goes at once | each inventory is a screenful of rows, and removing text must not wait |

cmux reports its boot only in the acknowledgement of `events.stream`. Without `after_seq` that stream replays nothing, so
the loop opens one, reads that line and closes it, once a connection and again after 30 s if cmux refused (source,
`CmuxEventBus.subscribe`, not yet measured). The loop never asks without a file to read.

## Inventory

`mobile.workspace.list` lists `terminals` (id, title, current_directory, is_focused, is_ready, agent_source,
agent_state) apart from `surfaces` of every kind (captured). The loop keeps terminals only, so browser surfaces never
appear. cmux derives `agent_source` and `agent_state` from the agent processes it tracks (source), and both were null
for a plain shell (captured).

`agent_state` is the text of the newest sidebar status entry of the agent key registered to the pane (source,
`Workspace+MobileAgentStatus.swift`), not an enumeration. The hooks write "Running", "Running subagents", "Waiting",
"Idle", "<Agent> needs input" ("Needs input" for Amp), "<Agent> error", and Codex's "rate limit", "auth error" and
"network error" (source, `CLI/cmux.swift`). With the verbose Claude status they write a tool's own text instead:
"Reading <file>", "Editing <file>", "Writing <file>", "Running <command>", "Searching <pattern>", "Grep <pattern>",
"Fetching URL", "Search: <query>" and "Web search" (source, `describeToolUse`). A subagent's description or a bare tool
name is also possible. Ending a session clears the entry, so `agent_state` is then null.

cmux localizes these words, and a tool's argument can read like a status. Heeler therefore reads only the wording above
and never what follows a tool's verb. Any other text, and null, is Idle for a pane that holds an Agent. None of this was
seen on a live cmux. Reading the rest needs structured evidence, such as the Helper's hook-file lifecycle.

## Creating a terminal

`surface.create` takes `workspace_id`, `working_directory`, `initial_command` and `startup_environment`, answers with
`workspace_id` and `surface_id`, and leaves the Mac's focus alone for a socket caller (source). Unlike
`workspace.create`, it does not put `initial_command` under a login shell (source). The loop therefore sends the login
shell with `-lic`, which hands a `/bin/sh` script in `KEVIN_LAUNCH` the exact environment and arguments.

A program started this way misses two things that a cmux shell does, so the script does them (source for both):

- cmux seeds wrapper directories into `PATH`, named by `CMUX_CLAUDE_WRAPPER_SHIM_ROOT` and
  `CMUX_AGENT_COMMAND_SHIM_ROOT`, and a profile can push them behind Homebrew. The script puts them first again. It
  trusts a directory that the user owns and nobody else can write, a simpler check than cmux's own.
- cmux learns a pane's tty when the shell integration sends `report_tty` from a prompt hook. The script sends the same
  line.

A login shell other than sh, bash, zsh, dash, ksh and fish gets the command through `/bin/zsh -lic`, because csh and
tcsh take no command beside their login flag. Such a shell's own profile does not run for a named program.

The environment travels in a 0600 `launch-*.sh` file that removes itself when it runs. The loop reads the new terminal
once, which starts one the Mac has not shown (source). A file nobody ran goes after two minutes, removed by the loop,
by its watcher if the loop has left, or by the next loop. A terminal that starts later than that shows a shell error
in place of its program.

The tests run the command under zsh, bash, sh and fish, with stand-ins for `tty` and `nc`, and run a tcsh login. A
live launch is **unverified**: whether reading a terminal starts it, what the pane does when the program exits,
whether the wrappers take effect and whether the tty report arrives.

## Foreground process

`system.tree` with `all_windows: true` names a surface's `tty` once cmux has learned it. A pane started with an initial
command had none (measured), and only some shell surfaces in one reading did (measured: 6 of 31). For a started
terminal without one, the loop reads `ps -axEww -o pid=,ppid=,tty=,command=` at most every 5 s. It takes the tty of the
processes that carry the surface's `CMUX_SURFACE_ID` while none of their ancestors does, which leaves out a
multiplexer, `script` or a worker with a pty of its own. A surface that two ttys qualify for, or whose tty cmux gives another
surface, gets none. The answer is **an inference** that a reader should not treat as proof of which terminal a process
is on. The loop keeps it while the surface is listed. The environments stay on the Mac, and only the tty leaves it.

The loop then runs `ps -axo pid=,pgid=,tpgid=,tty=,comm=` once a second and gives each terminal the leader of its tty's
foreground process group, or the lowest surviving member. `comm` is the name `ps` shows, so an agent that runs under
Node reads as `node`. Both `ps` readings are **unverified** on a live Host: macOS hides the environment of some
protected binaries.

## Claude child questions on the DEV app

On 2026-12-01, a loopback mock submitted the same `AskUserQuestion` tool call to real
Claude Code in fresh, unfocused DEV workspaces at 52 × 44. Each case used a temporary Claude
home. The child configuration explicitly requested both `AskUserQuestion` and `Read`.

| Claude version | Caller | Actual result |
|---|---|---|
| 2.1.334 | Main thread, single-select and multi-select | Both anchored replays showed Amber, Blue, the free-text option and the selection hint. |
| 2.1.334 | Custom subagent | The model received only `Read`. Its question call received an immediate error. |
| 2.1.334 and 2.1.333 | Named in-process teammate | The model received `Read` and `SendMessage`. Its question call received the same error. |

Each rejection linked a child transcript's `tool_use` to a `tool_result` with `is_error: true`
and the message `No such tool available: AskUserQuestion`. The teammate's metadata recorded
`taskKind: in_process_teammate`. No child question appeared on the live grid. A bare child
tool-use record would therefore be insufficient evidence for an actionable card or an alert.

Reproduce with `python3 scripts/cmux-side-question-probe.py --socket /private/tmp/cmux-debug-proc-table-scan.sock --kind single`.
Use `--team` for the teammate and `--direct` for the main thread. This exercise covers a child
calling the tool itself. A lead asking on a teammate's behalf and a pane showing another
interactive session are separate cases. No phone or APNs delivery was exercised.

### Claude’s Heads up offer

Sam’s build 46 screenshot shows a dim ✦ and “Heads up”, advice, and numbered
hotkeys above the input box. In Claude Code 2.1.334 the built-in
`cc-plugin-you-should-know` handles a main-agent `turn.step`. At an eligible
step it asks a model fork for advice, stores an offer for the current
session and invalidates `ui.render`. Its `AbovePrompt` component draws the
text and digit buttons while the turn can continue. The offer is available
in the live terminal grid independently of a transcript tool call or a
Blocked hook. The phone checks the live offer and the empty prompt again
before sending a single digit.

The probe’s `--heads-up` mode enables the plugin in a temporary Claude home
on the tagged DEV app. The interactive 2.1.334 run submitted a prompt,
completed 15 synthetic Read steps, and showed no offer. The mock saw no
proposal fork. The 52- and 100-column fixtures reconstruct the reported
layout. Appearance, native hotkeys, and VoiceOver remain device checks.

## Python on the Host

macOS ships `/usr/bin/python3` as a stub until the Command Line Tools or Xcode are installed, and running the stub
opens an install dialog. The loop's shell script runs it only when `xcode-select -p` succeeds, then tries Homebrew's
paths, and otherwise reports `python_missing`. The tests run the program under Python 3.9.6. A Mac without the tools
has not been tried.
