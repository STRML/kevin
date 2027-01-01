import Foundation
import Synchronization

/// `CmuxHostExec` backed by a 2-RTT Noise IK fast-edge TCP channel directly to
/// the Mac Host Helper, bypassing the 7–9 RTT SSH handshake on reconnect.
actor CmuxFastEdgeExec: CmuxHostExec {
    private let host: String
    private let overlay: OverlayRoute?
    private let peer: FastEdgePeer
    private let client: String
    private let deviceKey: NoiseIK.KeyPair
    private var initialChannel: CmuxFastEdgeChannel?
    private let companionSSH: LazySSHCompanion

    init(
        host: String,
        overlay: OverlayRoute?,
        peer: FastEdgePeer,
        client: String,
        deviceKey: NoiseIK.KeyPair,
        initialChannel: CmuxFastEdgeChannel,
        companionSSH: LazySSHCompanion
    ) {
        self.host = host
        self.overlay = overlay
        self.peer = peer
        self.client = client
        self.deviceKey = deviceKey
        self.initialChannel = initialChannel
        self.companionSSH = companionSSH
    }

    func runCmuxProbe(_ script: Data) async throws -> GitExecResult {
        let ssh = try await companionSSH.resolve()
        return try await ssh.runCmuxProbe(script)
    }

    func openCmuxHostLoop(_ script: Data) async throws -> any WindowsTerminalExecChannel {
        if let preconnected = initialChannel {
            initialChannel = nil
            if await preconnected.isOpen {
                return preconnected
            }
        }
        return try await CmuxFastEdgeChannel.connect(
            host: host,
            port: peer.port,
            overlay: overlay,
            peer: peer,
            client: client,
            deviceKey: deviceKey,
            timeout: .seconds(5))
    }

    func closeInitialIfUnused() async {
        guard let unused = initialChannel else { return }
        initialChannel = nil
        await unused.abandon()
    }
}

/// Lazily dials and caches a companion `HeelerSSHTransport` for auxiliary
/// `HostServices` / `HostHelperHost` operations (SFTP, git, Host Helper
/// installer) without ever blocking the 2-RTT Noise IK fast-edge reconnect.
actor LazySSHCompanion {
    private let settings: SSHTransportSettings
    private var connection: HeelerSSHTransport?
    private var inFlight: Task<HeelerSSHTransport, any Error>?
    private var closed = false

    init(settings: SSHTransportSettings) {
        self.settings = settings
    }

    func warmInBackground() {
        guard !closed, connection == nil, inFlight == nil else { return }
        let settings = settings
        let task = Task<HeelerSSHTransport, any Error>(priority: .utility) {
            try await HeelerSSHTransport.connect(settings: settings)
        }
        inFlight = task
        Task { [weak self] in
            let result = await Result { try await task.value }
            await self?.finishWarmup(result, task: task)
        }
    }

    func resolve() async throws -> HeelerSSHTransport {
        guard !closed else {
            throw TransportError.sshUnreachable(detail: String(localized: "The SSH connection is closed."))
        }
        if let existing = connection, await existing.isConnected {
            return existing
        }
        connection = nil
        if let existingTask = inFlight {
            let opened = try await existingTask.value
            if closed {
                await opened.abandon()
                throw TransportError.sshUnreachable(detail: String(localized: "The SSH connection is closed."))
            }
            connection = opened
            return opened
        }
        let settings = settings
        let task = Task<HeelerSSHTransport, any Error> {
            try await HeelerSSHTransport.connect(settings: settings)
        }
        inFlight = task
        do {
            let opened = try await task.value
            if inFlight == task { inFlight = nil }
            if closed {
                await opened.abandon()
                throw TransportError.sshUnreachable(detail: String(localized: "The SSH connection is closed."))
            }
            connection = opened
            return opened
        } catch {
            if inFlight == task { inFlight = nil }
            throw error
        }
    }

    func close() async {
        closed = true
        let task = inFlight
        inFlight = nil
        task?.cancel()
        let existing = connection
        connection = nil
        if let existing {
            try? await existing.close()
        }
        if let task, let opened = try? await task.value, opened !== existing {
            try? await opened.close()
        }
    }

    func abandon() async {
        closed = true
        let task = inFlight
        inFlight = nil
        task?.cancel()
        let existing = connection
        connection = nil
        if let existing {
            await existing.abandon()
        }
        if let task, let opened = try? await task.value, opened !== existing {
            await opened.abandon()
        }
    }

    private func finishWarmup(
        _ result: Result<HeelerSSHTransport, any Error>,
        task: Task<HeelerSSHTransport, any Error>
    ) async {
        if inFlight == task { inFlight = nil }
        switch result {
        case .success(let opened):
            if closed {
                await opened.abandon()
            } else if connection == nil {
                connection = opened
            } else {
                await opened.abandon()
            }
        case .failure:
            break
        }
    }
}

/// Companion `HostHelperConnection` resolved from `CmuxFastTransport`'s lazy SSH link.
struct ResolvedCmuxHelperConnection: HostHelperConnection {
    private let ssh: HeelerSSHTransport

    init(_ ssh: HeelerSSHTransport) {
        self.ssh = ssh
    }

    nonisolated var hostServices: any HostServices { ssh }
    nonisolated var hostHelperHost: any HostHelperHost { ssh }

    func close() async throws {
        // Owned by `CmuxFastTransport`'s companion; callers closing a borrowed
        // helper connection must not tear down the live transport.
    }
}

/// 2-RTT Noise IK cmux transport talking directly to the Mac Host Helper's
/// fast-edge listener, while warming SSH lazily in the background for SFTP/git.
actor CmuxFastTransport: CmuxTransport {
    nonisolated let routeID: UUID?
    private let exec: CmuxFastEdgeExec
    private let session: CmuxHostLoopSession
    private let companionSSH: LazySSHCompanion
    private var closed = false

    static let fastConnectTimeout: Duration = .milliseconds(1500)
    static let directFirstOverlayStagger: Duration = .milliseconds(400)
    private static let secondaryRouteStagger: Duration = .milliseconds(120)

    static func connect(
        settings: SSHTransportSettings,
        peer: FastEdgePeer,
        viewports: CmuxViewportLedger,
        deviceKeyStore: FastEdgeDeviceKeyStore = .shared,
        timeout: Duration = fastConnectTimeout
    ) async throws -> CmuxFastTransport {
        let candidates = settings.routes.enumerated().filter { $0.element.jump == nil }
        guard !candidates.isEmpty else {
            throw TransportError.sshUnreachable(detail: String(localized: "No direct fast-edge route available."))
        }
        let preferredIndex: Int?
        if let lease = settings.routeLease,
           let preferred = await lease.leases.lastWinningRoute(for: lease.host),
           candidates.contains(where: { $0.offset == preferred })
        {
            preferredIndex = preferred
        } else {
            preferredIndex = nil
        }

        let deviceKey = deviceKeyStore.keyPair()
        let (winningIndex, route, channel) = try await raceRoutes(
            candidates: candidates.map { ($0.offset, $0.element) },
            preferredIndex: preferredIndex,
            peer: peer,
            client: viewports.client,
            deviceKey: deviceKey,
            timeout: timeout)

        let companion = LazySSHCompanion(settings: settings)
        let exec = CmuxFastEdgeExec(
            host: route.host,
            overlay: route.overlay,
            peer: peer,
            client: viewports.client,
            deviceKey: deviceKey,
            initialChannel: channel,
            companionSSH: companion)
        let transport = CmuxFastTransport(
            routeID: route.id,
            exec: exec,
            viewports: viewports,
            companionSSH: companion)
        if let lease = settings.routeLease {
            await transport.holdRouteLease(lease, routeIndex: winningIndex)
        }
        // Warm SSH silently in the background AFTER fast-edge holds the lease.
        await companion.warmInBackground()
        return transport
    }

    private static func raceRoutes(
        candidates: [(Int, SSHRoute)],
        preferredIndex: Int?,
        peer: FastEdgePeer,
        client: String,
        deviceKey: NoiseIK.KeyPair,
        timeout: Duration
    ) async throws -> (Int, SSHRoute, CmuxFastEdgeChannel) {
        try await raceCandidates(
            candidates: candidates,
            preferredIndex: preferredIndex,
            directFirstStagger: directFirstOverlayStagger,
            secondaryStagger: secondaryRouteStagger,
            dial: { route in
                try await CmuxFastEdgeChannel.connect(
                    host: route.host,
                    port: peer.port,
                    overlay: route.overlay,
                    peer: peer,
                    client: client,
                    deviceKey: deviceKey,
                    timeout: timeout)
            },
            abandon: { channel in
                await channel.abandon()
            })
    }

    /// Races fast-edge route candidates:
    /// - With a `preferredIndex`, starts the preferred route immediately and
    ///   staggers the rest by `secondaryStagger`.
    /// - Without a `preferredIndex`, when both direct (`overlay == nil`) and
    ///   overlay (`overlay != nil`) candidates are present, delegates to
    ///   `RouteRace.first` so direct candidates start first and overlays wait
    ///   for `directFirstStagger` (or start immediately if all direct fail).
    static func raceCandidates<Channel: Sendable>(
        candidates: [(Int, SSHRoute)],
        preferredIndex: Int?,
        directFirstStagger: Duration = directFirstOverlayStagger,
        secondaryStagger: Duration = secondaryRouteStagger,
        dial: @escaping @Sendable (SSHRoute) async throws -> Channel,
        abandon: @escaping @Sendable (Channel) async -> Void
    ) async throws -> (Int, SSHRoute, Channel) {
        if candidates.count == 1, let only = candidates.first {
            let channel = try await dial(only.1)
            return (only.0, only.1, channel)
        }

        let hasDirect = candidates.contains { $0.1.overlay == nil }
        let hasOverlay = candidates.contains { $0.1.overlay != nil }
        if preferredIndex == nil, hasDirect, hasOverlay {
            do {
                let winner = try await RouteRace.first(
                    count: candidates.count,
                    isDeferred: { candidates[$0].1.overlay != nil },
                    stagger: directFirstStagger,
                    attempt: { index in
                        try await dial(candidates[index].1)
                    },
                    discard: abandon)
                let entry = candidates[winner.index]
                return (entry.0, entry.1, winner.value)
            } catch let failure as RouteRace.Failure {
                throw failure.failures.last
                    ?? TransportError.sshUnreachable(
                        detail: String(localized: "Fast-edge routes unavailable."))
            }
        }

        let ordered: [(Int, SSHRoute)] = if let preferredIndex {
            candidates.filter { $0.0 == preferredIndex } + candidates.filter { $0.0 != preferredIndex }
        } else {
            candidates
        }

        return try await withThrowingTaskGroup(of: (Int, SSHRoute, Channel).self) { group in
            for (rank, entry) in ordered.enumerated() {
                let delay: Duration = (preferredIndex != nil && rank > 0) ? secondaryStagger : .zero
                group.addTask {
                    if delay > .zero {
                        try await Task.sleep(for: delay)
                    }
                    let channel = try await dial(entry.1)
                    return (entry.0, entry.1, channel)
                }
            }

            var lastError: any Error = TransportError.sshUnreachable(
                detail: String(localized: "Fast-edge routes unavailable."))
            while let result = await group.nextResult() {
                switch result {
                case .success(let winner):
                    group.cancelAll()
                    while let extra = await group.nextResult() {
                        if case .success(let loser) = extra {
                            await abandon(loser.2)
                        }
                    }
                    return winner
                case .failure(let error):
                    lastError = error
                }
            }
            throw lastError
        }
    }

    func holdRouteLease(_ lease: HostRouteLease, routeIndex: Int) async {
        await Self.registerRouteLease(lease, routeIndex: routeIndex) { [weak self] in
            guard let self else { return false }
            return await self.isConnected
        }
    }

    static func registerRouteLease(
        _ lease: HostRouteLease,
        routeIndex: Int,
        isAlive: @escaping HostRouteLeases.Liveness
    ) async {
        let settled = await lease.leases.hold(routeIndex, for: lease.host, while: isAlive)
        if settled != routeIndex {
            await lease.leases.move(lease.host, to: routeIndex)
            _ = await lease.leases.hold(routeIndex, for: lease.host, while: isAlive)
        }
    }

    private init(
        routeID: UUID?,
        exec: CmuxFastEdgeExec,
        viewports: CmuxViewportLedger,
        companionSSH: LazySSHCompanion
    ) {
        self.routeID = routeID
        self.exec = exec
        self.session = CmuxHostLoopSession(exec: exec, viewports: viewports)
        self.companionSSH = companionSSH
    }

    var isConnected: Bool {
        get async { !closed }
    }

    func resolveHostServices() async throws -> any HostServices {
        guard !closed else {
            throw TransportError.sshUnreachable(detail: String(localized: "The cmux connection is closed."))
        }
        return try await companionSSH.resolve()
    }

    func resolveHostHelperHost() async throws -> any HostHelperHost {
        guard !closed else {
            throw TransportError.sshUnreachable(detail: String(localized: "The cmux connection is closed."))
        }
        return try await companionSSH.resolve()
    }

    func resolveHostHelperConnection() async throws -> any HostHelperConnection {
        guard !closed else {
            throw TransportError.sshUnreachable(detail: String(localized: "The cmux connection is closed."))
        }
        return ResolvedCmuxHelperConnection(try await companionSSH.resolve())
    }

    func status() async throws -> CmuxStatus {
        guard !closed else {
            throw TransportError.sshUnreachable(detail: String(localized: "The cmux connection is closed."))
        }
        let result = try await exec.runCmuxProbe(Data(CmuxProbe.script().utf8))
        guard result.exitStatus == 0 else { throw CmuxFailure.malformedResponse }
        return try CmuxProbe.parse(stdout: result.stdout)
    }

    func events() async throws -> AsyncThrowingStream<CmuxEvent, any Error> {
        guard !closed else {
            throw TransportError.sshUnreachable(detail: String(localized: "The cmux connection is closed."))
        }
        let stream = try await session.events()
        guard !closed else {
            await session.stop()
            throw TransportError.sshUnreachable(detail: String(localized: "The cmux connection is closed."))
        }
        return stream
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
        await exec.closeInitialIfUnused()
        await session.stop()
        await companionSSH.close()
    }

    func abandon() async {
        guard !closed else { return }
        closed = true
        await exec.closeInitialIfUnused()
        await session.stop()
        await companionSSH.abandon()
    }

    func probe(timeout: Duration) async -> Bool {
        guard !closed else { return false }
        return await session.probe(timeout: timeout)
    }
}
