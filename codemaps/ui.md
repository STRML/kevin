> Generated: 2026-12-06 | Base commit: 2c85900b6 | Token-lean codemap

# UI, Console, Terminal & Extensions

SwiftUI navigation shell backed by UIKit hot paths for the Ghostty terminal Metal surface and the Chat timeline collection view.

## App Entry & Navigation Hierarchy

```
HeelerApp (Sources/Heeler/HeelerApp.swift)
  └─ HeelerAppModel (Sources/Heeler/HeelerAppModel.swift)
       └─ ContentView (Sources/Heeler/ContentView.swift)
            ├─ NavigationSplitView
            │    ├─ Sidebar: Agent list (ConsoleStore, AgentCardView), ActionQueue, Swarms, Usage, Hosts, Settings
            │    └─ Detail: AgentDetailViewport
            │         ├─ Chat mode: AgentChatSurfaceView -> ChatTimelineView + BlockedCardView + AgentComposerView
            │         └─ Terminal mode: AgentTerminalView -> TerminalScreenView (Ghostty) + QuickKeys / FullKeyboard
            └─ Global overlays: AgentNotificationBannerView, PairingScanView, HostFilePreviewView, PortPreviewPage
```

## Core UI Subsystems

| Folder | Key Files | Role |
|--------|-----------|------|
| `Sources/Heeler/Console/` | `ConsoleStore.swift`, `AgentChatSurfaceView.swift`, `AgentTerminalView.swift`, `AttachTerminalStore.swift`, `AgentComposerView.swift`, `AgentCardView.swift`, `CmuxConsoleProjection+Chat.swift` | Central `@MainActor` console state, agent list projection, split-view detail viewport, chat/terminal switching, composer |
| `Sources/Heeler/Terminal/` | `TerminalScreenView.swift`, `TerminalByteFeed.swift`, `TerminalFullKeyboard.swift`, `TerminalAgentSwitcher.swift`, `TerminalDialogInteraction.swift`, `HistoryRowStore.swift`, `HangulInput.swift` | `UIViewRepresentable` wrapper over `libghostty-spm`, scale/rotation settle, link confirmation, custom hardware/software keys |
| `Sources/Heeler/ActionQueue/` | `ActionQueueStore.swift`, `ActionQueueTabView.swift`, `ActionQueueDeckView.swift`, `ActionQueueTriageSheet.swift` | Cross-host queue of agents waiting on approvals/answers |
| `Sources/Heeler/Changes/` | `AgentChangesPresentation.swift`, `AgentRowChanges.swift`, `ChangesBadge.swift`, `ChangesFreshness.swift` | Per-agent git diff viewer, file status counts, syntax-highlighted diffs |
| `Sources/Heeler/GitHub/` | `GitHubCLI.swift`, `GitHubDetailRead.swift`, `GitHubCheckoutRead.swift`, `GitHubBodyView.swift` | PR/issue inspection over host `gh` CLI |
| `Sources/Heeler/Swarm/` & `SwarmHive/` | `SwarmTabStore.swift`, `SwarmHiveStore.swift`, `SwarmCardsModel.swift`, `SwarmBoardKeyboard.swift` | Multi-agent swarm room browser, live hive view, and embedded board terminal |
| `Sources/Heeler/Hosts/` & `Accounts/` & `Pairing/` | `HeelerPlugin.swift`, `HostAccountsStore.swift`, `LaunchPresetStore.swift`, `PairingCeremony.swift`, `PairingScanView.swift` | Host management, QR pairing ceremony, plugin install/status, launch presets |
| `Sources/Heeler/Settings/` | `AgentDetailSurfaceSettings.swift`, `AgentInputModeSettings.swift`, `AgentLayoutTokensEditing.swift` | User preferences, configurable agent-list tokens, display/keyboard tuning |
| `Sources/Heeler/Notifications/` & `LiveActivities/` | `AgentNotificationRouter.swift`, `AgentNotificationBannerStore.swift`, `HostLiveActivityCoordinator.swift`, `LiveActivityHostPublisher.swift` | APNs deep-link routing (`kevin://agent`), in-app banners, Dynamic Island Live Activities |
| `Sources/Heeler/Usage/` | `AgentUsageHost.swift`, `AgentUsageDashboard.swift`, `AgentUsageCharts.swift`, `AgentUsageBackgroundRefresh.swift` | Provider quota/usage charts and `BGAppRefreshTask` widget refresh |

## App Extensions & Shared Cores

| Target / Folder | Purpose |
|-----------------|---------|
| `Sources/HeelerNotificationCore/` | Shared E2E notification envelope decryption, Keychain Notification Key mirror, alert formatting |
| `Sources/HeelerNotificationService/NotificationService.swift` | UNNotificationServiceExtension decrypting push payloads in the shared app group |
| `Sources/HeelerActivityCore/` | Live Activity `ActivityAttributes` and encrypted detail envelope |
| `Sources/HeelerUsageCore/` | Shared usage snapshot schema and styling for app + widgets |
| `Sources/HeelerWidgets/` | `HeelerWidgetsBundle.swift`, `AgentLiveActivityWidget.swift`, `Usage/UsageWidgets.swift` |

## Key Invariants

- **Terminal rotation & retention:** `TerminalScreenView` cancels any pending window-resize deferral in `pauseOffscreenResources()` and on detach (`window == nil`), reconciles orientation via `effectiveGeometry.interfaceOrientation` in `didMoveToWindow()`, and triggers `fitToSize()` across settle passes. `AttachTerminalStore::viewDidResize` re-forwards matching `(cols, rows)` whenever `sizeReport.server` or ownership disagrees.
- **120Hz scrolling:** `Info.plist` sets `CADisableMinimumFrameDurationOnPhone: true` so SwiftUI/UIKit animations match the 120Hz keyboard.
- **Demo/screenshot mode:** `Sources/Heeler/Demo/` (`DemoScreenshotMode.swift`, `DemoLayoutProbe.swift`) powers headless layout audits (`scripts/kevin-studio/studio-shots.py`) without a live SSH host.
