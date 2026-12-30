import CryptoKit
import Foundation

/// The only encoder and decoder of the wire types. Encoding trims a snapshot
/// to what WatchConnectivity carries; decoding refuses oversized data and
/// other wire versions before reading the body.
///
/// Identity strings (pane ids, session tokens, choice ids, fingerprints) are
/// compared exactly by the receiver, so they are never shortened.
enum WatchSnapshotCodec {
    static let maxDecodeBytes = 65_536
    static let maxSnapshotBytes = 48_000

    enum DecodeError: Error, Equatable {
        case tooLarge
        case unsupportedVersion(Int)
        case unexpectedKind
    }

    private enum FieldBytes {
        static let displayTitle = 120
        static let hostName = 64
        static let workspaceSubtitle = 80
        static let harnessLabel = 40
        static let summaryText = 180
        static let promptTitle = 120
        static let summary = 180
        static let detailExcerpt = 320
        static let choiceLabel = 80
        static let choiceCompactLabel = 48
        static let lastMessagePreview = 160
        static let reason = 160
        static let sessionToken = 128
    }

    private static let maxChoices = 6

    private struct Header: Decodable { let version: Int }

    // MARK: Encoding

    static func encode(_ snapshot: WatchSnapshot) throws -> Data {
        try JSONEncoder().encode(fitWithinBudget(snapshot))
    }

    static func encode(_ request: WatchCommandRequest) throws -> Data {
        try JSONEncoder().encode(request)
    }

    static func encode(_ response: WatchCommandResponse) throws -> Data {
        var bounded = response
        bounded.message = response.message.map { truncated($0, maxBytes: FieldBytes.reason) }
        bounded.snapshot = response.snapshot.map { fitWithinBudget($0) }
        return try JSONEncoder().encode(bounded)
    }

    static func encode(_ push: WatchPushMessage) throws -> Data {
        var bounded = push
        bounded.snapshot = fitWithinBudget(push.snapshot)
        return try JSONEncoder().encode(bounded)
    }

    // MARK: Decoding

    static func decodeSnapshot(_ data: Data) throws -> WatchSnapshot {
        try decode(WatchSnapshot.self, from: data)
    }

    /// Does not validate the request: call `validate()`, so a refusal can
    /// still answer under its `requestID`.
    static func decodeCommandRequest(_ data: Data) throws -> WatchCommandRequest {
        let request = try decode(WatchCommandRequest.self, from: data)
        guard request.kind == .command else { throw DecodeError.unexpectedKind }
        return request
    }

    static func decodeCommandResponse(_ data: Data) throws -> WatchCommandResponse {
        let response = try decode(WatchCommandResponse.self, from: data)
        if let snapshot = response.snapshot { try checkVersion(snapshot.version) }
        return response
    }

    static func decodePushMessage(_ data: Data) throws -> WatchPushMessage {
        let push = try decode(WatchPushMessage.self, from: data)
        guard push.kind == .snapshot else { throw DecodeError.unexpectedKind }
        try checkVersion(push.snapshot.version)
        return push
    }

    static func decodeMessage(_ data: Data) throws -> WatchWireMessage {
        struct Kind: Decodable { let kind: WatchMessageKind }
        switch try decode(Kind.self, from: data).kind {
        case .command: return .command(try decodeCommandRequest(data))
        case .snapshot: return .snapshot(try decodePushMessage(data))
        }
    }

    private static func decode<Value: Decodable>(_ type: Value.Type, from data: Data) throws -> Value {
        guard data.count <= maxDecodeBytes else { throw DecodeError.tooLarge }
        try checkVersion(try JSONDecoder().decode(Header.self, from: data).version)
        return try JSONDecoder().decode(type, from: data)
    }

    private static func checkVersion(_ version: Int) throws {
        guard version == WatchWireVersion else { throw DecodeError.unsupportedVersion(version) }
    }

    // MARK: Trimming

    /// Caps every text field, then drops content step by step until the JSON
    /// fits. The last step keeps only the counts.
    static func fitWithinBudget(_ snapshot: WatchSnapshot, maxBytes: Int = maxSnapshotBytes) -> WatchSnapshot {
        var fitted = capped(snapshot)
        let steps: [(inout WatchSnapshot) -> Void] = [
            { snapshot in
                snapshot.agents = Array(byAttention(snapshot.agents).prefix(30))
                snapshot.actionItems = Array(snapshot.actionItems.prefix(15))
            },
            { $0.usage = $0.usage.map(withoutDays) },
            { snapshot in
                snapshot.agents = Array(snapshot.agents.prefix(15))
                for index in snapshot.agents.indices { snapshot.agents[index].lastMessagePreview = nil }
                snapshot.actionItems = Array(snapshot.actionItems.prefix(8))
            },
            { $0.usage = nil },
            { snapshot in
                for index in snapshot.actionItems.indices {
                    snapshot.actionItems[index].promptState = withoutExcerpt(snapshot.actionItems[index].promptState)
                }
            },
            { snapshot in
                snapshot.actionItems = []
                snapshot.agents = []
            },
        ]
        for step in steps {
            if encodedSize(fitted) <= maxBytes { break }
            step(&fitted)
        }
        return fitted
    }

    /// The longest prefix of whole characters within `maxBytes` of UTF-8.
    static func truncated(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var used = 0
        var end = text.startIndex
        while end < text.endIndex {
            used += text[end].utf8.count
            if used > maxBytes { break }
            text.formIndex(after: &end)
        }
        return String(text[..<end])
    }

    /// A value JSON cannot carry, such as a non-finite cost, counts as too
    /// large, so the step that drops its field still runs.
    private static func encodedSize(_ snapshot: WatchSnapshot) -> Int {
        (try? JSONEncoder().encode(snapshot).count) ?? Int.max
    }

    /// Bounds a session token to at most 128 UTF-8 bytes by hashing longer
    /// tokens to a deterministic 64-char SHA-256 hex digest so exact equality
    /// holds without blowing the snapshot budget.
    static func canonicalSessionToken(_ token: String?) -> String? {
        guard let token else { return nil }
        guard token.utf8.count > FieldBytes.sessionToken else { return token }
        let digest = SHA256.hash(data: Data(token.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func capped(_ snapshot: WatchSnapshot) -> WatchSnapshot {
        // A pane id this long could not be answered, so its entry goes.
        func addressable(_ id: WatchAgentID) -> Bool {
            id.paneID.utf8.count <= WatchCommandRequest.maxPaneIDBytes
        }
        var copy = snapshot
        copy.actionItems = snapshot.actionItems.filter { addressable($0.id) }.map { item in
            var item = item
            item.sessionToken = canonicalSessionToken(item.sessionToken)
            item.displayTitle = truncated(item.displayTitle, maxBytes: FieldBytes.displayTitle)
            item.hostName = truncated(item.hostName, maxBytes: FieldBytes.hostName)
            item.workspaceSubtitle = item.workspaceSubtitle.map {
                truncated($0, maxBytes: FieldBytes.workspaceSubtitle)
            }
            item.harnessLabel = truncated(item.harnessLabel, maxBytes: FieldBytes.harnessLabel)
            item.summaryText = truncated(item.summaryText, maxBytes: FieldBytes.summaryText)
            item.promptState = capped(item.promptState)
            return item
        }
        copy.agents = snapshot.agents.filter { addressable($0.id) }.map { agent in
            var agent = agent
            agent.sessionToken = canonicalSessionToken(agent.sessionToken)
            agent.displayTitle = truncated(agent.displayTitle, maxBytes: FieldBytes.displayTitle)
            agent.hostName = truncated(agent.hostName, maxBytes: FieldBytes.hostName)
            agent.workspaceSubtitle = agent.workspaceSubtitle.map {
                truncated($0, maxBytes: FieldBytes.workspaceSubtitle)
            }
            agent.harnessLabel = truncated(agent.harnessLabel, maxBytes: FieldBytes.harnessLabel)
            agent.lastMessagePreview = agent.lastMessagePreview.map {
                truncated($0, maxBytes: FieldBytes.lastMessagePreview)
            }
            return agent
        }
        return copy
    }

    private static func capped(_ state: WatchPromptState) -> WatchPromptState {
        switch state {
        case .loading:
            return .loading
        case .choices(let title, let summary, let excerpt, let wasTruncated, let choices, let fingerprint):
            let shortExcerpt = excerpt.map { truncated($0, maxBytes: FieldBytes.detailExcerpt) }
            // One oversized character, such as stacked accents, leaves nothing.
            if shortExcerpt?.isEmpty == true, excerpt?.isEmpty == false { return promptTooLarge }
            return .choices(
                title: truncated(title, maxBytes: FieldBytes.promptTitle),
                summary: summary.map { truncated($0, maxBytes: FieldBytes.summary) },
                detailExcerpt: shortExcerpt,
                detailTruncated: wasTruncated || shortExcerpt != excerpt,
                choices: choices.prefix(maxChoices).map { choice in
                    var choice = choice
                    choice.label = truncated(choice.label, maxBytes: FieldBytes.choiceLabel)
                    choice.compactLabel = truncated(choice.compactLabel, maxBytes: FieldBytes.choiceCompactLabel)
                    return choice
                },
                fingerprint: fingerprint)
        case .needsTerminal(let reason):
            return .needsTerminal(reason: truncated(reason, maxBytes: FieldBytes.reason))
        case .unavailable(let reason):
            return .unavailable(reason: truncated(reason, maxBytes: FieldBytes.reason))
        }
    }

    /// A prompt cannot be approved without the lines it asks about, so losing
    /// them loses the buttons too.
    private static func withoutExcerpt(_ state: WatchPromptState) -> WatchPromptState {
        guard case .choices(_, _, .some, _, _, _) = state else { return state }
        return promptTooLarge
    }

    private static var promptTooLarge: WatchPromptState {
        .needsTerminal(reason: String(localized: "Prompt too large for Watch. Open on iPhone."))
    }

    private static func byAttention(_ agents: [WatchAgentSummary]) -> [WatchAgentSummary] {
        agents.enumerated()
            .sorted { lhs, rhs in
                (lhs.element.status.attentionRank, lhs.element.isPinned ? 0 : 1, lhs.offset)
                    < (rhs.element.status.attentionRank, rhs.element.isPinned ? 0 : 1, rhs.offset)
            }
            .map(\.element)
    }

    private static func withoutDays(_ usage: UsageWidgetSnapshot) -> UsageWidgetSnapshot {
        var copy = usage
        for index in copy.hosts.indices {
            copy.hosts[index].programs = copy.hosts[index].programs.map { program in
                UsageWidgetSnapshot.Program(
                    program: program.program, name: program.name, today: program.today,
                    last7Days: program.last7Days, last30Days: program.last30Days, days: [])
            }
        }
        return copy
    }
}
