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
        var pendingPiToolCallIDs: [String] = []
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

                let hydrated = await hydrateRows(newRows, in: state, client: client)
                let lines = convertRows(newRows, into: &state, hydratedBySeq: hydrated)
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

                let hydrated: [Int: Data]
                if program == .codex || program == .omp || program == .pi {
                    hydrated = await hydrateRawWindowRows(olderRows, in: state, client: client)
                } else {
                    hydrated = [:]
                }
                let lines = convertRows(olderRows, into: &state, updatesTailToolQueue: false, hydratedBySeq: hydrated)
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
                    if case ProjectedTranscriptClientError.httpStatus(let code, _) = error,
                       code == 403 || code == 404
                    {
                        // Path-specific refusal or missing file; keep client available for other sessions.
                    } else {
                        await client.markUnavailable()
                    }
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
            let hydrated: [Int: Data]
            if program == .codex || program == .omp || program == .pi {
                hydrated = await hydrateRawWindowRows(bounded, in: state, client: client)
            } else {
                hydrated = [:]
            }
            let lines = convertRows(bounded, into: &state, hydratedBySeq: hydrated)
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

        let orderedRows = tail.rows.sorted { $0.seq < $1.seq }
        let lastRowEnd = orderedRows.last.map { $0.byteOff + $0.byteLen + 1 } ?? 0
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
        let hydrated = await hydrateRows(orderedRows, in: state, client: client)
        if program == .codex || program == .omp || program == .pi {
            state.head = await fetchProjectedHead(
                at: canonicalPath,
                fileSize: tail.fileSize,
                orderedRows: orderedRows,
                hydratedBySeq: hydrated,
                client: client
            )
        }
        let lines = convertRows(orderedRows, into: &state, hydratedBySeq: hydrated)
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

    private static func shouldFallbackToSFTP(_ error: any Error) -> Bool {
        if let clientError = error as? ProjectedTranscriptClientError {
            switch clientError {
            case .unavailable, .invalidURL, .invalidResponse, .decompressionFailed, .decodingFailed:
                return true
            case .httpStatus(let code, _):
                return code == 403 || code == 404 || code >= 500 || code == 408 || code == 429
            case .blobTooLarge:
                return false
            }
        }
        return false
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

    private func hydrateRows(
        _ rows: [ProjectedTranscriptRow],
        in state: ProjectedState,
        client: ProjectedTranscriptClient
    ) async -> [Int: Data] {
        switch program {
        case .codex, .omp, .pi:
            return await hydrateRawWindowRows(rows, in: state, client: client)
        case .claude, .agy:
            return await hydrateOpenGatedTailRows(rows, in: state, client: client)
        default:
            return [:]
        }
    }

    /// Reads exact raw JSONL slices for `.codex` and `.omp`/`.pi` pages in as few
    /// gzipped `/v1/blob` requests as possible (typically one per page) while
    /// skipping multi-megabyte oversized rows so row mapping matches SFTP 100%.
    private func hydrateRawWindowRows(
        _ rows: [ProjectedTranscriptRow],
        in state: ProjectedState,
        client: ProjectedTranscriptClient
    ) async -> [Int: Data] {
        let eligible = rows
            .filter { $0.byteLen > 0 && $0.byteLen <= Self.maxHydratedRawRowBytes }
            .sorted { $0.byteOff < $1.byteOff }
        guard !eligible.isEmpty else { return [:] }

        struct Span {
            var start: UInt64
            var end: UInt64
            var rows: [ProjectedTranscriptRow]
        }

        var spans: [Span] = []
        for row in eligible {
            let rowEnd = row.byteOff + row.byteLen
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

        var hydrated: [Int: Data] = [:]
        for span in spans {
            let length = span.end - span.start
            guard length > 0, length <= Self.maxBatchBlobBytes else { continue }
            guard let data = try? await client.blob(path: state.path, offset: span.start, length: length) else {
                continue
            }
            for row in span.rows {
                let relStart = Int(row.byteOff - span.start)
                let relEnd = relStart + Int(row.byteLen)
                guard relStart >= 0, relEnd <= data.count else { continue }
                let startIdx = data.index(data.startIndex, offsetBy: relStart)
                let endIdx = data.index(data.startIndex, offsetBy: relEnd)
                let trimmed = Self.trimTrailingNewlines(Data(data[startIdx..<endIdx]))
                if !trimmed.isEmpty {
                    hydrated[row.seq] = trimmed
                }
            }
        }
        return hydrated
    }

    /// Reads the leading header bytes (`session_meta` for Codex; `title`/`session`
    /// for Pi/OMP) so `head` carries real conversation identity for cache checks
    /// and first-line dialect seeding without SFTP reads.
    private func fetchProjectedHead(
        at filePath: String,
        fileSize: UInt64,
        orderedRows: [ProjectedTranscriptRow],
        hydratedBySeq: [Int: Data],
        client: ProjectedTranscriptClient
    ) async -> Data {
        if let first = orderedRows.first, first.seq == 0, first.byteOff == 0,
           let line0 = hydratedBySeq[0], !line0.isEmpty
        {
            var head = line0
            head.append(0x0A)
            if (program == .omp || program == .pi),
               orderedRows.count > 1,
               orderedRows[1].seq == 1,
               let line1 = hydratedBySeq[1], !line1.isEmpty
            {
                head.append(line1)
                head.append(0x0A)
            }
            return head
        }
        if fileSize > 0 {
            let readLen = min(fileSize, UInt64(64 << 10))
            if let headBytes = try? await client.blob(path: filePath, offset: 0, length: readLen),
               !headBytes.isEmpty
            {
                return headBytes
            }
        }
        if program == .codex {
            let payload: [String: Any] = [
                "type": "session_meta",
                "payload": ["id": sessionID, "cwd": ""],
            ]
            if var data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) {
                data.append(0x0A)
                return data
            }
        } else if program == .omp || program == .pi {
            let payload: [String: Any] = [
                "type": "session",
                "version": 3,
                "id": sessionID,
            ]
            if var data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) {
                data.append(0x0A)
                return data
            }
        }
        return Data("projected:\(sessionID)".utf8)
    }

    /// Hydrates open trailing user-gated tool-call rows directly from the raw
    /// transcript via `/v1/blob` so Blocked/Question cards receive verbatim
    /// arguments (`CommandLine`, `Path`, `questions`, `plan`, diffs) instead of
    /// 240-char compact summaries.
    private func hydrateOpenGatedTailRows(
        _ rows: [ProjectedTranscriptRow],
        in state: ProjectedState,
        client: ProjectedTranscriptClient
    ) async -> [Int: Data] {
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
        var hydrated: [Int: Data] = [:]
        for row in candidates.prefix(2) {
            guard let blob = try? await client.blob(path: state.path, offset: row.byteOff, length: row.byteLen) else {
                continue
            }
            let trimmed = Self.trimTrailingNewlines(blob)
            if !trimmed.isEmpty {
                hydrated[row.seq] = trimmed
            }
        }
        return hydrated
    }

    private func convertRows(
        _ rows: [ProjectedTranscriptRow],
        into state: inout ProjectedState,
        updatesTailToolQueue: Bool = true,
        hydratedBySeq: [Int: Data] = [:]
    ) -> [ChatLine] {
        var lines: [ChatLine] = []
        lines.reserveCapacity(rows.count)
        var toolQueue: [String] = updatesTailToolQueue ? state.pendingClaudeToolUseIDs : []
        var piToolQueue: [String] = updatesTailToolQueue ? state.pendingPiToolCallIDs : []
        for row in rows {
            state.rowsBySeq[row.seq] = row
            state.rawByteLengthsByOffset[row.byteOff] = row.byteLen
            switch program {
            case .claude:
                if let rawData = hydratedBySeq[row.seq],
                   let aligned = Self.alignHydratedClaudeAssistantLine(
                       rawData, seq: row.seq, pendingToolUseIDs: &toolQueue)
                {
                    lines.append(ChatLine(offset: row.byteOff, data: aligned))
                } else if let line = synthesizeClaudeLine(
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
            case .codex:
                if let rawData = hydratedBySeq[row.seq] {
                    lines.append(ChatLine(offset: row.byteOff, data: rawData))
                } else if let line = synthesizeCodexLine(for: row) {
                    lines.append(line)
                }
            case .omp, .pi:
                if let rawData = hydratedBySeq[row.seq] {
                    lines.append(ChatLine(offset: row.byteOff, data: rawData))
                } else if let line = synthesizePiLine(
                    for: row, state: state, pendingToolCallIDs: &piToolQueue)
                {
                    lines.append(line)
                }
            default:
                if let line = synthesizeClaudeLine(
                    for: row, state: &state, pendingToolUseIDs: &toolQueue)
                {
                    lines.append(line)
                }
            }
        }
        if updatesTailToolQueue {
            state.pendingClaudeToolUseIDs = toolQueue
            state.pendingPiToolCallIDs = piToolQueue
        }
        return lines
    }

    /// Keeps a hydrated raw Claude assistant line connected to the synthesized
    /// `proj-<seq>` `parentUuid` chain and records its real `tool_use` IDs so
    /// subsequent compact `tool_result` rows pair cleanly.
    private static func alignHydratedClaudeAssistantLine(
        _ rawData: Data,
        seq: Int,
        pendingToolUseIDs: inout [String]
    ) -> Data? {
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
                    pendingToolUseIDs.append(id)
                }
            }
        }
        return try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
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
        return try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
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
                [
                    "name": tool.name,
                    "args": Self.agyToolArgs(for: tool),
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

    /// Fallback Codex rollout line synthesis when a row is oversized (>512 KiB)
    /// or raw blob hydration is unavailable. Emits valid legacy-dialect envelopes
    /// that `CodexLineClassifier` and `CodexRecordDecoder` accept cleanly.
    private func synthesizeCodexLine(for row: ProjectedTranscriptRow) -> ChatLine? {
        let normalizedRole = (row.role ?? row.type ?? "system").lowercased()
        let rawType = (row.type ?? normalizedRole).lowercased()
        var envelope: [String: Any] = [:]
        if let ts = row.ts, !ts.isEmpty {
            envelope["timestamp"] = ts
        }

        if rawType == "session_meta" {
            envelope["type"] = "session_meta"
            envelope["payload"] = [
                "id": sessionID,
                "cwd": "",
            ]
        } else if rawType == "compacted" || rawType == "context_compacted" {
            envelope["type"] = "event_msg"
            envelope["payload"] = ["type": "context_compacted"]
        } else if normalizedRole == "user" || rawType == "user" || rawType == "user_message" {
            var message = row.text ?? ""
            if message.isEmpty, let images = row.images, !images.isEmpty {
                let totalBytes = images.reduce(0) { $0 + ($1.blob.bytes ?? Int($1.blob.length)) }
                message = "[image \(totalBytes) bytes]"
            }
            envelope["type"] = "event_msg"
            envelope["payload"] = [
                "type": "user_message",
                "message": message,
            ]
        } else if normalizedRole == "assistant" || rawType == "assistant" || rawType == "agent_message" {
            var message = row.text ?? ""
            if message.isEmpty, let summary = row.tools?.first?.summary {
                message = summary
            }
            envelope["type"] = "event_msg"
            envelope["payload"] = [
                "type": "agent_message",
                "message": message,
            ]
        } else {
            // Keep unmapped metadata lines as a known ignorable Codex record so
            // `CodexRolloutReducer` never flags them invalid or unknown.
            envelope["type"] = "token_usage_record"
            envelope["payload"] = [String: Any]()
        }

        guard let data = try? JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys]) else {
            return nil
        }
        return ChatLine(offset: row.byteOff, data: data)
    }

    /// Fallback Pi/OMP v3 tree line synthesis when a row is oversized (>512 KiB)
    /// or raw blob hydration is unavailable. Maintains a connected `id`/`parentId`
    /// chain so `PiTranscriptReducer` replays every synthesized record in order.
    private func synthesizePiLine(
        for row: ProjectedTranscriptRow,
        state: ProjectedState,
        pendingToolCallIDs: inout [String]
    ) -> ChatLine? {
        let normalizedRole = (row.role ?? row.type ?? "system").lowercased()
        let rawType = (row.type ?? normalizedRole).lowercased()

        if rawType == "session" {
            var payload: [String: Any] = [
                "type": "session",
                "version": 3,
                "id": sessionID,
            ]
            if let ts = row.ts, !ts.isEmpty { payload["timestamp"] = ts }
            guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
                return nil
            }
            return ChatLine(offset: row.byteOff, data: data)
        }
        if rawType == "title" {
            let payload: [String: Any] = [
                "type": "title",
                "title": row.text ?? "",
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
                return nil
            }
            return ChatLine(offset: row.byteOff, data: data)
        }

        let id = "proj-\(row.seq)"
        let previousType = row.seq > 0 ? state.rowsBySeq[row.seq - 1]?.type?.lowercased() : nil
        let parentID: Any =
            (row.seq > 0 && previousType != "session" && previousType != "title")
            ? "proj-\(row.seq - 1)" : NSNull()

        var payload: [String: Any] = [
            "id": id,
            "parentId": parentID,
        ]
        if let ts = row.ts, !ts.isEmpty {
            payload["timestamp"] = ts
        }

        if rawType == "compaction" {
            payload["type"] = "compaction"
            if let text = row.text, !text.isEmpty { payload["summary"] = text }
        } else if normalizedRole == "user" || rawType == "user" {
            payload["type"] = "message"
            var blocks: [[String: Any]] = []
            if let text = row.text, !text.isEmpty {
                blocks.append(["type": "text", "text": text])
            }
            if blocks.isEmpty, let images = row.images, !images.isEmpty {
                let totalBytes = images.reduce(0) { $0 + ($1.blob.bytes ?? Int($1.blob.length)) }
                blocks.append(["type": "text", "text": "[image \(totalBytes) bytes]"])
            }
            payload["message"] = [
                "role": "user",
                "content": blocks,
            ]
        } else if normalizedRole == "assistant" || rawType == "assistant" {
            payload["type"] = "message"
            var blocks: [[String: Any]] = []
            if let text = row.text, !text.isEmpty {
                blocks.append(["type": "text", "text": text])
            }
            let tools = row.tools ?? []
            for (idx, tool) in tools.enumerated() {
                let callID = "proj-call-\(row.seq)-\(idx)"
                pendingToolCallIDs.append(callID)
                var arguments: [String: Any] = [:]
                if let summary = tool.summary, !summary.isEmpty {
                    arguments["command"] = summary
                    arguments["path"] = summary
                }
                blocks.append([
                    "type": "toolCall",
                    "id": callID,
                    "name": tool.name,
                    "arguments": arguments,
                ])
            }
            if blocks.isEmpty, let images = row.images, !images.isEmpty {
                let totalBytes = images.reduce(0) { $0 + ($1.blob.bytes ?? Int($1.blob.length)) }
                blocks.append(["type": "text", "text": "[image \(totalBytes) bytes]"])
            }
            payload["message"] = [
                "role": "assistant",
                "content": blocks,
                "stopReason": tools.isEmpty ? "stop" : "toolUse",
            ]
        } else if normalizedRole == "toolresult" || normalizedRole == "tool" || rawType == "toolresult" {
            payload["type"] = "message"
            let callID = pendingToolCallIDs.isEmpty ? "proj-call-\(row.seq)" : pendingToolCallIDs.removeFirst()
            let toolName = row.tools?.first?.name ?? "tool"
            let resultText = row.text ?? row.tools?.first?.summary ?? ""
            payload["message"] = [
                "role": "toolResult",
                "toolCallId": callID,
                "toolName": toolName,
                "content": [["type": "text", "text": resultText]],
            ]
        } else {
            payload["type"] = "custom"
        }

        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
            return nil
        }
        return ChatLine(offset: row.byteOff, data: data)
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
