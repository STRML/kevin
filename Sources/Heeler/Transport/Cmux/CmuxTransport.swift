import Foundation

/// What a cmux Host offers the app, beside and never through the other
/// transports. Connecting never starts cmux and never changes its settings.
protocol CmuxTransport: Sendable {
    /// The route that won the dial; nil when there was only ever one way in.
    nonisolated var routeID: UUID? { get }

    /// Resolves the Host's exec and SFTP services (opening companion SSH lazily
    /// if this transport started over the 2-RTT Noise IK fast edge).
    func resolveHostServices() async throws -> any HostServices

    /// Resolves this connection's exec and SFTP for the Host Helper.
    func resolveHostHelperHost() async throws -> any HostHelperHost

    /// This transport as the connection of a caller that dialled it for the Host
    /// Helper: closing it closes the transport, and a failure leaves none open.
    func resolveHostHelperConnection() async throws -> any HostHelperConnection

    /// Whether the SSH connection is up, whatever became of cmux.
    var isConnected: Bool { get async }

    /// Asks once whether cmux answers. Throws `CmuxFailure.unavailable` with
    /// why it does not.
    func status() async throws -> CmuxStatus

    /// Starts the host loop, replacing an earlier one: the inventory at once and
    /// again on each change, and the screen of every attached terminal. The
    /// stream stays open while cmux is away, saying so, and ends with the exec.
    func events() async throws -> AsyncThrowingStream<CmuxEvent, any Error>

    /// Sends one command through the running loop. It throws at once when there
    /// is no loop or no cmux, and never sends anything later.
    @discardableResult
    func send(_ command: CmuxCommand, generation: Int?) async throws -> CmuxReply

    /// As `send`, with a way to take the command back while it waits to be
    /// written. A transport with no such wait ignores it.
    @discardableResult
    func send(_ command: CmuxCommand, generation: Int?, withdrawal: CmuxCancellation?) async throws -> CmuxReply

    /// Closes the connection.
    func close() async throws

    /// Tears down an unresponsive or superseded connection without waiting
    /// for graceful protocol shutdown over a dead link.
    func abandon() async

    /// Proves the live host loop responds within `timeout`.
    func probe(timeout: Duration) async -> Bool
}

extension CmuxTransport where Self: HostHelperConnection {
    func resolveHostServices() async throws -> any HostServices { hostServices }
    func resolveHostHelperHost() async throws -> any HostHelperHost { hostHelperHost }
    func resolveHostHelperConnection() async throws -> any HostHelperConnection { self }
}

extension CmuxTransport {
    @discardableResult
    func send(_ command: CmuxCommand, generation: Int?, withdrawal: CmuxCancellation?) async throws -> CmuxReply {
        try await send(command, generation: generation)
    }

    @discardableResult
    func send(_ command: CmuxCommand) async throws -> CmuxReply {
        try await send(command, generation: nil)
    }

    func probe(timeout: Duration) async -> Bool {
        await isConnected
    }
}

/// The parts of an SSH connection a cmux transport uses. Real SSH is
/// `HeelerSSHTransport`.
protocol CmuxHostConnection: CmuxHostExec, HostServices, HostHelperHost {
    nonisolated var routeID: UUID? { get }

    var isConnected: Bool { get async }

    func close() async throws

    func abandon() async
}

/// cmux over SSH exec: one program that talks to cmux's socket on the Host.
actor CmuxSSHTransport: CmuxTransport, HostHelperConnection {
    nonisolated let routeID: UUID?
    nonisolated var hostServices: any HostServices { connection }
    nonisolated var hostHelperHost: any HostHelperHost { connection }
    private nonisolated let connection: any CmuxHostConnection
    private let session: CmuxHostLoopSession
    private var closed = false

    init(connection: any CmuxHostConnection, viewports: CmuxViewportLedger = CmuxViewportLedger()) {
        routeID = connection.routeID
        self.connection = connection
        session = CmuxHostLoopSession(exec: connection, viewports: viewports)
    }

    var isConnected: Bool {
        get async {
            guard !closed else { return false }
            return await connection.isConnected
        }
    }

    private func requireOpen() throws {
        guard !closed else {
            throw TransportError.sshUnreachable(detail: String(localized: "The SSH connection is closed."))
        }
    }

    func status() async throws -> CmuxStatus {
        try requireOpen()
        let result = try await connection.runCmuxProbe(Data(CmuxProbe.script().utf8))
        guard result.exitStatus == 0 else { throw CmuxFailure.malformedResponse }
        return try CmuxProbe.parse(stdout: result.stdout)
    }

    func events() async throws -> AsyncThrowingStream<CmuxEvent, any Error> {
        try requireOpen()
        let events = try await session.events()
        guard !closed else {
            await session.stop()
            throw TransportError.sshUnreachable(detail: String(localized: "The SSH connection is closed."))
        }
        return events
    }

    @discardableResult
    func send(_ command: CmuxCommand, generation: Int?) async throws -> CmuxReply {
        try await send(command, generation: generation, withdrawal: nil)
    }

    @discardableResult
    func send(_ command: CmuxCommand, generation: Int?, withdrawal: CmuxCancellation?) async throws -> CmuxReply {
        guard !closed else { throw CmuxFailure.notConnected }
        return try await session.send(command, generation: generation, withdrawal: withdrawal)
    }

    func close() async throws {
        guard !closed else { return }
        closed = true
        await session.stop()
        try await connection.close()
    }

    func abandon() async {
        guard !closed else { return }
        closed = true
        // The channel cannot be closed politely over a dead link.
        await connection.abandon()
        await session.stop()
    }

    func probe(timeout: Duration) async -> Bool {
        guard !closed else { return false }
        return await session.probe(timeout: timeout)
    }
}

extension HeelerSSHTransport: CmuxHostConnection {
    func runCmuxProbe(_ script: Data) async throws -> GitExecResult {
        try await runBoundedScript(
            script, feature: String(localized: "cmux Hosts"),
            deadline: .seconds(14), remoteSeconds: 10,
            timeoutMarkerPrefix: "__HEELER_CMUX_PROBE_TIMEOUT_", timedOut: .timedOut)
    }

    /// The same long `/bin/sh -s` exec a tmux inventory loop runs in, holding
    /// one ordinary SSH session until the channel closes.
    func openCmuxHostLoop(_ script: Data) async throws -> any WindowsTerminalExecChannel {
        try await openTmuxInventoryLoop(script)
    }
}
