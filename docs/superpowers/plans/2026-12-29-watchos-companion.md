# Kevin watchOS Companion App & Face Complications Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Execute via `thebees` parallel worktree workers (`.worktrees/<track>`) following the staged `## Tracks` block below. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build and embed the watchOS 11+ companion app (`HeelerWatch`), Watch face complications (`HeelerWatchWidgets`), iPhone `WatchConnectivity` relay (`WatchBridge`), watchOS Smart Stack `.small` Live Activity, and release/purity tooling into `Kevin.app`.

**Architecture:** Three-stage file-disjoint delivery: Stage 1 lands shared cores (`HeelerWatchCore`, watchOS-clean `HeelerUsageCore`), XcodeGen targets (`project.yml` + `Heeler.xcodeproj`), and compiling Watch stubs; Stage 2 fans out 4 strictly file-disjoint parallel tracks (iPhone Relay, Watch App, Watch Complications, Smart Stack + Tooling); Stage 3 integrates, regenerates `Heeler.xcodeproj`, and runs all iOS + watchOS + AppStore + test verification gates.

**Tech Stack:** Swift 6 (`SWIFT_STRICT_CONCURRENCY: complete`), SwiftUI, WatchConnectivity, WidgetKit, ActivityKit, XcodeGen 2.45.4, Swift Testing (`Testing` / `XCTest`).

**Spec:** `docs/superpowers/specs/2026-12-29-watchos-companion-design.md`

## Global Constraints

- Deployment targets: iOS 18.0+, watchOS 11.0+.
- Swift 6 strict concurrency (`SWIFT_STRICT_CONCURRENCY: complete`); no force unwraps or `try!` outside tests.
- Zero `UIKit` imports or `UIColor(dynamicProvider:)` in `Sources/HeelerWatchCore/` or watchOS compilation paths of `Sources/HeelerUsageCore/`.
- `Sources/HeelerWatchCore/AgentStatusRGB.swift` holds ONLY 24-bit RGB hex constants (no `WatchAgentStatus` reference) so `HeelerWidgets` compiles it standalone.
- Exact version lockstep across all targets in `project.yml`: `MARKETING_VERSION: "1.0.4"`, `CURRENT_PROJECT_VERSION: "43"`.
- Watch App Group `group.com.samuelreed.kevin.watch.shared` is strictly separate from iOS `group.com.samuelreed.kevin.shared`; SSH/Notification/Overlay secrets never leave iOS.
- Zero em-dashes (`\u2014`) and zero local home path literals anywhere (`python3 scripts/check-public-hygiene.py`).

## Review Focus

- **Complication projection rollback:** A fast `transferCurrentComplicationUserInfo` stripped projection (`isComplicationProjection == true`) arriving before full `applicationContext` at the same `(senderBootID, sequence)` must NOT block the full snapshot from replacing it (pinned in Task 1 `WatchSnapshotTests`).
- **CJK/emoji UTF-8 payload overflow:** 15 max-length 4-byte CJK/emoji blocked items must trim cleanly under 48,000 bytes without splitting UTF-8 code points, degrading stripped-excerpt `.choices` to `.needsTerminal` and falling back to `< 512` B counts-only if needed (pinned in Task 1 `WatchSnapshotTests`).
- **Headless background & keepalive coexistence:** Watch commands waking iOS from `.suspended` or cold launch must suspend sockets afterward; Watch commands arriving during `isHoldingExtendedBackground == true` or foreground->background transition must preserve keepalive or run deferred `didEnterBackground()` (pinned in Task 2 `WatchBridgeTests`).
- **OpenCode focus/command swap & blocked prompt race:** `.performChoice` requires exact 3-field `WatchDialogFingerprint` equality in both `WatchBridge` and `ActionQueueStore.performChoice(..., requireExactFingerprint: true)` (with second tap succeeding after `.promptChanged` refresh); `.sendPrompt` fails closed if the agent enters `.blocked` before or during startup wait or if `withheldTicket != nil` (pinned in Task 2 `WatchBridgeTests`).
- **AppStore bundle purity across nested Watch targets:** `verify-appstore-ipa.sh` and `check-asc-version-train.py` must inspect `Watch/*.app` and `Watch/*.app/PlugIns/*.appex`, confirming zero `CoreLocation`, version lockstep, `WKApplication: true`, icon presence, and `PrivacyInfo.xcprivacy` (pinned in Task 5 & Stage 3).

## Tracks

- **Stage 1 (`stage1-foundation`):** Task 1. Owns `project.yml`, `Heeler.xcodeproj`, `Sources/HeelerNotificationCore/AppIdentity.swift`, `Sources/HeelerUsageCore/*`, `Sources/HeelerWidgets/Usage/UsageWidgetViews.swift` (extraction only), `Sources/HeelerWatchCore/*`, `Sources/Heeler/Console/AgentStatusPalette.swift`, `Sources/HeelerWatch/HeelerWatch.entitlements`, `Sources/HeelerWatch/Info.plist`, `Sources/HeelerWatch/HeelerWatchApp.swift` (stub), `Sources/HeelerWatchWidgets/HeelerWatchWidgets.entitlements`, `Sources/HeelerWatchWidgets/Info.plist`, `Sources/HeelerWatchWidgets/HeelerWatchWidgetsBundle.swift` (stub), `Tests/HeelerTests/AppIdentityTests.swift`, `Tests/HeelerTests/WatchSnapshotTests.swift`.
- **Track A (`track-a-bridge`, after: `stage1-foundation`):** Task 2. Owns `Sources/Heeler/Watch/*`, `Sources/Heeler/Notifications/PushRegistrationStore.swift`, `Sources/Heeler/HeelerAppModel.swift`, `Sources/Heeler/Support/AppActivityCoordinator.swift`, `Sources/Heeler/ActionQueue/ActionQueueStore.swift`, `Sources/Heeler/Console/ConsoleStore.swift`, `Sources/Heeler/Usage/AgentUsageWidgetPublisher.swift`, `Tests/HeelerTests/WatchBridgeTests.swift`.
- **Track B (`track-b-watch-app`, after: `stage1-foundation`):** Task 3. Owns `Sources/HeelerWatch/*` (all Swift UI/store/session files).
- **Track C (`track-c-watch-widgets`, after: `stage1-foundation`):** Task 4. Owns `Sources/HeelerWatchWidgets/*` (all complication widgets, providers, and views).
- **Track D (`track-d-live-activity-tooling`, after: `stage1-foundation`):** Task 5. Owns `Sources/HeelerWidgets/AgentLiveActivityWidget.swift`, `Tests/HeelerTests/AgentLiveActivitySmallFamilyTests.swift`, `scripts/verify-appstore-ipa.sh`, `scripts/check-asc-version-train.py`, `scripts/check-localizations.py`, `scripts/release-signing.py`, `scripts/adhoc.py`, `.github/workflows/release.yml`, `scripts/kevin-studio/mac-sign-archive.sh`, `docs/guides/kevin-release.md`, `PRIVACY.md`.
- **Stage 3 (`integration`, after: `track-a-bridge`, `track-b-watch-app`, `track-c-watch-widgets`, `track-d-live-activity-tooling`):** Task 6. Merges Tracks A-D, regenerates `Heeler.xcodeproj`, verifies clean `git status`, and runs all verification gates.

---

### Task 1: Foundation, Shared Cores, & Target Skeleton (`stage1-foundation`)

**Files:**
- Modify: `Sources/HeelerNotificationCore/AppIdentity.swift`
- Modify: `Sources/HeelerUsageCore/UsageWidgetSnapshot.swift`
- Modify: `Sources/HeelerUsageCore/AgentUsageStyle.swift`
- Create: `Sources/HeelerUsageCore/UsageWidgetText.swift`
- Modify: `Sources/HeelerWidgets/Usage/UsageWidgetViews.swift`
- Create: `Sources/HeelerWatchCore/AgentStatusRGB.swift`
- Create: `Sources/HeelerWatchCore/WatchStatusColor.swift`
- Create: `Sources/HeelerWatchCore/WatchWireTypes.swift`
- Create: `Sources/HeelerWatchCore/WatchSnapshotCodec.swift`
- Create: `Sources/HeelerWatchCore/WatchComplicationSignature.swift`
- Create: `Sources/HeelerWatchCore/WatchSnapshotStore.swift`
- Modify: `Sources/Heeler/Console/AgentStatusPalette.swift`
- Create: `Sources/HeelerWatch/HeelerWatch.entitlements`, `Sources/HeelerWatch/Info.plist`, `Sources/HeelerWatch/HeelerWatchApp.swift` (minimal compiling `@main` stub)
- Create: `Sources/HeelerWatchWidgets/HeelerWatchWidgets.entitlements`, `Sources/HeelerWatchWidgets/Info.plist`, `Sources/HeelerWatchWidgets/HeelerWatchWidgetsBundle.swift` (minimal compiling `@main` stub)
- Modify: `project.yml` & regenerate `Heeler.xcodeproj`
- Modify: `Tests/HeelerTests/AppIdentityTests.swift`
- Create: `Tests/HeelerTests/WatchSnapshotTests.swift`

**Interfaces:**
- Produces:
  - `AppIdentity.watchBundleID`, `AppIdentity.watchAppGroup`, `WatchWidgetKinds` (`needsYou`, `agents`, `usage`, `usageLimits`)
  - `UsageWidgetText`, `UsageLimitsPick` (including `highestPressureAcrossHosts(snapshot:now:)`) in `Sources/HeelerUsageCore/UsageWidgetText.swift`
  - `AgentStatusRGB` hex constants + `WatchAgentStatus.mochaInk`/`mochaTint`
  - `WatchWireVersion = 1`, `WatchAgentID`, `WatchAgentStatus`, `WatchActionKind`, `WatchChoiceRole`, `WatchDialogFingerprint` (with `isValidHex` 64-char lowercase hex check and exact `==`), `WatchActionChoice`, `WatchPromptState`, `WatchActionItem`, `WatchAgentSummary`, `WatchHostHealth`, `WatchSnapshot` (with `senderBootID`, `sequence`, `isComplicationProjection`, `generatedAt`, `confirmedAt`, `forComplicationTransfer()`, `shouldReplace(_:)`), `WatchCommand`, `WatchCommandRequest`, `WatchCommandResponse`, `WatchCommandOutcome`, `WatchPushMessage`, `WatchWireMessage`
  - `WatchSnapshotCodec.fitWithinBudget(_:maxBytes:)` (`48_000` default), `WatchSnapshotCodec.encode(_:)`, `WatchSnapshotCodec.decodeSnapshot(_:)`, `WatchSnapshotCodec.decodeCommandRequest(_:)`, `WatchSnapshotCodec.decodeCommandResponse(_:)`
  - `WatchComplicationSignature.from(_:now:)` + per-kind signatures
  - `WatchSnapshotStore` (`read()`, `write(_:)` with `[.atomic, .completeFileProtectionUntilFirstUserAuthentication]` + `isExcludedFromBackup = true`)

- [ ] **Step 1:** Update `AppIdentity.swift`, `UsageWidgetSnapshot.swift`, `AgentUsageStyle.swift`, extract `UsageWidgetText` + `UsageLimitsPick` into `Sources/HeelerUsageCore/UsageWidgetText.swift` (removing duplicates from `UsageWidgetViews.swift`), and refactor `AgentStatusPalette.swift` to read `AgentStatusRGB`.
- [ ] **Step 2:** Implement `Sources/HeelerWatchCore/*` (`AgentStatusRGB.swift`, `WatchStatusColor.swift`, `WatchWireTypes.swift`, `WatchSnapshotCodec.swift`, `WatchComplicationSignature.swift`, `WatchSnapshotStore.swift`) matching all spec invariants (UTF-8 byte truncation, `< 512` B counts-only terminal fallback, `.needsTerminal` degradation when `detailExcerpt` is stripped, `isComplicationProjection` monotonic `shouldReplace(_:)`, `version == 1` + `<= 65_536` B envelope validation, 64-hex fingerprint validation).
- [ ] **Step 3:** Add `HeelerWatch` and `HeelerWatchWidgets` targets + `HeelerWatch` scheme + `HeelerWidgets` `AgentStatusRGB.swift` in `project.yml`, create minimal compiling Watch stubs + entitlements/Info.plists, and run `xcodegen generate`.
- [ ] **Step 4:** Add `WatchSnapshotTests.swift` (round-trip, 15 max-length 4-byte CJK items under 48 KiB, stripped-excerpt `.needsTerminal` degradation, counts-only terminal fallback, `isComplicationProjection` equal-sequence replacement, `WatchDialogFingerprint` hex validation, `WatchComplicationSignature`, `WatchSnapshotStore` round-trip, `UsageLimitsPick.highestPressureAcrossHosts` excluding `leftOut` and expired windows) and update `AppIdentityTests.swift`.
- [ ] **Step 5:** Verify `xcodebuild -project Heeler.xcodeproj -scheme Heeler -configuration Debug -destination 'generic/platform=iOS Simulator' build`, `xcodebuild -project Heeler.xcodeproj -scheme HeelerWatch -configuration Debug -destination 'generic/platform=watchOS Simulator' build`, `python3 scripts/check-test-target-membership.py`, `python3 scripts/check-public-hygiene.py`, and run `WatchSnapshotTests` + `AppIdentityTests` on iOS Simulator. Commit clean HEAD.

---

### Task 2: iPhone WatchConnectivity Relay (`track-a-bridge`)

**Files:**
- Create: `Sources/Heeler/Watch/WatchConnectivityTransport.swift`
- Create: `Sources/Heeler/Watch/WatchSnapshotBuilder.swift`
- Create: `Sources/Heeler/Watch/WatchBridge.swift`
- Modify: `Sources/Heeler/Notifications/PushRegistrationStore.swift`
- Modify: `Sources/Heeler/HeelerAppModel.swift`
- Modify: `Sources/Heeler/Support/AppActivityCoordinator.swift`
- Modify: `Sources/Heeler/ActionQueue/ActionQueueStore.swift`
- Modify: `Sources/Heeler/Console/ConsoleStore.swift`
- Modify: `Sources/Heeler/Usage/AgentUsageWidgetPublisher.swift`
- Create: `Tests/HeelerTests/WatchBridgeTests.swift`

**Interfaces:**
- Consumes: `Sources/HeelerWatchCore/*`, `CoordinatorSafetyGate.allowedBlockedPromptChoices`, `CoordinatorSecretRedactor.redact(_:)`, `AgentUsageWidgetPublisher`, `AppActivityCoordinator`, `ActionQueueStore`, `ConsoleStore`.
- Produces:
  - `WatchConnectivityTransport` (`Data`-only protocol) + `LiveWatchConnectivityTransport` (activated eagerly in `PushRegistrationDelegate.application(_:willFinishLaunchingWithOptions:)`, single-fire `@unchecked Sendable` reply box).
  - `AppActivityCoordinator.beginHeadlessActivity() -> UUID` / `endHeadlessActivity(_:)` (`isForegroundActive`, `pendingDidEnterBackground`, keepalive heartbeat preservation).
  - `ActionQueueStore.performChoice(_:for:requireExactFingerprint: Bool = false)`.
  - `ConsoleStore.deliverWatchPrompt(_:to:) async -> WatchPromptDeliveryOutcome` (re-checks `.blocked`/`.unknown` post-wait, refuses `withheldTicket != nil`, falls back to `promptAgent` when `checkedComposerSend == nil`) + `hasWatchUsageConsumer` wiring at `:5211`.
  - `AgentUsageWidgetPublisher.onPublish: (@MainActor (UsageWidgetSnapshot) -> Void)?`.
  - `WatchBridge` (`@MainActor`, owned by `HeelerAppModel`).

- [ ] **Step 1:** Implement `AppActivityCoordinator` headless activity API, `ActionQueueStore.performChoice(..., requireExactFingerprint:)`, `ConsoleStore.deliverWatchPrompt` + `hasWatchUsageConsumer`, and `AgentUsageWidgetPublisher.onPublish`.
- [ ] **Step 2:** Implement `WatchConnectivityTransport.swift`, `WatchSnapshotBuilder.swift` (redaction via `CoordinatorSecretRedactor.redact`, `console.show-last-message` preference, `CoordinatorSafetyGate.allowedBlockedPromptChoices`, 4-field `AgentSessionInfo` `sessionToken`), and `WatchBridge.swift` (350 ms debounce, unconditional `sequence` bump on emitted snapshots, high-priority complication budget trigger, `requestID` in-flight coalescing + 32-entry/5m LRU cache, `hostStore.isCatalogUnavailable` -> `.deviceLocked`, `hostStore` pre-check, 6s wake, exact 3-field `WatchDialogFingerprint ==`, `.promptChanged` detection, `AgentStopOutcome.keysSent` -> `.sentUncertain`, C0/C1 + byte validation).
- [ ] **Step 3:** Wire eager activation in `PushRegistrationDelegate.application(_:willFinishLaunchingWithOptions:)` (skipped in `DemoScreenshotMode`) and `HeelerAppModel` store observers (`console.agents`, `console.actionQueue.items`, `console.hostStatuses`, `console.pins.revision`, `console.unread`, `hostStore.hosts`, `usageWidgets.onPublish`, `scheduleUsageRefresh`).
- [ ] **Step 4:** Write comprehensive `Tests/HeelerTests/WatchBridgeTests.swift` covering cold launch, locked device, `.suspended` wake + teardown, extended-background keepalive survival, foreground->background deferral, idempotent `requestID` coalescing/replay, exact fingerprint mismatch -> `.promptChanged` + second tap succeeding, `.sendPrompt` blocked refusal pre- and post-wait, `withheldTicket != nil` refusal, Herdr TUI `promptAgent` fallback, `AgentStopOutcome.keysSent` -> `.sentUncertain`, complication budget gating, and secret redaction + `show-last-message` toggle.
- [ ] **Step 5:** Build & run `WatchBridgeTests` (regenerate temporary project check or verify compilation cleanly without committing `Heeler.xcodeproj`, since Stage 3 owns final `Heeler.xcodeproj` regeneration), run `check-public-hygiene.py`, commit clean HEAD.

---

### Task 3: watchOS Companion App (`track-b-watch-app`)

**Files:**
- Modify: `Sources/HeelerWatch/HeelerWatchApp.swift`
- Create: `Sources/HeelerWatch/WatchSessionClient.swift`
- Create: `Sources/HeelerWatch/WatchAppStore.swift`
- Create: `Sources/HeelerWatch/WatchActionQueueView.swift`
- Create: `Sources/HeelerWatch/WatchActionDetailView.swift`
- Create: `Sources/HeelerWatch/WatchAgentsView.swift`
- Create: `Sources/HeelerWatch/WatchAgentDetailView.swift`
- Create: `Sources/HeelerWatch/WatchUsageView.swift`

**Interfaces:**
- Consumes: `Sources/HeelerWatchCore/*`, `Sources/HeelerUsageCore/*`, `AppIdentity.watchAppGroup`.
- Produces: Complete SwiftUI watchOS 11+ companion app with eager `WatchSessionClient` activation, `.backgroundTask(.watchConnectivity)` 8s drain, selective `WidgetCenter.shared.reloadTimelines(ofKind:)` gated by `WatchComplicationSignature`, 25s RPC timeout with `requestID` retry preservation, and all three top-level views.

- [ ] **Step 1:** Implement `WatchSessionClient.swift` (strictly `Data`-based `WCSessionDelegate` with `sendMessageData` 25s timeout, `drainPendingContent(timeout: .seconds(8))`, and `@Sendable` callbacks) and `WatchAppStore.swift` (instant cached load from `WatchSnapshotStore`, `shouldReplace(_:)` monotonic enforcement, selective per-kind `WidgetCenter` reloads, in-flight guards, `.sentUncertain` / transport-error lock until fresh snapshot, `confirmedAt`-based >5 min staleness pill).
- [ ] **Step 2:** Implement `HeelerWatchApp.swift` (eager init activation, `.backgroundTask(.watchConnectivity)`, horizontal 3-page `TabView` landing on Needs You when `attentionCount > 0`, else Agents, auto-refresh on `.active`).
- [ ] **Step 3:** Implement `WatchActionQueueView.swift` & `WatchActionDetailView.swift` (auto-refresh on `.loading` or `.unavailable`, `detailTruncated` warning, safe `WatchActionChoice` buttons only on blocked items, Dismiss + Dictate Reply on `done` items).
- [ ] **Step 4:** Implement `WatchAgentsView.swift`, `WatchAgentDetailView.swift` (Stop when working & `canStop`, Send Prompt dictation when non-blocked & `canSendPrompt`, Open Triage when blocked), and `WatchUsageView.swift` (Today & 7-Day cost/tokens via `UsageWidgetScope` + `UsageWidgetText`, active rate-limit progress bars + reset countdowns).
- [ ] **Step 5:** Verify `xcodebuild` builds `HeelerWatch` cleanly for `generic/platform=watchOS Simulator` (using `xcodegen generate` only to test compile, reverting `Heeler.xcodeproj` before commit so Stage 3 owns final `.xcodeproj`), run `check-public-hygiene.py`, commit clean HEAD.

---

### Task 4: watchOS Face Complications (`track-c-watch-widgets`)

**Files:**
- Modify: `Sources/HeelerWatchWidgets/HeelerWatchWidgetsBundle.swift`
- Create: `Sources/HeelerWatchWidgets/WatchNeedsYouWidget.swift`
- Create: `Sources/HeelerWatchWidgets/WatchAgentsWidget.swift`
- Create: `Sources/HeelerWatchWidgets/WatchUsageWidget.swift`
- Create: `Sources/HeelerWatchWidgets/WatchUsageLimitsWidget.swift`

**Interfaces:**
- Consumes: `Sources/HeelerWatchCore/*` (`WatchSnapshotStore`, `WatchWidgetKinds`, `WatchStatusColor`), `Sources/HeelerUsageCore/*` (`UsageWidgetSnapshot`, `UsageWidgetScope`, `UsageWidgetText`, `UsageLimitsPick`).
- Produces: Complete `HeelerWatchWidgetsBundle` with 4 complications (`NeedsYou`, `Agents`, `Usage`, `UsageLimits`), each supporting `.accessoryCircular`, `.accessoryCorner`, `.accessoryInline`, `.accessoryRectangular`, `.privacySensitive()`, zero `detailExcerpt`/`lastMessagePreview` rendering, and 30-minute staleness timeline degradation.

- [ ] **Step 1:** Implement `WatchNeedsYouWidget.swift` and `WatchAgentsWidget.swift` with timeline providers emitting a live entry plus a `confirmedAt + 30 min` stale entry and full Circular/Corner/Inline/Rectangular layouts with `.privacySensitive()`.
- [ ] **Step 2:** Implement `WatchUsageWidget.swift` and `WatchUsageLimitsWidget.swift` using `UsageWidgetScope`, `UsageWidgetText`, and `UsageLimitsPick.highestPressureAcrossHosts(snapshot:now:)` with minute/hour countdown timeline steps plus 30-minute stale degradation and `.privacySensitive()`.
- [ ] **Step 3:** Wire all four widgets in `HeelerWatchWidgetsBundle.swift`.
- [ ] **Step 4:** Verify `xcodebuild` builds `HeelerWatch` (embedding `HeelerWatchWidgets`) cleanly for `generic/platform=watchOS Simulator` (revert temporary `.xcodeproj` before commit), run `check-public-hygiene.py`, commit clean HEAD.

---

### Task 5: Smart Stack `.small` Live Activity & Release/Purity Tooling (`track-d-live-activity-tooling`)

**Files:**
- Modify: `Sources/HeelerWidgets/AgentLiveActivityWidget.swift`
- Create: `Tests/HeelerTests/AgentLiveActivitySmallFamilyTests.swift`
- Modify: `scripts/verify-appstore-ipa.sh`
- Modify: `scripts/check-asc-version-train.py`
- Modify: `scripts/check-localizations.py`
- Modify: `scripts/release-signing.py`
- Modify: `scripts/adhoc.py`
- Modify: `.github/workflows/release.yml`
- Modify: `scripts/kevin-studio/mac-sign-archive.sh`
- Modify: `docs/guides/kevin-release.md`
- Modify: `PRIVACY.md`

**Interfaces:**
- Consumes: `AgentActivityAttributes`, `AgentActivityPresentation`, `AgentActivityIsland`.
- Produces: `.supplementalActivityFamilies([.small])` + always-dark `.island`-styled `AgentActivitySmallView` + testable `AgentActivitySmallPresentation`; Watch-aware purity/version/localization/signing scripts and updated privacy/release docs.

- [ ] **Step 1:** Add `.supplementalActivityFamilies([.small])`, `AgentActivitySmallPresentation`, and always-dark `.island`-styled `AgentActivitySmallView` (with `.privacySensitive()`, compact rows without 28 pt `Link` wrappers) to `Sources/HeelerWidgets/AgentLiveActivityWidget.swift`, plus unit tests in `Tests/HeelerTests/AgentLiveActivitySmallFamilyTests.swift`.
- [ ] **Step 2:** Extend `scripts/verify-appstore-ipa.sh` to scan top-level `Kevin.app`, `Watch/*.app`, and all nested `PlugIns/*.appex`; extend `scripts/check-asc-version-train.py` to check `Watch/*.app` and `Watch/*.app/PlugIns/*.appex` version lockstep.
- [ ] **Step 3:** Add `"HeelerWatch"` and `"HeelerWatchWidgets"` to `CATALOG_TARGETS` in `scripts/check-localizations.py`; add `platform` + per-target `app_group` and the two Watch targets (`PROFILE_WATCH_APP_BASE64`, `PROFILE_WATCH_WIDGETS_BASE64`) in `scripts/release-signing.py`, wire them in `.github/workflows/release.yml`, scope `scripts/adhoc.py` UDID checks to `platform == "iOS"`, and extend `scripts/kevin-studio/mac-sign-archive.sh` for nested `Watch/*.app` + `PlugIns/*.appex`.
- [ ] **Step 4:** Update `docs/guides/kevin-release.md` and `PRIVACY.md` (disclosing paired Apple Watch `WatchConnectivity` state transfer and watch App Group storage).
- [ ] **Step 5:** Run `python3 scripts/test-check-asc-version-train.py` (and `make test-tools` where applicable), `python3 scripts/check-public-hygiene.py`, verify `AgentLiveActivitySmallFamilyTests`, and commit clean HEAD.

---

### Task 6: Stage 3 Integration, Verification, & Diff Panel (`integration`)

- [ ] **Step 1:** Merge Tracks A, B, C, and D into `feat/watchos-companion` and run `xcodegen generate` to commit the complete `Heeler.xcodeproj`.
- [ ] **Step 2:** Run all 7 Spec Verification Gates (`check-test-target-membership.py`, `check-public-hygiene.py`, Debug iOS Simulator build, Debug watchOS Simulator build, `AppStore` unsigned `generic/platform=iOS` build + `verify-appstore-ipa.sh` + Watch Info.plist/icon/PrivacyInfo assertions + clean `git status` on `Localizable.xcstrings`, focused Simulator unit tests `AppIdentityTests`, `WatchSnapshotTests`, `WatchBridgeTests`, `AgentLiveActivitySmallFamilyTests`, and `make test-tools`).
- [ ] **Step 3:** Run `thebees` Phase 2 cold diff verification panel (`thebees panel spawn`), resolve any `CHANGES_NEEDED` findings in Phase 3 until `thebees verdicts` exits `0`, clean up worktrees, and retire the swarm (`thebees done`).
