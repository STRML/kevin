# cmux socket observations

cmux 0.65.2 (111), commit `9d01f956c`, recorded 2026-12-01. Check that a fact still holds before you apply it to a newer
cmux.

Each fact says how it is known:

- **captured**: a request and response against a live cmux, from the design spike.
- **source**: read in cmux's source at `9d01f956c`, and not observed running.
- **unverified**: neither.

No key class and no sshd path has been measured live, because the sandbox of the agent that wrote this file refused
access to the socket. Run `scripts/cmux-probe-keys.py` and paste its output under
[Key measurements](#key-measurements). `--fixtures <directory>` also saves replays for the grid encoder's tests.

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
| Access from sshd | unverified |

To check sshd access, run this once the owner allows it:

```sh
scripts/cmux-probe-keys.py --program | ssh <host> /usr/bin/python3 -I - probe kevin
```

A `connected` line means that cmux admits sshd. `unavailable` with `refused` means that the mode is still `cmuxOnly`.
The loop names the mode to set and never changes it. cmux's Settings call it **Socket Control Mode**, and the value
**Automation mode** (source).

## Typing

`mobile.terminal.input` takes `text` only. `{bytes}` answers `invalid_params`, `Missing text` (captured). cmux parses
the text before the program receives it (source):

| In `text` | What cmux does |
|---|---|
| `\r`, `\n`, `\r\n` | writes one CR byte |
| tab | presses Tab |
| `0x08`, `0x7f` | presses Backspace |
| ESC that starts a recognized CSI or SS3 navigation sequence | presses that key |
| other complete CSI, OSC and DCS sequences | passes the bytes through |
| a lone ESC | presses Escape |
| anything else | writes it |

Two observations of a trailing `\r` conflict. The design spike's table records a capture where it did not run the
line. A second capture the same day shows `printf "spike"\r` running in fish, with `spike⏎` and a new prompt before
anyone sent an Enter key. The source writes a CR. The probe sends `x\r` five times.

A line break in `input` submits. Multi-line paste goes through `mobile.terminal.paste` with `submit_key: "none"`,
which brackets the text when the program turned on mode 2004 (source). The method's default submits, and it turns
Return into Ctrl-Return for a multi-line paste into Claude Code.

`surface.send_key` takes a name (source): `enter`, `escape`, `tab`, `shift+tab`, `backspace`, `delete`, `up`, `down`,
`left`, `right`, `home`, `end`, `pageup`, `pagedown`, and modifier forms such as `ctrl+r`, `shift+enter` or
`alt+enter` over letters and editing keys. An unknown name answers `invalid_params`, `Unknown key`. `send_key` with
`enter` returned ok in a live shell (captured).

Without `surface_id`, a request acts on the focused terminal (source). The loop refuses anything but a UUID.

## Key measurements

Not yet measured.

| Class | The loop sends | The program receives |
|---|---|---|
| Enter | `send_key enter`, or `\r` in `input` | unverified |
| Escape | `send_key escape` | unverified |
| Tab, Shift-Tab | `send_key tab`, `shift+tab` | unverified |
| Arrows, Home, End, Page | `send_key` | unverified |
| Ctrl-letter | `send_key ctrl+<letter>` | unverified |
| Shift-Enter | `send_key shift+enter` | unverified, including whether it differs from Enter without the kitty keyboard protocol |
| Paste with newlines | `mobile.terminal.paste` with `submit_key: "none"` | unverified |
| UTF-8 | `input` | unverified |
| Kitty keyboard sequences from the phone's terminal | `input` | unverified. cmux's parser may split a `CSI u` sequence |

The key names live in `CmuxHostLoop+Script.swift`: `KEYS`, the modifiers over `MODIFIABLE`, and `TYPED_KEYS`. cmux
can press a modifier with Enter, Escape, Tab, Space, Backspace, Delete, an arrow, a backslash or a letter. It names no
function key and no modified Home, End or Page key, so the loop refuses those. It names no Ctrl-] either, and the loop
types its byte instead (source for all three, unverified live).

## Screens

| Fact | Known by |
|---|---|
| A new pane's replay can be `ok` with no `render_grid` | captured |
| Without a grid, cmux can send `snapshot_data_b64` or `data_b64` instead | source |
| Replay during a resize can answer `viewport_transition` | source |
| A closed or unknown surface answers `not_found`, `Terminal surface not found` | captured for an unknown id |
| `render_revision` advances on every capture | source |
| Resolving a terminal that was never shown on the Mac starts it | source |
| Which other grid fields change while a pane is idle | unverified. The probe reports them |
| Replaying a hibernated agent's terminal resumes the agent | source |

The loop emits a grid when it differs from the last one in anything but `render_revision`,
`terminal_theme_revision`, `state_seq` and the other capture counters.

A 111×37 grid is 12.5 to 15.3 KB of compact JSON, and the two themes are 5.5 KB of that (captured). The loop sends
grids verbatim. A busy pane at 15 Hz could reach about 230 KB/s. Omitting unchanged themes would save more than a
third.

## Pane size

| Fact | Known by |
|---|---|
| `mobile.terminal.viewport` with `client_id` holds that client's size until it is cleared | captured (set and clear), source |
| The same fields on `mobile.terminal.replay` set a size that expires 5 s after its last renewal | source |
| cmux keeps sizes per surface and per `client_id`, and closing a control socket releases nothing | source |
| cmux clamps columns to 20–300 and rows to 5–120 | source |
| The reply showed the policy `smallest` over the Mac and the phone | captured |
| On the control socket, only `mobile.terminal.viewport` refuses a device the Mac disconnected, with `detached`. Input, paste, replay and `send_key` are not gated there | source |
| `mobile.terminal.viewport` with a `client_id` and no size changes nothing | source |

The loop never sends the lasting form. It renews the 5 s form through replay, so cmux frees the pane even when the
loop is killed or the link drops. The loop also clears its size on detach, exit, end of input and signals.

Each attachment sizes the pane under its own client id, `kevin-<install>-<attachment>`, so one viewer can neither
renew nor clear another's size. Under `smallest`, two live sizes would give the minimum. The loops on one Mac
therefore name the viewer used last in `~/.cache/kevin-cmux/claim-<surface>`, and every other one stops renewing and
clears its own size. Under `smallest`, a phone larger than the Mac window does not enlarge the pane.

Because the socket does not gate input, the loop asks `mobile.terminal.viewport` with no size before every input,
paste, key and close, and once a second. A `detached` answer ends the attachment, and the terminal stays refused to
that install until the user reopens it. A disconnect that lands between the question and the key is not caught. cmux
lists a device to disconnect only once it has sized the pane. Live behavior of the disconnect is **unverified**.

The same directory holds `exec-<install>`, which retires an earlier loop of one install, and the 0600 file that
carries a new terminal's environment until its program starts.

## Inventory

`mobile.workspace.list` lists `terminals` (id, title, current_directory, is_focused, is_ready, agent_source,
agent_state) apart from `surfaces` of every kind (captured). The loop keeps terminals only, so browser surfaces never
appear. cmux derives `agent_source` and `agent_state` from the agent processes it tracks (source), and both were null
for a plain shell (captured).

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
  line, so `system.tree` can name the tty.

The tests run the command under zsh, bash, sh and fish, with stand-ins for `tty` and `nc`. A live launch is
**unverified**: whether cmux starts it before the terminal is shown or read, what the pane does when the program
exits, whether the wrappers take effect and whether the tty report arrives.

## Foreground process

`system.tree` with `all_windows: true` names each surface's `tty`, which cmux knows only after the pane's shell
integration reports it (source). The loop then runs `ps -axo pid=,pgid=,tpgid=,tty=,comm=` once a second and gives
each terminal the leader of its tty's foreground process group, or the lowest surviving member. `comm` is the name
`ps` shows, so an agent that runs under Node reads as `node`. Both the tty and the `ps` output are **unverified**
live. A terminal without them lists with null fields.

## Python on the Host

macOS ships `/usr/bin/python3` as a stub until the Command Line Tools or Xcode are installed, and running the stub
opens an install dialog. The loop's shell script runs it only when `xcode-select -p` succeeds, then tries Homebrew's
paths, and otherwise reports `python_missing`. The tests run the program under Python 3.9.6. A Mac without the tools
has not been tried.
