# Privacy Policy

_Last updated: December 9, 2026._

Kevin is a native iOS console for coding agents running on your own machines
in cmux, [herdr](https://herdr.dev), tmux, and Rex. It connects to
machines you control ("Hosts") over SSH. Kevin has no user accounts,
advertising, analytics, or tracking. Your SSH credentials, terminal output,
prompts, files, and live agent sessions travel directly between your device
and your Hosts over SSH.

Agent Notifications and Live Activity updates are encrypted end to end on your
Host and forwarded to Apple Push Notification service (APNs) through Kevin's
stateless Push Relay (`https://kevin-push-relay.sreed.workers.dev`), or sent
directly from your Host to APNs if you supply your own APNs key in `apns.json`,
as described below. Optional Overlay Networks use the Tailscale, ZeroTier,
EasyTier, or tailcat services you choose, and optional Voice Input either turns
speech into text on your device or sends recordings to the speech service you
choose, as described below.

## Data stored on your device and Hosts

- **SSH credentials.** The Device Key's private half is generated on your
  device, remains in the iOS Keychain, and never leaves the device. Host
  fingerprints are stored locally. A saved Host password is also stored in the
  Keychain.
- **Notification Keys.** A separate Notification Key is generated on your
  device for each Host. It is stored in the shared Keychain and mirrored in the
  app's shared container so Live Activities can be decrypted while the device
  is locked. The mirror is protected until first unlock and excluded from
  backups. Kevin copies the key over SSH to the corresponding Host so the
  Host Helper can encrypt notifications. No push service receives this
  key.
- **Host list and settings.** Your Hosts and Kevin settings are stored locally.
  Each Host stores its own notification registration and delivery preferences.
- **Live agent activity.** Terminal output, prompts, and pane contents travel
  only over the SSH connection between your device and your Host, which is
  encrypted end to end even when an Overlay Network carries it. The limited
  notification data described below takes a separate route, and so does a
  Voice Input recording sent to a speech service, which goes there before its
  text reaches the draft.
- **Changes.** For each Agent with a working directory whose row the
  Agents list shows, Kevin asks git on your Host for the Checkout's branch
  or detached commit, its upstream branch and how many commits it is ahead
  of and behind that branch, its latest commit's subject and time, and its
  changed file names and line counts: when the row first shows, when the
  Agent stops working while a row shows it (or when a row next shows it),
  and when you open Changes. Changes also asks for file contents and diffs
  as you open them. They travel only over the SSH connection between
  your device and your Host, and Kevin keeps them in memory while the
  Agent stays in the list and does not save them.
- **Chat.** When you show Chat for a Claude Code, Codex, Pi, Oh My Pi, Grok
  Build, OpenCode or Antigravity CLI agent, Kevin reads the conversation
  that agent's own program records on your Host: the transcript file Claude
  Code, Codex, Pi, Oh My Pi and Grok Build write, and the
  `transcript_full.jsonl` Antigravity CLI writes for each conversation in its
  data folder, `~/.gemini/antigravity-cli` by default. For OpenCode, Kevin
  runs a short read-only query on your Host, with the sqlite3 or python3
  already there, that reads only the conversation Chat shows from OpenCode's
  database. It never reads OpenCode's settings or credentials and never
  changes the database. Through herdr Kevin also reads the agent's screen,
  to check its input box before sending a message and to show a dialog the
  agent is waiting on. Both travel only over the direct SSH connection
  between your device and your Host, and Kevin never changes or deletes the
  transcript. Kevin saves the conversation it has read, without tool
  output, in a cache on your device. The cache uses iOS Complete file
  protection, so it cannot be read while the device is locked, is excluded
  from backups, holds at most 300 MB, and drops a conversation not opened
  for 30 days. For Grok Build, right after you send
  from Chat, Kevin reads the lines Grok Build added to the
  `prompt_history.jsonl` it keeps for the agent's working folder, to check
  which session recorded your message. Those lines can include prompts from
  other Grok Build sessions in the same folder; Kevin compares and discards
  them, without storing or showing them. For Antigravity CLI, after you send
  from Chat, Kevin reads up to 64 KiB of the lines Antigravity CLI added to
  the `history.jsonl` in its data folder, to check which conversation
  recorded your message. Every Antigravity CLI using that data folder writes
  its prompts there, so those lines can include prompts from your other
  Antigravity CLI conversations, in any working folder; Kevin compares and
  discards them, without storing or showing them.
- **Files.** When you open Files from an Agent, Kevin lists the folders you
  browse on your Host and reads the files you open, through the SFTP of the
  same SSH connection. It never changes, creates or deletes anything on the
  Host. Text is read up to 1 MB at a time. An image, video, sound or
  document you open, a text file read whole, and any file you share or save
  is copied to a cache on your device, as is an image or video from your
  Host that Chat shows or plays, so it opens again without downloading. The
  cache cannot be read while the device is locked, is excluded from backups,
  holds at most 500 MB, and drops a file not opened for 7 days. Closing an
  Agent in Kevin, or removing its saved Chat, deletes the files opened from
  it, unless another Agent opened them too. A file that changed on your Host
  downloads again. A file you share or save goes where
  you send it, and that copy is no longer Kevin's to delete.

- **Overlay Networks.** Network settings are stored locally. Tailscale auth
  keys, EasyTier network secrets, tailcat addresses, and the device's
  ZeroTier identity are stored in the Keychain. Tailscale's node state is
  stored in the app's container, protected until first unlock and excluded
  from backups.
  Deleting a network deletes its secrets and state; the ZeroTier identity
  goes with the last ZeroTier network.
- **Voice Input.** The service you choose, On Device's language, and their
  settings are stored locally. Its API key is stored in the Keychain on this device only. A
  Custom URL's key is tied to that URL, so changing the URL deletes it.
- **Paired Apple Watch companion.** When you install Kevin on a paired Apple
  Watch, the iPhone app transfers compact, redacted snapshots over Apple's
  `WatchConnectivity` link so the Watch app and watch face complications can
  show your agents, pending actions, and usage/rate-limit summaries. Those
  transfers include host names, host health counts, agent titles, status and
  action summaries (with common credentials redacted), safe non-persistent
  approval choices, and usage totals. When the app's "Show last message"
  setting is turned off, last-message previews are omitted from Watch
  snapshots. SSH Device Keys, Host passwords, Notification Keys, Overlay
  Network secrets, and Voice Input API keys never leave the iPhone and are
  never transferred to the Watch. On the Watch, the latest snapshot is cached
  in the watch-only App Group container (`group.com.samuelreed.kevin.watch.shared`),
  protected until first unlock (`completeFileProtectionUntilFirstUserAuthentication`)
  and excluded from backups. Watch face complications and the Smart Stack
  compact Live Activity receive no terminal excerpts or last-message previews
  and apply `.privacySensitive()` so host names, agent titles, spend figures,
  and usage percentages are redacted when the wrist is down or the device is
  locked. Commands you trigger from the Watch relay back to the paired iPhone
  app over `WatchConnectivity` and never go to Kevin's developer or the Push
  Relay.

## Overlay Networks

Overlay Networks are optional. When you add a Tailscale, ZeroTier, or
EasyTier network, or a tailcat tunnel, Kevin runs that network's software
inside the app to reach your Hosts. Kevin's developer operates none of these services. The
providers, the servers you choose, and the third-party servers named below
handle this data under their own privacy terms. SSH still encrypts everything
between your device and your Host, so these services and any relays see
encrypted packets and network metadata, never terminal content or SSH
credentials.

- **Tailscale.** Kevin signs in to the coordination server (Tailscale's by
  default, or one you enter, such as Headscale) and registers this device
  with its device name, keys, and network addresses. While connected, the
  device keeps a connection to a nearby DERP relay (Tailscale's, or those
  your server lists), which learns its IP address. Traffic passes through a
  relay until a direct path works, or when none does. Tailscale's log upload
  is turned off.
- **ZeroTier.** Kevin contacts ZeroTier's root servers (including for a
  network with custom roots), any custom roots or moons a network names, and
  the network's controller, such as ZeroTier Central. They learn the device's
  ZeroTier node ID, the networks it joins, and its public IP address and
  port. One ZeroTier node serves every ZeroTier network in Kevin, so each
  set of roots may also learn which ZeroTier addresses the device looks up on
  the others. To allow direct connections, the node may ask your local router
  to open a port mapping (UPnP or NAT-PMP).
- **EasyTier.** Kevin connects to the peers you enter or, for a Config
  Server network, to that server and the peers it assigns. A Config Server
  knows the network secrets and receives this device's machine ID, device
  name, and the state of its networks; entering only a user name uses
  EasyTier's public server at `config-server.easytier.cn`. Members of the
  network learn this device's name and IP addresses. To find direct paths,
  EasyTier also queries public STUN servers, EasyTier's own and third-party
  ones such as Xiaomi's, Bilibili's, Cloudflare's, and Twilio's, which learn
  the device's public IP address.
- **tailcat.** A tailcat address holds everything needed to reach the machine
  that printed it, so Kevin signs in to no service and registers this device
  with none. For an address that names a relay region, Kevin fetches the
  list of relays from `tailcat.dev`, which Tailscale operates, and connects
  to a relay there; an address that names its own relay uses only that one.
  The relay learns the device's IP address and the tunnel's public keys.
  Traffic passes through the relay until a direct path works, or when none
  does. tailcat uploads no logs.

Deleting a network or signing out of Tailscale in Kevin does not remove the
device from the provider. Remove it in the provider's admin console, or ask
the server's operator. Deleting a tailcat tunnel removes its address from
this device only: the address keeps working for anyone who has it until the
machine's key is replaced.

## Voice Input

Voice Input is optional and stays off until you choose On Device, or a speech
service in Settings with your own API key and your agreement to send
recordings there. Kevin's developer operates none of these services and
receives no recordings, text, or keys.

With On Device, available from iOS 26, Apple's dictation model on your device
turns speech into text as you speak, using the Keywords you enter as hints.
Nothing is uploaded. Kevin downloads the language's model from Apple when you
ask in Settings.

With a speech service, when you tap the microphone in the Composer, Kevin
records until you tap again, for at most two minutes, and uploads the
recording over HTTPS (a secure WebSocket for Volcengine) to the
service you chose: OpenAI (`api.openai.com`), DeepInfra (`api.deepinfra.com`),
ElevenLabs (`api.elevenlabs.io`), SiliconFlow (`api.siliconflow.cn`),
Volcengine (`openspeech.bytedance.com`), or a Custom URL you enter. With
Volcengine's **As You Speak**, the default, Kevin sends the audio while you
speak and shows its text as it arrives; if that connection fails, it sends the
whole recording to Volcengine once you stop. The upload
carries the audio, the model name, your API key, any language hints you select,
and any Custom request fields you configure. OpenAI, DeepInfra, SiliconFlow,
and Custom also receive the Keywords and Prompt you enter in Settings.
ElevenLabs receives the Keywords only while **Send Keywords** is on, and
never the Prompt. Volcengine receives the Keywords, never the Prompt.
Kevin puts the returned text in your Composer draft. You choose when to send
it to your Agent. The service processes the
recording, and bills your key, under its own privacy terms. A Custom URL sends
the recording wherever that URL points, under the terms of whoever runs it.
Kevin refuses redirects, so a recording never goes to a different host from
the one you agreed to.

While Kevin records, the audio is kept in memory only, never in a file. It
stays there until its text arrives or you dismiss it; after a failed upload it
is kept so you can retry. It is never saved or backed up.

## Coordinator

Coordinator is optional and stays off until you enable it in Settings and
approve its destination. You can connect it to a local model server on one of
your own Hosts over an authenticated SSH loopback tunnel, or to an HTTPS
OpenAI-compatible endpoint you enter with your own API key (stored in this
device's Keychain). Kevin's developer operates none of these services and
receives no prompts, session summaries, recordings, or keys.

Coordinator sends your prompts and compact session status handles to the
destination you approved. Excerpts of an Agent's chat or terminal screen are
redacted for common credentials and sent only when you ask Coordinator to
inspect that Agent. If you use On Device speech-to-text, audio never leaves the
device; if you choose On-Device Kokoro speech synthesis, the open-weight CoreML
model downloads separately from HuggingFace only when you tap Download, is
stored locally excluded from backups (removable anytime in Settings), and
synthesizes speech offline on your device without sending reply text off the
phone. If you choose remote speech-to-text or speech synthesis, audio stays in
memory only, travels over your SSH tunnel or HTTPS with redirects refused, and
is never written to a file. Coordinator runs in the foreground only and tears
down microphone capture whenever the app leaves the foreground.

## Agent Notifications

Agent Notifications and Live Activities can tell you when an agent is blocked,
failed or done while Kevin is in the background or closed. By default, the Host
Helper on your Host seals each notification with your per-Host Notification Key
(AES-256-GCM) and posts the ciphertext to Kevin's stateless Push Relay
(`https://kevin-push-relay.sreed.workers.dev`, hosted on Cloudflare Workers with
request logging disabled). The relay signs the APNs provider JWT and forwards
the ciphertext verbatim to Apple Push Notification service (APNs). It has no
database, queue, or message log, never receives Notification Keys, and cannot
decrypt notification content.

Self-hosted builds that hold an Apple Developer APNs key for their own bundle ID
can instead place `apns.json` beside the Host Helper to send directly to APNs,
or set `"relay_url": ""` in `notify.json` to disable the relay entirely.

### What a notification says

For an agent in cmux, a notification says what the agent is asking or said:
a question and its options, the command, file path or web address it wants
permission for, a plan's summary, the opening of its last answer, or an error's
text. The Host Helper takes this from cmux on your Mac, from the end of that
session's Claude Code or Codex transcript, or from cmux's own notification. It
reads nothing else of those files and logs none of it.

The notification's title is the name cmux gives that agent's terminal, the same
name the app's Agents list shows for it. cmux often writes that name from the
conversation, so it can say what you are working on. It is carried the same way:
only inside the encrypted envelope, never in the alert text Apple can read, and
never in a log. With `include_text` off the title is the agent's kind, such as
Claude.

This text is carried only inside the encrypted envelope described below, and the
alert text Apple can read stays generic. Your device decrypts it and shows it in
the notification, so it can appear on your lock screen. To control that, use
iOS Settings > Notifications > Kevin > Show Previews. To stop the Host from
including it, put `{"include_text": false}` in the file `cmux-notify.json` in
the Host Helper's folder on your Mac.

The same text appears as one line under each agent in the app's Agents list
while the app is connected. For that the Host Helper keeps a file, `cmux/summaries.json`,
in its folder on your Mac. It holds at most one line per pane (the question being
asked, the agent's latest words, or your prompt) and is readable only by you. The Helper
rewrites it as panes change and removes it when you turn `include_text` off, when
no device is registered for cmux, and when the Helper stops. The app shows the
line in its own row and does not put it in Spotlight, widgets, Live Activities or
logs. The app's "Show last message" setting hides it.

To know which conversation a pane holds without waiting for a hook, the Host
Helper also reads cmux's own session files on your Mac
(`~/.cmuxterm/claude-hook-sessions.json`, `codex-hook-sessions.json` and
`antigravity-hook-sessions.json`), and, for an agent that is finishing, the last
200 characters cmux kept of its final message. It reads Antigravity's step log for
its lines the way it reads Claude Code's and Codex's transcripts, and it steps back
through up to 4 MB of an idle agent's transcript to find its last message. It asks
the system when the agent's process began, to be sure the entry is still its own.
All of this stays on your Mac and is read only while `include_text` is on; it is
never logged or sent anywhere but, as the line above, to your device.

### Data sent to APNs

For every notification, the Host sends Apple:

- the Apple push token needed to address your device;
- the encrypted notification envelope (ciphertext); and
- the APNs environment and limited delivery-routing values.

For a Live Activity update, APNs must also receive the following values in
cleartext so iOS can update or end the activity without launching Kevin:

- aggregate counts of agents that are working, blocked, or done;
- the update or end event, delivery priority, and event timestamp; and
- when present, stale and dismissal timestamps.

These values describe the activity update but do not identify an individual
agent. Project names, task titles, agent types and names, Host names, pane IDs,
and per-agent details remain inside the encrypted envelope. APNs does not
receive the Notification Key used to decrypt that envelope.

If a notification cannot be decrypted, Kevin shows a generic fallback instead
of displaying unverified content.

### Who processes it

Your Host, Kevin's stateless Push Relay on Cloudflare Workers (when the default
relay is used; request logging is turned off and the relay sees only the device
token, APNs environment, ciphertext, optional collapse key, Live Activity
aggregate counts, and request IP/timing), and Apple. Apple processes network and
delivery metadata under its published privacy terms. Neither Cloudflare nor
Kevin's developer receives Notification Keys or decrypted notification content.

- [Apple Privacy Policy](https://www.apple.com/legal/privacy/)
- [Cloudflare Privacy Policy](https://www.cloudflare.com/privacypolicy/)

## Your choices and deletion

Agent Notifications and Live Activities are optional.

- You can decline or revoke notification and Live Activity permissions in iOS
  Settings.
- Removing a Host's Notification Registration deletes this device's token and
  Notification Key from that Host, then removes the local per-Host Notification
  Key record.
- Removing a Host from Kevin deletes its local Host record, any saved Host
  password, its cached Chat conversations, and the files cached from it.
- Uninstalling the Kevin Watch app deletes its cached snapshot from the Watch
  App Group container. Removing a Host on iPhone removes it from subsequent
  Watch snapshots.
- Settings shows the size of the Chat cache, and Clear Chat Cache deletes it
  along with the files cached from your Hosts. It shows the size of those
  files too, and Clear Downloaded Files deletes only them.
- Remove Key in Settings › Voice Input deletes that service's API key and
  your agreement to send it recordings. You can also turn Voice Input off, or
  revoke microphone access in iOS Settings.

Kevin has no developer-operated account or user-content database, so there is
normally no server-side profile or content for the developer to retrieve or
delete. For a privacy or deletion request, open a content-free issue in the
project issue tracker
and ask for a private follow-up channel. Do not put credentials, tokens, Host
details, or other sensitive information in a public issue.

## Herdr plugin hosts

Kevin sends notifications only from its own Host Helper. On a machine that runs the Herdr TUI plugin, Kevin offers no notifications and never writes the plugin's files, including its relay setting. An entry an earlier Kevin build left in the plugin's registration file is removed, and nothing else in that file changes.

## Contact

For questions about this policy, use the
project issue tracker and do
not include sensitive information.
