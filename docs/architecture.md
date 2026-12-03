# Kevin Architecture and Technical Reference

Technical details for Kevin, kept out of the top-level [README](../README.md).

## Architecture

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

- **Direct `cmux` backend:** Polls `cmux`'s local socket over SSH and mirrors panes through `GhosttyTerminal` (`CmuxTransport`, `CmuxGridEncoder`). `tmux`, `rex`, `herdr-core`, and `herdr` TUI remain supported alongside `cmux`.
- **Zero-dependency Node 24 Host Helper (`0.5.25`):** Uses built-in `node:sqlite`, `node:http`, and `node:zlib` over a `0600` Unix socket. Serves `/v1/tail`, `/v1/page`, `/v1/since`, `/v1/blob`, and `/v1/swarm`.
- **`kevind` WebSocket control plane (`0.5.25`):** Multiplexes `/v1/ws` channels (`chat.tail`, `chat.page`, `chat.since`, `chat.subscribe`, `swarm.subscribe`, `inventory.subscribe`, `unread.get`/`set`/`markAll`) on one persistent WebSocket so iPhone, iPhone Duo, and iPad share host-authoritative unread watermarks.
- **Direct APNs:** Pushes straight from your Mac with your own `.p8` key (`0600`). No relay, no accounts, no analytics.
- **Bounded iOS caches:** Proactive LRU pruning of hidden chat stores, browse-window eviction, bounded `ChatImageThumbnailCache`, `HistoryRowStore`, and offscreen Ghostty terminal surface pools.
- **Built-in diagnostics:** **Settings > Diagnostics** records MetricKit crashes, 500 ms+ main-thread stall call stacks (sampled every 100 ms), and memory-limit reports, copied once to `~/Library/Logs/Kevin/diagnostics` on a connected Mac.

## Performance Benchmarks

Measured on a 57.6 MB transcript benchmark (`plugin/test/transcript-index.test.mjs`) and `ClaudeSessionFrameTests` on a 52 MB Claude session:

| Path | Before | After | Source |
| --- | --- | --- | --- |
| Wire traffic (57.6 MB transcript) | Full JSONL / tail over SFTP | `178x` smaller JSON, `2,339x` smaller gzip | `plugin/helper/transcript-index/` |
| Transcript tail / page / append p50 | Multi-second SFTP scans | `0.48 ms` tail, `0.48 ms` page, `0.51 ms` append | `plugin/test/transcript-index.test.mjs` |
| Cold SQLite WAL index build (57.6 MB) | N/A | `137.3 ms` | `plugin/test/transcript-index.test.mjs` |
| `kevind` WS ping / 50-row tail p50 | ~140 ms SSH poll | `0.036 ms` ping, `0.302 ms` tail (`4,367 req/s`) | `plugin/test/kevind-ws.test.mjs` |
| 52 MB Claude chat peak RAM | `71.3 MB` | `30.0 MB` (`25.3 MB` end relieved) | `ClaudeSessionFrameTests` |
| Older-history scroll frame gap | `53.9 ms` | `16.7 ms` (60 fps) | `ClaudeSessionFrameTests` |
| Terminal smooth-scroll display tick | `24.1 ms` p95 | `0.51 ms` mean, `4.0 ms` p95, `7.7 ms` max | `ScrollSlideViewTests` |

## Fork Isolation

Kevin installs side by side with upstream Heeler without collisions:

- **App identity:** Own name, icon, bundle IDs (`com.samuelreed.kevin*`), app group (`group.com.samuelreed.kevin.shared`), and `kevin://` URL scheme in `Sources/HeelerNotificationCore/AppIdentity.swift`.
- **Host Helper:** Installs under `kevin/host-helper` with LaunchAgent `com.samuelreed.kevin.host-helper`.

## Repository Map

| Where | What |
| --- | --- |
| `Sources/Heeler` | iOS app. Source map: [docs/agents/navigation.md](agents/navigation.md) |
| `Sources/Heeler/Transport/Cmux` | Direct `cmux` socket loop, grid encoder, prediction, and attach |
| `Sources/Heeler/SwarmHive`, `SwarmRooms` | Native hexagon hive, Cards, Board, and `swarm` CLI rooms |
| `Sources/HeelerNotificationCore` | Shared extension code and `AppIdentity` |
| `plugin/helper` | Zero-dep Node 24 Host Helper (`cmux`, `transcript-index`, `kevind`, APNs) |
| `scripts/kevin-studio` | Build, test, and screenshot scripts (`capture-readme-screenshots.sh`, `studio-shots.py`) |
| `docs/guides/kevin-release.md` | Internal TestFlight release flow with `asc` and `xcodebuild` |
| `docs/kevin-screenshots.md` | Dark-mode and iPhone Duo screenshot capture runbook |
| `docs/brand` | Mascot and icon source assets |

## Building and Testing

Building locally requires Xcode 27 and [XcodeGen](https://github.com/yonaskolb/XcodeGen); running the Host Helper requires Node 24 on the Mac.

```sh
make help               # list targets
make generate           # regenerate Heeler.xcodeproj from project.yml
make build-ci-app-only  # compile the app and extensions
make install            # Debug build onto a connected iPhone
node --test plugin/test/transcript-index.test.mjs  # Host Helper SQLite index tests
node --test plugin/test/kevind-ws.test.mjs         # kevind WebSocket control-plane tests
```

See [docs/guides/kevin-release.md](guides/kevin-release.md) for the internal TestFlight release flow (`make kevin-testflight`).
