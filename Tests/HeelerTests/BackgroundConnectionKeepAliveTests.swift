import Foundation
import Testing
import UIKit

@testable import Heeler

@MainActor
@Suite("Background connection keepalive and queue processing")
struct BackgroundConnectionKeepAliveTests {

    private func makeDefaults() throws -> (UserDefaults, () -> Void) {
        let suite = "kevin-bg-keepalive-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        return (defaults, { defaults.removePersistentDomain(forName: suite) })
    }

    // MARK: - Settings & presentation

    @Test func settingsDefaultAndClampUnlimitedWhenSwitchingToLiveActivity() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }

        let supported = BackgroundKeepAliveSettings(defaults: defaults, supportsLiveActivity: true)
        #expect(supported.mode == .location)
        #expect(supported.duration == .thirtyMinutes)

        supported.duration = .unlimited
        #expect(supported.mode == .location)
        #expect(supported.duration == .unlimited)

        // Switching to Live Activity clamps `.unlimited` to a finite progress window.
        supported.mode = .liveActivity
        #expect(supported.duration == .thirtyMinutes)

        let reloaded = BackgroundKeepAliveSettings(defaults: defaults, supportsLiveActivity: true)
        #expect(reloaded.mode == .liveActivity)
        #expect(reloaded.duration == .thirtyMinutes)

        let unsupported = BackgroundKeepAliveSettings(defaults: defaults, supportsLiveActivity: false)
        #expect(unsupported.mode == .off)
    }

    @Test func statusPresentationFormatsCountsUrgentSessionAndCountdown() {
        let blocked = BackgroundKeepAliveStatus(
            connectedHostCount: 1,
            primaryHostName: "mac-studio",
            workingCount: 2,
            blockedCount: 1,
            doneCount: 0,
            urgentSessionTitle: "racing.rush.sr")
        let blockedCopy = blocked.presentation(remainingSeconds: 1_440)
        #expect(blockedCopy.title == "1 needs you · 2 working")
        #expect(blockedCopy.subtitle == "racing.rush.sr · 24m left")

        let multiBlocked = BackgroundKeepAliveStatus(
            connectedHostCount: 1,
            primaryHostName: "mac-studio",
            workingCount: 1,
            blockedCount: 3,
            doneCount: 0,
            attentionSessionTitles: ["Kevin Fixes", "muesli-ios", "mlx-serve", "Kevin Fixes"])
        let multiCopy = multiBlocked.presentation(remainingSeconds: 900)
        #expect(multiCopy.title == "3 need you · 1 working")
        #expect(multiCopy.subtitle == "Kevin Fixes, muesli-ios +1 more · 15m left")

        let twoBlockedNoCountdown = BackgroundKeepAliveStatus(
            connectedHostCount: 1,
            primaryHostName: "mac-studio",
            workingCount: 0,
            blockedCount: 2,
            doneCount: 0,
            attentionSessionTitles: ["Kevin Fixes", "muesli-ios"])
        let twoCopy = twoBlockedNoCountdown.presentation(remainingSeconds: nil)
        #expect(twoCopy.title == "2 need you")
        #expect(twoCopy.subtitle == "Kevin Fixes, muesli-ios")

        let idleConnected = BackgroundKeepAliveStatus(
            connectedHostCount: 2,
            primaryHostName: "mac-studio",
            workingCount: 0,
            blockedCount: 0,
            doneCount: 0,
            urgentSessionTitle: nil)
        let idleCopy = idleConnected.presentation(remainingSeconds: 600)
        #expect(idleCopy.title == "Connected · 2 Hosts")
        #expect(idleCopy.subtitle == "10m left · Stop to disconnect")
    }

    // MARK: - AppActivityCoordinator extended keepalive lifecycle

    @Test func coordinatorHoldsConnectionWhileKeepAliveActiveAndSuspendsOnUserDismiss() async throws {
        let granter = MockBackgroundGranter()
        let keepAlive = MockKeepAliveDriver(acceptsBackground: true)
        let coordinator = AppActivityCoordinator(gracePeriod: .milliseconds(20), granter: granter)
        coordinator.backgroundKeepAlive = keepAlive

        var observed: [AppActivityEvent] = []
        let consumer = Task {
            for await event in coordinator.events {
                observed.append(event)
                if observed.count >= 2 { break }
            }
        }

        coordinator.willResignActive()
        #expect(keepAlive.prepareCount == 1)

        coordinator.didEnterBackground()
        #expect(keepAlive.beginCount == 1)
        // Must stay `.active` well past the short grace period while keepalive holds the connection.
        try await Task.sleep(for: .milliseconds(60))
        #expect(coordinator.phase == .active)
        #expect(observed.isEmpty)

        // Simulating the user stopping/dismissing the Live Activity immediately suspends & closes sockets.
        keepAlive.triggerDisconnect()
        #expect(coordinator.phase == .suspended)
        coordinator.didFinishSuspending()

        // Returning to foreground ends keepalive cleanly and reactivates.
        coordinator.didBecomeActive()
        #expect(keepAlive.endForForegroundCount == 1)
        #expect(coordinator.phase == .active)

        await consumer.value
        #expect(observed == [.suspended, .activated])
    }

    @Test func coordinatorEndsKeepAliveOnForegroundReturnWithoutSuspending() async throws {
        let granter = MockBackgroundGranter()
        let keepAlive = MockKeepAliveDriver(acceptsBackground: true)
        let coordinator = AppActivityCoordinator(gracePeriod: .milliseconds(20), granter: granter)
        coordinator.backgroundKeepAlive = keepAlive

        coordinator.willResignActive()
        coordinator.didEnterBackground()
        try await Task.sleep(for: .milliseconds(40))
        #expect(coordinator.phase == .active)

        coordinator.didBecomeActive()
        #expect(keepAlive.endForForegroundCount == 1)
        #expect(coordinator.phase == .active)
        #expect(!coordinator.lastAbsenceMayHaveSuspended)
    }

    // MARK: - ActionQueue global processing state

    @Test func actionQueueBlocksDuplicateTapWhileWaitingOnServerAndClearsWhenServerUnblocks() async throws {
        let dialogScreen = try ScreenFixture.screen("agy-30-perm-run-command-default-120x40")
        let keyCounter = KeySendCounter()

        let agent = ConsoleAgent(
            hostID: UUID(),
            hostName: "mac",
            agent: Agent(
                terminalID: "t1",
                kind: ChatProgram.agy.rawValue,
                title: "Build",
                status: .blocked,
                workspaceID: "w1",
                tabID: "tab1",
                paneID: "pane1",
                cwd: "/Users/sam/git/oss/kevin",
                revision: 1),
            workspaceLabel: "kevin",
            repositoryCheckout: nil)

        let io = ActionQueueIO(
            readScreen: { _ in dialogScreen },
            sendKeys: { keys, _ in await keyCounter.record(keys) },
            paste: { _, _ in },
            existingBlockedCard: { _ in nil },
            existingGenericExcerpt: { _ in nil },
            recordAnswer: { _, _ in },
            isHostReadyForInput: { _ in true },
            canWriteInline: { _ in true },
            playSuccessHaptic: {})

        let store = ActionQueueStore(
            io: io,
            timing: ActionQueueStore.Timing(
                promptRefreshThrottle: .zero,
                screenReadTimeout: .seconds(2),
                stepPollInterval: .milliseconds(5),
                stepExpectationWindow: .milliseconds(50),
                postSendCheckDelay: .zero))

        store.sync(agents: [agent])
        await store.enrich(agentID: agent.id, force: true)

        let item = try #require(store.item(for: agent.id))
        let allowChoice = try #require(item.inlineChoices.first { $0.role == .approve })

        let first = await store.performChoice(allowChoice, for: agent.id)
        #expect(first)
        #expect(store.item(for: agent.id)?.isProcessing == true)

        // Switching tabs triggers `enrich(force: false)` — must keep the item processing, not re-enable.
        await store.enrich(agentID: agent.id, force: false)
        #expect(store.item(for: agent.id)?.isProcessing == true)

        // A second tap on the same item while still waiting on the server is rejected globally.
        let second = await store.performChoice(allowChoice, for: agent.id)
        #expect(!second)
        #expect(await keyCounter.calls.count == 1)

        // Once the server clears `.blocked`, the item leaves the queue cleanly.
        var workingAgent = agent
        workingAgent.agent = Agent(
            terminalID: "t1", kind: ChatProgram.agy.rawValue, title: "Build", status: .working,
            workspaceID: "w1", tabID: "tab1", paneID: "pane1", cwd: "/Users/sam/git/oss/kevin", revision: 2)
        store.sync(agents: [workingAgent])
        #expect(store.item(for: agent.id) == nil)
    }

    @Test func markExternallyAnsweredSetsGlobalProcessingState() throws {
        let agent = ConsoleAgent(
            hostID: UUID(),
            hostName: "mac",
            agent: Agent(
                terminalID: "t1",
                kind: ChatProgram.claude.rawValue,
                title: "Chat",
                status: .blocked,
                workspaceID: "w1",
                tabID: "tab1",
                paneID: "pane1",
                cwd: "/Users/sam/git/oss/kevin",
                revision: 1),
            workspaceLabel: "kevin",
            repositoryCheckout: nil)

        let store = ActionQueueStore()
        store.sync(agents: [agent])
        #expect(store.item(for: agent.id)?.isProcessing == false)

        store.markExternallyAnswered(agent.id)
        #expect(store.item(for: agent.id)?.isProcessing == true)
    }

    // MARK: - Banner pause/resume auto-dismiss

    @Test func bannerStorePausePreventsAutoDismissUntilResumed() async throws {
        let hostID = UUID()
        let store = AgentNotificationBannerStore(
            holdDuration: .milliseconds(10),
            dismissDelay: .milliseconds(40),
            presentedAgent: { nil },
            triggers: { _ in NotificationTriggerPreferences() },
            playSound: {})

        let working = ConsoleAgent(
            hostID: hostID, hostName: "mac",
            agent: Agent(.fixture(paneID: "w1:p1", status: .working, kind: "agy")),
            workspaceLabel: "Rush", repositoryCheckout: nil)
        let blocked = ConsoleAgent(
            hostID: hostID, hostName: "mac",
            agent: Agent(.fixture(paneID: "w1:p1", status: .blocked, kind: "agy")),
            workspaceLabel: "Rush", repositoryCheckout: nil)

        store.agentsDidChange([working])
        store.agentsDidChange([blocked])

        let deadline = ContinuousClock.now + .seconds(1)
        while store.banner == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(store.banner != nil)

        store.pauseAutoDismiss()
        try await Task.sleep(for: .milliseconds(80))
        #expect(store.banner != nil, "Paused banner must stay visible while user interacts")

        store.resumeAutoDismiss(after: .milliseconds(25))
        try await Task.sleep(for: .milliseconds(70))
        #expect(store.banner == nil, "Resumed banner should dismiss after the requested delay")
    }

    @Test func bannerStoreSuppressesAndDismissesWhileViewingQueue() async throws {
        let hostID = UUID()
        var soundCount = 0
        let store = AgentNotificationBannerStore(
            holdDuration: .milliseconds(10),
            dismissDelay: .seconds(5),
            presentedAgent: { nil },
            triggers: { _ in NotificationTriggerPreferences() },
            playSound: { soundCount += 1 })

        let working = ConsoleAgent(
            hostID: hostID, hostName: "mac",
            agent: Agent(.fixture(paneID: "w1:p1", status: .working, kind: "agy")),
            workspaceLabel: "Rush", repositoryCheckout: nil)
        let blocked = ConsoleAgent(
            hostID: hostID, hostName: "mac",
            agent: Agent(.fixture(paneID: "w1:p1", status: .blocked, kind: "agy")),
            workspaceLabel: "Rush", repositoryCheckout: nil)

        // While viewing the Queue page, incoming blocked alerts must neither show nor play sound.
        store.setViewingQueue(true)
        store.agentsDidChange([working])
        store.agentsDidChange([blocked])
        try await Task.sleep(for: .milliseconds(45))
        #expect(store.banner == nil)
        #expect(soundCount == 0)

        // Leaving Queue allows future alerts; entering Queue dismisses an active banner immediately.
        store.setViewingQueue(false)
        store.agentsDidChange([working])
        store.agentsDidChange([blocked])
        let deadline = ContinuousClock.now + .seconds(1)
        while store.banner == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(store.banner != nil)
        #expect(soundCount == 1)

        store.setViewingQueue(true)
        #expect(store.banner == nil)
    }

    // MARK: - Collapsible background command notices

    @Test func taskNotificationNoticeIsCollapsibleAndNormalizesPreview() {
        let multiLineCommand = "ssh studio3 'bash -s' <<'EOF'\nset -euo pipefail\ncd ~/tracks/tp4dec-r3\nEOF · Exit code 0"
        let notice = ChatNotice(
            kind: .taskNotification,
            title: "Background command finished",
            detail: multiLineCommand)
        #expect(notice.isCollapsibleDetail)
        #expect(notice.collapsedDetailSummary?.contains("\n") == false)
        #expect(notice.collapsedDetailSummary?.contains("ssh studio3") == true)

        let row = ChatRow(id: .entry(ChatEntryID("n1")), content: .notice(notice), revision: 1, topSpacing: 0)
        #expect(row.isExpandable)
        #expect(row.content.toolRowKind == .actionable)
        #expect(row.extent(in: .compact) == nil)

        let errorNotice = ChatNotice(kind: .error, title: "Error", detail: "Rate limit exceeded")
        #expect(!errorNotice.isCollapsibleDetail)
        #expect(!ChatRow(id: .entry(ChatEntryID("e1")), content: .notice(errorNotice), revision: 1, topSpacing: 0).isExpandable)

        let emptyTaskNotice = ChatNotice(kind: .taskNotification, title: "Background command finished", detail: nil)
        #expect(!emptyTaskNotice.isCollapsibleDetail)
    }

    // MARK: - Agents bottom tab bar reselection hit detection

    @Test func leadingTabHitDetectsAgentsTabByLabelAndSlot() {
        let bar = UIView(frame: CGRect(x: 0, y: 0, width: 350, height: 56))
        let agentsLabel = UILabel(frame: CGRect(x: 16, y: 34, width: 42, height: 14))
        agentsLabel.text = ConsoleTab.agents.title
        let queueLabel = UILabel(frame: CGRect(x: 92, y: 34, width: 42, height: 14))
        queueLabel.text = ConsoleTab.queue.title
        bar.addSubview(agentsLabel)
        bar.addSubview(queueLabel)

        #expect(
            ConsoleTabBarBridge.TabReselectObserver.isLeadingTabHit(
                point: CGPoint(x: 36, y: 24),
                touchView: agentsLabel,
                in: bar,
                title: ConsoleTab.agents.title,
                itemCount: 5))
        #expect(
            !ConsoleTabBarBridge.TabReselectObserver.isLeadingTabHit(
                point: CGPoint(x: 112, y: 24),
                touchView: queueLabel,
                in: bar,
                title: ConsoleTab.agents.title,
                itemCount: 5))

        // Slot fallback when no text labels exist.
        let iconBar = UIView(frame: CGRect(x: 0, y: 0, width: 300, height: 50))
        let pill = UIView(frame: CGRect(x: 25, y: 0, width: 250, height: 50))
        iconBar.addSubview(pill)
        #expect(
            ConsoleTabBarBridge.TabReselectObserver.isLeadingTabHit(
                point: CGPoint(x: 45, y: 25),
                touchView: pill,
                in: iconBar,
                title: ConsoleTab.agents.title,
                itemCount: 5))
        #expect(
            !ConsoleTabBarBridge.TabReselectObserver.isLeadingTabHit(
                point: CGPoint(x: 240, y: 25),
                touchView: pill,
                in: iconBar,
                title: ConsoleTab.agents.title,
                itemCount: 5))
    }

    @Test func continuedProcessingRegistrationAcceptsDynamicWildcardIdentifierAfterLaunch() {
        let suffix = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased()
        let identifier = "\(BackgroundConnectionKeepAliveController.continuedTaskIdentifierPrefix)\(suffix)"
        #expect(ContinuedProcessingScheduler.registerOnce(identifier: identifier) { _ in })
        // Second call for the same identifier updates the handler without re-registering with BGTaskScheduler.
        #expect(ContinuedProcessingScheduler.registerOnce(identifier: identifier) { _ in })
    }

    @Test func post89IntroShowsOnceAndPersistsDismissal() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }

        let first = BackgroundKeepAliveSettings(defaults: defaults, supportsLiveActivity: true)
        #expect(first.shouldShowPost89Intro)
        first.markPost89IntroShown()
        #expect(!first.shouldShowPost89Intro)

        let reloaded = BackgroundKeepAliveSettings(defaults: defaults, supportsLiveActivity: true)
        #expect(!reloaded.shouldShowPost89Intro)
    }
}

@MainActor
private final class MockBackgroundGranter: BackgroundExecutionGranting {
    private var nextID = 1
    func begin(onExpiration: @escaping @MainActor @Sendable () -> Void) -> BackgroundExecutionToken? {
        defer { nextID += 1 }
        return BackgroundExecutionToken(rawValue: nextID)
    }
    func end(_ token: BackgroundExecutionToken) {}
}

@MainActor
private final class MockKeepAliveDriver: BackgroundKeepAliveDriving {
    let acceptsBackground: Bool
    var prepareCount = 0
    var beginCount = 0
    var endForForegroundCount = 0
    private var disconnect: (@MainActor () -> Void)?

    init(acceptsBackground: Bool) {
        self.acceptsBackground = acceptsBackground
    }

    func prepareForBackground(onDisconnectRequested: @escaping @MainActor () -> Void) {
        prepareCount += 1
        disconnect = onDisconnectRequested
    }

    func beginInBackground(onDisconnectRequested: @escaping @MainActor () -> Void) -> Bool {
        beginCount += 1
        disconnect = onDisconnectRequested
        return acceptsBackground
    }

    func endForForeground() {
        endForForegroundCount += 1
        disconnect = nil
    }

    func triggerDisconnect() {
        let cb = disconnect
        disconnect = nil
        cb?()
    }
}

private actor KeySendCounter {
    private(set) var calls: [[String]] = []
    func record(_ keys: [String]) {
        calls.append(keys)
    }
}
