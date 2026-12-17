import Darwin
import Foundation
import Synchronization
import Testing

@testable import Heeler

// MARK: - Settings

struct CoordinatorTransportTests {}

@MainActor
extension CoordinatorTransportTests {
    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let suite = "coordinator-transport-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }

    @Test func everySnapshotFieldRoundTripsThroughDefaults() throws {
        try withDefaults { defaults in
            let secrets = InMemorySecretStore()
            let hostID = UUID()
            let settings = CoordinatorSettings(defaults: defaults, secrets: secrets)
            #expect(settings.snapshot == .default)

            settings.isEnabled = true
            settings.endpointMode = .directHTTPS
            settings.tunnelHostID = hostID
            settings.tunnelRemoteHost = "studio1.local"
            settings.tunnelRemotePort = 12000
            settings.directBaseURL = "https://API.Example.com/v1/"
            settings.chatModelID = "chat-model"
            settings.sttModelID = "stt-model"
            settings.ttsModelID = "tts-model"
            settings.ttsVoice = "af_bella"
            settings.ttsSpeed = 1.25
            settings.sttMode = .studioASR
            settings.ttsMode = .onDeviceSpeech
            settings.useCarHandsFreeHFP = true
            settings.confirmationPolicy = .confirmAllWrites
            settings.proactiveAlertsInDriveMode = false
            settings.vadSilenceSeconds = 1.75
            settings.disableReasoningForVoice = false

            let reopened = CoordinatorSettings(defaults: defaults, secrets: secrets)
            #expect(reopened.snapshot == settings.snapshot)
            #expect(reopened.directBaseURL == "https://api.example.com/v1")
            #expect(reopened.tunnelHostID == hostID)
        }
    }

    @Test func tunnelRemotePortClampsToTheNonPrivilegedRange() throws {
        try withDefaults { defaults in
            let settings = CoordinatorSettings(defaults: defaults, secrets: InMemorySecretStore())
            settings.tunnelRemotePort = 80
            #expect(settings.tunnelRemotePort == 1024)
            settings.tunnelRemotePort = 60000
            #expect(settings.tunnelRemotePort == 60000)

            defaults.set(70000, forKey: "coordinator-tunnel-remote-port")
            let high = CoordinatorSettings(defaults: defaults, secrets: InMemorySecretStore())
            #expect(high.tunnelRemotePort == 65535)

            defaults.set(80, forKey: "coordinator-tunnel-remote-port")
            let low = CoordinatorSettings(defaults: defaults, secrets: InMemorySecretStore())
            #expect(low.tunnelRemotePort == 1024)
        }
    }

    @Test func tunnelDestinationIdentityUsesHostAndRemotePort() throws {
        try withDefaults { defaults in
            let hostID = UUID()
            let settings = CoordinatorSettings(defaults: defaults, secrets: InMemorySecretStore())
            settings.endpointMode = .studioTunnel
            #expect(settings.destinationID == nil)
            settings.tunnelHostID = hostID
            settings.tunnelRemotePort = 11234
            let expected = "studio-tunnel:\(hostID.uuidString):11234"
            #expect(settings.destinationID == expected)
            #expect(settings.destinationID(for: .studioTunnel) == expected)
            #expect(
                CoordinatorSettings.studioTunnelDestinationID(hostID: hostID, port: 11234)
                    == expected)

            settings.tunnelRemotePort = 12000
            #expect(settings.destinationID == "studio-tunnel:\(hostID.uuidString):12000")
            #expect(settings.destinationID != expected)
        }
    }

    @Test func tunnelRemoteHostValidatesNormalizesAndScopesConsent() throws {
        try withDefaults { defaults in
            let hostID = UUID()
            let settings = CoordinatorSettings(defaults: defaults, secrets: InMemorySecretStore())
            settings.endpointMode = .studioTunnel
            settings.tunnelHostID = hostID
            settings.tunnelRemotePort = 11234

            let localhostDest = try #require(settings.destinationID)
            #expect(localhostDest == "studio-tunnel:\(hostID.uuidString):11234")
            settings.recordConsent(for: localhostDest)
            #expect(settings.hasConsent(for: localhostDest))

            settings.tunnelRemoteHost = "  Studio1.Local  "
            #expect(settings.tunnelRemoteHost == "studio1.local")
            #expect(settings.normalizedTunnelRemoteHost == "studio1.local")
            let pivotDest = try #require(settings.destinationID)
            #expect(pivotDest == "studio-tunnel:\(hostID.uuidString):studio1.local:11234")
            #expect(!settings.hasConsent(for: pivotDest))

            settings.tunnelRemoteHost = "[fd7a:115c:a1e0::1]"
            #expect(settings.normalizedTunnelRemoteHost == "fd7a:115c:a1e0::1")

            for invalid in [
                "http://studio1.local", "studio1.local:11234", "studio1.local/v1",
                "studio 1", "-studio1.local", "studio1..local",
            ] {
                settings.tunnelRemoteHost = invalid
                #expect(settings.normalizedTunnelRemoteHost == nil)
                #expect(settings.destinationID == nil)
            }

            settings.tunnelRemoteHost = "   "
            #expect(settings.tunnelRemoteHost == "localhost")
            #expect(settings.destinationID == localhostDest)
        }
    }

    @Test func directURLNormalizesAndKeepsKeysScopedToTheURL() throws {
        try withDefaults { defaults in
            let secrets = InMemorySecretStore()
            let settings = CoordinatorSettings(defaults: defaults, secrets: secrets)
            settings.endpointMode = .directHTTPS

            settings.directBaseURL = "https://a.example.com/v1/"
            let destinationA = try #require(settings.destinationID)
            #expect(destinationA == "https://a.example.com/v1")
            #expect(settings.normalizedDirectBaseURL?.absoluteString == "https://a.example.com/v1")

            try settings.setAPIKey("sk-a", for: destinationA)
            #expect(settings.apiKey(for: destinationA) == "sk-a")
            let accountA = VoiceInputEndpoint.custom(
                baseURL: try #require(settings.normalizedDirectBaseURL), model: ""
            ).keyAccount
            #expect(try secrets.read(account: accountA) == Data("sk-a".utf8))

            settings.directBaseURL = "https://b.example.com/v1"
            let destinationB = try #require(settings.destinationID)
            #expect(destinationB == "https://b.example.com/v1")
            #expect(settings.apiKey(for: destinationA) == nil)
            #expect(try secrets.read(account: accountA) == nil)

            try settings.setAPIKey("sk-b", for: destinationB)
            #expect(settings.apiKey(for: destinationB) == "sk-b")
            settings.directBaseURL = "https://a.example.com/v1"
            #expect(settings.apiKey(for: destinationB) == nil)
            #expect(settings.apiKey(for: destinationA) == nil)

            settings.directBaseURL = "http://a.example.com/v1"
            #expect(settings.destinationID == nil)
            #expect(settings.normalizedDirectBaseURL == nil)
        }
    }

    @Test func directURLRejectsUnsafeShapes() throws {
        try withDefaults { defaults in
            let settings = CoordinatorSettings(defaults: defaults, secrets: InMemorySecretStore())
            settings.directBaseURL = "http://api.example.com/v1"
            #expect(settings.normalizedDirectBaseURL == nil)
            #expect(settings.destinationID == nil)
            settings.directBaseURL = "https://user:pass@api.example.com/v1"
            #expect(settings.normalizedDirectBaseURL == nil)
            settings.directBaseURL = "https://api.example.com/v1?key=abc"
            #expect(settings.normalizedDirectBaseURL == nil)
            settings.directBaseURL = "https://api.example.com/v1#top"
            #expect(settings.normalizedDirectBaseURL == nil)
            settings.directBaseURL = "https://api.example.com/v1/audio/transcriptions"
            #expect(settings.directBaseURL == "https://api.example.com/v1")
        }
    }

    @Test func apiKeysAreValidatedTrimmedAndRemovable() throws {
        try withDefaults { defaults in
            let secrets = InMemorySecretStore()
            let settings = CoordinatorSettings(defaults: defaults, secrets: secrets)
            settings.tunnelHostID = UUID()
            let destination = try #require(settings.destinationID)

            #expect(throws: CoordinatorSettings.SettingsError.invalidAPIKey) {
                try settings.setAPIKey("bad key", for: destination)
            }
            #expect(throws: CoordinatorSettings.SettingsError.invalidAPIKey) {
                try settings.setAPIKey("bad\r\nkey", for: destination)
            }
            #expect(throws: CoordinatorSettings.SettingsError.invalidAPIKey) {
                try settings.setAPIKey("   ", for: destination)
            }
            #expect(throws: CoordinatorSettings.SettingsError.invalidDestination) {
                try settings.setAPIKey("sk-ok", for: "not-a-destination")
            }

            try settings.setAPIKey("  sk-tunnel  \n", for: destination)
            #expect(settings.apiKey(for: destination) == "sk-tunnel")
            #expect(try secrets.read(account: destination) == Data("sk-tunnel".utf8))

            try settings.removeAPIKey(for: destination)
            #expect(settings.apiKey(for: destination) == nil)
            #expect(settings.hasKey(for: destination) == false)
        }
    }

    @Test func consentsAreTrackedPerDestinationAndPersist() throws {
        try withDefaults { defaults in
            let secrets = InMemorySecretStore()
            let settings = CoordinatorSettings(defaults: defaults, secrets: secrets)
            settings.endpointMode = .directHTTPS
            settings.directBaseURL = "https://API.Example.com/v1/"
            let destination = try #require(settings.destinationID)

            #expect(!settings.hasConsent(for: destination))
            settings.recordConsent(for: "https://API.Example.com/v1")
            #expect(settings.hasConsent(for: destination))
            #expect(settings.hasConsent(for: "https://api.example.com/v1/"))

            let reopened = CoordinatorSettings(defaults: defaults, secrets: secrets)
            #expect(reopened.hasConsent(for: destination))

            reopened.revokeConsent(for: destination)
            #expect(!reopened.hasConsent(for: destination))
            let afterRevoke = CoordinatorSettings(defaults: defaults, secrets: secrets)
            #expect(!afterRevoke.hasConsent(for: destination))
        }
    }

    @Test func studioEndpointResolvesOnlyForConsentedDestinations() throws {
        try withDefaults { defaults in
            let secrets = InMemorySecretStore()
            let settings = CoordinatorSettings(defaults: defaults, secrets: secrets)
            let tunnelBaseURL = try #require(URL(string: "http://localhost:4321"))

            settings.endpointMode = .studioTunnel
            #expect(settings.studioAPIEndpoint(tunnelBaseURL: tunnelBaseURL, tunnelToken: "t") == nil)
            settings.tunnelHostID = UUID()
            #expect(settings.studioAPIEndpoint(tunnelBaseURL: tunnelBaseURL, tunnelToken: "t") == nil)
            let tunnelDestination = try #require(settings.destinationID)
            settings.recordConsent(for: tunnelDestination)
            let tunnelEndpoint = try #require(
                settings.studioAPIEndpoint(tunnelBaseURL: tunnelBaseURL, tunnelToken: "t"))
            #expect(tunnelEndpoint.baseURL == tunnelBaseURL)
            #expect(tunnelEndpoint.authentication == .tunnelToken("t"))

            settings.endpointMode = .directHTTPS
            settings.directBaseURL = "https://api.example.com/v1"
            let directDestination = try #require(settings.destinationID)
            #expect(settings.studioAPIEndpoint(tunnelBaseURL: tunnelBaseURL, tunnelToken: "t") == nil)
            try settings.setAPIKey("sk-direct", for: directDestination)
            #expect(settings.studioAPIEndpoint(tunnelBaseURL: tunnelBaseURL, tunnelToken: "t") == nil)
            settings.recordConsent(for: directDestination)
            let directEndpoint = try #require(
                settings.studioAPIEndpoint(tunnelBaseURL: tunnelBaseURL, tunnelToken: "t"))
            #expect(directEndpoint.baseURL.absoluteString == "https://api.example.com/v1")
            #expect(directEndpoint.authentication == .bearerToken("sk-direct"))
            settings.revokeConsent(for: directDestination)
            #expect(settings.studioAPIEndpoint(tunnelBaseURL: tunnelBaseURL, tunnelToken: "t") == nil)
        }
    }

    @Test func nonFiniteAndNegativeSpeedAndSilenceAreSanitized() throws {
        try withDefaults { defaults in
            let settings = CoordinatorSettings(defaults: defaults, secrets: InMemorySecretStore())
            settings.ttsSpeed = .nan
            #expect(settings.ttsSpeed == CoordinatorSettingsSnapshot.default.ttsSpeed)
            settings.ttsSpeed = .infinity
            #expect(settings.ttsSpeed == CoordinatorSettingsSnapshot.default.ttsSpeed)
            settings.ttsSpeed = -2
            #expect(settings.ttsSpeed == 0.25)
            settings.ttsSpeed = 99
            #expect(settings.ttsSpeed == 4.0)

            settings.vadSilenceSeconds = -.infinity
            #expect(
                settings.vadSilenceSeconds
                    == CoordinatorSettingsSnapshot.default.vadSilenceSeconds)
            settings.vadSilenceSeconds = -5
            #expect(settings.vadSilenceSeconds == 0.1)
            settings.vadSilenceSeconds = 99
            #expect(settings.vadSilenceSeconds == 10.0)

            defaults.set(Double.nan, forKey: "coordinator-tts-speed")
            defaults.set(-5.0, forKey: "coordinator-vad-silence-seconds")
            let reopened = CoordinatorSettings(defaults: defaults, secrets: InMemorySecretStore())
            #expect(reopened.ttsSpeed == CoordinatorSettingsSnapshot.default.ttsSpeed)
            #expect(reopened.vadSilenceSeconds == 0.1)
        }
    }
}

// MARK: - Relay harness and fakes

private enum RawSocketError: Error, Equatable {
    case closed
    case timedOut
    case tooLarge
    case failed(Int32)
}

private enum RelayTestError: Error {
    case noPort
}

private enum FakeUpstreamError: Error {
    case closed
}

private final class RawTCPClient: @unchecked Sendable {
    private var fd: Int32

    private init(fd: Int32) {
        self.fd = fd
    }

    static func connect(port: UInt16) throws -> RawTCPClient {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw RawSocketError.failed(errno) }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval()
        timeout.tv_sec = 5
        timeout.tv_usec = 0
        _ = setsockopt(
            fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(
            fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        let converted = withUnsafeMutablePointer(to: &address.sin_addr) { pointer in
            inet_pton(AF_INET, "127.0.0.1", UnsafeMutableRawPointer(pointer))
        }
        guard converted == 1 else {
            Darwin.close(fd)
            throw RawSocketError.failed(errno)
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                Darwin.connect(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            let code = errno
            Darwin.close(fd)
            throw RawSocketError.failed(code)
        }
        return RawTCPClient(fd: fd)
    }

    func send(_ data: Data) throws {
        guard fd >= 0 else { throw RawSocketError.closed }
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return }
            var sent = 0
            while sent < rawBuffer.count {
                let count = Darwin.send(fd, base + sent, rawBuffer.count - sent, 0)
                if count > 0 {
                    sent += count
                } else if count < 0 && errno == EINTR {
                    continue
                } else if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    throw RawSocketError.timedOut
                } else {
                    throw RawSocketError.failed(errno)
                }
            }
        }
    }

    func send(_ string: String) throws {
        try send(Data(string.utf8))
    }

    func shutdownWrite() throws {
        guard fd >= 0 else { return }
        guard Darwin.shutdown(fd, SHUT_WR) == 0 else {
            throw RawSocketError.failed(errno)
        }
    }

    func readSome(maxBytes: Int = 64 * 1024) throws -> Data? {
        guard fd >= 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: maxBytes)
        while true {
            let count = buffer.withUnsafeMutableBytes { raw in
                Darwin.recv(fd, raw.baseAddress, maxBytes, 0)
            }
            if count > 0 { return Data(buffer[0..<count]) }
            if count == 0 { return nil }
            if errno == EINTR { continue }
            if errno == EAGAIN || errno == EWOULDBLOCK { throw RawSocketError.timedOut }
            if errno == ECONNRESET { return nil }
            throw RawSocketError.failed(errno)
        }
    }

    func readUntil(_ marker: Data, maxBytes: Int = 1_048_576) throws -> Data {
        var accumulated = Data()
        while true {
            if accumulated.range(of: marker) != nil { return accumulated }
            if accumulated.count > maxBytes { throw RawSocketError.tooLarge }
            guard let chunk = try readSome() else { return accumulated }
            accumulated.append(chunk)
        }
    }

    func readToEOF(maxBytes: Int = 8 * 1024 * 1024) throws -> Data {
        var accumulated = Data()
        while true {
            guard let chunk = try readSome() else { return accumulated }
            accumulated.append(chunk)
            if accumulated.count > maxBytes { throw RawSocketError.tooLarge }
        }
    }

    func close() {
        guard fd >= 0 else { return }
        Darwin.close(fd)
        fd = -1
    }

    deinit {
        if fd >= 0 {
            Darwin.close(fd)
        }
    }
}

private final class FakeUpstream: PortPreviewStream, @unchecked Sendable {
    private struct State {
        var responseChunks: [Data] = []
        var readContinuation: CheckedContinuation<Data?, Never>?
        var responseFinished = false
        var closed = false
        var writes: [Data] = []
        var closeCount = 0
    }

    private let state = Mutex(State())

    func read() async throws -> Data? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
            let immediate: Data?? = state.withLock { state in
                if !state.responseChunks.isEmpty {
                    return .some(state.responseChunks.removeFirst())
                }
                if state.closed || state.responseFinished {
                    return .some(nil)
                }
                state.readContinuation = continuation
                return nil
            }
            if let value = immediate {
                continuation.resume(returning: value)
            }
        }
    }

    func write(_ data: Data) async throws {
        let isClosed = state.withLock { state -> Bool in
            if state.closed { return true }
            state.writes.append(data)
            return false
        }
        if isClosed { throw FakeUpstreamError.closed }
    }

    func close() async {
        let waiter = state.withLock { state -> CheckedContinuation<Data?, Never>? in
            state.closeCount += 1
            state.closed = true
            let continuation = state.readContinuation
            state.readContinuation = nil
            return continuation
        }
        waiter?.resume(returning: nil)
    }

    func enqueueResponse(_ data: Data) {
        let waiter = state.withLock { state -> CheckedContinuation<Data?, Never>? in
            if let continuation = state.readContinuation {
                state.readContinuation = nil
                return continuation
            }
            state.responseChunks.append(data)
            return nil
        }
        waiter?.resume(returning: data)
    }

    func finishResponses() {
        let waiter = state.withLock { state -> CheckedContinuation<Data?, Never>? in
            state.responseFinished = true
            let continuation = state.readContinuation
            state.readContinuation = nil
            return continuation
        }
        waiter?.resume(returning: nil)
    }

    func writtenBytes() -> Data {
        state.withLock { state in
            var data = Data()
            for chunk in state.writes { data.append(chunk) }
            return data
        }
    }

    func closeCount() -> Int {
        state.withLock { $0.closeCount }
    }
}

private final class FakeDialer: LoopbackUpstreamDialer, @unchecked Sendable {
    private struct State {
        var streams: [FakeUpstream] = []
        var hosts: [String] = []
        var ports: [UInt16] = []
    }

    private let state = Mutex(State())

    func enqueue(_ stream: FakeUpstream) {
        state.withLock { $0.streams.append(stream) }
    }

    func openStream(port: UInt16) async throws -> any PortPreviewStream {
        try await openStream(host: "localhost", port: port)
    }

    func openStream(host: String, port: UInt16) async throws -> any PortPreviewStream {
        let outcome = state.withLock { state -> Result<FakeUpstream, FakeUpstreamError> in
            state.hosts.append(host)
            state.ports.append(port)
            guard !state.streams.isEmpty else { return .failure(.closed) }
            return .success(state.streams.removeFirst())
        }
        switch outcome {
        case .success(let stream):
            return stream
        case .failure(let error):
            throw error
        }
    }

    func dialedHosts() -> [String] {
        state.withLock { $0.hosts }
    }

    func dialedPorts() -> [UInt16] {
        state.withLock { $0.ports }
    }

    func dialCount() -> Int {
        state.withLock { $0.ports.count }
    }
}

private struct RelayHarness: Sendable {
    let relay: AuthenticatedLoopbackRelay
    let dialer: FakeDialer
    let url: URL
    let port: UInt16
    let token: String
}

private func startRelay(
    token: String = "test-tunnel-token",
    remoteHost: String = "localhost",
    remotePort: UInt16 = 11234,
    headTimeout: Duration = AuthenticatedLoopbackRelay.headReadTimeout
) async throws -> RelayHarness {
    let dialer = FakeDialer()
    let relay = try AuthenticatedLoopbackRelay(
        dialer: dialer, remoteHost: remoteHost, remotePort: remotePort,
        token: token, headTimeout: headTimeout)
    let url = try await relay.start()
    guard let portInt = url.port, let port = UInt16(exactly: portInt) else {
        throw RelayTestError.noPort
    }
    return RelayHarness(relay: relay, dialer: dialer, url: url, port: port, token: token)
}

private func withRelay(
    token: String = "test-tunnel-token",
    remoteHost: String = "localhost",
    remotePort: UInt16 = 11234,
    headTimeout: Duration = AuthenticatedLoopbackRelay.headReadTimeout,
    _ body: (RelayHarness) async throws -> Void
) async throws {
    let harness = try await startRelay(
        token: token, remoteHost: remoteHost, remotePort: remotePort, headTimeout: headTimeout)
    do {
        try await body(harness)
    } catch {
        await harness.relay.stop()
        throw error
    }
    await harness.relay.stop()
}

private func requestHead(
    method: String = "GET",
    target: String = "/v1/models",
    version: String = "HTTP/1.1",
    host: String,
    token: String? = "test-tunnel-token",
    headers: [String] = []
) -> Data {
    var lines = ["\(method) \(target) \(version)", "Host: \(host)"]
    if let token {
        lines.append("X-Heeler-Tunnel-Token: \(token)")
    }
    lines.append(contentsOf: headers)
    return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
}

private func rawRoundTrip(port: UInt16, request: Data) async throws -> Data {
    try await Task.detached {
        let client = try RawTCPClient.connect(port: port)
        defer { client.close() }
        try client.send(request)
        return try client.readToEOF()
    }.value
}

private func firstLine(_ data: Data) -> String {
    String(decoding: data, as: UTF8.self).components(separatedBy: "\r\n").first ?? ""
}

private func containsIgnoringCase(_ haystack: Data, _ needle: String) -> Bool {
    String(decoding: haystack, as: UTF8.self).lowercased().contains(needle.lowercased())
}

private func eventually(
    timeout: Duration = .seconds(3),
    _ condition: @escaping @Sendable () -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

private let okResponse = Data(
    "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\nhello".utf8)

// MARK: - Relay

extension CoordinatorTransportTests {
    @Test func tokensAreRandomHexAndComparedInConstantTime() {
        let first = AuthenticatedLoopbackRelay.makeToken()
        let second = AuthenticatedLoopbackRelay.makeToken()
        #expect(first.count == 64)
        #expect(first.allSatisfy { $0.isHexDigit && !$0.isUppercase })
        #expect(first != second)
        #expect(AuthenticatedLoopbackRelay.constantTimeEquals(first, first))
        #expect(!AuthenticatedLoopbackRelay.constantTimeEquals(first, second))
        #expect(!AuthenticatedLoopbackRelay.constantTimeEquals("abc", "abcd"))
    }

    @Test func relayRefusesPrivilegedRemotePorts() throws {
        #expect(throws: AuthenticatedLoopbackRelay.RelayError.invalidPort(80)) {
            _ = try AuthenticatedLoopbackRelay(dialer: FakeDialer(), remotePort: 80, token: "token")
        }
        #expect(throws: AuthenticatedLoopbackRelay.RelayError.invalidPort(1023)) {
            _ = try AuthenticatedLoopbackRelay(dialer: FakeDialer(), remotePort: 1023, token: "token")
        }
        #expect(throws: Never.self) {
            _ = try AuthenticatedLoopbackRelay(dialer: FakeDialer(), remotePort: 1024, token: "token")
        }
        #expect(throws: AuthenticatedLoopbackRelay.RelayError.invalidHost("http://studio1.local")) {
            _ = try AuthenticatedLoopbackRelay(
                dialer: FakeDialer(), remoteHost: "http://studio1.local", remotePort: 11234, token: "token")
        }
    }

    @Test func relayPivotsToRemoteHostAndRewritesHostHeader() async throws {
        try await withRelay(remoteHost: "Studio1.Local", remotePort: 11234) { harness in
            #expect(harness.relay.remoteHost == "studio1.local")
            let upstream = FakeUpstream()
            upstream.enqueueResponse(Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok".utf8))
            upstream.finishResponses()
            harness.dialer.enqueue(upstream)
            let response = try await rawRoundTrip(
                port: harness.port,
                request: requestHead(host: "localhost:\(harness.port)", token: harness.token))
            #expect(firstLine(response) == "HTTP/1.1 200 OK")
            #expect(harness.dialer.dialedHosts() == ["studio1.local"])
            #expect(harness.dialer.dialedPorts() == [11234])
            let forwarded = try #require(String(data: upstream.writtenBytes(), encoding: .utf8))
            #expect(forwarded.contains("Host: studio1.local:11234\r\n"))
            #expect(!forwarded.contains("localhost:\(harness.port)"))
        }
    }

    @Test func startBindsEphemeralLoopbackPortAndUsesLocalhostURL() async throws {
        try await withRelay { harness in
            #expect(harness.url.scheme == "http")
            #expect(harness.url.host() == "localhost")
            #expect(harness.port != 11234)
            #expect(harness.port >= 1024)
            #expect(await harness.relay.baseURL == harness.url)
            #expect(await harness.relay.boundPort == harness.port)
            #expect(harness.relay.tunnelToken == harness.token)
            #expect(harness.relay.remotePort == 11234)
        }
    }

    @Test func missingDuplicateMismatchedAndCaseVariantTokensAreRejected() async throws {
        try await withRelay { harness in
            let host = "localhost:\(harness.port)"

            let missing = try await rawRoundTrip(
                port: harness.port, request: requestHead(host: host, token: nil))
            #expect(firstLine(missing).hasPrefix("HTTP/1.1 401"))

            let duplicate = try await rawRoundTrip(
                port: harness.port,
                request: requestHead(
                    host: host, token: harness.token,
                    headers: ["x-heeler-tunnel-token: \(harness.token)"]))
            #expect(firstLine(duplicate).hasPrefix("HTTP/1.1 400"))

            let mismatched = try await rawRoundTrip(
                port: harness.port, request: requestHead(host: host, token: "wrong-token"))
            #expect(firstLine(mismatched).hasPrefix("HTTP/1.1 401"))

            let caseVariant = try await rawRoundTrip(
                port: harness.port,
                request: requestHead(host: host, token: harness.token.uppercased()))
            #expect(firstLine(caseVariant).hasPrefix("HTTP/1.1 401"))

            #expect(harness.dialer.dialCount() == 0)
        }
    }

    @Test func tokenHeaderNameIsCaseInsensitiveAndHostIsChecked() async throws {
        try await withRelay { harness in
            let host = "localhost:\(harness.port)"
            let wrongHost = try await rawRoundTrip(
                port: harness.port,
                request: requestHead(host: "evil.example:\(harness.port)", token: harness.token))
            #expect(firstLine(wrongHost).hasPrefix("HTTP/1.1 403"))

            let otherPort = harness.port == 65535 ? harness.port - 1 : harness.port + 1
            let wrongPort = try await rawRoundTrip(
                port: harness.port,
                request: requestHead(host: "localhost:\(otherPort)", token: harness.token))
            #expect(firstLine(wrongPort).hasPrefix("HTTP/1.1 403"))

            let missingHost = Data(
                "GET /v1/models HTTP/1.1\r\nX-Heeler-Tunnel-Token: \(harness.token)\r\n\r\n".utf8)
            let noHostResponse = try await rawRoundTrip(port: harness.port, request: missingHost)
            #expect(firstLine(noHostResponse).hasPrefix("HTTP/1.1 403"))
            #expect(harness.dialer.dialCount() == 0)

            let upstream = FakeUpstream()
            harness.dialer.enqueue(upstream)
            upstream.enqueueResponse(okResponse)
            upstream.finishResponses()
            let lowerCaseTokenHeader = requestHead(
                host: "127.0.0.1:\(harness.port)", token: nil,
                headers: ["x-heeler-tunnel-token: \(harness.token)"])
            let accepted = try await rawRoundTrip(
                port: harness.port, request: lowerCaseTokenHeader)
            #expect(firstLine(accepted).hasPrefix("HTTP/1.1 200"))
            #expect(harness.dialer.dialCount() == 1)
            #expect(harness.dialer.dialedPorts() == [11234])
        }
    }

    @Test func connectNonOriginTargetAndH2CUpgradeAreRejected() async throws {
        try await withRelay { harness in
            let host = "localhost:\(harness.port)"
            let connect = try await rawRoundTrip(
                port: harness.port,
                request: requestHead(
                    method: "CONNECT", target: "example.com:443", host: host,
                    token: harness.token))
            #expect(firstLine(connect).hasPrefix("HTTP/1.1 405"))

            let absolute = try await rawRoundTrip(
                port: harness.port,
                request: requestHead(
                    target: "http://localhost:\(harness.port)/v1/models", host: host,
                    token: harness.token))
            #expect(firstLine(absolute).hasPrefix("HTTP/1.1 400"))

            let h2c = try await rawRoundTrip(
                port: harness.port,
                request: requestHead(
                    host: host, token: harness.token, headers: ["Upgrade: h2c"]))
            #expect(firstLine(h2c).hasPrefix("HTTP/1.1 400"))

            let h2cVariant = try await rawRoundTrip(
                port: harness.port,
                request: requestHead(
                    host: host, token: harness.token, headers: ["Upgrade: H2C"]))
            #expect(firstLine(h2cVariant).hasPrefix("HTTP/1.1 400"))
            #expect(harness.dialer.dialCount() == 0)
        }
    }

    @Test func oversizedRequestHeadInSingleWriteIsRejected() async throws {
        try await withRelay { harness in
            let host = "localhost:\(harness.port)"
            let big = String(repeating: "A", count: 20_000)
            let request = requestHead(
                host: host, token: harness.token, headers: ["X-Big: \(big)"])
            let response = try await rawRoundTrip(port: harness.port, request: request)
            #expect(firstLine(response).hasPrefix("HTTP/1.1 431"))
            #expect(harness.dialer.dialCount() == 0)
        }
    }

    @Test func smallHeadWithLargeBodyInSingleWriteIsAccepted() async throws {
        try await withRelay { harness in
            let upstream = FakeUpstream()
            harness.dialer.enqueue(upstream)
            let body = Data(repeating: 0x41, count: 20_000)
            let head = requestHead(
                method: "POST", target: "/upload", host: "localhost:\(harness.port)",
                token: harness.token, headers: ["Content-Length: \(body.count)"])
            let task = Task.detached {
                () throws -> Data in
                let client = try RawTCPClient.connect(port: harness.port)
                defer { client.close() }
                try client.send(head + body)
                return try client.readToEOF()
            }
            let sawBody = await eventually(timeout: .seconds(5)) {
                let written = upstream.writtenBytes()
                return written.count > body.count
                    && Data(written.suffix(body.count)) == body
            }
            #expect(sawBody)
            upstream.enqueueResponse(okResponse)
            upstream.finishResponses()
            let response = try await task.value
            #expect(firstLine(response).hasPrefix("HTTP/1.1 200"))
            #expect(harness.dialer.dialCount() == 1)
        }
    }

    @Test func oversizedResponseHeadIsRejectedWith502() async throws {
        try await withRelay { harness in
            let upstream = FakeUpstream()
            harness.dialer.enqueue(upstream)
            let big = String(repeating: "A", count: 40_000)
            upstream.enqueueResponse(
                Data("HTTP/1.1 200 OK\r\nX-Big: \(big)\r\n\r\nhello".utf8))
            upstream.finishResponses()
            let response = try await rawRoundTrip(
                port: harness.port,
                request: requestHead(
                    host: "localhost:\(harness.port)", token: harness.token))
            #expect(firstLine(response).hasPrefix("HTTP/1.1 502"))
            #expect(!String(decoding: response, as: UTF8.self).contains("hello"))
        }
    }

    @Test func headReadTimeoutClosesSilentConnection() async throws {
        try await withRelay(headTimeout: .milliseconds(150)) { harness in
            let task = Task.detached {
                () throws -> Data in
                let client = try RawTCPClient.connect(port: harness.port)
                defer { client.close() }
                try client.send(
                    "GET /v1/models HTTP/1.1\r\nHost: localhost:\(harness.port)\r\n")
                return try client.readToEOF()
            }
            let response = try await task.value
            #expect(response.isEmpty)
            #expect(harness.dialer.dialCount() == 0)
        }
    }

    @Test func rejectsSmugglingTransferEncodingsAndMalformedChunkedBodies() async throws {
        try await withRelay { harness in
            let host = "localhost:\(harness.port)"
            let invalidHeads = [
                requestHead(
                    method: "POST", target: "/x", host: host, token: harness.token,
                    headers: ["Transfer-Encoding: chunked", "Content-Length: 5"]),
                requestHead(
                    method: "POST", target: "/x", host: host, token: harness.token,
                    headers: ["Transfer-Encoding: , chunked, "]),
                requestHead(
                    method: "POST", target: "/x", host: host, token: harness.token,
                    headers: ["Transfer-Encoding:", "Transfer-Encoding: chunked"]),
                requestHead(
                    method: "POST", target: "/x", version: "HTTP/1.0", host: host,
                    token: harness.token, headers: ["Transfer-Encoding: chunked"]),
                requestHead(
                    method: "POST", target: "/x", host: host, token: harness.token,
                    headers: ["Transfer-Encoding: chunked, gzip"]),
            ]
            for head in invalidHeads {
                let response = try await rawRoundTrip(port: harness.port, request: head)
                #expect(firstLine(response).hasPrefix("HTTP/1.1 400"))
            }
            #expect(harness.dialer.dialCount() == 0)

            let chunkedHead = requestHead(
                method: "POST", target: "/x", host: host, token: harness.token,
                headers: ["Transfer-Encoding: chunked"])
            let badBodies: [(String, String)] = [
                ("5;x=\nSMUGGLED\r\nhello\r\n0\r\n\r\n", "SMUGGLED"),
                ("0\r\nX-A: 1\n\nGET /smuggled HTTP/1.1\r\nHost: localhost\r\n\r\n\r\n", "GET /smuggled"),
                ("5\r\nhello\r\n0\r\n\r\nDELETE /v1/second HTTP/1.1\r\nHost: localhost\r\n\r\n", "DELETE"),
            ]
            for (body, forbidden) in badBodies {
                let upstream = FakeUpstream()
                harness.dialer.enqueue(upstream)
                let response = try await rawRoundTrip(
                    port: harness.port, request: chunkedHead + Data(body.utf8))
                #expect(!firstLine(response).hasPrefix("HTTP/1.1 200"))
                let written = String(decoding: upstream.writtenBytes(), as: UTF8.self)
                #expect(!written.contains(forbidden))
            }
        }
    }

    @Test func responseHeaderInjectionAndSwitchingProtocolsAreRejected() async throws {
        try await withRelay { harness in
            let responses = [
                "HTTP/1.1 200 OK\r\nX-Pad\nConnection: keep-alive\r\n\r\nhello",
                "HTTP/1.1 200 OK\r\nConnection : keep-alive\r\n\r\nhello",
                "HTTP/1.1 101 Switching Protocols\r\nUpgrade: h2c\r\n\r\nhello",
            ]
            for responseText in responses {
                let upstream = FakeUpstream()
                harness.dialer.enqueue(upstream)
                upstream.enqueueResponse(Data(responseText.utf8))
                upstream.finishResponses()
                let response = try await rawRoundTrip(
                    port: harness.port,
                    request: requestHead(
                        host: "localhost:\(harness.port)", token: harness.token))
                let text = String(decoding: response, as: UTF8.self)
                #expect(text.hasPrefix("HTTP/1.1 502"))
                #expect(!text.lowercased().contains("keep-alive"))
                #expect(!text.contains("101"))
            }
        }
    }

    @Test func interimResponseFloodIsRejected() async throws {
        try await withRelay { harness in
            let upstream = FakeUpstream()
            harness.dialer.enqueue(upstream)
            var flood = Data()
            for _ in 0..<9 {
                flood.append(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))
            }
            flood.append(Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok".utf8))
            upstream.enqueueResponse(flood)
            upstream.finishResponses()
            let response = try await rawRoundTrip(
                port: harness.port,
                request: requestHead(
                    host: "localhost:\(harness.port)", token: harness.token))
            let text = String(decoding: response, as: UTF8.self)
            #expect(text.hasPrefix("HTTP/1.1 100"))
            #expect(text.contains("HTTP/1.1 502 Bad Gateway"))
            #expect(!text.contains("200 OK"))
        }
    }

    @Test func concurrentStartDuringListenAgainUsesTheRelistenedURL() async throws {
        try await withRelay { harness in
            let relisten = Task { await harness.relay.listenAgain() }
            let url = try await harness.relay.start()
            await relisten.value
            #expect(url == harness.url)
            #expect(await harness.relay.baseURL == harness.url)
            let upstream = FakeUpstream()
            harness.dialer.enqueue(upstream)
            upstream.enqueueResponse(okResponse)
            upstream.finishResponses()
            let response = try await rawRoundTrip(
                port: harness.port,
                request: requestHead(
                    host: "localhost:\(harness.port)", token: harness.token))
            #expect(firstLine(response).hasPrefix("HTTP/1.1 200"))
        }
    }

    @Test func stripsTokenAndHopByHopHeadersOnRequestAndResponse() async throws {
        try await withRelay { harness in
            let upstream = FakeUpstream()
            harness.dialer.enqueue(upstream)
            let upstreamResponse =
                "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nConnection: keep-alive\r\n"
                + "Keep-Alive: timeout=5\r\nProxy-Connection: keep-alive\r\nTE: trailers\r\n\r\nhello"
            upstream.enqueueResponse(Data(upstreamResponse.utf8))
            upstream.finishResponses()

            let request = requestHead(
                host: "localhost:\(harness.port)", token: nil,
                headers: [
                    "x-heeler-tunnel-token: \(harness.token)",
                    "Connection: keep-alive",
                    "Proxy-Connection: keep-alive",
                    "Upgrade: websocket",
                    "Keep-Alive: timeout=5",
                    "TE: trailers",
                    "X-Custom: hello",
                ])
            let response = try await rawRoundTrip(port: harness.port, request: request)
            #expect(firstLine(response).hasPrefix("HTTP/1.1 200"))
            let responseText = String(decoding: response, as: UTF8.self)
            #expect(responseText.contains("hello"))
            #expect(containsIgnoringCase(response, "connection: close"))
            #expect(!containsIgnoringCase(response, "keep-alive"))
            #expect(!containsIgnoringCase(response, "proxy-connection"))
            #expect(!containsIgnoringCase(response, "te: trailers"))

            let forwarded = String(decoding: upstream.writtenBytes(), as: UTF8.self)
            #expect(forwarded.hasPrefix("GET /v1/models HTTP/1.1\r\n"))
            #expect(forwarded.contains("Host: localhost:\(harness.port)\r\n"))
            #expect(forwarded.contains("X-Custom: hello\r\n"))
            #expect(forwarded.contains("Connection: close\r\n"))
            #expect(!forwarded.lowercased().contains("x-heeler-tunnel-token"))
            #expect(!forwarded.contains(harness.token))
            #expect(!forwarded.lowercased().contains("proxy-connection"))
            #expect(!forwarded.lowercased().contains("upgrade"))
            #expect(!forwarded.lowercased().contains("keep-alive"))
            #expect(!forwarded.lowercased().contains("te:"))
        }
    }

    @Test func secondRequestOnTheSameConnectionIsRefused() async throws {
        try await withRelay { harness in
            let host = "localhost:\(harness.port)"
            let first = requestHead(host: host, token: harness.token)
            let second = requestHead(host: host, token: harness.token)
            let pipelined = try await rawRoundTrip(port: harness.port, request: first + second)
            #expect(firstLine(pipelined).hasPrefix("HTTP/1.1 400"))
            #expect(harness.dialer.dialCount() == 0)

            let upstream = FakeUpstream()
            harness.dialer.enqueue(upstream)
            upstream.enqueueResponse(okResponse)
            upstream.finishResponses()
            let outcome = try await Task.detached {
                () -> (first: Data, secondAttempt: Data) in
                let client = try RawTCPClient.connect(port: harness.port)
                defer { client.close() }
                try client.send(first)
                let firstResponse = try client.readToEOF()
                var secondAttempt = Data()
                do {
                    try client.send(second)
                    if let chunk = try client.readSome() {
                        secondAttempt.append(chunk)
                    }
                } catch {
                    // Sending on a socket the relay closed is also a refusal.
                }
                return (firstResponse, secondAttempt)
            }.value
            #expect(firstLine(outcome.first).hasPrefix("HTTP/1.1 200"))
            #expect(containsIgnoringCase(outcome.first, "connection: close"))
            #expect(outcome.secondAttempt.isEmpty)
            #expect(harness.dialer.dialCount() == 1)
        }
    }

    @Test func streamsLargeMultipartUploadBodiesWithoutCappingThem() async throws {
        try await withRelay { harness in
            let upstream = FakeUpstream()
            harness.dialer.enqueue(upstream)
            let audio = Data(repeating: 0x5A, count: 4 * 1024 * 1024)
            let boundary = "heeler-test-boundary"
            let body = StudioAPIClient.multipartBody(
                boundary: boundary, model: "asr-model", prompt: "Vocabulary", audio: audio)
            let head = requestHead(
                method: "POST", target: "/v1/audio/transcriptions",
                host: "localhost:\(harness.port)", token: harness.token,
                headers: [
                    "Content-Type: multipart/form-data; boundary=\(boundary)",
                    "Content-Length: \(body.count)",
                ])
            let task = Task.detached {
                () throws -> Data in
                let client = try RawTCPClient.connect(port: harness.port)
                defer { client.close() }
                try client.send(head)
                try client.send(body)
                return try client.readToEOF()
            }
            let bodyComplete = await eventually(timeout: .seconds(10)) {
                let written = upstream.writtenBytes()
                return written.count > body.count && Data(written.suffix(body.count)) == body
            }
            #expect(bodyComplete)
            upstream.enqueueResponse(
                Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n{\"text\":\"ok\"}".utf8))
            upstream.finishResponses()
            let response = try await task.value
            #expect(firstLine(response).hasPrefix("HTTP/1.1 200"))
            #expect(String(decoding: response, as: UTF8.self).contains("\"text\":\"ok\""))
            let forwarded = String(decoding: upstream.writtenBytes(), as: UTF8.self)
            #expect(forwarded.contains("Content-Length: \(body.count)\r\n"))
            #expect(forwarded.contains("name=\"file\"; filename=\"voice.wav\""))
        }
    }

    @Test func forwardsChunkedRequestBodyAndChunkedResponse() async throws {
        try await withRelay { harness in
            let upstream = FakeUpstream()
            harness.dialer.enqueue(upstream)
            let host = "localhost:\(harness.port)"
            let chunkedBody = "5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n"
            let head = requestHead(
                method: "POST", target: "/v1/audio/transcriptions", host: host,
                token: harness.token,
                headers: ["Transfer-Encoding: chunked", "Content-Type: text/plain"])
            let task = Task.detached {
                () throws -> Data in
                let client = try RawTCPClient.connect(port: harness.port)
                defer { client.close() }
                try client.send(head)
                try client.send(chunkedBody)
                return try client.readToEOF()
            }
            let bodyComplete = await eventually {
                String(decoding: upstream.writtenBytes(), as: UTF8.self).contains("0\r\n\r\n")
            }
            #expect(bodyComplete)
            let chunkedResponse =
                "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"
                + "5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n"
            upstream.enqueueResponse(Data(chunkedResponse.utf8))
            upstream.finishResponses()
            let response = try await task.value
            let responseText = String(decoding: response, as: UTF8.self)
            #expect(responseText.hasPrefix("HTTP/1.1 200 OK\r\n"))
            #expect(responseText.contains("Transfer-Encoding: chunked\r\n"))
            #expect(responseText.contains("Connection: close\r\n"))
            #expect(responseText.contains("5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n"))
            let forwarded = String(decoding: upstream.writtenBytes(), as: UTF8.self)
            #expect(forwarded.contains("Transfer-Encoding: chunked\r\n"))
            #expect(forwarded.hasSuffix(chunkedBody))
        }
    }

    @Test func forwardsExpect100ContinueAndStreamsTheBodyAfterward() async throws {
        try await withRelay { harness in
            let upstream = FakeUpstream()
            harness.dialer.enqueue(upstream)
            upstream.enqueueResponse(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))
            let head = requestHead(
                method: "POST", target: "/v1/audio/transcriptions",
                host: "localhost:\(harness.port)", token: harness.token,
                headers: [
                    "Expect: 100-continue", "Content-Length: 5",
                    "Content-Type: application/octet-stream",
                ])
            let task = Task.detached {
                () throws -> (interim: Data, final: Data) in
                let client = try RawTCPClient.connect(port: harness.port)
                defer { client.close() }
                try client.send(head)
                let interim = try client.readUntil(Data("\r\n\r\n".utf8))
                try client.send(Data("hello".utf8))
                let final = try client.readToEOF()
                return (interim, final)
            }
            let sawBody = await eventually {
                upstream.writtenBytes().range(of: Data("hello".utf8)) != nil
            }
            #expect(sawBody)
            upstream.enqueueResponse(
                Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok".utf8))
            upstream.finishResponses()
            let result = try await task.value
            #expect(firstLine(result.interim).hasPrefix("HTTP/1.1 100"))
            #expect(firstLine(result.final).hasPrefix("HTTP/1.1 200"))
            #expect(String(decoding: result.final, as: UTF8.self).contains("ok"))
            let forwarded = String(decoding: upstream.writtenBytes(), as: UTF8.self)
            #expect(forwarded.contains("Expect: 100-continue\r\n"))
            #expect(forwarded.contains("Connection: close\r\n"))
            #expect(forwarded.hasSuffix("hello"))
        }
    }

    @Test func halfClosedClientKeepsResponseOpenUntilUpstreamEOF() async throws {
        try await withRelay { harness in
            let upstream = FakeUpstream()
            harness.dialer.enqueue(upstream)
            let host = "localhost:\(harness.port)"
            let head = requestHead(
                method: "POST", target: "/v1/chat/completions", host: host,
                token: harness.token,
                headers: ["Content-Length: 4", "Content-Type: application/json"])
            let task = Task.detached {
                () throws -> Data in
                let client = try RawTCPClient.connect(port: harness.port)
                defer { client.close() }
                try client.send(head)
                try client.send(Data("ping".utf8))
                try client.shutdownWrite()
                return try client.readToEOF()
            }
            let sawBody = await eventually {
                upstream.writtenBytes().range(of: Data("ping".utf8)) != nil
            }
            #expect(sawBody)
            #expect(upstream.closeCount() == 0)

            upstream.enqueueResponse(okResponse)
            upstream.finishResponses()
            let response = try await task.value
            #expect(firstLine(response).hasPrefix("HTTP/1.1 200"))
            #expect(String(decoding: response, as: UTF8.self).contains("hello"))
            let closed = await eventually { upstream.closeCount() >= 1 }
            #expect(closed)
        }
    }

    @Test func clientClosingBeforeBodyCompletesTearsDownUpstream() async throws {
        try await withRelay { harness in
            let upstream = FakeUpstream()
            harness.dialer.enqueue(upstream)
            let head = requestHead(
                method: "POST", target: "/v1/audio/transcriptions",
                host: "localhost:\(harness.port)", token: harness.token,
                headers: ["Content-Length: 100"])
            let task = Task.detached {
                let client = try RawTCPClient.connect(port: harness.port)
                defer { client.close() }
                try client.send(head)
                try client.send(Data("partial".utf8))
                try client.shutdownWrite()
            }
            try await task.value
            let closed = await eventually { upstream.closeCount() >= 1 }
            #expect(closed)
        }
    }

    @Test func stoppingTheRelayTearsDownAnInFlightUpstream() async throws {
        try await withRelay { harness in
            let upstream = FakeUpstream()
            harness.dialer.enqueue(upstream)
            let task = Task.detached {
                () throws -> Data in
                let client = try RawTCPClient.connect(port: harness.port)
                defer { client.close() }
                try client.send(
                    requestHead(host: "localhost:\(harness.port)", token: harness.token))
                return try client.readToEOF()
            }
            let dialed = await eventually { harness.dialer.dialCount() == 1 }
            #expect(dialed)
            await harness.relay.stop()
            let closed = await eventually { upstream.closeCount() >= 1 }
            #expect(closed)
            _ = try? await task.value
            #expect(await harness.relay.baseURL == nil)
        }
    }

    @Test func listenAgainKeepsServingOnTheBoundPort() async throws {
        try await withRelay { harness in
            let originalURL = harness.url
            await harness.relay.listenAgain()
            let updatedURL = await harness.relay.baseURL
            #expect(updatedURL == originalURL)
            #expect(await harness.relay.boundPort == harness.port)

            let upstream = FakeUpstream()
            harness.dialer.enqueue(upstream)
            upstream.enqueueResponse(okResponse)
            upstream.finishResponses()
            let response = try await rawRoundTrip(
                port: harness.port,
                request: requestHead(
                    host: "localhost:\(harness.port)", token: harness.token))
            #expect(firstLine(response).hasPrefix("HTTP/1.1 200"))
        }
    }

    @Test func capsConcurrentUnauthenticatedHandshakes() async throws {
        try await withRelay { harness in
            var idleClients: [RawTCPClient] = []
            for _ in 0..<8 {
                let client = try RawTCPClient.connect(port: harness.port)
                try client.send(
                    Data(
                        "GET /v1/models HTTP/1.1\r\nHost: localhost:\(harness.port)\r\n".utf8))
                idleClients.append(client)
            }
            try await Task.sleep(for: .milliseconds(300))

            let ninth = try RawTCPClient.connect(port: harness.port)
            try ninth.send(
                requestHead(host: "localhost:\(harness.port)", token: harness.token))
            let ninthResponse = try ninth.readToEOF()
            #expect(firstLine(ninthResponse).hasPrefix("HTTP/1.1 503"))
            ninth.close()

            idleClients[0].close()
            idleClients.removeFirst()
            try await Task.sleep(for: .milliseconds(300))

            let upstream = FakeUpstream()
            harness.dialer.enqueue(upstream)
            upstream.enqueueResponse(okResponse)
            upstream.finishResponses()
            let accepted = try await rawRoundTrip(
                port: harness.port,
                request: requestHead(
                    host: "localhost:\(harness.port)", token: harness.token))
            #expect(firstLine(accepted).hasPrefix("HTTP/1.1 200"))
            for client in idleClients { client.close() }
        }
    }
}

// MARK: - Studio API client fakes

private enum FakeTransportError: Error, Equatable, Sendable {
    case failed
    case timedOut

    var underlying: any Error {
        switch self {
        case .failed: self
        case .timedOut: URLError(.timedOut)
        }
    }
}

private final class FakeHTTPTransport: HTTPTransport, @unchecked Sendable {
    private struct PerformPlan: Sendable {
        let status: Int
        let headers: [String: String]
        let body: Data
        let failure: FakeTransportError?
    }

    private struct StreamPlan: Sendable {
        let status: Int
        let headers: [String: String]
        let chunks: [Data]
        let finish: Bool
        let failure: FakeTransportError?
    }

    private struct State {
        var requests: [URLRequest] = []
        var performPlans: [PerformPlan] = []
        var streamPlans: [StreamPlan] = []
        var cancelCount = 0
    }

    private let state = Mutex(State())

    func enqueuePerform(
        status: Int = 200,
        headers: [String: String] = [:],
        body: Data = Data(),
        failure: FakeTransportError? = nil
    ) {
        state.withLock {
            $0.performPlans.append(
                PerformPlan(status: status, headers: headers, body: body, failure: failure))
        }
    }

    func enqueueStream(
        status: Int = 200,
        headers: [String: String] = [:],
        chunks: [Data] = [],
        finish: Bool = true,
        failure: FakeTransportError? = nil
    ) {
        state.withLock {
            $0.streamPlans.append(
                StreamPlan(
                    status: status, headers: headers, chunks: chunks, finish: finish,
                    failure: failure))
        }
    }

    func requests() -> [URLRequest] {
        state.withLock { $0.requests }
    }

    func streamCancelCount() -> Int {
        state.withLock { $0.cancelCount }
    }

    func perform(_ request: URLRequest) async throws -> HTTPTransportResponse {
        let plan = state.withLock { state -> PerformPlan? in
            state.requests.append(request)
            return state.performPlans.isEmpty ? nil : state.performPlans.removeFirst()
        }
        guard let plan else { throw FakeTransportError.failed }
        if let failure = plan.failure { throw failure.underlying }
        guard let url = request.url,
            let response = HTTPURLResponse(
                url: url, statusCode: plan.status, httpVersion: "HTTP/1.1",
                headerFields: plan.headers)
        else { throw FakeTransportError.failed }
        return HTTPTransportResponse(data: plan.body, response: response)
    }

    func stream(_ request: URLRequest) async throws -> HTTPStreamingResponse {
        let plan = state.withLock { state -> StreamPlan? in
            state.requests.append(request)
            return state.streamPlans.isEmpty ? nil : state.streamPlans.removeFirst()
        }
        guard let plan else { throw FakeTransportError.failed }
        if let failure = plan.failure { throw failure.underlying }
        guard let url = request.url,
            let response = HTTPURLResponse(
                url: url, statusCode: plan.status, httpVersion: "HTTP/1.1",
                headerFields: plan.headers)
        else { throw FakeTransportError.failed }
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: Data.self)
        for chunk in plan.chunks {
            continuation.yield(chunk)
        }
        if plan.finish {
            continuation.finish()
        }
        let cancel: @Sendable () -> Void = { [weak self] in
            self?.state.withLock { $0.cancelCount += 1 }
            continuation.finish()
        }
        return HTTPStreamingResponse(response: response, chunks: stream, cancel: cancel)
    }
}

private final class BlockingPerformTransport: HTTPTransport, @unchecked Sendable {
    private let started = Mutex(false)

    func didStart() -> Bool {
        started.withLock { $0 }
    }

    func perform(_ request: URLRequest) async throws -> HTTPTransportResponse {
        started.withLock { $0 = true }
        try await Task.sleep(for: .seconds(10))
        throw FakeTransportError.timedOut
    }

    func stream(_ request: URLRequest) async throws -> HTTPStreamingResponse {
        throw FakeTransportError.failed
    }
}

private func sseEvent(_ object: Any) throws -> Data {
    let json = try JSONSerialization.data(withJSONObject: object, options: [])
    var event = Data("data: ".utf8)
    event.append(json)
    event.append(Data("\n\n".utf8))
    return event
}

private func sseText(_ content: String, finishReason: String? = nil) throws -> Data {
    var choice: [String: Any] = ["delta": ["content": content]]
    choice["finish_reason"] = finishReason ?? NSNull()
    return try sseEvent(["choices": [choice]])
}

private func sseToolCall(
    index: Int,
    id: String? = nil,
    name: String? = nil,
    arguments: String? = nil,
    finishReason: String? = nil
) throws -> Data {
    var function: [String: Any] = [:]
    if let name { function["name"] = name }
    if let arguments { function["arguments"] = arguments }
    var toolCall: [String: Any] = ["index": index]
    if let id {
        toolCall["id"] = id
        toolCall["type"] = "function"
    }
    if !function.isEmpty { toolCall["function"] = function }
    var choice: [String: Any] = ["delta": ["tool_calls": [toolCall]]]
    choice["finish_reason"] = finishReason ?? NSNull()
    return try sseEvent(["choices": [choice]])
}

private func sseFinish(_ reason: String) throws -> Data {
    try sseEvent(["choices": [["delta": [String: Any](), "finish_reason": reason]]])
}

private func sampleTool() -> StudioToolDefinition {
    StudioToolDefinition(
        name: "get_session_details",
        description: "Read session details",
        parametersSchemaJSON: Data(
            #"{"type":"object","properties":{"handle":{"type":"string"}}}"#.utf8))
}

private func chunked(_ data: Data, size: Int) -> [Data] {
    var chunks: [Data] = []
    var index = data.startIndex
    while index < data.endIndex {
        let end = data.index(index, offsetBy: size, limitedBy: data.endIndex) ?? data.endIndex
        chunks.append(Data(data[index..<end]))
        index = end
    }
    return chunks
}

private func testURL(_ string: String) throws -> URL {
    try #require(URL(string: string))
}

// MARK: - Studio API client

extension CoordinatorTransportTests {
    @Test func tunnelEndpointUsesLoopbackURLAndTunnelToken() async throws {
        let transport = FakeHTTPTransport()
        transport.enqueuePerform(
            headers: ["Content-Type": "application/json"],
            body: Data(
                #"{"data":[{"id":"chat-model","capabilities":["chat","vision"],"state":"ready","context_length":8192}]}"#
                    .utf8))
        let endpoint = StudioAPIEndpoint(
            tunnelBaseURL: try testURL("http://localhost:4321"), tunnelToken: "tunnel-token")
        let client = StudioAPIClient(endpoint: endpoint, http: transport)
        let models = try await client.listModels()
        #expect(
            models == [
                StudioModelInfo(
                    id: "chat-model", capabilities: ["chat", "vision"], state: "ready",
                    contextLength: 8192)
            ])
        let request = try #require(transport.requests().first)
        #expect(request.url?.absoluteString == "http://localhost:4321/v1/models")
        #expect(request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "X-Heeler-Tunnel-Token") == "tunnel-token")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
    }

    @Test func directEndpointUsesHTTPSAndBearerToken() async throws {
        let transport = FakeHTTPTransport()
        transport.enqueuePerform(
            headers: ["Content-Type": "application/json"],
            body: Data(#"{"data":[{"id":"direct-model"}]}"#.utf8))
        let endpoint = StudioAPIEndpoint(
            directBaseURL: try testURL("https://api.example.com/v1"), apiKey: "sk-direct")
        let client = StudioAPIClient(endpoint: endpoint, http: transport)
        let models = try await client.listModels()
        #expect(models == [StudioModelInfo(id: "direct-model")])
        let request = try #require(transport.requests().first)
        #expect(request.url?.absoluteString == "https://api.example.com/v1/models")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-direct")
        #expect(request.value(forHTTPHeaderField: "X-Heeler-Tunnel-Token") == nil)

        transport.enqueuePerform(
            headers: ["Content-Type": "application/json"],
            body: Data(#"{"data":[{"id":"root-model"}]}"#.utf8))
        let rootClient = StudioAPIClient(
            endpoint: StudioAPIEndpoint(
                directBaseURL: try testURL("https://api.example.com"), apiKey: "sk-direct"),
            http: transport)
        _ = try await rootClient.listModels()
        let rootRequest = try #require(transport.requests().last)
        #expect(rootRequest.url?.absoluteString == "https://api.example.com/v1/models")
    }

    @Test func directBasePathIsPreservedAndTunnelURLIsValidated() async throws {
        let transport = FakeHTTPTransport()
        transport.enqueuePerform(
            headers: ["Content-Type": "application/json"],
            body: Data(#"{"data":[{"id":"deep"}]}"#.utf8))
        let client = StudioAPIClient(
            endpoint: StudioAPIEndpoint(
                directBaseURL: try testURL("https://api.deepinfra.com/v1/openai"),
                apiKey: "sk-key"),
            http: transport)
        _ = try await client.listModels()
        let request = try #require(transport.requests().first)
        #expect(request.url?.absoluteString == "https://api.deepinfra.com/v1/openai/models")

        transport.enqueuePerform(
            headers: ["Content-Type": "application/json"], body: Data(#"{"data":[]}"#.utf8))
        let upper = StudioAPIClient(
            endpoint: StudioAPIEndpoint(
                tunnelBaseURL: try testURL("http://LOCALHOST:4321"), tunnelToken: "tok"),
            http: transport)
        _ = try await upper.listModels()
        let upperRequest = try #require(transport.requests().last)
        #expect(upperRequest.url?.host()?.lowercased() == "localhost")
        #expect(upperRequest.url?.absoluteString.hasSuffix("/v1/models") == true)

        for raw in [
            "http://user:pass@localhost:4321",
            "http://localhost:4321?leak=1",
            "http://localhost:4321#frag",
            "http://localhost:80",
            "http://localhost",
        ] {
            let invalid = StudioAPIClient(
                endpoint: StudioAPIEndpoint(tunnelBaseURL: try testURL(raw), tunnelToken: "tok"),
                http: FakeHTTPTransport())
            await #expect(throws: StudioAPIError.invalidBaseURL) {
                try await invalid.listModels()
            }
        }
    }

    @Test func endpointDescriptionsRedactCredentials() throws {
        let direct = StudioAPIEndpoint(
            directBaseURL: try testURL("https://api.example.com"), apiKey: "sk-redact-me")
        let tunnel = StudioAPIEndpoint(
            tunnelBaseURL: try testURL("http://localhost:4321"), tunnelToken: "tunnel-redact-me")
        for text in [
            String(describing: direct), String(reflecting: direct),
            String(describing: tunnel), String(reflecting: tunnel),
        ] {
            #expect(!text.contains("sk-redact-me"))
            #expect(!text.contains("tunnel-redact-me"))
        }
    }

    @Test func tunnelTransportBypassesSystemProxies() {
        #expect(URLSessionHTTPTransport(bypassSystemProxies: true).bypassesSystemProxies)
        #expect(!URLSessionHTTPTransport().bypassesSystemProxies)
        #expect(
            !URLSessionHTTPTransport(protocolClasses: [StudioRedirectProtocol.self])
                .bypassesSystemProxies)
    }

    @Test func endpointValidationRefusesInsecureOrMismatchedConfigurations() async throws {
        let tunnelOverHTTPS = StudioAPIClient(
            endpoint: StudioAPIEndpoint(
                tunnelBaseURL: try testURL("https://localhost:4321"), tunnelToken: "token"),
            http: FakeHTTPTransport())
        await #expect(throws: StudioAPIError.invalidBaseURL) {
            try await tunnelOverHTTPS.listModels()
        }
        let tunnelToRemoteHost = StudioAPIClient(
            endpoint: StudioAPIEndpoint(
                tunnelBaseURL: try testURL("http://example.com:4321"), tunnelToken: "token"),
            http: FakeHTTPTransport())
        await #expect(throws: StudioAPIError.invalidBaseURL) {
            try await tunnelToRemoteHost.listModels()
        }
        let directOverHTTP = StudioAPIClient(
            endpoint: StudioAPIEndpoint(
                directBaseURL: try testURL("http://api.example.com"), apiKey: "sk-key"),
            http: FakeHTTPTransport())
        await #expect(throws: StudioAPIError.invalidBaseURL) {
            try await directOverHTTP.listModels()
        }
        let directWithCredentials = StudioAPIClient(
            endpoint: StudioAPIEndpoint(
                directBaseURL: try testURL("https://user:pass@api.example.com"), apiKey: "sk-key"),
            http: FakeHTTPTransport())
        await #expect(throws: StudioAPIError.invalidBaseURL) {
            try await directWithCredentials.listModels()
        }
        let badKey = StudioAPIClient(
            endpoint: StudioAPIEndpoint(
                directBaseURL: try testURL("https://api.example.com"), apiKey: "bad\r\nkey"),
            http: FakeHTTPTransport())
        await #expect(throws: StudioAPIError.invalidCredential) {
            try await badKey.listModels()
        }
    }

    @Test func modelsDecodeAlternativeShapesAndRejectUnreadableBodies() async throws {
        let transport = FakeHTTPTransport()
        transport.enqueuePerform(
            headers: ["Content-Type": "application/json"],
            body: Data(#"{"models":[{"id":"a","context_window":4096}]}"#.utf8))
        let client = StudioAPIClient(
            endpoint: StudioAPIEndpoint(
                directBaseURL: try testURL("https://api.example.com/v1"), apiKey: "sk-key"),
            http: transport)
        #expect(
            try await client.listModels()
                == [StudioModelInfo(id: "a", capabilities: [], state: nil, contextLength: 4096)])

        transport.enqueuePerform(headers: ["Content-Type": "application/json"], body: Data("{}".utf8))
        await #expect(throws: StudioAPIError.invalidResponse) {
            try await client.listModels()
        }
        transport.enqueuePerform(headers: ["Content-Type": "application/json"], body: Data("not-json".utf8))
        await #expect(throws: StudioAPIError.invalidResponse) {
            try await client.listModels()
        }
        transport.enqueuePerform(
            headers: ["Content-Type": "application/json"], body: Data(#"{"data":[]}"#.utf8))
        #expect(try await client.listModels().isEmpty)
    }

    @Test func redirectsAndUnauthorizedStatusesMapToScrubbedErrors() async throws {
        let transport = FakeHTTPTransport()
        transport.enqueuePerform(
            status: 307, headers: ["Location": "https://other.example.com/v1/models"],
            body: Data("redirect-body".utf8))
        let client = StudioAPIClient(
            endpoint: StudioAPIEndpoint(
                directBaseURL: try testURL("https://api.example.com/v1"), apiKey: "sk-key"),
            http: transport)
        await #expect(throws: StudioAPIError.redirectRefused) {
            try await client.listModels()
        }
        transport.enqueuePerform(
            status: 401, headers: ["WWW-Authenticate": "Bearer sk-key"],
            body: Data("unauthorized-body".utf8))
        await #expect(throws: StudioAPIError.unauthorized) {
            try await client.listModels()
        }
        transport.enqueuePerform(status: 500, body: Data("server-body".utf8))
        await #expect(throws: StudioAPIError.httpStatus(500)) {
            try await client.listModels()
        }
    }

    @Test func errorDescriptionsNeverContainTokensHeadersOrRawBodies() async throws {
        let apiKey = "sk-secret-key-never-log"
        let tunnelToken = "tunnel-secret-never-log"
        let rawBody = "raw-response-body-never-log"
        let transport = FakeHTTPTransport()
        transport.enqueuePerform(
            status: 401, headers: ["Authorization": "Bearer \(apiKey)"],
            body: Data(rawBody.utf8))
        let direct = StudioAPIClient(
            endpoint: StudioAPIEndpoint(
                directBaseURL: try testURL("https://api.example.com/v1"), apiKey: apiKey),
            http: transport)
        do {
            _ = try await direct.listModels()
            Issue.record("Expected an unauthorized error")
        } catch {
            #expect(error as? StudioAPIError == .unauthorized)
            assertScrubbed(error, secrets: [apiKey, tunnelToken, rawBody])
        }

        transport.enqueuePerform(
            status: 401, headers: ["X-Heeler-Tunnel-Token": tunnelToken],
            body: Data("\(rawBody) \(tunnelToken)".utf8))
        let tunnel = StudioAPIClient(
            endpoint: StudioAPIEndpoint(
                tunnelBaseURL: try testURL("http://localhost:4321"), tunnelToken: tunnelToken),
            http: transport)
        do {
            _ = try await tunnel.listModels()
            Issue.record("Expected an unauthorized error")
        } catch {
            #expect(error as? StudioAPIError == .unauthorized)
            assertScrubbed(error, secrets: [apiKey, tunnelToken, rawBody])
        }

        let failing = FakeHTTPTransport()
        failing.enqueuePerform(failure: .timedOut)
        let networkClient = StudioAPIClient(
            endpoint: StudioAPIEndpoint(
                directBaseURL: try testURL("https://api.example.com/v1"), apiKey: apiKey),
            http: failing)
        do {
            _ = try await networkClient.listModels()
            Issue.record("Expected a timeout error")
        } catch {
            #expect(error as? StudioAPIError == .timedOut)
            assertScrubbed(error, secrets: [apiKey, tunnelToken, rawBody])
        }

        let cases: [StudioAPIError] = [
            .invalidBaseURL, .invalidCredential, .emptyModel, .encodingFailed, .invalidResponse,
            .unauthorized, .redirectRefused, .httpStatus(503), .malformedStream, .streamFailed,
            .streamInterrupted, .emptyTranscript, .emptyAudioResponse, .timedOut,
            .watchdogExpired, .cancelled, .networkFailure,
        ]
        for error in cases {
            assertScrubbed(error, secrets: [apiKey, tunnelToken, rawBody])
        }
    }

    private func assertScrubbed(_ error: any Error, secrets: [String]) {
        let descriptions = [
            String(describing: error),
            String(reflecting: error),
            error.localizedDescription,
            (error as? StudioAPIError)?.description ?? "",
            (error as? StudioAPIError)?.debugDescription ?? "",
        ]
        for text in descriptions {
            for secret in secrets {
                #expect(!text.contains(secret))
            }
            #expect(!text.lowercased().contains("authorization"))
            #expect(!text.lowercased().contains("x-heeler-tunnel-token"))
        }
    }

    @Test func chatRequestBodyCarriesMessagesToolsAndReasoningEffort() throws {
        let toolCall = StudioToolCall(
            id: "call_1", name: "get_session_details",
            argumentsJSON: #"{"handle":"a1"}"#)
        let messages = [
            StudioChatMessage(role: .system, content: "You are the coordinator."),
            StudioChatMessage(role: .user, content: "What is blocked?"),
            StudioChatMessage(role: .assistant, toolCalls: [toolCall]),
            StudioChatMessage(
                role: .tool, content: "{\"ok\":true}", toolCallID: "call_1",
                name: "get_session_details"),
        ]
        let body = try StudioAPIClient.encodeChatBody(
            messages: messages, tools: [sampleTool()], model: "chat-model",
            disableReasoning: true)
        let payload = try #require(
            JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(payload["model"] as? String == "chat-model")
        #expect(payload["stream"] as? Bool == true)
        #expect(payload["reasoning_effort"] as? String == "none")

        let encodedMessages = try #require(payload["messages"] as? [[String: Any]])
        #expect(encodedMessages.count == 4)
        #expect(encodedMessages[0]["role"] as? String == "system")
        #expect(encodedMessages[0]["content"] as? String == "You are the coordinator.")
        #expect(encodedMessages[1]["role"] as? String == "user")
        #expect(encodedMessages[2]["role"] as? String == "assistant")
        #expect(encodedMessages[2]["content"] is NSNull)
        let encodedCalls = try #require(encodedMessages[2]["tool_calls"] as? [[String: Any]])
        #expect(encodedCalls[0]["id"] as? String == "call_1")
        #expect(encodedCalls[0]["type"] as? String == "function")
        let function = try #require(encodedCalls[0]["function"] as? [String: Any])
        #expect(function["name"] as? String == "get_session_details")
        #expect(function["arguments"] as? String == #"{"handle":"a1"}"#)
        #expect(encodedMessages[3]["tool_call_id"] as? String == "call_1")
        #expect(encodedMessages[3]["name"] as? String == "get_session_details")

        let encodedTools = try #require(payload["tools"] as? [[String: Any]])
        #expect(encodedTools[0]["type"] as? String == "function")
        let toolFunction = try #require(encodedTools[0]["function"] as? [String: Any])
        #expect(toolFunction["name"] as? String == "get_session_details")
        #expect(toolFunction["description"] as? String == "Read session details")
        #expect(toolFunction["parameters"] is [String: Any])

        let withoutReasoning = try StudioAPIClient.encodeChatBody(
            messages: messages, tools: [], model: "chat-model", disableReasoning: false)
        let otherPayload = try #require(
            JSONSerialization.jsonObject(with: withoutReasoning) as? [String: Any])
        #expect(otherPayload["reasoning_effort"] == nil)
        #expect(otherPayload["tools"] == nil)

        #expect(throws: StudioAPIError.emptyModel) {
            _ = try StudioAPIClient.encodeChatBody(
                messages: [], tools: [], model: "  ", disableReasoning: false)
        }
        let invalidTool = StudioToolDefinition(
            name: "broken", description: "Broken", parametersSchemaJSON: Data("not-json".utf8))
        #expect(throws: StudioAPIError.encodingFailed) {
            _ = try StudioAPIClient.encodeChatBody(
                messages: [], tools: [invalidTool], model: "chat-model", disableReasoning: false)
        }
    }

    @Test func streamChatAccumulatesMultiChunkToolArgumentsAndEmitsOnce() async throws {
        let transport = FakeHTTPTransport()
        let full = try sseText("Hi ") + sseToolCall(
            index: 0, id: "call_1", name: "get_session_details", arguments: "{\"handle\":")
            + sseToolCall(index: 0, arguments: "\"a1\"}")
            + sseFinish("tool_calls") + Data("data: [DONE]\n\n".utf8)
        transport.enqueueStream(
            headers: ["Content-Type": "text/event-stream"],
            chunks: chunked(full, size: 7))
        let client = StudioAPIClient(
            endpoint: StudioAPIEndpoint(
                directBaseURL: try testURL("https://api.example.com/v1"), apiKey: "sk-key"),
            http: transport)
        let events = Mutex<[StudioChatStreamEvent]>([])
        try await client.streamChat(
            messages: [StudioChatMessage(role: .user, content: "status")],
            tools: [sampleTool()],
            model: "chat-model",
            disableReasoning: true
        ) { event in
            events.withLock { $0.append(event) }
        }
        let collected = events.withLock { $0 }
        #expect(
            collected == [
                .textDelta("Hi "),
                .toolCalls([
                    StudioToolCall(
                        id: "call_1", name: "get_session_details",
                        argumentsJSON: #"{"handle":"a1"}"#)
                ]),
                .finished(finishReason: "tool_calls"),
            ])

        let request = try #require(transport.requests().first)
        #expect(request.url?.absoluteString == "https://api.example.com/v1/chat/completions")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Accept") == "text/event-stream")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-key")
        let body = try #require(request.httpBody)
        let payload = try #require(
            JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(payload["stream"] as? Bool == true)
        #expect(payload["reasoning_effort"] as? String == "none")
        #expect(payload["model"] as? String == "chat-model")
    }

    @Test func streamChatDiscardsPartialToolArgumentsOnDisconnect() async throws {
        let transport = FakeHTTPTransport()
        transport.enqueueStream(
            headers: ["Content-Type": "text/event-stream"],
            chunks: [
                try sseToolCall(
                    index: 0, id: "call_1", name: "get_session_details",
                    arguments: "{\"handle\":"),
                try sseText("partial text"),
            ],
            finish: true)
        let client = StudioAPIClient(
            endpoint: StudioAPIEndpoint(
                directBaseURL: try testURL("https://api.example.com/v1"), apiKey: "sk-key"),
            http: transport)
        let events = Mutex<[StudioChatStreamEvent]>([])
        await #expect(throws: StudioAPIError.streamInterrupted) {
            try await client.streamChat(
                messages: [StudioChatMessage(role: .user, content: "status")],
                tools: [sampleTool()],
                model: "chat-model",
                disableReasoning: false
            ) { event in
                events.withLock { $0.append(event) }
            }
        }
        let collected = events.withLock { $0 }
        #expect(collected.contains(.textDelta("partial text")))
        #expect(!collected.contains { event in
            if case .toolCalls = event { return true }
            return false
        })
    }

    @Test func streamChatCancellationStopsTheStreamWithoutPartialToolCalls() async throws {
        let transport = FakeHTTPTransport()
        transport.enqueueStream(
            headers: ["Content-Type": "text/event-stream"],
            chunks: [
                try sseText("first"),
                try sseToolCall(
                    index: 0, id: "call_1", name: "get_session_details",
                    arguments: "{\"handle\":"),
            ],
            finish: false)
        let client = StudioAPIClient(
            endpoint: StudioAPIEndpoint(
                directBaseURL: try testURL("https://api.example.com/v1"), apiKey: "sk-key"),
            http: transport)
        let events = Mutex<[StudioChatStreamEvent]>([])
        let task = Task {
            try await client.streamChat(
                messages: [StudioChatMessage(role: .user, content: "status")],
                tools: [sampleTool()],
                model: "chat-model",
                disableReasoning: false
            ) { event in
                events.withLock { $0.append(event) }
            }
        }
        let sawFirst = await eventually {
            events.withLock { $0.contains(.textDelta("first")) }
        }
        #expect(sawFirst)
        await client.cancelInFlightRequests()
        await #expect(throws: StudioAPIError.cancelled) {
            try await task.value
        }
        let collected = events.withLock { $0 }
        #expect(!collected.contains { event in
            if case .toolCalls = event { return true }
            return false
        })
        #expect(transport.streamCancelCount() >= 1)
    }

    @Test func streamChatWatchdogCancelsTheStreamAndExpiresTheTurn() async throws {
        #expect(StudioAPIClient.defaultWatchdog == .seconds(45))
        let transport = FakeHTTPTransport()
        transport.enqueueStream(
            headers: ["Content-Type": "text/event-stream"],
            chunks: [
                try sseToolCall(
                    index: 0, id: "call_1", name: "get_session_details",
                    arguments: "{\"handle\":")
            ],
            finish: false)
        let client = StudioAPIClient(
            endpoint: StudioAPIEndpoint(
                directBaseURL: try testURL("https://api.example.com/v1"), apiKey: "sk-key"),
            http: transport,
            watchdog: .milliseconds(250))
        let events = Mutex<[StudioChatStreamEvent]>([])
        await #expect(throws: StudioAPIError.watchdogExpired) {
            try await client.streamChat(
                messages: [StudioChatMessage(role: .user, content: "status")],
                tools: [sampleTool()],
                model: "chat-model",
                disableReasoning: false
            ) { event in
                events.withLock { $0.append(event) }
            }
        }
        #expect(transport.streamCancelCount() >= 1)
        let collected = events.withLock { $0 }
        #expect(!collected.contains { event in
            if case .toolCalls = event { return true }
            return false
        })
    }

    @Test func transcribeAudioUploadsMultipartWAVAndReturnsTranscript() async throws {
        let transport = FakeHTTPTransport()
        transport.enqueuePerform(
            headers: ["Content-Type": "application/json"],
            body: Data(#"{"text":"  hello world  "}"#.utf8))
        let client = StudioAPIClient(
            endpoint: StudioAPIEndpoint(
                tunnelBaseURL: try testURL("http://localhost:4321"), tunnelToken: "tunnel-token"),
            http: transport)
        let audio = Data("RIFF-audio-bytes".utf8)
        let transcript = try await client.transcribeAudio(
            wavData: audio, model: "asr-model", prompt: "Vocabulary: Heeler")
        #expect(transcript == "hello world")
        let request = try #require(transport.requests().first)
        #expect(request.url?.absoluteString == "http://localhost:4321/v1/audio/transcriptions")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "X-Heeler-Tunnel-Token") == "tunnel-token")
        let contentType = try #require(request.value(forHTTPHeaderField: "Content-Type"))
        #expect(contentType.hasPrefix("multipart/form-data; boundary="))
        let boundary = String(contentType.dropFirst("multipart/form-data; boundary=".count))
        let body = try #require(request.httpBody)
        let multipart = String(decoding: body, as: UTF8.self)
        #expect(multipart.contains("--\(boundary)\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\nasr-model\r\n"))
        #expect(multipart.contains("--\(boundary)\r\nContent-Disposition: form-data; name=\"prompt\"\r\n\r\nVocabulary: Heeler\r\n"))
        #expect(multipart.contains("name=\"file\"; filename=\"voice.wav\"\r\nContent-Type: audio/wav\r\n\r\nRIFF-audio-bytes\r\n"))
        #expect(multipart.hasSuffix("--\(boundary)--\r\n"))

        transport.enqueuePerform(
            headers: ["Content-Type": "application/json"],
            body: Data(#"{"text":"only"}"#.utf8))
        let withoutPrompt = try await client.transcribeAudio(
            wavData: audio, model: "asr-model", prompt: nil)
        #expect(withoutPrompt == "only")
        let noPromptRequest = try #require(transport.requests().last)
        let noPromptBody = String(decoding: try #require(noPromptRequest.httpBody), as: UTF8.self)
        #expect(!noPromptBody.contains("name=\"prompt\""))

        transport.enqueuePerform(
            headers: ["Content-Type": "application/json"], body: Data(#"{"text":"  "}"#.utf8))
        await #expect(throws: StudioAPIError.emptyTranscript) {
            try await client.transcribeAudio(wavData: audio, model: "asr-model", prompt: nil)
        }
        transport.enqueuePerform(status: 401, body: Data("denied".utf8))
        await #expect(throws: StudioAPIError.unauthorized) {
            try await client.transcribeAudio(wavData: audio, model: "asr-model", prompt: nil)
        }
        await #expect(throws: StudioAPIError.emptyModel) {
            try await client.transcribeAudio(wavData: audio, model: " ", prompt: nil)
        }
    }

    @Test func synthesizeSpeechPostsOpenAISpeechRequestAndReturnsWAVData() async throws {
        let transport = FakeHTTPTransport()
        let wav = Data("RIFF\u{0}WAVE-audio".utf8)
        transport.enqueuePerform(headers: ["Content-Type": "audio/wav"], body: wav)
        let client = StudioAPIClient(
            endpoint: StudioAPIEndpoint(
                directBaseURL: try testURL("https://api.example.com/v1"), apiKey: "sk-key"),
            http: transport)
        let result = try await client.synthesizeSpeech(
            text: "Hello there", model: "tts-model", voice: "af_heart", speed: 1.25)
        #expect(result == wav)
        let request = try #require(transport.requests().first)
        #expect(request.url?.absoluteString == "https://api.example.com/v1/audio/speech")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-key")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.value(forHTTPHeaderField: "Accept") == "audio/wav")
        let body = try #require(request.httpBody)
        let payload = try #require(
            JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(payload["model"] as? String == "tts-model")
        #expect(payload["input"] as? String == "Hello there")
        #expect(payload["voice"] as? String == "af_heart")
        #expect(payload["speed"] as? Double == 1.25)
        #expect(payload["response_format"] as? String == "wav")

        transport.enqueuePerform(status: 200, headers: ["Content-Type": "audio/wav"], body: Data())
        await #expect(throws: StudioAPIError.emptyAudioResponse) {
            try await client.synthesizeSpeech(
                text: "Hello", model: "tts-model", voice: "af_heart", speed: 1)
        }
        for speed in [Double.nan, .infinity, -.infinity, 0, -1] {
            await #expect(throws: StudioAPIError.encodingFailed) {
                try await client.synthesizeSpeech(
                    text: "Hello", model: "tts-model", voice: "af_heart", speed: speed)
            }
        }
    }

    @Test func urlSessionTransportRefusesRedirectsWithoutFollowingThem() async throws {
        StudioRedirectProtocol.requestedHosts.withLock { $0.removeAll() }
        let endpoint = StudioAPIEndpoint(
            directBaseURL: try testURL("https://studio.heeler-test.invalid"),
            apiKey: "sk-test")
        let client = StudioAPIClient(
            endpoint: endpoint,
            http: URLSessionHTTPTransport(protocolClasses: [StudioRedirectProtocol.self]))
        await #expect(throws: StudioAPIError.redirectRefused) {
            try await client.listModels()
        }
        #expect(
            StudioRedirectProtocol.requestedHosts.withLock { $0 }
                == ["studio.heeler-test.invalid"])
    }

    @Test func streamChatRejectsEmptyTruncatedAndErrorStreams() async throws {
        let transport = FakeHTTPTransport()
        let client = StudioAPIClient(
            endpoint: StudioAPIEndpoint(
                directBaseURL: try testURL("https://api.example.com/v1"), apiKey: "sk-key"),
            http: transport)
        let messages = [StudioChatMessage(role: .user, content: "status")]

        transport.enqueueStream(
            headers: ["Content-Type": "text/event-stream"], chunks: [], finish: true)
        let emptyEvents = Mutex<[StudioChatStreamEvent]>([])
        await #expect(throws: StudioAPIError.streamInterrupted) {
            try await client.streamChat(
                messages: messages, tools: [], model: "m", disableReasoning: false
            ) { event in
                emptyEvents.withLock { $0.append(event) }
            }
        }
        #expect(emptyEvents.withLock { $0 }.isEmpty)

        transport.enqueueStream(
            headers: ["Content-Type": "text/event-stream"],
            chunks: [try sseText("Do NOT run")], finish: true)
        let truncatedEvents = Mutex<[StudioChatStreamEvent]>([])
        await #expect(throws: StudioAPIError.streamInterrupted) {
            try await client.streamChat(
                messages: messages, tools: [], model: "m", disableReasoning: false
            ) { event in
                truncatedEvents.withLock { $0.append(event) }
            }
        }
        let truncated = truncatedEvents.withLock { $0 }
        #expect(truncated.contains(.textDelta("Do NOT run")))
        #expect(!truncated.contains { event in
            if case .finished = event { return true }
            return false
        })

        transport.enqueueStream(
            headers: ["Content-Type": "text/event-stream"],
            chunks: [Data("data: not-json\n\n".utf8)], finish: true)
        await #expect(throws: StudioAPIError.malformedStream) {
            try await client.streamChat(
                messages: messages, tools: [], model: "m", disableReasoning: false
            ) { _ in }
        }

        let errorChunk: [String: Any] = ["error": ["message": "boom"]]
        transport.enqueueStream(
            headers: ["Content-Type": "text/event-stream"],
            chunks: [try sseEvent(errorChunk)], finish: true)
        await #expect(throws: StudioAPIError.streamFailed) {
            try await client.streamChat(
                messages: messages, tools: [], model: "m", disableReasoning: false
            ) { _ in }
        }

        let okChunk: [String: Any] = [
            "error": false,
            "choices": [
                [
                    "delta": ["content": "ok"],
                    "finish_reason": "stop",
                ] as [String: Any]
            ],
        ]
        transport.enqueueStream(
            headers: ["Content-Type": "text/event-stream"],
            chunks: [try sseEvent(okChunk)], finish: true)
        let okEvents = Mutex<[StudioChatStreamEvent]>([])
        try await client.streamChat(
            messages: messages, tools: [], model: "m", disableReasoning: false
        ) { event in
            okEvents.withLock { $0.append(event) }
        }
        #expect(okEvents.withLock { $0 } == [.textDelta("ok"), .finished(finishReason: "stop")])
    }

    @Test func textOnlyStreamCancellationDoesNotEmitFinished() async throws {
        let transport = FakeHTTPTransport()
        transport.enqueueStream(
            headers: ["Content-Type": "text/event-stream"],
            chunks: [try sseText("partial")], finish: false)
        let client = StudioAPIClient(
            endpoint: StudioAPIEndpoint(
                directBaseURL: try testURL("https://api.example.com/v1"), apiKey: "sk-key"),
            http: transport)
        let events = Mutex<[StudioChatStreamEvent]>([])
        let task = Task {
            try await client.streamChat(
                messages: [StudioChatMessage(role: .user, content: "status")],
                tools: [], model: "m", disableReasoning: false
            ) { event in
                events.withLock { $0.append(event) }
            }
        }
        #expect(await eventually { events.withLock { $0.contains(.textDelta("partial")) } })
        await client.cancelInFlightRequests()
        await #expect(throws: StudioAPIError.cancelled) { try await task.value }
        #expect(!events.withLock { $0 }.contains { event in
            if case .finished = event { return true }
            return false
        })
    }

    @Test func textOnlyStreamWatchdogExpiresWithoutFinished() async throws {
        let transport = FakeHTTPTransport()
        transport.enqueueStream(
            headers: ["Content-Type": "text/event-stream"],
            chunks: [try sseText("partial")], finish: false)
        let client = StudioAPIClient(
            endpoint: StudioAPIEndpoint(
                directBaseURL: try testURL("https://api.example.com/v1"), apiKey: "sk-key"),
            http: transport,
            watchdog: .milliseconds(200))
        let events = Mutex<[StudioChatStreamEvent]>([])
        await #expect(throws: StudioAPIError.watchdogExpired) {
            try await client.streamChat(
                messages: [StudioChatMessage(role: .user, content: "status")],
                tools: [], model: "m", disableReasoning: false
            ) { event in
                events.withLock { $0.append(event) }
            }
        }
        #expect(!events.withLock { $0 }.contains { event in
            if case .finished = event { return true }
            return false
        })
    }

    @Test func cancelInFlightRequestsCancelsNonStreamingPerform() async throws {
        let transport = BlockingPerformTransport()
        let client = StudioAPIClient(
            endpoint: StudioAPIEndpoint(
                directBaseURL: try testURL("https://api.example.com/v1"), apiKey: "sk-key"),
            http: transport)
        let task = Task { try await client.listModels() }
        #expect(await eventually { transport.didStart() })
        await client.cancelInFlightRequests()
        await #expect(throws: StudioAPIError.cancelled) { try await task.value }
    }

    @Test func urlSessionTransportRefusesRedirectsOnStream() async throws {
        StudioRedirectProtocol.requestedHosts.withLock { $0.removeAll() }
        let client = StudioAPIClient(
            endpoint: StudioAPIEndpoint(
                directBaseURL: try testURL("https://studio.heeler-test.invalid"),
                apiKey: "sk-test"),
            http: URLSessionHTTPTransport(protocolClasses: [StudioRedirectProtocol.self]))
        await #expect(throws: StudioAPIError.redirectRefused) {
            try await client.streamChat(
                messages: [StudioChatMessage(role: .user, content: "status")],
                tools: [], model: "m", disableReasoning: false
            ) { _ in }
        }
        #expect(
            StudioRedirectProtocol.requestedHosts.withLock { $0 }
                == ["studio.heeler-test.invalid"])
    }

    @Test func relayWatchdogCancellationClosesStalledUpstream() async throws {
        try await withRelay(token: "cancel-tunnel-token") { harness in
            let upstream = FakeUpstream()
            harness.dialer.enqueue(upstream)
            let client = StudioAPIClient(
                endpoint: StudioAPIEndpoint(
                    tunnelBaseURL: harness.url, tunnelToken: harness.token),
                relay: harness.relay,
                watchdog: .milliseconds(200))
            await #expect(throws: StudioAPIError.watchdogExpired) {
                try await client.streamChat(
                    messages: [StudioChatMessage(role: .user, content: "status")],
                    tools: [], model: "chat-model", disableReasoning: false
                ) { _ in }
            }
            let closed = await eventually(timeout: .seconds(3)) { upstream.closeCount() >= 1 }
            #expect(closed)
        }
    }

    @Test func relayCancelInFlightClosesUpstreamDuringStalledSSE() async throws {
        try await withRelay(token: "sse-cancel-token") { harness in
            let upstream = FakeUpstream()
            harness.dialer.enqueue(upstream)
            upstream.enqueueResponse(
                Data("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n".utf8))
            upstream.enqueueResponse(try sseText("Hel"))
            let client = StudioAPIClient(
                endpoint: StudioAPIEndpoint(
                    tunnelBaseURL: harness.url, tunnelToken: harness.token),
                relay: harness.relay)
            let events = Mutex<[StudioChatStreamEvent]>([])
            let task = Task {
                try await client.streamChat(
                    messages: [StudioChatMessage(role: .user, content: "status")],
                    tools: [], model: "chat-model", disableReasoning: false
                ) { event in
                    events.withLock { $0.append(event) }
                }
            }
            #expect(await eventually { events.withLock { $0.contains(.textDelta("Hel")) } })
            await client.cancelInFlightRequests()
            await #expect(throws: StudioAPIError.cancelled) { try await task.value }
            let closed = await eventually(timeout: .seconds(3)) { upstream.closeCount() >= 1 }
            #expect(closed)
        }
    }

    @Test func streamsChatThroughTheAuthenticatedRelayEndToEnd() async throws {
        try await withRelay(token: "integration-tunnel-token") { harness in
            let upstream = FakeUpstream()
            harness.dialer.enqueue(upstream)
            upstream.enqueueResponse(
                Data("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n".utf8))
            upstream.enqueueResponse(try sseText("Hel"))
            let client = StudioAPIClient(
                endpoint: StudioAPIEndpoint(
                    tunnelBaseURL: harness.url, tunnelToken: harness.token))
            let events = Mutex<[StudioChatStreamEvent]>([])
            let task = Task {
                try await client.streamChat(
                    messages: [StudioChatMessage(role: .user, content: "status")],
                    tools: [sampleTool()],
                    model: "chat-model",
                    disableReasoning: true
                ) { event in
                    events.withLock { $0.append(event) }
                }
            }
            let sawFirst = await eventually {
                events.withLock { $0.contains(.textDelta("Hel")) }
            }
            #expect(sawFirst)
            upstream.enqueueResponse(try sseText("lo"))
            upstream.enqueueResponse(
                try sseToolCall(
                    index: 0, id: "call_1", name: "get_session_details",
                    arguments: "{\"handle\":"))
            upstream.enqueueResponse(try sseToolCall(index: 0, arguments: "\"a1\"}"))
            upstream.enqueueResponse(try sseFinish("tool_calls"))
            upstream.finishResponses()
            try await task.value
            let collected = events.withLock { $0 }
            #expect(
                collected == [
                    .textDelta("Hel"),
                    .textDelta("lo"),
                    .toolCalls([
                        StudioToolCall(
                            id: "call_1", name: "get_session_details",
                            argumentsJSON: #"{"handle":"a1"}"#)
                    ]),
                    .finished(finishReason: "tool_calls"),
                ])
            let forwarded = String(decoding: upstream.writtenBytes(), as: UTF8.self)
            #expect(forwarded.hasPrefix("POST /v1/chat/completions HTTP/1.1\r\n"))
            #expect(forwarded.contains("Host: localhost:\(harness.port)\r\n"))
            #expect(forwarded.contains("Connection: close\r\n"))
            #expect(!forwarded.contains(harness.token))
            #expect(!forwarded.lowercased().contains("x-heeler-tunnel-token"))
            #expect(harness.dialer.dialedPorts() == [11234])
        }
    }
}

private final class StudioRedirectProtocol: URLProtocol, @unchecked Sendable {
    static let requestedHosts = Mutex<[String]>([])

    override class func canInit(with _: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let host = url.host() ?? ""
        Self.requestedHosts.withLock { $0.append(host) }
        if host == "studio.heeler-test.invalid" {
            guard let target = URL(string: "https://elsewhere.heeler-test.invalid/v1/models"),
                let response = HTTPURLResponse(
                    url: url, statusCode: 307, httpVersion: "HTTP/1.1",
                    headerFields: ["Location": target.absoluteString])
            else { return }
            var redirected = request
            redirected.url = target
            client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        } else {
            guard let response = HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"])
            else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"{"data":[{"id":"leaked"}]}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}
