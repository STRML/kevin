import Foundation
import Testing
import os

@testable import Heeler

@MainActor
@Suite("Action Queue")
struct ActionQueueTests {
    private static let fastTiming = ActionQueueStore.Timing(
        promptRefreshThrottle: .seconds(15),
        screenReadTimeout: .seconds(2),
        stepPollInterval: .milliseconds(5),
        stepExpectationWindow: .milliseconds(50),
        postSendCheckDelay: .milliseconds(5))

    private final class SteppingClock: @unchecked Sendable {
        private let state: OSAllocatedUnfairLock<ContinuousClock.Instant>

        init(start: ContinuousClock.Instant = ContinuousClock.now) {
            state = OSAllocatedUnfairLock(initialState: start)
        }

        func now() -> ContinuousClock.Instant {
            state.withLock { $0 }
        }

        func advance(by duration: Duration) {
            state.withLock { $0 = $0.advanced(by: duration) }
        }

        var blockedClock: BlockedCardClock {
            BlockedCardClock(
                now: { self.now() },
                sleep: { duration in
                    self.advance(by: duration)
                })
        }
    }

    private func makeDefaults() throws -> (UserDefaults, () -> Void) {
        let suite = "hm-action-queue-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        return (defaults, { defaults.removePersistentDomain(forName: suite) })
    }

    private func makeAgent(
        hostID: UUID = UUID(),
        hostName: String = "mac-studio",
        paneID: String,
        kind: String = "claude",
        title: String = "Task",
        status: AgentStatus,
        workspaceLabel: String? = "Heeler"
    ) -> ConsoleAgent {
        ConsoleAgent(
            hostID: hostID,
            hostName: hostName,
            agent: Agent(
                terminalID: "term_\(paneID)",
                kind: kind,
                title: title,
                status: status,
                workspaceID: "w1",
                tabID: "w1:t1",
                paneID: paneID,
                cwd: "/work/heeler",
                revision: 1),
            workspaceLabel: workspaceLabel,
            repositoryCheckout: nil)
    }

    private func makeIO(
        screens: [ANSIScreen],
        hostReady: Bool = true,
        canWriteInline: Bool = true,
        onRead: (@MainActor @Sendable (Int) -> Void)? = nil,
        onSendKeys: (@MainActor @Sendable ([String]) -> Void)? = nil,
        onPaste: (@MainActor @Sendable (String) -> Void)? = nil,
        onRecordAnswer: (@MainActor @Sendable (BlockedAnswerKind) -> Void)? = nil,
        onHaptic: (@MainActor @Sendable () -> Void)? = nil
    ) -> ActionQueueIO {
        let indexBox = OSAllocatedUnfairLock(initialState: 0)
        return ActionQueueIO(
            readScreen: { _ in
                let index = indexBox.withLock { current -> Int in
                    let picked = min(current, max(screens.count - 1, 0))
                    current += 1
                    return picked
                }
                onRead?(index)
                guard !screens.isEmpty else {
                    throw TransportError.cancelled
                }
                return screens[index]
            },
            sendKeys: { keys, _ in
                onSendKeys?(keys)
            },
            paste: { text, _ in
                onPaste?(text)
            },
            existingBlockedCard: { _ in nil },
            existingGenericExcerpt: { _ in nil },
            recordAnswer: { kind, _ in
                onRecordAnswer?(kind)
            },
            isHostReadyForInput: { _ in hostReady },
            canWriteInline: { _ in canWriteInline },
            playSuccessHaptic: {
                onHaptic?()
            })
    }

    // MARK: - Priority sorting, badge counts, and dismissal

    @Test func sortsBlockedOldestFirstThenErrorsNewestFirstThenUnreadDoneNewestFirst() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }

        let hostID = UUID()
        let unread = UnreadAgentsStore(defaults: defaults)
        var currentNow = Date(timeIntervalSince1970: 1_000)
        let store = ActionQueueStore(unread: unread, timing: Self.fastTiming, now: { currentNow })

        let blockedOld = makeAgent(hostID: hostID, paneID: "p-blocked-old", title: "Old Blocked", status: .blocked)
        let blockedNew = makeAgent(hostID: hostID, paneID: "p-blocked-new", title: "New Blocked", status: .blocked)
        let errorOld = makeAgent(hostID: hostID, paneID: "p-error-old", title: "Old Error", status: .error)
        let errorNew = makeAgent(hostID: hostID, paneID: "p-error-new", title: "New Error", status: .error)
        let doneOld = makeAgent(hostID: hostID, paneID: "p-done-old", title: "Old Done", status: .done)
        let doneNew = makeAgent(hostID: hostID, paneID: "p-done-new", title: "New Done", status: .done)
        let working = makeAgent(hostID: hostID, paneID: "p-working", title: "Working", status: .working)

        // First sync establishes the older blocked agent's waitingSince timestamp.
        unread.observe([blockedOld.id: .blocked])
        store.sync(agents: [blockedOld])

        // Advance time before the remaining items enter the queue.
        currentNow = Date(timeIntervalSince1970: 2_000)
        let all = [working, doneOld, errorOld, blockedNew, blockedOld, doneNew, errorNew]
        unread.observe(Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0.agent.status) }))
        store.sync(
            agents: all,
            activityDates: [
                errorOld.id: Date(timeIntervalSince1970: 1_500),
                errorNew.id: Date(timeIntervalSince1970: 1_900),
                doneOld.id: Date(timeIntervalSince1970: 1_600),
                doneNew.id: Date(timeIntervalSince1970: 1_950),
            ])

        #expect(store.items.map(\.id) == [
            blockedOld.id,
            blockedNew.id,
            errorNew.id,
            errorOld.id,
            doneNew.id,
            doneOld.id,
        ])
        #expect(store.badgeCount == 6)
        #expect(store.waitingSince[blockedOld.id] == Date(timeIntervalSince1970: 1_000))
        #expect(store.waitingSince[blockedNew.id] == Date(timeIntervalSince1970: 2_000))
    }

    @Test func dismissAndMarkReadClearDoneAndErrorWhilePreservingBlocked() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }

        let hostID = UUID()
        let unread = UnreadAgentsStore(defaults: defaults)
        let store = ActionQueueStore(unread: unread, timing: Self.fastTiming)

        let blocked = makeAgent(hostID: hostID, paneID: "p-blocked", status: .blocked)
        let errored = makeAgent(hostID: hostID, paneID: "p-error", status: .error)
        let done = makeAgent(hostID: hostID, paneID: "p-done", status: .done)

        let all = [blocked, errored, done]
        unread.observe(Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0.agent.status) }))
        store.sync(agents: all)
        #expect(store.badgeCount == 3)

        // Dismissing .done clears it immediately and decrements the badge.
        store.dismiss(done.id)
        #expect(!unread.isUnread(done.id))
        #expect(store.items.map(\.id) == [blocked.id, errored.id])
        #expect(store.badgeCount == 2)

        // Dismissing .error clears it too.
        store.dismiss(errored.id)
        #expect(store.items.map(\.id) == [blocked.id])
        #expect(store.badgeCount == 1)

        // Marking read alone does NOT clear an active .blocked prompt.
        unread.markRead(blocked.id)
        #expect(store.items.map(\.id) == [blocked.id])
        #expect(store.badgeCount == 1)

        // Explicit single-item dismiss removes .blocked from queue, badge, and bottom bar
        // while the agent's status remains .blocked, and stays hidden across repeated syncs.
        store.dismiss(blocked.id)
        #expect(store.items.isEmpty)
        #expect(store.badgeCount == 0)
        #expect(store.nextAgent(excluding: done.id) == nil)
        #expect(store.count(excluding: done.id) == 0)

        store.sync(agents: [blocked])
        #expect(store.items.isEmpty)
        #expect(store.badgeCount == 0)

        // Leaving .blocked and later becoming .blocked again re-surfaces the new prompt.
        let resumed = makeAgent(hostID: hostID, paneID: "p-blocked", status: .working)
        store.sync(agents: [resumed])
        store.sync(agents: [blocked])
        #expect(store.items.map(\.id) == [blocked.id])
        #expect(store.badgeCount == 1)

        // Dismissing while blocked also re-surfaces if a genuinely new prompt summary arrives.
        store.sync(agents: [blocked], messageSummaries: [blocked.id: "Approve bash: ls"])
        store.dismiss(blocked.id)
        #expect(store.items.isEmpty)
        store.sync(agents: [blocked], messageSummaries: [blocked.id: "Approve bash: rm -rf /tmp/x"])
        #expect(store.items.map(\.id) == [blocked.id])
        #expect(store.badgeCount == 1)
    }

    @Test func openingDoneAgentOrMarkingAllReadZerosDoneItemsImmediately() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }

        let hostID = UUID()
        let unread = UnreadAgentsStore(defaults: defaults)
        let store = ActionQueueStore(unread: unread, timing: Self.fastTiming)

        let done1 = makeAgent(hostID: hostID, paneID: "p-done-1", status: .done)
        let done2 = makeAgent(hostID: hostID, paneID: "p-done-2", status: .done)
        unread.observe([done1.id: .done, done2.id: .done])
        store.sync(agents: [done1, done2])
        #expect(store.badgeCount == 2)

        unread.opened(done1.id)
        #expect(store.items.map(\.id) == [done2.id])
        #expect(store.badgeCount == 1)

        unread.markAllRead()
        #expect(store.items.isEmpty)
        #expect(store.badgeCount == 0)
    }

    @Test func nextAgentExcludesOpenAgentAndPrefersOldestBlocked() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }

        let hostID = UUID()
        let unread = UnreadAgentsStore(defaults: defaults)
        var currentNow = Date(timeIntervalSince1970: 100)
        let store = ActionQueueStore(unread: unread, timing: Self.fastTiming, now: { currentNow })

        let blocked1 = makeAgent(hostID: hostID, paneID: "p-b1", status: .blocked)
        let blocked2 = makeAgent(hostID: hostID, paneID: "p-b2", status: .blocked)
        let done = makeAgent(hostID: hostID, paneID: "p-d1", status: .done)

        unread.observe([blocked1.id: .blocked])
        store.sync(agents: [blocked1])

        currentNow = Date(timeIntervalSince1970: 200)
        unread.observe([blocked1.id: .blocked, blocked2.id: .blocked, done.id: .done])
        store.sync(agents: [blocked1, blocked2, done])

        #expect(store.nextAgent(excluding: blocked1.id)?.id == blocked2.id)
        #expect(store.nextAgent(excluding: blocked2.id)?.id == blocked1.id)
        #expect(store.nextAgent(excluding: done.id)?.id == blocked1.id)
        #expect(store.count(excluding: blocked1.id) == 2)
        #expect(store.count(excluding: ConsoleAgent.ID(hostID: hostID, paneID: "p-other")) == 3)
    }

    @Test func filtersItemsBySelectedHosts() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }

        let hostA = UUID()
        let hostB = UUID()
        let unread = UnreadAgentsStore(defaults: defaults)
        let store = ActionQueueStore(unread: unread, timing: Self.fastTiming)

        let a = makeAgent(hostID: hostA, hostName: "alpha", paneID: "p1", status: .blocked)
        let b = makeAgent(hostID: hostB, hostName: "beta", paneID: "p2", status: .blocked)
        unread.observe([a.id: .blocked, b.id: .blocked])
        store.sync(agents: [a, b])

        #expect(store.items(filteredByHostIDs: [hostA]).map(\.id) == [a.id])
        #expect(store.items(filteredByHostIDs: [hostB]).map(\.id) == [b.id])
        #expect(store.items(filteredByHostIDs: []).count == 2)
    }

    // MARK: - Live prompt enrichment and verified inline answering

    @Test func enrichParsesLivePromptAndThrottlesRepeatedReads() async throws {
        let screen = try ScreenFixture.screen("claude-02-c1-bash-blocked")
        let clock = SteppingClock()
        var readCount = 0
        let io = makeIO(screens: [screen], onRead: { _ in readCount += 1 })
        let store = ActionQueueStore(io: io, timing: Self.fastTiming, clock: clock.blockedClock)

        let agent = makeAgent(paneID: "p-bash", kind: "claude", status: .blocked)
        store.sync(agents: [agent])

        await store.enrich(agentID: agent.id)
        #expect(readCount == 1)

        let item = try #require(store.item(for: agent.id))
        #expect(item.inlineChoices.contains(where: { $0.role == .approve }))
        #expect(item.inlineChoices.contains(where: { $0.role == .decline }))

        // Second enrich within the 15s throttle window uses cache without polling again.
        clock.advance(by: .seconds(5))
        await store.enrich(agentID: agent.id)
        #expect(readCount == 1)

        // Past the throttle window, enrich refreshes on demand.
        clock.advance(by: .seconds(12))
        await store.enrich(agentID: agent.id)
        #expect(readCount == 2)
    }

    @Test func performChoiceVerifiesLiveScreenAndSendsPlannedKeys() async throws {
        let screen = try ScreenFixture.screen("claude-02-c1-bash-blocked")
        let dialog = try #require(BlockedDialogParser.parse(screen, program: .claude).dialog)
        let approveOption = try #require(dialog.options.first(where: { $0.role == .approve }))
        let expectedPlan = try DialogActionPlanner.plan(.choose(ordinal: approveOption.ordinal), for: dialog)
        let expectedKeys = expectedPlan.steps.compactMap { step -> [String]? in
            if case .keys(let keys) = step { return keys }
            return nil
        }

        let clock = SteppingClock()
        var sentKeys: [[String]] = []
        var recordedAnswers: [BlockedAnswerKind] = []
        var hapticCount = 0

        let io = makeIO(
            screens: [screen, screen],
            onSendKeys: { sentKeys.append($0) },
            onRecordAnswer: { recordedAnswers.append($0) },
            onHaptic: { hapticCount += 1 })

        let store = ActionQueueStore(io: io, timing: Self.fastTiming, clock: clock.blockedClock)
        let agent = makeAgent(paneID: "p-bash", kind: "claude", status: .blocked)
        store.sync(agents: [agent])

        await store.enrich(agentID: agent.id)
        let item = try #require(store.item(for: agent.id))
        let approveChoice = try #require(item.inlineChoices.first(where: { $0.role == .approve }))

        let ok = await store.performChoice(approveChoice, for: agent.id)
        #expect(ok)
        #expect(sentKeys == expectedKeys)
        #expect(recordedAnswers == [.answer])
        #expect(hapticCount == 1)
        #expect(store.item(for: agent.id)?.execution == .sent(label: approveChoice.label))
    }

    @Test func performChoiceRefusesWithZeroKeysWhenLiveScreenChanged() async throws {
        let initialScreen = try ScreenFixture.screen("claude-02-c1-bash-blocked")
        let changedScreen = try ScreenFixture.screen("claude-39-c8-phone-question-titled-rule")

        let clock = SteppingClock()
        var sentKeys: [[String]] = []
        let io = makeIO(
            screens: [initialScreen, changedScreen],
            onSendKeys: { sentKeys.append($0) })

        let store = ActionQueueStore(io: io, timing: Self.fastTiming, clock: clock.blockedClock)
        let agent = makeAgent(paneID: "p-bash", kind: "claude", status: .blocked)
        store.sync(agents: [agent])

        await store.enrich(agentID: agent.id)
        let item = try #require(store.item(for: agent.id))
        let approveChoice = try #require(item.inlineChoices.first(where: { $0.role == .approve }))

        let ok = await store.performChoice(approveChoice, for: agent.id)
        #expect(!ok)
        #expect(sentKeys.isEmpty)
        #expect(store.item(for: agent.id)?.execution == .failed(BlockedCardStore.changedMessage))
    }

    @Test func performChoiceRefusesWhenCmuxViewIsScrolledAwayFromLiveRows() async throws {
        let initialScreen = try ScreenFixture.screen("claude-02-c1-bash-blocked")
        var scrolledScreen = initialScreen
        scrolledScreen.cmuxDialogRead = CmuxDialogRead(
            holder: .init(surfaceID: "pane", connectionID: UUID(), pid: 42, program: .claude, start: "birth"),
            showsLiveRows: false,
            localWrites: 0)

        let clock = SteppingClock()
        var sentKeys: [[String]] = []
        let io = makeIO(
            screens: [initialScreen, scrolledScreen],
            onSendKeys: { sentKeys.append($0) })

        let store = ActionQueueStore(io: io, timing: Self.fastTiming, clock: clock.blockedClock)
        let agent = makeAgent(paneID: "p-cmux", kind: "claude", status: .blocked)
        store.sync(agents: [agent])

        await store.enrich(agentID: agent.id)
        let item = try #require(store.item(for: agent.id))
        let approveChoice = try #require(item.inlineChoices.first(where: { $0.role == .approve }))

        let ok = await store.performChoice(approveChoice, for: agent.id)
        #expect(!ok)
        #expect(sentKeys.isEmpty)
        if case .needsTerminal = store.item(for: agent.id)?.prompt.state {
            // Expected fallback when live rows are not visible.
        } else {
            Issue.record("Expected .needsTerminal prompt state when cmuxDialogRead.showsLiveRows is false")
        }
    }

    @Test func multiSelectAgyQuestionRequiresChatOrTerminalInsteadOfInlineChips() async throws {
        let screen = try ScreenFixture.screen("agy-100-ask-question-multiselect-62x41")
        let clock = SteppingClock()
        let io = makeIO(screens: [screen])
        let store = ActionQueueStore(io: io, timing: Self.fastTiming, clock: clock.blockedClock)

        let agent = makeAgent(paneID: "p-agy-multi", kind: "agy", status: .blocked)
        store.sync(agents: [agent])

        await store.enrich(agentID: agent.id)
        let item = try #require(store.item(for: agent.id))
        #expect(item.inlineChoices.isEmpty)
        #expect(item.inlineNotice != nil)
    }

    // MARK: - Lock-screen permission actions

    @Test func lockScreenPermissionActionApprovesOnceOrDeniesAndRejectsQuestions() async throws {
        let claudePerm = try ScreenFixture.screen("claude-02-c1-bash-blocked")
        let claudeDialog = try #require(BlockedDialogParser.parse(claudePerm, program: .claude).dialog)
        let singleApprove = try #require(claudeDialog.options.first(where: { $0.role == .approve }))
        let declineOption = try #require(claudeDialog.options.first(where: { $0.role == .decline }))
        let expectedApproveKeys = try DialogActionPlanner.plan(
            .choose(ordinal: singleApprove.ordinal), for: claudeDialog
        ).steps.compactMap { step -> [String]? in
            if case .keys(let keys) = step { return keys }
            return nil
        }
        let expectedDenyKeys = try DialogActionPlanner.plan(
            .choose(ordinal: declineOption.ordinal), for: claudeDialog
        ).steps.compactMap { step -> [String]? in
            if case .keys(let keys) = step { return keys }
            return nil
        }

        // Approve sends single-use Allow once (never persistent approve).
        do {
            let clock = SteppingClock()
            var sent: [[String]] = []
            var recorded: [BlockedAnswerKind] = []
            let store = ActionQueueStore(
                io: makeIO(
                    screens: [claudePerm],
                    onSendKeys: { sent.append($0) },
                    onRecordAnswer: { recorded.append($0) }),
                timing: Self.fastTiming,
                clock: clock.blockedClock)
            let agent = makeAgent(paneID: "p-claude-perm", kind: "claude", status: .blocked)
            let ok = await store.performPermissionAction(.approve, for: agent)
            #expect(ok)
            #expect(sent == expectedApproveKeys)
            #expect(recorded == [.answer])
        }

        // Deny sends decline option.
        do {
            let clock = SteppingClock()
            var sent: [[String]] = []
            var recorded: [BlockedAnswerKind] = []
            let store = ActionQueueStore(
                io: makeIO(
                    screens: [claudePerm],
                    onSendKeys: { sent.append($0) },
                    onRecordAnswer: { recorded.append($0) }),
                timing: Self.fastTiming,
                clock: clock.blockedClock)
            let agent = makeAgent(paneID: "p-claude-perm", kind: "claude", status: .blocked)
            let ok = await store.performPermissionAction(.deny, for: agent)
            #expect(ok)
            #expect(sent == expectedDenyKeys)
            #expect(recorded == [.decline])
        }

        // Question dialog is NOT a permission dialog: must refuse with zero keys sent.
        do {
            let questionScreen = try ScreenFixture.screen("claude-39-c8-phone-question-titled-rule")
            let clock = SteppingClock()
            var sent: [[String]] = []
            let store = ActionQueueStore(
                io: makeIO(screens: [questionScreen], onSendKeys: { sent.append($0) }),
                timing: Self.fastTiming,
                clock: clock.blockedClock)
            let agent = makeAgent(paneID: "p-claude-q", kind: "claude", status: .blocked)
            let ok = await store.performPermissionAction(.approve, for: agent)
            #expect(!ok)
            #expect(sent.isEmpty)
        }
    }

    @Test func lockScreenPermissionActionSupportsAgyCommandPermission() async throws {
        let agyPerm = try ScreenFixture.screen("agy-30-perm-run-command-default-120x40")
        let agyDialog = try #require(BlockedDialogParser.parse(agyPerm, program: .agy).dialog)
        let approveOption = try #require(agyDialog.options.first(where: { $0.role == .approve }))
        let expectedKeys = try DialogActionPlanner.plan(
            .choose(ordinal: approveOption.ordinal), for: agyDialog
        ).steps.compactMap { step -> [String]? in
            if case .keys(let keys) = step { return keys }
            return nil
        }

        let clock = SteppingClock()
        var sent: [[String]] = []
        let store = ActionQueueStore(
            io: makeIO(screens: [agyPerm], onSendKeys: { sent.append($0) }),
            timing: Self.fastTiming,
            clock: clock.blockedClock)
        let agent = makeAgent(paneID: "p-agy-perm", kind: "agy", status: .blocked)

        let ok = await store.performPermissionAction(.approve, for: agent)
        #expect(ok)
        #expect(sent == expectedKeys)
    }

    // MARK: - ConsoleStore wiring and regression checks

    @Test func consoleStorePublishesActionQueueBadgeAndNextAgentFromLiveSnapshot() async throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }

        let host = Host.fixture()
        let snapshot = SessionSnapshot(
            agents: [
                .fixture(paneID: "w1:p1", status: .blocked, kind: "claude"),
                .fixture(paneID: "w1:p2", status: .done, kind: "codex"),
                .fixture(paneID: "w1:p3", status: .working, kind: "agy"),
            ],
            layouts: [],
            panes: [
                PaneInfo(agentStatus: .blocked, focused: false, paneID: "w1:p1", revision: 1, tabID: "w1:t1", terminalID: "t1", workspaceID: "w1"),
                PaneInfo(agentStatus: .done, focused: false, paneID: "w1:p2", revision: 1, tabID: "w1:t1", terminalID: "t2", workspaceID: "w1"),
                PaneInfo(agentStatus: .working, focused: false, paneID: "w1:p3", revision: 1, tabID: "w1:t1", terminalID: "t3", workspaceID: "w1"),
            ],
            protocolVersion: 17,
            tabs: [],
            version: "0.7.5-fake",
            workspaces: [.fixture(workspaceID: "w1", label: "Heeler")])

        let transport = ScriptedTransport(snapshot: snapshot)
        let unread = UnreadAgentsStore(defaults: defaults)
        let console = ConsoleStore(
            snapshotRetryDelay: .milliseconds(10),
            pins: PinnedAgentsStore(defaults: defaults),
            unread: unread
        ) { _, subscriptions in
            EventsSession(subscriptions: subscriptions, connect: { transport }, keepalive: nil)
        }
        defer { console.setHosts([]) }

        console.setHosts([host])
        await console.resume()
        let deadline = ContinuousClock.now + .seconds(2)
        while console.agents.count != 3, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(console.agents.count == 3)

        let blockedID = ConsoleAgent.ID(hostID: host.id, paneID: "w1:p1")
        let doneID = ConsoleAgent.ID(hostID: host.id, paneID: "w1:p2")

        #expect(console.actionQueueBadgeCount == 2)
        #expect(console.nextActionQueueAgent(excluding: doneID)?.id == blockedID)
        #expect(console.nextActionQueueAgent(excluding: blockedID)?.id == doneID)
        #expect(console.actionQueueCount(excluding: blockedID) == 1)

        // Dismissing the done agent leaves only the blocked agent in the queue and badge.
        console.dismissActionQueueItem(doneID)
        #expect(console.actionQueueBadgeCount == 1)
        #expect(console.nextActionQueueAgent(excluding: blockedID) == nil)
    }

    @Test func unreadIdleAgentsEnterActionQueueAndClearOnDismiss() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }

        let unread = UnreadAgentsStore(defaults: defaults)
        let now = Date(timeIntervalSince1970: 2_000)
        let finishedAt = Date(timeIntervalSince1970: 1_520)
        let store = ActionQueueStore(unread: unread, now: { now })

        let unreadIdle = makeAgent(paneID: "p-idle-unread", kind: "agy", status: .idle)
        let readIdle = makeAgent(paneID: "p-idle-read", kind: "agy", status: .idle)
        let blocked = makeAgent(paneID: "p-blocked", kind: "agy", status: .blocked)

        // Simulate working -> idle transition on unreadIdle so it holds the blue unread dot.
        unread.observe(observations: [
            unreadIdle.id: .init(status: .working),
            readIdle.id: .init(status: .idle),
            blocked.id: .init(status: .blocked),
        ])
        unread.observe(observations: [
            unreadIdle.id: .init(status: .idle, activityAt: Int64(finishedAt.timeIntervalSince1970 * 1000), hasAssistantSummary: true),
            readIdle.id: .init(status: .idle),
            blocked.id: .init(status: .blocked),
        ])

        store.sync(
            agents: [unreadIdle, readIdle, blocked],
            activityDates: [unreadIdle.id: finishedAt],
            messageSummaries: [unreadIdle.id: "Build finished cleanly"])

        #expect(store.items.map(\.id) == [blocked.id, unreadIdle.id])
        #expect(store.badgeCount == 2)
        #expect(store.item(for: unreadIdle.id)?.kind == .done)
        #expect(store.item(for: unreadIdle.id)?.waitingSince == finishedAt)
        #expect(store.item(for: readIdle.id) == nil)

        // Marking a read idle agent unread dynamically surfaces it in the queue without a new sync.
        unread.markUnread(readIdle.id)
        #expect(store.badgeCount == 3)
        #expect(store.item(for: readIdle.id)?.kind == .done)

        // Batch dismiss clears both idle/done items while preserving the active blocked prompt.
        store.dismissAllDismissable()
        #expect(store.items.map(\.id) == [blocked.id])
        #expect(store.badgeCount == 1)
    }

    /// Ratchet: `enrichVisible` must run screen reads concurrently (not serially) and
    /// default post-send delay must stay zero so Action Queue prompts detect and accept fast.
    @Test func enrichVisibleRunsConcurrentlyAndDefaultsHaveZeroPostSendSleep() async throws {
        let defaults = ActionQueueStore.Timing()
        #expect(defaults.postSendCheckDelay == .zero)
        #expect(defaults.stepPollInterval <= .milliseconds(50))

        actor ConcurrencyProbe {
            var inFlight = 0
            var maxConcurrent = 0
            func enter() {
                inFlight += 1
                maxConcurrent = max(maxConcurrent, inFlight)
            }
            func leave() { inFlight -= 1 }
        }
        let probe = ConcurrencyProbe()
        let plain = ScreenFixture.synthetic(["plain"])
        var io = ActionQueueIO.unavailable
        io.isHostReadyForInput = { _ in true }
        io.canWriteInline = { _ in true }
        io.readScreen = { _ in
            await probe.enter()
            try await Task.sleep(for: .milliseconds(60))
            await probe.leave()
            return plain
        }
        let store = ActionQueueStore(io: io)
        let agents = (1...4).map { makeAgent(paneID: "p-\($0)", kind: "claude", status: .blocked) }
        store.sync(agents: agents, activityDates: [:], messageSummaries: [:])

        let start = ContinuousClock.now
        await store.enrichVisible(ids: agents.map(\.id), force: true)
        let elapsed = ContinuousClock.now - start
        let peak = await probe.maxConcurrent

        #expect(peak >= 2, "Expected concurrent enrichment, saw max \(peak)")
        #expect(elapsed < .milliseconds(190), "Expected concurrent enrichment under 190ms, took \(elapsed)")
    }

    @Test func dismissAndCoalescedUnreadSyncRebuildItemsOnlyOnce() throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }

        let hostID = UUID()
        let unread = UnreadAgentsStore(defaults: defaults)
        let store = ActionQueueStore(unread: unread, timing: Self.fastTiming)
        let done = makeAgent(hostID: hostID, paneID: "p-done", status: .done)

        let beforeCoalesced = store.rebuildCount
        store.performWithCoalescedUnreadRebuild {
            unread.observe([done.id: .done])
            store.sync(agents: [done])
        }
        #expect(store.rebuildCount == beforeCoalesced + 1)
        #expect(store.badgeCount == 1)

        let beforeDismiss = store.rebuildCount
        store.dismiss(done.id)
        #expect(store.rebuildCount == beforeDismiss + 1)
        #expect(store.items.isEmpty)
        #expect(store.badgeCount == 0)
    }

    @Test func consoleStoreResyncsActionQueueWhenBlockedCardChangesWithoutRowChange() async throws {
        let (defaults, cleanup) = try makeDefaults()
        defer { cleanup() }

        let host = Host.fixture()
        let snapshot = SessionSnapshot(
            agents: [
                .fixture(paneID: "w1:p1", status: .blocked, kind: "claude"),
            ],
            layouts: [],
            panes: [
                PaneInfo(agentStatus: .blocked, focused: false, paneID: "w1:p1", revision: 1, tabID: "w1:t1", terminalID: "t1", workspaceID: "w1"),
            ],
            protocolVersion: 17,
            tabs: [],
            version: "0.7.5-fake",
            workspaces: [.fixture(workspaceID: "w1", label: "Heeler")])

        let transport = ScriptedTransport(snapshot: snapshot)
        let unread = UnreadAgentsStore(defaults: defaults)
        let console = ConsoleStore(
            snapshotRetryDelay: .milliseconds(10),
            pins: PinnedAgentsStore(defaults: defaults),
            unread: unread,
            makeSession: { _, subscriptions in
                EventsSession(subscriptions: subscriptions, connect: { transport }, keepalive: nil)
            },
            switcherDefaults: defaults)
        defer { console.setHosts([]) }

        let blockedID = ConsoleAgent.ID(hostID: host.id, paneID: "w1:p1")
        let screenA = ScreenFixture.synthetic([
            "\(SGR.bold)Command\(SGR.reset)", String(repeating: "─", count: 60), "Requesting permission for:", "",
            "   pwd", "", "\(SGR.bold)Run this command?\(SGR.reset)", "> 1. Yes, run command",
            "  2. No, cancel", "↑/↓ Navigate",
        ])
        let screenB = ScreenFixture.synthetic([
            "\(SGR.bold)Command\(SGR.reset)", String(repeating: "─", count: 60), "Requesting permission for:", "",
            "   ls", "", "\(SGR.bold)Run this command?\(SGR.reset)", "> 1. Yes, run command",
            "  2. No, cancel", "↑/↓ Navigate",
        ])
        let dialogA = try #require(AgyDialogParser.parse(screenA).dialog)
        let dialogB = try #require(AgyDialogParser.parse(screenB).dialog)
        let cardA = BlockedCard(dialog: dialogA, request: nil)
        let cardB = BlockedCard(dialog: dialogB, request: nil)

        var activeCard: BlockedCard? = cardA
        console.actionQueue.io.existingBlockedCard = { id in
            id == blockedID ? activeCard : nil
        }

        console.setHosts([host])
        await console.resume()
        let deadline = ContinuousClock.now + .seconds(2)
        while console.agents.count != 1, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(console.actionQueueBadgeCount == 1)
        let firstItem = try #require(console.actionQueue.item(for: blockedID))
        if case .dialog(_, _, _, _, let fingerprint, _, _, _) = firstItem.prompt.state {
            #expect(fingerprint.matches(dialogA.fingerprint))
        } else {
            Issue.record("Expected seeded dialog for card A")
        }

        // Dismiss card A; queue hides the blocked pane.
        console.dismissActionQueueItem(blockedID)
        #expect(console.actionQueueBadgeCount == 0)

        // Replace card A with card B on the same blocked pane (no row, unread, or reconnect change),
        // then trigger rebuildChatDisplayAgents via switcher order change.
        activeCard = cardB
        let nextOrder: AgentSwitcherOrder = console.switcherOrder == .recentActivity ? .workspace : .recentActivity
        console.setSwitcherOrder(nextOrder)

        #expect(console.actionQueueBadgeCount == 1)
        let secondItem = try #require(console.actionQueue.item(for: blockedID))
        if case .dialog(_, _, _, _, let fingerprint, _, _, _) = secondItem.prompt.state {
            #expect(fingerprint.matches(dialogB.fingerprint))
        } else {
            Issue.record("Expected blocked pane to re-surface with card B")
        }

        // Now exercise explicit refreshActionQueue() path: swap to card A via refreshActionQueue(),
        // dismiss A, swap back to card B via refreshActionQueue(), dismiss B, then restore A and
        // trigger gated rebuild via setSwitcherOrder — cache must not stay stale on an earlier card.
        console.dismissActionQueueItem(blockedID)
        #expect(console.actionQueueBadgeCount == 0)

        activeCard = cardA
        console.refreshActionQueue()
        #expect(console.actionQueueBadgeCount == 1)
        let refreshedA = try #require(console.actionQueue.item(for: blockedID))
        if case .dialog(_, _, _, _, let fingerprint, _, _, _) = refreshedA.prompt.state {
            #expect(fingerprint.matches(dialogA.fingerprint))
        } else {
            Issue.record("Expected card A after explicit refreshActionQueue()")
        }

        console.dismissActionQueueItem(blockedID)
        #expect(console.actionQueueBadgeCount == 0)

        activeCard = cardB
        console.setSwitcherOrder(console.switcherOrder == .recentActivity ? .workspace : .recentActivity)
        #expect(console.actionQueueBadgeCount == 1)
        let restoredB = try #require(console.actionQueue.item(for: blockedID))
        if case .dialog(_, _, _, _, let fingerprint, _, _, _) = restoredB.prompt.state {
            #expect(fingerprint.matches(dialogB.fingerprint))
        } else {
            Issue.record("Expected blocked pane to re-surface with card B after explicit refreshActionQueue() on A")
        }
    }
}
