import Foundation
import Observation

/// One Host's swarm board: a terminal session that outlives the tab being
/// shown, counts the bells the board rings, and starts again when the user asks
/// after it ended.
@MainActor
@Observable
final class SwarmTerminalStore {
    let hostID: UUID
    /// The Host's transport generation this session was made for. Another one is another session.
    let generation: UInt64?
    /// The room and mode this session runs. Another launch is another session.
    let launch: SwarmBoardLaunch
    let input = TerminalInputController()
    /// Keeps the terminal's surface across the tab being switched away and back, so it neither
    /// goes blank nor repaints from nothing.
    let retention = TerminalSurfaceRetention()
    private(set) var terminal: AttachTerminalStore
    /// Bells rung since the tab last showed this session.
    private(set) var bellCount = 0

    @ObservationIgnored private var scanner = TerminalBellScanner()
    @ObservationIgnored private let runTerminal: TerminalSessionRunner

    init(hostID: UUID, generation: UInt64?, launch: SwarmBoardLaunch, runTerminal: @escaping TerminalSessionRunner) {
        self.hostID = hostID
        self.generation = generation
        self.launch = launch
        self.runTerminal = runTerminal
        input.sendsTapClicks = true
        terminal = AttachTerminalStore.makeSwarmBoard(
            launch: launch, input: input, generation: generation, runTerminal: runTerminal, observeOutput: { _ in })
        bindOutput()
    }

    var status: AttachTerminalStore.Status { terminal.status }
    var feed: TerminalByteFeed { terminal.feed }
    var surfaceID: TerminalSurfaceID { terminal.surfaceID }

    /// Whether the board has stopped and nothing will start it again by itself.
    var hasEnded: Bool {
        switch terminal.status {
        case .ended, .finished, .stopped: true
        case .waitingForSize, .connecting, .live, .reconnecting, .restarting: false
        }
    }

    func viewDidResize(cols: Int, rows: Int) { terminal.viewDidResize(cols: cols, rows: rows) }
    func send(_ data: Data) { terminal.send(data) }

    /// A new session in place of one that ended. One that is running is left alone.
    func restart() {
        guard hasEnded else { return }
        let old = terminal
        Task { await old.stop() }
        scanner = TerminalBellScanner()
        bindOutput()
    }

    /// Ends the session for good: the Host went away from the list.
    func stop() {
        let old = terminal
        Task { await old.stop() }
    }

    func noteOutput(_ data: Data) {
        bellCount += scanner.rings(in: data)
    }

    func clearBells() { bellCount = 0 }

    /// A store whose output reaches the bell scanner: it can only name `self` once `self` exists.
    private func bindOutput() {
        terminal = AttachTerminalStore.makeSwarmBoard(
            launch: launch, input: input, generation: generation, runTerminal: runTerminal,
            observeOutput: { [weak self] data in self?.noteOutput(data) })
    }
}

extension AttachTerminalStore {
    /// The store for a swarm board session: a plain PTY, never a Take Over.
    static func makeSwarmBoard(
        launch: SwarmBoardLaunch, input: TerminalInputController, generation: UInt64?, runTerminal: @escaping TerminalSessionRunner,
        observeOutput: @escaping @MainActor @Sendable (Data) -> Void
    ) -> AttachTerminalStore {
        AttachTerminalStore(
            target: .swarmBoard(launch), takeover: false, input: input, transportGeneration: generation,
            observeOutput: observeOutput, runTerminal: runTerminal)
    }
}
