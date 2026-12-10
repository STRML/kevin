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

/// Which Agents have finished, blocked, failed, or produced new assistant
/// output since the user last opened them, or were manually marked unread.
/// An Agent is unread while manually marked unread, when it finishes working
/// (including `.working -> .idle` with new output) while not viewed, when its
/// attention state or assistant summary timestamp is newer than `lastReadAt` /
/// `markAllReadAt`, or on initial connect in `.blocked`, `.done`, or `.error`
/// when not yet viewed or acknowledged. Opening or marking read clears manual
/// and transition unread state, acknowledges attention status, and advances
/// `lastReadAt`.
@MainActor
@Observable
final class UnreadAgentsStore {
    struct AgentObservation: Equatable, Sendable {
        let status: AgentStatus
        let activityAt: Int64?
        let hasAssistantSummary: Bool

        init(
            status: AgentStatus,
            activityAt: Int64? = nil,
            hasAssistantSummary: Bool = false
        ) {
            self.status = status
            self.activityAt = activityAt
            self.hasAssistantSummary = hasAssistantSummary
        }
    }

    private static let defaultsKey = "unread-agents"
    private static let legacyBlobVersion = 1
    private static let blobVersion = 2
    private static let attention: Set<String> = ["blocked", "done", "error"]

    private struct PersistedBlob: Codable {
        let version: Int
        let entries: [Entry]
        let manualUnread: [ManualEntry]?
        let transitionUnread: [ManualEntry]?
        let lastReadAt: [ReadWatermarkEntry]?
        let markAllReadAt: Int64?
    }

    private struct Entry: Codable, Equatable {
        let hostID: UUID
        let paneID: String
        let status: String
    }

    private struct ManualEntry: Codable, Equatable {
        let hostID: UUID
        let paneID: String
    }

    private struct ReadWatermarkEntry: Codable, Equatable {
        let hostID: UUID
        let paneID: String
        let timestamp: Int64
    }

    @ObservationIgnored private var acknowledged: [ConsoleAgent.ID: String]
    @ObservationIgnored private var manualUnread: Set<ConsoleAgent.ID>
    @ObservationIgnored private var transitionUnread: Set<ConsoleAgent.ID>
    @ObservationIgnored private var lastReadAt: [ConsoleAgent.ID: Int64]
    @ObservationIgnored private var markAllReadAt: Int64
    @ObservationIgnored private var observations: [ConsoleAgent.ID: AgentObservation] = [:]
    @ObservationIgnored private var cachedUnreadIDs: Set<ConsoleAgent.ID> = []
    private(set) var revision: UInt64 = 0
    @ObservationIgnored private nonisolated(unsafe) let defaults: UserDefaults
    @ObservationIgnored private let nowMs: @MainActor () -> Int64

    init(
        defaults: UserDefaults = .standard,
        nowMs: @escaping @MainActor () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    ) {
        self.defaults = defaults
        self.nowMs = nowMs
        guard let data = defaults.data(forKey: Self.defaultsKey),
            let blob = try? JSONDecoder().decode(PersistedBlob.self, from: data),
            blob.version == Self.blobVersion || blob.version == Self.legacyBlobVersion
        else {
            acknowledged = [:]
            manualUnread = []
            transitionUnread = []
            lastReadAt = [:]
            markAllReadAt = 0
            return
        }
        acknowledged = Dictionary(
            blob.entries.map { (ConsoleAgent.ID(hostID: $0.hostID, paneID: $0.paneID), $0.status) },
            uniquingKeysWith: { first, _ in first })
        manualUnread = Set(
            (blob.manualUnread ?? []).map { ConsoleAgent.ID(hostID: $0.hostID, paneID: $0.paneID) })
        transitionUnread = Set(
            (blob.transitionUnread ?? []).map { ConsoleAgent.ID(hostID: $0.hostID, paneID: $0.paneID) })
        lastReadAt = Dictionary(
            (blob.lastReadAt ?? []).map {
                (ConsoleAgent.ID(hostID: $0.hostID, paneID: $0.paneID), $0.timestamp)
            },
            uniquingKeysWith: { first, second in max(first, second) })
        markAllReadAt = blob.markAllReadAt ?? 0
        cachedUnreadIDs = computeUnreadIDs()
    }

    func isUnread(_ id: ConsoleAgent.ID) -> Bool {
        _ = revision
        return cachedUnreadIDs.contains(id)
    }

    private func computeUnreadIDs() -> Set<ConsoleAgent.ID> {
        var result = manualUnread
        result.formUnion(transitionUnread)
        for (id, obs) in observations {
            if result.contains(id) { continue }
            let rawStatus = obs.status.rawValue
            let watermark = readWatermark(for: id)
            if Self.attention.contains(rawStatus) {
                if acknowledged[id] == rawStatus {
                    if let at = obs.activityAt, at > watermark {
                        result.insert(id)
                    }
                } else {
                    result.insert(id)
                }
            } else if obs.hasAssistantSummary, obs.status != .working, let at = obs.activityAt, at > watermark {
                result.insert(id)
            }
        }
        return result
    }

    private func refreshUnreadCacheAndBumpIfNeeded() {
        let next = computeUnreadIDs()
        guard next != cachedUnreadIDs else { return }
        cachedUnreadIDs = next
        revision += 1
    }

    /// Status-only observation entry point preserved for callers and tests
    /// without activity timestamps.
    func observe(_ now: [ConsoleAgent.ID: AgentStatus], viewed: Set<ConsoleAgent.ID> = []) {
        observe(observations: now.mapValues { AgentObservation(status: $0) }, viewed: viewed)
    }

    /// Observes live agent statuses and activity timestamps. Agents absent
    /// from `now` keep their persisted watermarks, manual flags, and
    /// unread transitions.
    func observe(observations now: [ConsoleAgent.ID: AgentObservation], viewed: Set<ConsoleAgent.ID> = []) {
        var nextAcknowledged = acknowledged
        var nextTransitionUnread = transitionUnread
        var nextLastReadAt = lastReadAt
        var persistedChanged = false

        for (id, obs) in now {
            let rawStatus = obs.status.rawValue
            let priorObs = observations[id]
            let isViewed = viewed.contains(id)
            let watermark = max(nextLastReadAt[id] ?? 0, markAllReadAt)

            // Another status than the one opened is another entry, a return to
            // the opened one later is a new entry, and newer activity at the
            // same attention status also invalidates prior acknowledgment.
            if !Self.attention.contains(rawStatus) || nextAcknowledged[id] != rawStatus {
                if nextAcknowledged[id] != nil {
                    nextAcknowledged[id] = nil
                }
            } else if let at = obs.activityAt, at > watermark, at != priorObs?.activityAt {
                nextAcknowledged[id] = nil
            }

            if isViewed {
                if nextTransitionUnread.remove(id) != nil {
                    persistedChanged = true
                }
                if Self.attention.contains(rawStatus), nextAcknowledged[id] != rawStatus {
                    nextAcknowledged[id] = rawStatus
                }
                if obs.status != .working, let at = obs.activityAt, at > watermark {
                    nextLastReadAt[id] = max(nextLastReadAt[id] ?? 0, at)
                    persistedChanged = true
                }
                continue
            }

            if obs.status == .working {
                if nextTransitionUnread.remove(id) != nil {
                    persistedChanged = true
                }
                continue
            }

            if priorObs?.status == .working {
                if Self.attention.contains(rawStatus) {
                    nextTransitionUnread.insert(id)
                } else if obs.status == .idle {
                    let previousAt = priorObs?.activityAt ?? 0
                    if let at = obs.activityAt, at > watermark || at > previousAt {
                        nextTransitionUnread.insert(id)
                    } else if obs.hasAssistantSummary {
                        nextTransitionUnread.insert(id)
                    }
                }
            } else if Self.attention.contains(rawStatus) {
                // On initial connect or reconnect when not viewed/acknowledged,
                // keep unread unless an explicit timestamp predates markRead /
                // markAllRead.
                if nextAcknowledged[id] == nil,
                   let at = obs.activityAt,
                   watermark > 0,
                   at <= watermark
                {
                    nextAcknowledged[id] = rawStatus
                }
            } else if obs.hasAssistantSummary, let at = obs.activityAt, at > watermark {
                nextTransitionUnread.insert(id)
            }
        }

        let observationsChanged = now != observations
        let acknowledgedChanged = nextAcknowledged != acknowledged
        let transitionChanged = nextTransitionUnread != transitionUnread
        let watermarksChanged = nextLastReadAt != lastReadAt
        if observationsChanged { observations = now }
        if acknowledgedChanged { acknowledged = nextAcknowledged }
        if transitionChanged { transitionUnread = nextTransitionUnread }
        if watermarksChanged { lastReadAt = nextLastReadAt }
        if acknowledgedChanged || transitionChanged || watermarksChanged || persistedChanged {
            persist()
        }
        if observationsChanged || acknowledgedChanged || transitionChanged || watermarksChanged || persistedChanged {
            refreshUnreadCacheAndBumpIfNeeded()
        }
    }

    /// The user opened this Agent: clears any manual/transition unread state,
    /// acknowledges its current attention status, and advances `lastReadAt`.
    func opened(_ id: ConsoleAgent.ID) {
        markRead(id)
    }

    /// A viewer already showing this Agent absorbs incoming attention and
    /// finished-turn updates on refreshes without clearing an explicit Mark Unread.
    func acknowledgeObservedViewer(_ id: ConsoleAgent.ID) {
        let removedTransition = transitionUnread.remove(id) != nil
        let acknowledgedStatus = acknowledgeAttentionStatus(id)
        let watermarkChanged = advanceReadWatermarkIfNeeded(for: id)
        guard removedTransition || acknowledgedStatus || watermarkChanged else { return }
        persist()
        refreshUnreadCacheAndBumpIfNeeded()
    }

    /// Marks one Agent read immediately and advances its read watermark so the
    /// current attention status or activity timestamp does not re-mark it
    /// unread on subsequent polls.
    func markRead(_ id: ConsoleAgent.ID) {
        let removedManual = manualUnread.remove(id) != nil
        let removedTransition = transitionUnread.remove(id) != nil
        let acknowledgedStatus = acknowledgeAttentionStatus(id)
        let watermarkChanged = advanceReadWatermarkIfNeeded(for: id, includeClock: true)
        guard removedManual || removedTransition || acknowledgedStatus || watermarkChanged else { return }
        persist()
        refreshUnreadCacheAndBumpIfNeeded()
    }

    /// Marks one Agent unread manually; persists across subsequent polls until
    /// opened, marked read, or cleared by Mark All Read.
    func markUnread(_ id: ConsoleAgent.ID) {
        let inserted = manualUnread.insert(id).inserted
        let clearedWatermark = acknowledged.removeValue(forKey: id) != nil
        guard inserted || clearedWatermark else { return }
        persist()
        refreshUnreadCacheAndBumpIfNeeded()
    }

    /// Marks every unread Agent read, updating `markAllReadAt` and watermarks
    /// for all live attention statuses and clearing manual/transition flags.
    func markAllRead() {
        var changed = !manualUnread.isEmpty || !transitionUnread.isEmpty
        if !manualUnread.isEmpty {
            manualUnread.removeAll()
        }
        if !transitionUnread.isEmpty {
            transitionUnread.removeAll()
        }
        for (id, obs) in observations {
            let status = obs.status.rawValue
            if Self.attention.contains(status), acknowledged[id] != status {
                acknowledged[id] = status
                changed = true
            }
        }
        let targetWatermark = max(
            nowMs(),
            observations.values.compactMap(\.activityAt).max() ?? 0)
        if targetWatermark > markAllReadAt {
            markAllReadAt = targetWatermark
            changed = true
        }
        guard changed else { return }
        persist()
        refreshUnreadCacheAndBumpIfNeeded()
    }

    private func readWatermark(for id: ConsoleAgent.ID) -> Int64 {
        max(lastReadAt[id] ?? 0, markAllReadAt)
    }

    private func advanceReadWatermarkIfNeeded(for id: ConsoleAgent.ID, includeClock: Bool = false) -> Bool {
        let obsAt = observations[id]?.activityAt ?? 0
        let candidate = includeClock ? max(nowMs(), obsAt) : obsAt
        let current = lastReadAt[id] ?? 0
        guard candidate > current else { return false }
        lastReadAt[id] = candidate
        return true
    }

    private func acknowledgeAttentionStatus(_ id: ConsoleAgent.ID) -> Bool {
        guard let status = observations[id]?.status.rawValue,
              Self.attention.contains(status),
              acknowledged[id] != status
        else {
            return false
        }
        acknowledged[id] = status
        return true
    }

    private func persist() {
        let entries = acknowledged.map { Entry(hostID: $0.key.hostID, paneID: $0.key.paneID, status: $0.value) }
        let manual = manualUnread.map { ManualEntry(hostID: $0.hostID, paneID: $0.paneID) }
        let transition = transitionUnread.map { ManualEntry(hostID: $0.hostID, paneID: $0.paneID) }
        let watermarks = lastReadAt.map {
            ReadWatermarkEntry(hostID: $0.key.hostID, paneID: $0.key.paneID, timestamp: $0.value)
        }
        guard let data = try? JSONEncoder().encode(
            PersistedBlob(
                version: Self.blobVersion,
                entries: entries,
                manualUnread: manual.isEmpty ? nil : manual,
                transitionUnread: transition.isEmpty ? nil : transition,
                lastReadAt: watermarks.isEmpty ? nil : watermarks,
                markAllReadAt: markAllReadAt > 0 ? markAllReadAt : nil))
        else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }
}
