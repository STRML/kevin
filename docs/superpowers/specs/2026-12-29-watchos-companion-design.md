# Kevin watchOS Companion App & Face Complications Design

**Status:** Draft (pending Phase 0 plan debate)
**Branch:** `feat/watchos-companion`
**Deployment Targets:** iOS 18.0+, watchOS 11.0+
**Concurrency:** Swift 6 (`SWIFT_STRICT_CONCURRENCY: complete`), no force unwraps or `try!` outside tests.

## 1. Goal & Scope

Ship a native watchOS companion app (`HeelerWatch`) and Watch face complications extension (`HeelerWatchWidgets`) embedded inside `Kevin.app` so installing Kevin on an iPhone automatically offers/installs Kevin on the paired Apple Watch, plus tailor the mirrored iOS Live Activity (`AgentLiveActivityWidget`) for the watchOS Smart Stack (`.small` family).

### In Scope
1. **Shared Watch Core (`Sources/HeelerWatchCore/`)**: platform-neutral, UIKit-free Codable/Sendable wire types (`WatchSnapshot`, `WatchCommand`, `WatchCommandResult`), bounded payload encoder, Watch-side App Group snapshot store (`WatchSnapshotStore`), and pure-Swift status color constants (`AgentStatusRGB`) shared across iOS and watchOS.
2. **iPhone WatchConnectivity Relay (`Sources/Heeler/Watch/`)**: `WatchBridge` owned by `HeelerAppModel`, publishing coalesced `WatchSnapshot` updates via `WCSession` (`updateApplicationContext`, `sendMessage`, and budget-aware `transferCurrentComplicationUserInfo`) and dispatching incoming `WatchCommand` RPCs through existing verified `ActionQueueStore` and `ConsoleStore` methods.
3. **watchOS Companion App (`Sources/HeelerWatch/`)**: single-target SwiftUI watchOS 11+ app with three views:
   - **Needs You (Action Queue)**: blocked, error, and unread done items; live-enriched triage detail with verified choice buttons, dictation/Scribble reply, and dismiss.
   - **Agents**: cross-host live agent list sorted by attention priority; agent detail with status, last-message preview, Stop (when working), Send Prompt (dictation/Scribble), or jump to Triage (when blocked).
   - **Usage & Limits**: today / 7-day cost and token totals plus per-host Claude Code / Codex / Antigravity rate-limit bars and reset countdowns (reusing `Sources/HeelerUsageCore`).
4. **Watch Face Complications (`Sources/HeelerWatchWidgets/`)**: watchOS WidgetKit extension embedded inside `HeelerWatch` with three complication sets across `.accessoryCircular`, `.accessoryCorner`, `.accessoryInline`, and `.accessoryRectangular`:
   - **Needs You** (`com.samuelreed.kevin.watch.needs-you`): attention count + top blocked agent title.
   - **Agents** (`com.samuelreed.kevin.watch.agents`): active count + blocked/working/done tally.
   - **Usage & Limits** (`com.samuelreed.kevin.watch.usage` and `com.samuelreed.kevin.watch.usage-limits`): today's cost/tokens and highest-pressure rate-limit gauge + reset countdown.
5. **Smart Stack Live Activity (`Sources/HeelerWidgets/AgentLiveActivityWidget.swift`)**: add `.supplementalActivityFamilies([.small])` and a compact `.small` presentation in `AgentActivityLockScreenContainer` so mirrored iPhone Live Activities render cleanly in the Apple Watch Smart Stack.

### Out of Scope
- Standalone SSH, Overlay Networks (`HeelerOverlayNative`), or `GhosttyTerminal` on watchOS (their binary XCFrameworks are iOS-only).
- Direct LAN `FastEdge` Noise IK from watchOS (deferred; `WatchConnectivity` works uniformly across `cmux`, `tmux`, `herdr-core`, `herdr-tui`, `rex`, overlays, and cellular).
- Kev Voice Coordinator (`CoordinatorController`) on watchOS (deferred to a follow-up).

## 2. Architecture & Targets

### Target Graph (`project.yml`)
- `Heeler` (`type: application`, `platform: iOS`, `com.samuelreed.kevin`):
  - Adds `Sources/HeelerWatchCore` and `Sources/Heeler/Watch` to its sources.
  - Embeds `HeelerWatch` as a target dependency (`embed: true`, `codeSign: true`) so `Kevin.app/Watch/KevinWatch.app` is bundled automatically.
- `HeelerWatch` (`type: application`, `platform: watchOS`, deployment target `11.0`, `com.samuelreed.kevin.watchkitapp`):
  - Product name `KevinWatch`, display name `Kevin`, module name `HeelerWatch`.
  - Sources: `Sources/HeelerWatch`, `Sources/HeelerWatchCore`, `Sources/HeelerUsageCore`, `Sources/Heeler/Support/Base64URL.swift`, `Sources/Heeler/Transport/Generated/HerdrAPITypes.swift`, `Sources/Heeler/Transport/JSONValue.swift`, `Sources/HeelerNotificationCore/AppIdentity.swift`, `Sources/Heeler/Resources/Localizable.xcstrings`, `Sources/Heeler/AppIcon.icon`.
  - Note on `UsageWidgetSnapshotStore`: `UsageWidgetSnapshotStore` currently references `NotificationKeyStore.sharedAccessGroup` in `Sources/HeelerUsageCore/UsageWidgetSnapshot.swift`. Replace that reference with `AppIdentity.appGroup` (which `NotificationKeyStore.sharedAccessGroup` already aliases) so `HeelerUsageCore` compiles on watchOS without pulling in `NotificationKeyStore`/Keychain. Add `AppIdentity.watchAppGroup = "group.\(bundleID).watch.shared"` in `Sources/HeelerNotificationCore/AppIdentity.swift` for the watch-side App Group shared between `HeelerWatch` and `HeelerWatchWidgets`.
  - Info.plist keys:
    - `CFBundleShortVersionString: $(MARKETING_VERSION)`
    - `CFBundleVersion: $(CURRENT_PROJECT_VERSION)`
    - `WKCompanionAppBundleIdentifier: com.samuelreed.kevin`
    - `WKRunsIndependentlyOfCompanionApp: true` (required by modern watchOS / App Store Connect validation; the app gracefully shows "Open Kevin on iPhone" or cached state when iPhone is unreachable).
    - `ITSAppUsesNonExemptEncryption: NO`
  - Entitlements (`Sources/HeelerWatch/HeelerWatch.entitlements`):
    - `com.apple.security.application-groups`: `group.com.samuelreed.kevin.watch.shared`
  - Dependencies: embeds `HeelerWatchWidgets`.
- `HeelerWatchWidgets` (`type: app-extension`, `platform: watchOS`, deployment target `11.0`, `com.samuelreed.kevin.watchkitapp.widgets`):
  - Product name `KevinWatchWidgets`, display name `Kevin`, module name `HeelerWatchWidgets`.
  - `NSExtensionPointIdentifier: com.apple.widgetkit-extension`.
  - Sources: `Sources/HeelerWatchWidgets`, `Sources/HeelerWatchCore`, `Sources/HeelerUsageCore`, `Sources/HeelerNotificationCore/AppIdentity.swift`, `Sources/Heeler/Transport/Generated/HerdrAPITypes.swift`, `Sources/Heeler/Transport/JSONValue.swift`, `Sources/Heeler/Resources/Localizable.xcstrings`.
  - Entitlements (`Sources/HeelerWatchWidgets/HeelerWatchWidgets.entitlements`):
    - `com.apple.security.application-groups`: `group.com.samuelreed.kevin.watch.shared`
- `HeelerTests` (`platform: iOS`): compiles `Sources/HeelerWatchCore` via `Heeler` (`TEST_HOST`) and adds unit tests for `HeelerWatchCore`, `WatchBridge`, and `AgentLiveActivityWidget` `.small` family presentation.
- Add a `HeelerWatch` scheme in `project.yml` so CI and local developers can run `xcodebuild -scheme HeelerWatch -destination 'generic/platform=watchOS Simulator' build` directly alongside `make build-ci-app`.

### Palette Sharing Without UIKit
- Create `Sources/HeelerWatchCore/AgentStatusRGB.swift` defining the exact Catppuccin Mocha and Latte 24-bit RGB hex constants (`green`, `yellow`, `red`, `muted`, `greenInk`, `yellowInk`, `redInk`, `mutedInk`) and a pure-SwiftUI `Color` helper (`mochaInk`, `mochaTint`) for watchOS.
- Update `Sources/Heeler/Console/AgentStatusPalette.swift` to read its hex literals from `AgentStatusRGB` so there is a single source of truth across iOS, iOS Widgets, watchOS, and Watch Complications.

## 3. Wire Protocol & State Sync (`Sources/HeelerWatchCore/`)

### Versioning & Payload Bounds
- `WatchWireVersion = 1`. Snapshots carry `version: Int`; receivers ignore payloads with unsupported future versions and preserve their last valid cached snapshot.
- `WCSession.updateApplicationContext` and `sendMessage` enforce a 65,536-byte limit. `WatchSnapshotCodec` encodes to JSON (using `.iso8601` dates or epoch milliseconds for compactness) and enforces a hard cap of **48 KiB** by progressive trimming:
  1. Cap agents list to at most 30 agents (ordered by attention priority: blocked, error, working, done, idle; pinned first within tier), truncating `displayTitle` to 80 chars and `lastMessagePreview` to 140 chars.
  2. Cap action items to at most 15 items (ordered as `ActionQueueStore.items`), truncating `promptTitle` to 80 chars, `summary` to 160 chars, `detailExcerpt` to 320 chars, and up to 6 choices per item (choice label capped to 60 chars).
  3. Strip `days` arrays from `UsageWidgetSnapshot` programs inside the Watch wire copy if total encoded bytes exceed 48 KiB (Watch UI and complications only display today / 7d / 30d totals and active limit windows).
  4. If still above 48 KiB, drop `detailExcerpt` and shrink agent count to 15, then drop `usage` as a last resort so core Action Queue triage always fits.

### Core Data Types
- `WatchAgentID: Codable, Hashable, Sendable`: `{ hostID: UUID, paneID: String }` (matches `ConsoleAgent.ID` losslessly).
- `WatchAgentStatus: String, Codable, Hashable, Sendable`: `blocked`, `error`, `working`, `done`, `idle`, `unknown`.
- `WatchActionKind: String, Codable, Hashable, Sendable`: `blocked`, `error`, `done`.
- `WatchChoiceRole: String, Codable, Hashable, Sendable`: `approve`, `approvePersistent`, `approveModeSwitch`, `trust`, `submit`, `answer`, `decline`, `cancel`, `exitProgram`, `other`.
- `WatchActionChoice: Identifiable, Codable, Equatable, Sendable`:
  - `id: String` (matches `ActionQueueChoice.id`)
  - `label: String`
  - `compactLabel: String`
  - `role: WatchChoiceRole`
  - `isPrimary: Bool`, `isDestructive: Bool`
- `WatchPromptState: Codable, Equatable, Sendable`:
  - `.loading`
  - `.choices(title: String, summary: String?, detailExcerpt: String?, choices: [WatchActionChoice], fingerprintHash: String)`
  - `.needsTerminal(reason: String)`
  - `.unavailable(reason: String)`
  - Note: `fingerprintHash` is a deterministic SHA-256 hex digest of the `DialogFingerprint` (or prompt identity) computed on iOS and echoed back by Watch on `performChoice` so stale taps never answer a changed dialog.
- `WatchActionItem: Identifiable, Codable, Equatable, Sendable`:
  - `id: WatchAgentID`, `kind: WatchActionKind`, `displayTitle: String`, `hostName: String`, `workspaceSubtitle: String?`, `harnessLabel: String`, `waitingSince: Date`, `summaryText: String`, `promptState: WatchPromptState`, `canSendPrompt: Bool`, `isProcessing: Bool`
- `WatchAgentSummary: Identifiable, Codable, Equatable, Sendable`:
  - `id: WatchAgentID`, `status: WatchAgentStatus`, `displayTitle: String`, `hostName: String`, `workspaceSubtitle: String?`, `harnessLabel: String`, `isPinned: Bool`, `isUnread: Bool`, `lastMessagePreview: String?`, `canStop: Bool`, `canSendPrompt: Bool`
- `WatchHostHealth: Codable, Equatable, Sendable`:
  - `totalHosts: Int`, `connectedHosts: Int`, `connectingHosts: Int`, `failedHosts: Int`
- `WatchSnapshot: Codable, Equatable, Sendable`:
  - `version: Int`
  - `generatedAt: Date`
  - `hostHealth: WatchHostHealth`
  - `attentionCount: Int`
  - `counts: Counts` (`blocked: Int`, `error: Int`, `working: Int`, `done: Int`, `idle: Int`)
  - `actionItems: [WatchActionItem]`
  - `agents: [WatchAgentSummary]`
  - `usage: UsageWidgetSnapshot?`

### Command / Result Envelope (`WCSession` Dictionary Keys)
`WCSession` transfers `[String: Any]` dictionaries. Every payload uses a single versioned binary envelope key:
- Application context / Complication userInfo: `["watch_snapshot_v1": Data]`
- Live RPC message request: `["watch_command_v1": Data]` decoding to `WatchCommandRequest { requestID: UUID, command: WatchCommand }`
- Live RPC message reply: `["watch_result_v1": Data]` decoding to `WatchCommandResponse { requestID: UUID, outcome: WatchCommandOutcome, message: String?, snapshot: WatchSnapshot? }`

`WatchCommand`:
- `.refresh(enrichAgentID: WatchAgentID?)`
- `.performChoice(agentID: WatchAgentID, choiceID: String, fingerprintHash: String)`
- `.sendPrompt(agentID: WatchAgentID, text: String)`
- `.stopAgent(agentID: WatchAgentID)`
- `.dismissActionItem(agentID: WatchAgentID)`

`WatchCommandOutcome`:
- `.ok`
- `.sentUncertain` (prompt submitted with unknown outcome; Watch displays warning and never auto-retries)
- `.stagedInComposer` (prompt refused inline and staged on iPhone; Watch shows refusal reason)
- `.promptChanged` (dialog changed before answer; response carries refreshed snapshot)
- `.hostUnreachable` (host failed to wake/connect within timeout)
- `.failed` (specific user-facing message included)

## 4. iPhone Relay (`Sources/Heeler/Watch/`)

### Protocol Seam for Testability
Define `WatchConnectivityTransport: Sendable` wrapping `WCSession` (`activate()`, `isSupported`, `isPaired`, `isWatchAppInstalled`, `isReachable`, `remainingComplicationUserInfoTransfers`, `updateApplicationContext(_:)`, `transferCurrentComplicationUserInfo(_:)`, `sendMessageData` / `sendMessage(_:replyHandler:errorHandler:)`) with callbacks for reachability changes and incoming messages. Production uses `LiveWatchConnectivityTransport` (`WCSessionDelegate`); `HeelerTests` injects `MockWatchConnectivityTransport`.

### `WatchBridge` (`@MainActor`)
- Instantiated and started by `HeelerAppModel` alongside `liveActivities` and `bannerStore`.
- Also wired to `AgentUsageWidgetPublisher` via an optional `onPublish: (@MainActor (UsageWidgetSnapshot) -> Void)?` callback so fresh usage readings immediately reach the Watch without waiting for an agent change.
- **Snapshot publishing**:
  - Builds `WatchSnapshot` purely via `WatchSnapshotBuilder.build(console:hostStore:usage:now:)`.
  - Coalesces state updates with a 350 ms debounce task (`Task.sleep`).
  - Deduplicates by comparing semantic content (ignoring `generatedAt`) so identical state never burns Bluetooth/complication budget.
  - Always writes `updateApplicationContext` when paired & Watch app installed.
  - Calls `transferCurrentComplicationUserInfo` only when complication-visible fields changed (`attentionCount`, `counts`, top blocked title, or `usage`) AND `remainingComplicationUserInfoTransfers > 0`, throttled to at most once every 60 seconds unless `attentionCount` transitions between 0 and >0 or `blocked` count increases (high-priority alert transition).
  - When `isReachable == true`, also pushes the encoded snapshot directly via `sendMessage` so an open Watch app updates immediately without waiting for `applicationContext` delivery.
- **Command execution & background wake**:
  - Every mutating command (`performChoice`, `sendPrompt`, `stopAgent`) and `.refresh` first checks if `HeelerAppModel` is started and if the target host is ready (`console.isHostReadyForInput(hostID)`).
  - If not ready (e.g., iPhone was locked/suspended when `WCSession` woke it), calls `console.reactivate()` and polls every 100 ms up to a bounded wake timeout (**6 seconds**, matching `handleNotificationPermissionAction`).
  - For `.performChoice`:
    1. If the agent's prompt is not yet enriched, runs `console.actionQueue.enrich(agentID: agentID, force: true)`.
    2. Computes the current prompt's `fingerprintHash` and compares with the Watch's `fingerprintHash`. If mismatched, returns `.promptChanged` with a freshly built `WatchSnapshot` (never sends blind keys).
    3. Locates the exact `ActionQueueChoice` by `choiceID` in `item.inlineChoices` and calls `console.actionQueue.performChoice(choice, for: agentID)`.
    4. Returns `.ok` (or `.failed` with `ActionQueueExecutionState` failure message) plus a fresh `WatchSnapshot`.
  - For `.sendPrompt`:
    - Rejects blank/whitespace-only text.
    - Calls `console.deliverAgentPrompt(text, to: agentID, allowTerminalRoute: true)` and maps `AgentDeliveryOutcome` (`.sent` -> `.ok`, `.sentUncertain` -> `.sentUncertain`, `.stagedInComposer(_, reason)` -> `.stagedInComposer`). Never retries on `.sentUncertain`.
  - For `.stopAgent`:
    - Calls `console.stopAgent(agentID)` and maps `AgentStopOutcome` cleanly (`.stopped` -> `.ok`, `.blockedRequiresPromptAnswer` / `.notRunning` / `.leftRunning` / `.unsupportedWithoutOpenTerminal` / `.failed` -> `.failed` with user-facing copy).
  - For `.dismissActionItem`:
    - Calls `console.dismissActionQueueItem(agentID)` and returns `.ok` + fresh `WatchSnapshot`.
  - For `.refresh(enrichAgentID:)`:
    - Wakes disconnected hosts if needed (bounded timeout), optionally runs `console.actionQueue.enrich(agentID:force: true)`, and returns `.ok` + fresh `WatchSnapshot`.

## 5. Watch App (`Sources/HeelerWatch/`)

### State Store (`WatchAppStore`, `@MainActor @Observable`)
- Loads last cached `WatchSnapshot` immediately on launch from `WatchSnapshotStore` (watch App Group `group.com.samuelreed.kevin.watch.shared`) so cold launch is instant with zero blank spinner.
- Activates `WCSession` (`WatchSessionClient`):
  - Receives `didReceiveApplicationContext`, `didReceiveUserInfo`, and live `didReceiveMessage` snapshot pushes -> decodes, persists to `WatchSnapshotStore`, updates `snapshot`, and calls `WidgetCenter.shared.reloadAllTimelines()`.
  - Tracks `isPhoneReachable`, `isSyncing`, `inFlightAgentIDs`, and transient `bannerMessage` (success/error feedback).
- On foreground (`scenePhase == .active`) when `isPhoneReachable`, automatically triggers a `.refresh(enrichAgentID: nil)` to pull fresh state.
- Every action button shows an inline progress indicator while in flight and prevents duplicate taps for the same `agentID`.

### Navigation & Views
- Root `TabView` (`.tabViewStyle(.verticalPage)` or horizontal page tabs; use horizontal `TabView` with 3 clear top-level `NavigationStack` pages so vertical scrolling inside `List` never fights Digital Crown paging):
  1. **Needs You (`WatchActionQueueView`)**:
     - Header count badge + connection/staleness pill if iPhone is unreachable or snapshot is >5 min old.
     - Empty state: green check icon + "All clear" + working/total agent count + Refresh button.
     - List of `WatchActionItem` rows: Catppuccin Mocha status dot, title, host/workspace caption, relative wait time, summary line.
     - Tap -> `WatchActionDetailView`:
       - Triggers `.refresh(enrichAgentID: item.id)` on appear if `promptState == .loading` or if blocked with no choices yet.
       - Displays prompt title, host/workspace, detail excerpt (scrollable).
       - For `.choices`: renders each `WatchActionChoice` as a full-width button (green tint for `isPrimary`, red destructive tint for `isDestructive`, neutral for others). Tapping sends `.performChoice` with the displayed `fingerprintHash`; on `.promptChanged`, shows "Prompt updated" banner and refreshes the displayed choices in place.
       - For `.needsTerminal(reason)`: shows clear explanation ("Open Kevin on iPhone to answer").
       - For `.done` items: shows last-message preview, **Dismiss** button, and **Reply** (`TextField` opening Watch dictation/Scribble -> `.sendPrompt`).
       - On **blocked** items, Watch only shows parsed `WatchActionChoice` buttons (never a blind freeform prompt box, because blocked dialogs consume Enter). Freeform **Dictate Reply / Send Prompt** is offered on `done`, `idle`, `working`, and `error` agents when `canSendPrompt` is true.
  2. **Agents (`WatchAgentsView`)**:
     - Compact list of `WatchAgentSummary` rows (status dot, title, workspace/host, pin icon if pinned, unread dot).
     - Tap -> `WatchAgentDetailView`:
       - Status pill, host/workspace, harness label, last message preview.
       - If `status == .blocked`: prominent button linking directly to `WatchActionDetailView` (triage).
       - If `status == .working` and `canStop`: red **Stop** button (`.stopAgent`).
       - If `status != .blocked` and `canSendPrompt`: **Send Prompt** button backed by SwiftUI `TextField` / dictation sheet (`.sendPrompt`).
  3. **Usage (`WatchUsageView`)**:
     - Reads `snapshot?.usage` (`UsageWidgetSnapshot`).
     - Shows All Hosts Today & 7-Day cost + token totals (using `UsageWidgetText`).
     - Lists per-host active rate-limit windows (Claude Code, Codex, Antigravity) with `ProgressView` gauge (`usedPercent`), reset countdown, and stale/unavailable copy if no usage has been read yet.

## 6. Watch Face Complications (`Sources/HeelerWatchWidgets/`) & Smart Stack Live Activity

### Watch Complications (`HeelerWatchWidgetsBundle`)
All complications read from `WatchSnapshotStore` (watch App Group `group.com.samuelreed.kevin.watch.shared`) and support `.accessoryCircular`, `.accessoryCorner`, `.accessoryInline`, and `.accessoryRectangular`.
1. **`WatchNeedsYouWidget`** (`kind: AppIdentity.qualified("watch.needs-you")`):
   - **Circular**: attention count inside a ring (red accent if `blocked + error > 0`, green if `done > 0`, muted checkmark if `0`).
   - **Corner**: count + curved label (`"Blocked"` / `"Needs You"` / `"All clear"`).
   - **Inline**: `"2 blocked · api-fix"` or `"All clear"`.
   - **Rectangular**: header `"Needs You"` + count badge, plus top 1-2 `actionItems` titles with status icon.
2. **`WatchAgentsWidget`** (`kind: AppIdentity.qualified("watch.agents")`):
   - **Circular**: active count (`working + blocked + done`) with gauge/dot indicator.
   - **Corner**: working/blocked summary along arc.
   - **Inline**: `"1! · 3 running"` or `"0 active"`.
   - **Rectangular**: compact status breakdown (`Blocked`, `Working`, `Done`) + connected host count.
3. **`WatchUsageWidget`** (`kind: AppIdentity.qualified("watch.usage")`):
   - Reuses `UsageWidgetSnapshot` + `UsageWidgetText` from `HeelerUsageCore`: today's cost (or tokens if unpriced) across All Hosts in Circular/Corner/Inline/Rectangular.
4. **`WatchUsageLimitsWidget`** (`kind: AppIdentity.qualified("watch.usage-limits")`):
   - Selects the highest-pressure active `UsageWidgetSnapshot.Limits` window across reporting hosts:
   - **Circular / Corner**: `Gauge` of `usedPercent` with program short mark and `%`.
   - **Inline**: `"Claude 72% · 1h 40m"`.
   - **Rectangular**: program name, linear progress bar, `%` used, and reset countdown (with timeline entries scheduled at minute/hour ticks matching `UsageLimitsWidgetProvider` so countdowns stay accurate).

### Smart Stack Live Activity (`Sources/HeelerWidgets/AgentLiveActivityWidget.swift`)
- Add `.supplementalActivityFamilies([.small])` to `ActivityConfiguration(for: AgentActivityAttributes.self)`.
- In `AgentActivityLockScreenContainer`, read `@Environment(\.activityFamily) private var activityFamily`.
- When `activityFamily == .small` (watchOS Smart Stack / CarPlay compact), render `AgentActivitySmallView`:
  - Compact 2-line to 3-line layout designed for ~160x65 pt watch Smart Stack cards:
    - Top row: host name (or monogram) + compact status count capsules (`blocked`, `working`, `done`).
    - Second/third line: top priority agent row (status glyph + truncated title/workspace) or counts fallback when details are absent/stale.
  - Extract pure layout/selection helper `AgentActivitySmallPresentation` so `HeelerTests` can unit-test `.small` presentation directly without needing a Watch simulator.

## 7. Error Handling, Hygiene & Verification

- **Offline / Unreachable iPhone**: Watch displays cached data with relative age ("Updated 12m ago") and disables mutating buttons with a clear `"iPhone unreachable"` caption rather than spinning forever.
- **Stale / Changed Prompts**: Every `performChoice` carries `fingerprintHash`. If the agent's live screen changed, iPhone rejects the keystroke, re-enriches, returns `.promptChanged` + fresh `WatchSnapshot`, and Watch updates the choices cleanly.
- **No Duplicate Prompt Submission**: `sendPrompt` never auto-retries on timeout or `.sentUncertain`; Watch surfaces `"Sent - outcome uncertain. Check on iPhone."` clearly.
- **App Store Purity**: `scripts/verify-appstore-ipa.sh` must continue passing on the `AppStore` build; `HeelerWatch` and `HeelerWatchWidgets` carry zero `CoreLocation` or `location` background mode references and match `Kevin.app`'s `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION`.
- **Public Hygiene**: Zero em-dashes (`\u2014`) and zero local home path literals anywhere in new/modified files (`python3 scripts/check-public-hygiene.py`).
- **Verification Gates**:
  1. `xcodegen generate` produces a clean `Heeler.xcodeproj`.
  2. `python3 scripts/check-test-target-membership.py` passes.
  3. `python3 scripts/check-public-hygiene.py` passes with `HITS: 0`.
  4. `xcodebuild -project Heeler.xcodeproj -scheme Heeler -configuration Debug -destination 'generic/platform=iOS Simulator' build` succeeds (verifies iOS app + embedded `HeelerWatch` + `HeelerWatchWidgets`).
  5. `xcodebuild -project Heeler.xcodeproj -scheme HeelerWatch -configuration Debug -destination 'generic/platform=watchOS Simulator' build` succeeds.
  6. New unit tests in `HeelerTests` (`WatchSnapshotTests`, `WatchBridgeTests`, `AgentLiveActivitySmallFamilyTests`) compile and pass on iOS Simulator (`make test-app`).
