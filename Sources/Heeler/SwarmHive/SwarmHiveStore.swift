import Foundation
import Observation

/// One room's members for the native hive, kept fresh while the hive is shown. A refresh that
/// fails keeps the members it had.
@MainActor
@Observable
final class SwarmHiveStore {
    static let rosterMinInterval: Duration = .seconds(4)
    static let rosterStep: Duration = .seconds(4)
    static let rosterMaxInterval: Duration = .seconds(12)
    static let initialTailLimit: Int = SwarmRoomsClient.timelineLimit
    static let tailExpansionStep: Int = 100
    static let maxTailLimit: Int = SwarmRoomBoard.defaultCap

    static func nextRosterInterval(after current: Duration, changed: Bool) -> Duration {
        guard !changed else { return rosterMinInterval }
        return min(current + rosterStep, rosterMaxInterval)
    }

    let source: SwarmRoomSource
    let room: String
    var isArchived: Bool {
        if case .archived = source { return true }
        return false
    }
    var canPost: Bool { !isArchived }

    private(set) var hive: SwarmHive?
    private(set) var error: String?
    /// The latest post seen from each member: one that scrolls out of the recent posts stays, and a member who leaves the roster loses theirs.
    private(set) var latestPosts: [String: SwarmRoomMessage] = [:]

    /// The room's posts for the native Board, merged from every tail read and live watch post. A failed read keeps what it had.
    private(set) var board = SwarmRoomBoard()
    /// Whether a tail read or live watch has succeeded yet, so an empty Board can tell no posts from not yet read.
    private(set) var hasLoadedPosts = false
    /// Why the last tail read failed, until one succeeds.
    private(set) var postsError: String?
    /// Current `-n` window requested for bounded older-post expansion (100 up to 500).
    private(set) var tailLimit: Int = SwarmHiveStore.initialTailLimit
    /// Whether an older-post expansion request is currently in flight.
    private(set) var isLoadingOlderPosts = false
    /// Whether the most recent tail read filled the current window, suggesting older posts may exist.
    private(set) var mayHaveMoreOlderPosts = false

    var canLoadOlderPosts: Bool {
        mayHaveMoreOlderPosts && max(tailLimit, board.posts.count) < Self.maxTailLimit && !isLoadingOlderPosts
    }

    /// Broadcast target plus every known valid single-recipient roster member, coordinator first, sorted stably.
    var availableRecipients: [String] {
        var names = ["all"]
        var seen: Set<String> = ["all"]
        if let queen = hive?.queen, SwarmRoomsClient.isSingleRecipientID(queen.id), seen.insert(queen.id).inserted {
            names.append(queen.id)
        }
        for bee in (hive?.bees ?? []).sorted(by: { ($0.status == .gone ? 1 : 0, $0.id) < ($1.status == .gone ? 1 : 0, $1.id) })
        where SwarmRoomsClient.isSingleRecipientID(bee.id) && seen.insert(bee.id).inserted {
            names.append(bee.id)
        }
        return names
    }

    @ObservationIgnored private let client: @Sendable () async throws -> SwarmRoomsClient?
    @ObservationIgnored private var latest = 0
    @ObservationIgnored private var latestPostsTicket = 0
    @ObservationIgnored private var boardTicket = 0
    @ObservationIgnored private var lastRosterStdout: Data?
    @ObservationIgnored private var lastPostsTailStdout: Data?
    @ObservationIgnored private var lastBoardTailStdout: Data?
    @ObservationIgnored private var cachedMemberIDs: Set<String> = []

    init(room: String, client: @escaping @Sendable () async throws -> SwarmRoomsClient?) {
        self.source = .live(room: room)
        self.room = room
        self.client = client
    }

    init(source: SwarmRoomSource, client: @escaping @Sendable () async throws -> SwarmRoomsClient?) {
        self.source = source
        switch source {
        case .live(let room): self.room = room
        case .archived(let id): self.room = id
        }
        self.client = client
    }

    func refresh() async {
        guard !isArchived else { return }
        _ = await refreshRoster()
    }

    /// Refreshes the roster and returns whether the hive changed. Unchanged responses trigger zero `@Observable` writes.
    @discardableResult
    func refreshRoster() async -> Bool {
        guard !isArchived else { return false }
        latest += 1
        let ticket = latest
        do {
            guard let client = try await client() else {
                guard ticket == latest, !Task.isCancelled else { return false }
                let message = String(localized: "Swarm is unavailable on this Host.")
                if error != message { error = message }
                return false
            }
            let fetched = try await client.roster(room: room, ifChangedFrom: lastRosterStdout)
            guard ticket == latest, !Task.isCancelled else { return false }
            switch fetched {
            case .unchanged:
                if error != nil { error = nil }
                return false
            case .updated(let members, let stdout):
                lastRosterStdout = stdout
                let next = SwarmHive(members: members)
                let hiveChanged = hive != next
                if hiveChanged {
                    hive = next
                    let present = next.memberIDs
                    if present != cachedMemberIDs {
                        cachedMemberIDs = present
                        lastPostsTailStdout = nil
                    }
                    let filtered = latestPosts.filter { present.contains($0.key) }
                    if filtered != latestPosts {
                        latestPosts = filtered
                    }
                }
                if error != nil { error = nil }
                return hiveChanged
            }
        } catch {
            guard ticket == latest, !Task.isCancelled else { return false }
            let message = (error as? SwarmRoomsError)?.errorDescription
                ?? String(localized: "Could not load the hive.")
            if self.error != message { self.error = message }
            return false
        }
    }

    /// The Board's posts alone: a read of the tail merged into the board, with no member state kept from it.
    func refreshBoard() async {
        boardTicket += 1
        let ticket = boardTicket
        let requestedCount = tailLimit
        switch await readTail(
            count: requestedCount,
            previousStdout: lastBoardTailStdout,
            isCurrent: { ticket == self.boardTicket }
        ) {
        case .failedOrOvertaken:
            return
        case .unchanged:
            if !hasLoadedPosts { hasLoadedPosts = true }
        case .updated(let posts, let stdout):
            lastBoardTailStdout = stdout
            _ = mergeIntoBoard(posts)
            mayHaveMoreOlderPosts = posts.count >= requestedCount && requestedCount < Self.maxTailLimit
            if !hasLoadedPosts { hasLoadedPosts = true }
        }
    }

    /// Raises the bounded `-n` window toward `maxTailLimit` (500), growing from
    /// `max(tailLimit, board.posts.count)` so live incoming posts never starve pagination.
    /// Returns the number of newly added older posts.
    @discardableResult
    func loadOlderPosts() async -> Int {
        guard canLoadOlderPosts else { return 0 }
        let baseLimit = max(tailLimit, board.posts.count)
        let requestedTailLimit = min(baseLimit + Self.tailExpansionStep, Self.maxTailLimit)
        isLoadingOlderPosts = true
        defer { isLoadingOlderPosts = false }
        let countBefore = board.posts.count
        boardTicket += 1
        let ticket = boardTicket
        switch await readTail(
            count: requestedTailLimit,
            previousStdout: nil,
            isCurrent: { ticket == self.boardTicket }
        ) {
        case .failedOrOvertaken:
            return 0
        case .unchanged:
            mayHaveMoreOlderPosts = board.posts.count >= requestedTailLimit && requestedTailLimit < Self.maxTailLimit
            return 0
        case .updated(let posts, let stdout):
            tailLimit = max(tailLimit, requestedTailLimit)
            lastBoardTailStdout = stdout
            _ = mergeIntoBoard(posts)
            if !hasLoadedPosts { hasLoadedPosts = true }
            let added = max(0, board.posts.count - countBefore)
            mayHaveMoreOlderPosts = posts.count >= requestedTailLimit && requestedTailLimit < Self.maxTailLimit
            return added
        }
    }

    /// The cards' last posts. A read that fails keeps the ones it had, and a quiet member keeps the last one seen.
    func refreshPosts() async {
        guard !isArchived else { return }
        latestPostsTicket += 1
        let ticket = latestPostsTicket
        switch await readTail(
            count: Self.initialTailLimit,
            previousStdout: lastPostsTailStdout,
            isCurrent: { ticket == self.latestPostsTicket }
        ) {
        case .failedOrOvertaken, .unchanged:
            return
        case .updated(let posts, let stdout):
            lastPostsTailStdout = stdout
            _ = applyLatestPosts(posts)
        }
    }

    /// Applies one live message from the watch stream to both the Board and per-member latest posts.
    func applyLiveMessage(_ message: SwarmRoomMessage) {
        _ = applyLiveMessages([message])
    }

    /// Applies a batch of live messages from the watch stream to both the Board and per-member latest posts,
    /// returning whether either changed.
    @discardableResult
    func applyLiveMessages(_ messages: [SwarmRoomMessage]) -> Bool {
        if postsError != nil { postsError = nil }
        if !hasLoadedPosts { hasLoadedPosts = true }
        guard !messages.isEmpty else { return false }
        let boardChanged = mergeIntoBoard(messages)
        let postsChanged = applyLatestPosts(messages)
        if !isArchived, board.posts.count >= tailLimit, tailLimit < Self.maxTailLimit {
            mayHaveMoreOlderPosts = true
        }
        return boardChanged || postsChanged
    }

    /// Streams posts over a persistent `swarm watch` channel until cancelled, falling back to adaptive tail polling
    /// when watch is unavailable or disconnects. Archived rooms perform one read-only tail fetch and return.
    func watchPosts(onActivity: (@MainActor @Sendable () -> Void)? = nil) async {
        if isArchived {
            await refreshBoard()
            return
        }
        var fallbackInterval = Self.rosterMinInterval
        while !Task.isCancelled {
            let attempt = WatchAttemptState()
            do {
                guard let client = try await client() else {
                    guard !Task.isCancelled else { return }
                    let message = String(localized: "Swarm is unavailable on this Host.")
                    if postsError != message { postsError = message }
                    try? await Task.sleep(for: fallbackInterval)
                    fallbackInterval = Self.nextRosterInterval(after: fallbackInterval, changed: false)
                    continue
                }
                try await client.watchBatched(
                    room: room,
                    onOpen: { [weak self] in
                        await MainActor.run {
                            guard let self, !Task.isCancelled else { return }
                            attempt.opened = true
                            if self.postsError != nil { self.postsError = nil }
                            if !self.hasLoadedPosts {
                                attempt.markLoadedTask?.cancel()
                                attempt.markLoadedTask = Task { @MainActor [weak self = self] in
                                    try? await Task.sleep(for: .milliseconds(500))
                                    guard let self, !Task.isCancelled else { return }
                                    if !self.hasLoadedPosts { self.hasLoadedPosts = true }
                                }
                            }
                        }
                    },
                    receiveBatch: { [weak self] batch in
                        await MainActor.run {
                            guard let self, !Task.isCancelled else { return }
                            attempt.markLoadedTask?.cancel()
                            let changed = self.applyLiveMessages(batch)
                            if changed { onActivity?() }
                        }
                    })
                attempt.markLoadedTask?.cancel()
            } catch {
                attempt.markLoadedTask?.cancel()
                guard !Task.isCancelled else { return }
                if attempt.opened {
                    fallbackInterval = Self.rosterMinInterval
                }
                let changed = await refreshFallbackTail()
                guard !Task.isCancelled else { return }
                if changed { onActivity?() }
                fallbackInterval = Self.nextRosterInterval(after: fallbackInterval, changed: changed)
                try? await Task.sleep(for: fallbackInterval)
            }
        }
    }

    private enum TailFetch {
        case failedOrOvertaken
        case unchanged
        case updated([SwarmRoomMessage], stdout: Data)
    }

    @MainActor
    private final class WatchAttemptState {
        var opened = false
        var markLoadedTask: Task<Void, Never>?
    }

    private func refreshFallbackTail() async -> Bool {
        boardTicket += 1
        let currentBoardTicket = boardTicket
        latestPostsTicket += 1
        let currentPostsTicket = latestPostsTicket
        let previousStdout: Data? = if let boardStdout = lastBoardTailStdout, boardStdout == lastPostsTailStdout {
            boardStdout
        } else {
            nil
        }
        let requestedCount = tailLimit
        switch await readTail(
            count: requestedCount,
            previousStdout: previousStdout,
            isCurrent: { currentBoardTicket == self.boardTicket && currentPostsTicket == self.latestPostsTicket }
        ) {
        case .failedOrOvertaken:
            return false
        case .unchanged:
            if !hasLoadedPosts { hasLoadedPosts = true }
            return false
        case .updated(let posts, let stdout):
            lastBoardTailStdout = stdout
            lastPostsTailStdout = stdout
            let boardChanged = mergeIntoBoard(posts)
            let postsChanged = applyLatestPosts(posts)
            mayHaveMoreOlderPosts = posts.count >= requestedCount && requestedCount < Self.maxTailLimit
            if !hasLoadedPosts { hasLoadedPosts = true }
            return boardChanged || postsChanged
        }
    }

    @discardableResult
    private func mergeIntoBoard(_ messages: [SwarmRoomMessage]) -> Bool {
        guard !messages.isEmpty else { return false }
        var novel: [SwarmRoomMessage] = []
        for message in messages where !board.knownIDs.contains(.stream(message.id)) {
            novel.append(message)
        }
        guard !novel.isEmpty else { return false }
        var next = board
        next.merge(novel)
        guard next != board else { return false }
        board = next
        return true
    }

    @discardableResult
    private func applyLatestPosts(_ posts: [SwarmRoomMessage]) -> Bool {
        guard !posts.isEmpty else { return false }
        let present = hive != nil ? cachedMemberIDs : nil
        var batchLatest: [String: SwarmRoomMessage] = [:]
        for post in posts {
            if let present, !present.contains(post.sender) { continue }
            if Self.shouldReplace(existing: batchLatest[post.sender], with: post) {
                batchLatest[post.sender] = post
            }
        }
        guard !batchLatest.isEmpty else { return false }
        var hasChange = false
        for (sender, post) in batchLatest {
            if Self.shouldReplace(existing: latestPosts[sender], with: post) {
                hasChange = true
                break
            }
        }
        guard hasChange else { return false }
        var next = latestPosts
        for (sender, post) in batchLatest {
            if Self.shouldReplace(existing: next[sender], with: post) {
                next[sender] = post
            }
        }
        latestPosts = next
        return true
    }

    private static func shouldReplace(existing: SwarmRoomMessage?, with candidate: SwarmRoomMessage) -> Bool {
        guard let existing else { return true }
        if existing == candidate { return false }
        if let existingKey = parseStreamID(existing.id), let candidateKey = parseStreamID(candidate.id) {
            return candidateKey >= existingKey
        }
        return true
    }

    private static func parseStreamID(_ id: String) -> (UInt64, UInt64)? {
        let bytes = id.utf8
        guard let dash = bytes.firstIndex(of: 0x2D) else { return nil }
        guard let ms = parseUInt64(bytes[..<dash]),
              let seq = parseUInt64(bytes[bytes.index(after: dash)...])
        else { return nil }
        return (ms, seq)
    }

    private static func parseUInt64(_ bytes: Substring.UTF8View) -> UInt64? {
        guard !bytes.isEmpty else { return nil }
        var value: UInt64 = 0
        for byte in bytes {
            guard byte >= 0x30, byte <= 0x39 else { return nil }
            let (mul, overflow1) = value.multipliedReportingOverflow(by: 10)
            let (add, overflow2) = mul.addingReportingOverflow(UInt64(byte - 0x30))
            guard !overflow1, !overflow2 else { return nil }
            value = add
        }
        return value
    }

    /// The room's recent posts, or `.failedOrOvertaken` when the read failed (and `postsError` says why) or was overtaken.
    private func readTail(count: Int, previousStdout: Data?, isCurrent: () -> Bool) async -> TailFetch {
        let fetched: SwarmRoomsClient.CachedFetch<[SwarmRoomMessage]>
        do {
            guard let client = try await client() else {
                if isCurrent(), !Task.isCancelled {
                    let message = String(localized: "Swarm is unavailable on this Host.")
                    if postsError != message { postsError = message }
                }
                return .failedOrOvertaken
            }
            switch source {
            case .live(let roomName):
                fetched = try await client.recent(room: roomName, count: count, ifChangedFrom: previousStdout)
            case .archived(let archiveID):
                fetched = try await client.archivedRecent(
                    archiveID: archiveID, count: count, ifChangedFrom: previousStdout)
            }
        } catch {
            if isCurrent(), !Task.isCancelled {
                let message = (error as? SwarmRoomsError)?.errorDescription ?? String(localized: "Could not load the posts.")
                if postsError != message { postsError = message }
            }
            return .failedOrOvertaken
        }
        guard isCurrent(), !Task.isCancelled else { return .failedOrOvertaken }
        if postsError != nil { postsError = nil }
        switch fetched {
        case .unchanged:
            return .unchanged
        case .updated(let posts, let stdout):
            return .updated(posts, stdout: stdout)
        }
    }

    /// The posts a member sent or was sent, oldest first.
    func posts(of member: String) async throws -> [SwarmRoomMessage] {
        guard !isArchived else { return [] }
        guard let client = try await client() else { throw SwarmRoomsError.commandFailed }
        return try await client.recent(room: room).filter { Self.involves($0, member: member) }
    }

    func seatStats(for member: String) async -> SwarmSeatStats? {
        guard !isArchived,
              let client = try? await client(),
              let stats = try? await client.stats(room: room)
        else { return nil }
        return stats.seats[member]
    }

    func workerLogs(for member: String, lines: Int = 50) async -> String? {
        guard !isArchived, let client = try? await client() else { return nil }
        return await client.workerLogs(room: room, agent: member, lines: lines)
    }

    func sendMessage(to member: String, body: String) async throws {
        try await sendMessage(recipients: "@\(member)", body: body)
    }

    /// Sends a room message to `"all"` / `"@all"` or specific `@member` recipients.
    /// Blank targets are rejected rather than converted to a broadcast.
    /// Archived rooms are read-only and refuse posting.
    func sendMessage(recipients: String, body: String) async throws {
        guard !isArchived else { throw SwarmRoomsError.roomUnavailable }
        let trimmedTarget = recipients.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTarget.isEmpty else { throw SwarmRoomsError.invalidPost }
        guard let client = try await client() else { throw SwarmRoomsError.commandFailed }
        let normalizedRecipients = trimmedTarget == "@all" ? "all" : trimmedTarget
        try await client.post(room: room, recipients: normalizedRecipients, body: body)
    }

    static func involves(_ message: SwarmRoomMessage, member: String) -> Bool {
        message.sender == member
            || message.recipients.split(separator: ",").contains { $0 == member[...] || $0 == "@\(member)"[...] }
    }
}
