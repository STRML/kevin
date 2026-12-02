import Foundation
import Observation

/// Which Hosts have the swarm CLI, and which of them the Swarms tab shows.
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

    private static let retryDelays: [Duration] = [.seconds(3), .seconds(10)]
    static let retries = retryDelays.count
    private static let chosenKey = "swarmTabHost"

    private(set) var connections: [Connection] = []
    private var answers: [UUID: Bool] = [:]
    private var chosen: UUID?
    /// The boards that have been started, which stay running while another tab is shown.
    private var sessions: [UUID: SwarmTerminalStore] = [:]
    @ObservationIgnored private let makeSession: (@MainActor (UUID, UInt64?) -> SwarmTerminalStore)?
    @ObservationIgnored private var asked: [UUID: UInt64] = [:]
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private let probe: @Sendable (UUID) async throws -> Bool
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void

    init(
        probe: @escaping @Sendable (UUID) async throws -> Bool,
        defaults: UserDefaults = .standard,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        makeSession: (@MainActor (UUID, UInt64?) -> SwarmTerminalStore)? = nil
    ) {
        self.makeSession = makeSession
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

    /// Starts the Host's board, or returns the one running: it stays through tab switches and
    /// through the Host being away, and is made again for a new connection. Nil for a Host
    /// that does not have the CLI.
    @discardableResult
    func startSession(for hostID: UUID) -> SwarmTerminalStore? {
        guard let makeSession, hosts.contains(where: { $0.hostID == hostID }),
            let connection = connections.first(where: { $0.hostID == hostID })
        else { return nil }
        if let existing = sessions[hostID], existing.generation == connection.generation { return existing }
        sessions[hostID]?.stop()
        let made = makeSession(hostID, connection.generation)
        sessions[hostID] = made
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
                if !present { sessions.removeValue(forKey: id)?.stop() }
                return
            } catch {
                guard !Task.isCancelled, asked[id] == generation, attempt < Self.retries else { return }
                try? await sleep(Self.retryDelays[attempt])
            }
        }
    }
}
