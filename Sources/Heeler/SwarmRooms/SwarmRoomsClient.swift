import Foundation
import HeelerSSH

struct SwarmRoom: Decodable, Identifiable, Sendable {
    let id: String
    let title: String
    let present: Int

    var displayName: String { title.isEmpty ? id : title }

    private enum CodingKeys: String, CodingKey {
        case id = "room"
        case title, present
    }
}

struct SwarmRoomMember: Decodable, Identifiable, Sendable {
    let id: String
    let present: Bool
    let state: String?
    let doing: String?

    private enum CodingKeys: String, CodingKey {
        case id = "agent"
        case present, state, doing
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
