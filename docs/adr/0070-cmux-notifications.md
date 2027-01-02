---
status: proposed
---

# cmux notifications come from cmux's unread notices

Amended 2027-01-01 (see [Update 2027-01-01: Live Activities](#update-2027-01-01-live-activities)):
the Helper also drives Live Activities for cmux panes.

Agents running in cmux panes need Blocked, Error and Done pushes while no phone
is connected. The Host Helper already sends those for herdr-core, tmux and Rex
(ADRs 0033, 0046 and 0054). cmux reports in two ways on its control socket: an
event stream, and a list of notifications that it keeps per surface with a read
flag.

The event stream cannot decide a push on its own. cmux replays at most 4,096
events from memory, sequence numbers restart with the app, and a client with an
old cursor can silently skip events from a new process. A raw `Stop` hook also
carries no subagent marker.

## Decision

- **Connection.** The Helper opens `cmux.sock` itself (`CMUX_SOCKET_PATH`, else
  `~/.local/state/cmux/cmux.sock`) while a device is registered for the session
  `cmux`. It sends `events.stream`, `mobile.workspace.list`,
  `notification.list`, `window.list`, `system.identify` and, for an alert's
  detail, `feed.list`, all reads. It never
  starts cmux or changes its socket mode. A missing or refusing socket is retried
  with a delay that doubles up to one minute.
- **The event stream may close.** cmux writes events to a non-blocking socket and
  closes the stream as soon as that socket is full (`SocketTransport.writeAll`
  in the Sept-24 source; on 0.65.2 replays were cut off). The Helper cannot
  enlarge the buffer, so it asks for less and recovers. It subscribes by event
  name, which cmux applies to replayed and live events: six agent hooks,
  `sidebar.metadata.updated`, `program_status.changed` and
  `notification.created`. A closed stream is subscribed again after 250 ms, from the last event
  received or, once a replay is read through, the sequence it covered (a
  heartbeat's counts events not yet written), and after 20 ms while a replay is being read through.
  Only subscriptions that fail before their acknowledgement back off. A replay that delivers
  nothing is tried again with a growing wait, and skipped only after a minute of one cmux
  process's replay, with a log line. The log says when the stream starts
  dropping and when it has held for a minute.
- **Snapshots outlive the stream.** They go on over the request connection while
  the stream is down. A request connection that cmux closed is reopened, and is
  trusted once a live stream shows which cmux it reaches. A notification older
  than this cmux's first look is the only thing treated as old, so a turn that
  finishes during a drop pushes once.
- **The cursor.** The stream starts from the last sequence number kept, and from
  the start for a cmux it has none for, so panes are classified by hooks sent
  before the Helper connected.
- **What decides.** Events only say when to look. Each look takes a snapshot, and
  one notification of each surface decides, by the start of its subtitle: the
  newest with a subtitle listed here, else the newest. An unlisted one marks
  nothing as seen.

  | Subtitle | Meaning |
  |---|---|
  | `Permission` | Blocked |
  | `Error` | Error, sent under the Blocked trigger |
  | `Completed` | Done |
  | `Waiting`, `Needs input` | Blocked, unless the turn already finished |
  | anything else | nothing |

- **Episodes and turns.** A Blocked or Error episode lasts until a prompt is
  submitted, the notification is cleared, or the sidebar reads Running after the
  notification was read. A tool running beside an unread prompt ends nothing, so
  a subagent's tools cannot cause a second push. A prompt answered from the phone
  can stay unread, so a new `Permission` or `Waiting` notification also opens a
  new episode when work and then a new `PermissionRequest`, `AskUserQuestion` or
  `ExitPlanMode` hook came after the episode began. Each finished turn pushes at most once. A new
  `Completed` counts as another turn when work was seen since the last, or when
  it comes more than 30 seconds later. A `Waiting` after a finished turn is the
  idle reminder unless a question was asked since. A submitted prompt outdates
  every notification before it.
- **Oh My Pi's dialogs.** cmux creates no permission notification for Oh My Pi,
  but Oh My Pi writes `blocked` in its root OSC 7501 record while a dialog,
  question, plan review or console waits (`run-status.ts`, 19.0.1), and cmux
  forwards program status as `program_status.changed`. For an `omp` pane only,
  that record opens a Blocked episode, and its next state ends it. A later
  `blocked` report is another dialog and pushes again. A tool running
  beside the dialog, a cleared notification and an old read notification leave it
  open. Other agents' records are not read, because their permission prompts
  already arrive as notifications. After lost events an open dialog
  stays, unconfirmed, because a dialog still open is never reported again: a
  later report, a submitted prompt or a newer notification ends it. A dialog
  that closed in the lost events can therefore push once, which costs less than
  an Agent left waiting unannounced. Its `error` state is not read.
- **Seen.** A read notification is seen. So is a pane that is focused in a
  frontmost cmux window while the user is at the Mac: its screen is unlocked and
  it had input in the last two minutes. A finished turn seen that way pushes
  nothing. A prompt seen that way waits, and pushes if it still stands after the
  user leaves. An unreadable screen,
  idle time or focus counts as away. (Amended 2027-01-01: the Helper no longer
  reads focus. A user active at the unlocked Mac has seen every pane, and a
  prompt seen that way does not push later.)
- **Which processes count.** Hooks and sidebar reports name a process. It pushes
  nothing when it has no terminal, was started by another agent (a script that
  launches a binary of the same name is one agent), runs a one-shot command
  (`-p`, `--print`, `--prompt`, `codex exec`), or is marked by cmux as a managed
  subagent. Flags are read up to the first free word, because `ps` shows a prompt
  unquoted. A Claude Code process gone before the first look pushes nothing. The
  other agents' hooks may name a shell that has already exited, and an event sent
  before this cmux was watched may name a process long gone, so a gone process
  judges nothing in either case. A
  nested worker leaves the interactive agent around it alone. A verdict is read
  again after a minute, because the system reuses process ids.
- **One sender per pane.** A process with a non-empty `HC_TERMINAL_ID` or
  `HC_SCOPE`, or whose environment cannot be read, belongs to the herdr-core
  follower. The
  Helper logs the unreadable case once. It keeps what it read of that process
  before. A process it has never read is looked at again at its next report, and
  its notification waits for that. A process under a tmux
  server that a device is registered for belongs to the tmux follower.
- **Restarts.** A notification older than the first look at this cmux process is
  old news. The Helper keeps the process's `boot_id`, last sequence number, pane
  verdicts and what it sent under `cmux/`, so a restart of either side repeats
  nothing and still sends what arrived in between.
- **Contents.** The push is the v1 envelope: surface id, agent kind (`claude`,
  `codex`, `omp`, `agy`), status, the working folder's name, a title and a
  `detail` (`{k, head?, text?, opts?}`) saying what the agent asks or said. All of
  it is sealed with the device's Notification Key; the APNs alert text stays
  generic.
- **The title is the pane's own name.** It is the title cmux lists for the
  terminal, without the status glyphs an Agent puts in front, which is what the
  app's Agents list shows for that row, taken from the same snapshot that decides
  the alert and so not kept across a rename. It is one line of at most 80
  graphemes, stripped as a detail is. Without a name, with one equal to the
  agent's label or the folder, or with `include_text` off, the title is the agent's
  label. cmux writes these titles from the conversation, so a title can say what
  the work is about, and it goes only inside the sealed envelope, never into the
  APNs text or a log. Workspace titles are never sent: a workspace holds panes
  of several Agents. A name is sealed with `named: true`, right after `title`, and
  the key is absent for the agent's label. Before build 45 cmux put the notice's body
  in `title`, which no field of an old envelope tells from a name, so the app shows a
  cmux pane's title as its name only when `named` is true. Other servers' titles
  need no marker.
- **Where a detail comes from.** A question, permission or plan comes from
  cmux's pending feed requests (`feed.list`; a plan arrives as the tool input's
JSON text, and its `plan` is what is shown), else from the agent's
  transcript: an open question or plan, or the one open tool the notification
  names, never a `Task` or `Agent`. A finished turn or an error comes from the end of the
  transcript: Claude Code's `<config>/projects/*/<session>.jsonl` or Codex's
  rollout, found by the session a hook named and the agent's own
  `CLAUDE_CONFIG_DIR` or `CODEX_HOME`. Failing those, the cmux notification's
  body is the text. Only the last 512 KB of that one file is read, and only if
  it is a regular file the user owns, reached from that folder through no
  link, checked before and after it is opened.
- **Only this turn.** A feed request must name the pane's session, be pending,
  and be made within ten seconds before the notification; two that fit mean
  neither is used. Transcript words must come after the turn's prompt, no
  later than the notification, and before any later prompt. cmux writes a
  notification's time to the second (`ISO8601DateFormatter` without fractions,
  Sept-24 source), so anything stamped within that second counts as no later; a
  request made later in that same second cannot be told apart. A
  prompt newer than the notification by any amount, or another session in the
  pane, drops the detail, as does a later question. A duration is left out when the transcript's last prompt and the
  last prompt a hook reported differ. A detail gets one second for the whole decision, then the
  alert goes without it, and an alert that a detail makes too large for APNs is
  sent without it. A retried send repeats the detail first found.
- **Turning it off.** `{"include_text": false}` in `cmux-notify.json` in the
  Helper directory sends no detail and reads neither the feed nor a transcript.
  A file there that is not JSON counts as off.
- **One line per pane.** For the app's Agents list the Helper also keeps
  `cmux/summaries.json` (mode 0600, replaced by rename, under 240 KB), read by the
  loop: `{v: 1, boot, wrote, panes: {<SURFACE>: {session, pid, k, text, at}}}`.
  `pid` is the process that holds `session` (a hook's, or a live hook-file entry's,
  below), so the loop can show a line only while that process still holds the pane.
  A session no known process named has no line.
  `wrote` is when the file was last written, and it is written again every thirty
  seconds when nothing changed, so a reader can tell a Helper that is gone from one
  with nothing new to say. `k` is `ask`
  (a blocked pane's question, or the tool and command awaiting approval), `said`
  (the newest thing a working Agent said this turn, or an idle one's last message),
  `prompt` (an Agent that has said nothing yet) or `error`. `text` is one line
  of at most 240 graphemes and 700 bytes, stripped as a detail is. It is read by the same
  transcript readers and under the same session and turn rules as a detail, and a
  pane the Helper excludes has none. A prompt is one a person typed: its `origin.kind`
  is `human`, or it has no origin and is not shaped like what the harness writes
  there (a task notification, a queued `<event`, a `<cross-session-message`, an
  interruption, a continued session's summary). A turn the harness began leaves the
  person's turn where it was: a working pane shows the newest words since the last
  person's prompt, else that prompt, else the newest words in the tail. An idle pane
  shows its last message wherever the tail holds it, and when the last 512 KB hold
  none, or only a prompt, the read steps back through 1, 2 and 4 MB once for that
  change of the pane (a working pane is never read that far, but Antigravity's, whose
  step log is small, is). A prompt is shown only when no message is found. A blocked pane with no request or open
  question found shows its last message the same way, an idle one with no words its
  prompt, and an idle Claude pane whose transcript has none, or none newer than the
  entry, the body cmux kept with its `Completed` notification (only for a transcript
  that was read, and only for the session the pane holds). Antigravity's
  words are the `PLANNER_RESPONSE` the model wrote and its prompt is `USER_INPUT`;
  `GENERIC` and `SYSTEM_MESSAGE` records are no words. OMP and Pi have no hook file
  naming a session, so they get no line.
  A working pane is read again after five seconds, and only if its transcript's size
  or time changed. A pane that is idle, blocked or in error is read when a hook or
  notification moves it on. After lost events every line is withdrawn, and a pane
  shows one again only after news of its session: a hook that names it, or a
  hook-file entry proven alive after the loss. A line is
  written only if the newest snapshot still says what it was read for, and the
  owner's choice and the registration are asked again just before the write. The file is only written when its content changes, drops
  the oldest lines past 240 KB, and is removed when `include_text` is off, when no
  device is registered, and when the Helper stops.
- **A pane's session without a hook.** cmux keeps `~/.cmuxterm/{claude,codex,
  antigravity}-hook-sessions.json`, each entry naming a surface, the Agent's `pid`
  and `pidStartSeconds`, its session, its transcript and when it last changed. For
  each pane the Helper looks at the eight newest entries across the three files and
  takes the newest whose process is alive, began when the entry says, and has a
  process group that is the foreground group of its terminal (one `ps -o
  pid=,pgid=,tpgid=,lstart= -p` for them all, taken again after ten seconds and after
  lost events), and whose environment's `CMUX_SURFACE_ID` is this pane's, since a
  process holds the terminal it was started under and a foreground process of another
  pane proves nothing of this one (an unreadable environment omits the seed). An Agent
  put in the background of a pane another now holds is thereby not taken for it. The Agent goes with the session in force, a hook's or an
  entry's (the file that holds the entry says which), whatever cmux's own label says;
  the label is used only for a pane with neither. An entry's process is judged in turn
  with the events, so a hook that arrives meanwhile is not written over. The process is judged as a hook's would be
  (one-shot, nested, herdr-core), and its environment gives the Agent's own config
  folder. A hook that came after the entry still wins: then the entry's
  process is not judged, its Agent is not taken, and it says nothing of the pane
  unless it names the same session. A pane no signal has been
  seen for takes its status from the entry's lifecycle (`idle`, `running`,
  `needsInput`, `backgroundWorkPending`). The seed gives alert details the same
  session, though not the feed's workstream, so a request comes from the transcript.
  A process that ends or leaves the foreground takes the line away. The file is read
  only through no link from the home folder, to at most 8 MB, as a regular file the
  user owns, again when its device, inode, size or time changed, and not at all while
  `include_text` is off. An entry's own `transcriptPath` is never opened: each
  transcript is found from the session id inside the Agent's folder.
- **Cost.** One process table answers for every event sent before it was taken. A
  snapshot is taken every two seconds, and at once for a new notification, a
  submitted prompt or a `blocked` program status. A change of focus waits for the
  next one. Seeding a pane stats cmux's hook files at every snapshot and runs one
  `ps -p` for the entries it needs every ten seconds, while a pane of those Agents exists.
- **Reuse.** The follower is a fourth listener of the existing notifier, so
  debounce, per-device retry, memory and pruning behave as on the other servers.

## Consequences

- A push depends on cmux creating a notification. An agent for which cmux creates
  none gets none. In the cmux source read, Oh My Pi's hooks report a session
  start, a prompt and a stop only, so it is expected to push Done from cmux,
  Blocked from its own program status, and no Error.
- A subagent that asks for permission while an unread prompt already waits, with
  tools running between the two, pushes a second time.
- cmux words subtitles for display. A localized or reworded subtitle sends
  nothing.
- The Helper now runs `/usr/sbin/ioreg`, and reads other processes with
  `/bin/ps` for cmux panes.
- The app writes no seen marks for cmux panes. (Amended 2027-01-01: cmux panes have
  a Live Activity; see the update below.)
- A pane with no hook or sidebar report in cmux's retained events cannot be
  checked against the process rules, and pushes.
- A one-shot run of Codex, Oh My Pi or Antigravity that exits before the first
  look is not recognized.
- A one-shot flag written after the prompt is not seen.
- A push for an Oh My Pi dialog depends on the event stream. The Helper reads
  program status from events only, so a dialog opened while events were lost
  sends nothing.

## Not yet verified

On 0.65.2 the coordinator's capture showed the shape of `notification.list`, ISO
8601 UTC creation times and the subtitles `Permission` and `Needs input`. The
`Completed`, `Error` and `Waiting` subtitles and the `Stop` and
`PermissionRequest` hooks are unverified: they come from cmux source dated
2026-09-24, and the one event sample holds no notification, `Stop` or permission
event. That cmux 0.65.2 forwards a `blocked` program status is also unverified:
the sample holds `working` and `clear` reports only, and the Sept-24 source has
no OSC 7501 handling. Tests run against a fake socket. A live cmux 0.65.2, the
real `ps` titles of Claude Code and Antigravity, `HIDIdleTime` as read by a
launchd service, and an end-to-end push have not been exercised.

## Update 2027-01-01: Live Activities

From Host Helper 0.5.46 (`HostHelperCompatibility.firstWithCmuxLiveActivities`)
the Helper updates a device's Live Activity from cmux panes, through the updater
that core, tmux and Rex Hosts use. An older Helper still sends cmux
notifications. The updater listens to the same follower, so it asks cmux for
nothing more, and both read one snapshot.

- **Which panes.** Those with a known Agent that the process rules above do not
  exclude. A pane whose process could not be judged yet is left out until it is.
- **Status.** A pane shows what its turns say, else what its records last said,
  as the app's Agents list does. Blocked and Error count as waiting for the user.
- **When Done clears.** cmux writes no seen marks, and neither does the app for a
  cmux pane. Opening the pane on a phone therefore does not clear Done, and every
  device sees the same. A pane stops being Done when the first of these happens:
  1. its `Completed` notification is read or cleared in cmux;
  2. the user is active at the unlocked Mac, whichever pane is focused, so a turn
     that ends while they are there never shows as Done;
  3. a new prompt or other work starts the next turn;
  4. the pane closes.
- **Contents.** The pane's own name follows the rule for an alert's title: it is
  sent only inside the sealed state, and with `include_text` off the Agent's label
  takes its place. Workspace titles are not sent.
- **Memory.** `cmux/activity.json` holds what each device was last sent. A new
  cmux process, known by its `boot_id`, starts it again.

Tests run against a fake socket and a fake relay. A Live Activity on a phone fed
by a live cmux has not been tried.
