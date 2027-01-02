import CoreSpotlight
import CryptoKit
import Foundation
import UniformTypeIdentifiers

/// One Agent as Spotlight holds it: its program and its Host's name.
struct AgentSpotlightEntry: Equatable, Sendable {
    /// The Host's id and a digest of the Pane's, which the app matches
    /// against its Agents to open a result.
    let identifier: String
    let agentKind: String
    let hostLabel: String

    init(_ agent: ConsoleAgent) {
        identifier = Self.identifier(for: agent.id)
        agentKind = SupportedAgentKind(rawValue: agent.agent.kind)?.displayName ?? String(localized: "Agent")
        hostLabel = agent.hostName
    }

    static func identifier(for id: ConsoleAgent.ID) -> String {
        let digest = SHA256.hash(data: Data(id.paneID.utf8)).map { String(format: "%02x", $0) }.joined()
        return "\(id.hostID.uuidString)/\(digest)"
    }
}

/// Injectable seam over `CSSearchableIndex`.
protocol AgentSpotlightIndex: Sendable {
    func add(_ entries: [AgentSpotlightEntry]) async throws
    func removeAll() async throws
}

struct SystemAgentSpotlightIndex: AgentSpotlightIndex {
    private var index: CSSearchableIndex {
        CSSearchableIndex(name: AppIdentity.qualified("agents"), protectionClass: .completeUnlessOpen)
    }

    func add(_ entries: [AgentSpotlightEntry]) async throws {
        try await index.indexSearchableItems(entries.map { entry in
            let attributes = CSSearchableItemAttributeSet(contentType: .item)
            attributes.title = entry.agentKind
            attributes.contentDescription = entry.hostLabel
            return CSSearchableItem(
                uniqueIdentifier: entry.identifier, domainIdentifier: nil, attributeSet: attributes)
        })
    }

    func removeAll() async throws {
        try await index.deleteAllSearchableItems()
    }
}

/// Lists the Console's Agents in Spotlight once the user opts in. Changes
/// run one at a time in the order asked for, so a removal is never undone by
/// an update that started before it.
@MainActor
final class AgentSpotlightIndexer {
    private static let enabledKey = "spotlight.agents.enabled"
    private static let removalPendingKey = "spotlight.agents.removalPending"

    private let index: any AgentSpotlightIndex
    private let defaults: UserDefaults
    /// What the index holds; nil when that is unknown.
    private var indexed: [AgentSpotlightEntry]?
    private var lastChange: Task<Void, Never>?

    init(index: any AgentSpotlightIndex = SystemAgentSpotlightIndex(), defaults: UserDefaults = .standard) {
        self.index = index
        self.defaults = defaults
    }

    var isEnabled: Bool { defaults.bool(forKey: Self.enabledKey) }

    /// Turning it off removes every Agent from Spotlight.
    func setEnabled(_ enabled: Bool) async {
        defaults.set(enabled, forKey: Self.enabledKey)
        guard !enabled else { return }
        defaults.set(true, forKey: Self.removalPendingKey)
        await change { try await $0.finishTurningOff() }
    }

    /// Makes Spotlight hold exactly `agents`, or nothing while it is off. An
    /// Agent that exits or whose Host is removed leaves with the next call.
    func update(_ agents: [ConsoleAgent]) async {
        guard isEnabled || defaults.bool(forKey: Self.removalPendingKey) else { return }
        let entries = agents.map(AgentSpotlightEntry.init)
        await change { indexer in
            guard indexer.isEnabled else {
                if indexer.defaults.bool(forKey: Self.removalPendingKey) { try await indexer.finishTurningOff() }
                return
            }
            guard entries != indexer.indexed else { return }
            try await indexer.clear()
            try await indexer.index.add(entries)
            indexer.indexed = entries
        }
    }

    /// The removal stays pending across launches until this succeeds. An
    /// update that was clearing when the user opted out does not end it, as
    /// that update still adds its entries.
    private func finishTurningOff() async throws {
        try await clear()
        defaults.set(false, forKey: Self.removalPendingKey)
    }

    private func clear() async throws {
        indexed = nil
        try await index.removeAll()
    }

    private func change(_ apply: @escaping @MainActor (AgentSpotlightIndexer) async throws -> Void) async {
        let previous = lastChange
        let change = Task {
            await previous?.value
            do {
                try await apply(self)
            } catch {
                AppLog.event(
                    .warn, .app, "Spotlight not updated",
                    fields: ["error": String(describing: type(of: error)), "code": "\((error as NSError).code)"])
            }
        }
        lastChange = change
        await change.value
    }
}
