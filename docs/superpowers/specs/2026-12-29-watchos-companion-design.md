# Kevin watchOS Companion App & Face Complications Design

**Status:** Revision 2 (addressing Phase 0 panel findings)
**Branch:** `feat/watchos-companion`
**Deployment Targets:** iOS 18.0+, watchOS 11.0+
**Concurrency:** Swift 6 (`SWIFT_STRICT_CONCURRENCY: complete`), no force unwraps or `try!` outside tests.

## 1. Goal & Scope

Ship a native watchOS companion app (`HeelerWatch`) and Watch face complications extension (`HeelerWatchWidgets`) embedded inside `Kevin.app` so installing Kevin on an iPhone automatically offers and installs Kevin on the paired Apple Watch, plus tailor the mirrored iOS Live Activity (`AgentLiveActivityWidget`) for the watchOS Smart Stack (`.small` family).

### In Scope
1. **Shared Watch Core (`Sources/HeelerWatchCore/`)**: platform-neutral, UIKit-free Codable/Sendable wire types (`WatchSnapshot`, `WatchDialogFingerprint`, `WatchComplicationSignature`, `WatchCommandRequest`, `WatchCommandResponse`), UTF-8 byte-bounded payload encoder with terminal fallback, Watch-side App Group snapshot store (`WatchSnapshotStore`), and pure-Swift status color constants (`AgentStatusRGB`) shared across iOS, iOS Widgets, watchOS, and Watch Complications.
2. **WatchOS-Clean Shared Usage Core (`Sources/HeelerUsageCore/`)**: make `AgentUsageStyle` and `UsageWidgetSnapshot` compile cleanly on watchOS (guarding `UIColor` dynamic providers, swapping `NotificationKeyStore.sharedAccessGroup` -> `AppIdentity.appGroup` and `AgentActivityLink.scheme` -> `AppIdentity.urlScheme`) and extract pure-Foundation `UsageWidgetText` + `UsageLimitsPick` from `Sources/HeelerWidgets/Usage/UsageWidgetViews.swift` into `Sources/HeelerUsageCore/UsageWidgetText.swift`.
3. **iPhone WatchConnectivity Relay (`Sources/Heeler/Watch/`)**: eager `WCSession` activation at process launch in `PushRegistrationDelegate` (`willFinishLaunchingWithOptions`) routing to `@MainActor WatchBridge` on `HeelerAppModel`, publishing coalesced `WatchSnapshot` updates over `Data`-only `WatchConnectivityTransport` and dispatching incoming `WatchCommand` RPCs through verified `ActionQueueStore` and `ConsoleStore` methods with full session/dialog/background-task safety guards.
4. **watchOS Companion App (`Sources/HeelerWatch/`)**: single-target SwiftUI watchOS 11+ companion app with eager `WCSession` activation, `.backgroundTask(.watchConnectivity)` drain, and three views:
   - **Needs You (Action Queue)**: blocked, error, and unread done items; live-enriched triage detail with safe `WatchActionChoice` buttons (no persistent/config-mutating approvals from wrist), dismiss, and dictation/Scribble reply on non-blocked items.
   - **Agents**: cross-host live agent list sorted by attention priority; agent detail with status, optional redacted last-message preview, Stop (when working), Send Prompt (dictation/Scribble on non-blocked agents), or jump to Triage (when blocked).
   - **Usage & Limits**: today / 7-day cost and token totals plus per-host Claude Code / Codex / Antigravity active rate-limit bars and reset countdowns.
5. **Watch Face Complications (`Sources/HeelerWatchWidgets/`)**: watchOS WidgetKit extension embedded inside `HeelerWatch` with four complications across `.accessoryCircular`, `.accessoryCorner`, `.accessoryInline`, and `.accessoryRectangular`, with `.privacySensitive()` and explicit 30-minute stale timeline degradation:
   - **Needs You** (`com.samuelreed.kevin.watch.needs-you`)
   - **Agents** (`com.samuelreed.kevin.watch.agents`)
   - **Usage** (`com.samuelreed.kevin.watch.usage`)
   - **Usage Limits** (`com.samuelreed.kevin.watch.usage-limits`)
6. **Smart Stack Live Activity (`Sources/HeelerWidgets/AgentLiveActivityWidget.swift`)**: add `.supplementalActivityFamilies([.small])` and a compact always-dark `.island`-styled `AgentActivitySmallView` with `.privacySensitive()` for the Apple Watch Smart Stack.
7. **Release, Purity, Localization, & Privacy Tooling**: extend `scripts/verify-appstore-ipa.sh`, `scripts/check-asc-version-train.py`, `scripts/check-localizations.py`, `scripts/release-signing.py`, `docs/guides/kevin-release.md`, `PRIVACY.md`, and `Tests/HeelerTests/AppIdentityTests.swift` to cover the embedded Watch app and Watch Widgets extension.

### Out of Scope
- Standalone SSH, Overlay Networks (`HeelerOverlayNative`), `GhosttyTerminal`, or `HeelerVoice` on watchOS.
- Direct LAN `FastEdge` Noise IK from watchOS.
- Kev Voice Coordinator (`CoordinatorController`) on watchOS.

## 2. Architecture, Targets & Shared Compile Seams

### Target Graph (`project.yml`)
- Global deployment targets: `iOS: "18.0"`, `watchOS: "11.0"`.
- **`Heeler`** (`type: application`, `platform: iOS`, `com.samuelreed.kevin`):
  - Adds `Sources/HeelerWatchCore` (`Sources/Heeler/Watch` is already covered by `Sources/Heeler`).
  - Embeds `HeelerWatch` as a target dependency (`embed: true`, `codeSign: true`), generating Xcode's `Embed Watch Content` phase into `Kevin.app/Watch/KevinWatch.app`.
- **`HeelerWidgets`** (`type: app-extension`, `platform: iOS`, `com.samuelreed.kevin.Widgets`):
  - Adds `Sources/HeelerWatchCore/AgentStatusRGB.swift` to its `sources` because it compiles `Sources/Heeler/Console/AgentStatusPalette.swift`.
- **`HeelerWatch`** (`type: application`, `platform: watchOS`, `com.samuelreed.kevin.watchkitapp`):
  - `PRODUCT_NAME: KevinWatch`, `PRODUCT_MODULE_NAME: HeelerWatch`, `INFOPLIST_KEY_CFBundleDisplayName: Kevin`.
  - Explicit per-target versions under `settings.base`: `MARKETING_VERSION: "1.0.4"`, `CURRENT_PROJECT_VERSION: "43"` (matching `Heeler`, `HeelerOverlayRuntime`, `HeelerNotificationService`, and `HeelerWidgets` as enforced by `scripts/testflight.py`).
  - `GENERATE_INFOPLIST_FILE: YES`, `INFOPLIST_KEY_WKCompanionAppBundleIdentifier: com.samuelreed.kevin`, `INFOPLIST_KEY_WKRunsIndependentlyOfCompanionApp: NO`, `INFOPLIST_KEY_ITSAppUsesNonExemptEncryption: NO`, `ASSETCATALOG_COMPILER_APPICON_NAME: AppIcon`.
  - Note on companion mode: `WKRunsIndependentlyOfCompanionApp` is intentionally `false` (`NO`) because the Watch app relays through the paired iPhone app and is meant to install alongside `Kevin.app`, not standalone without an iPhone.
  - `info.properties` (`Sources/HeelerWatch/Info.plist`):
    - `CFBundleShortVersionString: $(MARKETING_VERSION)`
    - `CFBundleVersion: $(CURRENT_PROJECT_VERSION)`
    - `WKApplication: true`
    - `WKCompanionAppBundleIdentifier: com.samuelreed.kevin`
    - `WKRunsIndependentlyOfCompanionApp: false`
    - `ITSAppUsesNonExemptEncryption: NO`
  - Entitlements (`Sources/HeelerWatch/HeelerWatch.entitlements`):
    - `com.apple.security.application-groups`: `[group.com.samuelreed.kevin.watch.shared]`
  - Sources:
    - `Sources/HeelerWatch`
    - `Sources/HeelerWatchCore`
    - `Sources/HeelerUsageCore`
    - `Sources/HeelerNotificationCore/AppIdentity.swift`
    - `Sources/Heeler/Transport/Generated/HerdrAPITypes.swift`
    - `Sources/Heeler/Transport/JSONValue.swift`
    - `Sources/Heeler/Resources/Localizable.xcstrings`
    - `Sources/Heeler/AppIcon.icon`
    - `Sources/Heeler/PrivacyInfo.xcprivacy`
  - Dependencies: embeds `HeelerWatchWidgets` (`embed: true`, `codeSign: true`).
- **`HeelerWatchWidgets`** (`type: app-extension`, `platform: watchOS`, `com.samuelreed.kevin.watchkitapp.widgets`):
  - `PRODUCT_NAME: KevinWatchWidgets`, `PRODUCT_MODULE_NAME: HeelerWatchWidgets`.
  - Explicit per-target versions under `settings.base`: `MARKETING_VERSION: "1.0.4"`, `CURRENT_PROJECT_VERSION: "43"`.
  - `info.properties` (`Sources/HeelerWatchWidgets/Info.plist`):
    - `CFBundleShortVersionString: $(MARKETING_VERSION)`
    - `CFBundleVersion: $(CURRENT_PROJECT_VERSION)`
    - `CFBundleDisplayName: Kevin`
    - `ITSAppUsesNonExemptEncryption: NO`
    - `NSExtension.NSExtensionPointIdentifier: com.apple.widgetkit-extension`
  - Entitlements (`Sources/HeelerWatchWidgets/HeelerWatchWidgets.entitlements`):
    - `com.apple.security.application-groups`: `[group.com.samuelreed.kevin.watch.shared]`
  - Sources:
    - `Sources/HeelerWatchWidgets`
    - `Sources/HeelerWatchCore`
    - `Sources/HeelerUsageCore`
    - `Sources/HeelerNotificationCore/AppIdentity.swift`
    - `Sources/Heeler/Transport/Generated/HerdrAPITypes.swift`
    - `Sources/Heeler/Transport/JSONValue.swift`
    - `Sources/Heeler/Resources/Localizable.xcstrings`
    - `Sources/Heeler/PrivacyInfo.xcprivacy`
- **Schemes (`project.yml`)**:
  - Add `HeelerWatch` scheme building `HeelerWatch: all` (which includes `HeelerWatchWidgets`).
- **String Catalog safety (`Localizable.xcstrings`)**:
  - Set `SWIFT_EMIT_LOC_STRINGS: "NO"` on `HeelerWatch` and `HeelerWatchWidgets` (or keep `scripts/check-localizations.py` authoritative) so simulator/archive builds of the two watch targets never mutate `Localizable.xcstrings` in place and dirty the git tree; update `CATALOG_TARGETS` in `scripts/check-localizations.py` to include `"HeelerWatch"` and `"HeelerWatchWidgets"` so localization sync explicitly tracks Watch keys.

### Shared Compile Seams (Zero UIKit Breaks on watchOS)
1. **`Sources/HeelerNotificationCore/AppIdentity.swift`**:
   - Add `static let watchBundleID = "\(bundleID).watchkitapp"`.
   - Add `static let watchAppGroup = "group.\(bundleID).watch.shared"`.
   - Update `Tests/HeelerTests/AppIdentityTests.swift` to pin `AppIdentity.watchBundleID`, `AppIdentity.watchAppGroup`, and all four watch widget kinds against stock prefixes.
2. **`Sources/HeelerUsageCore/UsageWidgetSnapshot.swift`**:
   - Replace `NotificationKeyStore.sharedAccessGroup` (`:366`) with `AppIdentity.appGroup`.
   - Replace `AgentActivityLink.scheme` (`:417, :428`) with `AppIdentity.urlScheme`.
3. **`Sources/HeelerUsageCore/AgentUsageStyle.swift`**:
   - Guard `UIColor(dynamicProvider:)`, `UITraitCollection.userInterfaceStyle`, and `UIColor.systemGray` (`:48-60, :97-101`) with `#if os(watchOS)` returning always-dark RGB `Color(red:green:blue:)` and `Color.gray` fallback.
4. **`Sources/HeelerUsageCore/UsageWidgetText.swift`** (extracted from `Sources/HeelerWidgets/Usage/UsageWidgetViews.swift`):
   - Move pure-Foundation `UsageWidgetText`, `UsageWidgetScope`, and `UsageLimitsPick` into `Sources/HeelerUsageCore/UsageWidgetText.swift` so both `HeelerWidgets` and `HeelerWatch` / `HeelerWatchWidgets` share exact formatting and selection rules without pulling in `Charts` or iOS `UIKit` view types.
   - Add `UsageLimitsPick.highestPressureAcrossHosts(snapshot:now:)` excluding entries where `limits.leftOut != nil`, excluding windows where `window.isExpired(at: now)` (so expired 100% windows never shadow active windows), and picking the highest `usedPercent` active window.
5. **`Sources/HeelerWatchCore/AgentStatusRGB.swift` + `Sources/Heeler/Console/AgentStatusPalette.swift`**:
   - `AgentStatusRGB` owns the Catppuccin Mocha and Latte 24-bit RGB hex constants (`green`, `yellow`, `red`, `muted`, `greenInk`, `yellowInk`, `redInk`, `mutedInk`) plus SwiftUI `Color` helpers for always-dark Mocha (`WatchAgentStatus.mochaInk`, `WatchAgentStatus.mochaTint`).
   - `AgentStatusPalette` reads its hex constants from `AgentStatusRGB`.

## 3. Wire Protocol, Payload Bounds & Safety (`Sources/HeelerWatchCore/`)

### Versioning, Envelope Format & Input Validation
- `WatchWireVersion = 1`.
- Every top-level wire object (`WatchSnapshot`, `WatchCommandRequest`, `WatchCommandResponse`) includes `var version: Int = WatchWireVersion`.
- All receivers enforce a strict two-step decode before processing:
  1. Reject any `Data` with `data.count > 65_536`.
  2. Pre-decode `struct WatchWireEnvelopeHeader: Decodable { let version: Int }` and reject whenever `header.version != WatchWireVersion`.
- `WCSession` transport split (Swift 6 strict-concurrency clean):
  - Live RPC commands & replies use `WCSession.sendMessageData(_:replyHandler:errorHandler:)` carrying raw JSON `Data` (`WatchCommandRequest` -> `WatchCommandResponse`).
  - Live snapshot pushes (when `isReachable`) use `WCSession.sendMessageData(_:replyHandler:errorHandler:)` with a tagged `WatchPushMessage { version: Int, snapshot: WatchSnapshot }` JSON `Data` payload (distinguishable from `WatchCommandRequest` via a top-level `kind` discriminator: `"command"` vs `"snapshot"`).
  - Background context & complication transfers box raw JSON `Data` inside `[String: Any]` strictly inside `nonisolated` `LiveWatchConnectivityTransport` (`["watch_snapshot_v1": Data]`).

### Core Wire Types
- `WatchAgentID: Codable, Hashable, Sendable`: `{ hostID: UUID, paneID: String }`.
- `WatchAgentStatus: String, Codable, Hashable, Sendable`: `blocked`, `error`, `working`, `done`, `idle`, `unknown`.
- `WatchActionKind: String, Codable, Hashable, Sendable`: `blocked`, `error`, `done`.
- `WatchChoiceRole: String, Codable, Hashable, Sendable`: `approve`, `trust`, `submit`, `answer`, `decline`, `cancel`, `exitProgram`, `other` (note: persistent/mode-switch roles are filtered out before reaching Watch).
- `WatchDialogFingerprint: Codable, Equatable, Sendable`:
  - `{ value: String, requestLines: String?, ruleLines: String? }`
  - Implements the exact 3-field `matches(_ other: WatchDialogFingerprint) -> Bool` semantics of `DialogFingerprint.matches(_:)` (`value` must match; optional `requestLines` and `ruleLines` must match when both sides are non-nil, preventing both OpenCode 2.0.32 command-swap collisions and focus-toggle false rejects).
- `WatchActionChoice: Identifiable, Codable, Equatable, Sendable`:
  - `{ id: String, label: String, compactLabel: String, role: WatchChoiceRole, isPrimary: Bool, isDestructive: Bool }`
- `WatchPromptState: Codable, Equatable, Sendable`:
  - `.loading`
  - `.choices(title: String, summary: String?, detailExcerpt: String?, detailTruncated: Bool, choices: [WatchActionChoice], fingerprint: WatchDialogFingerprint)`
  - `.needsTerminal(reason: String)`
  - `.unavailable(reason: String)`
- `WatchActionItem: Identifiable, Codable, Equatable, Sendable`:
  - `{ id: WatchAgentID, sessionToken: String?, kind: WatchActionKind, displayTitle: String, hostName: String, workspaceSubtitle: String?, harnessLabel: String, waitingSince: Date, summaryText: String, promptState: WatchPromptState, canSendPrompt: Bool, isProcessing: Bool }`
- `WatchAgentSummary: Identifiable, Codable, Equatable, Sendable`:
  - `{ id: WatchAgentID, sessionToken: String?, status: WatchAgentStatus, displayTitle: String, hostName: String, workspaceSubtitle: String?, harnessLabel: String, isPinned: Bool, isUnread: Bool, lastMessagePreview: String?, canStop: Bool, canSendPrompt: Bool }`
- `WatchHostHealth: Codable, Equatable, Sendable`:
  - `{ totalHosts: Int, connectedHosts: Int, connectingHosts: Int, failedHosts: Int }`
- `WatchSnapshot: Codable, Equatable, Sendable`:
  - `version: Int`
  - `senderBootID: UUID` (generated once per iOS process launch)
  - `sequence: UInt64` (strictly monotonic per iOS process launch)
  - `generatedAt: Date` (when snapshot content was built)
  - `confirmedAt: Date` (when iOS last confirmed live state, updated on refresh even when content is unchanged so quiet connected sessions do not falsely appear stale)
  - `hostHealth: WatchHostHealth`
  - `attentionCount: Int`
  - `counts: Counts` (`blocked: Int`, `error: Int`, `working: Int`, `done: Int`, `idle: Int`)
  - `actionItems: [WatchActionItem]`
  - `agents: [WatchAgentSummary]`
  - `usage: UsageWidgetSnapshot?`

### UTF-8 Byte-Bounded Encoding & Terminal Fallback (`WatchSnapshotCodec`)
Every snapshot (pushed OR embedded inside `WatchCommandResponse`) passes through `WatchSnapshotCodec.fitWithinBudget(_:maxBytes: 48_000)` before encoding. All string truncation operates on **UTF-8 byte length** (splitting on valid Unicode scalar/grapheme boundaries so CJK/emoji never overflow or split mid-character):
- Field UTF-8 caps: `paneID <= 256 B`, `displayTitle <= 120 B`, `hostName <= 64 B`, `workspaceSubtitle <= 80 B`, `harnessLabel <= 40 B`, `summaryText <= 180 B`, `promptTitle <= 120 B`, `summary <= 180 B`, `detailExcerpt <= 320 B` (setting `detailTruncated = true` whenever truncated so Watch warns the user to open iPhone for the full command), `choice.label <= 80 B`, `choice.compactLabel <= 48 B`, `lastMessagePreview <= 160 B`, `reason <= 160 B`, max 6 choices per item.
- Progressive trimming ladder until encoded JSON `<= 48_000` bytes:
  1. Cap `agents` to 30 (attention-priority order, pinned first within tier) and `actionItems` to 15.
  2. Rebuild `usage` with empty `days: []` arrays on every `UsageWidgetSnapshot.Program` (`days` is `let`, so construct fresh `Program` values keeping `today`, `last7Days`, `last30Days`, and `limits`).
  3. Cap `agents` to 15, clear `lastMessagePreview`, and cap `actionItems` to 8.
  4. Drop `usage` (`nil`).
  5. Degrade `.choices` items whose `detailExcerpt` must be removed to `.needsTerminal(reason: "Prompt too large for Watch. Open on iPhone.")` (never leave `.choices` active with a stripped `detailExcerpt`, preventing blind approvals!).
  6. **Terminal fallback**: emit counts-only snapshot (`hostHealth`, `attentionCount`, `counts`, `actionItems: []`, `agents: []`, `usage: nil`), which is guaranteed `< 512` bytes.

### Complication-Safe Projection & Signature (`WatchComplicationSignature`)
- `WatchSnapshot.forComplicationTransfer()` returns a stripped copy with `detailExcerpt = nil` (degrading `.choices` to `.unavailable` since complications never render approval buttons) and `lastMessagePreview = nil` so sensitive terminal excerpts never traverse the complication `userInfo` queue.
- `WatchComplicationSignature: Equatable, Sendable` hashes only complication-visible fields per widget kind:
  - `needsYou`: `(attentionCount, counts.blocked, counts.error, counts.done, topTwoActionTitles)`
  - `agents`: `(counts, hostHealth.connectedHosts)`
  - `usage`: `(usage?.allHostsTodaySummary)`
  - `usageLimits`: `(highestPressureActiveWindowID, usedPercent, resetsAt)`
- Both `WatchBridge` (for `transferCurrentComplicationUserInfo`) and `WatchAppStore` (for per-kind `WidgetCenter.shared.reloadTimelines(ofKind:)`) gate on `WatchComplicationSignature` so routine non-complication updates never storm WidgetKit.

### Monotonic Ordering (`WatchSnapshot.isNewer(than:)`)
- If `incoming.senderBootID == current.senderBootID`: accept strictly when `incoming.sequence > current.sequence`.
- If `incoming.senderBootID != current.senderBootID` (iPhone app restarted): accept when `incoming.confirmedAt >= current.confirmedAt` (and `incoming.generatedAt >= current.generatedAt` or `confirmedAt > current.confirmedAt`).
- Drops stale out-of-order deliveries across `applicationContext`, `userInfo`, `sendMessageData`, and `WatchCommandResponse`.

### Command / Response Envelope
- `WatchCommandRequest`: `{ version: Int = 1, kind: String = "command", requestID: UUID, command: WatchCommand }`
- `WatchCommand`:
  - `.refresh(enrichAgentID: WatchAgentID?)`
  - `.performChoice(agentID: WatchAgentID, sessionToken: String?, choiceID: String, fingerprint: WatchDialogFingerprint)`
  - `.sendPrompt(agentID: WatchAgentID, sessionToken: String?, text: String)`
  - `.stopAgent(agentID: WatchAgentID, sessionToken: String?)`
  - `.dismissActionItem(agentID: WatchAgentID)`
- `WatchCommandResponse`: `{ version: Int = 1, requestID: UUID, outcome: WatchCommandOutcome, message: String?, snapshot: WatchSnapshot? }` (where `snapshot`, when non-nil, is pre-trimmed via `WatchSnapshotCodec.fitWithinBudget` so the full response stays strictly `<= 65_536` bytes).
- `WatchCommandOutcome`:
  - `.ok`
  - `.sentUncertain` (prompt submitted with unknown outcome OR `AgentStopOutcome.keysSent`; Watch shows warning and blocks duplicate re-tap until a fresh snapshot confirms)
  - `.stagedInComposer` (refused inline and staged on iPhone; Watch displays refusal reason)
  - `.promptChanged` (dialog changed, session rotated, or agent became `.blocked` before `.sendPrompt`; response includes refreshed snapshot)
  - `.deviceLocked` (iPhone is locked before first unlock, `hostStore.isCatalogUnavailable`; Watch shows `"Unlock iPhone"`)
  - `.hostUnreachable` (host failed to wake/connect within 6s budget)
  - `.failed` (specific redacted user-facing message)

## 4. iPhone Relay (`Sources/Heeler/Watch/`)

### Protocol Seam & Eager Cold-Launch Activation
- Define `WatchConnectivityTransport: Sendable` with strictly `Data`-based methods and `@Sendable` callbacks (never leaking non-`Sendable` `[String: Any]` or non-`@Sendable` `replyHandler` across actor isolation):
  - `activate()`, `isSupported`, `isPaired`, `isWatchAppInstalled`, `isReachable`, `remainingComplicationUserInfoTransfers`
  - `updateApplicationContextData(_ data: Data) throws`
  - `transferComplicationData(_ data: Data)`
  - `sendLiveSnapshotData(_ data: Data)`
  - `setHandlers(onReachabilityChange: ..., onCommandData: @escaping @Sendable (Data, @escaping @Sendable (Data) -> Void) -> Void)`
- Production `LiveWatchConnectivityTransport` (`WCSessionDelegate`) wraps `(Data) -> Void` in a single-fire lock-guarded `@unchecked Sendable` reply box (same pattern as `UncheckedSendable` in `AgentNotificationCenterDelegate.swift:103`) guaranteeing `replyHandler` is called exactly once on every path (including decode failure or deallocation).
- **Cold-launch fix**: `PushRegistrationDelegate.application(_:willFinishLaunchingWithOptions:)` creates and activates `LiveWatchConnectivityTransport.shared` immediately on every launch (skipped only when `DemoScreenshotMode.isEnabled`) and wires its incoming command handler lazily to `self.appModel.watchBridge.handleIncomingCommandData(_:reply:)`. Thus an evicted/background `WCSession` wake always has an active delegate even when no SwiftUI `WindowGroup` scene mounts.

### `WatchBridge` (`@MainActor`)
- Owned by `HeelerAppModel`, injected with `WatchConnectivityTransport`, `BackgroundExecutionGranting` (wrapping `UIApplication.shared.beginBackgroundTask`), and store closures.
- **Observed stores**:
  - `console.agents`, `console.actionQueue.items`, `console.hostStatuses`, `console.pins.revision`, `console.unread` revision, `hostStore.hosts`, `AgentUsageWidgetPublisher.onPublish` (new optional callback on `AgentUsageWidgetPublisher`), and `AgentListMessagePreference` (`console.show-last-message`).
- **Watch-only Usage background refresh**:
  - Update `HeelerAppModel.scheduleUsageRefresh()` so background `AgentUsageBackgroundRefresh` stays scheduled whenever either an iOS Usage widget is installed OR `watchBridge.isWatchAppInstalled` is true.
- **Snapshot publishing**:
  - Pure builder `WatchSnapshotBuilder.build(...)`:
    - Runs `CoordinatorSecretRedactor.redact(_:)` on `summaryText`, `summary`, `detailExcerpt`, `lastMessagePreview`, and error `message`.
    - Honors `console.show-last-message`: omits `lastMessagePreview` and `.done` fallback message previews when disabled.
    - Filters blocked prompt choices through `CoordinatorSafetyGate.allowedBlockedPromptChoices` (`!choice.isPersistentOrModeSwitch && (choice.projectAllowRules?.isEmpty ?? true)`).
    - Populates `sessionToken` from each agent's `agentSession` / `terminalID` (matching `CoordinatorHandleRegistry.liveAgent`).
  - Coalesces updates with a 350 ms debounce task and increments monotonic `sequence` whenever semantic content changes (or updates `confirmedAt` on explicit `.refresh`).
  - Sends via `updateApplicationContextData` whenever paired & Watch app installed.
  - Sends via `sendLiveSnapshotData` when `isReachable == true`.
  - **Complication budget discipline (`transferComplicationData`)**: Only triggers when `remainingComplicationUserInfoTransfers > 0` AND a high-priority attention transition occurred (`attentionCount` crossed `0 <-> >0`, `counts.blocked + counts.error` increased, or `counts.done` increased while `blocked == 0`), never on noisy `working`-only flips or routine `usage` ticks. Throttled to at most once per 60 seconds unless `counts.blocked` strictly increased. Sends `snapshot.forComplicationTransfer()` (stripped of `detailExcerpt` and `lastMessagePreview`).
- **Command handling, validation, idempotency, & headless wake lifecycle**:
  - Decode & validate `WatchCommandRequest` (`<= 65_536` B, `version == 1`, `paneID <= 256` B, `choiceID <= 64` ASCII B, `sendPrompt.text <= 4_096` UTF-8 B with zero C0/C1 control chars except `\n` and `\t`).
  - **Idempotency cache**: Maintain an in-memory bounded cache (`maxEntries = 32`, `ttl = 300s`) mapping `requestID -> WatchCommandResponse`. If a repeated `requestID` arrives, immediately replay the cached response without re-executing! (Note: while a `requestID` is currently in flight, reject/coalesce duplicate arrivals rather than double-executing.)
  - **Background task & headless teardown**: Acquire a `BackgroundExecutionGranting` task for the duration of the command. After running `protectedDataDidBecomeAvailable()`, if `hostStore.isCatalogUnavailable`, immediately return `.deviceLocked` ("Unlock iPhone"). Otherwise ensure `if !appModel.isStarted { appModel.start() }`. On completion + snapshot flush, if `UIApplication.shared.applicationState == .background`, invoke `activity.didEnterBackground()` so sockets suspend cleanly instead of leaking.
  - **Host existence guard (anti-wake-amplification)**: For any command targeting `hostID`, check `hostStore.hosts.contains(where: { $0.id == hostID })` BEFORE calling `console.reactivate()` or polling. Unknown `hostID` immediately returns `.failed("Host not found.")`.
  - **Bounded wake**: If `!console.isHostReadyForInput(hostID)` (or for `.refresh(nil)`, no host connected yet), call `console.reactivate()` and poll every 100 ms up to **6 seconds**. If still not ready on a targeted command, return `.hostUnreachable`.
  - **Command execution**:
    - `.performChoice(agentID, sessionToken, choiceID, fingerprint)`:
      1. Verify live `agent` exists in `console.agents`, `agent.agent.status == .blocked`, and `sessionToken` matches live session token (mismatch -> `.promptChanged` + fresh snapshot).
      2. If `actionQueue.item(for: agentID)` is unenriched, run `await console.actionQueue.enrich(agentID: agentID, force: true)` (3s bounded screen read).
      3. Synchronously on `@MainActor` (zero suspension between compare, lookup, and dispatch): verify `item.prompt` carries a `DialogFingerprint` matching `fingerprint`, filter `item.inlineChoices` through `CoordinatorSafetyGate.allowedBlockedPromptChoices`, find exact `choiceID` match, and call `await console.actionQueue.performChoice(choice, for: agentID)`.
      4. If `performChoice` returns `false`: if live `agent.agent.status != .blocked`, or `actionQueue.item(for: agentID)`'s updated fingerprint no longer matches `fingerprint`, or `item.execution == .failed(BlockedCardStore.changedMessage)`, return `.promptChanged` + fresh snapshot; otherwise return `.failed` with redacted execution error + fresh snapshot.
    - `.sendPrompt(agentID, sessionToken, text)`:
      1. Verify live `agent` exists in `console.agents`, `sessionToken` matches, and `agent.agent.status != .blocked && agent.agent.status != .unknown` (otherwise fail closed with `.promptChanged` + fresh snapshot; never stage or send).
      2. Add a `submitWithheld: Bool = true` parameter to `ConsoleStore.deliverAgentPrompt(_:to:allowTerminalRoute:submitWithheld:)` (default `true` so existing iOS/Coordinator callers are unchanged). `WatchBridge` calls `console.deliverAgentPrompt(text, to: agentID, allowTerminalRoute: true, submitWithheld: false)` so a Watch prompt NEVER submits an unrelated iPhone `withheldTicket`, and never calls `waitForAgent` on a missing pane.
      3. Map `.sent` -> `.ok`, `.sentUncertain` -> `.sentUncertain`, `.stagedInComposer(_, reason)` -> `.stagedInComposer(message: redact(reason))`.
    - `.stopAgent(agentID, sessionToken)`:
      1. Verify live `agent` exists in `console.agents` and `sessionToken` matches (mismatch -> `.promptChanged` + fresh snapshot).
      2. Call `await console.stopAgent(agentID)`: map `.stopped` -> `.ok`, `.keysSent` -> `.sentUncertain`, `.blockedRequiresPromptAnswer` -> `.promptChanged`, all other cases -> `.failed` with clear copy.
    - `.dismissActionItem(agentID)`:
      1. Verify `actionQueue.item(for: agentID)` exists (or agent exists); call `console.dismissActionQueueItem(agentID)` and return `.ok` + fresh snapshot.
    - `.refresh(enrichAgentID)`:
      1. Wake hosts if needed (6s cap), optionally `await console.actionQueue.enrich(agentID: id, force: true)` (3s cap) if `id` is a live blocked agent, update `confirmedAt = now`, and return `.ok` + fresh snapshot.
  - **Worst-case per-command time budget**:
    - `.refresh`: <= 6s wake + 3s enrich = 9s.
    - `.performChoice`: <= 6s wake + 3s enrich + 3s live re-read + 1.5s step confirm = 13.5s.
    - `.sendPrompt`: <= 6s wake + single checked send (~3s) = 9s.
    - `.stopAgent`: <= 6s wake + 3s interrupt window = 9s.
    - Watch-side RPC timeout: **18 seconds** (clears spinner, shows `"Outcome unknown - syncing..."` on transport error after send rather than `"Failed"`, and retains the same `requestID` if the user explicitly retries).

## 5. Watch App (`Sources/HeelerWatch/`)

### Startup, Background Drain & Storage
- `HeelerWatchApp.init()` eagerly initializes `WatchAppStore` and activates `WatchSessionClient` (`WCSession.default`).
- `HeelerWatchApp.body` attaches `.backgroundTask(.watchConnectivity)` on the `WindowGroup`, awaiting `WatchSessionClient.drainPendingContent(timeout: .seconds(8))` after persisting received snapshots to `WatchSnapshotStore` and reloading affected WidgetKit timelines.
- `WatchSnapshotStore` writes `watch-snapshot.json` into `AppIdentity.watchAppGroup` (`group.com.samuelreed.kevin.watch.shared`) using `[.atomic, .completeFileProtectionUntilFirstUserAuthentication]` and `isExcludedFromBackup = true`.
- `WatchAppStore` enforces `incoming.isNewer(than: current)` across all four receive paths (`applicationContext`, `userInfo`, live `sendMessageData`, and `WatchCommandResponse`) and reloads only the WidgetKit kinds whose `WatchComplicationSignature` changed.

### Navigation & Views
Horizontal `TabView` with three top-level `NavigationStack` pages (landing on **Needs You** when `attentionCount > 0`, else **Agents**):
1. **Needs You (`WatchActionQueueView` -> `WatchActionDetailView`)**:
   - Connection/staleness pill when `!isPhoneReachable` or `now - confirmedAt > 5 min` (using `confirmedAt`, not `generatedAt`).
   - Empty state: green checkmark, `"All clear"`, active working count, and Refresh button.
   - Blocked item detail: auto-refreshes/enriches on appear if `.loading`; shows prompt title, host/workspace, detail excerpt (with explicit `"Truncated - open on iPhone for full command"` notice when `detailTruncated == true`), and only safe `WatchActionChoice` buttons (never a freeform prompt field on blocked items).
   - Done item detail: shows summary/preview, **Dismiss** button, and **Reply** (`TextField` / Watch dictation -> `.sendPrompt`).
   - On `.sentUncertain` or post-send transport error: disables the button for that `agentID` until a newer snapshot arrives, displaying `"Outcome unknown - check on iPhone"`.
2. **Agents (`WatchAgentsView` -> `WatchAgentDetailView`)**:
   - Compact cross-host list sorted by attention priority (blocked, error, working, done, idle; pinned first within tier), Catppuccin Mocha status dot, title, workspace/host, pin/unread indicators.
   - Detail: status badge, host/workspace, harness label, optional `lastMessagePreview`, **Open Triage** (when blocked), **Stop** (when working & `canStop`), **Send Prompt** (when non-blocked & `canSendPrompt`).
3. **Usage (`WatchUsageView`)**:
   - Reads `snapshot?.usage` via `UsageWidgetScope` and `UsageWidgetText` (`Sources/HeelerUsageCore`): All Hosts Today & 7-Day cost/tokens plus per-host active Claude Code / Codex / Antigravity rate-limit progress bars and reset countdowns.

## 6. Watch Face Complications (`Sources/HeelerWatchWidgets/`) & Smart Stack Live Activity

### Watch Complications (`HeelerWatchWidgetsBundle`)
All four complications read `WatchSnapshotStore` (`AppIdentity.watchAppGroup`), apply `.privacySensitive()` to all identifying text, titles, host names, spend figures, and percentages, NEVER render `detailExcerpt` or `lastMessagePreview`, and schedule a **30-minute staleness timeline entry** so complications degrade to a muted stale state instead of showing `"All clear"` indefinitely when budget or connectivity lapses:
1. **`WatchNeedsYouWidget`** (`AppIdentity.qualified("watch.needs-you")`): Circular, Corner, Inline, Rectangular.
2. **`WatchAgentsWidget`** (`AppIdentity.qualified("watch.agents")`): Circular, Corner, Inline, Rectangular.
3. **`WatchUsageWidget`** (`AppIdentity.qualified("watch.usage")`): Circular, Corner, Inline, Rectangular (today's cost/tokens via `UsageWidgetScope` + `UsageWidgetText`).
4. **`WatchUsageLimitsWidget`** (`AppIdentity.qualified("watch.usage-limits")`): Circular, Corner, Inline, Rectangular (highest-pressure active non-expired window via `UsageLimitsPick.highestPressureAcrossHosts(snapshot:now:)`, with minute/hour countdown timeline entries plus staleness degradation).

### Smart Stack Live Activity (`Sources/HeelerWidgets/AgentLiveActivityWidget.swift`)
- Add `.supplementalActivityFamilies([.small])` to `ActivityConfiguration(for: AgentActivityAttributes.self)`.
- In `AgentActivityLockScreenContainer`, branch on `@Environment(\.activityFamily)`:
  - `.small`: render `AgentActivitySmallView` using always-dark `.island` colors (Mocha), compact 2-3 line layout (~65 pt height budget, no 28 pt `denseMinimumHeight` `Link` wrappers), `.privacySensitive()` on agent/host text, driven by pure `AgentActivitySmallPresentation` (unit-tested in `HeelerTests`).
  - Default (`.medium`): preserve existing `AgentActivityLockScreenView` unchanged.

## 7. Release, Purity, Localization, & Privacy Tooling
- `scripts/verify-appstore-ipa.sh`: walk top-level `Payload/*.app`, `Watch/*.app`, and all nested `PlugIns/*.appex` for `CoreLocation` linkage, `NSLocation*` keys, and `location` background mode.
- `scripts/check-asc-version-train.py`: verify `CFBundleShortVersionString` and `CFBundleVersion` lockstep across `Payload/*.app`, `PlugIns/*.appex`, `Watch/*.app`, and `Watch/*.app/PlugIns/*.appex`.
- `scripts/check-localizations.py`: add `"HeelerWatch"` and `"HeelerWatchWidgets"` to `CATALOG_TARGETS`.
- `scripts/release-signing.py` & `docs/guides/kevin-release.md`: add per-target App Group mapping (`group.com.samuelreed.kevin.watch.shared` for `HeelerWatch` and `HeelerWatchWidgets`) and document the two new bundle IDs and watch App Group.
- `PRIVACY.md`: disclose paired Apple Watch `WatchConnectivity` state transfer (redacted previews, respecting `Show last message`) and watch-side App Group caching (`completeFileProtectionUntilFirstUserAuthentication`, excluded from backup).

## 8. 3-Stage File-Disjoint Parallel Track Decomposition

To eliminate merge conflicts on `project.yml`, `Heeler.xcodeproj`, `AppIdentity.swift`, `HeelerUsageCore`, and `AgentStatusPalette.swift`:

- **Stage 1 - Foundation & Target Skeleton (1 worker, prerequisite):**
  - Owns: `project.yml`, `Heeler.xcodeproj`, `Sources/HeelerNotificationCore/AppIdentity.swift`, `Sources/HeelerUsageCore/*`, `Sources/HeelerWidgets/Usage/UsageWidgetViews.swift` (extracting `UsageWidgetText`/`UsageLimitsPick` only), `Sources/HeelerWatchCore/*`, `Sources/Heeler/Console/AgentStatusPalette.swift`, `Tests/HeelerTests/AppIdentityTests.swift`, `Tests/HeelerTests/WatchSnapshotTests.swift`, plus minimal compiling `@main` stubs in `Sources/HeelerWatch/` and `Sources/HeelerWatchWidgets/` and their entitlements/Info.plists.
  - Gate: `xcodegen generate`, both `Heeler` (iOS Simulator) and `HeelerWatch` (watchOS Simulator) build green, `WatchSnapshotTests` + `AppIdentityTests` pass.
- **Stage 2 - 4 File-Disjoint Parallel Tracks (no `project.yml` / `.xcodeproj` / `.xcstrings` edits):**
  - **Track A (iPhone Watch Relay):** `Sources/Heeler/Watch/*`, `Sources/Heeler/Notifications/PushRegistrationStore.swift`, `Sources/Heeler/HeelerAppModel.swift`, `Sources/Heeler/Console/ConsoleStore.swift` (`submitWithheld: Bool = true` param only), `Sources/Heeler/Usage/AgentUsageWidgetPublisher.swift`, `Tests/HeelerTests/WatchBridgeTests.swift`.
  - **Track B (watchOS Companion App):** `Sources/HeelerWatch/*`.
  - **Track C (watchOS Complications):** `Sources/HeelerWatchWidgets/*`.
  - **Track D (Smart Stack `.small` + Release/Purity Tooling):** `Sources/HeelerWidgets/AgentLiveActivityWidget.swift`, `Tests/HeelerTests/AgentLiveActivitySmallFamilyTests.swift`, `scripts/verify-appstore-ipa.sh`, `scripts/check-asc-version-train.py`, `scripts/check-localizations.py`, `scripts/release-signing.py`, `docs/guides/kevin-release.md`, `PRIVACY.md`.
- **Stage 3 - Integration & Verification (coordinator / 1 worker):**
  - Merge Tracks A-D, run `xcodegen generate` to register all Stage 2 Swift files in `Heeler.xcodeproj`, verify clean `git status` after build (proving `Localizable.xcstrings` is not dirtied), and run all verification gates.

## 9. Verification Gates
1. `xcodegen generate` produces a clean `Heeler.xcodeproj`.
2. `python3 scripts/check-test-target-membership.py` passes.
3. `python3 scripts/check-public-hygiene.py --staged` (and unstaged) passes with `HITS: 0` (zero em-dashes, zero local home paths).
4. `xcodebuild -project Heeler.xcodeproj -scheme Heeler -configuration Debug -destination 'generic/platform=iOS Simulator' build` succeeds and produces embedded `Watch/KevinWatch.app/PlugIns/KevinWatchWidgets.appex` inside the built product.
5. `xcodebuild -project Heeler.xcodeproj -scheme HeelerWatch -configuration Debug -destination 'generic/platform=watchOS Simulator' build` succeeds.
6. Release/AppStore generic build & bundle validation: build `Heeler` (`Release` or `AppStore`, `generic/platform=iOS`, `CODE_SIGNING_ALLOWED=NO` in CI/local non-signed verification or `make archive` when signed), run `scripts/verify-appstore-ipa.sh` against the built `.app`, and verify `Watch/KevinWatch.app/Info.plist` (`WKApplication == true`, `WKCompanionAppBundleIdentifier == com.samuelreed.kevin`, `CFBundleShortVersionString`/`CFBundleVersion` match `Kevin.app`) and `Watch/KevinWatch.app/PlugIns/KevinWatchWidgets.appex/Info.plist` version lockstep + `PrivacyInfo.xcprivacy` presence + clean `git status` on `Localizable.xcstrings`.
7. Unit tests on iOS Simulator (`make test-app` / focused suites): `AppIdentityTests`, `WatchSnapshotTests` (including 15 max-length CJK items payload bound + terminal counts-only fallback + `WatchDialogFingerprint.matches` + monotonic sequencing), `WatchBridgeTests` (cold launch, locked device, idempotent `requestID` replay, `.promptChanged`, blocked `.sendPrompt` rejection, no `withheldTicket` hijack, `AgentStopOutcome.keysSent`, complication budget gating, secret redaction), `AgentLiveActivitySmallFamilyTests`, plus `make test-tools`.
