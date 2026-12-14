> Generated: 2026-12-14 | Base commit: b14b5497c | Token-lean codemap

# Kevin (`Heeler`) Architecture

iOS 18+ remote console and chat client for coding agents (Claude Code, Codex, Antigravity, Pi, OpenCode, Devin, Droid, Amp, Grok) over SSH + optional in-process overlay networks (Tailscale, ZeroTier, EasyTier), paired with a Node.js host helper (`plugin/helper/`). Swift 6 (`SWIFT_STRICT_CONCURRENCY: complete`), XcodeGen (`project.yml`), libghostty terminal (`GhosttyTerminal`), libssh2 (`Packages/HeelerSSH`).

## Commands

| Task | Command |
|------|---------|
| Regenerate `.xcodeproj` | `xcodegen generate` (from `project.yml`) |
| Run iOS simulator tests (on build host) | `python3 scripts/run-app-simulator-tests.py -project Heeler.xcodeproj -scheme Heeler -destination "platform=iOS Simulator,id=$SIM" -derivedDataPath "$DD" test-without-building -only-testing:HeelerTests/<Suite>` |
| Run SSH package tests | `scripts/run-heelerssh-package-tests.sh` |
| Run host helper Node tests | `node --test plugin/test/*.test.js` |
| Run cmux host loop Python tests | `python3 scripts/cmux-host-loop-test.py` |
| Public repo hygiene check | `python3 scripts/check-public-hygiene.py` |

## Where to Edit

| Task / Symptom | Start Here (`file::Symbol`) | Subsystem Map |
|----------------|-----------------------------|---------------|
| Terminal rendering, rotation resize, keyboard insets | `Sources/Heeler/Terminal/TerminalScreenView.swift::TerminalScreenView`, `Sources/Heeler/Console/AttachTerminalStore.swift::AttachTerminalStore` | `codemaps/ui.md` |
| `cmux` attach, screen grid encoding, mobile size policy | `Sources/Heeler/Transport/Cmux/CmuxPaneAttach.swift::CmuxPaneAttach`, `Sources/Heeler/Transport/Cmux/CmuxHostLoop+Script.swift`, `Sources/Heeler/Transport/Cmux/CmuxGridEncoder.swift::CmuxGridEncoder` | `codemaps/transport.md` |
| Fast-Edge 2-RTT Noise IK transport & auto-pairing | `Sources/Heeler/Transport/FastEdge/CmuxFastTransport.swift`, `Sources/Heeler/Transport/FastEdge/CmuxFastEdgeChannel.swift`, `Sources/Heeler/Transport/FastEdge/NoiseIK.swift`, `Sources/Heeler/Transport/FastEdge/FastEdgeStore.swift` | `codemaps/transport.md` |
| SSH channels, libssh2, overlay dialers | `Packages/HeelerSSH/Sources/HeelerSSH/SSHByteTransport.swift`, `Sources/Heeler/Transport/HeelerSSHTransport.swift::HeelerSSHAttachChannel`, `Packages/HeelerOverlay/Sources/HeelerOverlay/OverlayNode.swift` | `codemaps/transport.md` |
| Chat disconnect recovery, transcript loading, pagination | `Sources/Heeler/Chat/Conversation/AgentChatStore.swift`, `Sources/Heeler/Chat/Conversation/ChatConversationEngine.swift`, `Sources/Heeler/Chat/Source/ProjectedTranscriptSource.swift` | `codemaps/chat.md` |
| Chat timeline layout, scrolling, markdown/diff rows | `Sources/Heeler/Chat/Timeline/ChatTimelineController.swift`, `Sources/Heeler/Chat/Timeline/ChatRowBuilder.swift`, `Sources/Heeler/Chat/Timeline/ChatTimelineView.swift` | `codemaps/chat.md` |
| Composer, `/` slash skills, image attachments | `Sources/Heeler/Console/AgentComposerView.swift`, `Sources/Heeler/Skills/AgentSkill.swift::SkillSourceCatalog`, `Sources/Heeler/Skills/SkillsPaneStore.swift::SkillsPaneStore` | `codemaps/chat.md` |
| Blocked prompts / approval cards (Agy, Claude, Codex) | `Sources/Heeler/Chat/Blocked/BlockedCardStore.swift`, `Sources/Heeler/Chat/Blocked/AgyDialogParser.swift`, `Sources/Heeler/Chat/Blocked/AnswerDelivery.swift` | `codemaps/chat.md` |
| Agent list, detail split view, header chrome, action queue | `Sources/Heeler/Console/ConsoleStore.swift::ConsoleStore`, `Sources/Heeler/Console/AgentChatSurfaceView.swift::AgentChatSurfaceView`, `Sources/Heeler/ActionQueue/ActionQueueStore.swift::ActionQueueStore` | `codemaps/ui.md` |
| Host Helper daemon (`kevind`), Noise IK fast-edge, transcript index, APNs | `plugin/helper/main.js`, `plugin/helper/kevind/noise-edge.js`, `plugin/helper/kevind/ws.js`, `plugin/helper/transcript-index/store.js`, `plugin/helper/cmux/host.js` | `codemaps/helper.md` |
| Usage limits & widgets | `Sources/Heeler/Usage/AgentUsageHost.swift::AgentUsageHost`, `plugin/helper/shared/usage/agy-limits.js`, `Sources/HeelerWidgets/Usage/UsageWidgets.swift` | `codemaps/helper.md` |
| Swarms tab & hive view | `Sources/Heeler/Swarm/SwarmTabStore.swift::SwarmTabStore`, `Sources/Heeler/SwarmHive/SwarmHiveStore.swift::SwarmHiveStore` | `codemaps/ui.md` |

## Codemaps Index

| File | Lines / KB | Read when... |
|------|------------|--------------|
| `codemaps/transport.md` | 54 / 4.5 KB | Touching SSH, overlays, `cmux`/`tmux`/`herdr-core`/`rex`/`kevind` wire protocols or terminal byte feeds |
| `codemaps/chat.md` | 53 / 4.9 KB | Touching chat transcripts, reducers, projected SQLite index, timeline rendering, composer, skills, or blocked cards |
| `codemaps/ui.md` | 50 / 5.0 KB | Touching SwiftUI/UIKit views, `ConsoleStore`, `TerminalScreenView`, rotation/retention, ActionQueue, Swarms, Changes, or Widgets |
| `codemaps/helper.md` | 40 / 4.1 KB | Touching Node.js Host Helper (`plugin/helper/`), `kevind` WS/router, transcript index, APNs push, or usage collectors |

## System Flow

```
iOS App (HeelerApp -> ContentView -> ConsoleStore @MainActor)
  ├─ Terminal mode: TerminalScreenView (Ghostty) <-> TerminalByteFeed
  │     <-> AttachTerminalStore <-> CmuxPaneAttach / TmuxAttach / HerdrCoreAttach
  ├─ Chat mode: AgentChatSurfaceView <-> ChatTimelineController (UIKit)
  │     <-> AgentChatStore <-> ChatConversationEngine
  │     <-> ProjectedTranscriptSource (kevind SQLite) OR ChatTranscriptSource (SSH JSONL)
  ├─ Actions / Skills / Usage / Changes / GitHub / Swarms
  └─ Transport: HeelerSSHTransport (libssh2) [optionally over HeelerOverlay]
        │  SSH exec / direct-tcpip / long-lived host-loop stdin+stdout
        ▼
Remote Mac / Linux Host
  ├─ Embedded Python host loop (CmuxHostLoop+Script.swift) <-> cmux local socket
  ├─ tmux control mode / herdr-core / rex sockets
  └─ Host Helper (plugin/helper/main.js): kevind WS, transcript-index SQLite,
       cmux/tmux/rex followers, usage-worker, APNs notification delivery
```

## Invariants & Seams

- **Single SSH backend:** All remote I/O goes through `Packages/HeelerSSH` (libssh2/OpenSSL); `Packages/HeelerOverlay` only dials raw byte streams for `HeelerSSH`.
- **Swift 6 strict concurrency:** UI stores (`ConsoleStore`, `AgentChatStore`, `AttachTerminalStore`, `SkillsPaneStore`) are `@MainActor`; wire engines and SSH pumps run off-main.
- **Host Helper manifest sync:** `plugin/helper/` is bundled as a folder reference; edits there require regenerating its manifest (`scripts/generate-host-helper-manifest.mjs`).
- **`cmux` mobile sizing:** Switching a pane to `priority` mode requires `terminal.size_counts.set(counts: True)` for `mobile:<participant>` (and reset on restore) so handheld clients are not deferred.
- **iOS 26 window rotation:** `UIWindow(windowScene:)` ignores direct `window.frame` assignments; tests must rotate via `scene.requestGeometryUpdate`.
- **Shared extension cores:** `Sources/HeelerNotificationCore`, `Sources/HeelerActivityCore`, and `Sources/HeelerUsageCore` compile into both the app and extension targets (`HeelerNotificationService`, `HeelerWidgets`).
