<div align="center">

<img src="docs/brand/kevin-mascot.png" width="148" alt="Kevin, a smug cartoon dog with an enormous dark-brown curly hair cloud and a red collar" />

# Kevin

**Your Mac's coding agents, run from an iPhone, iPhone Duo, or iPad over SSH - straight into `cmux`, zero relay servers, zero `herdr` required.**

[![License: Apache 2.0](https://img.shields.io/badge/License-Apache_2.0-6F42C1?style=flat-square)](LICENSE)
[![Swift](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white&style=flat-square)](https://www.swift.org)
[![iOS](https://img.shields.io/badge/iOS-18%2B-000000?logo=apple&logoColor=white&style=flat-square)](https://developer.apple.com/ios/)

</div>

---

If you run five or ten coding agents at once on a Mac, walking away from your desk usually means coming back to three blocked permission prompts and an hour of wasted time. **Kevin** is a native iOS control room that connects straight to your Mac over SSH into `cmux` (plus `tmux`, `rex`, `herdr-core`, and `herdr`) so you can approve prompts, review diffs, read 4,000-turn transcripts at 60 fps, and steer multi-agent swarms from your pocket.

No `herdr` daemon, no relay server, no account, no analytics. Just SSH to your Mac, `cmux`, and direct APNs pushes signed with your own key.

Heeler herds your agents. **Kevin** is a fork of [Heeler](https://github.com/ZingerLittleBee/Heeler) (Apache 2.0) named after the funniest possible name for a dog - and our friend [Kevin Ohashi](https://github.com/kevinohashi), who has never once been accused of herding anything in his life. (No affiliation with Heeler, [Herdr](https://herdr.dev), [cmux](https://cmux.com), or Kevin's hair care routine.)

## Screenshots

### Action Queue, Needs You, Chat, Terminal, and Swarms on iPhone Duo cover

| Agents + Needs You | Action Queue | Chat + `Next (N)` + Syntax Highlighting | Terminal + Tools Keyboard | Swarms |
| --- | --- | --- | --- | --- |
| <img src="docs/screenshots/duo-cover-agents.png" width="175" alt="Kevin Agents list with inline Needs You triage cards and Queue tab badge on iPhone Duo cover screen" /> | <img src="docs/screenshots/duo-cover-queue.png" width="175" alt="Kevin Action Queue tab with Waiting for Input inline approval, Bash command preview, and Ready to Review cards" /> | <img src="docs/screenshots/duo-cover-chat.png" width="175" alt="Kevin native Chat timeline with Next queue pill, syntax-highlighted Swift code block, and interactive question card" /> | <img src="docs/screenshots/duo-cover-terminal-keys.png" width="175" alt="Kevin live Ghostty terminal with Next queue pill, agent switcher, and Tools keyboard" /> | <img src="docs/screenshots/swarms-rooms.png" width="175" alt="Kevin Swarms room list showing online, working, blocked, and stalled multi-agent rooms" /> |

### Wide split view on iPad and unfolded iPhone Duo

| Split View: Needs You + Chat + Syntax Highlighting + Question Card | Split View: Subagents + Heads Up | Split View: Live Ghostty Terminal + Tools Keyboard |
| --- | --- | --- |
| <img src="docs/screenshots/wide-split-chat-question.png" width="320" alt="Kevin wide split view with Needs You triage sidebar, Next pill, syntax-highlighted code block, and question card" /> | <img src="docs/screenshots/wide-split-chat.png" width="320" alt="Kevin wide split view showing Agents sidebar, running subagents, and Heads up bar" /> | <img src="docs/screenshots/wide-split-terminal.png" width="320" alt="Kevin wide split view showing Agents sidebar, live Ghostty terminal, and Tools keyboard" /> |

## What makes Kevin different

- **Action Queue and inline triage (`Needs You` + `Queue` + `Next (N)`):** Every blocked permission prompt, question, error, and finished unread turn rolls into one priority queue (oldest blocked prompt first). Approve a Bash command or answer a multiple-choice prompt inline from the `Needs You` card, the dedicated **Queue** tab, or the **Triage** stepper. While viewing any agent, tap **`Next (N)`** in the header to jump straight to the next agent waiting on you without bouncing back to the list - preserving whichever surface (Chat or Terminal) you were already in.
- **Direct `cmux` + multi-harness Chat with zero `herdr`:** Connects over SSH straight to `cmux` (while keeping `tmux`, `rex`, `herdr-core`, and `herdr` support). Native structured Chat timelines work across Antigravity (`agy`), Claude Code, Codex, Oh My Pi (`omp`), Pi, OpenCode, Devin, and Droid, with verified prompt answers and direct APNs push notifications.
- **Native UIKit markdown + syntax-highlighted files and diffs:** Chat turns render in a single pooled UIKit view (`ChatMarkdownDocumentUIView`) instead of hundreds of SwiftUI nodes per message. Code blocks, opened Host files, inline Chat diffs, and unified/side-by-side git diffs all highlight off the main thread with zero scroll hitching.
- **Subscription usage right in the header:** Reads Claude (multi-account), Codex, and Antigravity 5h/7d rate-limit windows directly from your Host and shows them in the header dropdowns and opportunistically in wide header bars, so you know which subscription has headroom before starting the next task.
- **Swarms (native Hive + `swarm` CLI):** Watch Antigravity native swarms and multi-harness `swarm` CLI rooms as a live hexagon **Hive**, **Cards**, or a full **Board** terminal with its own bottom key strip and stall/bell indicators.
- **Built for iPhone Duo, iPhone, and iPad:** Tuned for the narrow `466 x 678` iPhone Duo cover screen, the unfolded inner display, standard iPhones, and iPads. Compact 3-line Agent rows (`workspace`, `repo/folder`, `host`, git diffstat, status, recency), live terminal PTY resize on rotate/fold/queue-jump, clickable terminal URLs and Host media paths, configurable quick-key strip, and 1:1 edge-composited smooth terminal scrolling.

## Performance

Rebuilt both ends of the hot path - a zero-dependency Node 24 SQLite WAL indexer + WebSocket sync (`kevind`) on your Mac and a direct-datasource `UICollectionView` + native UIKit markdown renderer on iOS:

| Benchmark | Before | Kevin (Build 68) | Speedup |
| --- | --- | --- | --- |
| 4,000-entry Chat worst scroll step | `41.79 ms` | **`14.44 ms`** (60 fps) | `2.9x` |
| 500-entry Chat first apply | `58.44 ms` | **`10.23 ms`** | `5.7x` |
| 4,000-entry Chat first edit apply | `19.78 ms` | **`4.39 ms`** | `4.5x` |
| 4,000-entry Chat append (layout + diff) | `2.73 ms` | **`0.16 ms`** | `17.1x` |
| 4,000-entry streamed edit apply | `5.48 ms` | **`0.67 ms`** | `8.2x` |
| 20 x 3 KB markdown cell reuse | `81.62 ms` | **`32.80 ms`** (`1.64 ms`/cell) | `2.5x` |
| 57.6 MB transcript sync wire size | Full JSON | **`178x`** less JSON (`2,339x` gzipped), `0.48 ms` p50 page | `178x` |
| 52 MB Claude session resident RAM | `71.3 MB` | **`27.2 MB`** (`0/96` lost scroll anchors) | `2.6x` leaner |
| Terminal smooth-scroll tick | Legacy | **`0.51 ms`** mean / **`4.0 ms`** p95 | 120 Hz ready |

## Quick start

Requires Xcode 27 + [XcodeGen](https://github.com/yonaskolb/XcodeGen) to build the iOS app, and Node 24 on your Mac for the Host Helper. Kevin uses its own bundle ID and installs side by side with upstream Heeler.

```sh
make generate   # generate Heeler.xcodeproj
make install    # build and install onto a connected iPhone
```

## Docs

- [Architecture, Benchmarks & Repo Map](docs/architecture.md) - Host Helper, `kevind` WebSocket protocol, full benchmark table, fork isolation, and build/test targets
- [Changelog](CHANGELOG.md) - Kevin release notes
- [TestFlight Release Guide](docs/guides/kevin-release.md) - signing and uploading with `asc`
- [Screenshot Runbook](docs/kevin-screenshots.md) - regenerating dark-mode and iPhone Duo screenshots
- [Privacy](PRIVACY.md) and [Notice](NOTICE)
