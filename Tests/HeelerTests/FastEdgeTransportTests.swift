import CryptoKit
import Foundation
import Network
import Synchronization
import Testing

@testable import Heeler

/// The fast edge as the app dials it: over TCP to a listener in this process
/// that answers the real Noise handshake. Nothing listens for SSH here, so the
/// companion link never opens.
@Suite("Fast edge transport", .timeLimit(.minutes(1)))
struct FastEdgeTransportTests {
    private static let client = CmuxViewportLedger()

    private static func host(_ routes: [HostRoute]) -> Host {
        Host(name: "Studio", username: "dev", serverKind: .cmux, routes: routes)
    }

    /// Two ways to this machine, both of which the edge answers on.
    private static let twoRoutes = [HostRoute(address: "127.0.0.1", port: 1), HostRoute(address: "localhost", port: 1)]

    private static func settings(_ host: Host, leases: HostRouteLeases) -> SSHTransportSettings {
        SSHTransportSettings(
            host: host, credentials: .password("unused"),
            hostKeyPolicy: HostKeyPolicy(knownHosts: InMemoryKnownHostsStore()) { _ in false },
            routeLeases: leases)
    }

    private static func connect(
        _ edge: EdgeServer, _ host: Host, leases: HostRouteLeases
    ) async throws -> CmuxFastTransport {
        try await CmuxFastTransport.connect(
            settings: settings(host, leases: leases), peer: try await edge.peer(), viewports: client,
            timeout: .seconds(10))
    }

    private static func eventually(_ what: Comment, _ condition: @Sendable () async -> Bool) async throws {
        for _ in 0..<500 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record(what)
    }

    // MARK: - Routes (ADR 0058)

    @Test(arguments: [0, 1]) func theRouteTheHostHoldsIsTheOnlyOneDialled(held: Int) async throws {
        let edge = EdgeServer()
        let host = Self.host(Self.twoRoutes)
        let leases = HostRouteLeases()
        _ = await leases.hold(held, for: HostMachine.Connection(host)) { true }

        let transport = try await Self.connect(edge, host, leases: leases)

        #expect(transport.routeID == host.routes[held].id)
        #expect(edge.opened == 1)
        await transport.abandon()
    }

    @Test func aRouteSettledDuringTheRaceIsTakenInPlaceOfTheOneItWon() async throws {
        let host = Self.host(Self.twoRoutes)
        let machine = HostMachine.Connection(host)
        let leases = HostRouteLeases()
        _ = await leases.hold(0, for: machine) { false }
        let edge = EdgeServer { _ = await leases.hold(1, for: machine) { true } }

        let transport = try await Self.connect(edge, host, leases: leases)

        #expect(transport.routeID == host.routes[1].id)
        #expect(await leases.route(for: machine) == 1)
        try await Self.eventually("the link on route 0 is closed") { edge.opened - edge.closed == 1 }
        await transport.abandon()
    }

    @Test func aHeldJumpRouteLeavesTheHostToSSH() async throws {
        let edge = EdgeServer()
        let host = Self.host([
            HostRoute(address: "127.0.0.1", port: 1),
            HostRoute(address: "127.0.0.1", port: 1, jumpAddress: "jump.example"),
        ])
        let leases = HostRouteLeases()
        _ = await leases.hold(1, for: HostMachine.Connection(host)) { true }

        await #expect(throws: FastEdgeRouteUnavailable.self) {
            _ = try await Self.connect(edge, host, leases: leases)
        }
        #expect(edge.opened == 0)
    }

    @Test func aLinkTheHostDroppedHoldsNoRoute() async throws {
        let edge = EdgeServer()
        let host = Self.host(Self.twoRoutes)
        let leases = HostRouteLeases()
        let transport = try await Self.connect(edge, host, leases: leases)
        let events = try await transport.events()
        #expect(await transport.isConnected)
        #expect(await leases.route(for: HostMachine.Connection(host)) != nil)

        edge.dropAll()
        do { for try await _ in events {} } catch {}

        #expect(await !transport.isConnected)
        #expect(await leases.route(for: HostMachine.Connection(host)) == nil)
        await transport.abandon()
    }

    // MARK: - The Host Helper's own connections

    @Test func closingTheHelperConnectionClosesTheTransportUnderIt() async throws {
        let edge = EdgeServer()
        let transport = try await Self.connect(edge, Self.host(Self.twoRoutes), leases: HostRouteLeases())
        let files = ScriptedTmuxHost()

        try await CmuxHostHelperConnection(transport: transport, hostServices: files, hostHelperHost: files).close()

        #expect(await !transport.isConnected)
        try await Self.eventually("the edge's socket is closed") { edge.opened == edge.closed }
    }

    @MainActor
    @Test func aHelperActionThatCannotReachSSHLeavesNoFastEdgeOpen() async throws {
        let edge = EdgeServer()
        let connector = EdgeConnector(peer: try await edge.peer())
        let store = HostHelperStore.dialing(
            Self.host([HostRoute(address: "127.0.0.1", port: 1)]),
            dependencies: HostOnboardingDependencies(
                connector: connector, knownHosts: InMemoryKnownHostsStore(),
                credentials: HostCredentialsProvider(
                    deviceKeys: DeviceKeyStore(secrets: InMemorySecretStore()),
                    rsaKeys: RSAKeyStore(secrets: InMemorySecretStore()),
                    secrets: InMemorySecretStore())))

        await store.refresh()

        if case .unavailable = store.reading {} else { Issue.record("The read should have failed") }
        #expect(edge.opened > 0)
        try await Self.eventually("the edge's sockets are closed") { edge.opened == edge.closed }
    }

    // MARK: - The companion link

    /// A warm-up and the calls that want its link end in either order.
    @Test func everyCallerOfAWarmedCompanionGetsTheOneLinkStillOpen() async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<300 {
                group.addTask {
                    let dials = CompanionDials(delay: .microseconds(index % 3 * 200))
                    let companion = LazySSHCompanion { try await dials.open() }
                    await companion.warmInBackground()
                    if index.isMultiple(of: 4) { try await Task.sleep(for: .milliseconds(2)) }
                    async let first = companion.resolve()
                    async let second = companion.resolve()
                    let links = try await [first, second]
                    try await Task.sleep(for: .milliseconds(5))

                    #expect(links[0] === links[1])
                    #expect(await links[0].isConnected)
                    #expect(dials.links.count == 1)
                    await companion.close()
                    #expect(await !links[0].isConnected)
                }
            }
            try await group.waitForAll()
        }
    }

    @Test func aCompanionWhoseLinkDroppedDialsOneNewLink() async throws {
        let dials = CompanionDials(delay: .milliseconds(5))
        let companion = LazySSHCompanion { try await dials.open() }
        try await companion.resolve().close()

        async let first = companion.resolve()
        async let second = companion.resolve()
        let links = try await [first, second]

        #expect(links[0] === links[1])
        #expect(await companion.isConnected)
        #expect(dials.links.count == 2)
    }

    @Test(arguments: [false, true]) func aCompanionClosedWhileItDialsKeepsNoLink(abandoning: Bool) async throws {
        let dials = CompanionDials(delay: .milliseconds(20))
        let companion = LazySSHCompanion { try await dials.open() }
        let caller = Task { try await companion.resolve() }
        try await Self.eventually("the dial") { dials.begun == 1 }

        if abandoning { await companion.abandon() } else { await companion.close() }

        await #expect(throws: TransportError.self) { _ = try await caller.value }
        await #expect(throws: TransportError.self) { _ = try await companion.resolve() }
        #expect(dials.begun == 1)
        for link in dials.links { #expect(await !link.isConnected) }
    }

    // MARK: - The breaker

    private struct Unreachable: Error {}

    private static let peer = FastEdgePeer(port: 1, serverPublicKey: Data(repeating: 1, count: 32))

    @Test func anEdgeThatDoesNotAnswerIsLeftAloneLongerEachTime() async throws {
        let clock = Mutex(ContinuousClock.now)
        let breaker = FastEdgeBreaker(now: { clock.withLock { $0 } })
        var dials = 0
        func attempt() async throws -> Int? {
            try await breaker.attempt(Self.peer, for: "a") {
                dials += 1
                throw Unreachable()
            }
        }

        var cooldown = FastEdgeBreaker.shortest
        for expected in 1...8 {
            #expect(try await attempt() == nil)
            #expect(dials == expected)
            clock.withLock { $0 += cooldown - .milliseconds(1) }
            #expect(try await attempt() == nil)
            #expect(dials == expected, "still cooling down after \(cooldown)")
            clock.withLock { $0 += .milliseconds(1) }
            cooldown = min(cooldown * 2, FastEdgeBreaker.longest)
        }
    }

    @Test func anAnswerANewPairingOrAnotherHostIsNotHeldToAnOldFailure() async throws {
        let clock = Mutex(ContinuousClock.now)
        let breaker = FastEdgeBreaker(now: { clock.withLock { $0 } })
        func fail() async throws {
            let opened: Int? = try await breaker.attempt(Self.peer, for: "a") { throw Unreachable() }
            #expect(opened == nil)
        }
        try await fail()
        #expect(try await breaker.attempt(Self.peer, for: "b") { 1 } == 1)
        let paired = FastEdgePeer(port: 2, serverPublicKey: Self.peer.serverPublicKey)
        #expect(try await breaker.attempt(paired, for: "a") { 2 } == 2)

        try await fail()
        clock.withLock { $0 += FastEdgeBreaker.shortest }
        #expect(try await breaker.attempt(Self.peer, for: "a") { 3 } == 3)
        try await fail()
        clock.withLock { $0 += FastEdgeBreaker.shortest }
        #expect(try await breaker.attempt(Self.peer, for: "a") { 4 } == 4)
    }

    @Test func aCancelledDialOrAHeldJumpRouteIsNotAFailureOfTheEdge() async throws {
        let breaker = FastEdgeBreaker()
        let unavailable: Int? = try await breaker.attempt(Self.peer, for: "a") { throw FastEdgeRouteUnavailable() }
        #expect(unavailable == nil)
        let cancelled = Task {
            try await breaker.attempt(Self.peer, for: "a") { () async throws -> Int in
                withUnsafeCurrentTask { $0?.cancel() }
                throw Unreachable()
            }
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(try await breaker.attempt(Self.peer, for: "a") { 1 } == 1)
    }
}

private final class CompanionDials: Sendable {
    final class Link: CompanionLink {
        private let open = Mutex(true)
        var isConnected: Bool { open.withLock { $0 } }
        func close() async throws { open.withLock { $0 = false } }
        func abandon() async { open.withLock { $0 = false } }
    }

    private let state = Mutex((begun: 0, links: [Link]()))
    private let delay: Duration

    init(delay: Duration) { self.delay = delay }

    var begun: Int { state.withLock { $0.begun } }
    var links: [Link] { state.withLock { $0.links } }

    /// Opens whether or not it is cancelled, as a dial past its last check does.
    func open() async throws -> Link {
        state.withLock { $0.begun += 1 }
        try? await Task.sleep(for: delay)
        return state.withLock {
            let link = Link()
            $0.links.append(link)
            return link
        }
    }
}

/// Dials the fast edge for cmux and nothing for anything else.
private struct EdgeConnector: TransportConnector {
    let peer: FastEdgePeer

    func connect(settings: SSHTransportSettings) async throws -> any Transport {
        throw TransportError.hostFeatureUnavailable(feature: "Herdr TUI Hosts")
    }

    func connectCmux(settings: SSHTransportSettings, viewports: CmuxViewportLedger) async throws -> any CmuxTransport {
        try await CmuxFastTransport.connect(
            settings: settings, peer: peer, viewports: viewports, timeout: .seconds(10))
    }
}

/// The Host Helper's side of the fast edge: it answers each handshake and then
/// says nothing, until the app or `dropAll` ends the connection.
private final class EdgeServer: Sendable {
    private struct State {
        var listener: NWListener?
        var connections: [NWConnection] = []
        var closed = 0
    }

    private let key = NoiseIK.KeyPair()
    private let state = Mutex(State())
    private let beforeAnswer: @Sendable () async -> Void

    init(beforeAnswer: @escaping @Sendable () async -> Void = {}) {
        self.beforeAnswer = beforeAnswer
    }

    deinit {
        state.withLock { $0.listener?.cancel() }
    }

    var opened: Int { state.withLock { $0.connections.count } }
    var closed: Int { state.withLock { $0.closed } }

    func dropAll() {
        for connection in state.withLock({ $0.connections }) { connection.forceCancel() }
    }

    /// Listens, and says where.
    func peer() async throws -> FastEdgePeer {
        let listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            self.state.withLock { $0.connections.append(connection) }
            connection.start(queue: .global())
            Task {
                try? await self.serve(connection)
                connection.cancel()
                self.state.withLock { $0.closed += 1 }
            }
        }
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [weak listener] update in
                switch update {
                case .ready:
                    listener?.stateUpdateHandler = nil
                    continuation.resume(returning: listener?.port?.rawValue ?? 0)
                case .failed(let error):
                    listener?.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: .global())
        }
        state.withLock { $0.listener = listener }
        return FastEdgePeer(port: port, serverPublicKey: key.publicKeyBytes)
    }

    private func serve(_ connection: NWConnection) async throws {
        var decoder = NoiseIK.LengthFrameDecoder()
        var frames: [Data] = []
        while frames.isEmpty {
            guard let chunk = try await Self.read(connection) else { return }
            frames = try decoder.push(chunk)
        }
        let answer = try answer(to: frames[0])
        await beforeAnswer()
        connection.send(content: try NoiseIK.encodeFrame(answer), completion: .idempotent)
        while try await Self.read(connection) != nil {}
    }

    /// The responder's half of Noise IK, with the acknowledgement as its payload.
    private func answer(to message: Data) throws -> Data {
        var symmetric = NoiseIK.SymmetricState()
        symmetric.mixHash(NoiseIK.defaultPrologue)
        symmetric.mixHash(key.publicKeyBytes)
        let theirEphemeral = Data(message.prefix(32))
        symmetric.mixHash(theirEphemeral)
        symmetric.mixKey(try Self.agree(key, theirEphemeral))
        let theirStatic = try symmetric.decryptAndHash(Data(message.dropFirst(32).prefix(48)))
        symmetric.mixKey(try Self.agree(key, theirStatic))
        _ = try symmetric.decryptAndHash(Data(message.dropFirst(80)))

        let ephemeral = NoiseIK.KeyPair()
        symmetric.mixHash(ephemeral.publicKeyBytes)
        symmetric.mixKey(try Self.agree(ephemeral, theirEphemeral))
        symmetric.mixKey(try Self.agree(ephemeral, theirStatic))
        return ephemeral.publicKeyBytes
            + (try symmetric.encryptAndHash(Data(#"{"v":1,"ok":true,"script_cached":true}"#.utf8)))
    }

    private static func agree(_ ours: NoiseIK.KeyPair, _ theirs: Data) throws -> Data {
        try ours.privateKey.sharedSecretFromKeyAgreement(
            with: Curve25519.KeyAgreement.PublicKey(rawRepresentation: theirs)
        ).withUnsafeBytes { Data($0) }
    }

    /// The next bytes, or nil once the other side is done.
    private static func read(_ connection: NWConnection) async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, _, error in
                if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}
