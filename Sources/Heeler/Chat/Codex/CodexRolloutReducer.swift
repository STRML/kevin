import Foundation
import os

/// Whether the adapter can read a rollout, decided by its first line
/// (docs/research/codex-rollout-format.md, "Dialect detection").
enum CodexRolloutSupport: Equatable, Sendable {
    enum Reason: String, Equatable, Sendable, Codable {
        /// Codex 0.30 or older: line 1 is `{id, instructions}`, not an envelope.
        case preEnvelope
        /// Line 1 is not a `session_meta` record.
        case noSessionMeta
        /// `history_mode` holds a value this adapter (and Codex) rejects.
        case unknownHistoryMode
    }

    /// The `session_meta` line has not arrived yet.
    case pending
    case supported(CodexRolloutDialect)
    case unsupported(Reason)
}

/// One decoded line, kept in place of its bytes: the transcript is rebuilt
/// from these, so a window never holds tool output in memory.
struct CodexStoredLine: Equatable, Sendable {
    var offset: UInt64
    var length: Int
    var ordinal: UInt64?
    var outcome: CodexLineOutcome

    var end: UInt64 { offset + UInt64(length) + 1 }
}

/// One rollout file's share of the conversation.
struct CodexSegment: Equatable, Sendable {
    var rolloutID: String
    /// The file, or nil for the live rollout.
    var path: String?
    var meta: CodexSessionMeta
    var lines: [CodexStoredLine]
    /// For a base segment: ordinals from here on belong to the rollout that
    /// continues it.
    var endOrdinalExclusive: UInt64?
}

/// A projection plus what tests and pending-echo matching need beyond the
/// shared transcript.
struct CodexProjection: Equatable, Sendable {
    var transcript: ChatTranscript
    var turns: [CodexTurnSummary]
    /// The live rollout's prompts and compactions, in transcript order.
    var echoCandidates: [CodexEchoCandidate]
    var ordinals: CodexOrdinalDiagnostics
}

/// Turns a Codex rollout's lines into Chat entries.
///
/// The reducer keeps one decoded record per line and rebuilds the timeline
/// from them whenever lines arrive, so feeding a file in any batches, or a
/// tail first and older pages after, gives the same transcript as one pass.
/// Nothing is decoded until the `session_meta` line names the dialect:
/// lines that arrive earlier wait whole.
///
/// A reverted paginated rollout continues history kept in older files
/// (docs/research/codex-rollout-format.md, "Revert"). The reducer cannot
/// read files, so it names the base it needs in `pendingHistoryBase` and
/// takes that file's lines through `setBaseSegment(rolloutID:path:lines:)`,
/// one base at a time.
struct CodexRolloutReducer: ChatTranscriptReducer {
    /// Bumped when the normalization changes, so entries cached by an
    /// older build are dropped instead of mixed with new ones.
    static let revision = 13

    let rolloutID: String
    private(set) var support: CodexRolloutSupport = .pending
    private var meta: CodexSessionMeta?
    /// Lines received while `support` is pending, in file order.
    private var undecided: [ChatLine] = []
    private var lines: [CodexStoredLine] = []
    /// Base segments, nearest first.
    private var bases: [CodexSegment] = []
    /// The rollout whose base could not be read, when one could not.
    private var unavailableBaseOf: String?
    private var liveDiagnostics = ChatTranscriptDiagnostics()
    private var baseDiagnostics = ChatTranscriptDiagnostics()
    /// Lazily populated on demand in `projection(_:)` and preserved across
    /// linear tail appends on paginated rollouts so streaming polls run in
    /// O(k) instead of rebuilding all lines from offset 0.
    private var rebuildCache = RebuildCache()
    private var lineage = UUID()

    private struct BuiltState: Sendable {
        var lineage: UUID
        var liveLineCount: Int
        var paginatedBuilder: CodexPaginatedBuilder?
        var timeline: CodexTimeline
        var ordinals: CodexOrdinalDiagnostics
        var projection: CodexTimelineProjector.IncrementalProjection?
    }

    private final class RebuildCache: Sendable {
        let storage = OSAllocatedUnfairLock<BuiltState?>(initialState: nil)

        func copy() -> RebuildCache {
            let clone = RebuildCache()
            let current = storage.withLock { $0 }
            clone.storage.withLock { $0 = current }
            return clone
        }

        func clear() {
            storage.withLock { $0 = nil }
        }
    }

    private mutating func ownCache() {
        if !isKnownUniquelyReferenced(&rebuildCache) {
            rebuildCache = rebuildCache.copy()
        }
    }

    init(rolloutID: String) {
        self.rolloutID = rolloutID
    }

    /// Names a rollout this reducer does not read, for Chat to explain.
    var unsupportedFormat: String? {
        guard case .unsupported(let reason) = support else { return nil }
        return switch reason {
        case .preEnvelope: String(localized: "a rollout from Codex 0.30 or earlier")
        case .noSessionMeta: String(localized: "a rollout that does not start with its session record")
        case .unknownHistoryMode: String(localized: "a rollout with a history mode Chat does not know")
        }
    }

    var dialect: CodexRolloutDialect? {
        if case .supported(let dialect) = support {
            return dialect
        }
        return nil
    }

    /// The live rollout's `history_base`, set when it continues a reverted
    /// history.
    var historyBase: CodexHistoryBase? { meta?.historyBase }

    /// The base the lineage needs next: the oldest loaded segment's base,
    /// until the chain ends or a base cannot be read.
    var pendingHistoryBase: CodexHistoryBase? {
        guard dialect == .paginated, unavailableBaseOf == nil else { return nil }
        return (bases.last?.meta ?? meta)?.historyBase
    }

    /// Reads the dialect from line 1 when a tail window does not include
    /// it. The first `session_meta` seen, here or at offset 0, wins.
    mutating func setSessionMeta(_ line: ChatLine) {
        guard support == .pending else { return }
        ownCache()
        adopt(line)
        lineage = UUID()
        rebuildCache.clear()
    }

    /// Lines already fed are ignored, so a caller may resend an overlap.
    mutating func append(_ newLines: [ChatLine]) {
        let end = lines.last?.end ?? undecided.last?.end ?? 0
        receive(newLines.filter { $0.offset >= end }, atEnd: true)
    }

    mutating func prepend(_ newLines: [ChatLine]) {
        let start = lines.first?.offset ?? undecided.first?.offset ?? .max
        receive(newLines.filter { $0.end <= start }, atEnd: false)
    }

    /// Supplies the base named by `pendingHistoryBase`: the base file's
    /// lines over `[0, end_byte_offset)`. The boundary must fall exactly
    /// after a line whose ordinal is `end_ordinal_exclusive - 1`; otherwise,
    /// or when the lines are empty because the file is gone, the lineage
    /// stops there and the transcript shows that older history is
    /// unavailable.
    mutating func setBaseSegment(rolloutID baseID: String, path: String, lines baseLines: [ChatLine]) {
        guard let base = pendingHistoryBase, base.baseRolloutID == baseID else { return }
        let known = Set([rolloutID] + bases.map(\.rolloutID))
        if !known.contains(baseID), let segment = Self.baseSegment(base, rolloutID: baseID, path: path, lines: baseLines) {
            bases.append(segment)
            Self.foldDiagnostics(segment.lines, into: &baseDiagnostics)
        } else {
            unavailableBaseOf = bases.last?.rolloutID ?? rolloutID
        }
        ownCache()
        lineage = UUID()
        rebuildCache.clear()
    }

    func transcript(_ context: ChatProjectionContext) -> ChatTranscript {
        projection(context).transcript
    }

    /// The call's output from its item, end event or response line, decoded
    /// whatever its size: the caller already bounded the line.
    func output(of line: ChatLine, for tool: ChatToolActivity) -> ChatToolOutput? {
        guard let dialect else { return nil }
        var context = CodexRecordDecoder.Context(dialect: dialect, cwd: meta?.cwd)
        context.outputDecodeLimit = .max
        switch Self.decode(line, context: context).outcome.record {
        case .item(_, let item)?, .legacyItem(let item, _)?:
            guard case .tool(let snapshot) = item.content, snapshot.callID == tool.callID else { return nil }
            return .preview(snapshot.preview)
        case .callOutput(let output)?:
            return output.callID == tool.callID ? .preview(output.preview) : nil
        default:
            return nil
        }
    }

    func projection(_ context: ChatProjectionContext) -> CodexProjection {
        let canUseIncrementalProjection = !(context.windowStart > 0 && !bases.isEmpty)
        let combinedDiagnostics = ChatTranscriptDiagnostics(
            invalidLines: liveDiagnostics.invalidLines + baseDiagnostics.invalidLines,
            oversizedLines: liveDiagnostics.oversizedLines + baseDiagnostics.oversizedLines,
            unknownRecordTypes: liveDiagnostics.unknownRecordTypes.union(baseDiagnostics.unknownRecordTypes))

        struct FastHit: Sendable {
            let output: CodexTimelineProjector.Output
            let model: String?
            let effort: String?
            let ordinals: CodexOrdinalDiagnostics
        }
        let expectedLineage = lineage
        let expectedLineCount = lines.count
        if canUseIncrementalProjection,
            let fast = rebuildCache.storage.withLock({ slot -> FastHit? in
                guard let existing = slot,
                    existing.lineage == expectedLineage,
                    existing.liveLineCount == expectedLineCount,
                    let projection = existing.projection,
                    projection.canReuseUnchanged(timeline: existing.timeline, context: context)
                else { return nil }
                if projection.activity != context.activity {
                    slot?.projection?.activity = context.activity
                }
                return FastHit(
                    output: projection.output, model: existing.timeline.model, effort: existing.timeline.effort,
                    ordinals: existing.ordinals)
            })
        {
            var transcript = ChatTranscript(
                entries: fast.output.entries,
                needsOlderHistory: context.windowStart > 0 || pendingHistoryBase != nil,
                pendingRequests: fast.output.pendingRequests,
                recordedPrompts: fast.output.recordedPrompts,
                diagnostics: combinedDiagnostics,
                turns: fast.output.chatTurns,
                precedingTurnEnd: fast.output.precedingTurnEnd)
            transcript.model = fast.model
            transcript.effort = fast.effort
            return CodexProjection(
                transcript: transcript, turns: fast.output.turns, echoCandidates: fast.output.echoCandidates,
                ordinals: fast.ordinals)
        }

        var (built, firstDirtyTurnIndex) = resolvedState()

        let timeline: CodexTimeline
        if !canUseIncrementalProjection {
            // Older history sits above lines the window has not loaded yet.
            timeline = Self.liveOnly(built.timeline, rolloutID: rolloutID)
        } else {
            timeline = built.timeline
        }

        let nextProjection: CodexTimelineProjector.IncrementalProjection
        if canUseIncrementalProjection,
            var cachedProjection = built.projection
        {
            // Detach before mutating so projection arrays stay uniquely referenced.
            built.projection = nil
            if CodexTimelineProjector.tryExtend(
                &cachedProjection,
                timeline: timeline,
                firstDirtyTurnIndex: firstDirtyTurnIndex,
                context: context,
                liveRolloutID: rolloutID)
            {
                nextProjection = cachedProjection
            } else {
                nextProjection = CodexTimelineProjector.projectIncremental(
                    timeline, context: context, liveRolloutID: rolloutID)
            }
        } else {
            nextProjection = CodexTimelineProjector.projectIncremental(
                timeline, context: context, liveRolloutID: rolloutID)
        }

        if canUseIncrementalProjection {
            built.projection = nextProjection
        }
        let stored = built
        rebuildCache.storage.withLock { $0 = stored }

        let output = nextProjection.output
        var transcript = ChatTranscript(
            entries: output.entries, needsOlderHistory: context.windowStart > 0 || pendingHistoryBase != nil,
            pendingRequests: output.pendingRequests, recordedPrompts: output.recordedPrompts,
            diagnostics: combinedDiagnostics, turns: output.chatTurns, precedingTurnEnd: output.precedingTurnEnd)
        transcript.model = timeline.model
        transcript.effort = timeline.effort
        return CodexProjection(
            transcript: transcript, turns: output.turns, echoCandidates: output.echoCandidates, ordinals: stored.ordinals)
    }

    // MARK: Lines

    private mutating func receive(_ newLines: [ChatLine], atEnd: Bool) {
        let newLines = newLines.sorted { $0.offset < $1.offset }
        guard !newLines.isEmpty else { return }
        ownCache()
        let hadSupport = support
        if support == .pending, let head = newLines.first(where: { $0.offset == 0 }) {
            adopt(head)
        }
        switch support {
        case .pending:
            undecided = atEnd ? undecided + newLines : newLines + undecided
            return
        case .unsupported:
            return
        case .supported(let dialect):
            let decoded = newLines.map(decode)
            Self.foldDiagnostics(decoded, into: &liveDiagnostics)
            if atEnd {
                lines.append(contentsOf: decoded)
                if hadSupport == .supported(.paginated), dialect == .paginated {
                    return
                }
            } else {
                lines = decoded + lines
            }
        }
        lineage = UUID()
        rebuildCache.clear()
    }

    /// Reads the dialect from a `session_meta` line and decodes whatever
    /// waited for it.
    private mutating func adopt(_ line: ChatLine) {
        let (support, meta) = Self.detect(line)
        self.support = support
        self.meta = meta
        let waiting = undecided
        undecided = []
        if case .supported = support {
            let decoded = waiting.map(decode)
            Self.foldDiagnostics(decoded, into: &liveDiagnostics)
            lines = decoded + lines
        }
    }

    private func decode(_ line: ChatLine) -> CodexStoredLine {
        guard let dialect else {
            return CodexStoredLine(offset: line.offset, length: line.length, ordinal: nil, outcome: .invalid)
        }
        return Self.decode(line, context: CodexRecordDecoder.Context(dialect: dialect, cwd: meta?.cwd))
    }

    private static func decode(_ line: ChatLine, context: CodexRecordDecoder.Context) -> CodexStoredLine {
        autoreleasepool {
            var classification = CodexLineClassifier.classify(line.data)
            if classification.kind == .unclassified, line.data.count > CodexLineClassifier.prefixLimit {
                classification = CodexLineClassifier.classify(line.data, limit: line.data.count)
            }
            return CodexStoredLine(
                offset: line.offset, length: line.length, ordinal: classification.ordinal,
                outcome: CodexRecordDecoder.decode(line, as: classification, in: context))
        }
    }

    /// The dialect line 1 declares (docs/research/codex-rollout-format.md,
    /// "Dialect detection").
    static func detect(_ line: ChatLine) -> (support: CodexRolloutSupport, meta: CodexSessionMeta?) {
        let data = line.isTruncated ? CodexJSONPrefix.repaired(line.data) : line.data
        guard let data, let first = try? JSONDecoder().decode(CodexFirstLine.self, from: data) else {
            return (.unsupported(.noSessionMeta), nil)
        }
        if first.isPreEnvelope {
            return (.unsupported(.preEnvelope), nil)
        }
        guard first.type == "session_meta", let meta = first.payload else {
            return (.unsupported(.noSessionMeta), nil)
        }
        guard !meta.hasMalformedHistoryMode else { return (.unsupported(.unknownHistoryMode), meta) }
        switch meta.historyMode {
        case CodexHistoryMode.paginated?:
            return (.supported(.paginated), meta)
        case CodexHistoryMode.legacy?:
            return (.supported(.legacy), meta)
        case nil:
            // `history_mode` follows the large base instructions, so a cut
            // line may have lost it; only paginated lines carry ordinals.
            if line.isTruncated, CodexLineClassifier.classify(line.data).ordinal != nil {
                return (.supported(.paginated), meta)
            }
            return (.supported(.legacy), meta)
        default:
            return (.unsupported(.unknownHistoryMode), meta)
        }
    }

    // MARK: Lineage

    /// A base file's lines as a segment, or nil when they do not end
    /// exactly at the boundary the child recorded or are not a paginated
    /// rollout from its head.
    private static func baseSegment(
        _ base: CodexHistoryBase, rolloutID: String, path: String, lines: [ChatLine]
    ) -> CodexSegment? {
        let within = lines.filter { $0.end <= base.endByteOffset }.sorted { $0.offset < $1.offset }
        guard base.endOrdinalExclusive > 0, let head = within.first, head.offset == 0,
            within.last?.end == base.endByteOffset
        else { return nil }
        guard case (.supported(.paginated), let meta?) = detect(head) else { return nil }
        let context = CodexRecordDecoder.Context(dialect: .paginated, cwd: meta.cwd)
        let stored = within.map { decode($0, context: context) }
        let lastOrdinal = stored.last { $0.outcome.isAccepted && $0.ordinal != nil }?.ordinal
        guard lastOrdinal == base.endOrdinalExclusive - 1 else { return nil }
        return CodexSegment(
            rolloutID: rolloutID, path: path, meta: meta, lines: stored, endOrdinalExclusive: base.endOrdinalExclusive)
    }

    /// The timeline without base segments' entries, for a window that has
    /// not reached the live file's head.
    private static func liveOnly(_ timeline: CodexTimeline, rolloutID: String) -> CodexTimeline {
        CodexTimeline(
            turns: timeline.turns.compactMap { turn in
                var turn = turn
                turn.entries.removeAll { $0.rolloutID != rolloutID }
                if turn.ending?.rolloutID != rolloutID {
                    turn.ending = nil
                }
                return turn.entries.isEmpty && turn.ending == nil ? nil : turn
            },
            model: timeline.model,
            effort: timeline.effort)
    }

    // MARK: Rebuild

    private static func foldDiagnostics(
        _ batch: [CodexStoredLine], into diagnostics: inout ChatTranscriptDiagnostics
    ) {
        for line in batch {
            if line.outcome.isInvalid {
                diagnostics.invalidLines += 1
            }
            if line.outcome.isOversized {
                diagnostics.oversizedLines += 1
            }
            if let type = line.outcome.unknownType {
                diagnostics.unknownRecordTypes.insert(type)
            }
        }
    }

    /// Moves any cached state out of `rebuildCache` so incremental updates
    /// mutate Swift collections in place (refcount == 1) without O(N) COW copies.
    /// The caller (`projection(_:)`) writes the updated state back into `rebuildCache`.
    private func resolvedState() -> (state: BuiltState, firstDirtyTurnIndex: Int) {
        let taken: BuiltState? = rebuildCache.storage.withLock { slot in
            guard let existing = slot, existing.lineage == lineage else { return nil }
            slot = nil
            return existing
        }
        if var cached = taken {
            if cached.liveLineCount == lines.count {
                return (cached, cached.timeline.turns.count)
            }
            if dialect == .paginated,
                let meta,
                lines.count > cached.liveLineCount,
                var builder = cached.paginatedBuilder
            {
                cached.paginatedBuilder = nil
                cached.timeline = CodexTimeline()
                let liveHeader = CodexSegment(rolloutID: rolloutID, path: nil, meta: meta, lines: [])
                if let extended = builder.appendLiveLines(lines[cached.liveLineCount...], liveSegment: liveHeader) {
                    var timeline = extended.timeline
                    if let unavailableBaseOf {
                        timeline.leading = [
                            CodexTimelineEntry(
                                id: ChatEntryID("codex/\(unavailableBaseOf)/~history-unavailable"), sourceOffset: 0,
                                rolloutID: unavailableBaseOf, path: bases.last?.path,
                                content: .divider(ChatDivider(kind: .historyUnavailable)))
                        ]
                    }
                    let updated = BuiltState(
                        lineage: lineage,
                        liveLineCount: lines.count,
                        paginatedBuilder: builder,
                        timeline: timeline,
                        ordinals: extended.ordinals,
                        projection: cached.projection)
                    return (updated, extended.firstDirtyTurnIndex)
                }
            }
        }
        return (computeState(), 0)
    }

    private func computeState() -> BuiltState {
        guard let dialect, let meta else {
            return BuiltState(
                lineage: lineage, liveLineCount: lines.count, paginatedBuilder: nil,
                timeline: CodexTimeline(), ordinals: CodexOrdinalDiagnostics(), projection: nil)
        }
        let live = CodexSegment(rolloutID: rolloutID, path: nil, meta: meta, lines: lines)
        var timeline: CodexTimeline
        let ordinals: CodexOrdinalDiagnostics
        let paginatedBuilder: CodexPaginatedBuilder?
        switch dialect {
        case .paginated:
            let built = CodexPaginatedBuilder.buildIncremental(bases.reversed() + [live])
            paginatedBuilder = built.builder
            timeline = built.timeline
            ordinals = built.ordinals
        case .legacy:
            paginatedBuilder = nil
            timeline = CodexLegacyBuilder.build(live)
            ordinals = CodexOrdinalDiagnostics()
        }
        if let unavailableBaseOf {
            timeline.leading = [
                CodexTimelineEntry(
                    id: ChatEntryID("codex/\(unavailableBaseOf)/~history-unavailable"), sourceOffset: 0,
                    rolloutID: unavailableBaseOf, path: bases.last?.path,
                    content: .divider(ChatDivider(kind: .historyUnavailable)))
            ]
        }
        return BuiltState(
            lineage: lineage, liveLineCount: lines.count, paginatedBuilder: paginatedBuilder,
            timeline: timeline, ordinals: ordinals, projection: nil)
    }
}
