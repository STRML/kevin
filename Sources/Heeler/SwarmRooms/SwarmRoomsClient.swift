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
    let workspace: String?
    let joined: String?
    let stateAt: String?
    let groups: [String]

    var joinedDate: Date? { Self.parseISO8601(joined) }
    var stateUpdatedDate: Date? { Self.parseISO8601(stateAt) }

    init(
        id: String, present: Bool, state: String? = nil, doing: String? = nil, role: String? = nil,
        track: String? = nil, model: String? = nil, harness: String? = nil, verified: Bool = false,
        workspace: String? = nil, joined: String? = nil, stateAt: String? = nil, groups: [String] = []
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
        self.workspace = workspace
        self.joined = joined
        self.stateAt = stateAt
        self.groups = groups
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
        workspace = try values.decodeIfPresent(String.self, forKey: .workspace)
        joined = try values.decodeIfPresent(String.self, forKey: .joined)
        stateAt = try values.decodeIfPresent(String.self, forKey: .stateAt)
        groups = (try? values.decodeIfPresent([String].self, forKey: .groups)) ?? []
    }

    private static let isoWithFractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let isoPlain = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

    private static func parseISO8601(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        if let d = try? Self.isoWithFractional.parse(raw) { return d }
        return try? Self.isoPlain.parse(raw)
    }

    private enum CodingKeys: String, CodingKey {
        case id = "agent"
        case present, state, doing, role, track, model, harness, verified
        case workspace, joined, groups
        case stateAt = "state_at"
    }
}

struct SwarmSeatStats: Decodable, Equatable, Sendable {
    let posts: Int
    let bytes: Int
    let acks: Int
    let deliveries: Int
    let wakes: Int
    let held: Int

    init(posts: Int = 0, bytes: Int = 0, acks: Int = 0, deliveries: Int = 0, wakes: Int = 0, held: Int = 0) {
        self.posts = posts
        self.bytes = bytes
        self.acks = acks
        self.deliveries = deliveries
        self.wakes = wakes
        self.held = held
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        posts = try values.decodeIfPresent(Int.self, forKey: .posts) ?? 0
        bytes = try values.decodeIfPresent(Int.self, forKey: .bytes) ?? 0
        acks = try values.decodeIfPresent(Int.self, forKey: .acks) ?? 0
        deliveries = try values.decodeIfPresent(Int.self, forKey: .deliveries) ?? 0
        wakes = try values.decodeIfPresent(Int.self, forKey: .wakes) ?? 0
        held = try values.decodeIfPresent(Int.self, forKey: .held) ?? 0
    }

    private enum CodingKeys: String, CodingKey {
        case posts, bytes, acks, deliveries, wakes, held
    }
}

struct SwarmRoomStats: Decodable, Equatable, Sendable {
    let seats: [String: SwarmSeatStats]

    init(seats: [String: SwarmSeatStats] = [:]) {
        self.seats = seats
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        seats = (try? values.decodeIfPresent([String: SwarmSeatStats].self, forKey: .seats)) ?? [:]
    }

    private enum CodingKeys: String, CodingKey {
        case seats
    }
}

struct SwarmRoomMessage: Decodable, Identifiable, Sendable, Equatable {
    let id: String
    let sender: String
    let recipients: String
    let body: String
    let topic: String?
    let kind: String?
    let replyTo: String?

    var sentAt: Date? {
        guard let prefix = id.split(separator: "-", maxSplits: 1).first,
              let ms = Int64(prefix), ms > 1_000_000_000_000
        else { return nil }
        return Date(timeIntervalSince1970: Double(ms) / 1000)
    }

    var plainBody: AttributedString {
        let scalars = body.unicodeScalars
        let end = scalars.index(scalars.startIndex, offsetBy: 16_384, limitedBy: scalars.endIndex)
            ?? scalars.endIndex
        return AttributedString(String(scalars[..<end]) + (end == scalars.endIndex ? "" : "…"))
    }

    init(
        id: String, sender: String, recipients: String, body: String,
        topic: String? = nil, kind: String? = nil, replyTo: String? = nil
    ) {
        self.id = id
        self.sender = sender
        self.recipients = recipients
        self.body = body
        self.topic = topic
        self.kind = kind
        self.replyTo = replyTo
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        sender = try values.decode(String.self, forKey: .sender)
        recipients = try values.decode(String.self, forKey: .recipients)
        body = try values.decode(String.self, forKey: .body)
        topic = try values.decodeIfPresent(String.self, forKey: .topic).flatMap { $0.isEmpty ? nil : $0 }
        kind = try values.decodeIfPresent(String.self, forKey: .kind).flatMap { $0.isEmpty ? nil : $0 }
        replyTo = try values.decodeIfPresent(String.self, forKey: .replyTo).flatMap { $0.isEmpty ? nil : $0 }
    }

    private enum CodingKeys: String, CodingKey {
        case id, body, topic, kind
        case sender = "from"
        case recipients = "to"
        case replyTo = "reply_to"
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
    enum CachedFetch<Value: Sendable>: Sendable {
        case unchanged
        case updated(Value, stdout: Data)
    }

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

    /// Fetches the roster, skipping JSON decoding when raw stdout matches `previousStdout`.
    func roster(room: String, ifChangedFrom previousStdout: Data?) async throws -> CachedFetch<[SwarmRoomMember]> {
        guard Self.isRoom(room) else { throw SwarmRoomsError.invalidResponse }
        let result = try await execute(SwarmRoomsCommand.roster(room: room), Data(), true)
        guard result.reachedEOF, result.exitStatus == 0 else { throw SwarmRoomsError.commandFailed }
        if let previousStdout, result.stdout == previousStdout { return .unchanged }
        guard let decoded = try? JSONDecoder().decode([SwarmRoomMember].self, from: result.stdout) else {
            throw SwarmRoomsError.invalidResponse
        }
        return .updated(decoded, stdout: result.stdout)
    }

    /// The room's latest posts, oldest first, in one exec.
    func recent(room: String, count: Int = SwarmRoomsClient.timelineLimit) async throws -> [SwarmRoomMessage] {
        guard Self.isRoom(room) else { throw SwarmRoomsError.invalidResponse }
        let clamped = max(1, min(count, SwarmRoomBoard.defaultCap))
        let result = try await execute(SwarmRoomsCommand.tail(room: room, count: clamped), Data(), true)
        guard result.reachedEOF, result.exitStatus == 0 else { throw SwarmRoomsError.commandFailed }
        return Self.decodeLines(result.stdout)
    }

    /// Fetches the room's latest posts, skipping line scanning and JSON decoding when stdout matches `previousStdout`.
    func recent(
        room: String, count: Int = SwarmRoomsClient.timelineLimit, ifChangedFrom previousStdout: Data?
    ) async throws -> CachedFetch<[SwarmRoomMessage]> {
        guard Self.isRoom(room) else { throw SwarmRoomsError.invalidResponse }
        let clamped = max(1, min(count, SwarmRoomBoard.defaultCap))
        let result = try await execute(SwarmRoomsCommand.tail(room: room, count: clamped), Data(), true)
        guard result.reachedEOF, result.exitStatus == 0 else { throw SwarmRoomsError.commandFailed }
        if let previousStdout, result.stdout == previousStdout { return .unchanged }
        return .updated(Self.decodeLines(result.stdout), stdout: result.stdout)
    }

    /// Fetches an archived room's latest posts, read-only, skipping decoding when raw stdout matches `previousStdout`.
    func archivedRecent(
        archiveID: String, count: Int = SwarmRoomsClient.timelineLimit, ifChangedFrom previousStdout: Data? = nil
    ) async throws -> CachedFetch<[SwarmRoomMessage]> {
        guard SwarmRoomSource.isSafeArchiveID(archiveID) else { throw SwarmRoomsError.invalidResponse }
        let clamped = max(1, min(count, SwarmRoomBoard.defaultCap))
        let result = try await execute(SwarmRoomsCommand.tailArchive(archiveID: archiveID, count: clamped), Data(), true)
        guard result.reachedEOF, result.exitStatus == 0 else { throw SwarmRoomsError.commandFailed }
        if let previousStdout, result.stdout == previousStdout { return .unchanged }
        return .updated(Self.decodeLines(result.stdout), stdout: result.stdout)
    }

    func stats(room: String, hours: Int = 24) async throws -> SwarmRoomStats {
        guard Self.isRoom(room) else { throw SwarmRoomsError.invalidResponse }
        let result = try await execute(SwarmRoomsCommand.stats(room: room, hours: hours), Data(), true)
        return try Self.decode(SwarmRoomStats.self, result: result)
    }

    func workerLogs(room: String, agent: String, lines: Int = 50) async -> String? {
        guard Self.isRoom(room), Self.isID(agent[...]) else { return nil }
        guard let result = try? await execute(SwarmRoomsCommand.logs(room: room, agent: agent, lines: lines), Data(), true),
              result.reachedEOF, result.exitStatus == 0
        else { return nil }
        let text = String(decoding: result.stdout, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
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

    /// Streams posts over a persistent `swarm watch` channel, delivering each read chunk's decoded posts
    /// as one batch so initial replay does not trigger per-message actor hops or invalidations.
    func watchBatched(
        room: String,
        onOpen: (@Sendable () async -> Void)? = nil,
        receiveBatch: @Sendable ([SwarmRoomMessage]) async -> Void
    ) async throws {
        guard Self.isRoom(room) else { throw SwarmRoomsError.invalidResponse }
        let channel = try await openWatch(SwarmRoomsCommand.watch(room: room, count: Self.timelineLimit))
        if let onOpen { await onOpen() }
        do {
            try await Self.readMessageBatches(channel, receiveBatch: receiveBatch)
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

    /// Whether `id` is a single safe recipient identifier (no commas, spaces, or shell characters).
    static func isSingleRecipientID(_ id: String) -> Bool {
        let stripped = id.first == "@" ? id.dropFirst() : id[...]
        return isID(stripped)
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

    private static func decodeLines(_ data: Data) -> [SwarmRoomMessage] {
        guard !data.isEmpty else { return [] }
        let decoder = JSONDecoder()
        var messages: [SwarmRoomMessage] = []
        var start = data.startIndex
        let end = data.endIndex
        while start < end {
            let lineEnd = data[start..<end].firstIndex(of: 0x0A) ?? end
            if start < lineEnd {
                if let message = try? decoder.decode(SwarmRoomMessage.self, from: data[start..<lineEnd]) {
                    messages.append(message)
                }
            }
            start = lineEnd < end ? data.index(after: lineEnd) : end
        }
        return messages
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
                    let record: Data
                    if pending.isEmpty {
                        record = tail
                    } else {
                        pending.append(tail)
                        record = pending
                    }
                    if let message = try? decoder.decode(SwarmRoomMessage.self, from: record) {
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

    private static func readMessageBatches(
        _ channel: any WindowsTerminalExecChannel,
        receiveBatch: @Sendable ([SwarmRoomMessage]) async -> Void
    ) async throws {
        var pending = Data()
        var discardingRecord = false
        let decoder = JSONDecoder()
        var batch: [SwarmRoomMessage] = []
        while true {
            try Task.checkCancellation()
            let bytes: Data?
            do {
                bytes = try await channel.read(maximumBytes: 16_384, timeout: .seconds(30))
            } catch SSHError.timedOut {
                continue
            }
            guard let bytes else { return }
            batch.removeAll(keepingCapacity: true)
            var remaining = bytes[...]
            while let newline = remaining.firstIndex(of: 0x0A) {
                let tail = remaining[..<newline]
                if !discardingRecord, pending.count + tail.count <= maximumRecordBytes {
                    let record: Data
                    if pending.isEmpty {
                        record = tail
                    } else {
                        pending.append(tail)
                        record = pending
                    }
                    if let message = try? decoder.decode(SwarmRoomMessage.self, from: record) {
                        batch.append(message)
                    }
                }
                pending.removeAll(keepingCapacity: true)
                discardingRecord = false
                remaining = remaining[remaining.index(after: newline)...]
            }
            if !batch.isEmpty {
                try Task.checkCancellation()
                await receiveBatch(batch)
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
