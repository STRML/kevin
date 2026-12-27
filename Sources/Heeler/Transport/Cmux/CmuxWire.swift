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

    private static let unmodified: Set<String> = [
        "enter", "escape", "tab", "space", "backspace", "delete", "up", "down", "left", "right", "home", "end",
        "page-up", "page-down",
        // Typed as its byte: cmux has no name for it.
        "ctrl-]",
    ]
    private static let modifiers: Set<String> = ["ctrl", "shift", "alt"]
    private static let modifiable: Set<String> = [
        "enter", "escape", "tab", "space", "backspace", "delete", "up", "down", "left", "right", "\\",
    ]

    /// The key as the wire spells it, such as `shift-left`, `alt-e` or
    /// `ctrl-shift-up`: modifiers first, a letter in lower case. Nil for one
    /// cmux cannot press, which includes every function key and a modifier on
    /// Home, End or a Page key.
    init?(named name: String) {
        var held = name.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        guard let key = held.popLast() else { return nil }
        let isLetter = key.count == 1 && key.allSatisfy { $0.isASCII && $0.isLowercase }
        let isModified =
            !held.isEmpty && Set(held).count == held.count && held.allSatisfy(Self.modifiers.contains)
            && (isLetter || Self.modifiable.contains(key))
        guard isModified || Self.unmodified.contains(name) else { return nil }
        self.init(name)
    }

    static func control(_ letter: Character) -> CmuxKey? {
        guard letter.isASCII, letter.isLetter else { return nil }
        return CmuxKey("ctrl-\(letter.lowercased())")
    }
}

/// One viewer's hold on one terminal, minted by the loop for each attach. No
/// other viewer, exec or later attach of the same terminal has the same `id`.
struct CmuxAttachment: Hashable, Sendable {
    let surfaceID: String
    let id: String
}

/// What the app asks of the host loop. Surfaces and workspaces are named by
/// UUID, which survives a move. Whatever acts on a terminal names the
/// attachment it acts for, and is refused once that has ended.
enum CmuxCommand: Equatable, Sendable {
    /// Refused `revoked` after the Mac disconnected this device from the
    /// terminal, until `reopen` says the user asked for it again.
    case attach(surfaceID: String, reopen: Bool = false)
    case attachWithViewport(surfaceID: String, reopen: Bool, columns: Int, rows: Int, take: Bool)
    case refresh
    case detach(CmuxAttachment)
    /// `paste` has cmux bracket the text when the program asked for that, and
    /// submits nothing.
    case input(CmuxAttachment, text: String, paste: Bool)
    case key(CmuxAttachment, CmuxKey)
    /// `take` makes this attachment the size's owner, as the user asked. Without
    /// it the command resizes the size it owns, and is refused `notOwner` once
    /// another viewer has taken it, or after it was given back.
    case viewport(CmuxAttachment, columns: Int, rows: Int, take: Bool = false)
    /// Releases this attachment's size, even after it has ended.
    case clearViewport(CmuxAttachment)
    /// A receipt: answered after every command sent before it, and only while
    /// the attachment stands.
    case settle(CmuxAttachment)
    /// A wheel at the pane's cell, counted from 0. Positive `lines` go toward
    /// older output, ten at most. Refused `noMouse` unless a program on the
    /// alternate screen reads the mouse as the command arrives. A movement is stale soon, so one that has
    /// not started out by `sendBy` is dropped unsent.
    case scroll(CmuxAttachment, lines: Int, column: Int, row: Int, sendBy: ContinuousClock.Instant? = nil)
    /// One SGR wheel event, `up` toward older output, at the pane's cell counted from 0. The Host
    /// checks the pane in the command's own turn and sends it only to a program on the alternate
    /// screen that reads the mouse in SGR, one event at a time, 16 ms apart at the least. Refused
    /// `noMouse` (stop), `noSgr` (a legacy scroll may stand in), `unavailable` (off on this Host:
    /// read the inventory's `wheel` first), `paced`, or `expired`. Dropped unsent once `sendBy` has
    /// passed, like a scroll.
    case wheel(CmuxAttachment, up: Bool, column: Int, row: Int, sendBy: ContinuousClock.Instant? = nil)
    /// One press and release at the pane's cell, counted from 0. Refused `noMouse`
    /// unless the program reads the mouse as the command arrives, on either screen.
    /// Dropped unsent once `sendBy` has passed, like a scroll.
    case click(CmuxAttachment, column: Int, row: Int, sendBy: ContinuousClock.Instant? = nil)
    /// Nil opens it in the workspace selected on the Mac. cmux starts `argv`
    /// as the terminal's own program under the login shell, so nothing is ever
    /// typed into a shell to launch it. No `argv` opens a shell.
    case createTerminal(
        workspaceID: String?, cwd: String? = nil, argv: [String] = [], environment: [String: String] = [:])
    /// Opens a fresh workspace on the Mac, starting `argv` as its initial
    /// terminal's program under the login shell. No `argv` opens a shell.
    case createWorkspace(
        title: String? = nil, cwd: String? = nil, argv: [String] = [], environment: [String: String] = [:])
    case closeSurface(CmuxAttachment, force: Bool)
    case closeWorkspace(workspaceID: String, force: Bool)
    /// Reads events for a `cmux-next` native `acpmux` conversation tab.
    case acpmuxRead(sessionID: String, afterSeq: Int? = nil)
    /// Sends a user prompt to a `cmux-next` native `acpmux` conversation tab.
    case acpmuxPrompt(sessionID: String, text: String, steer: Bool = false)
    /// Cancels the active turn of a `cmux-next` native `acpmux` conversation tab.
    case acpmuxCancel(sessionID: String)
    /// Fetches pending `cmux-next` `feed.list` dialogs.
    case feedList
    /// Answers a pending `cmux-next` `feed.list` question or denies a permission dialog.
    case feedReply(requestID: String, kind: String, selections: [String]? = nil, mode: String? = nil)

    static let ping = Data("{\"cmd\":\"ping\"}\n".utf8)

    private struct Line: Encodable {
        let id: Int
        let gen: Int
        let cmd: String
        let deadline: Double
        var surfaceID: String?
        var attachment: String?
        var workspaceID: String?
        var text: String?
        var paste: Bool?
        var key: String?
        var columns: Int?
        var rows: Int?
        var take: Bool?
        var lines: Int?
        var column: Int?
        var row: Int?
        var direction: String?
        var force: Bool?
        var reopen: Bool?
        var title: String?
        var cwd: String?
        var argv: [String]?
        var env: [String: String]?
        var sessionID: String?
        var afterSeq: Int?
        var steer: Bool?
        var requestID: String?
        var kind: String?
        var selections: [String]?
        var mode: String?

        enum CodingKeys: String, CodingKey {
            case id, gen, cmd, deadline, attachment, text, paste, key, columns, rows, take, lines, column, row
            case direction, force, reopen, title, cwd, argv, env, steer, kind, selections, mode
            case surfaceID = "surface_id"
            case workspaceID = "workspace_id"
            case sessionID = "session_id"
            case afterSeq = "after_seq"
            case requestID = "request_id"
        }
    }

    /// The attachment this command is for, if it is for one.
    var attachment: CmuxAttachment? {
        switch self {
        case .detach(let attachment), .input(let attachment, _, _), .key(let attachment, _),
            .viewport(let attachment, _, _, _), .clearViewport(let attachment), .settle(let attachment),
            .scroll(let attachment, _, _, _, _), .click(let attachment, _, _, _), .closeSurface(let attachment, _),
            .wheel(let attachment, _, _, _, _):
            attachment
        case .attach, .attachWithViewport, .refresh, .createTerminal, .createWorkspace, .closeWorkspace,
            .acpmuxRead, .acpmuxPrompt, .acpmuxCancel, .feedList, .feedReply:
            nil
        }
    }

    /// One line of the loop's input. `generation` is the cmux connection the
    /// command was meant for; the loop refuses it on any other, and once the
    /// Host's clock has passed `deadline`.
    func line(id: Int, generation: Int, deadline: Double) throws -> Data {
        var line = Line(id: id, gen: generation, cmd: name, deadline: deadline)
        line.surfaceID = attachment?.surfaceID
        line.attachment = attachment?.id
        switch self {
        case .attach(let surface, let reopen):
            line.surfaceID = surface
            line.reopen = reopen ? true : nil
        case .attachWithViewport(let surface, let reopen, let columns, let rows, let take):
            line.surfaceID = surface
            line.reopen = reopen ? true : nil
            line.columns = columns
            line.rows = rows
            line.take = take
        case .refresh, .detach, .clearViewport, .settle:
            break
        case .input(_, let text, let paste):
            line.text = text
            line.paste = paste ? true : nil
        case .key(_, let key):
            line.key = key.name
        case .viewport(_, let columns, let rows, let take):
            line.columns = columns
            line.rows = rows
            line.take = take ? true : nil
        case .scroll(_, let lines, let column, let row, _):
            line.lines = lines
            line.column = column
            line.row = row
        case .click(_, let column, let row, _):
            line.column = column
            line.row = row
        case .wheel(_, let up, let column, let row, _):
            line.direction = up ? "up" : "down"
            line.column = column
            line.row = row
        case .createTerminal(let workspace, let cwd, let argv, let environment):
            line.workspaceID = workspace
            line.cwd = cwd
            line.argv = argv.isEmpty ? nil : argv
            line.env = environment.isEmpty ? nil : environment
        case .createWorkspace(let title, let cwd, let argv, let environment):
            line.title = title
            line.cwd = cwd
            line.argv = argv.isEmpty ? nil : argv
            line.env = environment.isEmpty ? nil : environment
        case .closeSurface(_, let force):
            line.force = force
        case .closeWorkspace(let workspace, let force):
            line.workspaceID = workspace
            line.force = force
        case .acpmuxRead(let sessionID, let afterSeq):
            line.sessionID = sessionID
            line.afterSeq = afterSeq
        case .acpmuxPrompt(let sessionID, let text, let steer):
            line.sessionID = sessionID
            line.text = text
            line.steer = steer ? true : nil
        case .acpmuxCancel(let sessionID):
            line.sessionID = sessionID
        case .feedList:
            break
        case .feedReply(let requestID, let kind, let selections, let mode):
            line.requestID = requestID
            line.kind = kind
            line.selections = selections
            line.mode = mode
        }
        var data = try JSONEncoder().encode(line)
        data.append(UInt8(ascii: "\n"))
        return data
    }

    private var name: String {
        switch self {
        case .attach, .attachWithViewport: "attach"
        case .refresh: "refresh"
        case .detach: "detach"
        case .input: "input"
        case .key: "key"
        case .viewport: "viewport"
        case .clearViewport: "clear_viewport"
        case .settle: "settle"
        case .scroll: "scroll"
        case .click: "click"
        case .wheel: "wheel"
        case .createTerminal: "create_terminal"
        case .createWorkspace: "create_workspace"
        case .closeSurface, .closeWorkspace: "close"
        case .acpmuxRead: "acpmux_read"
        case .acpmuxPrompt: "acpmux_prompt"
        case .acpmuxCancel: "acpmux_cancel"
        case .feedList: "feed_list"
        case .feedReply: "feed_reply"
        }
    }
}

/// One transcript record for the live Agents list.
struct CmuxAgentSummary: Decodable, Equatable, Sendable {
    enum Kind: String, Decodable, Sendable { case ask, said, prompt, error }

    let kind: Kind
    private(set) var text: String
    /// Unix milliseconds of the record, not the time the inventory reached the phone.
    let at: Int

    private enum CodingKeys: String, CodingKey { case k, text, at }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        kind = try fields.decode(Kind.self, forKey: .k)
        text = try fields.decode(String.self, forKey: .text)
        at = try fields.decode(Int.self, forKey: .at)
        guard (1...253_402_300_799_999).contains(at), text.utf8.count <= 700, text.count <= 240,
              text.contains(where: { !$0.isWhitespace }), text.unicodeScalars.allSatisfy(Self.allowed) else {
            throw DecodingError.dataCorruptedError(forKey: .text, in: fields, debugDescription: "Invalid pane summary")
        }
    }

    func replacingText(_ text: String) -> Self {
        var copy = self
        copy.text = text
        return copy
    }

    private static func allowed(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0...0x1F, 0x7F...0x9F, 0x061C, 0x200B, 0x200E, 0x200F,
             0x2028...0x202E, 0x2060, 0x2066...0x2069, 0xFEFF: false
        default: true
        }
    }
}

/// A pending question or permission dialog reported by `cmux-next`'s `feed.list`.
struct CmuxFeedDialog: Equatable, Sendable, Decodable, Identifiable {
    struct Option: Equatable, Sendable, Decodable, Identifiable {
        let id: String
        let label: String

        enum CodingKeys: String, CodingKey { case id, label, name }

        init(id: String, label: String) {
            self.id = id
            self.label = label
        }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            let decodedLabel = try values.decodeIfPresent(String.self, forKey: .label)
                ?? values.decodeIfPresent(String.self, forKey: .name)
                ?? ""
            label = decodedLabel
            id = try values.decodeIfPresent(String.self, forKey: .id) ?? decodedLabel
        }
    }

    struct Question: Equatable, Sendable, Decodable, Identifiable {
        let id: String
        let header: String?
        let prompt: String
        let multiSelect: Bool
        let allowsOther: Bool
        let options: [Option]

        enum CodingKeys: String, CodingKey {
            case id, header, prompt, question, options
            case multiSelect = "multi_select"
            case allowsOther = "allows_other"
        }

        init(
            id: String, header: String? = nil, prompt: String,
            multiSelect: Bool = false, allowsOther: Bool = false, options: [Option] = []
        ) {
            self.id = id
            self.header = header
            self.prompt = prompt
            self.multiSelect = multiSelect
            self.allowsOther = allowsOther
            self.options = options
        }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            let text = try values.decodeIfPresent(String.self, forKey: .prompt)
                ?? values.decodeIfPresent(String.self, forKey: .question)
                ?? ""
            prompt = text
            id = try values.decodeIfPresent(String.self, forKey: .id) ?? text
            header = try values.decodeIfPresent(String.self, forKey: .header)
            multiSelect = try values.decodeIfPresent(Bool.self, forKey: .multiSelect) ?? false
            allowsOther = try values.decodeIfPresent(Bool.self, forKey: .allowsOther) ?? false
            options = try values.decodeIfPresent([Option].self, forKey: .options) ?? []
        }
    }

    struct PermissionOption: Equatable, Sendable, Decodable, Identifiable {
        let id: String
        let kind: String?
        let name: String
    }

    let id: String
    let requestID: String
    let source: String?
    let kind: String
    let title: String?
    let sessionName: String?
    let tool: String?
    let command: String?
    let questions: [Question]
    let options: [PermissionOption]

    var isQuestion: Bool { kind == "question" }
    var isPermission: Bool { kind == "permissionRequest" || kind == "permission" }

    enum CodingKeys: String, CodingKey {
        case id, source, kind, title, tool, command, questions, options
        case requestID = "request_id"
        case sessionName = "session_name"
    }

    init(
        id: String, requestID: String, source: String? = nil, kind: String,
        title: String? = nil, sessionName: String? = nil, tool: String? = nil, command: String? = nil,
        questions: [Question] = [], options: [PermissionOption] = []
    ) {
        self.id = id
        self.requestID = requestID
        self.source = source
        self.kind = kind
        self.title = title
        self.sessionName = sessionName
        self.tool = tool
        self.command = command
        self.questions = questions
        self.options = options
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let reqID = try values.decodeIfPresent(String.self, forKey: .requestID)
            ?? values.decodeIfPresent(String.self, forKey: .id)
            ?? ""
        requestID = reqID
        id = try values.decodeIfPresent(String.self, forKey: .id) ?? reqID
        source = try values.decodeIfPresent(String.self, forKey: .source)
        kind = try values.decodeIfPresent(String.self, forKey: .kind) ?? "question"
        title = try values.decodeIfPresent(String.self, forKey: .title)
        sessionName = try values.decodeIfPresent(String.self, forKey: .sessionName)
        tool = try values.decodeIfPresent(String.self, forKey: .tool)
        command = try values.decodeIfPresent(String.self, forKey: .command)
        questions = try values.decodeIfPresent([Question].self, forKey: .questions) ?? []
        options = try values.decodeIfPresent([PermissionOption].self, forKey: .options) ?? []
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
        fileprivate(set) var hasUnread: Bool
        fileprivate(set) var unreadCount: Int
        /// The latest notification, in one line.
        fileprivate(set) var preview: String?
        fileprivate(set) var previewAt: Double?
        /// Seconds since 1970.
        fileprivate(set) var lastActivityAt: Double?
        fileprivate(set) var terminals: [Terminal]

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
        fileprivate(set) var agentState: String?
        /// Such as `ttys001`; nil until the pane's shell has told cmux.
        let tty: String?
        /// The leader of the tty's foreground process group, or its lowest
        /// surviving member, and the command `ps` names it by.
        let foregroundPID: Int?
        let foregroundExecutable: String?
        let foregroundStart: String?
        let repoName: String?
        let repoRoot: String?
        let checkoutPath: String?
        let isLinkedWorktree: Bool
        /// `"pty"` for standard terminals, `"acpmux"` for `cmux-next` native conversation tabs.
        let surfaceKind: String?
        let acpmuxSessionID: String?
        let acpmuxHarness: String?
        fileprivate(set) var pendingDialog: CmuxFeedDialog?
        fileprivate(set) var summary: CmuxAgentSummary?
        fileprivate(set) var outputAt: Int?

        var isAcpmux: Bool {
            surfaceKind == "acpmux" && acpmuxSessionID != nil
        }

        enum CodingKeys: String, CodingKey {
            case id, title, tty, summary
            case outputAt = "output_at_ms"
            case foregroundPID = "foreground_pid"
            case foregroundExecutable = "foreground_executable"
            case foregroundStart = "foreground_start"
            case currentDirectory = "current_directory"
            case isFocused = "is_focused"
            case isReady = "is_ready"
            case agentSource = "agent_source"
            case agentState = "agent_state"
            case repoName = "repo_name"
            case repoRoot = "repo_root"
            case checkoutPath = "checkout_path"
            case isLinkedWorktree = "is_linked_worktree"
            case surfaceKind = "surface_kind"
            case acpmuxSessionID = "acpmux_session_id"
            case acpmuxHarness = "acpmux_harness"
            case pendingDialog = "pending_dialog"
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
            foregroundStart = try values.decodeIfPresent(String.self, forKey: .foregroundStart)
            repoName = try values.decodeIfPresent(String.self, forKey: .repoName)
            repoRoot = try values.decodeIfPresent(String.self, forKey: .repoRoot)
            checkoutPath = try values.decodeIfPresent(String.self, forKey: .checkoutPath)
            isLinkedWorktree = try values.decodeIfPresent(Bool.self, forKey: .isLinkedWorktree) ?? false
            surfaceKind = try values.decodeIfPresent(String.self, forKey: .surfaceKind)
            acpmuxSessionID = try values.decodeIfPresent(String.self, forKey: .acpmuxSessionID)
            acpmuxHarness = try values.decodeIfPresent(String.self, forKey: .acpmuxHarness)
            pendingDialog = try? values.decodeIfPresent(CmuxFeedDialog.self, forKey: .pendingDialog)
            summary = try? values.decode(CmuxAgentSummary.self, forKey: .summary)
            if let stamp = try? values.decode(Int.self, forKey: .outputAt), (1...253_402_300_799_999).contains(stamp) {
                outputAt = stamp
            }
        }
    }

    let groups: [Group]
    let workspaces: [Workspace]
    /// For a queued replacement, the panes whose foreground identities agreed in every
    /// inventory it replaced. Nil on a snapshot read directly from the wire.
    private(set) var continuousAgentPanes: Set<String>?
    /// Whether this Host sends raw wheel events at all: read before a gesture. Absent is off.
    private(set) var wheel = false
    private(set) var attachViewport = false
    private enum CodingKeys: String, CodingKey {
        case groups, workspaces, wheel
        case attachViewport = "attach_viewport"
    }

    init(groups: [Group], workspaces: [Workspace], wheel: Bool = false, attachViewport: Bool = false) {
        self.groups = groups
        self.workspaces = workspaces
        self.wheel = wheel
        self.attachViewport = attachViewport
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        groups = try values.decode([Group].self, forKey: .groups)
        workspaces = try values.decode([Workspace].self, forKey: .workspaces)
        attachViewport = try values.decodeIfPresent(Bool.self, forKey: .attachViewport) ?? false
        wheel = try values.decodeIfPresent(Bool.self, forKey: .wheel) ?? false
    }

    private struct WireDelta: Decodable {
        let delta: Bool?
        let groups: [Group]?
        let workspaceIDs: [String]?
        let workspaces: [Workspace]
        let wheel: Bool?
        let attachViewport: Bool?

        enum CodingKeys: String, CodingKey {
            case delta, groups, workspaces, wheel
            case attachViewport = "attach_viewport"
            case workspaceIDs = "workspace_ids"
        }
    }

    static func decodeWire(from line: Data, previous: CmuxInventory?) -> CmuxInventory? {
        guard let wire = try? JSONDecoder().decode(WireDelta.self, from: line) else { return nil }
        if wire.delta == true {
            guard let previous else { return nil }
            let resolvedGroups = wire.groups ?? previous.groups
            var byID = Dictionary(uniqueKeysWithValues: previous.workspaces.map { ($0.id, $0) })
            for updated in wire.workspaces {
                byID[updated.id] = updated
            }
            let orderedIDs = wire.workspaceIDs ?? previous.workspaces.map(\.id)
            var merged: [Workspace] = []
            merged.reserveCapacity(orderedIDs.count)
            for id in orderedIDs {
                guard let workspace = byID[id] else { return nil }
                merged.append(workspace)
            }
            return CmuxInventory(
                groups: resolvedGroups,
                workspaces: merged,
                wheel: wire.wheel ?? previous.wheel, attachViewport: wire.attachViewport ?? previous.attachViewport)
        }
        guard let groups = wire.groups else { return nil }
        return CmuxInventory(groups: groups, workspaces: wire.workspaces, wheel: wire.wheel ?? false,
                             attachViewport: wire.attachViewport ?? false)
    }

    func replacing(_ previous: CmuxInventory) -> CmuxInventory {
        let prior = previous.uniqueTerminals
        var next = self
        next.continuousAgentPanes = Set(uniqueTerminals.compactMap { id, terminal -> String? in
            guard previous.continuousAgentPanes?.contains(id) != false, let old = prior[id],
                  terminal.foregroundPID == old.foregroundPID,
                  terminal.agentSource == old.agentSource, terminal.foregroundExecutable == old.foregroundExecutable
            else { return nil }
            return id
        })
        return next
    }

    /// A list-message or workspace-activity update leaves every existing inventory consumer
    /// on its normal revision (`updateSummaryCells` still reads `lastActivityAt` on the fast path).
    /// Compare the other fields with synthesized equality so newly added fields participate.
    func hasSameRows(as prior: Self) -> Bool {
        guard groups == prior.groups, workspaces.count == prior.workspaces.count else { return false }
        return zip(workspaces, prior.workspaces).allSatisfy { current, old in
            var header = old
            header.hasUnread = current.hasUnread
            header.unreadCount = current.unreadCount
            header.preview = current.preview
            header.previewAt = current.previewAt
            header.lastActivityAt = current.lastActivityAt
            header.terminals = current.terminals
            guard header == current, current.terminals.count == old.terminals.count else { return false }
            return zip(current.terminals, old.terminals).allSatisfy { row, previous in
                guard CmuxOrganization.effectiveStatus(for: row) == CmuxOrganization.effectiveStatus(for: previous) else {
                    return false
                }
                var compared = previous
                compared.agentState = row.agentState
                compared.summary = row.summary
                compared.outputAt = row.outputAt
                return row == compared
            }
        }
    }

    var uniqueTerminals: [String: Terminal] {
        var spaces: Set<UUID> = []
        let listed = workspaces.filter { space in
            guard let id = UUID(uuidString: space.id) else { return false }
            return spaces.insert(id).inserted
        }
        return Dictionary(grouping: listed.lazy.flatMap(\.terminals), by: \.id)
            .compactMapValues { $0.count == 1 ? $0.first : nil }
    }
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
    /// The attachment an attach made.
    var attachment: CmuxAttachment?
    /// Whether a detach gave the pane's size back.
    var sizeReleased = false
    var viewportApplied = false
    /// cmux holds the input until the terminal has started.
    var queued = false
    /// From a settle: screens of this `sequence` and later were read after it.
    var gridSequence: Int?
    /// From a scroll, click or wheel: how many screens the Host had sent when it dispatched the
    /// command. A screen of this number or lower cannot show it; a later one may.
    var afterSeq: Int?
    struct ViewportSize: Equatable, Sendable {
        let columns: Int
        let rows: Int
    }

    /// From an attach: what this script does that an older one did not.
    var features: Set<String> = []
    /// Viewport clamp diagnostics from the Host loop's `viewport` reply.
    var viewportClamped: Bool?
    var viewportServerSize: ViewportSize?
    /// Raw JSON bytes of `acpmux_data` returned by `acpmux_read` / `acpmux_prompt` / `acpmux_cancel`.
    var acpmuxData: Data?
    /// Pending dialogs returned by `feed_list`.
    var feedItems: [CmuxFeedDialog]?

    enum Feature: String, Sendable {
        /// A reply to typed input, a paste or a key names the screens out when it was sent.
        case typedFence = "typed_fence"
    }

    func names(_ feature: Feature) -> Bool { features.contains(feature.rawValue) }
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
        /// The Mac disconnected this viewer. Nothing was sent.
        static let revoked = Code(rawValue: "revoked")
        /// It arrived after the caller had stopped waiting. Nothing was sent.
        static let expired = Code(rawValue: "expired")
        /// A newer connection replaced this one. Nothing was sent.
        static let superseded = Code(rawValue: "superseded")
        /// Too much is already waiting. Nothing was sent.
        static let busy = Code(rawValue: "busy")
        /// A resize from a viewer that does not own the size. Nothing was sent.
        static let notOwner = Code(rawValue: "not_owner")
        /// A scroll or a click while no program reads the mouse. Nothing was sent.
        static let noMouse = Code(rawValue: "no_mouse")
        /// A wheel while the program reads the mouse but not in SGR. Nothing was sent; a legacy
        /// scroll may stand in.
        static let noSgr = Code(rawValue: "no_sgr")
        /// A wheel less than the gap after another on the same terminal. Nothing was sent.
        static let paced = Code(rawValue: "paced")
        /// A wheel while this Host has them off. Nothing was sent.
        static let unavailable = Code(rawValue: "unavailable")
        /// `cmux-next` requires confirming a permission approval directly in the Mac window.
        static let personRequired = Code(rawValue: "person_required")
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
        case .command(let error) where [.stale, .disconnected, .expired, .superseded].contains(error.code):
            String(localized: "Not sent: cmux is not connected.")
        case .command(let error) where error.code == .revoked:
            String(localized: "Not sent: this device was disconnected from the terminal on the Mac.")
        case .command(let error) where error.code == .busy:
            String(localized: "Not sent: too much input is still waiting.")
        case .command(let error) where error.code == .personRequired:
            String(localized: "Approving this permission requires confirming in the cmux window on the Mac.")
        case .command(let error):
            String(localized: "cmux: \(error.message)")
        case .deliveryUnknown:
            String(localized: "The connection dropped. Check the terminal before sending again.")
        case .malformedResponse:
            String(localized: "cmux: The Host's answer is unreadable.")
        }
    }
}

/// One terminal's screen, still in the line that carried it. When read through
/// `CmuxHostLoop.Reader` with a `gridDecoder`, `decodedGrid` is already decoded
/// and delta-merged off `@MainActor` so UI code avoids repeated JSON decoding.
struct CmuxGridFrame: Equatable, Sendable {
    let generation: Int
    let attachment: CmuxAttachment
    /// Counts the screens sent for the attachment, from 1. Some may be skipped.
    let sequence: Int
    let line: Data
    let decodedGrid: (any Sendable)?

    init(
        generation: Int,
        attachment: CmuxAttachment,
        sequence: Int,
        line: Data,
        decodedGrid: (any Sendable)? = nil
    ) {
        self.generation = generation
        self.attachment = attachment
        self.sequence = sequence
        self.line = line
        self.decodedGrid = decodedGrid
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.generation == rhs.generation
            && lhs.attachment == rhs.attachment
            && lhs.sequence == rhs.sequence
            && lhs.line == rhs.line
    }

    var surfaceID: String { attachment.surfaceID }

    /// cmux's `render_grid` object, as the caller models it.
    func decodeGrid<Grid: Decodable>(_ type: Grid.Type) throws -> Grid {
        if let decoded = decodedGrid as? Grid {
            return decoded
        }
        return try JSONDecoder().decode(CmuxGridEnvelope<Grid>.self, from: line).grid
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
    /// The Mac disconnected this viewer. Attach again only when the user asks.
    case revoked
}

/// Why this phone's size no longer applies to a pane.
enum CmuxViewportLoss: String, Equatable, Sendable {
    case takenOver = "taken_over"
}

enum CmuxEvent: Equatable, Sendable {
    /// cmux answered. A new generation voids every attachment.
    case connected(generation: Int, socket: String)
    case unavailable(CmuxUnavailable)
    case inventory(generation: Int, CmuxInventory)
    case grid(CmuxGridFrame)
    case detached(generation: Int, attachment: CmuxAttachment, reason: CmuxDetachReason)
    case viewportLost(generation: Int, attachment: CmuxAttachment, reason: CmuxViewportLoss)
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
        let attachment: String?
        let released: Bool?
        let viewportApplied: Bool?
        let seq: Int?
        let active: Bool?
        let id: Int?
        let ok: Bool?
        let queued: Bool?
        let afterSeq: Int?
        let features: [String]?
        let clamped: Bool?
        let serverSize: [Int]?
        let error: Failure?
        let grid: Presence?
        let feedItems: [CmuxFeedDialog]?
        let hasAcpmuxData: Presence?

        enum CodingKeys: String, CodingKey {
            case t, gen, socket, reason, detail, attachment, released, seq, active, id, ok, queued, error, grid, features, clamped
            case viewportApplied = "viewport_applied"
            case afterSeq = "after_seq"
            case surfaceID = "surface_id"
            case workspaceID = "workspace_id"
            case serverSize = "server_size"
            case feedItems = "feed_items"
            case hasAcpmuxData = "acpmux_data"
        }
    }

    /// Nil for a line that is not an event.
    init?(line: Data) {
        self.init(line: line, previousInventory: nil, decodeGrid: nil)
    }

    /// Stateful decode used by `CmuxHostLoop.Reader` to reassemble inventory and
    /// grid wire deltas in stream order off `@MainActor`.
    init?(
        line: Data,
        previousInventory: CmuxInventory?,
        decodeGrid: ((CmuxAttachment, Data) -> (any Sendable)?)?
    ) {
        guard let header = try? JSONDecoder().decode(Header.self, from: line) else { return nil }
        let event: CmuxEvent? =
            switch header.t {
            case "connected": Self.connected(header)
            case "unavailable": Self.unavailable(header)
            case "inventory": Self.inventory(header, line: line, previous: previousInventory)
            case "grid": Self.gridEvent(header, line: line, decodeGrid: decodeGrid)
            case "detached": Self.detached(header)
            case "viewport": Self.viewportLost(header)
            case "result": Self.result(header, line: line)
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

    private static func inventory(_ header: Header, line: Data, previous: CmuxInventory?) -> CmuxEvent? {
        guard let generation = header.gen,
            let inventory = CmuxInventory.decodeWire(from: line, previous: previous)
        else { return nil }
        return .inventory(generation: generation, inventory)
    }

    private static func gridEvent(
        _ header: Header,
        line: Data,
        decodeGrid: ((CmuxAttachment, Data) -> (any Sendable)?)?
    ) -> CmuxEvent? {
        guard let generation = header.gen, let attachment = attachment(header), header.grid != nil else { return nil }
        let decoded = decodeGrid?(attachment, line)
        return .grid(
            CmuxGridFrame(
                generation: generation,
                attachment: attachment,
                sequence: header.seq ?? 0,
                line: line,
                decodedGrid: decoded))
    }

    private static func detached(_ header: Header) -> CmuxEvent? {
        guard let generation = header.gen, let attachment = attachment(header) else { return nil }
        let reason = header.reason.flatMap(CmuxDetachReason.init) ?? .closed
        return .detached(generation: generation, attachment: attachment, reason: reason)
    }

    private static func viewportLost(_ header: Header) -> CmuxEvent? {
        guard let generation = header.gen, let attachment = attachment(header), header.active == false,
            let reason = header.reason.flatMap(CmuxViewportLoss.init)
        else { return nil }
        return .viewportLost(generation: generation, attachment: attachment, reason: reason)
    }

    private static func attachment(_ header: Header) -> CmuxAttachment? {
        guard let surface = header.surfaceID, let id = header.attachment else { return nil }
        return CmuxAttachment(surfaceID: surface, id: id)
    }

    private static func result(_ header: Header, line: Data) -> CmuxEvent? {
        guard let id = header.id, let ok = header.ok else { return nil }
        if ok {
            let serverSize: CmuxReply.ViewportSize? = if let dims = header.serverSize, dims.count == 2, dims[0] > 0, dims[1] > 0 {
                CmuxReply.ViewportSize(columns: dims[0], rows: dims[1])
            } else { nil }
            var acpmuxData: Data?
            if header.hasAcpmuxData != nil,
               let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
               let nested = object["acpmux_data"],
               JSONSerialization.isValidJSONObject(nested)
            {
                acpmuxData = try? JSONSerialization.data(withJSONObject: nested)
            }
            let reply = CmuxReply(
                surfaceID: header.surfaceID, workspaceID: header.workspaceID, attachment: attachment(header),
                sizeReleased: header.released ?? false, viewportApplied: header.viewportApplied ?? false, queued: header.queued ?? false, gridSequence: header.seq,
                afterSeq: header.afterSeq, features: Set(header.features ?? []),
                viewportClamped: header.clamped, viewportServerSize: serverSize,
                acpmuxData: acpmuxData, feedItems: header.feedItems)
            return .result(id: id, .success(reply))
        }
        guard let error = header.error else { return nil }
        let failure = CmuxCommandError(code: .init(rawValue: error.code), message: error.message)
        return .result(id: id, .failure(failure))
    }
}
