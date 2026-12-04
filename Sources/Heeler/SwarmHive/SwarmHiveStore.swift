import Foundation
import Observation

/// One room's members for the native hive, kept fresh while the hive is shown. A refresh that
/// fails keeps the members it had.
@MainActor
@Observable
final class SwarmHiveStore {
    let room: String
    private(set) var hive: SwarmHive?
    private(set) var error: String?
    /// The latest post seen from each member: one that scrolls out of the recent posts stays, and a member who leaves the roster loses theirs.
    private(set) var latestPosts: [String: SwarmRoomMessage] = [:]

    /// The room's posts for the native Board, merged from every tail read. A failed read keeps what it had.
    private(set) var board = SwarmRoomBoard()
    /// Whether a tail read has succeeded yet, so an empty Board can tell no posts from not yet read.
    private(set) var hasLoadedPosts = false
    /// Why the last tail read failed, until one succeeds.
    private(set) var postsError: String?

    @ObservationIgnored private let client: @Sendable () async throws -> SwarmRoomsClient?
    @ObservationIgnored private var latest = 0
    @ObservationIgnored private var latestPostsTicket = 0
    @ObservationIgnored private var boardTicket = 0

    init(room: String, client: @escaping @Sendable () async throws -> SwarmRoomsClient?) {
        self.room = room
        self.client = client
    }

    func refresh() async {
        latest += 1
        let ticket = latest
        do {
            guard let client = try await client() else {
                guard ticket == latest, !Task.isCancelled else { return }
                error = String(localized: "Swarm is unavailable on this Host.")
                return
            }
            let members = try await client.roster(room: room)
            guard ticket == latest, !Task.isCancelled else { return }
            let next = SwarmHive(members: members)
            hive = next
            let present = next.memberIDs
            latestPosts = latestPosts.filter { present.contains($0.key) }
            error = nil
        } catch {
            guard ticket == latest, !Task.isCancelled else { return }
            self.error = (error as? SwarmRoomsError)?.errorDescription
                ?? String(localized: "Could not load the hive.")
        }
    }

    /// The Board's posts alone: a read of the tail merged into the board, with no member state kept from it.
    func refreshBoard() async {
        boardTicket += 1
        let ticket = boardTicket
        guard let posts = await readTail(isCurrent: { ticket == self.boardTicket }) else { return }
        board.merge(posts)
        hasLoadedPosts = true
    }

    /// The cards' last posts. A read that fails keeps the ones it had, and a quiet member keeps the last one seen.
    func refreshPosts() async {
        latestPostsTicket += 1
        let ticket = latestPostsTicket
        guard let posts = await readTail(isCurrent: { ticket == self.latestPostsTicket }) else { return }
        var latest = latestPosts
        for post in posts { latest[post.sender] = post }
        if let present = hive?.memberIDs { latest = latest.filter { present.contains($0.key) } }
        latestPosts = latest
    }

    /// The room's recent posts, or nil when the read failed (and `postsError` says why) or was overtaken.
    private func readTail(isCurrent: () -> Bool) async -> [SwarmRoomMessage]? {
        let posts: [SwarmRoomMessage]
        do {
            guard let client = try await client() else {
                if isCurrent(), !Task.isCancelled { postsError = String(localized: "Swarm is unavailable on this Host.") }
                return nil
            }
            posts = try await client.recent(room: room)
        } catch {
            if isCurrent(), !Task.isCancelled {
                postsError = (error as? SwarmRoomsError)?.errorDescription ?? String(localized: "Could not load the posts.")
            }
            return nil
        }
        guard isCurrent(), !Task.isCancelled else { return nil }
        postsError = nil
        return posts
    }

    /// The posts a member sent or was sent, oldest first.
    func posts(of member: String) async throws -> [SwarmRoomMessage] {
        guard let client = try await client() else { throw SwarmRoomsError.commandFailed }
        return try await client.recent(room: room).filter { Self.involves($0, member: member) }
    }

    func seatStats(for member: String) async -> SwarmSeatStats? {
        guard let client = try? await client(),
              let stats = try? await client.stats(room: room)
        else { return nil }
        return stats.seats[member]
    }

    func workerLogs(for member: String, lines: Int = 50) async -> String? {
        guard let client = try? await client() else { return nil }
        return await client.workerLogs(room: room, agent: member, lines: lines)
    }

    func sendMessage(to member: String, body: String) async throws {
        guard let client = try await client() else { throw SwarmRoomsError.commandFailed }
        try await client.post(room: room, recipients: "@\(member)", body: body)
    }

    static func involves(_ message: SwarmRoomMessage, member: String) -> Bool {
        message.sender == member
            || message.recipients.split(separator: ",").contains { $0 == member[...] || $0 == "@\(member)"[...] }
    }
}
