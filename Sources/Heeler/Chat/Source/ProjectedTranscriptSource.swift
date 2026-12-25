import Foundation
import os

/// A `ChatTranscriptSource` backed by the Mac Host Helper's projected transcript index
/// (`/v1/health`, `/v1/tail`, `/v1/page`, `/v1/since`, `/v1/blob`), with automatic fallback
/// to `TranscriptFollower` SFTP reads whenever the index is unavailable or fails.
struct ProjectedTranscriptSource: ChatTranscriptSource {
    enum Mode: Sendable {
        case uninitialized
        case projected(ProjectedState)
        case sftp(TranscriptFollower)
    }

    /// Bounded O(1) FIFO ring buffer for tracking unanswered Claude `tool_use` IDs.
    /// Returns `false` on overflow so callers fall back losslessly to raw SFTP.
    struct BoundedToolUseQueue: Sendable {
        static let defaultCapacity = 256

        private struct Entry: Sendable {
            let seq: Int
            let id: String
        }

        let capacity: Int
        private var ring: [Entry?] = []
        private var head = 0
        private(set) var count = 0

        init(capacity: Int = defaultCapacity) {
            self.capacity = max(1, capacity)
        }

        var isEmpty: Bool { count == 0 }

        @discardableResult
        mutating func enqueue(_ id: String, seq: Int) -> Bool {
            guard count < capacity else { return false }
            if ring.isEmpty {
                ring = Array(repeating: nil, count: capacity)
            }
            let tail = (head + count) % capacity
            ring[tail] = Entry(seq: seq, id: id)
            count += 1
            return true
        }

        mutating func dequeue() -> String? {
            guard count > 0 else { return nil }
            let entry = ring[head]
            ring[head] = nil
            head = (head + 1) % capacity
            count -= 1
            return entry?.id
        }

        mutating func removeAll(whereSeqLessThan minSeq: Int) {
            while count > 0, let entry = ring[head], entry.seq < minSeq {
                ring[head] = nil
                head = (head + 1) % capacity
                count -= 1
            }
        }

        mutating func removeAll() {
            ring.removeAll(keepingCapacity: false)
            head = 0
            count = 0
        }
    }

    struct ProjectedState: Sendable {
        var path: String
        var head: Data
        var fileSize: UInt64
        var totalRows: Int
        var nextAfterSeq: Int
        var oldestLoadedSeq: Int?
        var hasOlderRows: Bool
        var hasUnread: Bool
        var readOffset: UInt64
        var oldestByteOffset: UInt64
        var rowsLoadedInSearch: Int = 0
        var hasLoadedOlder: Bool = false
        var hasEvictedToolUseIDs: Bool = false
        var rowsBySeq: [Int: ProjectedTranscriptRow] = [:]
        var rawByteLengthsByOffset: [UInt64: UInt64] = [:]
        var synthesizedToolUseIDsByOffset: [UInt64: [String]] = [:]
        var pendingClaudeToolUseIDs = BoundedToolUseQueue()
        var lastTailConvertedSeq: Int? = nil

        mutating func forgetRow(seq: Int) {
            guard let removed = rowsBySeq.removeValue(forKey: seq) else { return }
            rawByteLengthsByOffset.removeValue(forKey: removed.byteOff)
            synthesizedToolUseIDsByOffset.removeValue(forKey: removed.byteOff)
        }

        mutating func rebuildPendingClaudeToolUseIDs(from remaining: [ProjectedTranscriptRow]) {
            pendingClaudeToolUseIDs.removeAll()
            var prevSeq: Int?
            for row in remaining {
                if let prev = prevSeq, prev == Int.max || row.seq != prev + 1 {
                    pendingClaudeToolUseIDs.removeAll()
                }
                prevSeq = row.seq
                let normalizedRole = (row.role ?? row.type ?? "system").lowercased()
                let rawType = (row.type ?? normalizedRole).lowercased()
                if rawType == "user" || normalizedRole == "user" {
                    let resultCount = (row.tools ?? []).filter { $0.name == "tool_result" }.count
                    if resultCount == 0 {
                        pendingClaudeToolUseIDs.removeAll()
                    } else {
                        for _ in 0..<resultCount { _ = pendingClaudeToolUseIDs.dequeue() }
                    }
                } else if rawType == "assistant" || normalizedRole == "assistant" {
                    for idx in (row.tools ?? []).indices {
                        pendingClaudeToolUseIDs.enqueue("proj-call-\(row.seq + 1)-\(idx)", seq: row.seq)
                    }
                }
            }
            lastTailConvertedSeq = remaining.last?.seq
        }
    }

    static let defaultMaxRetainedRows = 4_000

    let program: ChatProgram
    let sessionID: String
    let directoriesProvider: @Sendable () -> [String]
    let transcriptRoot: String?
    let explicitPath: String?
    let cachedPathHint: String?
    let resolveCachedPathHint: (@Sendable () async -> String?)?
    let resolveClient: @Sendable () async -> ProjectedTranscriptClient?
    let fallbackLimits: TranscriptFollower.Limits
    let fallbackIdentity: TranscriptFollower.Identity?
    let tailLimit: Int
    let pageLimit: Int
    let sinceLimit: Int
    let maxRetainedRows: Int

    private(set) var mode: Mode = .uninitialized
    private var resolvedPath: String?
    private var forceSFTP = false

    init(
        program: ChatProgram,
        sessionID: String,
        directories: [String] = [],
        directoriesProvider: (@Sendable () -> [String])? = nil,
        transcriptRoot: String? = nil,
        explicitPath: String? = nil,
        cachedPathHint: String? = nil,
        resolveCachedPathHint: (@Sendable () async -> String?)? = nil,
        client: ProjectedTranscriptClient,
        fallbackLimits: TranscriptFollower.Limits = TranscriptFollower.Limits(),
        fallbackIdentity: TranscriptFollower.Identity? = nil,
        tailLimit: Int = 250,
        pageLimit: Int = 300,
        sinceLimit: Int = 400,
        maxRetainedRows: Int = defaultMaxRetainedRows
    ) {
        self.init(
            program: program,
            sessionID: sessionID,
            directories: directories,
            directoriesProvider: directoriesProvider,
            transcriptRoot: transcriptRoot,
            explicitPath: explicitPath,
            cachedPathHint: cachedPathHint,
            resolveCachedPathHint: resolveCachedPathHint,
            resolveClient: { client },
            fallbackLimits: fallbackLimits,
            fallbackIdentity: fallbackIdentity,
            tailLimit: tailLimit,
            pageLimit: pageLimit,
            sinceLimit: sinceLimit,
            maxRetainedRows: maxRetainedRows
        )
    }

    init(
        program: ChatProgram,
        sessionID: String,
        directories: [String] = [],
        directoriesProvider: (@Sendable () -> [String])? = nil,
        transcriptRoot: String? = nil,
        explicitPath: String? = nil,
        cachedPathHint: String? = nil,
        resolveCachedPathHint: (@Sendable () async -> String?)? = nil,
        resolveClient: @escaping @Sendable () async -> ProjectedTranscriptClient?,
        fallbackLimits: TranscriptFollower.Limits = TranscriptFollower.Limits(),
        fallbackIdentity: TranscriptFollower.Identity? = nil,
        tailLimit: Int = 250,
        pageLimit: Int = 300,
        sinceLimit: Int = 400,
        maxRetainedRows: Int = defaultMaxRetainedRows
    ) {
        self.program = program
        self.sessionID = sessionID
        self.directoriesProvider = directoriesProvider ?? { directories }
        self.transcriptRoot = transcriptRoot
        self.explicitPath = explicitPath
        self.cachedPathHint = cachedPathHint
        self.resolveCachedPathHint = resolveCachedPathHint
        self.resolveClient = resolveClient
        self.fallbackLimits = fallbackLimits
        self.fallbackIdentity = fallbackIdentity
        self.tailLimit = max(1, tailLimit)
        self.pageLimit = max(1, pageLimit)
        self.sinceLimit = max(1, sinceLimit)
        self.maxRetainedRows = max(1, maxRetainedRows)
        self.resolvedPath = explicitPath
    }

    var isUsingProjectedIndex: Bool {
        if case .projected = mode { return true }
        return false
    }

    var currentAfterCursor: Int? {
        if case .projected(let state) = mode { return state.nextAfterSeq }
        return nil
    }

    // MARK: - ChatTranscriptSource

    var path: String {
        switch mode {
        case .projected(let state): state.path
        case .sftp(let follower): follower.path
        case .uninitialized: resolvedPath ?? explicitPath ?? ""
        }
    }

    var head: Data? {
        switch mode {
        case .projected(let state): state.head
        case .sftp(let follower): follower.head
        case .uninitialized: nil
        }
    }

    var savedTailAnchor: Data? {
        switch mode {
        case .sftp(let follower): follower.savedTailAnchor
        case .projected, .uninitialized: nil
        }
    }

    var readOffset: UInt64 {
        switch mode {
        case .projected(let state): state.readOffset
        case .sftp(let follower): follower.readOffset
        case .uninitialized: 0
        }
    }

    var hasUnreadRecords: Bool {
        switch mode {
        case .projected(let state): state.hasUnread
        case .sftp(let follower): follower.hasUnreadRecords
        case .uninitialized: false
        }
    }

    var windowStart: UInt64? {
        switch mode {
        case .projected(let state):
            if !state.hasOlderRows || (state.oldestLoadedSeq ?? 0) == 0 {
                return 0
            }
            return max(1, state.oldestByteOffset)
        case .sftp(let follower):
            return follower.windowStart
        case .uninitialized:
            return nil
        }
    }

    var hasOlder: Bool {
        switch mode {
        case .projected(let state):
            return state.hasOlderRows && (state.oldestLoadedSeq ?? 0) > 0
        case .sftp(let follower):
            return follower.hasOlder
        case .uninitialized:
            return false
        }
    }

    var olderPageLengths: (first: Int, maximum: Int) {
        switch mode {
        case .sftp(let follower): follower.olderPageLengths
        case .projected, .uninitialized: (fallbackLimits.olderPage, fallbackLimits.olderSearchPage)
        }
    }

    var automaticOlderSearch: Int? { fallbackLimits.automaticOlderSearch }

    var olderSearchExhausted: Bool {
        switch mode {
        case .projected(let state):
            // Allow generous backward search via compact index pages.
            return state.rowsLoadedInSearch >= 5_000
        case .sftp(let follower):
            return follower.olderSearchExhausted
        case .uninitialized:
            return false
        }
    }

    mutating func beginOlderSearch() {
        switch mode {
        case .projected(var state):
            state.rowsLoadedInSearch = 0
            mode = .projected(state)
        case .sftp(var follower):
            follower.beginOlderSearch()
            mode = .sftp(follower)
        case .uninitialized:
            break
        }
    }

    mutating func open(_ files: ChatHostFiles) async throws -> [ChatLine]? {
        if !forceSFTP, let client = await resolveClient(), await client.isAvailable() {
            // Fast path when an acceptable path hint or explicit path is known:
            // try /v1/tail directly with zero SFTP locate calls.
            let rawCandidate: String?
            if let known = explicitPath ?? resolvedPath ?? cachedPathHint {
                rawCandidate = known
            } else {
                rawCandidate = await resolveCachedPathHint?()
            }
            let candidate: String?
            if let explicitPath, !Self.isAcceptableTranscriptPath(explicitPath, for: program) {
                resolvedPath = nil
                candidate = nil
            } else if let rawCandidate, Self.isAcceptableTranscriptPath(rawCandidate, for: program) {
                candidate = rawCandidate
            } else {
                if explicitPath == nil { resolvedPath = nil }
                candidate = nil
            }

            if let candidate {
                if ProjectedSFTPFallbackPaths.isMarked(client: client, path: candidate) {
                    if usesVerbatimRawHydration {
                        // Always route .omp/.pi/.codex SFTP fallbacks through the locator
                        // so .jsonl suffix, regular-file, and header verification hold.
                        resolvedPath = nil
                    } else if let lines = try await openSFTP(files, resolvedPath: candidate) {
                        forceSFTP = true
                        return lines
                    } else if explicitPath != nil {
                        forceSFTP = true
                        return nil
                    } else {
                        // Marked cached hint moved or vanished; locate afresh below.
                        resolvedPath = nil
                    }
                } else {
                    do {
                        return try await openProjected(at: candidate, client: client)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        try Task.checkCancellation()
                        if case ProjectedTranscriptClientError.httpStatus(404, _) = error, explicitPath == nil {
                            // Cached hint may have moved (e.g. Claude /cd); locate afresh below.
                            resolvedPath = nil
                        } else if case ProjectedTranscriptClientError.httpStatus(404, _) = error,
                            program == .omp || program == .pi
                        {
                            // OMP/Pi names its session file at startup but writes it only on the first
                            // reply. Do not blacklist the path from the projected index for 5 minutes.
                            return nil
                        } else if Self.shouldFallbackToSFTP(error) {
                            ProjectedSFTPFallbackPaths.mark(client: client, path: candidate)
                            if usesVerbatimRawHydration {
                                // Route .omp/.pi/.codex SFTP fallback through locateTranscriptPath
                                // rather than failing open on an unverified candidate path.
                                resolvedPath = nil
                            } else if let lines = try await openSFTP(files, resolvedPath: candidate) {
                                forceSFTP = true
                                return lines
                            } else if explicitPath != nil {
                                forceSFTP = true
                                return nil
                            } else {
                                resolvedPath = nil
                            }
                        } else {
                            throw Self.retryableTransportError(from: error)
                        }
                    }
                }
            }

            let locatedPath = try await locateTranscriptPath(files)
            if ProjectedSFTPFallbackPaths.isMarked(client: client, path: locatedPath) {
                forceSFTP = true
                return try await openSFTP(files, resolvedPath: locatedPath)
            }
            do {
                return try await openProjected(at: locatedPath, client: client)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                if case ProjectedTranscriptClientError.httpStatus(404, _) = error,
                    program == .omp || program == .pi
                {
                    return nil
                }
                if Self.shouldFallbackToSFTP(error) {
                    ProjectedSFTPFallbackPaths.mark(client: client, path: locatedPath)
                    forceSFTP = true
                    return try await openSFTP(files, resolvedPath: locatedPath)
                }
                throw Self.retryableTransportError(from: error)
            }
        }

        let locatedPath: String
        if !usesVerbatimRawHydration,
           let known = explicitPath ?? resolvedPath,
           Self.isAcceptableTranscriptPath(known, for: program)
        {
            locatedPath = known
        } else {
            locatedPath = try await locateTranscriptPath(files)
        }
        return try await openSFTP(files, resolvedPath: locatedPath)
    }

    mutating func poll(_ files: ChatHostFiles) async throws -> TranscriptFollower.Change {
        switch mode {
        case .uninitialized:
            guard let lines = try await open(files) else { return .missing }
            return .reset(lines, replaced: true)

        case .sftp(var follower):
            let change = try await follower.poll(files)
            mode = .sftp(follower)
            return change

        case .projected(var state):
            guard let client = await resolveClient() else {
                return try await fallbackPollToSFTP(files, path: state.path)
            }
            do {
                let since = try await client.since(path: state.path, after: state.nextAfterSeq, limit: sinceLimit)
                if since.reset {
                    guard let tailLines = try await openProjected(at: state.path, client: client) else {
                        return .missing
                    }
                    return .reset(tailLines, replaced: true)
                }

                let newRows = since.rows
                    .filter { $0.seq > state.nextAfterSeq }
                    .sorted { $0.seq < $1.seq }

                state.fileSize = max(state.fileSize, since.fileSize)
                state.totalRows = max(state.totalRows, since.totalRows)

                if newRows.isEmpty {
                    state.nextAfterSeq = max(state.nextAfterSeq, since.nextAfterCursor)
                    state.readOffset = max(state.readOffset, state.fileSize)
                    state.hasUnread = false
                    mode = .projected(state)
                    return .unchanged
                }

                var maxRowEnd: UInt64 = 0
                for row in newRows {
                    guard let nextOffset = Self.checkedRowNextOffset(row) else {
                        throw ProjectedTranscriptClientError.invalidResponse
                    }
                    maxRowEnd = max(maxRowEnd, nextOffset)
                }

                let lines: [ChatLine]
                if usesVerbatimRawHydration {
                    guard let rawLines = try await hydrateRawWindowRows(newRows, in: state, client: client) else {
                        ProjectedSFTPFallbackPaths.mark(client: client, path: state.path)
                        forceSFTP = true
                        return try await fallbackPollToSFTP(files, path: state.path)
                    }
                    lines = convertVerbatimRows(newRows, into: &state, rawBySeq: rawLines)
                } else {
                    let hydrated = try await hydrateOpenGatedTailRows(newRows, in: state, client: client)
                    lines = try convertRows(newRows, into: &state, hydratedBySeq: hydrated)
                }
                state.nextAfterSeq = max(state.nextAfterSeq, newRows.last?.seq ?? since.nextAfterCursor)
                state.readOffset = max(state.readOffset, maxRowEnd, state.fileSize)
                state.hasUnread = newRows.count >= sinceLimit
                    && state.nextAfterSeq < Int.max
                    && (state.nextAfterSeq + 1) < state.totalRows
                mode = .projected(state)
                return .appended(lines)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                if Self.shouldFallbackToSFTP(error) {
                    ProjectedSFTPFallbackPaths.mark(client: client, path: state.path)
                    forceSFTP = true
                    return try await fallbackPollToSFTP(files, path: state.path)
                }
                throw Self.retryableTransportError(from: error)
            }
        }
    }

    mutating func loadOlder(
        _ files: ChatHostFiles,
        length: Int?,
        limit: Int?
    ) async throws -> TranscriptFollower.OlderPage {
        switch mode {
        case .uninitialized:
            return .missing

        case .sftp(var follower):
            let page = try await follower.loadOlder(files, length: length, limit: limit)
            mode = .sftp(follower)
            return page

        case .projected(var state):
            guard state.hasOlderRows, let before = state.oldestLoadedSeq, before > 0 else {
                state.hasOlderRows = false
                mode = .projected(state)
                return .headReached
            }
            guard let client = await resolveClient() else {
                return .rewritten
            }
            do {
                let response = try await client.page(path: state.path, before: before, limit: pageLimit)
                let olderRows = response.rows
                    .filter { $0.seq < before }
                    .sorted { $0.seq < $1.seq }

                if olderRows.isEmpty && !response.hasMore {
                    state.hasOlderRows = false
                    state.oldestLoadedSeq = 0
                    state.oldestByteOffset = 0
                    mode = .projected(state)
                    return .headReached
                }
                if olderRows.isEmpty {
                    state.hasOlderRows = false
                    mode = .projected(state)
                    return .headReached
                }
                for row in olderRows {
                    guard Self.checkedRowNextOffset(row) != nil else {
                        throw ProjectedTranscriptClientError.invalidResponse
                    }
                }

                state.hasLoadedOlder = true
                let lines: [ChatLine]
                if usesVerbatimRawHydration {
                    guard let rawLines = try await hydrateRawWindowRows(olderRows, in: state, client: client) else {
                        ProjectedSFTPFallbackPaths.mark(client: client, path: state.path)
                        forceSFTP = true
                        return .rewritten
                    }
                    lines = convertVerbatimRows(olderRows, into: &state, rawBySeq: rawLines, evictOldest: false)
                } else {
                    lines = try convertRows(olderRows, into: &state, updatesTailToolQueue: false)
                }
                state.oldestLoadedSeq = olderRows.first?.seq ?? state.oldestLoadedSeq
                state.oldestByteOffset = olderRows.first?.byteOff ?? state.oldestByteOffset
                state.hasOlderRows = response.hasMore && (state.oldestLoadedSeq ?? 0) > 0
                state.rowsLoadedInSearch += olderRows.count
                mode = .projected(state)
                return .lines(lines)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                if Self.shouldFallbackToSFTP(error) {
                    ProjectedSFTPFallbackPaths.mark(client: client, path: state.path)
                    forceSFTP = true
                    if case ProjectedTranscriptClientError.httpStatus(let code, _) = error,
                       code == 403 || code == 404
                    {
                        // Path-specific refusal or missing page: switch this path to SFTP
                        // while keeping the projected client available for other sessions.
                    } else {
                        await client.markUnavailable()
                    }
                    return .rewritten
                }
                throw Self.retryableTransportError(from: error)
            }
        }
    }

    mutating func dropWindow(before offset: UInt64) {
        switch mode {
        case .sftp(var follower):
            follower.dropWindow(before: offset)
            mode = .sftp(follower)
        case .projected(var state):
            let keptRows = state.rowsBySeq.values
                .filter { $0.byteOff >= offset }
                .sorted { $0.seq < $1.seq }
            guard let firstKept = keptRows.first else { return }
            let droppedSeqs = state.rowsBySeq.values.filter { $0.byteOff < offset }.map(\.seq)
            for seq in droppedSeqs {
                state.forgetRow(seq: seq)
            }
            state.pendingClaudeToolUseIDs.removeAll(whereSeqLessThan: firstKept.seq)
            state.oldestLoadedSeq = firstKept.seq
            state.oldestByteOffset = firstKept.byteOff
            state.hasOlderRows = firstKept.seq > 0
            mode = .projected(state)
        case .uninitialized:
            break
        }
    }

    mutating func detachTail(at offset: UInt64) {
        switch mode {
        case .sftp(var follower):
            follower.detachTail(at: offset)
            mode = .sftp(follower)
        case .projected(var state):
            let droppedSeqs = state.rowsBySeq.values.filter { $0.byteOff >= offset }.map(\.seq)
            for seq in droppedSeqs {
                state.forgetRow(seq: seq)
            }
            let remaining = state.rowsBySeq.values.sorted { $0.seq < $1.seq }
            if program == .claude {
                state.rebuildPendingClaudeToolUseIDs(from: remaining)
            } else {
                state.pendingClaudeToolUseIDs.removeAll()
                state.lastTailConvertedSeq = remaining.last?.seq
            }
            state.nextAfterSeq = remaining.last?.seq ?? ((state.oldestLoadedSeq ?? 0) > 0 ? (state.oldestLoadedSeq ?? 1) - 1 : -1)
            state.readOffset = offset
            mode = .projected(state)
        case .uninitialized:
            break
        }
    }

    mutating func loadNewer(_ files: ChatHostFiles, length: Int, until end: UInt64) async throws -> [ChatLine]? {
        switch mode {
        case .sftp(var follower):
            let lines = try await follower.loadNewer(files, length: length, until: end)
            mode = .sftp(follower)
            return lines
        case .projected(var state):
            guard let client = await resolveClient() else { return nil }
            let since = try await client.since(path: state.path, after: state.nextAfterSeq, limit: sinceLimit)
            if since.reset { return nil }
            let bounded = since.rows
                .filter { $0.seq > state.nextAfterSeq && $0.byteOff < end }
                .sorted { $0.seq < $1.seq }
            if bounded.isEmpty {
                state.readOffset = min(end, max(state.readOffset, since.fileSize))
                mode = .projected(state)
                return []
            }
            var maxRowEnd: UInt64 = 0
            for row in bounded {
                guard let nextOffset = Self.checkedRowNextOffset(row) else {
                    return nil
                }
                maxRowEnd = max(maxRowEnd, nextOffset)
            }
            let lines: [ChatLine]
            if usesVerbatimRawHydration {
                guard let rawLines = try await hydrateRawWindowRows(bounded, in: state, client: client) else {
                    ProjectedSFTPFallbackPaths.mark(client: client, path: state.path)
                    forceSFTP = true
                    return nil
                }
                lines = convertVerbatimRows(bounded, into: &state, rawBySeq: rawLines)
            } else {
                do {
                    lines = try convertRows(bounded, into: &state)
                } catch {
                    ProjectedSFTPFallbackPaths.mark(client: client, path: state.path)
                    forceSFTP = true
                    return nil
                }
            }
            state.nextAfterSeq = bounded.last?.seq ?? state.nextAfterSeq
            state.readOffset = max(state.readOffset, maxRowEnd)
            mode = .projected(state)
            return lines
        case .uninitialized:
            return nil
        }
    }

    mutating func resumeTail() {
        switch mode {
        case .sftp(var follower):
            follower.resumeTail()
            mode = .sftp(follower)
        case .projected, .uninitialized:
            break
        }
    }

    func line(at reference: ChatOutputReference, files: ChatHostFiles) async throws -> ChatLine? {
        switch mode {
        case .sftp(let follower):
            return try await follower.line(at: reference, files: files)

        case .projected(let state):
            let targetPath = reference.path ?? state.path
            guard RemoteFilePath.isAcceptable(targetPath) else { return nil }
            let isPrimaryFile = reference.path == nil || reference.path == state.path
            let rawLength: UInt64
            if isPrimaryFile, let recorded = state.rawByteLengthsByOffset[reference.offset] {
                rawLength = recorded
            } else {
                guard reference.length >= 0 else { return nil }
                rawLength = UInt64(reference.length)
            }
            guard rawLength <= ProjectedGzipCodec.maxBlobBytes else {
                throw ChatToolOutputFailure.tooLong
            }
            guard let readEnd = Self.checkedAdd(reference.offset, rawLength) else {
                return nil
            }

            if let client = await resolveClient() {
                do {
                    let blob = try await client.blob(path: targetPath, offset: reference.offset, length: rawLength)
                    let trimmed = Self.trimTrailingNewlines(blob)
                    let expectedIDs: [String]?
                    if program == .claude, isPrimaryFile {
                        if let cached = state.synthesizedToolUseIDsByOffset[reference.offset], !cached.isEmpty {
                            expectedIDs = cached
                        } else if state.hasEvictedToolUseIDs {
                            expectedIDs = try await recoverEvictedClaudeToolResultIDs(
                                atOffset: reference.offset, in: state, client: client)
                        } else {
                            expectedIDs = nil
                        }
                    } else {
                        expectedIDs = nil
                    }
                    let finalData: Data
                    if let expectedIDs, !expectedIDs.isEmpty {
                        finalData = Self.alignClaudeToolResultIDs(in: trimmed, to: expectedIDs)
                    } else {
                        finalData = trimmed
                    }
                    return ChatLine(offset: reference.offset, data: finalData)
                } catch is CancellationError {
                    throw CancellationError()
                } catch ProjectedTranscriptClientError.blobTooLarge {
                    throw ChatToolOutputFailure.tooLong
                } catch {
                    try Task.checkCancellation()
                    if case ProjectedTranscriptClientError.httpStatus(403, _) = error, !isPrimaryFile {
                        // Never fail open to SFTP when the Host Helper rejects an external reference.path.
                        return nil
                    }
                    if !Self.shouldFallbackToSFTP(error) {
                        throw error
                    }
                }
            }

            guard let data = try await files.read(
                path: targetPath,
                from: reference.offset,
                to: readEnd,
                chunk: 256 << 10
            ), UInt64(data.count) == rawLength else {
                return nil
            }
            let trimmed = Self.trimTrailingNewlines(data)
            let finalData: Data
            if program == .claude,
               isPrimaryFile,
               let expectedIDs = state.synthesizedToolUseIDsByOffset[reference.offset],
               !expectedIDs.isEmpty
            {
                finalData = Self.alignClaudeToolResultIDs(in: trimmed, to: expectedIDs)
            } else {
                finalData = trimmed
            }
            return ChatLine(offset: reference.offset, data: finalData)

        case .uninitialized:
            return nil
        }
    }

    func hydrateBlob(_ ref: ProjectedBlobRef, files: ChatHostFiles) async throws -> Data {
        guard let targetPath = resolvedPath ?? (path.isEmpty ? nil : path),
              RemoteFilePath.isAcceptable(targetPath)
        else {
            throw ProjectedTranscriptClientError.invalidURL
        }
        guard ref.length <= ProjectedGzipCodec.maxBlobBytes else {
            throw ProjectedTranscriptClientError.blobTooLarge(ref.length)
        }
        guard let readEnd = Self.checkedAdd(ref.offset, ref.length) else {
            throw ProjectedTranscriptClientError.invalidResponse
        }
        if let client = await resolveClient(), await client.isAvailable() {
            do {
                return try await client.blob(path: targetPath, offset: ref.offset, length: ref.length)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                if !Self.shouldFallbackToSFTP(error) { throw Self.retryableTransportError(from: error) }
            }
        }
        guard let data = try await files.read(
            path: targetPath,
            from: ref.offset,
            to: readEnd,
            chunk: 256 << 10
        ) else {
            throw ProjectedTranscriptClientError.unavailable
        }
        return data
    }

    // MARK: - Open / Fallback Helpers

    private mutating func openProjected(at filePath: String, client: ProjectedTranscriptClient) async throws -> [ChatLine]? {
        guard Self.isAcceptableTranscriptPath(filePath, for: program) else {
            throw ProjectedTranscriptClientError.invalidURL
        }
        let tail = try await client.tail(path: filePath, limit: tailLimit)
        let canonicalPath: String
        if tail.path.isEmpty {
            canonicalPath = filePath
        } else {
            guard Self.isAcceptableTranscriptPath(tail.path, for: program) else {
                throw ProjectedTranscriptClientError.invalidResponse
            }
            canonicalPath = tail.path
        }
        resolvedPath = canonicalPath

        let orderedRows = tail.rows.sorted { $0.seq < $1.seq }
        var lastRowEnd: UInt64 = 0
        for row in orderedRows {
            guard let nextOffset = Self.checkedRowNextOffset(row) else {
                throw ProjectedTranscriptClientError.invalidResponse
            }
            lastRowEnd = max(lastRowEnd, nextOffset)
        }

        if usesVerbatimRawHydration, tail.fileSize == 0 {
            if program == .omp || program == .pi {
                throw ChatSourceUnavailable(reason: .awaitingFirstMessage(program))
            }
            throw ProjectedTranscriptClientError.invalidResponse
        }

        var state = ProjectedState(
            path: canonicalPath,
            head: Data("projected:\(sessionID)".utf8),
            fileSize: tail.fileSize,
            totalRows: tail.totalRows,
            nextAfterSeq: tail.nextAfterCursor,
            oldestLoadedSeq: orderedRows.first?.seq,
            hasOlderRows: tail.hasMore,
            hasUnread: false,
            readOffset: max(tail.fileSize, lastRowEnd),
            oldestByteOffset: orderedRows.first?.byteOff ?? 0
        )
        let lines: [ChatLine]
        if usesVerbatimRawHydration {
            let headLikelyInTail = orderedRows.first.map {
                $0.seq == 0 && $0.byteOff == 0 && $0.byteLen <= Self.maxHydratedRawRowBytes
            } ?? false
            let rawLines: [Int: HydratedRawLine]
            let headBytes: Data
            if !headLikelyInTail {
                async let hydratedWindow = hydrateRawWindowRows(orderedRows, in: state, client: client)
                async let prefetchedHead = fetchProjectedHeadBlob(
                    at: canonicalPath,
                    fileSize: tail.fileSize,
                    client: client
                )
                guard let resolvedRaw = try await hydratedWindow,
                      let resolvedHead = try await prefetchedHead
                else {
                    throw ProjectedTranscriptClientError.invalidResponse
                }
                rawLines = resolvedRaw
                headBytes = resolvedHead
            } else {
                guard let resolvedRaw = try await hydrateRawWindowRows(orderedRows, in: state, client: client) else {
                    throw ProjectedTranscriptClientError.invalidResponse
                }
                guard let resolvedHead = try await fetchProjectedHead(
                    at: canonicalPath,
                    fileSize: tail.fileSize,
                    orderedRows: orderedRows,
                    rawBySeq: resolvedRaw,
                    client: client
                ) else {
                    throw ProjectedTranscriptClientError.invalidResponse
                }
                rawLines = resolvedRaw
                headBytes = resolvedHead
            }
            try await verifyProjectedHeader(
                headBytes,
                at: canonicalPath,
                fileSize: tail.fileSize,
                client: client
            )
            state.head = headBytes
            lines = convertVerbatimRows(orderedRows, into: &state, rawBySeq: rawLines)
        } else {
            let hydrated = try await hydrateOpenGatedTailRows(orderedRows, in: state, client: client)
            lines = try convertRows(orderedRows, into: &state, hydratedBySeq: hydrated)
        }
        mode = .projected(state)
        return lines
    }

    private mutating func openSFTP(_ files: ChatHostFiles, resolvedPath filePath: String) async throws -> [ChatLine]? {
        guard RemoteFilePath.isAcceptable(filePath) else { return nil }
        resolvedPath = filePath
        var follower = TranscriptFollower(path: filePath, limits: fallbackLimits, identity: fallbackIdentity)
        guard let lines = try await follower.open(files) else {
            return nil
        }
        mode = .sftp(follower)
        return lines
    }

    private mutating func fallbackPollToSFTP(
        _ files: ChatHostFiles,
        path filePath: String
    ) async throws -> TranscriptFollower.Change {
        guard let lines = try await openSFTP(files, resolvedPath: filePath) else {
            return .missing
        }
        return .reset(lines, replaced: false)
    }

    private mutating func locateTranscriptPath(_ files: ChatHostFiles) async throws -> String {
        switch program {
        case .claude:
            switch try await ClaudeTranscriptLocator(files: files).locate(
                sessionID: sessionID,
                directories: directoriesProvider(),
                searchesEveryProject: true,
                configRoot: transcriptRoot
            ) {
            case .success(let location):
                resolvedPath = location.transcriptPath
                return location.transcriptPath
            case .failure(.notFound(let searchedAll)):
                throw ChatSourceUnavailable(reason: .notFound(searchedAll: searchedAll))
            case .failure(.notWritten):
                throw ChatSourceUnavailable(reason: .awaitingFirstMessage(.claude))
            case .failure(.mismatched):
                throw ChatSourceUnavailable(reason: .mismatched)
            }
        case .agy:
            switch try await AgyTranscriptLocator(files: files).locate(
                sessionID: sessionID,
                configRoot: transcriptRoot
            ) {
            case .success(let located):
                resolvedPath = located
                return located
            case .failure(.notWritten):
                throw ChatSourceUnavailable(reason: .awaitingFirstMessage(.agy))
            case .failure(.notFound):
                throw ChatSourceUnavailable(reason: .notFound(searchedAll: true))
            }
        case .codex:
            switch try await CodexTranscriptLocator(files: files).locate(
                threadID: sessionID,
                configRoot: transcriptRoot
            ) {
            case .success(let location):
                guard let live = location.live else {
                    throw ChatSourceUnavailable(reason: .notFound(searchedAll: true))
                }
                resolvedPath = live.path
                return live.path
            case .failure(.notFound):
                throw ChatSourceUnavailable(reason: .notFound(searchedAll: true))
            case .failure(.compressed):
                throw ChatSourceUnavailable(reason: .compressed)
            case .failure(.mismatched):
                throw ChatSourceUnavailable(reason: .mismatched)
            }
        case .omp, .pi:
            let reference = ConversationReference(program: program, sessionID: sessionID)
            switch try await PiTranscriptLocator(files: files).locate(
                reference: reference,
                directories: directoriesProvider(),
                sessionsRoot: transcriptRoot,
                searchesEveryProject: true
            ) {
            case .success(let located):
                resolvedPath = located
                return located
            case .failure(.notFound(let searchedAll)):
                throw ChatSourceUnavailable(reason: .notFound(searchedAll: searchedAll))
            case .failure(.notWritten):
                throw ChatSourceUnavailable(reason: .awaitingFirstMessage(program))
            case .failure(.mismatched):
                throw ChatSourceUnavailable(reason: .mismatched)
            case .failure(.unsupportedVersion(let version)):
                let name = program == .omp ? "Oh My Pi" : "Pi"
                throw ChatSourceUnavailable(
                    reason: .unsupportedFormat(String(localized: "\(name) session version \(version)")))
            }
        default:
            throw ChatSourceUnavailable(reason: .unsupportedSession)
        }
    }

    private static func isAcceptableTranscriptPath(_ path: String, for program: ChatProgram) -> Bool {
        guard RemoteFilePath.isAcceptable(path) else { return false }
        switch program {
        case .omp, .pi, .codex:
            return path.hasSuffix(".jsonl")
        default:
            return true
        }
    }

    private static func checkedAdd(_ lhs: UInt64, _ rhs: UInt64) -> UInt64? {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? nil : sum
    }

    private static func checkedRowNextOffset(_ row: ProjectedTranscriptRow) -> UInt64? {
        guard row.seq >= 0, row.seq < Int.max,
              let end = checkedAdd(row.byteOff, row.byteLen),
              let next = checkedAdd(end, 1)
        else { return nil }
        return next
    }

    /// Permanent server/path incompatibilities where the projected index cannot
    /// serve this endpoint or transcript, warranting an SFTP fallback.
    private static func shouldFallbackToSFTP(_ error: any Error) -> Bool {
        if let clientError = error as? ProjectedTranscriptClientError {
            switch clientError {
            case .invalidURL, .invalidResponse, .decompressionFailed, .decodingFailed:
                return true
            case .httpStatus(let code, _):
                return code == 403 || code == 404 || code == 405 || code == 500 || code == 501
            case .unavailable, .blobTooLarge:
                return false
            }
        }
        return false
    }

    /// Transient network or upstream transport failures that must propagate as
    /// retryable `TransportError`s without demoting the transcript to SFTP or
    /// blacklisting the path in `ProjectedSFTPFallbackPaths`.
    private static func isTransientTransportError(_ error: any Error) -> Bool {
        if let transportError = error as? TransportError {
            switch transportError {
            case .timedOut, .sshUnreachable, .hostFileTimedOut, .channelFailed:
                return true
            default:
                return false
            }
        }
        if let clientError = error as? ProjectedTranscriptClientError {
            switch clientError {
            case .unavailable:
                return true
            case .httpStatus(let code, _):
                return code == 408 || code == 429 || code == 502 || code == 503 || code == 504
            default:
                return false
            }
        }
        return false
    }

    private static func retryableTransportError(from error: any Error) -> any Error {
        if let transportError = error as? TransportError {
            return transportError
        }
        if let clientError = error as? ProjectedTranscriptClientError {
            switch clientError {
            case .unavailable:
                return TransportError.sshUnreachable(
                    detail: String(localized: "The transcript index is temporarily unreachable."))
            case .httpStatus(let code, _) where code == 408 || code == 504:
                return TransportError.timedOut
            case .httpStatus(let code, _) where code == 429 || code == 502 || code == 503:
                return TransportError.sshUnreachable(
                    detail: String(localized: "The transcript index is temporarily unavailable (HTTP \(code))."))
            default:
                break
            }
        }
        return error
    }

    // MARK: - Compact Row -> ChatLine Mapping

    private static let claudeUserGatedTools: Set<String> = [
        "AskUserQuestion", "ExitPlanMode", "Bash", "PowerShell",
        "Edit", "MultiEdit", "Write", "NotebookEdit", "Read", "WebFetch",
    ]

    private static let maxHydratedGatedRowBytes: UInt64 = 256 * 1_024
    private static let maxHydratedRawRowBytes: UInt64 = 512 * 1_024
    private static let maxBatchBlobBytes: UInt64 = 2 * 1_024 * 1_024
    private static let maxBatchGapBytes: UInt64 = 64 * 1_024
    private static let maxConcurrentBlobFetches = 8

    /// Codex rollouts and Pi/OMP tree sessions require native payload fields
    /// and `id`/`parentId` pointers that the generic helper compactor omits.
    private var usesVerbatimRawHydration: Bool {
        program == .codex || program == .omp || program == .pi
    }

    private struct HydratedRawLine: Sendable {
        let data: Data
        let fullLength: Int
    }

    /// Reads exact raw JSONL slices for `.codex` and `.omp`/`.pi` pages in as few
    /// gzipped `/v1/blob` requests as possible (typically one per page). Oversized
    /// rows (>512 KiB) read only their leading prefix (`prefixCap`) and emit a
    /// truncated `ChatLine` matching `TranscriptFollower`, preserving native OMP
    /// `id`/`parentId` tree pointers and Codex `payload`/`ordinal` fields.
    /// Returns `nil` if any non-empty row fails to hydrate so the caller falls
    /// back to SFTP cleanly instead of dropping records or breaking the tree.
    private func hydrateRawWindowRows(
        _ rows: [ProjectedTranscriptRow],
        in state: ProjectedState,
        client: ProjectedTranscriptClient
    ) async throws -> [Int: HydratedRawLine]? {
        let nonEmpty = rows.filter { $0.byteLen > 0 }.sorted { $0.byteOff < $1.byteOff }
        guard !nonEmpty.isEmpty else { return [:] }

        let normalRows = nonEmpty.filter { $0.byteLen <= Self.maxHydratedRawRowBytes }
        let oversizedRows = nonEmpty.filter { $0.byteLen > Self.maxHydratedRawRowBytes }

        struct Span: Sendable {
            var start: UInt64
            var end: UInt64
            var rows: [ProjectedTranscriptRow]
        }

        var spans: [Span] = []
        for row in normalRows {
            guard let rowEnd = Self.checkedAdd(row.byteOff, row.byteLen) else { return nil }
            if var last = spans.last,
               row.byteOff >= last.end,
               row.byteOff - last.end <= Self.maxBatchGapBytes,
               rowEnd >= last.start,
               rowEnd - last.start <= Self.maxBatchBlobBytes
            {
                last.end = max(last.end, rowEnd)
                last.rows.append(row)
                spans[spans.count - 1] = last
            } else {
                spans.append(Span(start: row.byteOff, end: rowEnd, rows: [row]))
            }
        }

        enum BlobTask: Sendable {
            case span(Span, length: UInt64)
            case oversized(ProjectedTranscriptRow, prefixLen: UInt64)
        }

        var tasks: [BlobTask] = []
        tasks.reserveCapacity(spans.count + oversizedRows.count)
        for span in spans {
            let length = span.end - span.start
            guard length > 0, length <= Self.maxBatchBlobBytes else { return nil }
            tasks.append(.span(span, length: length))
        }
        let prefixCap = UInt64(max(fallbackLimits.prefixCap, 4096))
        for row in oversizedRows {
            let prefixLen = min(row.byteLen, prefixCap)
            guard Self.checkedAdd(row.byteOff, prefixLen) != nil else { return nil }
            tasks.append(.oversized(row, prefixLen: prefixLen))
        }

        let path = state.path
        var hydrated: [Int: HydratedRawLine] = [:]
        hydrated.reserveCapacity(nonEmpty.count)

        let succeeded = try await withThrowingTaskGroup(of: [(Int, HydratedRawLine)]?.self) { group in
            var nextIndex = 0
            let initialBatch = min(tasks.count, Self.maxConcurrentBlobFetches)

            func enqueue(_ job: BlobTask, into group: inout ThrowingTaskGroup<[(Int, HydratedRawLine)]?, any Error>) {
                group.addTask {
                    switch job {
                    case .span(let span, let length):
                        let data: Data
                        do {
                            data = try await client.blob(path: path, offset: span.start, length: length)
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            try Task.checkCancellation()
                            if Self.isTransientTransportError(error) {
                                throw Self.retryableTransportError(from: error)
                            }
                            return nil
                        }
                        var parsed: [(Int, HydratedRawLine)] = []
                        parsed.reserveCapacity(span.rows.count)
                        for row in span.rows {
                            guard row.byteOff >= span.start, row.byteOff <= span.end else { return nil }
                            let relStart = Int(row.byteOff - span.start)
                            let relEnd = relStart + Int(row.byteLen)
                            guard relStart >= 0, relEnd <= data.count else { return nil }
                            let startIdx = data.index(data.startIndex, offsetBy: relStart)
                            let endIdx = data.index(data.startIndex, offsetBy: relEnd)
                            let trimmed = Self.trimTrailingNewlines(Data(data[startIdx..<endIdx]))
                            guard !trimmed.isEmpty else { return nil }
                            parsed.append((row.seq, HydratedRawLine(data: trimmed, fullLength: trimmed.count)))
                        }
                        return parsed
                    case .oversized(let row, let prefixLen):
                        let prefixData: Data
                        do {
                            prefixData = try await client.blob(path: path, offset: row.byteOff, length: prefixLen)
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            try Task.checkCancellation()
                            if Self.isTransientTransportError(error) {
                                throw Self.retryableTransportError(from: error)
                            }
                            return nil
                        }
                        let trimmed = Self.trimTrailingNewlines(prefixData)
                        guard !trimmed.isEmpty else { return nil }
                        let fullLength = Int(min(row.byteLen, UInt64(Int.max)))
                        return [(row.seq, HydratedRawLine(data: trimmed, fullLength: max(fullLength, trimmed.count)))]
                    }
                }
            }

            while nextIndex < initialBatch {
                enqueue(tasks[nextIndex], into: &group)
                nextIndex += 1
            }

            while let batch = try await group.next() {
                guard let batch else {
                    group.cancelAll()
                    return false
                }
                for (seq, line) in batch {
                    hydrated[seq] = line
                }
                if nextIndex < tasks.count {
                    enqueue(tasks[nextIndex], into: &group)
                    nextIndex += 1
                }
            }
            return true
        }

        guard succeeded, hydrated.count == nonEmpty.count else { return nil }
        return hydrated
    }

    private func convertVerbatimRows(
        _ rows: [ProjectedTranscriptRow],
        into state: inout ProjectedState,
        rawBySeq: [Int: HydratedRawLine],
        evictOldest: Bool = true
    ) -> [ChatLine] {
        var lines: [ChatLine] = []
        lines.reserveCapacity(rows.count)
        for row in rows {
            if let existing = state.rowsBySeq[row.seq], existing.byteOff != row.byteOff {
                state.forgetRow(seq: row.seq)
            }
            state.rowsBySeq[row.seq] = row
            state.rawByteLengthsByOffset[row.byteOff] = row.byteLen
            if let raw = rawBySeq[row.seq] {
                lines.append(ChatLine(offset: row.byteOff, length: raw.fullLength, data: raw.data))
            }
        }
        pruneRetainedRows(&state, evictOldest: evictOldest)
        return lines
    }

    private func pruneRetainedRows(_ state: inout ProjectedState, evictOldest: Bool) {
        let excess = state.rowsBySeq.count - maxRetainedRows
        guard excess > 0 else { return }
        let sortedSeqs = state.rowsBySeq.keys.sorted()
        let toEvict: ArraySlice<Int>
        if !evictOldest {
            toEvict = sortedSeqs.suffix(excess)
        } else if state.hasLoadedOlder, maxRetainedRows >= 2 {
            // Preserve both scrolled-up head rows and live tail rows by evicting from the middle.
            let headBudget = maxRetainedRows / 2
            toEvict = sortedSeqs[headBudget ..< (headBudget + excess)]
        } else {
            toEvict = sortedSeqs.prefix(excess)
        }
        for seq in toEvict {
            if let row = state.rowsBySeq[seq], state.synthesizedToolUseIDsByOffset[row.byteOff] != nil {
                state.hasEvictedToolUseIDs = true
            }
            state.forgetRow(seq: seq)
        }
    }

    /// Recovers synthesized `tool_use_id`s for a Claude `tool_result` row whose
    /// offset mapping was evicted from `synthesizedToolUseIDsByOffset` by binary
    /// searching `/v1/page` over the monotonic `byteOff` sequence.
    private func recoverEvictedClaudeToolResultIDs(
        atOffset targetOffset: UInt64,
        in state: ProjectedState,
        client: ProjectedTranscriptClient
    ) async throws -> [String]? {
        let total = max(state.totalRows, state.nextAfterSeq >= 0 ? state.nextAfterSeq + 1 : 0)
        guard total > 0 else { return nil }
        var low = 0
        var high = total
        var foundRows: [ProjectedTranscriptRow]?
        for _ in 0..<24 {
            guard low < high else { break }
            let mid = low + (high - low) / 2
            let before = max(low + 1, min(total, mid + max(1, pageLimit / 2)))
            let response: ProjectedPageResponse
            do {
                response = try await client.page(path: state.path, before: before, limit: pageLimit)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                return nil
            }
            let rows = response.rows
                .filter { Self.checkedRowNextOffset($0) != nil }
                .sorted { $0.seq < $1.seq }
            guard let first = rows.first, let last = rows.last else { break }
            if targetOffset < first.byteOff {
                guard first.seq < high else { break }
                high = first.seq
            } else if targetOffset > last.byteOff {
                guard last.seq + 1 > low else { break }
                low = last.seq + 1
            } else {
                foundRows = rows
                break
            }
        }
        guard var rows = foundRows,
              let targetIndex = rows.firstIndex(where: { $0.byteOff == targetOffset })
        else { return nil }
        if targetIndex == 0, let firstSeq = rows.first?.seq, firstSeq > 0 {
            if let prior = try? await client.page(
                path: state.path, before: firstSeq, limit: min(pageLimit, 64))
            {
                let priorRows = prior.rows
                    .filter { $0.seq < firstSeq && Self.checkedRowNextOffset($0) != nil }
                    .sorted { $0.seq < $1.seq }
                rows = priorRows + rows
            }
        }
        var queue = BoundedToolUseQueue()
        var prevSeq: Int?
        for row in rows {
            if let prev = prevSeq, row.seq != prev + 1 {
                queue.removeAll()
            }
            prevSeq = row.seq
            let normalizedRole = (row.role ?? row.type ?? "system").lowercased()
            let rawType = (row.type ?? normalizedRole).lowercased()
            if rawType == "user" || normalizedRole == "user" {
                let tools = row.tools ?? []
                let hasToolResult = tools.contains { $0.name == "tool_result" }
                if !hasToolResult {
                    queue.removeAll()
                }
                var resolved: [String] = []
                for (idx, tool) in tools.enumerated() where tool.name == "tool_result" {
                    resolved.append(queue.dequeue() ?? "proj-call-\(row.seq)-\(idx)")
                }
                if row.byteOff == targetOffset {
                    return resolved.isEmpty ? nil : resolved
                }
            } else if rawType == "assistant" || normalizedRole == "assistant" {
                for idx in (row.tools ?? []).indices {
                    guard queue.enqueue("proj-call-\(row.seq + 1)-\(idx)", seq: row.seq) else {
                        return nil
                    }
                }
            }
        }
        return nil
    }

    /// Reads the leading header bytes (`session_meta` for Codex; `title`/`session`
    /// for Pi/OMP) so `head` carries real conversation identity for cache checks
    /// and first-line dialect seeding without SFTP reads.
    private func fetchProjectedHead(
        at filePath: String,
        fileSize: UInt64,
        orderedRows: [ProjectedTranscriptRow],
        rawBySeq: [Int: HydratedRawLine],
        client: ProjectedTranscriptClient
    ) async throws -> Data? {
        if let first = orderedRows.first, first.seq == 0, first.byteOff == 0,
           let line0 = rawBySeq[0], !line0.data.isEmpty,
           line0.fullLength == line0.data.count
        {
            var head = line0.data
            head.append(0x0A)
            if program == .omp || program == .pi {
                let isTitle = (try? JSONDecoder().decode(JSONValue.self, from: line0.data))?["type"]?.stringValue == "title"
                if isTitle {
                    if orderedRows.count > 1,
                       orderedRows[1].seq == 1,
                       let line1 = rawBySeq[1], !line1.data.isEmpty,
                       line1.fullLength == line1.data.count
                    {
                        head.append(line1.data)
                        head.append(0x0A)
                        return head
                    }
                    // Title line without complete line 1 in tail window; read full head prefix below.
                } else {
                    return head
                }
            } else {
                return head
            }
        }
        return try await fetchProjectedHeadBlob(at: filePath, fileSize: fileSize, client: client)
    }

    private func fetchProjectedHeadBlob(
        at filePath: String,
        fileSize: UInt64,
        client: ProjectedTranscriptClient
    ) async throws -> Data? {
        guard fileSize > 0 else { return nil }
        let readLen = min(fileSize, UInt64(64 << 10))
        let headBytes: Data
        do {
            headBytes = try await client.blob(path: filePath, offset: 0, length: readLen)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            if Self.isTransientTransportError(error) {
                throw Self.retryableTransportError(from: error)
            }
            return nil
        }
        guard !headBytes.isEmpty else { return nil }
        return headBytes
    }

    /// Verifies the real transcript header read from the Host Helper so projected
    /// opens enforce the same version and session-identity invariants as
    /// `PiTranscriptLocator` and `CodexTranscriptLocator`.
    private func verifyProjectedHeader(
        _ headBytes: Data,
        at filePath: String,
        fileSize: UInt64,
        client: ProjectedTranscriptClient
    ) async throws {
        switch program {
        case .omp, .pi:
            let isPathReference = explicitPath != nil || sessionID.hasPrefix("/")
            let expectedID = isPathReference ? nil : ConversationReference.canonicalUUID(sessionID)
            if !isPathReference, expectedID == nil {
                throw ChatSourceUnavailable(reason: .mismatched)
            }
            for line in JSONLLineFramer.lines(in: headBytes).prefix(2) {
                guard let record = try? JSONDecoder().decode(JSONValue.self, from: line.data) else {
                    throw ChatSourceUnavailable(reason: .mismatched)
                }
                if record["type"]?.stringValue == "title" { continue }
                guard record["type"]?.stringValue == "session",
                      let id = record["id"]?.stringValue.flatMap(ConversationReference.canonicalUUID),
                      expectedID == nil || expectedID == id
                else {
                    throw ChatSourceUnavailable(reason: .mismatched)
                }
                guard case .number(let number)? = record["version"], number == 2 || number == 3 else {
                    let version: Int
                    if case .number(let number)? = record["version"], number.isFinite, (0...1_000).contains(number) {
                        version = Int(number)
                    } else {
                        version = 1
                    }
                    let name = program == .omp ? "Oh My Pi" : "Pi"
                    throw ChatSourceUnavailable(
                        reason: .unsupportedFormat(String(localized: "\(name) session version \(version)")))
                }
                return
            }
            throw ChatSourceUnavailable(reason: .mismatched)

        case .codex:
            let expectedThreadID = sessionID.lowercased()
            if let firstLine = JSONLLineFramer.lines(in: headBytes).first {
                guard let decoded = try? JSONDecoder().decode(CodexFirstLine.self, from: firstLine.data),
                      decoded.threadID?.lowercased() == expectedThreadID
                else {
                    throw ChatSourceUnavailable(reason: .mismatched)
                }
                return
            }
            if fileSize > UInt64(headBytes.count) {
                let expandedLen = min(fileSize, UInt64(1 << 20))
                let expanded: Data
                do {
                    expanded = try await client.blob(path: filePath, offset: 0, length: expandedLen)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try Task.checkCancellation()
                    if Self.isTransientTransportError(error) {
                        throw Self.retryableTransportError(from: error)
                    }
                    throw ProjectedTranscriptClientError.invalidResponse
                }
                if let firstLine = JSONLLineFramer.lines(in: expanded).first {
                    guard let decoded = try? JSONDecoder().decode(CodexFirstLine.self, from: firstLine.data),
                          decoded.threadID?.lowercased() == expectedThreadID
                    else {
                        throw ChatSourceUnavailable(reason: .mismatched)
                    }
                    return
                }
            } else if let decoded = try? JSONDecoder().decode(CodexFirstLine.self, from: headBytes) {
                guard decoded.threadID?.lowercased() == expectedThreadID else {
                    throw ChatSourceUnavailable(reason: .mismatched)
                }
                return
            }
            // Mirror CodexTranscriptLocator: accept a >1 MiB line 1 only when the rollout filename matches.
            let fileName = (filePath as NSString).lastPathComponent
            guard let rollout = CodexRolloutFileName(fileName: fileName),
                  rollout.threadID.lowercased() == expectedThreadID
            else {
                throw ChatSourceUnavailable(reason: .mismatched)
            }

        default:
            break
        }
    }

    /// Hydrates open trailing user-gated tool-call rows directly from the raw
    /// transcript via `/v1/blob` so Blocked/Question cards receive verbatim
    /// arguments (`CommandLine`, `Path`, `questions`, `plan`, diffs) instead of
    /// 240-char compact summaries.
    private func hydrateOpenGatedTailRows(
        _ rows: [ProjectedTranscriptRow],
        in state: ProjectedState,
        client: ProjectedTranscriptClient
    ) async throws -> [Int: Data] {
        guard !rows.isEmpty else { return [:] }
        var candidates: [ProjectedTranscriptRow] = []
        var subsequentResults = 0
        let inspectCount = min(rows.count, 8)
        for row in rows.suffix(inspectCount).reversed() {
            let rawType = (row.type ?? row.role ?? "").lowercased()
            let role = (row.role ?? rawType).lowercased()
            switch program {
            case .agy:
                if rawType == "user_input" || role == "user" {
                    break
                }
                if rawType == "generic" || role == "tool" {
                    subsequentResults += 1
                    continue
                }
                if rawType == "planner_response" || role == "assistant" {
                    let tools = row.tools ?? []
                    let hasOpenCall = tools.count > subsequentResults
                    let hasGatedTool = tools.contains { AgyToolCall.userGatedTools.contains($0.name) }
                    if hasOpenCall, hasGatedTool, row.byteLen > 0, row.byteLen <= Self.maxHydratedGatedRowBytes {
                        candidates.append(row)
                    }
                    subsequentResults = max(0, subsequentResults - tools.count)
                }
            case .claude:
                if rawType == "user" || role == "user" {
                    let resultCount = (row.tools ?? []).filter { $0.name == "tool_result" }.count
                    if resultCount == 0 { break }
                    subsequentResults += resultCount
                    continue
                }
                if rawType == "assistant" || role == "assistant" {
                    let tools = row.tools ?? []
                    let hasOpenCall = tools.count > subsequentResults
                    let hasGatedTool = tools.contains { Self.claudeUserGatedTools.contains($0.name) }
                    if hasOpenCall, hasGatedTool, row.byteLen > 0, row.byteLen <= Self.maxHydratedGatedRowBytes {
                        candidates.append(row)
                    }
                    subsequentResults = max(0, subsequentResults - tools.count)
                }
            default:
                break
            }
        }
        guard !candidates.isEmpty else { return [:] }
        let path = state.path
        let targets = Array(candidates.prefix(2))
        if targets.count == 1, let row = targets.first {
            let blob: Data
            do {
                blob = try await client.blob(path: path, offset: row.byteOff, length: row.byteLen)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                return [:]
            }
            let trimmed = Self.trimTrailingNewlines(blob)
            return trimmed.isEmpty ? [:] : [row.seq: trimmed]
        }
        var hydrated: [Int: Data] = [:]
        try await withThrowingTaskGroup(of: (Int, Data)?.self) { group in
            for row in targets {
                group.addTask {
                    let blob: Data
                    do {
                        blob = try await client.blob(path: path, offset: row.byteOff, length: row.byteLen)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        try Task.checkCancellation()
                        return nil
                    }
                    let trimmed = Self.trimTrailingNewlines(blob)
                    return trimmed.isEmpty ? nil : (row.seq, trimmed)
                }
            }
            for try await pair in group {
                if let (seq, data) = pair {
                    hydrated[seq] = data
                }
            }
        }
        return hydrated
    }

    private func convertRows(
        _ rows: [ProjectedTranscriptRow],
        into state: inout ProjectedState,
        updatesTailToolQueue: Bool = true,
        hydratedBySeq: [Int: Data] = [:]
    ) throws -> [ChatLine] {
        var lines: [ChatLine] = []
        lines.reserveCapacity(rows.count)
        var toolQueue = updatesTailToolQueue ? state.pendingClaudeToolUseIDs : BoundedToolUseQueue()
        var previousSeq: Int? = updatesTailToolQueue ? state.lastTailConvertedSeq : nil
        for row in rows {
            if let prev = previousSeq, prev == Int.max || row.seq != prev + 1 {
                toolQueue.removeAll()
            }
            previousSeq = row.seq
            if let existing = state.rowsBySeq[row.seq], existing.byteOff != row.byteOff {
                state.forgetRow(seq: row.seq)
            }
            state.rowsBySeq[row.seq] = row
            state.rawByteLengthsByOffset[row.byteOff] = row.byteLen
            switch program {
            case .claude:
                if let rawData = hydratedBySeq[row.seq] {
                    if let aligned = try Self.alignHydratedClaudeAssistantLine(
                        rawData, seq: row.seq, pendingToolUseIDs: &toolQueue)
                    {
                        lines.append(ChatLine(offset: row.byteOff, data: aligned))
                    } else if let line = try synthesizeClaudeLine(
                        for: row, state: &state, pendingToolUseIDs: &toolQueue)
                    {
                        lines.append(line)
                    }
                } else if let line = try synthesizeClaudeLine(
                    for: row, state: &state, pendingToolUseIDs: &toolQueue)
                {
                    lines.append(line)
                }
            case .agy:
                if let rawData = hydratedBySeq[row.seq],
                   let aligned = Self.alignHydratedAgyLine(rawData, seq: row.seq)
                {
                    lines.append(ChatLine(offset: row.byteOff, data: aligned))
                } else if let line = synthesizeAgyLine(for: row) {
                    lines.append(line)
                }
            default:
                if let line = try synthesizeClaudeLine(
                    for: row, state: &state, pendingToolUseIDs: &toolQueue)
                {
                    lines.append(line)
                }
            }
        }
        if updatesTailToolQueue {
            state.pendingClaudeToolUseIDs = toolQueue
            state.lastTailConvertedSeq = previousSeq
        }
        pruneRetainedRows(&state, evictOldest: updatesTailToolQueue)
        return lines
    }

    /// Keeps a hydrated raw Claude assistant line connected to the synthesized
    /// `proj-<seq>` `parentUuid` chain and records its real `tool_use` IDs so
    /// subsequent compact `tool_result` rows pair cleanly.
    private static func alignHydratedClaudeAssistantLine(
        _ rawData: Data,
        seq: Int,
        pendingToolUseIDs: inout BoundedToolUseQueue
    ) throws -> Data? {
        guard var obj = (try? JSONSerialization.jsonObject(with: rawData)) as? [String: Any] else {
            return nil
        }
        obj["uuid"] = "proj-\(seq)"
        obj["parentUuid"] = seq > 0 ? "proj-\(seq - 1)" : NSNull()
        if let message = obj["message"] as? [String: Any],
           let content = message["content"] as? [[String: Any]]
        {
            for block in content where (block["type"] as? String) == "tool_use" {
                if let id = block["id"] as? String, !id.isEmpty {
                    guard pendingToolUseIDs.enqueue(id, seq: seq) else {
                        throw ProjectedTranscriptClientError.invalidResponse
                    }
                }
            }
        }
        return try? JSONSerialization.data(withJSONObject: obj)
    }

    /// Keeps a hydrated raw Antigravity step aligned with the 0-indexed `row.seq`
    /// namespace used by `synthesizeAgyLine(for:)`. Raw `transcript_full.jsonl`
    /// steps are typically 1-indexed (or higher in forked conversations), so
    /// leaving raw `step_index` untouched would collide with the next synthesized
    /// row's `step_index` in `AgyTranscriptReducer.seenSteps` and drop it.
    private static func alignHydratedAgyLine(_ rawData: Data, seq: Int) -> Data? {
        guard var obj = (try? JSONSerialization.jsonObject(with: rawData)) as? [String: Any] else {
            return nil
        }
        obj["step_index"] = seq
        return try? JSONSerialization.data(withJSONObject: obj)
    }

    private func synthesizeClaudeLine(
        for row: ProjectedTranscriptRow,
        state: inout ProjectedState,
        pendingToolUseIDs: inout BoundedToolUseQueue
    ) throws -> ChatLine? {
        let uuid = "proj-\(row.seq)"
        let parentUUID: String? = row.seq > 0 ? "proj-\(row.seq - 1)" : nil
        let normalizedRole = (row.role ?? row.type ?? "system").lowercased()
        let rawType = (row.type ?? normalizedRole).lowercased()
        let timestamp = (row.ts?.isEmpty == false) ? row.ts : nil
        let byteLength = max(1, Int(min(row.byteLen, UInt64(Int.max))))

        var record: ClaudeRecord
        var resolvedToolResultIDs: [String] = []
        var assignedToolUseIDs: [String] = []

        if rawType == "user" || normalizedRole == "user" {
            var blocks: [ClaudeContentBlock] = []
            if let text = row.text, !text.isEmpty {
                blocks.append(.text(text))
            }
            let tools = row.tools ?? []
            let hasToolResult = tools.contains { $0.name == "tool_result" }
            if !hasToolResult {
                // Fresh user turn boundary: any unanswered prior tool_use was aborted/interrupted.
                pendingToolUseIDs.removeAll()
            }
            for (idx, tool) in tools.enumerated() {
                if tool.name == "tool_result" {
                    let callID = pendingToolUseIDs.dequeue() ?? "proj-call-\(row.seq)-\(idx)"
                    resolvedToolResultIDs.append(callID)
                    blocks.append(
                        .toolResult(
                            ClaudeToolResult(
                                toolUseID: callID,
                                isError: false,
                                content: ChatToolPreview(capping: tool.summary ?? "")
                            )
                        )
                    )
                } else if let summary = tool.summary, !summary.isEmpty {
                    blocks.append(.text(summary))
                }
            }
            if !resolvedToolResultIDs.isEmpty {
                state.synthesizedToolUseIDsByOffset[row.byteOff] = resolvedToolResultIDs
            } else {
                state.synthesizedToolUseIDsByOffset.removeValue(forKey: row.byteOff)
            }
            if blocks.isEmpty, let images = row.images, !images.isEmpty {
                let totalBytes = images.reduce(0) { $0 + ($1.blob.bytes ?? Int($1.blob.length)) }
                blocks.append(.text("[image \(totalBytes) bytes]"))
            }
            record = ClaudeRecord(
                uuid: uuid, parentUUID: parentUUID, kind: .user,
                byteOffset: row.byteOff, byteLength: byteLength,
                timestamp: timestamp, blocks: blocks)
        } else if rawType == "assistant" || normalizedRole == "assistant" {
            var blocks: [ClaudeContentBlock] = []
            if let text = row.text, !text.isEmpty {
                blocks.append(.text(text))
            }
            for (idx, tool) in (row.tools ?? []).enumerated() {
                let callID = "proj-call-\(row.seq + 1)-\(idx)"
                guard pendingToolUseIDs.enqueue(callID, seq: row.seq) else {
                    throw ProjectedTranscriptClientError.invalidResponse
                }
                assignedToolUseIDs.append(callID)
                blocks.append(
                    .toolUse(
                        ClaudeToolUse(
                            id: callID,
                            name: tool.name,
                            input: Self.claudeTypedToolInput(for: tool)
                        )
                    )
                )
            }
            if blocks.isEmpty, let images = row.images, !images.isEmpty {
                let totalBytes = images.reduce(0) { $0 + ($1.blob.bytes ?? Int($1.blob.length)) }
                blocks.append(.text("[image \(totalBytes) bytes]"))
            }
            record = ClaudeRecord(
                uuid: uuid, parentUUID: parentUUID, kind: .assistant,
                byteOffset: row.byteOff, byteLength: byteLength,
                timestamp: timestamp, blocks: blocks, messageID: "proj-msg-\(row.seq)")
        } else {
            // Keep non-user/assistant records as lightweight chain nodes so parentUuid walks stay unbroken.
            record = ClaudeRecord(
                uuid: uuid, parentUUID: parentUUID, kind: .system(""),
                byteOffset: row.byteOff, byteLength: byteLength,
                timestamp: timestamp)
        }

        let capturedRow = row
        let capturedResultIDs = resolvedToolResultIDs
        let capturedUseIDs = assignedToolUseIDs
        return ChatLine(
            offset: row.byteOff,
            length: byteLength,
            predecoded: .claude(record),
            lazyData: {
                Self.serializeSynthesizedClaudeJSON(
                    for: capturedRow,
                    resolvedToolResultIDs: capturedResultIDs,
                    assignedToolUseIDs: capturedUseIDs
                )
            }
        )
    }

    private static func serializeSynthesizedClaudeJSON(
        for row: ProjectedTranscriptRow,
        resolvedToolResultIDs: [String],
        assignedToolUseIDs: [String]
    ) -> Data {
        let uuid = "proj-\(row.seq)"
        let parentUUID: Any = row.seq > 0 ? "proj-\(row.seq - 1)" : NSNull()
        let normalizedRole = (row.role ?? row.type ?? "system").lowercased()
        let rawType = (row.type ?? normalizedRole).lowercased()

        var payload: [String: Any] = [
            "uuid": uuid,
            "parentUuid": parentUUID,
        ]
        if let ts = row.ts, !ts.isEmpty {
            payload["timestamp"] = ts
        }

        if rawType == "user" || normalizedRole == "user" {
            payload["type"] = "user"
            var blocks: [[String: Any]] = []
            if let text = row.text, !text.isEmpty {
                blocks.append(["type": "text", "text": text])
            }
            var resultIdx = 0
            for (idx, tool) in (row.tools ?? []).enumerated() {
                if tool.name == "tool_result" {
                    let callID =
                        resultIdx < resolvedToolResultIDs.count
                        ? resolvedToolResultIDs[resultIdx]
                        : "proj-call-\(row.seq)-\(idx)"
                    resultIdx += 1
                    blocks.append([
                        "type": "tool_result",
                        "tool_use_id": callID,
                        "content": tool.summary ?? "",
                    ])
                } else if let summary = tool.summary, !summary.isEmpty {
                    blocks.append(["type": "text", "text": summary])
                }
            }
            if blocks.isEmpty, let images = row.images, !images.isEmpty {
                let totalBytes = images.reduce(0) { $0 + ($1.blob.bytes ?? Int($1.blob.length)) }
                blocks.append(["type": "text", "text": "[image \(totalBytes) bytes]"])
            }
            payload["message"] = ["role": "user", "content": blocks]
        } else if rawType == "assistant" || normalizedRole == "assistant" {
            payload["type"] = "assistant"
            var blocks: [[String: Any]] = []
            if let text = row.text, !text.isEmpty {
                blocks.append(["type": "text", "text": text])
            }
            for (idx, tool) in (row.tools ?? []).enumerated() {
                let callID =
                    idx < assignedToolUseIDs.count
                    ? assignedToolUseIDs[idx]
                    : "proj-call-\(row.seq + 1)-\(idx)"
                blocks.append([
                    "type": "tool_use",
                    "id": callID,
                    "name": tool.name,
                    "input": Self.claudeToolInput(for: tool),
                ])
            }
            if blocks.isEmpty, let images = row.images, !images.isEmpty {
                let totalBytes = images.reduce(0) { $0 + ($1.blob.bytes ?? Int($1.blob.length)) }
                blocks.append(["type": "text", "text": "[image \(totalBytes) bytes]"])
            }
            payload["message"] = ["id": "proj-msg-\(row.seq)", "role": "assistant", "content": blocks]
        } else {
            payload["type"] = "system"
        }
        return (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
    }

    private func synthesizeAgyLine(for row: ProjectedTranscriptRow) -> ChatLine? {
        let resolvedType: String
        if let explicitType = row.type, !explicitType.isEmpty, explicitType != "STEP" {
            resolvedType = explicitType
        } else {
            switch row.role?.lowercased() {
            case "user": resolvedType = "USER_INPUT"
            case "assistant": resolvedType = "PLANNER_RESPONSE"
            case "tool": resolvedType = "GENERIC"
            default: resolvedType = "SYSTEM_MESSAGE"
            }
        }

        let createdAtText = (row.ts?.isEmpty == false) ? row.ts : nil
        var contentText = row.text ?? ""
        if resolvedType == "GENERIC", contentText.isEmpty, let firstSummary = row.tools?.first?.summary {
            contentText = firstSummary
        }
        let stepContent: String? = (resolvedType == "ERROR_MESSAGE" || contentText.isEmpty) ? nil : contentText
        let stepError: String? = resolvedType == "ERROR_MESSAGE" ? contentText : nil

        var calls: [AgyStep.Call] = []
        if resolvedType == "PLANNER_RESPONSE", let tools = row.tools, !tools.isEmpty {
            calls.reserveCapacity(tools.count)
            for tool in tools {
                calls.append(AgyStep.Call(name: tool.name, args: Self.agyTypedToolArgs(for: tool)))
            }
        }

        var media: [AgyStep.Media] = []
        if let images = row.images, !images.isEmpty {
            media.reserveCapacity(images.count)
            for _ in images {
                media.append(AgyStep.Media(mimeType: "image/png", uri: "projected://blob"))
            }
        }

        let byteLength = max(1, Int(min(row.byteLen, UInt64(Int.max))))
        let step = AgyStep.fromProjected(
            offset: row.byteOff,
            length: byteLength,
            stepIndex: row.seq,
            resolvedType: resolvedType,
            createdAtText: createdAtText,
            contentText: stepContent,
            errorText: stepError,
            calls: calls,
            media: media
        )
        let capturedRow = row
        return ChatLine(
            offset: row.byteOff,
            length: byteLength,
            predecoded: .agy(step),
            lazyData: {
                Self.serializeSynthesizedAgyJSON(for: capturedRow, resolvedType: resolvedType)
            }
        )
    }

    private static func serializeSynthesizedAgyJSON(
        for row: ProjectedTranscriptRow,
        resolvedType: String
    ) -> Data {
        var contentText = row.text ?? ""
        if resolvedType == "GENERIC", contentText.isEmpty, let firstSummary = row.tools?.first?.summary {
            contentText = firstSummary
        }
        let status: String
        if resolvedType == "GENERIC", AgyTranscriptReducer.backgroundTaskID(in: contentText) != nil {
            status = "RUNNING"
        } else if resolvedType == "ERROR_MESSAGE" {
            status = "ERROR"
        } else {
            status = "DONE"
        }
        var payload: [String: Any] = [
            "step_index": row.seq,
            "source": resolvedType == "USER_INPUT" ? "USER" : "MODEL",
            "type": resolvedType,
            "status": status,
        ]
        if let ts = row.ts, !ts.isEmpty {
            payload["created_at"] = ts
        }
        if resolvedType == "ERROR_MESSAGE" {
            payload["error"] = contentText
        } else if !contentText.isEmpty {
            payload["content"] = contentText
        }
        if resolvedType == "PLANNER_RESPONSE", let tools = row.tools, !tools.isEmpty {
            payload["tool_calls"] = tools.map { tool -> [String: Any] in
                ["name": tool.name, "args": Self.agyToolArgs(for: tool)]
            }
        }
        if let images = row.images, !images.isEmpty {
            payload["media"] = images.map { _ in ["mime_type": "image/png", "uri": "projected://blob"] }
        }
        return (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
    }

    private static func agyTypedToolArgs(for tool: ProjectedToolCall) -> JSONValue {
        guard let summary = tool.summary, !summary.isEmpty else { return .object([:]) }
        var args: [String: JSONValue] = ["summary": .string(summary)]
        switch tool.name {
        case "run_command":
            args["CommandLine"] = .string(summary)
        case "read_file", "view_file", "edit_file", "write_file", "write_to_file",
             "replace_file_content", "multi_replace_file_content":
            args["Path"] = .string(summary)
        case "grep_search", "find_by_name", "codebase_search":
            args["Query"] = .string(summary)
        case "search_web":
            args["query"] = .string(summary)
        case "read_url_content", "read_url":
            args["Url"] = .string(summary)
        case "list_dir":
            args["DirectoryPath"] = .string(summary)
        default:
            break
        }
        return .object(args)
    }

    private static func claudeTypedToolInput(for tool: ProjectedToolCall) -> ClaudeToolInput {
        guard let summary = tool.summary, !summary.isEmpty else { return ClaudeToolInput() }
        var input = ClaudeToolInput(description: summary)
        switch tool.name {
        case "Bash":
            input.command = summary
        case "Read", "Edit", "Write", "MultiEdit", "NotebookEdit":
            input.filePath = summary
        case "Grep", "Glob":
            input.pattern = summary
        case "WebFetch":
            input.url = summary
        case "WebSearch":
            input.query = summary
        case "Skill":
            input.skill = summary
        default:
            break
        }
        return input
    }

    private static func agyToolArgs(for tool: ProjectedToolCall) -> [String: Any] {
        guard let summary = tool.summary, !summary.isEmpty else { return [:] }
        var args: [String: Any] = ["summary": summary]
        switch tool.name {
        case "run_command":
            args["CommandLine"] = summary
        case "read_file", "view_file", "edit_file", "write_file", "write_to_file",
             "replace_file_content", "multi_replace_file_content":
            args["Path"] = summary
        case "grep_search", "find_by_name", "codebase_search":
            args["Query"] = summary
        case "search_web":
            args["query"] = summary
        case "read_url_content", "read_url":
            args["Url"] = summary
        case "list_dir":
            args["DirectoryPath"] = summary
        default:
            break
        }
        return args
    }

    private static func claudeToolInput(for tool: ProjectedToolCall) -> [String: Any] {
        guard let summary = tool.summary, !summary.isEmpty else { return [:] }
        var input: [String: Any] = ["description": summary]
        switch tool.name {
        case "Bash":
            input["command"] = summary
        case "Read", "Edit", "Write", "MultiEdit":
            input["file_path"] = summary
        case "NotebookEdit":
            input["notebook_path"] = summary
        case "Grep", "Glob":
            input["pattern"] = summary
        case "WebFetch":
            input["url"] = summary
        case "WebSearch":
            input["query"] = summary
        case "Skill":
            input["skill"] = summary
        default:
            break
        }
        return input
    }

    private static func trimTrailingNewlines(_ data: Data) -> Data {
        var end = data.endIndex
        while end > data.startIndex {
            let prev = data.index(before: end)
            if data[prev] == 0x0A || data[prev] == 0x0D {
                end = prev
            } else {
                break
            }
        }
        return end == data.endIndex ? data : Data(data[data.startIndex..<end])
    }

    /// Ensures `tool_result` blocks inside a hydrated raw Claude JSONL line match the
    /// synthesized `tool_use_id`s that `ClaudeTranscriptProjection` emitted from the compact
    /// index, so `ClaudeTranscriptReducer.output(of:for:)` hydrates the full output.
    private static func alignClaudeToolResultIDs(in rawData: Data, to expectedIDs: [String]) -> Data {
        guard !expectedIDs.isEmpty,
              var obj = (try? JSONSerialization.jsonObject(with: rawData)) as? [String: Any],
              var message = obj["message"] as? [String: Any],
              var content = message["content"] as? [[String: Any]]
        else { return rawData }

        var expectedIndex = 0
        var changed = false
        for i in content.indices {
            guard (content[i]["type"] as? String) == "tool_result" else { continue }
            guard expectedIndex < expectedIDs.count else { break }
            let expectedID = expectedIDs[expectedIndex]
            expectedIndex += 1
            if (content[i]["tool_use_id"] as? String) != expectedID {
                content[i]["tool_use_id"] = expectedID
                changed = true
            }
        }
        guard changed else { return rawData }
        message["content"] = content
        obj["message"] = message
        return (try? JSONSerialization.data(withJSONObject: obj)) ?? rawData
    }
}

/// Remembers specific `(client, path)` pairs whose projected endpoint failed
/// (e.g. HTTP 403/404 on `/v1/page` or unavailable `/v1/blob` hydration) so a
/// `.rewritten` reopen switches that path directly to SFTP instead of looping
/// on `/v1/tail`, while keeping the same `ProjectedTranscriptClient` active
/// for every other session on the Host.
private enum ProjectedSFTPFallbackPaths {
    private struct Key: Hashable, Sendable {
        let clientID: ObjectIdentifier
        let path: String
    }

    private static let ttl: Duration = .seconds(300)
    private static let maxEntries = 128
    private static let storage = OSAllocatedUnfairLock<[Key: ContinuousClock.Instant]>(initialState: [:])

    static func mark(client: ProjectedTranscriptClient, path: String) {
        let key = Key(clientID: ObjectIdentifier(client), path: path)
        let now = ContinuousClock.now
        storage.withLock { map in
            map = map.filter { $0.value.duration(to: now) < ttl }
            if map.count >= maxEntries, let oldest = map.min(by: { $0.value < $1.value })?.key {
                map.removeValue(forKey: oldest)
            }
            map[key] = now
        }
    }

    static func isMarked(client: ProjectedTranscriptClient, path: String) -> Bool {
        let key = Key(clientID: ObjectIdentifier(client), path: path)
        let now = ContinuousClock.now
        return storage.withLock { map in
            guard let stamped = map[key] else { return false }
            if stamped.duration(to: now) >= ttl {
                map.removeValue(forKey: key)
                return false
            }
            return true
        }
    }
}
