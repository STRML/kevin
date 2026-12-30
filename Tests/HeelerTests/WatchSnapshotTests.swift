import Foundation
import Testing

@testable import Heeler

@Suite("Watch snapshot")
struct WatchSnapshotTests {
    private static let now = Date(timeIntervalSinceReferenceDate: 800_000_000.25)
    private static let hostID = UUID()
    private static let digest = String(repeating: "0af9", count: 16)
    private static let fingerprint = WatchDialogFingerprint(value: digest, requestLines: nil, ruleLines: nil)

    private static func choices(_ text: String, excerpt: String?, count: Int = 2) -> WatchPromptState {
        .choices(
            title: text, summary: text, detailExcerpt: excerpt, detailTruncated: false,
            choices: (0..<count).map { index in
                WatchActionChoice(
                    id: "choice-\(index)", label: text, compactLabel: text, role: .approve,
                    isPrimary: index == 0, isDestructive: false)
            },
            fingerprint: fingerprint)
    }

    private static func item(
        _ pane: String, text: String = "Fix the build", state: WatchPromptState? = nil
    ) -> WatchActionItem {
        WatchActionItem(
            id: WatchAgentID(hostID: hostID, paneID: pane), sessionToken: "claude|id|hook|\(pane)",
            kind: .blocked, displayTitle: text, hostName: text, workspaceSubtitle: text, harnessLabel: text,
            waitingSince: now, summaryText: text,
            promptState: state ?? choices(text, excerpt: text), canSendPrompt: false, isProcessing: false)
    }

    private static func agent(
        _ pane: String, status: WatchAgentStatus = .working, text: String = "Fix the build", pinned: Bool = false
    ) -> WatchAgentSummary {
        WatchAgentSummary(
            id: WatchAgentID(hostID: hostID, paneID: pane), sessionToken: nil, status: status,
            displayTitle: text, hostName: text, workspaceSubtitle: text, harnessLabel: text,
            isPinned: pinned, isUnread: false, lastMessagePreview: text, canStop: true, canSendPrompt: true)
    }

    private static func snapshot(
        boot: UUID = UUID(), sequence: UInt64 = 1, projection: Bool = false,
        generatedAt: Date = now, confirmedAt: Date = now,
        items: [WatchActionItem] = [], agents: [WatchAgentSummary] = [], usage: UsageWidgetSnapshot? = nil
    ) -> WatchSnapshot {
        WatchSnapshot(
            senderBootID: boot, sequence: sequence, isComplicationProjection: projection,
            generatedAt: generatedAt, confirmedAt: confirmedAt,
            hostHealth: WatchHostHealth(totalHosts: 2, connectedHosts: 1, connectingHosts: 0, failedHosts: 1),
            attentionCount: items.count,
            counts: .init(blocked: items.count, error: 0, working: agents.count, done: 0, idle: 0),
            actionItems: items, agents: agents, usage: usage)
    }

    private static func window(
        _ id: String, _ used: Double?, resetsIn: TimeInterval = 3_600, expired: Bool = false
    ) -> UsageWidgetSnapshot.Window {
        UsageWidgetSnapshot.Window(
            id: id, name: id, usedPercent: used, resetsAt: now.addingTimeInterval(resetsIn), expired: expired)
    }

    private static func limits(
        _ program: String, windows: [UsageWidgetSnapshot.Window], leftOut: UsageWidgetSnapshot.Limits.LeftOut? = nil
    ) -> UsageWidgetSnapshot.Limits {
        UsageWidgetSnapshot.Limits(
            program: program, name: program, account: nil, accountID: nil, message: nil, isLastReading: false,
            source: .program, observedAt: now, windows: windows, leftOut: leftOut)
    }

    private static func usage(
        limits: [UsageWidgetSnapshot.Limits] = [], dayCount: Int = 0, cost: Double = 2
    ) -> UsageWidgetSnapshot {
        let summary = UsageWidgetSnapshot.Summary(cost: cost, tokens: 100)
        let days = (0..<dayCount).map { UsageWidgetSnapshot.Day(date: "day-\($0)", summary: summary) }
        let program = UsageWidgetSnapshot.Program(
            program: "claude", name: "Claude Code", today: summary, last7Days: summary, last30Days: summary,
            days: days)
        return UsageWidgetSnapshot(hosts: [
            UsageWidgetSnapshot.Host(
                id: hostID, name: "studio", readAt: now, excludedReason: nil, timeZone: nil,
                programs: [program], limits: limits)
        ])
    }

    private static func size(_ snapshot: WatchSnapshot) throws -> Int {
        try JSONEncoder().encode(snapshot).count
    }

    @Test func aSnapshotSurvivesTheRoundTripExactly() throws {
        let sent = Self.snapshot(
            items: [Self.item("1")], agents: [Self.agent("2")],
            usage: Self.usage(limits: [Self.limits("claude", windows: [Self.window("fiveHour", 40)])], dayCount: 3))

        #expect(try WatchSnapshotCodec.decodeSnapshot(WatchSnapshotCodec.encode(sent)) == sent)
    }

    @Test func commandsResponsesAndPushesSurviveTheRoundTrip() throws {
        let id = WatchAgentID(hostID: Self.hostID, paneID: "%1")
        let commands: [WatchCommand] = [
            .refresh(enrichAgentID: nil), .refresh(enrichAgentID: id),
            .performChoice(agentID: id, sessionToken: nil, choiceID: "1", fingerprint: Self.fingerprint),
            .sendPrompt(agentID: id, sessionToken: "t", text: "go"), .stopAgent(agentID: id, sessionToken: "t"),
            .dismissActionItem(agentID: id, sessionToken: "tok", kind: .done),
        ]
        for command in commands {
            let request = WatchCommandRequest(requestID: UUID(), command: command)
            let data = try WatchSnapshotCodec.encode(request)
            #expect(try WatchSnapshotCodec.decodeCommandRequest(data) == request)
            #expect(try WatchSnapshotCodec.decodeMessage(data) == .command(request))
        }

        let response = WatchCommandResponse(
            requestID: UUID(), outcome: .promptChanged, message: "Changed.", snapshot: Self.snapshot())
        #expect(try WatchSnapshotCodec.decodeCommandResponse(WatchSnapshotCodec.encode(response)) == response)

        let push = WatchPushMessage(snapshot: Self.snapshot())
        let data = try WatchSnapshotCodec.encode(push)
        #expect(try WatchSnapshotCodec.decodePushMessage(data) == push)
        #expect(try WatchSnapshotCodec.decodeMessage(data) == .snapshot(push))
    }

    @Test func decodingRefusesOversizedDataOtherVersionsAndTheWrongKind() throws {
        #expect(throws: WatchSnapshotCodec.DecodeError.tooLarge) {
            try WatchSnapshotCodec.decodeSnapshot(Data(count: 65_537))
        }
        #expect(throws: WatchSnapshotCodec.DecodeError.unsupportedVersion(2)) {
            try WatchSnapshotCodec.decodeSnapshot(Data(#"{"version":2}"#.utf8))
        }
        var stale = Self.snapshot()
        stale.version = 9
        let nested = try JSONEncoder().encode(WatchPushMessage(snapshot: stale))
        #expect(throws: WatchSnapshotCodec.DecodeError.unsupportedVersion(9)) {
            try WatchSnapshotCodec.decodePushMessage(nested)
        }
        let push = try WatchSnapshotCodec.encode(WatchPushMessage(snapshot: Self.snapshot()))
        var request = WatchCommandRequest(requestID: UUID(), command: .refresh(enrichAgentID: nil))
        request.kind = .snapshot
        #expect(throws: WatchSnapshotCodec.DecodeError.unexpectedKind) {
            try WatchSnapshotCodec.decodeCommandRequest(WatchSnapshotCodec.encode(request))
        }
        #expect(throws: (any Error).self) { try WatchSnapshotCodec.decodeCommandRequest(push) }
    }

    @Test func fingerprintsAreSixtyFourLowercaseHexAndCompareEveryField() {
        let other = String(repeating: "b", count: 64)
        #expect(Self.fingerprint.isValidHex)
        #expect(WatchDialogFingerprint(value: Self.digest, requestLines: other, ruleLines: other).isValidHex)
        for bad in [
            "", String(Self.digest.dropLast()), Self.digest + "a", Self.digest.uppercased(),
            String(repeating: "g", count: 64), String(repeating: "é", count: 32),
        ] {
            #expect(!WatchDialogFingerprint(value: bad, requestLines: nil, ruleLines: nil).isValidHex)
            #expect(!WatchDialogFingerprint(value: Self.digest, requestLines: bad, ruleLines: nil).isValidHex)
            #expect(!WatchDialogFingerprint(value: Self.digest, requestLines: nil, ruleLines: bad).isValidHex)
        }
        let withLines = WatchDialogFingerprint(value: Self.digest, requestLines: other, ruleLines: nil)
        #expect(withLines != Self.fingerprint)
        #expect(withLines != WatchDialogFingerprint(value: Self.digest, requestLines: nil, ruleLines: other))
    }

    @Test func requestValidationRefusesMalformedCommands() {
        func error(_ command: WatchCommand) -> String? {
            WatchCommandRequest(requestID: UUID(), command: command).validate()
        }
        func choice(_ choiceID: String, _ fingerprint: WatchDialogFingerprint) -> String? {
            error(
                .performChoice(
                    agentID: .init(hostID: Self.hostID, paneID: "1"), sessionToken: nil, choiceID: choiceID,
                    fingerprint: fingerprint))
        }
        func prompt(_ text: String) -> String? {
            error(.sendPrompt(agentID: .init(hostID: Self.hostID, paneID: "1"), sessionToken: nil, text: text))
        }

        #expect(error(.refresh(enrichAgentID: nil)) == nil)
        #expect(
            error(.dismissActionItem(agentID: .init(hostID: Self.hostID, paneID: ""), sessionToken: nil, kind: .done))
                != nil)
        #expect(
            error(.stopAgent(agentID: .init(hostID: Self.hostID, paneID: String(repeating: "p", count: 257)), sessionToken: nil))
                != nil)
        #expect(choice("1", Self.fingerprint) == nil)
        #expect(choice("", Self.fingerprint) != nil)
        #expect(choice("é", Self.fingerprint) != nil)
        #expect(choice(String(repeating: "c", count: 65), Self.fingerprint) != nil)
        #expect(choice("1", .init(value: "abc", requestLines: nil, ruleLines: nil)) != nil)
        #expect(prompt("line one\nline\ttwo") == nil)
        #expect(prompt(String(repeating: "a", count: 4_096)) == nil)
        #expect(prompt(String(repeating: "a", count: 4_097)) != nil)
        #expect(prompt(" \n ") != nil)
        for control in ["\u{0}", "\u{1B}", "\r", "\r\n", "\u{7F}", "\u{80}", "\u{9F}"] {
            #expect(prompt("rm\(control)x") != nil, "U+\(control.unicodeScalars.map(\.value))")
        }
    }

    @Test func fifteenMaximumLengthItemsFitTheBudget() throws {
        let text = String(repeating: "𠜎", count: 400)
        let sent = Self.snapshot(
            items: (0..<15).map { Self.item("\($0)", text: text, state: Self.choices(text, excerpt: text, count: 9)) },
            agents: (0..<60).map { Self.agent("a\($0)", text: text) })

        let fitted = WatchSnapshotCodec.fitWithinBudget(sent)

        #expect(try Self.size(fitted) <= 48_000)
        #expect(WatchSnapshotCodec.fitWithinBudget(fitted) == fitted)
        #expect(fitted.counts == sent.counts)
        let first = try #require(fitted.actionItems.first)
        #expect(first.displayTitle.utf8.count == 120)
        #expect(first.displayTitle.allSatisfy { $0 == "𠜎" })
        guard case .choices(_, _, let excerpt, let detailTruncated, let choices, _) = first.promptState else {
            Issue.record("Expected choices, got \(first.promptState)")
            return
        }
        #expect(excerpt?.utf8.count == 320)
        #expect(detailTruncated)
        #expect(choices.count == 6)
    }

    @Test func truncationKeepsWholeCharacters() {
        #expect(WatchSnapshotCodec.truncated("abc", maxBytes: 3) == "abc")
        #expect(WatchSnapshotCodec.truncated("ab€", maxBytes: 4) == "ab")
        #expect(WatchSnapshotCodec.truncated("a👩‍👩‍👧b", maxBytes: 10) == "a")
    }

    @Test func anOverBudgetPromptLosesItsButtonsWithItsExcerpt() throws {
        let text = String(repeating: "x", count: 320)
        let sent = Self.snapshot(items: [
            Self.item("1", text: text), Self.item("2", text: text, state: Self.choices("Continue?", excerpt: nil)),
        ])
        let capped = WatchSnapshotCodec.fitWithinBudget(sent)

        let withoutButtons = WatchSnapshotCodec.fitWithinBudget(sent, maxBytes: try Self.size(capped) - 1)

        let states = withoutButtons.actionItems.map(\.promptState)
        #expect(states.first == .needsTerminal(reason: "Prompt too large for Watch. Open on iPhone."))
        #expect(states.last == capped.actionItems.last?.promptState)
    }

    @Test func anExcerptThatTruncatesToNothingLosesItsButtons() {
        let excerpt = "a" + String(repeating: "\u{301}", count: 400)

        let fitted = WatchSnapshotCodec.fitWithinBudget(
            Self.snapshot(items: [Self.item("1", state: Self.choices("Run?", excerpt: excerpt))]))

        #expect(
            fitted.actionItems.first?.promptState
                == .needsTerminal(reason: "Prompt too large for Watch. Open on iPhone."))
    }

    @Test func theLadderDropsUsageDaysBeforeUsageItself() throws {
        let sent = Self.snapshot(usage: Self.usage(dayCount: 30))

        let fitted = WatchSnapshotCodec.fitWithinBudget(sent, maxBytes: try Self.size(sent) - 1)

        let program = try #require(fitted.usage?.hosts.first?.programs.first)
        #expect(program.days.isEmpty)
        #expect(program.today == sent.usage?.hosts.first?.programs.first?.today)
    }

    @Test func trimmingKeepsTheAgentsThatNeedAttention() throws {
        let agents =
            (0..<40).map { Self.agent("\($0)", status: .idle) }
            + [Self.agent("pinned", status: .idle, pinned: true), Self.agent("blocked", status: .blocked)]

        let sent = Self.snapshot(agents: agents)

        let fitted = WatchSnapshotCodec.fitWithinBudget(sent, maxBytes: try Self.size(sent) - 1)

        #expect(fitted.agents.prefix(2).map(\.id.paneID) == ["blocked", "pinned"])
        #expect(fitted.agents.count == 30)
    }

    @Test func theLastStepIsCountsOnlyAndSmall() throws {
        let sent = Self.snapshot(
            sequence: .max, items: (0..<15).map { Self.item("\($0)") }, agents: [Self.agent("a")],
            usage: Self.usage(cost: .infinity))

        let fitted = WatchSnapshotCodec.fitWithinBudget(sent, maxBytes: 1)

        #expect(fitted.actionItems.isEmpty)
        #expect(fitted.agents.isEmpty)
        #expect(fitted.usage == nil)
        #expect(fitted.counts == sent.counts)
        #expect(fitted.attentionCount == 15)
        #expect(try Self.size(fitted) < 512)
    }

    @Test func anOversizedPaneIDDropsItsEntryRatherThanShorteningIt() {
        let long = String(repeating: "p", count: 257)

        let fitted = WatchSnapshotCodec.fitWithinBudget(
            Self.snapshot(items: [Self.item(long), Self.item("1")], agents: [Self.agent(long)]))

        #expect(fitted.actionItems.map(\.id.paneID) == ["1"])
        #expect(fitted.agents.isEmpty)
        #expect(fitted.actionItems.first?.sessionToken == "claude|id|hook|1")
    }

    @Test func theComplicationCopyCarriesNoAnswerablePromptOrMessageText() {
        let sent = Self.snapshot(items: [Self.item("1")], agents: [Self.agent("2")])

        let copy = sent.forComplicationTransfer()

        #expect(copy.isComplicationProjection)
        #expect(copy.actionItems.first?.promptState == .unavailable(reason: ""))
        #expect(copy.actionItems.first?.summaryText == "")
        #expect(copy.agents.first?.lastMessagePreview == nil)
        #expect(copy.sequence == sent.sequence)
    }

    @Test func oversizedSessionTokensAreCanonicallyHashedWithoutDroppingAgents() throws {
        let hugeToken = String(repeating: "x", count: 4_000)
        var items: [WatchActionItem] = []
        var agents: [WatchAgentSummary] = []
        for index in 0..<25 {
            var item = Self.item("p\(index)")
            item.sessionToken = "\(hugeToken)-\(index)"
            items.append(item)
            var agent = Self.agent("p\(index)")
            agent.sessionToken = "\(hugeToken)-\(index)"
            agents.append(agent)
        }

        let fitted = WatchSnapshotCodec.fitWithinBudget(Self.snapshot(items: items, agents: agents))
        let encoded = try WatchSnapshotCodec.encode(fitted)

        #expect(encoded.count <= WatchSnapshotCodec.maxSnapshotBytes)
        #expect(!fitted.agents.isEmpty)
        #expect(!fitted.actionItems.isEmpty)
        let firstToken = try #require(fitted.agents.first?.sessionToken)
        #expect(firstToken.utf8.count == 64)
        #expect(firstToken == WatchSnapshotCodec.canonicalSessionToken("\(hugeToken)-0"))
    }

    @Test func withinOneLaunchTheSequenceAndTheFullCopyWin() {
        let boot = UUID()
        let full = Self.snapshot(boot: boot, sequence: 5)
        let projection = Self.snapshot(boot: boot, sequence: 5, projection: true)

        #expect(full.shouldReplace(nil))
        #expect(full.shouldReplace(projection))
        #expect(!projection.shouldReplace(full))
        #expect(!full.shouldReplace(full))
        #expect(!Self.snapshot(boot: boot, sequence: 4).shouldReplace(projection))
        #expect(!Self.snapshot(boot: boot, sequence: 4, projection: true).shouldReplace(full))
        #expect(Self.snapshot(boot: boot, sequence: 6, projection: true).shouldReplace(full))
    }

    @Test func acrossLaunchesTheLaterConfirmationWins() {
        let current = Self.snapshot(sequence: 900)
        let later = Self.now.addingTimeInterval(1)
        let earlier = Self.now.addingTimeInterval(-1)

        #expect(Self.snapshot(confirmedAt: later).shouldReplace(current))
        #expect(!Self.snapshot(confirmedAt: earlier).shouldReplace(current))
        #expect(Self.snapshot().shouldReplace(current))
        #expect(Self.snapshot(generatedAt: later).shouldReplace(current))
        #expect(!Self.snapshot(generatedAt: earlier).shouldReplace(current))
        #expect(!Self.snapshot(projection: true).shouldReplace(current))
    }

    @Test func signaturesChangeOnlyWithWhatAComplicationDraws() {
        var snapshot = Self.snapshot(items: [Self.item("1")], agents: [Self.agent("2")], usage: Self.usage())
        let before = WatchComplicationSignature.from(snapshot, now: Self.now)

        snapshot.agents = []
        #expect(WatchComplicationSignature.from(snapshot, now: Self.now).changedKinds(since: before).isEmpty)

        snapshot.actionItems[0].displayTitle = "Another"
        snapshot.usage = Self.usage(
            limits: [Self.limits("claude", windows: [Self.window("fiveHour", 40)])], cost: 3)
        #expect(
            WatchComplicationSignature.from(snapshot, now: Self.now).changedKinds(since: before)
                == [WatchWidgetKinds.needsYou, WatchWidgetKinds.usage, WatchWidgetKinds.usageLimits])
        #expect(before.changedKinds(since: nil).count == 4)
    }

    @Test func thePressureReadingSkipsEndedWindowsAndProgramsLeftOut() {
        let usage = Self.usage(limits: [
            Self.limits("claude", windows: [
                Self.window("ended", 100, resetsIn: -1), Self.window("flagged", 99, expired: true),
                Self.window("unknown", nil), Self.window("weekly", 60),
            ]),
            Self.limits("codex", windows: [Self.window("primary", 95)], leftOut: .limitsOff),
            Self.limits("agy", windows: [Self.window("daily", 30)]),
        ])

        let reading = UsageLimitsPick.highestPressureAcrossHosts(snapshot: usage, now: Self.now)

        #expect(reading?.window.id == "weekly")
        #expect(reading?.limits.program == "claude")
        #expect(reading?.host.id == Self.hostID)
        #expect(
            UsageLimitsPick.highestPressureAcrossHosts(snapshot: usage, now: Self.now.addingTimeInterval(7_200))
                == nil)
    }

    @Test func theStoreReturnsWhatItWrote() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = WatchSnapshotStore(containerURL: folder)
        #expect(store.read() == nil)

        let snapshot = Self.snapshot(items: [Self.item("1")])
        store.write(snapshot)

        #expect(store.read() == snapshot)
        let file = folder.appendingPathComponent("watch-snapshot.json")
        #expect(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    }
}
