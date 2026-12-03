import Foundation

/// What a history reply was read at: the attach it belongs to and the Mac's row numbering at that time.
/// Rows of two different keys are never mixed.
struct HistoryKey: Sendable, Equatable {
    var generation: Int
    var revision: UInt64
}

/// The scrollback rows the phone holds, keyed by absolute index (the Mac's `history_rows` count at the
/// moment a row was pushed into history). A reply says "the newest `rows.count` rows end at
/// `historyRows`", and the store merges it without ever overwriting a row it already has, so a slow bulk
/// reply cannot undo newer rows from a poll.
struct HistoryRowStore<Row: Sendable & Equatable>: Sendable {
    enum Reason: Sendable, Equatable {
        /// A poll arrived before any load.
        case noBaseline
        /// The poll's rows start past the store's newest row, so rows between were missed.
        case gap
        /// The key moved on and the store was cleared.
        case otherKey
    }

    enum Outcome: Sendable, Equatable {
        case merged(added: Int)
        /// Nothing to add: the reply is older than the store, or malformed.
        case ignoredStale
        /// The reply belongs to an older generation or revision than the store's.
        case ignoredOtherKey
        case needsReload(Reason)
    }

    static var defaultCapacity: Int { 2_000 }
    static var maximumCapacity: Int { 2_000 }

    let capacity: Int
    private(set) var key: HistoryKey?
    private(set) var oldest: UInt64 = 0
    /// A load has landed, even one that held no rows, so `oldest` is a real position in the Mac's numbering.
    private(set) var hasBaseline = false
    /// The highest `historyRows` any admitted reply of this key has reported, polls included. A bulk reply
    /// that ends below it was read before a gap the polls already saw, so it cannot replace the store.
    private(set) var observed: UInt64 = 0
    private var rows: [Row] = []

    init(capacity: Int = defaultCapacity) {
        self.capacity = min(Self.maximumCapacity, max(1, capacity))
    }

    /// Caps retained scrollback rows in place (e.g. under memory pressure).
    mutating func trim(to limit: Int) {
        let clamped = max(0, min(capacity, limit))
        let extra = rows.count - clamped
        guard extra > 0 else { return }
        rows.removeFirst(extra)
        oldest += UInt64(extra)
    }

    /// Releases all retained scrollback rows while preserving `key` and `observed`.
    mutating func clear() {
        guard !rows.isEmpty else { return }
        oldest = newest
        rows.removeAll(keepingCapacity: false)
    }

    var count: Int { rows.count }
    var newest: UInt64 { oldest + UInt64(rows.count) }

    /// The store reaches the newest history any reply has reported, so the last stored row meets the live
    /// screen. A view shows history only while this holds, and falls back to the live surface otherwise.
    var isCurrent: Bool { hasBaseline && newest >= observed }

    func row(at index: UInt64) -> Row? {
        guard index >= oldest, index < newest else { return nil }
        return rows[Int(index - oldest)]
    }

    /// Merges a reply whose rows are the newest `incoming.count` of `historyRows`. A `bulk` reply may start
    /// an empty store; a poll may not.
    mutating func apply(key replyKey: HistoryKey, historyRows: UInt64, rows incoming: [Row], bulk: Bool) -> Outcome {
        guard UInt64(incoming.count) <= historyRows else { return .ignoredStale }
        guard let admitted = admit(replyKey) else { return .ignoredOtherKey }
        observed = max(observed, historyRows)
        guard hasBaseline else {
            guard bulk else { return .needsReload(admitted == .cleared ? .otherKey : .noBaseline) }
            return replace(incoming, historyRows: historyRows)
        }
        let first = historyRows - UInt64(incoming.count)
        guard historyRows >= oldest else { return .ignoredStale }
        guard first <= newest else {
            guard bulk else { return .needsReload(.gap) }
            return replace(incoming, historyRows: historyRows)
        }
        let appended = append(incoming, historyRows: historyRows)
        return .merged(added: appended + prepend(incoming, first: first))
    }

    private enum Admission { case same, cleared }

    private mutating func admit(_ replyKey: HistoryKey) -> Admission? {
        guard let current = key else {
            key = replyKey
            return .same
        }
        if replyKey == current { return .same }
        let older = replyKey.generation < current.generation
            || (replyKey.generation == current.generation && replyKey.revision < current.revision)
        if older { return nil }
        key = replyKey
        rows = []
        oldest = 0
        hasBaseline = false
        observed = 0
        return .cleared
    }

    /// Starts the store over from a bulk reply. Only a reply newer than what the store holds gets here (an
    /// empty store takes any), so a late reply from before a gap cannot replace newer rows.
    private mutating func replace(_ incoming: [Row], historyRows: UInt64) -> Outcome {
        guard historyRows >= observed else { return .needsReload(.gap) }
        guard !hasBaseline || historyRows > newest else { return .ignoredStale }
        rows = incoming
        oldest = historyRows - UInt64(incoming.count)
        hasBaseline = true
        trim()
        return .merged(added: rows.count)
    }

    private mutating func append(_ incoming: [Row], historyRows: UInt64) -> Int {
        guard historyRows > newest else { return 0 }
        let fresh = Int(historyRows - newest)
        rows += incoming.suffix(fresh)
        trim()
        return fresh
    }

    private mutating func prepend(_ incoming: [Row], first: UInt64) -> Int {
        guard first < oldest else { return 0 }
        let take = min(Int(oldest - first), capacity - rows.count)
        guard take > 0 else { return 0 }
        let start = Int(oldest - first) - take
        rows.insert(contentsOf: incoming[start..<(start + take)], at: 0)
        oldest -= UInt64(take)
        return take
    }

    private mutating func trim() {
        let extra = rows.count - capacity
        guard extra > 0 else { return }
        rows.removeFirst(extra)
        oldest += UInt64(extra)
    }
}
