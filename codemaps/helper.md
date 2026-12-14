> Generated: 2026-12-14 | Base commit: b14b5497c | Token-lean codemap

# Host Helper (`plugin/`) & Scripts

The Node.js Host Helper (`plugin/helper/`) is bundled inside the iOS app as a folder reference and deployed onto remote hosts. It runs `kevind`, indexes agent transcripts into SQLite WAL for fast projected reads, watches `cmux`/`tmux`/`rex`/`herdr-core` panes, collects provider usage limits, and delivers encrypted APNs pushes.

## Layout

| Path | Key Files | Role |
|------|-----------|------|
| `plugin/helper/` | `main.js`, `usage-worker.js`, `usage-query.js`, `usage-agy-reader.js` | Host Helper entry point and usage worker process |
| `plugin/helper/kevind/` | `index.js`, `router.js`, `ws.js`, `watchers.js`, `unread.js`, `noise-ik.js`, `noise-edge.js` | Local WebSocket (`permessage-deflate`) + HTTP router and macOS 2-RTT Noise `IK` TCP fast-edge listener (`48219`, 1-slot warm standby `python3` worker, stateful `Z_SYNC_FLUSH` S→C deflate) |
| `plugin/helper/transcript-index/` | `index.js`, `store.js`, `server.js`, `blob.js`, `compact.js`, `paths.js`, `swarm.js` | SQLite WAL index over Claude/Codex/Agy/Pi transcripts + swarm summaries (`gzip` level 1 >= 512 B), feeding `ProjectedTranscriptClient` |
| `plugin/helper/cmux/` | `host.js`, `follower.js`, `detail.js`, `agy-prompt.js`, `hook-sessions.js`, `notifier.js`, `turn-state.js` | Follows cmux sockets, extracts Antigravity prompt/turn state, publishes attention notifications with Mac-active (`!CGSSessionScreenIsLocked && HIDIdleTime < 120s`) permanent suppression in `notifier.js` |
| `plugin/helper/tmux/` | `client.js`, `follower.js`, `foreground.js`, `osc7501.js`, `pipe-pane-worker.js`, `pipe-reader.js` | Tracks tmux foreground processes, OSC 7501 markers, and pane output streams |
| `plugin/helper/core/` & `rex/` | `core/client.js`, `core/follower.js`, `core/inventory.js`, `rex/client.js`, `rex/follower.js`, `rex/turn-state.js` | Followers for `herdr-core` and `rex` host daemons |
| `plugin/helper/notifications/` & `shared/delivery/` | `notifications/notifier.js`, `notifications/activity.js`, `notifications/seen-marks.js`, `shared/delivery/apns.js`, `shared/delivery/apns-connections.js` | Encrypted APNs push + Live Activity delivery, seen-mark suppression |
| `plugin/helper/shared/usage/` & `usage/` | `agy-limits.js`, `agy-scanner.js`, `accounts.js`, `buckets.js`, `recorder.js` | Reads Claude/Codex/Agy/provider quota windows and records usage buckets |
| `plugin/helper/extensions/` | `kevin-session.js`, `extension-folders.js`, `opencode/index.js` | Agent extension hooks (OpenCode, session markers) |
| `plugin/claude-code/` | Claude Code hook scripts | Bundled hook installed on tmux hosts for turn/attention signaling |
| `plugin/src/` | Mirrors shared delivery/usage/activity modules | Source library + CLI pairing tools (`plugin/test/` runs 87 Node tests) |

## Build, Test & Release Scripts (`scripts/`)

| Script | Role |
|--------|------|
| `scripts/kevin-studio/studio-test.sh`, `studio-archive.sh` | Remote build-host test runner and unsigned Release archive builder (`nice -n 20`) |
| `scripts/kevin-studio/mac-sign-archive.sh` | Re-signs app, frameworks, and extensions from `Sources/<target>/<target>.entitlements` before `xcodebuild -exportArchive` |
| `scripts/kevin-studio/studio-shots.py` | Headless 4-device x 2-orientation layout/hit-test screenshot verifier |
| `scripts/run-app-simulator-tests.py` | Simulator test runner wrapper with crash/hang diagnostics |
| `scripts/check-public-hygiene.py` | Pre-push diff/untracked scanner for em-dashes, local paths, tailnet hostnames |
| `scripts/generate-host-helper-manifest.mjs` | Regenerates `plugin/helper` file manifest after helper edits |
| `scripts/generate-wire-types.py` | Regenerates `Sources/Heeler/Transport/Generated/HerdrAPITypes.swift` from `scripts/herdr-schema.json` |
| `scripts/cmux-host-loop-test.py` | Unit/integration test suite for `CmuxHostLoop+Script.swift` |
| `scripts/bench/bench_fast_edge.mjs`, `scripts/bench/measure_compression.mjs` | Live `cmux.sock` 0/25/60 ms RTT reconnect latency benchmark and raw vs per-frame vs streaming `Z_SYNC_FLUSH` compression probe |

## Key Invariants

- **Dual tree parity:** `plugin/src/usage/` and `plugin/helper/shared/usage/` share modules (e.g., `agy-limits.js`); sync both and regenerate the helper manifest when editing shared helper code.
- **Signing entitlements:** Never export an unsigned archive directly; run `scripts/kevin-studio/mac-sign-archive.sh` first so `aps-environment` and the shared app group survive into the `.ipa`.
- **No PII in public tree:** Run `python3 scripts/check-public-hygiene.py` before pushing to the public repo.
