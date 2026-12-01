# cmux backend and own TestFlight build

The app polls cmux's socket on the Mac and mirrors panes to the phone over SSH. cmux needs no patch, and no session
needs a relaunch.

Status: draft, spike-backed. Base: upstream Heeler 70f33a855 (Apache-2.0).

## Why

Sam runs about 22 agents (Claude Code, Codex, OMP, Antigravity) in cmux panes. Sam wants them on a phone without
wrapping every launch in herdr-core and without a third-party push relay.

## Goals

1. List every cmux workspace and terminal, then open, read and type into any of them.
2. Show structured Chat for agents in those panes.
3. Open a new terminal and a new agent.
4. Send Blocked, Error and Done pushes to APNs from the Mac with the user's own key.
5. Ship to TestFlight internal testers under the user's team and bundle ID. The name is neither Heeler nor cmux.

Later: swarm rooms over `swarm --json rooms`, `roster` and `watch`.

Non-goals: Windows or Linux hosts, App Store release, Android, and surviving a cmux quit (`hc-agent` covers that).

## Measured on cmux 0.65.2, automation socket mode, 2026-12-01

| Call on cmux.sock | Result |
|---|---|
| `mobile.workspace.list` | 9 workspaces, 16 KB |
| `mobile.terminal.replay` | Styled grid, modes, cursor, scrollback. 17-32 KB. 243 calls/s on one connection |
| Replay of a pane just created | `ok` with no `render_grid`; the call one second later had one |
| `mobile.terminal.input {text}` | Typed into a live shell; the trailing `\r` did not run the line in that capture |
| `mobile.terminal.input {bytes}` | Refused: `Missing text` |
| `mobile.terminal.viewport` | Pane became 50x30; `clear` returned ok |
| `mobile.events.subscribe` | `method_not_found` |
| Process outside cmux, empty environment | Admitted. From sshd: not tested |

## Approaches

| Approach | Trade-off | Verdict |
|---|---|---|
| A. Poll replay on the Mac and send only changed grids over one SSH exec | No cmux patch; latency is the poll interval | Picked by Claude; Sam asked for direct mirroring |
| B. Patch cmux to serve `mobile.events.subscribe` on the socket | True stream; needs a cmux fork or an upstream merge | Later, same wire format |
| C. Use an attach ticket and cmux's paired-phone listener | True stream; may depend on cmux sign-in | Rejected |

## Design

```
CmuxHostLoop (one script, one SSH exec)          app
  list every 1 s, on change  ───── NDJSON ─────▶ CmuxInventory ─▶ console projection
  replay attached pane, 15 Hz,
  emit when the grid changes ──────────────────▶ CmuxGridEncoder ─▶ VT bytes ─▶ TerminalAttachSession
  stdin: input, key, viewport, create, close ◀── CmuxPaneAttach
```

- `ServerKind.cmux` gets its own `CmuxTransport` beside `TmuxTransport`. The tmux projection is the model.
- `CmuxGridEncoder` is pure: it turns a grid into VT bytes, first a full paint and then row differences.
- Chat binds through `ProcessScope.cmux(surfaceID)`, which matches `CMUX_SURFACE_ID` in the agent's environment.
- Agent status comes from cmux's own state in `mobile.workspace.list`. Its coverage per agent is not yet checked.
- Host Helper gets a direct APNs sender that reads a `.p8` file (mode 0600) in place of the relay.

## Failure matrix

| # | Failure | Required behavior |
|---|---|---|
| 1 | cmux is not running, or the socket is missing | Show Not Running; never retry in a busy loop |
| 2 | The socket mode refuses sshd | Name the mode to set; never change it |
| 3 | Replay has no `render_grid` | Keep the last paint and retry; never clear the screen |
| 4 | The pane closes while attached | End the attach with a reason; send no input afterward |
| 5 | Input while disconnected | Refuse it visibly; never queue and replay it |
| 6 | SSH drops with a viewport set | Clear the viewport on the next connect |
| 7 | Two phones open one pane | Both see output; the last active one sets the size |
| 8 | Wide, combining and emoji cells | Columns match the grid |
| 9 | Alternate screen enters and exits | Repaint; never duplicate scrollback |
| 10 | cmux restarts mid-session | Reopen the socket; stale surface IDs never receive input |
| 11 | A surface moves | Address input by UUID only |
| 12 | 22 panes listed, one attached | Poll only the attached pane |
| 13 | APNs rejects a token | Drop the registration; never retry in a storm |
| 14 | Swarm or headless workers run | List only cmux surfaces |

## Open before TestFlight

App name, bundle ID, App Store Connect record, APNs key, the sshd access test, and limits on the phone's SSH key.
