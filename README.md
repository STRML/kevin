<div align="center">

<img src="docs/brand/kevin-dog.svg" width="120" alt="Kevin, a cartoon dog in a red collar" />

# Kevin

**An iPhone, iPhone Duo, and iPad console for coding agents on your Mac, straight over SSH with zero `herdr` dependency.**

[![License: Apache 2.0](https://img.shields.io/badge/License-Apache_2.0-6F42C1?style=flat-square)](LICENSE)
[![Swift](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white&style=flat-square)](https://www.swift.org)
[![iOS](https://img.shields.io/badge/iOS-18%2B-000000?logo=apple&logoColor=white&style=flat-square)](https://developer.apple.com/ios/)

</div>

---

Kevin is a fork of [Heeler](https://github.com/ZingerLittleBee/Heeler) (Apache License 2.0), independent from Heeler, [Herdr](https://herdr.dev), and [cmux](https://cmux.com). See [NOTICE](NOTICE) and [PRIVACY.md](PRIVACY.md).

You do not need `herdr` or `herdr-core` installed on your Mac. Connect straight to `cmux` over SSH with Kevin's zero-dependency Node 24 Host Helper (`0.5.24`, with `kevind` WebSocket sync in `0.5.25`), read structured chat timelines for Antigravity (`agy`), Claude Code, Codex, and Oh My Pi (`omp`), work live `swarm` rooms, and send APNs pushes directly from your Mac with your own `.p8` key.

```
Mac                                              iPhone / iPhone Duo / iPad
┌──────────────────────────────────────┐         ┌────────────────────────┐
│ cmux.sock                            │ ◀─SSH─▶ │ Ghostty terminal       │
│ ~/.claude ~/.codex ~/.gemini ~/.agy  │         │ Native Chat timelines  │
│ Host Helper (Node 24, SQLite WAL)    │ ◀─SSH─▶ │ Swarms Hive & Board    │
│   └─ transcript-index / kevind WS    │         │ Unread sync & Search   │
│   └─ direct APNs (.p8, 0600)         │ ──APNs▶ │ Push & Needs attention │
└──────────────────────────────────────┘         └────────────────────────┘
```

No Kevin server sits in the path. There are no accounts, no analytics, and no push relay.

## What Kevin ships over upstream Heeler

### `cmux` and Antigravity (`agy`) without `herdr`

- **Direct `cmux` backend:** Polls `cmux`'s local socket over SSH and mirrors panes through `GhosttyTerminal` (`CmuxTransport`, `CmuxGridEncoder`). `tmux`, `rex`, `herdr-core`, and `herdr` TUI remain supported alongside `cmux`.
- **Full `agy` + multi-harness Chat:** Structured native Chat timelines for Antigravity CLI (`agy`), Claude Code, Codex, and Oh My Pi (`omp`), plus Pi, Grok Build, Amp, OpenCode, Devin, and Droid.
- **Accurate attention and idle state:** Antigravity prompts trigger APNs pushes and mark agents as **Needs attention**. Idle `agy` panes clear stale **Working** badges when hook sessions are no longer running, and `agy` previews show the prompt you typed.
- **True recency sorting:** `agy` and `cmux` panes carry real activity timestamps (including last pane output for `omp` and Pi) and sort by **Recent Activity**, **Workspace**, **Host**, or **Name** across workspaces.
- **Unread triage:** Swipe or long-press any agent to mark read or unread, use **Mark All Read**, and filter the Agents list by **Unread**.

### Swarms (native hive + `swarm` CLI)

- **Native and CLI rooms:** First-class support for both Antigravity native swarms and multi-harness `swarm` CLI (Redis Streams) rooms.
- **Three room views:** Switch between a native hexagon hive (44 pt+ tap targets showing live worker status and recent posts), **Cards**, and a live **Board** terminal. Archived rooms open read-only.
- **Board quick-key bar:** Dedicated bottom key strip under **Swarms** for arrows, Enter, Esc, Tab, Shift-Tab, Space, `m`, `b`, `/`, and `?`, plus full keyboard toggle.

### Tuned for iPhone Duo (cover + inner display)

- **Cover (`466 x 678` pt) and unfolded (`2853 x 2007` px) layouts:** Viewport grid sizing, split-view thresholds, and headers adapt cleanly across Duo cover portrait/landscape and the unfolded inner screen, alongside standard iPhones and iPads.
- **Compact 3-line Agents rows:** Title and age on line 1, workspace, repository/subfolder, host, git diff totals, and status on line 2, and last message preview on line 3.
- **Balanced header and bottom-anchored switcher:** `44 pt` Agent detail title pill with breathing room on narrow Duo cover screens, attention count on Back, and an agent switcher row that stays anchored above the keyboard while typing.
- **Configurable quick-key strip:** 1:1 draggable quick-key bar configurable to **Bottom** or **Right edge** under **Settings > Terminal > Keys**, with a dimmed Paste key kept visible when the clipboard is empty.
- **Clickable terminal URLs:** Tap any `http://` or `https://` URL in a terminal viewport (including soft-wrapped URLs) to confirm opening it in your default browser, alongside in-app `localhost` Port Preview.

### Speed and memory engineering (10x initiative)

Measured on a 57.6 MB transcript benchmark (`plugin/test/transcript-index.test.mjs`) and `ClaudeSessionFrameTests` on Build Host 3 with a 52 MB Claude session:

| Path | Before | After | Source |
| --- | --- | --- | --- |
| Wire traffic (57.6 MB transcript) | Full JSONL / tail over SFTP | `178x` smaller JSON, `2,339x` smaller gzip | `plugin/helper/transcript-index/` |
| Transcript tail / page / append p50 | Multi-second SFTP scans | `0.48 ms` tail, `0.48 ms` page, `0.51 ms` append | `plugin/test/transcript-index.test.mjs` |
| Cold SQLite WAL index build (57.6 MB) | N/A | `137.3 ms` | `plugin/test/transcript-index.test.mjs` |
| 52 MB Claude chat peak RAM | `71.3 MB` | `30.0 MB` (`25.3 MB` end relieved) | `ClaudeSessionFrameTests` |
| Older-history scroll frame gap | `53.9 ms` | `16.7 ms` (60 fps) | `ClaudeSessionFrameTests` |

- **Mac-side SQLite WAL indexer (`0.5.24`):** Zero-dependency Node 24 (`node:sqlite`, `node:http`, `node:zlib`) daemon serving `/v1/tail`, `/v1/page`, `/v1/since`, `/v1/blob`, and `/v1/swarm` over a `0600` Unix socket.
- **`kevind` WebSocket control plane (`0.5.25` / Build 55):** Multiplexes `/v1/ws` channels (`chat.tail`, `chat.page`, `chat.since`, `chat.subscribe`, `swarm.subscribe`, `inventory.subscribe`, `unread.get`/`set`/`markAll`) on one persistent WebSocket so iPhone, Duo, and iPad share host-authoritative unread watermarks.
- **Bounded iOS caches:** Proactive LRU pruning of hidden chat stores, browse-window eviction, bounded `ChatImageThumbnailCache`, `HistoryRowStore`, and offscreen Ghostty terminal surface pools.
- **Built-in diagnostics:** **Settings > Diagnostics** records MetricKit crashes, 500 ms+ main-thread stall call stacks (sampled every 100 ms), and memory-limit reports, copied once to `~/Library/Logs/Kevin/diagnostics` on a connected Mac.

## Fork isolation

Kevin installs side by side with upstream Heeler without collisions:

- **App identity:** Own name, dog icon, bundle IDs (`com.samuelreed.kevin*`), app group (`group.com.samuelreed.kevin.shared`), and `kevin://` URL scheme in `Sources/HeelerNotificationCore/AppIdentity.swift`.
- **Host Helper:** Installs under `kevin/host-helper` with LaunchAgent `com.samuelreed.kevin.host-helper`.
- **Release notes:** See [CHANGELOG.md](CHANGELOG.md) for Kevin build 46 through 55 notes above upstream Heeler's history.

## Screenshots

Dark-mode screenshots are captured on Build Host 3 from `HeelerLayoutUITests` (`DemoScreenshotMode`) via [`scripts/kevin-studio/capture-readme-screenshots.sh`](scripts/kevin-studio/capture-readme-screenshots.sh). See [docs/kevin-screenshots.md](docs/kevin-screenshots.md) for the scene mapping and unfolded Duo inner-panel capture steps.

<!-- Uncomment once scripts/kevin-studio/capture-readme-screenshots.sh populates docs/screenshots/ on Build Host 3:
| Duo Cover: Agents | Duo Cover: Chat | Duo Cover: Swarms Hive |
| --- | --- | --- |
| <img src="docs/screenshots/duo-cover-agents.png" width="240" alt="Kevin Agents list on iPhone Duo cover screen showing compact 3-line rows" /> | <img src="docs/screenshots/duo-cover-chat.png" width="240" alt="Kevin native Chat timeline and question card on iPhone Duo cover screen" /> | <img src="docs/screenshots/duo-cover-swarms-hive.png" width="240" alt="Kevin Swarms native hexagon hive view on iPhone Duo cover screen" /> |

| Duo Cover: Swarms Board | Duo Cover: Terminal + Quick Keys | Wide Split View |
| --- | --- | --- |
| <img src="docs/screenshots/duo-cover-swarms-board.png" width="240" alt="Kevin Swarms Board terminal and quick-key bar on iPhone Duo cover screen" /> | <img src="docs/screenshots/duo-cover-terminal-keys.png" width="240" alt="Kevin Agent terminal with quick-key bar and switcher on iPhone Duo cover screen" /> | <img src="docs/screenshots/wide-split-agents.png" width="360" alt="Kevin split-view Agent Console and detail pane" /> |
-->

## Map

| Where | What |
| --- | --- |
| `Sources/Heeler` | iOS app. Source map: [docs/agents/navigation.md](docs/agents/navigation.md) |
| `Sources/Heeler/Transport/Cmux` | Direct `cmux` socket loop, grid encoder, prediction, and attach |
| `Sources/Heeler/SwarmHive`, `SwarmRooms` | Native hexagon hive, Cards, Board, and `swarm` CLI rooms |
| `Sources/HeelerNotificationCore` | Shared extension code and `AppIdentity` |
| `plugin/helper` | Zero-dep Node 24 Host Helper (`cmux`, `transcript-index`, `kevind`, APNs) |
| `scripts/kevin-studio` | Studio build, test, and screenshot scripts (`capture-readme-screenshots.sh`, `studio-shots.py`) |
| `docs/guides/kevin-release.md` | Internal TestFlight release flow with `asc` and `xcodebuild` |
| `docs/kevin-screenshots.md` | Build Host 3 dark-mode and Duo screenshot runbook |
| `docs/brand` | Source icon assets |

## Building and testing

Kevin ships through internal TestFlight (`make kevin-testflight`, documented in [docs/guides/kevin-release.md](docs/guides/kevin-release.md)). Building locally requires Xcode 27 and [XcodeGen](https://github.com/yonaskolb/XcodeGen); running the Host Helper requires Node 24 on the Mac.

```sh
make help               # list targets
make generate           # regenerate Heeler.xcodeproj from project.yml
make build-ci-app-only  # compile the app and extensions
make install            # Debug build onto a connected iPhone
node --test plugin/test/transcript-index.test.mjs  # Host Helper SQLite index tests
```

For full simulator suites and layout checks, queue runs on Studio (`scripts/kevin-studio/README.md`) rather than running `xcodebuild` test suites on a laptop. To build with your own Apple Developer account, update the team and bundle IDs in `project.yml` and `AppIdentity.swift`.

## License

Apache License 2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE). Third-party acknowledgements are listed in **Settings > About > Acknowledgements**.
