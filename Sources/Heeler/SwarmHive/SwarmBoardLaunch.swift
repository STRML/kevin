import Foundation

/// How a room is shown: the swarm CLI's hexagon hive, its cards, or the full board.
enum SwarmViewMode: String, CaseIterable, Sendable {
    case hive
    case cards
    case board
}

/// The room a Swarms tab has open: a live one, or an archived one that can only be read.
enum SwarmRoomSource: Hashable, Sendable {
    case live(room: String)
    case archived(id: String)

    /// Whether the name is safe to put in the board's command line: the CLI's own identifier
    /// alphabet, which has no quote, space or shell metacharacter.
    static func isSafeName(_ name: String) -> Bool {
        name != "." && name != ".." && !name.isEmpty && name.utf8.allSatisfy { byte in
            switch byte {
            case 45, 46, 48...57, 65...90, 95, 97...122: true
            default: false
            }
        }
    }

    /// An archive id is `<room>:<epoch-ms>`.
    static func isSafeArchiveID(_ id: String) -> Bool {
        let parts = id.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, isSafeName(String(parts[0])) else { return false }
        return !parts[1].isEmpty && parts[1].utf8.allSatisfy { (48...57).contains($0) }
    }
}

/// What the Swarms tab runs in a Host's PTY: one room in one mode. Only names the CLI itself
/// uses can be in one, so the command line it makes has nothing to quote.
struct SwarmBoardLaunch: Hashable, Sendable {
    let source: SwarmRoomSource
    let mode: SwarmViewMode

    init?(source: SwarmRoomSource, mode: SwarmViewMode) {
        switch source {
        case .live(let room): guard SwarmRoomSource.isSafeName(room) else { return nil }
        case .archived(let id): guard SwarmRoomSource.isSafeArchiveID(id) else { return nil }
        }
        self.source = source
        self.mode = mode
    }

    func with(mode: SwarmViewMode) -> SwarmBoardLaunch? {
        SwarmBoardLaunch(source: source, mode: mode)
    }

    /// The arguments after `swarm`. The hive and cards are `view` modes of the board; the
    /// board itself is `board`.
    var arguments: String {
        let program: String
        switch mode {
        case .hive: program = "view hive"
        case .cards: program = "view cards"
        case .board: program = "board"
        }
        switch source {
        case .live(let room): return "--room=\(room) \(program) --bell"
        case .archived(let id): return "\(program) --archive=\(id) --bell"
        }
    }
}
