import Foundation

// The NDJSON between the app and the host loop. `plugin/test-vectors/cmux-wire-v1.json`
// holds both ends to it.

/// A key cmux presses on the app's behalf. Typed text goes as input instead.
struct CmuxKey: Equatable, Sendable {
    let name: String

    private init(_ name: String) {
        self.name = name
    }

    static let enter = CmuxKey("enter")
    static let escape = CmuxKey("escape")
    static let tab = CmuxKey("tab")
    static let shiftTab = CmuxKey("shift-tab")
    static let shiftEnter = CmuxKey("shift-enter")
    static let altEnter = CmuxKey("alt-enter")
    static let backspace = CmuxKey("backspace")
    static let delete = CmuxKey("delete")
    static let up = CmuxKey("up")
    static let down = CmuxKey("down")
    static let left = CmuxKey("left")
    static let right = CmuxKey("right")
    static let home = CmuxKey("home")
    static let end = CmuxKey("end")
    static let pageUp = CmuxKey("page-up")
    static let pageDown = CmuxKey("page-down")

    static func control(_ letter: Character) -> CmuxKey? {
        guard letter.isASCII, letter.isLetter else { return nil }
        return CmuxKey("ctrl-\(letter.lowercased())")
    }
}

/// What the app asks of the host loop. Surfaces and workspaces are named by
/// UUID, which survives a move.
enum CmuxCommand: Equatable, Sendable {
    case attach(surfaceID: String)
    case detach(surfaceID: String)
    /// `paste` has cmux bracket the text when the program asked for that, and
    /// submits nothing.
    case input(surfaceID: String, text: String, paste: Bool)
    case key(surfaceID: String, CmuxKey)
    case viewport(surfaceID: String, columns: Int, rows: Int)
    case clearViewport(surfaceID: String)
    /// Nil opens it in the workspace selected on the Mac. cmux starts `argv`
    /// as the terminal's own program under the login shell, so nothing is ever
    /// typed into a shell to launch it. No `argv` opens a shell.
    case createTerminal(
        workspaceID: String?, cwd: String? = nil, argv: [String] = [], environment: [String: String] = [:])
    case closeSurface(surfaceID: String, force: Bool)
    case closeWorkspace(workspaceID: String, force: Bool)

    static let ping = Data("{\"cmd\":\"ping\"}\n".utf8)

    private struct Line: Encodable {
        let id: Int
        let gen: Int
        let cmd: String
        var surfaceID: String?
        var workspaceID: String?
        var text: String?
        var paste: Bool?
        var key: String?
        var columns: Int?
        var rows: Int?
        var force: Bool?
        var cwd: String?
        var argv: [String]?
        var env: [String: String]?

        enum CodingKeys: String, CodingKey {
            case id, gen, cmd, text, paste, key, columns, rows, force, cwd, argv, env
            case surfaceID = "surface_id"
            case workspaceID = "workspace_id"
        }
    }

    /// One line of the loop's input. `generation` is the cmux connection the
    /// command was meant for; the loop refuses it on any other.
    func line(id: Int, generation: Int) throws -> Data {
        var line = Line(id: id, gen: generation, cmd: name)
        switch self {
        case .attach(let surface), .detach(let surface), .clearViewport(let surface):
            line.surfaceID = surface
        case .input(let surface, let text, let paste):
            line.surfaceID = surface
            line.text = text
            line.paste = paste ? true : nil
        case .key(let surface, let key):
            line.surfaceID = surface
            line.key = key.name
        case .viewport(let surface, let columns, let rows):
            line.surfaceID = surface
            line.columns = columns
            line.rows = rows
        case .createTerminal(let workspace, let cwd, let argv, let environment):
            line.workspaceID = workspace
            line.cwd = cwd
            line.argv = argv.isEmpty ? nil : argv
            line.env = environment.isEmpty ? nil : environment
        case .closeSurface(let surface, let force):
            line.surfaceID = surface
            line.force = force
        case .closeWorkspace(let workspace, let force):
            line.workspaceID = workspace
            line.force = force
        }
        var data = try JSONEncoder().encode(line)
        data.append(UInt8(ascii: "\n"))
        return data
    }

    private var name: String {
        switch self {
        case .attach: "attach"
        case .detach: "detach"
        case .input: "input"
        case .key: "key"
        case .viewport: "viewport"
        case .clearViewport: "clear_viewport"
        case .createTerminal: "create_terminal"
        case .closeSurface, .closeWorkspace: "close"
        }
    }
}

/// Every workspace and terminal cmux lists, in cmux's order.
struct CmuxInventory: Equatable, Sendable, Decodable {
    struct Group: Equatable, Sendable, Decodable {
        let id: String
        let name: String
        let isCollapsed: Bool
        let isPinned: Bool

        enum CodingKeys: String, CodingKey {
            case id, name
            case isCollapsed = "is_collapsed"
            case isPinned = "is_pinned"
        }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(String.self, forKey: .id)
            name = try values.decodeIfPresent(String.self, forKey: .name) ?? ""
            isCollapsed = try values.decodeIfPresent(Bool.self, forKey: .isCollapsed) ?? false
            isPinned = try values.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        }
    }

    struct Workspace: Equatable, Sendable, Decodable {
        let id: String
        let windowID: String?
        let title: String
        let currentDirectory: String?
        let isSelected: Bool
        let isPinned: Bool
        let groupID: String?
        let hasUnread: Bool
        let unreadCount: Int
        /// The latest notification, in one line.
        let preview: String?
        let previewAt: Double?
        /// Seconds since 1970.
        let lastActivityAt: Double?
        let terminals: [Terminal]

        enum CodingKeys: String, CodingKey {
            case id, title, preview, terminals
            case windowID = "window_id"
            case currentDirectory = "current_directory"
            case isSelected = "is_selected"
            case isPinned = "is_pinned"
            case groupID = "group_id"
            case hasUnread = "has_unread"
            case unreadCount = "unread_count"
            case previewAt = "preview_at"
            case lastActivityAt = "last_activity_at"
        }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(String.self, forKey: .id)
            windowID = try values.decodeIfPresent(String.self, forKey: .windowID)
            title = try values.decodeIfPresent(String.self, forKey: .title) ?? ""
            currentDirectory = try values.decodeIfPresent(String.self, forKey: .currentDirectory)
            isSelected = try values.decodeIfPresent(Bool.self, forKey: .isSelected) ?? false
            isPinned = try values.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
            groupID = try values.decodeIfPresent(String.self, forKey: .groupID)
            hasUnread = try values.decodeIfPresent(Bool.self, forKey: .hasUnread) ?? false
            unreadCount = try values.decodeIfPresent(Int.self, forKey: .unreadCount) ?? 0
            preview = try values.decodeIfPresent(String.self, forKey: .preview)
            previewAt = try values.decodeIfPresent(Double.self, forKey: .previewAt)
            lastActivityAt = try values.decodeIfPresent(Double.self, forKey: .lastActivityAt)
            terminals = try values.decodeIfPresent([Terminal].self, forKey: .terminals) ?? []
        }
    }

    struct Terminal: Equatable, Sendable, Decodable {
        let id: String
        let title: String
        let currentDirectory: String?
        let isFocused: Bool
        /// False until cmux has started the terminal.
        let isReady: Bool
        /// cmux's own view of the agent in the pane; nil for many panes.
        let agentSource: String?
        let agentState: String?
        /// Such as `ttys001`; nil until the pane's shell has told cmux.
        let tty: String?
        /// The leader of the tty's foreground process group, or its lowest
        /// surviving member, and the command `ps` names it by.
        let foregroundPID: Int?
        let foregroundExecutable: String?

        enum CodingKeys: String, CodingKey {
            case id, title, tty
            case foregroundPID = "foreground_pid"
            case foregroundExecutable = "foreground_executable"
            case currentDirectory = "current_directory"
            case isFocused = "is_focused"
            case isReady = "is_ready"
            case agentSource = "agent_source"
            case agentState = "agent_state"
        }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(String.self, forKey: .id)
            title = try values.decodeIfPresent(String.self, forKey: .title) ?? ""
            currentDirectory = try values.decodeIfPresent(String.self, forKey: .currentDirectory)
            isFocused = try values.decodeIfPresent(Bool.self, forKey: .isFocused) ?? false
            isReady = try values.decodeIfPresent(Bool.self, forKey: .isReady) ?? false
            agentSource = try values.decodeIfPresent(String.self, forKey: .agentSource)
            agentState = try values.decodeIfPresent(String.self, forKey: .agentState)
            tty = try values.decodeIfPresent(String.self, forKey: .tty)
            foregroundPID = try values.decodeIfPresent(Int.self, forKey: .foregroundPID)
            foregroundExecutable = try values.decodeIfPresent(String.self, forKey: .foregroundExecutable)
        }
    }

    let groups: [Group]
    let workspaces: [Workspace]
}

/// Why the Host's cmux cannot be followed.
struct CmuxUnavailable: Equatable, Sendable {
    enum Reason: String, Equatable, Sendable {
        case notRunning = "not_running"
        /// The socket control mode admits only processes cmux started.
        case refused
        case authRequired = "auth_required"
        case foreignSocket = "foreign_socket"
        case socketError = "socket_error"
        case pythonMissing = "python_missing"
    }

    let reason: Reason
    /// What the Host said, for diagnosis.
    let detail: String

    var message: String {
        switch reason {
        case .notRunning:
            String(localized: "cmux is not running on this Host.")
        case .refused:
            String(
                localized:
                    "cmux refused this connection. In cmux Settings, set Socket Control Mode to Automation mode, then try again."
            )
        case .authRequired:
            String(
                localized:
                    "cmux asks for a socket password. In cmux Settings, set Socket Control Mode to Automation mode, then try again."
            )
        case .foreignSocket:
            String(localized: "The cmux socket on this Host belongs to another user.")
        case .socketError:
            String(localized: "cmux did not answer: \(detail)")
        case .pythonMissing:
            String(
                localized:
                    "This Host has no Python 3. Install the Command Line Tools with xcode-select --install, then try again."
            )
        }
    }
}

/// What a command the loop carried out answered with.
struct CmuxReply: Equatable, Sendable {
    var surfaceID: String?
    var workspaceID: String?
    /// cmux holds the input until the terminal has started.
    var queued = false
}

struct CmuxCommandError: Error, Equatable, Sendable {
    /// The loop's own codes and those cmux answers with.
    struct Code: RawRepresentable, Equatable, Sendable {
        let rawValue: String

        static let disconnected = Code(rawValue: "disconnected")
        static let stale = Code(rawValue: "stale")
        static let notAttached = Code(rawValue: "not_attached")
        static let invalid = Code(rawValue: "invalid")
        static let unknownDelivery = Code(rawValue: "unknown_delivery")
        static let notFound = Code(rawValue: "not_found")
    }

    let code: Code
    let message: String
}

enum CmuxFailure: Error, Equatable, Sendable {
    case unavailable(CmuxUnavailable)
    /// Nothing was sent, and nothing will be.
    case notConnected
    case command(CmuxCommandError)
    /// It may or may not have happened. Never send it again unasked.
    case deliveryUnknown
    case malformedResponse

    var code: CmuxCommandError.Code? {
        guard case .command(let error) = self else { return nil }
        return error.code
    }
}

extension CmuxFailure: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .unavailable(let unavailable):
            unavailable.message
        case .notConnected:
            String(localized: "Not sent: cmux is not connected.")
        case .command(let error) where error.code == .notAttached:
            String(localized: "Not sent: this terminal is no longer attached.")
        case .command(let error) where error.code == .stale || error.code == .disconnected:
            String(localized: "Not sent: cmux is not connected.")
        case .command(let error):
            String(localized: "cmux: \(error.message)")
        case .deliveryUnknown:
            String(localized: "The connection dropped. Check the terminal before sending again.")
        case .malformedResponse:
            String(localized: "cmux: The Host's answer is unreadable.")
        }
    }
}

/// One terminal's screen, still in the line that carried it.
struct CmuxGridFrame: Equatable, Sendable {
    let generation: Int
    let surfaceID: String
    let line: Data

    /// cmux's `render_grid` object, as the caller models it.
    func decodeGrid<Grid: Decodable>(_ type: Grid.Type) throws -> Grid {
        try JSONDecoder().decode(CmuxGridEnvelope<Grid>.self, from: line).grid
    }
}

private struct CmuxGridEnvelope<Grid: Decodable>: Decodable {
    let grid: Grid
}

enum CmuxDetachReason: String, Equatable, Sendable {
    /// The pane is gone.
    case closed
    /// cmux went away; surfaces must be attached again.
    case disconnected
}

/// Why this phone's size no longer applies to a pane.
enum CmuxViewportLoss: String, Equatable, Sendable {
    case takenOver = "taken_over"
    case disconnectedOnMac = "disconnected_on_mac"
}

enum CmuxEvent: Equatable, Sendable {
    /// cmux answered. A new generation voids every attachment.
    case connected(generation: Int, socket: String)
    case unavailable(CmuxUnavailable)
    case inventory(generation: Int, CmuxInventory)
    case grid(CmuxGridFrame)
    case detached(generation: Int, surfaceID: String, reason: CmuxDetachReason)
    case viewportLost(generation: Int, surfaceID: String, reason: CmuxViewportLoss)
    case result(id: Int, Result<CmuxReply, CmuxCommandError>)
    /// The loop is running and nothing changed.
    case alive

    private struct Header: Decodable {
        struct Presence: Decodable {}
        struct Failure: Decodable {
            let code: String
            let message: String
        }

        let t: String
        let gen: Int?
        let socket: String?
        let reason: String?
        let detail: String?
        let surfaceID: String?
        let workspaceID: String?
        let active: Bool?
        let id: Int?
        let ok: Bool?
        let queued: Bool?
        let error: Failure?
        let grid: Presence?

        enum CodingKeys: String, CodingKey {
            case t, gen, socket, reason, detail, active, id, ok, queued, error, grid
            case surfaceID = "surface_id"
            case workspaceID = "workspace_id"
        }
    }

    /// Nil for a line that is not an event.
    init?(line: Data) {
        guard let header = try? JSONDecoder().decode(Header.self, from: line) else { return nil }
        let event: CmuxEvent? =
            switch header.t {
            case "connected": Self.connected(header)
            case "unavailable": Self.unavailable(header)
            case "inventory": Self.inventory(header, line: line)
            case "grid": Self.grid(header, line: line)
            case "detached": Self.detached(header)
            case "viewport": Self.viewportLost(header)
            case "result": Self.result(header)
            case "alive": .alive
            default: nil
            }
        guard let event else { return nil }
        self = event
    }

    private static func connected(_ header: Header) -> CmuxEvent? {
        guard let generation = header.gen else { return nil }
        return .connected(generation: generation, socket: header.socket ?? "")
    }

    private static func unavailable(_ header: Header) -> CmuxEvent? {
        guard let raw = header.reason else { return nil }
        let reason = CmuxUnavailable.Reason(rawValue: raw) ?? .socketError
        return .unavailable(CmuxUnavailable(reason: reason, detail: header.detail ?? ""))
    }

    private static func inventory(_ header: Header, line: Data) -> CmuxEvent? {
        guard let generation = header.gen,
            let inventory = try? JSONDecoder().decode(CmuxInventory.self, from: line)
        else { return nil }
        return .inventory(generation: generation, inventory)
    }

    private static func grid(_ header: Header, line: Data) -> CmuxEvent? {
        guard let generation = header.gen, let surface = header.surfaceID, header.grid != nil else { return nil }
        return .grid(CmuxGridFrame(generation: generation, surfaceID: surface, line: line))
    }

    private static func detached(_ header: Header) -> CmuxEvent? {
        guard let generation = header.gen, let surface = header.surfaceID else { return nil }
        let reason = header.reason.flatMap(CmuxDetachReason.init) ?? .closed
        return .detached(generation: generation, surfaceID: surface, reason: reason)
    }

    private static func viewportLost(_ header: Header) -> CmuxEvent? {
        guard let generation = header.gen, let surface = header.surfaceID, header.active == false,
            let reason = header.reason.flatMap(CmuxViewportLoss.init)
        else { return nil }
        return .viewportLost(generation: generation, surfaceID: surface, reason: reason)
    }

    private static func result(_ header: Header) -> CmuxEvent? {
        guard let id = header.id, let ok = header.ok else { return nil }
        if ok {
            let reply = CmuxReply(
                surfaceID: header.surfaceID, workspaceID: header.workspaceID, queued: header.queued ?? false)
            return .result(id: id, .success(reply))
        }
        guard let error = header.error else { return nil }
        let failure = CmuxCommandError(code: .init(rawValue: error.code), message: error.message)
        return .result(id: id, .failure(failure))
    }
}
