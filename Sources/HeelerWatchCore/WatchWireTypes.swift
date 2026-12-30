import Foundation

/// What the iPhone and its Watch say to each other. Encode and decode only
/// through `WatchSnapshotCodec`, which bounds sizes and checks the version.
let WatchWireVersion = 1

enum WatchWireConstants {
    static let snapshotContextKey = "watch_snapshot_v1"
}

struct WatchAgentID: Codable, Hashable, Sendable {
    let hostID: UUID
    let paneID: String
}

enum WatchAgentStatus: String, Codable, Hashable, Sendable {
    case blocked
    case error
    case working
    case done
    case idle
    case unknown

    /// Lower asks for the user sooner.
    var attentionRank: Int {
        switch self {
        case .blocked: 0
        case .error: 1
        case .working: 2
        case .done: 3
        case .idle: 4
        case .unknown: 5
        }
    }
}

enum WatchActionKind: String, Codable, Hashable, Sendable {
    case blocked
    case error
    case done
}

/// Choices that persist a permission or switch a mode never reach the Watch,
/// so they have no role here.
enum WatchChoiceRole: String, Codable, Hashable, Sendable {
    case approve
    case trust
    case submit
    case answer
    case decline
    case cancel
    case exitProgram
    case other
}

/// The iPhone's `DialogFingerprint` on the wire. `==` compares all three
/// fields: a missing digest never matches a present one.
struct WatchDialogFingerprint: Codable, Equatable, Sendable {
    let value: String
    let requestLines: String?
    let ruleLines: String?

    /// Every digest present is 64 lowercase hex characters.
    var isValidHex: Bool {
        [value, requestLines, ruleLines].compactMap { $0 }.allSatisfy { digest in
            digest.utf8.count == 64
                && digest.utf8.allSatisfy { byte in
                    (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
                        || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte)
                }
        }
    }
}

struct WatchActionChoice: Identifiable, Codable, Equatable, Sendable {
    let id: String
    var label: String
    var compactLabel: String
    let role: WatchChoiceRole
    let isPrimary: Bool
    let isDestructive: Bool
}

enum WatchPromptState: Codable, Equatable, Sendable {
    case loading
    case choices(
        title: String, summary: String?, detailExcerpt: String?, detailTruncated: Bool,
        choices: [WatchActionChoice], fingerprint: WatchDialogFingerprint)
    case needsTerminal(reason: String)
    case unavailable(reason: String)
}

struct WatchActionItem: Identifiable, Codable, Equatable, Sendable {
    let id: WatchAgentID
    var sessionToken: String?
    let kind: WatchActionKind
    var displayTitle: String
    var hostName: String
    var workspaceSubtitle: String?
    var harnessLabel: String
    let waitingSince: Date
    var summaryText: String
    var promptState: WatchPromptState
    let canSendPrompt: Bool
    let isProcessing: Bool
}

struct WatchAgentSummary: Identifiable, Codable, Equatable, Sendable {
    let id: WatchAgentID
    var sessionToken: String?
    let status: WatchAgentStatus
    var displayTitle: String
    var hostName: String
    var workspaceSubtitle: String?
    var harnessLabel: String
    let isPinned: Bool
    let isUnread: Bool
    var lastMessagePreview: String?
    let canStop: Bool
    let canSendPrompt: Bool
}

struct WatchHostHealth: Codable, Equatable, Sendable {
    let totalHosts: Int
    let connectedHosts: Int
    let connectingHosts: Int
    let failedHosts: Int
}

struct WatchSnapshot: Codable, Equatable, Sendable {
    struct Counts: Codable, Equatable, Sendable {
        let blocked: Int
        let error: Int
        let working: Int
        let done: Int
        let idle: Int
    }

    var version = WatchWireVersion
    /// One per iPhone app launch; `sequence` counts within it.
    let senderBootID: UUID
    let sequence: UInt64
    var isComplicationProjection = false
    /// When the content was built.
    let generatedAt: Date
    /// When the iPhone last confirmed the content against live state.
    let confirmedAt: Date
    let hostHealth: WatchHostHealth
    let attentionCount: Int
    let counts: Counts
    var actionItems: [WatchActionItem]
    var agents: [WatchAgentSummary]
    var usage: UsageWidgetSnapshot?

    /// The copy for a complication transfer: no answerable prompt, no dynamic
    /// prompt/refusal text, and no message previews.
    func forComplicationTransfer() -> WatchSnapshot {
        var copy = self
        copy.isComplicationProjection = true
        for index in copy.actionItems.indices {
            copy.actionItems[index].summaryText = ""
            switch copy.actionItems[index].promptState {
            case .choices, .needsTerminal, .unavailable:
                copy.actionItems[index].promptState = .unavailable(reason: "")
            case .loading:
                break
            }
        }
        for index in copy.agents.indices {
            copy.agents[index].lastMessagePreview = nil
        }
        return copy
    }

    /// Whether this snapshot, just received, replaces the one held. Deliveries
    /// arrive out of order over several WatchConnectivity paths.
    func shouldReplace(_ current: WatchSnapshot?) -> Bool {
        guard let current else { return true }
        let downgrades = isComplicationProjection && !current.isComplicationProjection
        if senderBootID == current.senderBootID {
            if sequence == current.sequence {
                return !isComplicationProjection && current.isComplicationProjection
            }
            return sequence > current.sequence
        }
        // The iPhone app restarted, so sequences are not comparable.
        if confirmedAt != current.confirmedAt { return confirmedAt > current.confirmedAt }
        return generatedAt >= current.generatedAt && !downgrades
    }
}

enum WatchCommand: Codable, Equatable, Sendable {
    case refresh(enrichAgentID: WatchAgentID?)
    case performChoice(
        agentID: WatchAgentID, sessionToken: String?, choiceID: String, fingerprint: WatchDialogFingerprint)
    case sendPrompt(agentID: WatchAgentID, sessionToken: String?, text: String)
    case stopAgent(agentID: WatchAgentID, sessionToken: String?)
    case dismissActionItem(agentID: WatchAgentID, sessionToken: String?, kind: WatchActionKind)

    var agentID: WatchAgentID? {
        switch self {
        case .refresh(let id): id
        case .performChoice(let id, _, _, _), .sendPrompt(let id, _, _), .stopAgent(let id, _),
            .dismissActionItem(let id, _, _):
            id
        }
    }
}

/// Told apart on the live channel by `kind`.
enum WatchMessageKind: String, Codable, Sendable {
    case command
    case snapshot
}

struct WatchCommandRequest: Codable, Equatable, Sendable {
    static let maxPaneIDBytes = 256
    static let maxChoiceIDBytes = 64
    static let maxPromptBytes = 4_096

    var version = WatchWireVersion
    var kind = WatchMessageKind.command
    let requestID: UUID
    let command: WatchCommand

    /// Why the iPhone must refuse this request; nil when it is well formed.
    func validate() -> String? {
        if let paneID = command.agentID?.paneID,
            paneID.isEmpty || paneID.utf8.count > Self.maxPaneIDBytes
        {
            return String(localized: "Invalid agent.")
        }
        switch command {
        case .performChoice(_, _, let choiceID, let fingerprint):
            if choiceID.isEmpty || choiceID.utf8.count > Self.maxChoiceIDBytes || !choiceID.allSatisfy(\.isASCII) {
                return String(localized: "Invalid choice.")
            }
            if !fingerprint.isValidHex { return String(localized: "Invalid prompt fingerprint.") }
        case .sendPrompt(_, _, let text):
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return String(localized: "The prompt is empty.")
            }
            if text.utf8.count > Self.maxPromptBytes { return String(localized: "The prompt is too long.") }
            // Anything else in C0 or C1 could drive the terminal it is typed into.
            let hasControl = text.unicodeScalars.contains { scalar in
                scalar.properties.generalCategory == .control && scalar != "\n" && scalar != "\t"
            }
            if hasControl { return String(localized: "The prompt has control characters.") }
        case .refresh, .stopAgent, .dismissActionItem:
            break
        }
        return nil
    }
}

enum WatchCommandOutcome: String, Codable, Equatable, Sendable {
    case ok
    /// Sent, but the iPhone cannot tell whether the program took it.
    case sentUncertain
    case stagedInComposer
    case promptChanged
    case deviceLocked
    case hostUnreachable
    case failed
}

struct WatchCommandResponse: Codable, Equatable, Sendable {
    var version = WatchWireVersion
    let requestID: UUID
    let outcome: WatchCommandOutcome
    var message: String?
    var snapshot: WatchSnapshot?
}

/// A snapshot sent over the live channel.
struct WatchPushMessage: Codable, Equatable, Sendable {
    var version = WatchWireVersion
    var kind = WatchMessageKind.snapshot
    var snapshot: WatchSnapshot
}

/// Whatever arrived on the live channel.
enum WatchWireMessage: Equatable, Sendable {
    case command(WatchCommandRequest)
    case snapshot(WatchPushMessage)
}
