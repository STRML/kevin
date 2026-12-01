---
status: accepted
---

# The Host Helper sends to APNs itself, with the owner's key

The Host Helper posts each push straight to Apple, signed with a key the owner
puts on the Host.

ADR 0008 put a stateless Push Relay between a Host and Apple, because a user
cannot sign pushes for an app that someone else publishes. In this fork, the
person who runs the Host also builds and signs the app. The upstream relay
signs for the upstream app's topic, so Apple would refuse every push it
forwarded for this app, after the relay had seen the device token, the
ciphertext, the counts and the Host's address. This decision supersedes ADR
0008 for the Host Helper (ADR 0033).

## Decision

- **Direct, over HTTP/2.** The Helper posts to `api.push.apple.com` or
  `api.sandbox.push.apple.com`, chosen by each registration's `env`, with Node
  built-ins only. It keeps one connection per origin.
- **`apns.json`** in the Helper's directory holds `key_path`, `key_id`,
  `team_id` and `topic`. If it or the `.p8` file grants anything to group or
  other, the Helper sends nothing. The Helper reads both files at each push.
- **The key lives outside that directory**, in `~/.config/kevin/`. A Helper
  update replaces only the `app` folder, so `apns.json` survives it. Removing
  the Helper from the app deletes its directory, `apns.json` with it, and never
  the key file.
- **No fallback.** Without a usable `apns.json`, the Helper opens no
  connection, logs each distinct reason once, and leaves every registration in
  place. It ignores `relay_url` in `notify.json`.
- **Nothing counts as sent while unconfigured.** Once `apns.json` becomes
  usable, the next report that covers an Agent sends what then holds: Blocked,
  Error or an unseen Done. That report is the next poll on tmux, the next
  update on Rex and the Agent's next event on herdr-core. A Helper restart
  covers every Agent.
- **One provider token.** The Helper reuses an ES256 JWT for 50 minutes: Apple
  refuses one older than an hour and throttles a key that signs more than once
  in 20 minutes. Only a different key, key id or team id signs sooner, so
  editing the rest of `apns.json` does not. After `ExpiredProviderToken`, it signs again only if the token
  is older than 20 minutes.
- **Which refusals remove a registration.** A 410 removes it. Apple answers
  400 `BadDeviceToken` both to a dead token and to a good one sent to the wrong
  environment, and an Xcode build holds a sandbox token where a TestFlight
  build holds a production one. So the Helper tries the other environment once.
  If that accepts, the Helper writes that `env` into the registration. If both
  refuse, it removes the registration. A 403 or a topic refusal points at a
  fault in `apns.json`, so the registration stays for the corrected file to use,
  and so it does when the second environment cannot answer.
- **No retry storm.** With no relay to rate-limit a Host, the sender limits
  itself. Sends to one token go one at a time. It tries a 429, a 5xx or a
  connection failure three times, or once when the answer carries
  `Retry-After`, in seconds or as a date. After a failed send it pauses the
  token. A 5xx or a connection failure pauses the whole origin, and so does a
  provider token refusal, since a key may be issued for one environment only.
  The pause doubles from 8 seconds to 15 minutes and is never shorter than
  `Retry-After`, up to that ceiling. A send during a pause fails without a
  request. A changed `apns.json` or key ends every pause, and a success ends
  only the pauses that began before it was sent.
- **An alert APNs may have taken is not sent again.** A GOAWAY names the last
  stream APNs may have acted on. The Helper opens a new connection for what
  follows, lets the old one's pushes finish and closes it. It sends again what
  the GOAWAY refused. An alert inside the named range that then gets no answer
  counts as sent, with a log line, because sending it again could show it twice.
  That holds whatever the GOAWAY's error code, since RFC 9113 gives the last
  stream id the same meaning for all of them. It does not hold for a GOAWAY
  naming the largest stream id, which a server sends before it knows the last
  one, nor for a push APNs resets on its own: both are tried again. An
  unanswered Live Activity push is always tried again: the retry carries the same
  bytes, so it shows the same state, and a lost end would leave the activity on
  screen. A 200 counts as sent however its stream ends, and a refusal whose
  reason is cut off is tried again rather than guessed at.
- **A bad `apns.json` stops pushes only.** A directory, a named pipe, an open
  file mode or a malformed field is logged and leaves the rest of the Helper
  running.
- **Same ciphertext.** Alerts and Live Activities keep the AES-256-GCM
  envelopes sealed with the device's Notification Key, and the `aps` bodies the
  relay built. Logs name a device by its key id and include no part of a token.
- **Plugin hooks.** The Herdr TUI hooks still send through a relay, and only to
  a `relay_url` set explicitly. There is no default, and the upstream relay's
  hosts read as unset.
- **A bounded log.** Once `helper.log` passes 1 MiB, the Helper cuts it in
  place to its newest 256 KiB, and reports a failure to do so once. launchd holds the file open for appending, so a
  rename would not move that output, and a second file would survive the app's
  uninstall.

## Live Activity counts stay in plaintext

The Helper still sends `content-state.counts` unsealed. The app's
`AgentActivityAttributes.ContentState.counts` is not optional, and ActivityKit
drops a whole update whose content state fails to decode. The widget also draws
from the counts when the envelope is missing, emptied for size or cannot be
opened, and the compact Dynamic Island always does. Sealing the counts needs
changes to the Swift type, the widget, the sealed plaintext and the shared
vectors together, and an older app would then drop every update. Without a
relay, only Apple sees them.

## Consequences

- The Host holds a key that can push to every installation of the team's apps.
  If the Host is lost, revoke that key.
- Pauses and the provider token live in memory. A restarted Helper signs again
  and tries at once.
- A Mac that sleeps sends nothing while asleep. Its first push afterwards may
  spend one try finding that the old connection is dead.
- The test override `origins` accepts only loopback HTTP, so no `apns.json` can
  send a provider token or a device token to another machine.
