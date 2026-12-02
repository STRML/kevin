import Foundation
import GhosttyTerminal
import Observation
import Testing
import UIKit

@testable import Heeler

/// The keyboard's Agent switcher: the strip of chips above the input row that
/// swaps the attached Agent without a trip back to the Console.
@Suite("Agent switcher")
struct TerminalAgentSwitcherTests {
    private static func makeAgent(
        pane: String,
        workspace: String? = nil,
        repo: String? = nil,
        name: String? = nil,
        kind: String = "claude",
        status: AgentStatus = .idle,
        host: UUID = UUID()
    ) -> ConsoleAgent {
        ConsoleAgent(
            hostID: host,
            hostName: "devbox",
            agent: Agent(
                terminalID: "term_\(pane)", kind: kind, title: "",
                status: status, workspaceID: "w", tabID: "w:t", paneID: pane,
                cwd: "/work", revision: 1, name: name),
            workspaceLabel: workspace,
            repositoryCheckout: repo.map {
                RepositoryCheckout(
                    repoKey: "/work/\($0)/.git",
                    repoName: $0,
                    repoRoot: "/work/\($0)",
                    checkoutPath: "/work/\($0)",
                    isLinkedWorktree: false)
            })
    }

    @Test func chipLabelsUseTheSharedFirstRowAndBoundLongText() {
        let project = Self.makeAgent(pane: "p1", workspace: "proj", repo: "repo")
        #expect(AgentCardPresentation(agent: project).switcherTitle == "proj")
        let fallback = Self.makeAgent(pane: "p2", repo: "repo", name: "reviewer")
        #expect(AgentCardPresentation(agent: fallback).switcherTitle == "reviewer")
        let long = Self.makeAgent(pane: "p3", workspace: String(repeating: "👨‍👩‍👧‍👦", count: 70))
        let title = AgentCardPresentation(agent: long).switcherTitle
        #expect(title.count == 48 && title.hasSuffix("…"))
        #expect(AgentCardPresentation(agent: project, layout: .init(rows: [])).switcherTitle == "claude")
    }

    /// A program name only helps when it differs, and a chip whose own title
    /// already names the Agent needs none.
    @MainActor
    @Test func chipsKeepTheirTitleWhenTheProgramCannotTellThemApart() throws {
        let suiteName = "hm-switcher-qualifiers-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let pins = PinnedAgentsStore(defaults: defaults)
        let host = UUID()
        let twins = [
            Self.makeAgent(pane: "p1", workspace: "proj", kind: "claude", host: host),
            Self.makeAgent(pane: "p2", workspace: "proj", kind: "claude", host: host),
        ]
        let sameProgram = TerminalAgentSwitcherItem.items(
            for: twins, pins: pins, layout: { _ in .heelerDefault })
        #expect(sameProgram.map(\.qualifier) == [nil, nil])

        let named = [
            Self.makeAgent(pane: "p1", workspace: "proj", name: "omp", kind: "omp", host: host),
            Self.makeAgent(pane: "p2", workspace: "proj", name: "omp", kind: "pi", host: host),
        ]
        let agentFirst = AgentRowLayout(rows: [[.init(.agent)], [.init(.workspace)]])
        let namedItems = TerminalAgentSwitcherItem.items(
            for: named, pins: pins, layout: { _ in agentFirst })
        #expect(namedItems.map(\.title) == ["omp", "omp"])
        #expect(namedItems.map(\.qualifier) == [nil, nil])
    }

    /// Switcher chips inherit pin state from the same store the Console list
    /// uses, so a pin made on one surface shows up on the other.
    @MainActor
    @Test func itemsReflectThePinStore() throws {
        let suiteName = "hm-switcher-pins-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let agent = Self.makeAgent(pane: "p1", workspace: "alpha", status: .blocked)
        let pins = PinnedAgentsStore(defaults: defaults)

        let unpinned = TerminalAgentSwitcherItem(agent: agent, pins: pins)
        #expect(unpinned.id == agent.id)
        #expect(unpinned.title == "alpha")
        #expect(unpinned.status == .blocked)
        #expect(!unpinned.isPinned)

        pins.togglePin(hostID: agent.hostID, paneID: agent.agent.paneID)
        let pinned = TerminalAgentSwitcherItem(agent: agent, pins: pins)
        #expect(pinned.id == agent.id)
        #expect(pinned.isPinned)
        let layout = AgentRowLayout(rows: [[.init(.agent)], [.init(.workspace)]])
        let custom = TerminalAgentSwitcherItem(agent: agent, pins: pins, layout: layout)
        #expect(custom.title == AgentCardPresentation(agent: agent, layout: layout).switcherTitle)
        #expect(custom.title == "claude" && custom.isPinned)
        #expect(custom.status == .blocked)
    }

    @MainActor
    @Test func aStatusFieldInRowOneNeverReachesAChipTitle() throws {
        let suiteName = "hm-switcher-status-title-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let pins = PinnedAgentsStore(defaults: defaults)
        let layout = AgentRowLayout(rows: [[.init(.stateText), .init(.workspace)]])
        let host = UUID()
        let idle = Self.makeAgent(pane: "p1", workspace: "alpha", status: .idle, host: host)
        let working = Self.makeAgent(pane: "p1", workspace: "alpha", status: .working, host: host)
        let before = TerminalAgentSwitcherItem(agent: idle, pins: pins, layout: layout)
        let after = TerminalAgentSwitcherItem(agent: working, pins: pins, layout: layout)
        #expect(before.title == after.title)
        #expect(before.title == "alpha")
        #expect(before.status == .idle && after.status == .working)
    }

    /// The switcher only pays off if the keyboard survives the switch: it
    /// lives on the keyboard, so dropping it would take the switcher with it.
    @MainActor
    @Test func theKeyboardHandoffIsGoodForExactlyOneScreen() {
        let host = UUID()
        let first = Self.makeAgent(pane: "p1", host: host).id
        let second = Self.makeAgent(pane: "p2", host: host).id
        let handoff = TerminalKeyboardHandoff()

        #expect(!handoff.consume(second))

        handoff.arm(for: second)
        // Only the Agent that was switched to inherits the keyboard.
        #expect(!handoff.consume(first))
        #expect(handoff.consume(second))
        #expect(!handoff.consume(second))
    }

    @MainActor
    @Test func keyboardHandoffCancellationOnlyClearsTheMatchingAgent() {
        let handoff = TerminalKeyboardHandoff()
        let first = ConsoleAgent.ID(hostID: UUID(), paneID: "w1:p1")
        let second = ConsoleAgent.ID(hostID: UUID(), paneID: "w2:p2")

        handoff.arm(for: first)
        handoff.cancel(for: second)
        #expect(handoff.consume(first))

        handoff.arm(for: second)
        handoff.cancel(for: second)
        #expect(!handoff.consume(second))
    }

    /// A Shell Terminal's identity is often unknown when the keyboard state
    /// is captured, so its handoff is unkeyed, one-shot, and cancellable.
    @MainActor
    @Test func theShellTerminalHandoffIsUnkeyedOneShotAndCancellable() {
        let handoff = TerminalKeyboardHandoff()
        #expect(!handoff.consumeShellTerminal())

        handoff.armShellTerminal()
        #expect(handoff.consumeShellTerminal())
        #expect(!handoff.consumeShellTerminal(), "spent on the first screen")

        handoff.armShellTerminal()
        handoff.cancelShellTerminal()
        #expect(!handoff.consumeShellTerminal(), "a failed creation must not raise a later open")

        // Independent of the Agent-keyed intent.
        let agent = ConsoleAgent.ID(hostID: UUID(), paneID: "w1:pA")
        handoff.arm(for: agent)
        #expect(!handoff.consumeShellTerminal())
        #expect(handoff.consume(agent))
    }

    /// The screen being left reads `isArmed` to keep first responder until
    /// the destination claims the keyboard; a stand-in for a Shell Terminal
    /// still being connected reads the Shell-specific intent.
    @MainActor
    @Test func anArmedHandoffIsVisibleUntilItIsConsumedOrCancelled() {
        let handoff = TerminalKeyboardHandoff()
        let agent = ConsoleAgent.ID(hostID: UUID(), paneID: "w1:pA")
        #expect(!handoff.isArmed)
        #expect(!handoff.isShellTerminalArmed)

        handoff.arm(for: agent)
        #expect(handoff.isArmed)
        #expect(!handoff.isShellTerminalArmed)
        _ = handoff.consume(agent)
        #expect(!handoff.isArmed)

        handoff.arm(for: agent)
        handoff.cancel(for: agent)
        #expect(!handoff.isArmed)

        handoff.armShellTerminal()
        #expect(handoff.isArmed)
        #expect(handoff.isShellTerminalArmed)
        _ = handoff.consumeShellTerminal()
        #expect(!handoff.isArmed)
        #expect(!handoff.isShellTerminalArmed)

        handoff.armShellTerminal()
        handoff.cancelShellTerminal()
        #expect(!handoff.isArmed)
    }

}

/// What the strip does under a stream of changes: build 45 force-closed with
/// "the bottom agent switcher going nuts, fps got to 1".
@MainActor
@Suite("Agent switcher under churn")
struct TerminalAgentSwitcherChurnTests {
    private typealias Throttle = TerminalAgentSwitcherUpdateThrottle

    @Test func theFirstUpdateAppliesAtOnce() {
        let throttle = Throttle()
        #expect(throttle.delay(at: .now) == .zero)
    }

    @Test func anUpdateWaitsForTheRestOfTheInterval() {
        var throttle = Throttle()
        let start = ContinuousClock.now
        throttle.didApply(at: start)
        #expect(throttle.delay(at: start + .milliseconds(100)) == Throttle.interval - .milliseconds(100))
        #expect(throttle.delay(at: start + Throttle.interval) == .zero)
        #expect(throttle.delay(at: start + .seconds(2)) == .zero)
    }

    @Test func twentyUpdatesASecondApplyAtMostFourAndTheLastOneLands() {
        var throttle = Throttle()
        let start = ContinuousClock.now
        var applied: [Int] = []
        var flushAt: Duration?
        for tick in 0..<200 {
            let now = start + .milliseconds(tick * 50)
            if let due = flushAt, now >= start + due {
                throttle.didApply(at: start + due)
                applied.append(-1)
                flushAt = nil
            }
            let delay = throttle.delay(at: now)
            if delay == .zero {
                throttle.didApply(at: now)
                applied.append(tick)
                flushAt = nil
            } else if flushAt == nil {
                flushAt = (now - start) + delay
            }
        }
        #expect(applied.count <= 41)
        #expect(applied.count >= 35)
        #expect(flushAt.map { $0 <= .seconds(10) + Throttle.interval } ?? true)
    }

    private static func ids(_ host: UUID = UUID()) -> [ConsoleAgent.ID] {
        (0..<13).map { ConsoleAgent.ID(hostID: host, paneID: "p\($0)") }
    }

    /// Every tick rotates the incoming order and moves every status and title.
    private static func items(_ ids: [ConsoleAgent.ID], tick: Int) -> [TerminalAgentSwitcherItem] {
        let statuses: [AgentStatus] = [.working, .idle, .blocked]
        return (0..<ids.count).map { offset in
            let index = (offset + tick) % ids.count
            return TerminalAgentSwitcherItem(
                id: ids[index], title: "agent \(index) step \(tick)",
                status: statuses[(index + tick) % statuses.count], isPinned: false)
        }
    }

    @Test func aReorderWaitsForTheDragAndItsDecelerationThenAppliesTheLatestBatch() async throws {
        let bar = TerminalAgentSwitcherBar(frame: CGRect(x: 0, y: 0, width: 320, height: 40))
        let scroll = try #require(bar.subviews.compactMap { $0 as? UIScrollView }.first)
        let ids = Self.ids()
        bar.scheduleUpdate(items: Self.items(ids, tick: 0), selectedID: ids[0])
        bar.scrollViewWillBeginDragging(scroll)
        bar.scheduleUpdate(items: Self.items(ids, tick: 1), selectedID: ids[0])
        try await Task.sleep(for: .milliseconds(300))
        #expect(bar.chips.map(\.id) == ids)
        bar.scrollViewDidEndDragging(scroll, willDecelerate: true)
        let last = Self.items(ids, tick: 2)
        bar.scheduleUpdate(items: last, selectedID: ids[0])
        try await Task.sleep(for: .milliseconds(300))
        #expect(bar.chips.map(\.id) == ids)
        bar.scrollViewDidEndDecelerating(scroll)
        try await Task.sleep(for: .milliseconds(300))
        #expect(bar.chips.map(\.id) == last.map(\.id))
    }

    @Test func theStripShowsTheOrderItIsGivenAndANewPaneLandsInItsHostPosition() async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let bar = TerminalAgentSwitcherBar(frame: CGRect(x: 0, y: 0, width: 402, height: 40))
        window.addSubview(bar)
        window.isHidden = false
        let ids = Self.ids()
        let all = Self.items(ids, tick: 0)
        let withoutSecond = [all[0], all[2]]
        bar.scheduleUpdate(items: withoutSecond, selectedID: ids[0])
        try await Task.sleep(for: .milliseconds(100))
        #expect(bar.chips.map(\.id) == [ids[0], ids[2]])
        bar.scheduleUpdate(items: Array(all.prefix(3)), selectedID: ids[0])
        try await Task.sleep(for: .milliseconds(500))
        #expect(bar.chips.map(\.id) == [ids[0], ids[1], ids[2]])
    }

    @Test func theStripSettlesWhenTheFeedStops() async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let bar = TerminalAgentSwitcherBar(frame: CGRect(x: 0, y: 0, width: 402, height: 40))
        window.addSubview(bar)
        window.isHidden = false
        let ids = Self.ids()
        let last = ids[12]
        bar.scheduleUpdate(items: Self.items(ids, tick: 0), selectedID: last)
        for step in 0..<10 {
            bar.frame.size.width = 402 - CGFloat(step * 25)
            bar.scheduleUpdate(items: Self.items(ids, tick: step), selectedID: last)
            try await Task.sleep(for: .milliseconds(60))
        }
        try await Task.sleep(for: .milliseconds(700))
        let settled = bar.layoutPassCount
        try await Task.sleep(for: .milliseconds(700))
        #expect(bar.layoutPassCount == settled)

        bar.frame.size.width = 150
        try await Task.sleep(for: .milliseconds(700))
        let afterResize = bar.layoutPassCount
        try await Task.sleep(for: .milliseconds(700))
        #expect(bar.layoutPassCount == afterResize)
    }

    @Test func anEmptyBatchDoesNotBuyThePopulatedOneAnEarlyApply() async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let bar = TerminalAgentSwitcherBar(frame: CGRect(x: 0, y: 0, width: 402, height: 40))
        window.addSubview(bar)
        window.isHidden = false
        let ids = Self.ids()
        bar.scheduleUpdate(items: Self.items(ids, tick: 0), selectedID: ids[0])
        try await Task.sleep(for: .milliseconds(300))
        bar.scheduleUpdate(items: [], selectedID: nil)
        try await Task.sleep(for: .milliseconds(60))
        #expect(bar.chips.isEmpty)
        bar.scheduleUpdate(items: Self.items(ids, tick: 1), selectedID: ids[0])
        try await Task.sleep(for: .milliseconds(100))
        #expect(bar.chips.isEmpty)
        try await Task.sleep(for: .milliseconds(400))
        #expect(bar.chips.count == ids.count)
    }

    @Test func aHandScrolledStripStaysWhereItWasThroughAnEmptyInventory() async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let bar = TerminalAgentSwitcherBar(frame: CGRect(x: 0, y: 0, width: 402, height: 40))
        window.addSubview(bar)
        window.isHidden = false
        let ids = Self.ids()
        bar.scheduleUpdate(items: Self.items(ids, tick: 0), selectedID: ids[0])
        try await Task.sleep(for: .milliseconds(100))
        bar.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        bar.layoutIfNeeded()
        bar.scrollByHand(to: 120)
        let handed = bar.contentOffsetX
        #expect(handed > 0)
        bar.scheduleUpdate(items: [], selectedID: ids[0])
        try await Task.sleep(for: .milliseconds(400))
        bar.layoutIfNeeded()
        bar.scheduleUpdate(items: Self.items(ids, tick: 0), selectedID: ids[0])
        try await Task.sleep(for: .milliseconds(400))
        bar.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        #expect(abs(bar.contentOffsetX - handed) < 1)
    }

    @Test func aReorderNeverSlidesAndTheStripAppliesAtMostFourUpdatesASecond() async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let bar = TerminalAgentSwitcherBar(frame: CGRect(x: 0, y: 0, width: 402, height: 40))
        window.addSubview(bar)
        window.isHidden = false
        let ids = Self.ids()
        func items(_ tick: Int) -> [TerminalAgentSwitcherItem] { Self.items(ids, tick: tick) }
        bar.scheduleUpdate(items: items(0), selectedID: ids[0])
        bar.layoutIfNeeded()
        let appliedBefore = bar.appliedUpdateCount
        let layoutsBefore = bar.layoutPassCount
        let clock = ContinuousClock()
        let start = clock.now
        var tick = 1
        while clock.now - start < .seconds(3) {
            bar.scheduleUpdate(items: items(tick), selectedID: ids[0])
            tick += 1
            try await Task.sleep(for: .milliseconds(50))
            for chip in bar.chips {
                let keys = chip.layer.animationKeys() ?? []
                #expect(!keys.contains { $0.hasPrefix("position") || $0.hasPrefix("bounds") })
            }
        }
        try await Task.sleep(for: .milliseconds(500))
        let applied = bar.appliedUpdateCount - appliedBefore
        #expect(applied <= 14)
        #expect(applied >= 3)
        #expect(bar.layoutPassCount - layoutsBefore <= applied * 3 + 10)
        #expect(bar.chips.map(\.id) == items(tick - 1).map(\.id))
        let chip = try #require(bar.chips.first { $0.id == ids[3] })
        #expect(chip.accessibilityLabel?.contains("step \(tick - 1)") == true)
    }
}
