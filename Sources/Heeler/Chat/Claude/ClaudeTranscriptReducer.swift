import Foundation
import os

/// The Claude Code adapter: folds transcript lines into an index and projects
/// the conversation's current branch on demand.
///
/// Lines may arrive in any order (a tail window, then older pages, then
/// re-fed lines after a rewrite); the index converges on the same state
/// either way, so `append` and `prepend` differ only in what the follower
/// promises. Everything else happens in `transcript(_:)`, which is pure: the
/// branch is chosen again on every projection because a later line can
/// change it (a rewind, a second writer, a compaction), while linear tail
/// appends reuse an incremental projection checkpoint in O(k).
struct ClaudeTranscriptReducer: ChatTranscriptReducer {
    enum Role: Sendable, Equatable {
        /// A session's own transcript, where sidechain and team records are
        /// someone else's.
        case main
        /// A subagent's file, where every record is a sidechain.
        case subagent
    }

    /// Bumped whenever the same lines start projecting to different entries,
    /// so a device cache written by an older build is dropped instead of
    /// mixed with new entries.
    static let revision = 19

    private final class ProjectionCache: Sendable {
        let storage = OSAllocatedUnfairLock<ClaudeTranscriptProjection.IncrementalState?>(initialState: nil)

        func copy() -> ProjectionCache {
            let clone = ProjectionCache()
            let current = storage.withLock { $0 }
            clone.storage.withLock { $0 = current }
            return clone
        }

        func clear() {
            storage.withLock { $0 = nil }
        }
    }

    let role: Role
    /// The file being read, whose sidecar directory holds the outputs
    /// Claude Code spills; nil reads none of them.
    let transcriptPath: String?
    private(set) var index = ClaudeTranscriptIndex()
    private var projectionCache = ProjectionCache()

    init(role: Role = .main, transcriptPath: String? = nil) {
        self.role = role
        self.transcriptPath = transcriptPath
    }

    private mutating func ownCache() {
        if !isKnownUniquelyReferenced(&projectionCache) {
            projectionCache = projectionCache.copy()
        }
    }

    mutating func append(_ lines: [ChatLine]) {
        guard !lines.isEmpty else { return }
        ownCache()
        let beforeLineage = index.lineage
        for line in lines {
            index.apply(line)
        }
        if index.lineage != beforeLineage {
            projectionCache.clear()
        }
    }

    mutating func prepend(_ lines: [ChatLine]) {
        guard !lines.isEmpty else { return }
        ownCache()
        let beforeLineage = index.lineage
        for line in lines {
            index.apply(line)
        }
        if index.lineage != beforeLineage {
            projectionCache.clear()
        }
    }

    func trimOffset(maxCount: Int, maxBytes: Int) -> UInt64? {
        index.trimOffset(maxCount: maxCount, maxBytes: maxBytes)
    }

    mutating func drop(before offset: UInt64) {
        ownCache()
        projectionCache.clear()
        index.drop(before: offset)
    }

    func evictOffset(maxCount: Int, maxBytes: Int) -> UInt64? {
        index.evictOffset(maxCount: maxCount, maxBytes: maxBytes)
    }

    mutating func drop(from offset: UInt64) {
        ownCache()
        projectionCache.clear()
        index.drop(from: offset)
    }

    /// The current branch. With the file's head loaded, a missing parent is
    /// a line that could not be read, and the walk bridges it; in a tail
    /// window it is where an older page continues.
    func chain(_ context: ChatProjectionContext) -> ClaudeChain {
        if let cached = projectionCache.storage.withLock({ state -> ClaudeChain? in
            guard let state,
                state.lineage == index.lineage,
                state.recordCount == index.recordsByPosition.count,
                (state.windowStart == 0) == (context.windowStart == 0)
            else { return nil }
            return state.chain
        }) {
            return cached
        }
        return ClaudeChainResolver.resolve(index, role: role, bridgesMissingParents: context.windowStart == 0)
    }

    func transcript(_ context: ChatProjectionContext) -> ChatTranscript {
        enum CacheAction: Sendable {
            case hit(ChatTranscript)
            case mutate(ClaudeTranscriptProjection.IncrementalState)
            case miss
        }
        // Return exact hits and no-op activity flips in O(1) without detaching or
        // copying arrays; detach (`slot = nil`) only when mutating so refcount stays 1.
        let action: CacheAction = projectionCache.storage.withLock { slot in
            guard let state = slot,
                state.lineage == index.lineage,
                state.windowStart == context.windowStart
            else { return .miss }
            if state.version == index.version {
                if state.canReuseTranscriptUnchanged(for: context.activity) {
                    if state.activity != context.activity {
                        slot?.activity = context.activity
                    }
                    return .hit(state.cachedTranscript)
                }
                slot = nil
                return .mutate(state)
            }
            slot = nil
            return .mutate(state)
        }
        switch action {
        case .hit(let transcript):
            return transcript
        case .mutate(var state):
            if state.applyActivityChange(to: context.activity) {
                if state.version == index.version {
                    let updated = state
                    projectionCache.storage.withLock { $0 = updated }
                    return updated.cachedTranscript
                }
                if state.recordCount == index.recordsByPosition.count {
                    state.refreshMetadata(from: index, role: role)
                    let updated = state
                    projectionCache.storage.withLock { $0 = updated }
                    return updated.cachedTranscript
                }
                // Drop cachedTranscript's duplicate references to entries/turns/prompts
                // before mutating so Swift arrays stay uniquely referenced.
                state.cachedTranscript = ChatTranscript()
                if ClaudeTranscriptProjection.tryExtend(&state, index: index, role: role) {
                    let updated = state
                    projectionCache.storage.withLock { $0 = updated }
                    return updated.cachedTranscript
                }
            }
        case .miss:
            break
        }
        let resolvedChain = ClaudeChainResolver.resolve(
            index, role: role, bridgesMissingParents: context.windowStart == 0)
        let built = ClaudeTranscriptProjection.buildIncrementalState(
            index: index, chain: resolvedChain, role: role, context: context, transcriptPath: transcriptPath)
        projectionCache.storage.withLock { $0 = built }
        return built.cachedTranscript
    }

    /// The result record's output for the call, built as its row's preview
    /// is. A call whose record is not indexed (an older page not loaded)
    /// builds it from the tool's name alone.
    func output(of line: ChatLine, for tool: ChatToolActivity) -> ChatToolOutput? {
        guard let callID = tool.callID, case .record(let record) = ClaudeLine.decode(line) else { return nil }
        let use =
            index.records.values.lazy.flatMap(\.toolUses).first { $0.id == callID }
            ?? ClaudeToolUse(id: callID, name: tool.name, input: ClaudeToolInput())
        switch ClaudeTranscriptProjection.output(of: use, in: record) {
        case .file(let path, let fallback, let fileChanges)?:
            return isSpilledOutput(path)
                ? .file(path, fallback: fallback, fileChanges: fileChanges) : .preview(fallback, fileChanges: fileChanges)
        case let output:
            return output
        }
    }

    /// Claude Code spills a long output into `tool-results` beside the
    /// transcript (`<session>/tool-results/`); no other file is read.
    private func isSpilledOutput(_ path: String) -> Bool {
        guard let transcriptPath, transcriptPath.hasSuffix(".jsonl"), RemoteFilePath.isAcceptable(path) else {
            return false
        }
        return path.hasPrefix(String(transcriptPath.dropLast(".jsonl".count)) + "/tool-results/")
    }

    /// The form a sent prompt and a recorded one are compared in
    /// (docs/research/claude-code-transcript-format.md, "Prompt recording and
    /// echo matching"): NFC, LF line ends, `<pasted_content>` unwrapped,
    /// trimmed. Claude Code trims what it records, and Heeler appends a space
    /// when it sends.
    static func echoKey(_ text: String) -> String {
        let unified = text.precomposedStringWithCanonicalMapping
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        return ClaudeUserText.unwrappingPastedContent(unified).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
