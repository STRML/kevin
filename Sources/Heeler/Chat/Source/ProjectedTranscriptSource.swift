import Foundation

/// A `ChatTranscriptSource` backed by the Mac Host Helper's projected transcript index
/// (`/v1/health`, `/v1/tail`, `/v1/page`, `/v1/since`, `/v1/blob`), with automatic fallback
/// to `TranscriptFollower` SFTP reads whenever the index is unavailable or fails.
struct ProjectedTranscriptSource: ChatTranscriptSource {
    enum Mode: Sendable {
        case uninitialized
        case projected(ProjectedState)
        case sftp(TranscriptFollower)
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
        var rowsBySeq: [Int: ProjectedTranscriptRow] = [:]
        var rawByteLengthsByOffset: [UInt64: UInt64] = [:]
        var synthesizedToolUseIDsByOffset: [UInt64: [String]] = [:]
        var pendingClaudeToolUseIDs: [String] = []
    }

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

    private(set) var mode: Mode = .uninitialized
    private var resolvedPath: String?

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
        tailLimit: Int = 50,
        pageLimit: Int = 50,
        sinceLimit: Int = 200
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
            sinceLimit: sinceLimit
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
        tailLimit: Int = 50,
        pageLimit: Int = 50,
        sinceLimit: Int = 200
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
        if let client = await resolveClient(), await client.isAvailable() {
            // Fast path when a path hint or explicit path is known: try /v1/tail directly
            // with zero SFTP locate calls.
            let candidate: String?
            if let known = explicitPath ?? resolvedPath ?? cachedPathHint {
                candidate = known
            } else {
                candidate = await resolveCachedPathHint?()
            }
            if let candidate {
                do {
                    return try await openProjected(at: candidate, client: client)
                } catch is CancellationError {
                    throw CancellationError()
                } catch ProjectedTranscriptClientError.httpStatus(404, _) where explicitPath == nil {
                    // Cached hint may have moved (e.g. Claude /cd); locate afresh below.
                    resolvedPath = nil
                } catch {
                    if Self.shouldFallbackToSFTP(error) {
                        return try await openSFTP(files, resolvedPath: candidate)
                    }
                    throw error
                }
            }

            let locatedPath = try await locateTranscriptPath(files)
            do {
                return try await openProjected(at: locatedPath, client: client)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Self.shouldFallbackToSFTP(error) {
                    return try await openSFTP(files, resolvedPath: locatedPath)
                }
                throw error
            }
        }

        let locatedPath: String
        if let known = explicitPath ?? resolvedPath {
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

                let lines = convertRows(newRows, into: &state)
                state.nextAfterSeq = max(state.nextAfterSeq, newRows.last?.seq ?? since.nextAfterCursor)
                if let last = newRows.last {
                    state.readOffset = max(state.readOffset, last.byteOff + last.byteLen + 1, state.fileSize)
                }
                state.hasUnread = newRows.count >= sinceLimit && (state.nextAfterSeq + 1) < state.totalRows
                mode = .projected(state)
                return .appended(lines)
            } catch is CancellationError {
                throw CancellationError()
            } catch ProjectedTranscriptClientError.httpStatus(404, _) {
                return try await fallbackPollToSFTP(files, path: state.path)
            } catch {
                if Self.shouldFallbackToSFTP(error) {
                    return try await fallbackPollToSFTP(files, path: state.path)
                }
                throw error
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

                let lines = convertRows(olderRows, into: &state, updatesTailToolQueue: false)
                state.oldestLoadedSeq = olderRows.first?.seq ?? state.oldestLoadedSeq
                state.oldestByteOffset = olderRows.first?.byteOff ?? state.oldestByteOffset
                state.hasOlderRows = response.hasMore && (state.oldestLoadedSeq ?? 0) > 0
                state.rowsLoadedInSearch += olderRows.count
                mode = .projected(state)
                return .lines(lines)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Self.shouldFallbackToSFTP(error) {
                    await client.markUnavailable()
                    return .rewritten
                }
                throw error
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
            let dropped = state.rowsBySeq.values.filter { $0.byteOff < offset }
            for row in dropped {
                state.rowsBySeq.removeValue(forKey: row.seq)
                state.rawByteLengthsByOffset.removeValue(forKey: row.byteOff)
                state.synthesizedToolUseIDsByOffset.removeValue(forKey: row.byteOff)
            }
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
            let dropped = state.rowsBySeq.values.filter { $0.byteOff >= offset }
            for row in dropped {
                state.rowsBySeq.removeValue(forKey: row.seq)
                state.rawByteLengthsByOffset.removeValue(forKey: row.byteOff)
                state.synthesizedToolUseIDsByOffset.removeValue(forKey: row.byteOff)
            }
            let remaining = state.rowsBySeq.values.sorted { $0.seq < $1.seq }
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
            let lines = convertRows(bounded, into: &state)
            state.nextAfterSeq = bounded.last?.seq ?? state.nextAfterSeq
            if let last = bounded.last {
                state.readOffset = max(state.readOffset, last.byteOff + last.byteLen + 1)
            }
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
            let isPrimaryFile = reference.path == nil || reference.path == state.path
            let rawLength: UInt64
            if isPrimaryFile, let recorded = state.rawByteLengthsByOffset[reference.offset] {
                rawLength = recorded
            } else {
                rawLength = UInt64(reference.length)
            }
            guard rawLength <= ProjectedGzipCodec.maxBlobBytes else {
                throw ChatToolOutputFailure.tooLong
            }

            if let client = await resolveClient() {
                do {
                    let blob = try await client.blob(path: targetPath, offset: reference.offset, length: rawLength)
                    let trimmed = Self.trimTrailingNewlines(blob)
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
                } catch is CancellationError {
                    throw CancellationError()
                } catch ProjectedTranscriptClientError.blobTooLarge {
                    throw ChatToolOutputFailure.tooLong
                } catch {
                    if !Self.shouldFallbackToSFTP(error) {
                        throw error
                    }
                }
            }

            guard let data = try await files.read(
                path: targetPath,
                from: reference.offset,
                to: reference.offset + rawLength,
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
        guard let targetPath = resolvedPath ?? (path.isEmpty ? nil : path) else {
            throw ProjectedTranscriptClientError.unavailable
        }
        guard ref.length <= ProjectedGzipCodec.maxBlobBytes else {
            throw ProjectedTranscriptClientError.blobTooLarge(ref.length)
        }
        if let client = await resolveClient(), await client.isAvailable() {
            do {
                return try await client.blob(path: targetPath, offset: ref.offset, length: ref.length)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if !Self.shouldFallbackToSFTP(error) { throw error }
            }
        }
        guard let data = try await files.read(
            path: targetPath,
            from: ref.offset,
            to: ref.offset + ref.length,
            chunk: 256 << 10
        ) else {
            throw ProjectedTranscriptClientError.unavailable
        }
        return data
    }

    // MARK: - Open / Fallback Helpers

    private mutating func openProjected(at filePath: String, client: ProjectedTranscriptClient) async throws -> [ChatLine]? {
        let tail = try await client.tail(path: filePath, limit: tailLimit)
        resolvedPath = tail.path.isEmpty ? filePath : tail.path
        let canonicalPath = resolvedPath ?? filePath

        let headData: Data
        if tail.fileSize > 0,
           let slice = await client.blobIfAvailable(
               path: canonicalPath,
               offset: 0,
               length: min(UInt64(fallbackLimits.headLength), tail.fileSize)
           ), !slice.isEmpty
        {
            headData = slice
        } else {
            headData = Data("projected:\(sessionID)".utf8)
        }

        let orderedRows = tail.rows.sorted { $0.seq < $1.seq }
        let lastRowEnd = orderedRows.last.map { $0.byteOff + $0.byteLen + 1 } ?? 0
        var state = ProjectedState(
            path: canonicalPath,
            head: headData,
            fileSize: tail.fileSize,
            totalRows: tail.totalRows,
            nextAfterSeq: tail.nextAfterCursor,
            oldestLoadedSeq: orderedRows.first?.seq,
            hasOlderRows: tail.hasMore,
            hasUnread: false,
            readOffset: max(tail.fileSize, lastRowEnd),
            oldestByteOffset: orderedRows.first?.byteOff ?? 0
        )
        let lines = convertRows(orderedRows, into: &state)
        mode = .projected(state)
        return lines
    }

    private mutating func openSFTP(_ files: ChatHostFiles, resolvedPath filePath: String) async throws -> [ChatLine]? {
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
        default:
            throw ChatSourceUnavailable(reason: .unsupportedSession)
        }
    }

    private static func shouldFallbackToSFTP(_ error: any Error) -> Bool {
        if let clientError = error as? ProjectedTranscriptClientError {
            switch clientError {
            case .unavailable, .invalidURL, .invalidResponse, .decompressionFailed, .decodingFailed:
                return true
            case .httpStatus(let code, _):
                return code == 404 || code >= 500 || code == 408 || code == 429
            case .blobTooLarge:
                return false
            }
        }
        return false
    }

    // MARK: - Compact Row -> ChatLine Mapping

    private func convertRows(
        _ rows: [ProjectedTranscriptRow],
        into state: inout ProjectedState,
        updatesTailToolQueue: Bool = true
    ) -> [ChatLine] {
        var lines: [ChatLine] = []
        lines.reserveCapacity(rows.count)
        var batchToolUseIDs: [String] = []
        for row in rows {
            state.rowsBySeq[row.seq] = row
            state.rawByteLengthsByOffset[row.byteOff] = row.byteLen
            switch program {
            case .claude:
                let line: ChatLine?
                if updatesTailToolQueue {
                    line = synthesizeClaudeLine(
                        for: row, state: &state, pendingToolUseIDs: &state.pendingClaudeToolUseIDs)
                } else {
                    line = synthesizeClaudeLine(
                        for: row, state: &state, pendingToolUseIDs: &batchToolUseIDs)
                }
                if let line {
                    lines.append(line)
                }
            case .agy:
                if let line = synthesizeAgyLine(for: row) {
                    lines.append(line)
                }
            default:
                let line: ChatLine?
                if updatesTailToolQueue {
                    line = synthesizeClaudeLine(
                        for: row, state: &state, pendingToolUseIDs: &state.pendingClaudeToolUseIDs)
                } else {
                    line = synthesizeClaudeLine(
                        for: row, state: &state, pendingToolUseIDs: &batchToolUseIDs)
                }
                if let line {
                    lines.append(line)
                }
            }
        }
        return lines
    }

    private func synthesizeClaudeLine(
        for row: ProjectedTranscriptRow,
        state: inout ProjectedState,
        pendingToolUseIDs: inout [String]
    ) -> ChatLine? {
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
            let tools = row.tools ?? []
            var recordedIDs: [String] = []
            for (idx, tool) in tools.enumerated() {
                if tool.name == "tool_result" {
                    let callID: String
                    if !pendingToolUseIDs.isEmpty {
                        callID = pendingToolUseIDs.removeFirst()
                    } else {
                        callID = "proj-call-\(row.seq)-\(idx)"
                    }
                    recordedIDs.append(callID)
                    blocks.append([
                        "type": "tool_result",
                        "tool_use_id": callID,
                        "content": tool.summary ?? "",
                    ])
                } else if let summary = tool.summary, !summary.isEmpty {
                    blocks.append(["type": "text", "text": summary])
                }
            }
            if !recordedIDs.isEmpty {
                state.synthesizedToolUseIDsByOffset[row.byteOff] = recordedIDs
            }
            if blocks.isEmpty, let images = row.images, !images.isEmpty {
                let totalBytes = images.reduce(0) { $0 + ($1.blob.bytes ?? Int($1.blob.length)) }
                blocks.append(["type": "text", "text": "[image \(totalBytes) bytes]"])
            }
            payload["message"] = [
                "role": "user",
                "content": blocks,
            ]
        } else if rawType == "assistant" || normalizedRole == "assistant" {
            payload["type"] = "assistant"
            var blocks: [[String: Any]] = []
            if let text = row.text, !text.isEmpty {
                blocks.append(["type": "text", "text": text])
            }
            for (idx, tool) in (row.tools ?? []).enumerated() {
                let callID = "proj-call-\(row.seq + 1)-\(idx)"
                pendingToolUseIDs.append(callID)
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
            payload["message"] = [
                "id": "proj-msg-\(row.seq)",
                "role": "assistant",
                "content": blocks,
            ]
        } else {
            // Keep non-user/assistant records as lightweight chain nodes so parentUuid walks stay unbroken.
            payload["type"] = "system"
        }

        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
            return nil
        }
        return ChatLine(offset: row.byteOff, data: data)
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

        var payload: [String: Any] = [
            "step_index": row.seq,
            "source": resolvedType == "USER_INPUT" ? "USER" : "MODEL",
            "type": resolvedType,
            "status": "DONE",
        ]
        if let ts = row.ts, !ts.isEmpty {
            payload["created_at"] = ts
        }

        var contentText = row.text ?? ""
        if resolvedType == "GENERIC", contentText.isEmpty, let firstSummary = row.tools?.first?.summary {
            contentText = firstSummary
        }
        if resolvedType == "ERROR_MESSAGE" {
            payload["error"] = contentText
        } else if !contentText.isEmpty {
            payload["content"] = contentText
        }

        if resolvedType == "PLANNER_RESPONSE", let tools = row.tools, !tools.isEmpty {
            payload["tool_calls"] = tools.map { tool -> [String: Any] in
                var args: [String: Any] = [:]
                if let summary = tool.summary, !summary.isEmpty {
                    args["summary"] = summary
                }
                return [
                    "name": tool.name,
                    "args": args,
                ]
            }
        }

        if let images = row.images, !images.isEmpty {
            payload["media"] = images.map { _ in
                ["mime_type": "image/png", "uri": "projected://blob"]
            }
        }

        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
            return nil
        }
        return ChatLine(offset: row.byteOff, data: data)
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
