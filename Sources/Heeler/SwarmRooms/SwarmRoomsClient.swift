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
    case postOutcomeUnknown

    var errorDescription: String? {
        switch self {
        case .commandFailed: String(localized: "The Swarm command failed.")
        case .invalidResponse: String(localized: "Swarm returned unreadable data.")
        case .watchEnded: String(localized: "The live message feed disconnected.")
        case .invalidPost: String(localized: "Use a valid recipient and a regular message.")
        case .postOutcomeUnknown: String(localized: "Swarm did not confirm delivery. Check the timeline before sending again.")
        }
    }
}

struct SwarmRoomsClient: Sendable {
    private let execute: @Sendable (String, Data) async throws -> SSHExecResult
    private let openWatch: @Sendable (String) async throws -> any WindowsTerminalExecChannel

    private static let shell = #"/bin/sh -c 'export PATH="$PATH:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin"; exec "$@"' sh"#
    static let timelineLimit = 100
    private static let maximumRecordBytes = 1_048_576

    // Match Python's str.strip() before checking its reserved shutdown body.
    private static let messageWhitespace = CharacterSet(charactersIn:
        "\u{0009}\u{000A}\u{000B}\u{000C}\u{000D}\u{001C}\u{001D}\u{001E}\u{001F}\u{0020}\u{0085}\u{00A0}"
            + "\u{1680}\u{2000}\u{2001}\u{2002}\u{2003}\u{2004}\u{2005}\u{2006}\u{2007}\u{2008}\u{2009}\u{200A}"
            + "\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}")

    init(
        execute: @escaping @Sendable (String, Data) async throws -> SSHExecResult,
        openWatch: @escaping @Sendable (String) async throws -> any WindowsTerminalExecChannel
    ) {
        self.execute = execute
        self.openWatch = openWatch
    }

    func rooms() async throws -> [SwarmRoom]? {
        // Listing otherwise archives idle rooms as a side effect.
        let result = try await execute("\(Self.shell) /usr/bin/env SWARM_ARCHIVE_IDLE_HOURS=0 swarm --json rooms", Data())
        if result.reachedEOF && result.exitStatus == 127 { return nil }
        return try Self.decode([SwarmRoom].self, result: result)
    }

    func roster(room: String) async throws -> [SwarmRoomMember] {
        let command = try Self.roomCommand(room)
        let result = try await execute("\(command) --json roster", Data())
        return try Self.decode([SwarmRoomMember].self, result: result)
    }

    func watch(
        room: String, receive: @Sendable (SwarmRoomMessage) async -> Void
    ) async throws {
        let command = try Self.roomCommand(room)
        let channel = try await openWatch("\(command) --json watch -n \(Self.timelineLimit)")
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
        let command = try Self.roomCommand(room)
        try Task.checkCancellation()
        let result = try? await execute(
            "\(command) send --from phone --to=\(HostHelperScript.quote(recipients)) -", Data(body.utf8))
        guard let result, result.reachedEOF, result.exitStatus == 0 else {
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

    private static func roomCommand(_ room: String) throws -> String {
        guard isRoom(room) else { throw SwarmRoomsError.invalidResponse }
        return "\(shell) swarm --room=\(HostHelperScript.quote(room))"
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
        let decoder = JSONDecoder()
        while true {
            try Task.checkCancellation()
            let bytes: Data?
            do {
                bytes = try await channel.read(maximumBytes: 16_384, timeout: .seconds(30))
            } catch SSHError.timedOut {
                continue
            }
            guard let bytes else {
                guard pending.isEmpty else { throw SwarmRoomsError.invalidResponse }
                return
            }
            pending.append(bytes)
            var start = pending.startIndex
            while let newline = pending[start...].firstIndex(of: 0x0A) {
                let line = pending[start..<newline]
                guard line.count <= maximumRecordBytes,
                    let message = try? decoder.decode(SwarmRoomMessage.self, from: line)
                else { throw SwarmRoomsError.invalidResponse }
                try Task.checkCancellation()
                await receive(message)
                start = pending.index(after: newline)
            }
            pending.removeSubrange(..<start)
            guard pending.count <= maximumRecordBytes else { throw SwarmRoomsError.invalidResponse }
        }
    }
}
