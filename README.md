<div align="center">

<img src="docs/brand/kevin-mascot.png" width="148" alt="Kevin, a smug cartoon dog with an enormous dark-brown curly hair cloud and a red collar" />

# Kevin

**Run your Mac's coding agents from your iPhone, iPhone Duo, or iPad over SSH - straight into `cmux`, zero `herdr` required.**

[![License: Apache 2.0](https://img.shields.io/badge/License-Apache_2.0-6F42C1?style=flat-square)](LICENSE)
[![Swift](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white&style=flat-square)](https://www.swift.org)
[![iOS](https://img.shields.io/badge/iOS-18%2B-000000?logo=apple&logoColor=white&style=flat-square)](https://developer.apple.com/ios/)

</div>

---

Heeler herds your agents. **Kevin** is a fork of [Heeler](https://github.com/ZingerLittleBee/Heeler) (Apache 2.0) named after the funniest possible name for a dog - and our friend [Kevin Ohashi](https://github.com/kevinohashi), who has never once been accused of herding anything in his life. (No affiliation with Heeler, [Herdr](https://herdr.dev), [cmux](https://cmux.com), or Kevin's hair care routine.)

No `herdr` daemon, no relay server, no account, no analytics. Just SSH to your Mac, `cmux`, and direct APNs pushes from your own key.

## Screenshots

| Duo Cover: Agents | Duo Cover: Chat | Duo Cover: Terminal + Keys | Swarms |
| --- | --- | --- | --- |
| <img src="docs/screenshots/duo-cover-agents.png" width="190" alt="Kevin Agents list on iPhone Duo cover screen" /> | <img src="docs/screenshots/duo-cover-chat.png" width="190" alt="Kevin Chat timeline and question card on iPhone Duo cover screen" /> | <img src="docs/screenshots/duo-cover-terminal-keys.png" width="190" alt="Kevin Agent terminal with quick-key toggle and tools keyboard" /> | <img src="docs/screenshots/swarms-rooms.png" width="190" alt="Kevin Swarms room list showing online, working, blocked, and stalled rooms" /> |

| Wide Split View: Chat + Subagents | Wide Split View: Terminal + Tools Keyboard |
| --- | --- |
| <img src="docs/screenshots/wide-split-chat.png" width="400" alt="Kevin wide split view showing Agents sidebar, Chat timeline, and Heads up bar" /> | <img src="docs/screenshots/wide-split-terminal.png" width="400" alt="Kevin wide split view showing Agents sidebar, live Ghostty terminal, and tools keyboard" /> |

## Why Kevin

- **`cmux` + Antigravity (`agy`) with zero `herdr`:** Connects straight to `cmux` over SSH (`tmux`, `rex`, `herdr-core`, and `herdr` still work too). Native structured Chat timelines for Antigravity (`agy`), Claude Code, Codex, Oh My Pi (`omp`), Pi, OpenCode, Devin, and Droid.
- **Real attention, recency, and unread triage:** `agy` questions fire direct APNs pushes and mark agents **Needs attention**. Idle panes clear stale **Working** badges. Sort across workspaces by **Recent Activity**, swipe to mark Read/Unread, or hit **Mark All Read**.
- **Swarms (native hive + `swarm` CLI):** Watch Antigravity native swarms and multi-harness `swarm` CLI rooms as a live hexagon hive, **Cards**, or a full **Board** terminal with its own bottom key strip.
- **Actually built for iPhone Duo:** Tuned for both the narrow `466 x 678` cover screen and the unfolded inner display, plus standard iPhones and iPads. Compact 3-line Agent rows (`workspace`, `repo/folder`, `host`, diff counts, status), live terminal resize on rotate/fold, clickable terminal URLs, configurable quick-key strip, and 1:1 edge-composited smooth terminal scrolling.
- **10x faster and leaner:** Rebuilt the hot paths with a zero-dependency Node 24 SQLite WAL indexer + WebSocket sync on your Mac and bounded caches on iOS:
  - `178x` less wire JSON (`2,339x` gzipped) on a 57.6 MB transcript, `0.48 ms` p50 tail/page
  - `71.3 MB -> 27.2 MB` resident RAM on a 52 MB Claude session, `0/96` lost scroll anchors
  - `53.9 ms -> 16.7 ms` (60 fps) chat scroll, `0.51 ms` mean / `4.0 ms` p95 terminal smooth-scroll ticks

## Quick Start

Requires Xcode 27 + [XcodeGen](https://github.com/yonaskolb/XcodeGen) to build, and Node 24 on the Mac for the Host Helper. Installs side by side with upstream Heeler.

```sh
make generate   # generate Heeler.xcodeproj
make install    # build and install onto a connected iPhone
```

## Docs

- [Architecture, Benchmarks & Repo Map](docs/architecture.md) - Host Helper, `kevind` WebSocket protocol, full benchmark table, fork isolation, and build/test targets
- [Changelog](CHANGELOG.md) - Kevin Build 46 through 56 release notes
- [TestFlight Release Guide](docs/guides/kevin-release.md) - signing and uploading with `asc`
- [Screenshot Runbook](docs/kevin-screenshots.md) - regenerating dark-mode and iPhone Duo screenshots
- [Privacy](PRIVACY.md) and [Notice](NOTICE)
