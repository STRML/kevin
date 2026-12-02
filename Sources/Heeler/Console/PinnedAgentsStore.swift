import Foundation
import Observation

/// Pins the user has chosen on Console rows, keyed by `(hostID, paneID)` —
/// the same identity as `ConsoleAgent.ID`. Array order is recency: most
/// recently pinned first. A Herdr TUI Host's entries are never pruned; a pane
/// that has closed leaves a dangling pin so the same pane id coming back after
/// a herdr restart is still pinned. A herdr-core Host's projection prunes its
/// own, since an address is never reused (ADR 0031).
@MainActor
@Observable
final class PinnedAgentsStore {
    private static let defaultsKey = "pinned-agents"
    private static let blobVersion = 1

    private struct PersistedBlob: Codable {
        let version: Int
        let entries: [Entry]
    }

    private struct Entry: Codable, Equatable {
        let hostID: UUID
        let paneID: String
    }

    private var entries: [Entry]
    @ObservationIgnored private var ranksByAgent: [ConsoleAgent.ID: Int] = [:]
    /// Increments on every pin toggle so observers (Live Activity) can
    /// rebuild without waiting for the Console list to change identity.
    private(set) var revision: UInt64 = 0
    // UserDefaults is documented thread-safe; Sendable modulo that promise.
    @ObservationIgnored private nonisolated(unsafe) let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        guard let data = defaults.data(forKey: Self.defaultsKey) else {
            entries = []
            return
        }
        do {
            let blob = try JSONDecoder().decode(PersistedBlob.self, from: data)
            guard blob.version == Self.blobVersion else {
                // Pins are cheap to lose: unknown versions start empty and the next write clobbers them, unlike SnippetStore's no-write policy.
                entries = []
                return
            }
            entries = blob.entries
            rebuildRanks()
        } catch {
            entries = []
        }
    }

    func isPinned(hostID: Host.ID, paneID: String) -> Bool {
        pinRank(hostID: hostID, paneID: paneID) != nil
    }

    /// Pins when unpinned, unpins when pinned. Pinning again moves the
    /// entry to most-recent.
    func togglePin(hostID: Host.ID, paneID: String) {
        if isPinned(hostID: hostID, paneID: paneID) {
            entries.removeAll { $0.hostID == hostID && $0.paneID == paneID }
        } else {
            pin(hostID: hostID, paneID: paneID)
        }
        rebuildRanks()
        persist()
        revision += 1
    }

    /// Pane ids pinned for this Host, most-recently-pinned first.
    func pinnedPaneIDs(for hostID: Host.ID) -> [String] {
        entries.compactMap { $0.hostID == hostID ? $0.paneID : nil }
    }

    /// Position in the global pin recency order (lower = more recent).
    /// Comparable across Hosts; not an index into `pinnedPaneIDs(for:)`.
    func pinRank(hostID: Host.ID, paneID: String) -> Int? {
        _ = revision
        return ranksByAgent[ConsoleAgent.ID(hostID: hostID, paneID: paneID)]
    }

    /// Drops one pin because the user destroyed its pane on purpose (tab
    /// close). Unlike a pane that vanishes on its own, an explicitly closed
    /// tab should not resurrect as a pin if herdr reuses the id later. A
    /// herdr-core Host also calls this when the core removes a Terminal.
    func removePin(hostID: Host.ID, paneID: String) {
        guard isPinned(hostID: hostID, paneID: paneID) else { return }
        entries.removeAll { $0.hostID == hostID && $0.paneID == paneID }
        rebuildRanks()
        persist()
        revision += 1
    }

    /// Carries a pin to the id its pane has after a move to another
    /// Workspace, keeping its place in the recency order. Without it the pin
    /// would stay on the id the pane left, and the moved Agent would lose it.
    func movePin(hostID: Host.ID, from paneID: String, to movedPaneID: String) {
        guard paneID != movedPaneID,
            let index = entries.firstIndex(where: { $0.hostID == hostID && $0.paneID == paneID })
        else { return }
        let moved = Entry(hostID: hostID, paneID: movedPaneID)
        entries[index] = moved
        // A pin left on the new id by an earlier pane would now be a second one.
        var isKept = false
        entries.removeAll { entry in
            guard entry == moved else { return false }
            defer { isKept = true }
            return isKept
        }
        rebuildRanks()
        persist()
        revision += 1
    }

    /// Drops this Host's pins on panes outside `paneIDs`. Only herdr-core, tmux
    /// and Rex Hosts call this: their addresses and pane ids never return once gone.
    func retainPins(hostID: Host.ID, paneIDs: Set<String>) {
        drop { $0.hostID == hostID && !paneIDs.contains($0.paneID) }
    }

    /// Drops all of this Host's pins. Only herdr-core, tmux and Rex Hosts call
    /// this: another core's addresses, or another server's pane ids, are not these.
    func removePins(hostID: Host.ID) {
        drop { $0.hostID == hostID }
    }

    private func drop(where shouldDrop: (Entry) -> Bool) {
        let kept = entries.filter { !shouldDrop($0) }
        guard kept.count != entries.count else { return }
        entries = kept
        rebuildRanks()
        persist()
        revision += 1
    }

    private func pin(hostID: Host.ID, paneID: String) {
        entries.insert(Entry(hostID: hostID, paneID: paneID), at: 0)
    }

    private func rebuildRanks() {
        var next: [ConsoleAgent.ID: Int] = [:]
        next.reserveCapacity(entries.count)
        for (index, entry) in entries.enumerated() {
            let id = ConsoleAgent.ID(hostID: entry.hostID, paneID: entry.paneID)
            if next[id] == nil {
                next[id] = index
            }
        }
        ranksByAgent = next
    }

    private func persist() {
        let blob = PersistedBlob(version: Self.blobVersion, entries: entries)
        guard let data = try? JSONEncoder().encode(blob) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }
}

/// Which Agents have finished, blocked or failed since the user last opened
/// them. An Agent is unread while its status needs attention and the user has
/// not opened it at that status. Opening it records the status; a later status
/// that needs attention is another entry, and leaving attention clears the
/// record so the next entry is unread. An Agent missing from an observation
/// keeps its record, so a Host that is away does not unread what it listed.
@MainActor
@Observable
final class UnreadAgentsStore {
    private static let defaultsKey = "unread-agents"
    private static let blobVersion = 1
    private static let attention: Set<String> = ["blocked", "done", "error"]

    private struct PersistedBlob: Codable {
        let version: Int
        let entries: [Entry]
    }

    private struct Entry: Codable, Equatable {
        let hostID: UUID
        let paneID: String
        let status: String
    }

    private var acknowledged: [ConsoleAgent.ID: String]
    private var statuses: [ConsoleAgent.ID: String] = [:]
    @ObservationIgnored private nonisolated(unsafe) let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        guard let data = defaults.data(forKey: Self.defaultsKey),
            let blob = try? JSONDecoder().decode(PersistedBlob.self, from: data),
            blob.version == Self.blobVersion
        else {
            acknowledged = [:]
            return
        }
        acknowledged = Dictionary(
            blob.entries.map { (ConsoleAgent.ID(hostID: $0.hostID, paneID: $0.paneID), $0.status) },
            uniquingKeysWith: { first, _ in first })
    }

    func isUnread(_ id: ConsoleAgent.ID) -> Bool {
        guard let status = statuses[id], Self.attention.contains(status) else { return false }
        return acknowledged[id] != status
    }

    /// The statuses the live list shows now. Only these Agents are unread, and
    /// only their records change: one that is absent keeps its record, with no
    /// dot until it is live again.
    func observe(_ now: [ConsoleAgent.ID: AgentStatus]) {
        let nextStatuses = now.mapValues(\.rawValue)
        var nextAcknowledged = acknowledged
        for (id, status) in nextStatuses {
            // Another status than the one opened is another entry, and a return
            // to the opened one later is a new entry too.
            if !Self.attention.contains(status) || nextAcknowledged[id] != status { nextAcknowledged[id] = nil }
        }
        if nextStatuses != statuses { statuses = nextStatuses }
        if nextAcknowledged != acknowledged {
            acknowledged = nextAcknowledged
            persist()
        }
    }

    /// The user opened this Agent: what it shows now is read.
    func opened(_ id: ConsoleAgent.ID) {
        guard let status = statuses[id], Self.attention.contains(status), acknowledged[id] != status else { return }
        acknowledged[id] = status
        persist()
    }

    private func persist() {
        let entries = acknowledged.map { Entry(hostID: $0.key.hostID, paneID: $0.key.paneID, status: $0.value) }
        guard let data = try? JSONEncoder().encode(PersistedBlob(version: Self.blobVersion, entries: entries))
        else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }
}
