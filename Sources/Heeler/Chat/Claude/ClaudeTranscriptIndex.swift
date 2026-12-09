import Foundation

/// Every line of one Claude Code transcript folded so far, keyed so the
/// order lines arrive in never matters.
///
/// The follower feeds a tail window first and older pages later, and may
/// re-feed lines after a rewrite. Records are keyed by `uuid` and metadata
/// is last-wins by byte offset, so appending, prepending and re-feeding all
/// converge on the state one read of the whole file would give. Relations
/// between records (children, message groups, tool results) are derived per
/// projection instead, because compaction relinking rewrites parents and an
/// older page can land anywhere in them.
struct ClaudeTranscriptIndex: Sendable {
    /// Monotonic lineage token for `orderedRecords` and `queueOperations`.
    /// Stays constant across pure tail appends of new records and changes on
    /// any overwrite, out-of-order insert, queue operation, or drop.
    private(set) var lineage = UUID()
    /// Incremented on every state-changing mutation (including metadata/diagnostics).
    private(set) var version: UInt64 = 0

    /// Chain records by `uuid`. When a uuid occurs twice, the later line
    /// wins, as in the SDK reader.
    private(set) var records: [String: ClaudeRecord] = [:]
    /// Chain records kept in ascending `byteOffset` order so `recordsByPosition`
    /// is O(1) on every streaming projection instead of O(R log R).
    private var orderedRecords: [ClaudeRecord] = []
    /// Queue operations by byte offset.
    private(set) var queueOperations: [UInt64: QueueOperation] = [:]
    private(set) var unknownRecordTypes: Set<String> = []

    private var customTitle = Latest<String>()
    private var aiTitle = Latest<String>()
    private var summaryTitle = Latest<String>()
    private var permissionModeValue = Latest<String>()
    private var modelValue = Latest<String>()
    /// The newest model reply's effort, nil when that reply records none.
    private var effortValue = Latest<String?>()
    /// Prompt tokens reported on the newest assistant reply.
    private var contextTokensValue = Latest<Int>()
    private var relocatedCwd = Latest<String>()
    private var continuedIn = Latest<String>()
    /// Where the newest assistant record of the session itself starts.
    private var lastAssistantOffset: UInt64?
    /// Offsets rather than counts, so a line fed twice counts once.
    private var invalidOffsets: Set<UInt64> = []
    private var oversizedOffsets: Set<UInt64> = []

    struct QueueOperation: Sendable, Equatable {
        var offset: UInt64
        var operation: String
        var content: String?
        var timestamp: String?
    }

    /// `system` subtypes this adapter knows, including the ones the CLI's
    /// own renderer handles (`zm`); others are reported.
    static let knownSystemSubtypes: Set<String> = [
        "turn_duration", "compact_boundary", "local_command", "away_summary", "informational",
        "scheduled_task_fire", "model_refusal_fallback", "model_fallback", "model_consent_fallback",
        "agents_killed", "memory_saved", "api_error", "permission_retry", "stop_hook_summary",
    ]

    mutating func apply(_ line: ChatLine) {
        guard !line.isTruncated else {
            if oversizedOffsets.insert(line.offset).inserted {
                version &+= 1
            }
            return
        }
        switch ClaudeLine.decode(line) {
        case .invalid:
            if invalidOffsets.insert(line.offset).inserted {
                version &+= 1
            }
        case .record(let record):
            insert(record)
        case .metadata(let metadata):
            fold(metadata, at: line.offset)
        }
    }

    private mutating func insert(_ record: ClaudeRecord) {
        var isPureTailAppend = true
        if let existing = records[record.uuid] {
            if existing.byteOffset > record.byteOffset { return }
            removeOrderedRecord(uuid: existing.uuid, at: existing.byteOffset)
            isPureTailAppend = false
        }
        if let last = orderedRecords.last, record.byteOffset <= last.byteOffset {
            isPureTailAppend = false
        }
        if !isPureTailAppend {
            lineage = UUID()
        }
        version &+= 1
        records[record.uuid] = record
        insertOrderedRecord(record)
        if record.kind == .assistant, !record.isSidechain {
            lastAssistantOffset = max(lastAssistantOffset ?? 0, record.byteOffset)
            // `<synthetic>` marks a reply Claude Code wrote itself (an API error), not a model.
            // A teammate's reply is not the conversation Chat shows (`ClaudeChainResolver`).
            if record.teamName == nil, let model = record.model, !model.isEmpty, model != "<synthetic>" {
                modelValue.offer(model, at: record.byteOffset)
                effortValue.offer(record.effort.flatMap { $0.isEmpty ? nil : $0 }, at: record.byteOffset)
                if let tokens = record.contextTokens {
                    contextTokensValue.offer(tokens, at: record.byteOffset)
                }
            }
        }
        switch record.kind {
        case .unknown(let type):
            unknownRecordTypes.insert(type)
        case .system(let subtype) where !Self.knownSystemSubtypes.contains(subtype):
            unknownRecordTypes.insert("system/\(subtype)")
        default:
            break
        }
    }

    private mutating func fold(_ metadata: ClaudeMetadata, at offset: UInt64) {
        version &+= 1
        switch metadata {
        case .customTitle(let title): customTitle.offer(title, at: offset)
        case .aiTitle(let title): aiTitle.offer(title, at: offset)
        case .summary(let title): summaryTitle.offer(title, at: offset)
        case .permissionMode(let mode): permissionModeValue.offer(mode, at: offset)
        case .relocated(let cwd): relocatedCwd.offer(cwd, at: offset)
        case .continuedIn(let sessionID): continuedIn.offer(sessionID, at: offset)
        case .queueOperation(let operation, let content, let timestamp):
            lineage = UUID()
            queueOperations[offset] = QueueOperation(
                offset: offset, operation: operation, content: content, timestamp: timestamp)
        case .other(let type):
            if !ClaudeMetadata.knownTypes.contains(type) {
                unknownRecordTypes.insert(type)
            }
        }
    }

    /// `custom-title` over `ai-title` over the legacy `summary`.
    var title: String? { customTitle.value ?? aiTitle.value ?? summaryTitle.value }

    var permissionMode: String? { permissionModeValue.value }

    /// The model of the session's newest assistant reply.
    var model: String? { modelValue.value }

    /// The effort of the session's newest model reply.
    var effort: String? { effortValue.value ?? nil }

    /// Prompt tokens reported on the newest assistant reply.
    var contextTokens: Int? { contextTokensValue.value }

    /// The newest `relocated` and `continued-in`. A hand-off the session
    /// wrote assistant messages after is history, not where the
    /// conversation went (docs/research/claude-code-transcript-format.md,
    /// "Location").
    var links: ChatTranscriptLinks {
        var continuedInSessionID = continuedIn.value
        if let lastAssistantOffset, lastAssistantOffset > continuedIn.offset {
            continuedInSessionID = nil
        }
        return ChatTranscriptLinks(relocatedCwd: relocatedCwd.value, continuedInSessionID: continuedInSessionID)
    }

    var diagnostics: ChatTranscriptDiagnostics {
        ChatTranscriptDiagnostics(
            invalidLines: invalidOffsets.count, oversizedLines: oversizedOffsets.count,
            unknownRecordTypes: unknownRecordTypes)
    }

    /// Chain records in file order.
    var recordsByPosition: [ClaudeRecord] {
        orderedRecords
    }

    /// What the window holds, oldest first: each record and queue operation
    /// with the bytes it weighs.
    private var weights: [(offset: UInt64, length: Int)] {
        let operations = queueOperations.values.sorted { $0.offset < $1.offset }
            .map { (offset: $0.offset, length: ($0.content?.utf8.count ?? 0) + 64) }
        var merged: [(offset: UInt64, length: Int)] = []
        merged.reserveCapacity(orderedRecords.count + operations.count)
        var next = 0
        for record in orderedRecords {
            while next < operations.count, operations[next].offset < record.byteOffset {
                merged.append(operations[next])
                next += 1
            }
            merged.append((record.byteOffset, record.byteLength))
        }
        merged.append(contentsOf: operations[next...])
        return merged
    }

    /// Where the window would start to hold at most `maxCount` of the newest
    /// records and queue operations and `maxBytes` of the ones before the
    /// newest, which may be as long as a line can be; nil when it already
    /// does.
    func trimOffset(maxCount: Int, maxBytes: Int) -> UInt64? {
        let items = weights
        var bytes = 0
        for (count, index) in items.indices.reversed().enumerated() {
            if count > 0 { bytes += items[index].length }
            guard count + 1 > maxCount || bytes > maxBytes else { continue }
            return index + 1 < items.count ? items[index + 1].offset : nil
        }
        return nil
    }

    /// Where the window would end to hold at most `maxCount` of the oldest
    /// records and queue operations and `maxBytes` of the ones after the
    /// oldest; nil when it already does.
    func evictOffset(maxCount: Int, maxBytes: Int) -> UInt64? {
        let items = weights
        var bytes = 0
        for (index, item) in items.enumerated() {
            if index > 0 { bytes += item.length }
            guard index + 1 > maxCount || bytes > maxBytes else { continue }
            return item.offset
        }
        return nil
    }

    /// Lets go of what the lines that start at or after `offset` held.
    mutating func drop(from offset: UInt64) {
        lineage = UUID()
        version &+= 1
        let kept = orderedRecords.firstIndex { $0.byteOffset >= offset } ?? orderedRecords.count
        for record in orderedRecords[kept...] where records[record.uuid]?.byteOffset == record.byteOffset {
            records[record.uuid] = nil
        }
        orderedRecords.removeSubrange(kept...)
        queueOperations = queueOperations.filter { $0.key < offset }
        invalidOffsets = invalidOffsets.filter { $0 < offset }
        oversizedOffsets = oversizedOffsets.filter { $0 < offset }
    }

    /// Lets go of what the lines that start before `offset` held. A title or
    /// a model they set stays, as the newest of its kind, and so does a
    /// queued prompt still waiting to be delivered, which the projection
    /// shows until a later record delivers or takes it back.
    mutating func drop(before offset: UInt64) {
        lineage = UUID()
        version &+= 1
        var kept: Set<UInt64> = []
        var keptBytes = 0
        for enqueue in ClaudeTranscriptProjection.waitingEnqueues(self).reversed()
        where enqueue.offset < offset && kept.count < Self.keptWaitingEnqueues {
            let stored = queueOperations[enqueue.offset]?.content?.utf8.count ?? 0
            guard stored <= Self.keptEnqueueBytes else { continue }
            guard keptBytes + stored <= Self.keptEnqueueTotalBytes else { break }
            keptBytes += stored
            kept.insert(enqueue.offset)
        }
        let waiting = kept
        let dropped = orderedRecords.firstIndex { $0.byteOffset >= offset } ?? orderedRecords.count
        for record in orderedRecords[..<dropped] where records[record.uuid]?.byteOffset == record.byteOffset {
            records[record.uuid] = nil
        }
        orderedRecords.removeFirst(dropped)
        queueOperations = queueOperations.filter { $0.key >= offset || waiting.contains($0.key) }
        invalidOffsets = invalidOffsets.filter { $0 >= offset }
        oversizedOffsets = oversizedOffsets.filter { $0 >= offset }
    }

    /// The most queued prompts a cut keeps from above it, and the most text
    /// each and all of them keep: a longer waiting prompt shows no bubble
    /// once a cut passes it.
    private static let keptWaitingEnqueues = 32
    private static let keptEnqueueBytes = 64 << 10
    private static let keptEnqueueTotalBytes = 256 << 10

    private mutating func insertOrderedRecord(_ record: ClaudeRecord) {
        if let last = orderedRecords.last, last.byteOffset <= record.byteOffset {
            orderedRecords.append(record)
            return
        }
        var low = 0
        var high = orderedRecords.count
        while low < high {
            let mid = (low + high) / 2
            if orderedRecords[mid].byteOffset <= record.byteOffset {
                low = mid + 1
            } else {
                high = mid
            }
        }
        orderedRecords.insert(record, at: low)
    }

    private mutating func removeOrderedRecord(uuid: String, at offset: UInt64) {
        var low = 0
        var high = orderedRecords.count
        while low < high {
            let mid = (low + high) / 2
            if orderedRecords[mid].byteOffset < offset {
                low = mid + 1
            } else {
                high = mid
            }
        }
        var index = low
        while index < orderedRecords.count, orderedRecords[index].byteOffset == offset {
            if orderedRecords[index].uuid == uuid {
                orderedRecords.remove(at: index)
                return
            }
            index += 1
        }
        if let fallback = orderedRecords.firstIndex(where: { $0.uuid == uuid }) {
            orderedRecords.remove(at: fallback)
        }
    }
}

/// A value where the line furthest into the file wins.
private struct Latest<Value: Sendable & Equatable>: Sendable, Equatable {
    private(set) var value: Value?
    private(set) var offset: UInt64 = 0

    mutating func offer(_ candidate: Value, at candidateOffset: UInt64) {
        guard value == nil || candidateOffset >= offset else { return }
        value = candidate
        offset = candidateOffset
    }
}
