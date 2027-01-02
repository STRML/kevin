import Foundation
import Observation

/// Which Hosts have the swarm CLI, which of them the Swarms tab shows, and the room each has open.
///
/// Each Host is asked once for each connection it makes, not on every update, and
/// keeps its last answer while it is away or being asked again, so the tab does
/// not flicker through a reconnect. A Host that cannot say is asked a few times
/// more; one that still cannot keeps what it had.
@MainActor
@Observable
final class SwarmTabStore {
    struct Connection: Equatable, Sendable {
        let hostID: UUID
        let name: String
        /// The Host's transport generation while it is connected; nil while it is away.
        let generation: UInt64?
    }

    private struct HiveKey: Hashable {
        let hostID: UUID
        let source: SwarmRoomSource
    }

    private static let retryDelays: [Duration] = [.seconds(3), .seconds(10)]
    static let retries = retryDelays.count
    private static let chosenKey = "swarmTabHost"
    private static let modeKey = "swarmRoomMode"
    private static let nativeHiveKey = "swarmNativeHive"

    private(set) var connections: [Connection] = []
    private var answers: [UUID: Bool] = [:]
    private var chosen: UUID?
    /// Host filter for the Swarms room list: `nil` shows all machines grouped by
    /// host (default, matching the Agents view); non-nil narrows to one host.
    private(set) var hostFilter: UUID?
    /// Shared archived-rooms toggle across all visible host pickers.
    var showsArchived = false {
        didSet {
            for picker in pickers.values {
                if picker.showsArchived != showsArchived {
                    picker.showsArchived = showsArchived
                }
            }
        }
    }
    /// The boards that have been started, which stay running while another tab is shown.
    private var sessions: [UUID: SwarmTerminalStore] = [:]
    @ObservationIgnored private var pickers: [UUID: SwarmRoomPickerStore] = [:]
    @ObservationIgnored private var hives: [HiveKey: SwarmHiveStore] = [:]
    /// How the next room opens, and the one shown now switches to: the last choice, kept.
    private(set) var mode: SwarmViewMode
    /// The app's own hive for Hive mode, kept until the terminal one is asked for.
    private(set) var prefersNativeHive: Bool
    /// The Hosts whose open live room shows the CLI's board in a terminal instead of the app's own Board.
    private var terminalBoards: [UUID: SwarmRoomSource] = [:]
    /// The room each Host has open, whether a terminal runs it or the app's hive draws it.
    private var opened: [UUID: SwarmRoomSource] = [:]
    @ObservationIgnored private let roomsClient: (@Sendable (UUID) async throws -> SwarmRoomsClient?)?
    @ObservationIgnored private let makeSession: (@MainActor (UUID, UInt64?, SwarmBoardLaunch) -> SwarmTerminalStore)?
    @ObservationIgnored private var asked: [UUID: UInt64] = [:]
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private let probe: @Sendable (UUID) async throws -> Bool
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void

    init(
        probe: @escaping @Sendable (UUID) async throws -> Bool,
        defaults: UserDefaults = .standard,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        roomsClient: (@Sendable (UUID) async throws -> SwarmRoomsClient?)? = nil,
        makeSession: (@MainActor (UUID, UInt64?, SwarmBoardLaunch) -> SwarmTerminalStore)? = nil
    ) {
        self.roomsClient = roomsClient
        self.makeSession = makeSession
        mode = defaults.string(forKey: Self.modeKey).flatMap(SwarmViewMode.init(rawValue:)) ?? .hive
        prefersNativeHive = defaults.object(forKey: Self.nativeHiveKey) as? Bool ?? true
        self.probe = probe
        self.defaults = defaults
        self.sleep = sleep
        chosen = defaults.string(forKey: Self.chosenKey).flatMap(UUID.init(uuidString:))
    }

    /// The connected Hosts with the CLI, in the order they were given. A Host that is away is not
    /// one, though its answer is kept: it counts again the moment it reconnects, and the new
    /// connection's question corrects it.
    var hosts: [Connection] {
        connections.filter { $0.generation != nil && answers[$0.hostID] == true }
    }

    var isTabShown: Bool { !hosts.isEmpty }

    /// The chosen Host while it has the CLI, else the first that does.
    var selectedHostID: UUID? {
        let present = hosts
        return present.first { $0.hostID == chosen }?.hostID ?? present.first?.hostID
    }

    /// The board running for this Host, if one was started.
    func session(for hostID: UUID) -> SwarmTerminalStore? { sessions[hostID] }

    /// The room the Host has open, if any.
    func openRoom(for hostID: UUID) -> SwarmRoomSource? { opened[hostID] }

    /// Whether the open room is drawn by the app's own hive rather than the CLI's, so no
    /// terminal runs for it: a live room in Hive mode, unless the terminal hive or terminal board was asked for.
    func showsNativeHive(for hostID: UUID) -> Bool {
        guard !hasTerminalBoard(on: hostID), mode == .hive, prefersNativeHive, case .live? = opened[hostID] else {
            return false
        }
        return true
    }

    /// How the open room is shown: the chosen mode, except that an archived room has no roster, so it stays on Board.
    func effectiveMode(for hostID: UUID) -> SwarmViewMode {
        if case .archived? = opened[hostID] { return .board }
        return mode
    }

    /// Whether the open room is drawn as the app's own cards, one for each member: a live room in
    /// Cards mode. The CLI's cards are the same screen as its board, so the app draws these.
    func showsNativeCards(for hostID: UUID) -> Bool {
        guard !hasTerminalBoard(on: hostID), mode == .cards, case .live? = opened[hostID] else { return false }
        return true
    }

    /// Board mode opens the unified native Markdown board for both live and archived rooms.
    /// The interactive PTY `swarm board` stays available via "Open in terminal".
    func showsNativeBoard(for hostID: UUID) -> Bool {
        guard !hasTerminalBoard(on: hostID), effectiveMode(for: hostID) == .board, opened[hostID] != nil else {
            return false
        }
        return true
    }

    /// Whether Open in terminal has somewhere to go: an open room not currently showing the terminal board.
    func canOpenTerminalBoard(for hostID: UUID) -> Bool {
        guard opened[hostID] != nil else { return false }
        return !hasTerminalBoard(on: hostID)
    }

    /// Open in terminal from whatever the room shows: opens the PTY board for this room while keeping
    /// Back returning to the native view.
    func openTerminalBoardFromAnyMode(on hostID: UUID) {
        guard let source = opened[hostID] else { return }
        let previous = terminalBoards[hostID]
        terminalBoards[hostID] = source
        if show(source, on: hostID) == nil {
            terminalBoards[hostID] = previous
        }
    }

    /// True when the interactive terminal board was launched from the native Board/Members/Hive view,
    /// so Back returns to the native room instead of exiting to the room picker.
    func isTerminalBoardOpenedFromBoard(for hostID: UUID) -> Bool {
        hasTerminalBoard(on: hostID)
    }

    /// The terminal board was asked for this very room, not an earlier one on the Host.
    private func hasTerminalBoard(on hostID: UUID) -> Bool {
        guard let asked = terminalBoards[hostID] else { return false }
        return asked == opened[hostID]
    }

    /// Starts the Host's board for this launch, or returns the one running: it stays through
    /// tab switches and through the Host being away, and is made again for a new connection or
    /// another launch. Nil for a Host that does not have the CLI.
    @discardableResult
    func startSession(for hostID: UUID, launch: SwarmBoardLaunch) -> SwarmTerminalStore? {
        guard let makeSession, hosts.contains(where: { $0.hostID == hostID }),
            let connection = connections.first(where: { $0.hostID == hostID })
        else { return nil }
        opened[hostID] = launch.source
        if let existing = sessions[hostID], existing.generation == connection.generation,
            existing.launch == launch
        { return existing }
        sessions[hostID]?.stop()
        let made = makeSession(hostID, connection.generation, launch)
        sessions[hostID] = made
        return made
    }

    /// The Host's open room again on its new connection. Nil when no room is open or the app's
    /// own hive shows it.
    @discardableResult
    func resumeSession(for hostID: UUID) -> SwarmTerminalStore? {
        guard let source = opened[hostID] else { return nil }
        return show(source, on: hostID)
    }

    /// Opens a room on the Host in the chosen mode.
    @discardableResult
    func open(_ source: SwarmRoomSource, on hostID: UUID) -> SwarmTerminalStore? {
        guard SwarmBoardLaunch(source: source, mode: mode) != nil, hosts.contains(where: { $0.hostID == hostID })
        else { return nil }
        return show(source, on: hostID)
    }

    /// Open in terminal: the CLI's board in place of the app's own Board.
    func openTerminalBoard(on hostID: UUID) {
        guard let source = opened[hostID] else { return }
        let previous = terminalBoards[hostID]
        terminalBoards[hostID] = source
        if show(source, on: hostID) == nil {
            terminalBoards[hostID] = previous
        }
    }

    /// Back from the terminal board to the app's own Board.
    func closeTerminalBoard(on hostID: UUID) {
        terminalBoards[hostID] = nil
        if let source = opened[hostID] { show(source, on: hostID) }
    }

    /// Back to the picker: the room's board ends.
    func closeRoom(on hostID: UUID) {
        terminalBoards[hostID] = nil
        opened[hostID] = nil
        for key in hives.keys where key.hostID == hostID { hives[key] = nil }
        sessions.removeValue(forKey: hostID)?.stop()
    }

    /// Switches how the open room is shown, and what the next one opens in.
    func setMode(_ next: SwarmViewMode, on hostID: UUID) {
        // The mode is shared, so any other Host whose new mode uses native UI stops its
        // terminal now rather than waiting until that Host is selected again.
        for other in terminalBoards.keys where other != hostID { sessions.removeValue(forKey: other)?.stop() }
        terminalBoards = [:]
        mode = next
        defaults.set(next.rawValue, forKey: Self.modeKey)
        for other in opened.keys where other != hostID {
            if showsNativeHive(for: other) || showsNativeCards(for: other) || showsNativeBoard(for: other) {
                sessions.removeValue(forKey: other)?.stop()
            }
        }
        if let source = opened[hostID] { show(source, on: hostID) }
    }

    /// The CLI's terminal hive in place of the app's own, or back.
    func setPrefersNativeHive(_ prefers: Bool, on hostID: UUID) {
        terminalBoards[hostID] = nil
        prefersNativeHive = prefers
        defaults.set(prefers, forKey: Self.nativeHiveKey)
        if let source = opened[hostID] { show(source, on: hostID) }
    }

    /// Puts the room on screen the way the mode asks: the app's hive, cards and native board run no terminal.
    @discardableResult
    private func show(_ source: SwarmRoomSource, on hostID: UUID) -> SwarmTerminalStore? {
        opened[hostID] = source
        if terminalBoards[hostID] != source { terminalBoards[hostID] = nil }
        guard !showsNativeHive(for: hostID), !showsNativeCards(for: hostID), !showsNativeBoard(for: hostID) else {
            sessions.removeValue(forKey: hostID)?.stop()
            return nil
        }
        let launchMode: SwarmViewMode = hasTerminalBoard(on: hostID) ? .board : effectiveMode(for: hostID)
        guard let launch = SwarmBoardLaunch(source: source, mode: launchMode) else { return nil }
        return startSession(for: hostID, launch: launch)
    }

    /// The Host's room list, made on first use.
    func picker(for hostID: UUID) -> SwarmRoomPickerStore? {
        if let existing = pickers[hostID] { return existing }
        guard let roomsClient else { return nil }
        let made = SwarmRoomPickerStore(client: { try await roomsClient(hostID) })
        made.showsArchived = showsArchived
        pickers[hostID] = made
        return made
    }

    /// Hosts displayed in the Swarms room list: all connected swarm hosts by
    /// default (`hostFilter == nil`), or just the filtered host if still present.
    var visibleHosts: [Connection] {
        if let hostFilter, let matched = hosts.first(where: { $0.hostID == hostFilter }) {
            return [matched]
        }
        return hosts
    }

    /// Effective host filter (clears automatically if the filtered host goes away).
    var activeHostFilter: UUID? {
        guard let hostFilter, hosts.contains(where: { $0.hostID == hostFilter }) else { return nil }
        return hostFilter
    }

    func selectHostFilter(_ hostID: UUID?) {
        if let hostID {
            guard hosts.contains(where: { $0.hostID == hostID }) else { return }
            hostFilter = hostID
            select(hostID)
        } else {
            hostFilter = nil
        }
    }

    /// The native store for one live room on one Host, made on first use and kept while that
    /// room is open. Another Host's room of the same name is another store.
    func hiveStore(for hostID: UUID, room: String) -> SwarmHiveStore? {
        hiveStore(for: hostID, source: .live(room: room))
    }

    /// The native store for one live or archived room on one Host, made on first use and kept
    /// while that room is open.
    func hiveStore(for hostID: UUID, source: SwarmRoomSource) -> SwarmHiveStore? {
        let key = HiveKey(hostID: hostID, source: source)
        if let existing = hives[key] { return existing }
        guard let roomsClient else { return nil }
        let made = SwarmHiveStore(source: source, client: { try await roomsClient(hostID) })
        hives[key] = made
        return made
    }

    /// Bells rung by the boards of the Hosts the tab shows, which nobody has looked at since.
    var unseenBells: Int {
        hosts.reduce(0) { $0 + (sessions[$1.hostID]?.bellCount ?? 0) }
    }

    /// The tab is being looked at: every board's bells are seen, including a board whose Host
    /// has left the tab.
    func clearAllBells() {
        for session in sessions.values { session.clearBells() }
    }

    func select(_ hostID: UUID) {
        guard hosts.contains(where: { $0.hostID == hostID }) else { return }
        chosen = hostID
        defaults.set(hostID.uuidString, forKey: Self.chosenKey)
    }

    /// Every Host the app knows, and each one's generation while connected.
    func update(_ next: [Connection]) {
        connections = next
        let known = Set(next.map(\.hostID))
        for id in Array(answers.keys) where !known.contains(id) { answers[id] = nil }
        for id in Array(sessions.keys) where !known.contains(id) { sessions.removeValue(forKey: id)?.stop() }
        for id in Array(pickers.keys) where !known.contains(id) { pickers[id] = nil }
        for id in Array(opened.keys) where !known.contains(id) { opened[id] = nil }
        terminalBoards = terminalBoards.filter { known.contains($0.key) }
        for key in Array(hives.keys) where !known.contains(key.hostID) { hives[key] = nil }

        for id in Array(tasks.keys) where !known.contains(id) { tasks.removeValue(forKey: id)?.cancel() }
        for id in Array(asked.keys) where !known.contains(id) { asked[id] = nil }
        for connection in next {
            guard let generation = connection.generation, asked[connection.hostID] != generation else { continue }
            let id = connection.hostID
            asked[id] = generation
            tasks[id]?.cancel()
            tasks[id] = Task { [weak self] in await self?.ask(id, generation: generation) }
        }
    }

    /// Returns once every question now on its way has been answered or given up.
    func waitForProbes() async {
        for task in Array(tasks.values) { await task.value }
    }

    private func ask(_ id: UUID, generation: UInt64) async {
        for attempt in 0...Self.retries {
            do {
                let present = try await probe(id)
                // An answer to a connection the Host has since left is not about the one it has.
                guard !Task.isCancelled, asked[id] == generation,
                    connections.first(where: { $0.hostID == id })?.generation == generation
                else { return }
                answers[id] = present
                if !present {
                    sessions.removeValue(forKey: id)?.stop()
                    terminalBoards[id] = nil
                    opened[id] = nil
                    for key in Array(hives.keys) where key.hostID == id { hives[key] = nil }
                }
                return
            } catch {
                guard !Task.isCancelled, asked[id] == generation, attempt < Self.retries else { return }
                try? await sleep(Self.retryDelays[attempt])
            }
        }
    }
}
