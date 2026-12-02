import Foundation
import HeelerSSH

struct SwarmRoom: Decodable, Identifiable, Sendable, Equatable {
    let id: String
    let title: String
    let present: Int
    let messages: Int
    let working: Int
    let blocked: Int
    let stalled: Bool
    /// Milliseconds since 1970 of the room's last post; 0 when the CLI does not say.
    let lastActivityMs: Int64

    var displayName: String { title.isEmpty ? id : title }
    var lastActivity: Date? {
        lastActivityMs > 0 ? Date(timeIntervalSince1970: Double(lastActivityMs) / 1000) : nil
    }

    init(
        id: String, title: String = "", present: Int = 0, messages: Int = 0, working: Int = 0,
        blocked: Int = 0, stalled: Bool = false, lastActivityMs: Int64 = 0
    ) {
        self.id = id
        self.title = title
        self.present = present
        self.messages = messages
        self.working = working
        self.blocked = blocked
        self.stalled = stalled
        self.lastActivityMs = lastActivityMs
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        title = try values.decodeIfPresent(String.self, forKey: .title) ?? ""
        present = try values.decodeIfPresent(Int.self, forKey: .present) ?? 0
        messages = try values.decodeIfPresent(Int.self, forKey: .messages) ?? 0
        working = try values.decodeIfPresent(Int.self, forKey: .working) ?? 0
        blocked = try values.decodeIfPresent(Int.self, forKey: .blocked) ?? 0
        stalled = try values.decodeIfPresent(Bool.self, forKey: .stalled) ?? false
        lastActivityMs = try values.decodeIfPresent(Int64.self, forKey: .lastActivityMs) ?? 0
    }

    /// Newest activity first; rooms that never said when go last, and ties keep a stable order.
    static func byRecentActivity(_ rooms: [SwarmRoom]) -> [SwarmRoom] {
        rooms.sorted { ($0.lastActivityMs, $1.id) > ($1.lastActivityMs, $0.id) }
    }

    private enum CodingKeys: String, CodingKey {
        case id = "room"
        case title, present, messages, working, blocked, stalled
        case lastActivityMs = "last_activity_ms"
    }
}

/// A room the CLI put away: it can be read, not posted to.
struct SwarmArchivedRoom: Decodable, Identifiable, Sendable, Equatable {
    /// `<room>:<epoch-ms>`.
    let id: String
    let room: String
    let title: String
    let messages: Int
    let archivedMs: Int64

    var displayName: String { title.isEmpty ? room : title }
    var archivedAt: Date? {
        archivedMs > 0 ? Date(timeIntervalSince1970: Double(archivedMs) / 1000) : nil
    }

    init(id: String, room: String, title: String = "", messages: Int = 0, archivedMs: Int64 = 0) {
        self.id = id
        self.room = room
        self.title = title
        self.messages = messages
        self.archivedMs = archivedMs
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        room = try values.decodeIfPresent(String.self, forKey: .room)
            ?? String(id.split(separator: ":").first ?? "")
        title = try values.decodeIfPresent(String.self, forKey: .title) ?? ""
        messages = try values.decodeIfPresent(Int.self, forKey: .messages) ?? 0
        archivedMs = try values.decodeIfPresent(Int64.self, forKey: .archivedMs) ?? 0
    }

    static func byRecentArchive(_ rooms: [SwarmArchivedRoom]) -> [SwarmArchivedRoom] {
        rooms.sorted { ($0.archivedMs, $1.id) > ($1.archivedMs, $0.id) }
    }

    private enum CodingKeys: String, CodingKey {
        case id = "archive_id"
        case room, title, messages
        case archivedMs = "archived_ms"
    }
}

struct SwarmRoomMember: Decodable, Identifiable, Sendable, Equatable {
    let id: String
    let present: Bool
    let state: String?
    let doing: String?
    let role: String?
    /// The track the coordinator put this member on; the hive groups by it.
    let track: String?
    let model: String?
    let harness: String?
    let verified: Bool

    init(
        id: String, present: Bool, state: String? = nil, doing: String? = nil, role: String? = nil,
        track: String? = nil, model: String? = nil, harness: String? = nil, verified: Bool = false
    ) {
        self.id = id
        self.present = present
        self.state = state
        self.doing = doing
        self.role = role
        self.track = track
        self.model = model
        self.harness = harness
        self.verified = verified
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        present = try values.decode(Bool.self, forKey: .present)
        state = try values.decodeIfPresent(String.self, forKey: .state)
        doing = try values.decodeIfPresent(String.self, forKey: .doing)
        role = try values.decodeIfPresent(String.self, forKey: .role)
        track = try values.decodeIfPresent(String.self, forKey: .track)
        model = try values.decodeIfPresent(String.self, forKey: .model)
        harness = try values.decodeIfPresent(String.self, forKey: .harness)
        verified = (try? values.decodeIfPresent(Bool.self, forKey: .verified)) ?? false
    }

    private enum CodingKeys: String, CodingKey {
        case id = "agent"
        case present, state, doing, role, track, model, harness, verified
    }
}

struct SwarmRoomMessage: Decodable, Identifiable, Sendable {
    let id: String
    let sender: String
    let recipients: String
    let body: String

    var plainBody: AttributedString {
        let scalars = body.unicodeScalars
        let end = scalars.index(scalars.startIndex, offsetBy: 16_384, limitedBy: scalars.endIndex)
            ?? scalars.endIndex
        return AttributedString(String(scalars[..<end]) + (end == scalars.endIndex ? "" : "…"))
    }

    private enum CodingKeys: String, CodingKey {
        case id, body
        case sender = "from"
        case recipients = "to"
    }
}

enum SwarmRoomsError: LocalizedError, Equatable {
    case commandFailed
    case invalidResponse
    case watchEnded
    case invalidPost
    case roomUnavailable
    case postOutcomeUnknown
    case postNotSent
    case notStarted

    var errorDescription: String? {
        switch self {
        case .commandFailed: String(localized: "The Swarm command failed.")
        case .invalidResponse: String(localized: "Swarm returned unreadable data.")
        case .watchEnded: String(localized: "The live message feed disconnected.")
        case .invalidPost: String(localized: "Use a valid recipient and a regular message.")
        case .roomUnavailable: String(localized: "This room is no longer listed.")
        case .postOutcomeUnknown: String(localized: "Swarm did not confirm delivery. Check the timeline before sending again.")
        case .postNotSent: String(localized: "Nothing was sent. Try again.")
        case .notStarted: String(localized: "The Host's SSH connection was not ready for the Swarm command.")
        }
    }
}

struct SwarmRoomsClient: Sendable {
    private let execute: @Sendable (String, Data, Bool) async throws -> SSHExecResult
    private let openWatch: @Sendable (String) async throws -> any WindowsTerminalExecChannel

    static let timelineLimit = 100
    private static let maximumRecordBytes = 1_048_576

    // Match Python's str.strip() before checking its reserved shutdown body.
    private static let messageWhitespace = CharacterSet(charactersIn:
        "\u{0009}\u{000A}\u{000B}\u{000C}\u{000D}\u{001C}\u{001D}\u{001E}\u{001F}\u{0020}\u{0085}\u{00A0}"
            + "\u{1680}\u{2000}\u{2001}\u{2002}\u{2003}\u{2004}\u{2005}\u{2006}\u{2007}\u{2008}\u{2009}\u{200A}"
            + "\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}")

    init(
        execute: @escaping @Sendable (_ command: String, _ input: Data, _ waitsForSlot: Bool) async throws -> SSHExecResult,
        openWatch: @escaping @Sendable (String) async throws -> any WindowsTerminalExecChannel
    ) {
        self.execute = execute
        self.openWatch = openWatch
    }

    func rooms(waitsForSlot: Bool = true) async throws -> [SwarmRoom]? {
        let result = try await execute(SwarmRoomsCommand.rooms(), Data(), waitsForSlot)
        if result.reachedEOF && result.exitStatus == 127 { return nil }
        return try Self.decode([SwarmRoom].self, result: result)
    }

    func archivedRooms(waitsForSlot: Bool = true) async throws -> [SwarmArchivedRoom] {
        let result = try await execute(SwarmRoomsCommand.archivedRooms(), Data(), waitsForSlot)
        return try Self.decode([SwarmArchivedRoom].self, result: result)
    }

    /// Whether the swarm CLI is on the Host. A Host that cannot say throws.
    func isInstalled(waitsForSlot: Bool = true) async throws -> Bool {
        let result = try await execute(SwarmRoomsCommand.installed(), Data(), waitsForSlot)
        guard result.reachedEOF else { throw SwarmRoomsError.commandFailed }
        return result.exitStatus == 0
    }

    func waitForAvailability(
        sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async -> Bool {
        for delay in [Duration.zero, .seconds(2), .seconds(5)] {
            do {
                if delay > .zero { try await sleep(delay) }
                return try await rooms() != nil
            } catch {
                if Task.isCancelled { return false }
            }
        }
        return false
    }

    func roster(room: String) async throws -> [SwarmRoomMember] {
        guard Self.isRoom(room) else { throw SwarmRoomsError.invalidResponse }
        let result = try await execute(SwarmRoomsCommand.roster(room: room), Data(), true)
        return try Self.decode([SwarmRoomMember].self, result: result)
    }

    /// The room's latest posts, oldest first, in one exec.
    func recent(room: String, count: Int = SwarmRoomsClient.timelineLimit) async throws -> [SwarmRoomMessage] {
        guard Self.isRoom(room) else { throw SwarmRoomsError.invalidResponse }
        let result = try await execute(SwarmRoomsCommand.tail(room: room, count: count), Data(), true)
        guard result.reachedEOF, result.exitStatus == 0 else { throw SwarmRoomsError.commandFailed }
        let decoder = JSONDecoder()
        return result.stdout.split(separator: 0x0A).compactMap { try? decoder.decode(SwarmRoomMessage.self, from: Data($0)) }
    }

    func watch(
        room: String, receive: @Sendable (SwarmRoomMessage) async -> Void
    ) async throws {
        guard Self.isRoom(room) else { throw SwarmRoomsError.invalidResponse }
        let channel = try await openWatch(SwarmRoomsCommand.watch(room: room, count: Self.timelineLimit))
        do {
            try await Self.readMessages(channel, receive: receive)
        } catch {
            try? await channel.close(timeout: .seconds(2))
            throw error
        }
        try? await channel.close(timeout: .seconds(2))
        throw SwarmRoomsError.watchEnded
    }

    func post(room: String, recipients: String, body: String) async throws {
        let trimmed = body.trimmingCharacters(in: Self.messageWhitespace)
        guard Self.isRoom(room), Self.isRecipients(recipients), !trimmed.isEmpty, trimmed != "__SHUTDOWN__" else {
            throw SwarmRoomsError.invalidPost
        }
        try Task.checkCancellation()
        let listed: [SwarmRoom]?
        do {
            listed = try await rooms(waitsForSlot: false)
        } catch SwarmRoomsError.notStarted {
            throw SwarmRoomsError.postNotSent
        }
        guard listed?.contains(where: { $0.id == room }) == true else {
            throw SwarmRoomsError.roomUnavailable
        }
        try Task.checkCancellation()
        let result: SSHExecResult
        do {
            result = try await execute(
                SwarmRoomsCommand.post(room: room, recipients: recipients), Data(body.utf8), false)
        } catch SwarmRoomsError.notStarted {
            throw SwarmRoomsError.postNotSent
        } catch {
            throw SwarmRoomsError.postOutcomeUnknown
        }
        guard result.reachedEOF, result.exitStatus == 0 else {
            throw SwarmRoomsError.postOutcomeUnknown
        }
    }

    private static func isRoom(_ id: String) -> Bool {
        id != "." && id != ".." && isID(id[...])
    }

    private static func isRecipients(_ recipients: String) -> Bool {
        !recipients.isEmpty && recipients.split(separator: ",", omittingEmptySubsequences: false).allSatisfy { recipient in
            isID(recipient.first == "@" ? recipient.dropFirst() : recipient)
        }
    }

    private static func isID(_ id: Substring) -> Bool {
        !id.isEmpty && id.utf8.allSatisfy { byte in
            switch byte {
            case 45, 46, 48...57, 65...90, 95, 97...122: true
            default: false
            }
        }
    }

    private static func decode<T: Decodable>(_ type: T.Type, result: SSHExecResult) throws -> T {
        guard result.reachedEOF, result.exitStatus == 0 else { throw SwarmRoomsError.commandFailed }
        guard let decoded = try? JSONDecoder().decode(type, from: result.stdout) else {
            throw SwarmRoomsError.invalidResponse
        }
        return decoded
    }

    private static func readMessages(
        _ channel: any WindowsTerminalExecChannel,
        receive: @Sendable (SwarmRoomMessage) async -> Void
    ) async throws {
        var pending = Data()
        var discardingRecord = false
        let decoder = JSONDecoder()
        while true {
            try Task.checkCancellation()
            let bytes: Data?
            do {
                bytes = try await channel.read(maximumBytes: 16_384, timeout: .seconds(30))
            } catch SSHError.timedOut {
                continue
            }
            guard let bytes else { return }
            var remaining = bytes[...]
            while let newline = remaining.firstIndex(of: 0x0A) {
                let tail = remaining[..<newline]
                if !discardingRecord, pending.count + tail.count <= maximumRecordBytes {
                    pending.append(tail)
                    if let message = try? decoder.decode(SwarmRoomMessage.self, from: pending) {
                        try Task.checkCancellation()
                        await receive(message)
                    }
                }
                pending.removeAll(keepingCapacity: true)
                discardingRecord = false
                remaining = remaining[remaining.index(after: newline)...]
            }
            guard !discardingRecord else { continue }
            if pending.count + remaining.count > maximumRecordBytes {
                pending.removeAll(keepingCapacity: true)
                discardingRecord = true
            } else {
                pending.append(remaining)
            }
        }
    }
}
