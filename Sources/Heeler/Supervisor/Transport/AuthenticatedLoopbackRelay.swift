import Foundation
import Network
import Synchronization

protocol LoopbackUpstreamDialer: Sendable {
    func openStream(port: UInt16) async throws -> any PortPreviewStream
    func openStream(host: String, port: UInt16) async throws -> any PortPreviewStream
}

extension LoopbackUpstreamDialer {
    func openStream(host: String, port: UInt16) async throws -> any PortPreviewStream {
        guard host == "localhost" || host == "127.0.0.1" else {
            throw PortPreviewFailure.forwardingDenied
        }
        return try await openStream(port: port)
    }
}

extension PortPreviewLink: LoopbackUpstreamDialer {}

actor AuthenticatedLoopbackRelay {
    enum RelayError: Error, Equatable, Sendable {
        case invalidHost(String)
        case invalidPort(UInt16)
        case invalidToken
        case listenerFailed
        case stopped
    }

    enum Rejection: Error, Equatable, Sendable {
        case malformed
        case methodNotAllowed
        case targetNotAllowed
        case hostNotAllowed
        case upgradeNotAllowed
        case duplicateToken
        case unauthorized
        case unsupportedTransferEncoding
        case invalidContentLength

        var status: Int {
            switch self {
            case .malformed, .duplicateToken, .upgradeNotAllowed,
                .unsupportedTransferEncoding, .invalidContentLength:
                400
            case .methodNotAllowed:
                405
            case .targetNotAllowed:
                400
            case .hostNotAllowed:
                403
            case .unauthorized:
                401
            }
        }

        var reason: String {
            switch self {
            case .methodNotAllowed: "Method Not Allowed"
            case .hostNotAllowed: "Forbidden"
            case .unauthorized: "Unauthorized"
            default: "Bad Request"
            }
        }
    }

    enum BodyFraming: Equatable, Sendable {
        case none
        case contentLength(UInt64)
        case chunked
    }

    struct RequestHead: Equatable, Sendable {
        let bodyFraming: BodyFraming
        let forwardedHead: Data
    }

    static let maxRequestHeadBytes = 16 * 1024
    static let headReadTimeout = Duration.seconds(5)
    static let maxUnauthenticatedHandshakes = 8
    static let maxConnections = 64
    static let maxInterimResponses = 8
    static let maxResponseHeadBytes = 32 * 1024
    static let minimumRemotePort: UInt16 = 1024

    nonisolated let tunnelToken: String
    nonisolated let remoteHost: String
    nonisolated let remotePort: UInt16

    private let dialer: any LoopbackUpstreamDialer
    private let headTimeout: Duration
    private var listener: NWListener?
    private var boundPortValue: UInt16?
    private var baseURLValue: URL?
    private var isStopped = false
    private var isRelistening = false
    private var startingTask: Task<URL, Error>?
    private var relistenWaiters: [CheckedContinuation<URL, Error>] = []
    private var connections: [UUID: NWConnection] = [:]
    private var connectionTasks: [UUID: Task<Void, Never>] = [:]
    private var unauthenticated: Set<UUID> = []
    private var activeUpstreams: [UUID: UpstreamLifecycle] = [:]

    init(
        dialer: any LoopbackUpstreamDialer,
        remoteHost: String = "localhost",
        remotePort: UInt16,
        token: String? = nil,
        headTimeout: Duration = AuthenticatedLoopbackRelay.headReadTimeout
    ) throws {
        guard let normalizedHost = Self.normalizeRemoteHost(remoteHost) else {
            throw RelayError.invalidHost(remoteHost)
        }
        guard remotePort >= Self.minimumRemotePort else {
            throw RelayError.invalidPort(remotePort)
        }
        let resolvedToken = token ?? Self.makeToken()
        guard !resolvedToken.isEmpty,
            resolvedToken.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value < 0x7F })
        else { throw RelayError.invalidToken }
        self.dialer = dialer
        self.headTimeout = headTimeout
        self.remoteHost = normalizedHost
        self.remotePort = remotePort
        self.tunnelToken = resolvedToken
    }

    static func normalizeRemoteHost(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "localhost" }
        let lowered = trimmed.lowercased()
        if lowered.hasPrefix("[") || lowered.hasSuffix("]") {
            guard lowered.hasPrefix("["), lowered.hasSuffix("]"), lowered.count > 2 else {
                return nil
            }
            let inner = String(lowered.dropFirst().dropLast())
            return isValidIPv6Literal(inner) ? inner : nil
        }
        if lowered.contains(":") {
            return isValidIPv6Literal(lowered) ? lowered : nil
        }
        guard lowered.utf8.count <= 253 else { return nil }
        let labels = lowered.split(separator: ".", omittingEmptySubsequences: false)
        guard !labels.isEmpty else { return nil }
        for label in labels {
            guard !label.isEmpty, label.utf8.count <= 63 else { return nil }
            guard let first = label.unicodeScalars.first, let last = label.unicodeScalars.last,
                first != "-", last != "-"
            else { return nil }
            for scalar in label.unicodeScalars {
                let isLower = scalar.value >= 0x61 && scalar.value <= 0x7A
                let isDigit = scalar.value >= 0x30 && scalar.value <= 0x39
                guard isLower || isDigit || scalar == "-" else { return nil }
            }
        }
        return lowered
    }

    private static func isValidIPv6Literal(_ text: String) -> Bool {
        guard text.utf8.count >= 2, text.utf8.count <= 45 else { return false }
        let colonCount = text.unicodeScalars.filter { $0 == ":" }.count
        guard colonCount >= 2 else { return false }
        return text.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39)
                || (scalar.value >= 0x61 && scalar.value <= 0x66)
                || scalar == ":" || scalar == "."
        }
    }

    private static func formattedHostHeader(remoteHost: String, remotePort: UInt16) -> String {
        if remoteHost.contains(":") {
            return "[\(remoteHost)]:\(remotePort)"
        }
        return "\(remoteHost):\(remotePort)"
    }

    var baseURL: URL? { baseURLValue }

    var boundPort: UInt16? { boundPortValue }

    static func makeToken() -> String {
        var generator = SystemRandomNumberGenerator()
        var bytes: [UInt8] = []
        bytes.reserveCapacity(32)
        for _ in 0..<32 {
            bytes.append(UInt8.random(in: 0...255, using: &generator))
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.utf8)
        let right = Array(rhs.utf8)
        var difference: UInt8 = left.count == right.count ? 0 : 1
        let count = max(left.count, right.count)
        for index in 0..<count {
            let a = index < left.count ? left[index] : 0
            let b = index < right.count ? right[index] : 0
            difference |= a ^ b
        }
        return difference == 0
    }

    func start() async throws -> URL {
        if isStopped { throw RelayError.stopped }
        if isRelistening {
            return try await withCheckedThrowingContinuation { continuation in
                relistenWaiters.append(continuation)
            }
        }
        if let baseURLValue, listener != nil { return baseURLValue }
        if let startingTask { return try await startingTask.value }
        let task = Task { try await self.openListener(port: nil) }
        startingTask = task
        do {
            let url = try await task.value
            startingTask = nil
            return url
        } catch {
            startingTask = nil
            throw error
        }
    }

    func listenAgain() async {
        guard !isStopped else { return }
        if let startingTask { _ = try? await startingTask.value }
        guard !isStopped, !isRelistening, let currentPort = boundPortValue else { return }
        isRelistening = true
        tearDownConnections()
        let oldListener = listener
        listener = nil
        baseURLValue = nil
        boundPortValue = nil
        var result: Result<URL, Error>
        if let oldListener {
            await cancelListenerAndWait(oldListener)
        }
        if isStopped {
            result = .failure(RelayError.stopped)
        } else {
            do {
                result = .success(try await openListener(port: currentPort))
            } catch {
                if isStopped {
                    result = .failure(RelayError.stopped)
                } else if let url = try? await openListener(port: nil) {
                    result = .success(url)
                } else {
                    result = .failure(RelayError.listenerFailed)
                }
            }
        }
        isRelistening = false
        let waiters = relistenWaiters
        relistenWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(with: result)
        }
    }

    func stop() async {
        isStopped = true
        listener?.cancel()
        listener = nil
        startingTask?.cancel()
        startingTask = nil
        tearDownConnections()
        baseURLValue = nil
        boundPortValue = nil
    }

    private func openListener(port: UInt16?) async throws -> URL {
        if isStopped { throw RelayError.stopped }
        let parameters = NWParameters.tcp
        let endpointPort: NWEndpoint.Port
        if let port {
            guard let value = NWEndpoint.Port(rawValue: port) else {
                throw RelayError.listenerFailed
            }
            endpointPort = value
        } else {
            endpointPort = .any
        }
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: endpointPort)
        parameters.allowLocalEndpointReuse = true
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            throw RelayError.listenerFailed
        }
        self.listener = listener
        let (states, continuation) = AsyncStream.makeStream(of: NWListener.State.self)
        listener.stateUpdateHandler = { state in
            continuation.yield(state)
            switch state {
            case .failed, .cancelled:
                continuation.finish()
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else {
                connection.cancel()
                return
            }
            connection.start(queue: relayQueue)
            Task { await self.accept(connection) }
        }
        listener.start(queue: relayQueue)

        var bound: UInt16?
        statesLoop: for await state in states {
            switch state {
            case .ready:
                bound = listener.port?.rawValue
                listener.stateUpdateHandler = nil
                continuation.finish()
                break statesLoop
            case .failed, .waiting, .cancelled:
                listener.cancel()
                self.listener = nil
                if isStopped { throw RelayError.stopped }
                throw RelayError.listenerFailed
            default:
                continue
            }
        }
        guard !isStopped else {
            listener.cancel()
            self.listener = nil
            throw RelayError.stopped
        }
        guard let bound, bound != 0, let url = URL(string: "http://localhost:\(bound)") else {
            listener.cancel()
            self.listener = nil
            throw RelayError.listenerFailed
        }
        boundPortValue = bound
        baseURLValue = url
        return url
    }

    private func tearDownConnections() {
        let activeConnections = connections
        connections.removeAll()
        let activeTasks = connectionTasks
        connectionTasks.removeAll()
        unauthenticated.removeAll()
        activeUpstreams.removeAll()
        for connection in activeConnections.values {
            connection.cancel()
        }
        for task in activeTasks.values {
            task.cancel()
        }
    }

    private func accept(_ connection: NWConnection) {
        guard !isStopped, connections.count < Self.maxConnections else {
            connection.cancel()
            return
        }
        let id = UUID()
        connections[id] = connection
        guard unauthenticated.count < Self.maxUnauthenticatedHandshakes else {
            let task = Task { [weak self] in
                let client = ClientSocket(connection: connection)
                await client.sendErrorAndClose(status: 503, reason: "Service Unavailable")
                await self?.finishConnection(id: id)
            }
            connectionTasks[id] = task
            return
        }
        unauthenticated.insert(id)
        let task = Task { await self.serve(id: id, connection: connection) }
        connectionTasks[id] = task
    }

    private func finishConnection(id: UUID) {
        unauthenticated.remove(id)
        if let connection = connections.removeValue(forKey: id) {
            connection.cancel()
        }
        connectionTasks.removeValue(forKey: id)
    }

    private func endHandshake(_ id: UUID) {
        unauthenticated.remove(id)
    }

    private func serve(id: UUID, connection: NWConnection) async {
        defer { finishConnection(id: id) }
        let client = ClientSocket(connection: connection)
        let headResult = await readRequestHead(
            client: client,
            limit: Self.maxRequestHeadBytes,
            timeout: headTimeout)
        endHandshake(id)
        guard let boundPort = boundPortValue else {
            client.cancel()
            return
        }
        switch headResult {
        case .failure(let failure):
            switch failure {
            case .tooLarge:
                await client.sendErrorAndClose(status: 431, reason: "Request Header Fields Too Large")
            case .timedOut, .closed, .failed:
                client.cancel()
            }
            return
        case .success(let head):
            let forwardedHost = (remoteHost == "localhost" || remoteHost == "127.0.0.1")
                ? nil
                : Self.formattedHostHeader(remoteHost: remoteHost, remotePort: remotePort)
            switch Self.parseRequestHead(
                head.head, boundPort: boundPort, expectedToken: tunnelToken,
                forwardedHost: forwardedHost)
            {
            case .failure(let rejection):
                await client.sendErrorAndClose(status: rejection.status, reason: rejection.reason)
                return
            case .success(let request):
                if Self.hasInvalidLeftover(request.bodyFraming, leftover: head.leftover) {
                    await client.sendErrorAndClose(status: 400, reason: "Bad Request")
                    return
                }
                await proxy(request, head: head, client: client, id: id)
            }
        }
    }

    private func proxy(
        _ request: RequestHead, head: HeadReadResult, client: ClientSocket, id: UUID
    ) async {
        let dialer = self.dialer
        let host = remoteHost
        let port = remotePort
        let dialResult = await Self.nonCancellingDial(dialer: dialer, host: host, port: port)
        if isStopped || Task.isCancelled {
            if case .success(let stream) = dialResult {
                await stream.close()
            }
            client.cancel()
            return
        }
        let stream: any PortPreviewStream
        switch dialResult {
        case .success(let opened):
            stream = opened
        case .failure:
            await client.sendErrorAndClose(status: 502, reason: "Bad Gateway")
            return
        }
        let lifecycle = UpstreamLifecycle(stream: stream)
        activeUpstreams[id] = lifecycle
        defer { activeUpstreams.removeValue(forKey: id) }
        await withTaskCancellationHandler {
            do {
                try await stream.write(request.forwardedHead)
            } catch {
                await lifecycle.close()
                await client.sendErrorAndClose(status: 502, reason: "Bad Gateway")
                return
            }
            let framing = request.bodyFraming
            let leftover = head.leftover
            let peerComplete = head.peerComplete
            await withTaskGroup(of: PumpEvent.self) { group in
                group.addTask {
                    .body(
                        await bodyPump(
                            client: client, stream: stream, framing: framing,
                            initial: leftover, peerComplete: peerComplete))
                }
                group.addTask {
                    .response(await responsePump(client: client, stream: stream))
                }
                for await event in group {
                    switch event {
                    case .body(let outcome):
                        switch outcome {
                        case .halfClosed:
                            break
                        case .clientClosed, .protocolViolation, .writeFailed:
                            await lifecycle.close()
                            client.cancel()
                        }
                    case .response:
                        await lifecycle.close()
                        client.cancel()
                    }
                }
            }
            await lifecycle.close()
            client.cancel()
        } onCancel: {
            Task.detached { await lifecycle.close() }
        }
    }

    func cancelActiveStreams() async {
        let lifecycles = Array(activeUpstreams.values)
        activeUpstreams.removeAll()
        for lifecycle in lifecycles {
            await lifecycle.close()
        }
    }

    private static func hasInvalidLeftover(_ framing: BodyFraming, leftover: Data) -> Bool {
        switch framing {
        case .none:
            return !leftover.isEmpty
        case .contentLength(let length):
            return UInt64(leftover.count) > length
        case .chunked:
            var parser = ChunkedRequestParser()
            do {
                let consumed = try parser.consume(leftover)
                return !consumed.leftover.isEmpty
            } catch {
                return true
            }
        }
    }

    static func parseRequestHead(
        _ head: Data, boundPort: UInt16, expectedToken: String, forwardedHost: String? = nil
    ) -> Result<RequestHead, Rejection> {
        guard let text = String(data: head, encoding: .utf8) else { return .failure(.malformed) }
        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else { return .failure(.malformed) }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return .failure(.malformed) }
        let method = String(parts[0])
        let target = String(parts[1])
        let version = String(parts[2])
        guard !method.isEmpty, method.unicodeScalars.allSatisfy(isTokenCharacter) else {
            return .failure(.malformed)
        }
        guard target.unicodeScalars.allSatisfy({ $0.value >= 0x21 && $0.value <= 0x7E }) else {
            return .failure(.malformed)
        }
        guard version == "HTTP/1.1" || version == "HTTP/1.0" else { return .failure(.malformed) }
        if method.uppercased() == "CONNECT" { return .failure(.methodNotAllowed) }
        guard target.hasPrefix("/") else { return .failure(.targetNotAllowed) }

        var headers: [(name: String, value: String)] = []
        for line in lines.dropFirst() {
            if line.isEmpty { return .failure(.malformed) }
            guard let first = line.unicodeScalars.first, first != " ", first != "\t" else {
                return .failure(.malformed)
            }
            guard let colon = line.firstIndex(of: ":") else { return .failure(.malformed) }
            let name = String(line[..<colon])
            guard !name.isEmpty, name.unicodeScalars.allSatisfy(isTokenCharacter) else {
                return .failure(.malformed)
            }
            let value = line[line.index(after: colon)...]
                .trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            guard !value.unicodeScalars.contains(where: {
                ($0.value < 0x20 && $0.value != 0x09) || $0.value == 0x7F
            }) else { return .failure(.malformed) }
            headers.append((name: name, value: value))
        }

        let tokenHeaders = headers.filter { $0.name.lowercased() == "x-heeler-tunnel-token" }
        guard tokenHeaders.count <= 1 else { return .failure(.duplicateToken) }
        guard let tokenHeader = tokenHeaders.first else { return .failure(.unauthorized) }
        guard constantTimeEquals(tokenHeader.value, expectedToken) else { return .failure(.unauthorized) }

        let hostHeaders = headers.filter { $0.name.lowercased() == "host" }
        guard hostHeaders.count == 1 else { return .failure(.hostNotAllowed) }
        let host = hostHeaders[0].value.lowercased()
        guard host == "localhost:\(boundPort)" || host == "127.0.0.1:\(boundPort)" else {
            return .failure(.hostNotAllowed)
        }

        for header in headers where header.name.lowercased() == "upgrade" {
            let protocols = header.value.split(separator: ",").map {
                $0.trimmingCharacters(in: .whitespaces).lowercased()
            }
            if protocols.contains("h2c") { return .failure(.upgradeNotAllowed) }
        }

        let transferEncodings = headers.filter { $0.name.lowercased() == "transfer-encoding" }
        let contentLengths = headers.filter { $0.name.lowercased() == "content-length" }
        if !transferEncodings.isEmpty && !contentLengths.isEmpty {
            return .failure(.invalidContentLength)
        }
        let framing: BodyFraming
        if !transferEncodings.isEmpty {
            guard version == "HTTP/1.1", transferEncodings.count == 1 else {
                return .failure(.unsupportedTransferEncoding)
            }
            let encoding = transferEncodings[0].value
                .trimmingCharacters(in: .whitespaces).lowercased()
            guard encoding == "chunked" else { return .failure(.unsupportedTransferEncoding) }
            framing = .chunked
        } else if !contentLengths.isEmpty {
            guard contentLengths.count == 1 else { return .failure(.invalidContentLength) }
            let raw = contentLengths[0].value
            guard !raw.isEmpty, raw.allSatisfy({ $0.isASCII && $0.isNumber }) else {
                return .failure(.invalidContentLength)
            }
            guard let length = UInt64(raw) else { return .failure(.invalidContentLength) }
            framing = .contentLength(length)
        } else {
            framing = .none
        }

        var forwarded = "\(method) \(target) \(version)\r\n"
        let stripped: Set<String> = [
            "x-heeler-tunnel-token", "connection", "proxy-connection", "upgrade", "keep-alive", "te",
        ]
        for header in headers {
            let lower = header.name.lowercased()
            if stripped.contains(lower) { continue }
            if lower == "host", let forwardedHost {
                forwarded += "Host: \(forwardedHost)\r\n"
                continue
            }
            forwarded += "\(header.name): \(header.value)\r\n"
        }
        forwarded += "Connection: close\r\n\r\n"
        return .success(
            RequestHead(bodyFraming: framing, forwardedHead: Data(forwarded.utf8)))
    }

    static func isTokenCharacter(_ scalar: UnicodeScalar) -> Bool {
        guard scalar.value <= 0x7E else { return false }
        return isTokenByte(UInt8(scalar.value))
    }

    static func isTokenByte(_ byte: UInt8) -> Bool {
        if (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte)
            || (0x61...0x7A).contains(byte)
        {
            return true
        }
        switch byte {
        case 0x21, 0x23, 0x24, 0x25, 0x26, 0x27, 0x2A, 0x2B, 0x2D, 0x2E, 0x5E, 0x5F, 0x60,
            0x7C, 0x7E:
            return true
        default:
            return false
        }
    }

    private static func nonCancellingDial(
        dialer: any LoopbackUpstreamDialer, host: String, port: UInt16
    ) async -> Result<any PortPreviewStream, any Error> {
        let task = Task.detached { () -> Result<any PortPreviewStream, any Error> in
            do {
                return .success(try await dialer.openStream(host: host, port: port))
            } catch {
                return .failure(error)
            }
        }
        return await task.value
    }
}

private let relayQueue = DispatchQueue(label: AppIdentity.qualified("coordinator-loopback-relay"))

private func cancelListenerAndWait(_ listener: NWListener) async {
    let (signal, continuation) = AsyncStream.makeStream(of: Void.self)
    listener.stateUpdateHandler = { state in
        switch state {
        case .cancelled, .failed:
            continuation.finish()
        default:
            break
        }
    }
    listener.cancel()
    await withTaskGroup(of: Void.self) { group in
        group.addTask {
            var iterator = signal.makeAsyncIterator()
            _ = await iterator.next()
        }
        group.addTask {
            try? await Task.sleep(for: .milliseconds(500))
            continuation.finish()
        }
        await group.next()
        group.cancelAll()
    }
}

private enum PumpEvent: Sendable {
    case body(BodyOutcome)
    case response(ResponseOutcome)
}

private enum BodyOutcome: Sendable {
    case halfClosed
    case clientClosed
    case protocolViolation
    case writeFailed
}

private enum ResponseOutcome: Sendable {
    case completed
    case upstreamFailed
    case clientWriteFailed
}

private final class UpstreamLifecycle: Sendable {
    private let stream: any PortPreviewStream
    private let closed = Mutex(false)

    init(stream: any PortPreviewStream) {
        self.stream = stream
    }

    func close() async {
        let shouldClose = closed.withLock { state -> Bool in
            guard !state else { return false }
            state = true
            return true
        }
        guard shouldClose else { return }
        await stream.close()
    }
}

private struct HeadReadResult: Sendable {
    let head: Data
    let leftover: Data
    let peerComplete: Bool
}

private enum HeadReadFailure: Error, Equatable, Sendable {
    case timedOut
    case tooLarge
    case closed
    case failed
}

private struct ClientSocket: Sendable {
    let connection: NWConnection

    enum Receive: Sendable {
        case data(Data, isComplete: Bool)
        case eof
        case failed
    }

    private enum RawReceive: Sendable {
        case data(Data, Bool)
        case eof
        case failed
        case empty
    }

    func receive() async -> Receive {
        while true {
            switch await receiveOnce() {
            case .data(let data, let isComplete):
                return .data(data, isComplete: isComplete)
            case .eof:
                return .eof
            case .failed:
                return .failed
            case .empty:
                continue
            }
        }
    }

    private func receiveOnce() async -> RawReceive {
        await withCheckedContinuation { (continuation: CheckedContinuation<RawReceive, Never>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 32 * 1024) {
                data, _, isComplete, error in
                if error != nil {
                    continuation.resume(returning: .failed)
                } else if let data, !data.isEmpty {
                    continuation.resume(returning: .data(data, isComplete))
                } else if isComplete {
                    continuation.resume(returning: .eof)
                } else {
                    continuation.resume(returning: .empty)
                }
            }
        }
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(
                content: data,
                completion: .contentProcessed { error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                })
        }
    }

    func finish() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            connection.send(
                content: nil, contentContext: .finalMessage, isComplete: true,
                completion: .contentProcessed { _ in continuation.resume() })
        }
    }

    func cancel() {
        connection.cancel()
    }

    func sendErrorAndClose(status: Int, reason: String) async {
        let response = Data(
            "HTTP/1.1 \(status) \(reason)\r\nConnection: close\r\nContent-Length: 0\r\n\r\n".utf8)
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                _ = try? await self.send(response)
                await self.finish()
            }
            group.addTask {
                try? await Task.sleep(for: .milliseconds(500))
                self.cancel()
            }
            await group.next()
            group.cancelAll()
        }
        cancel()
    }
}

private enum TimedReceive: Sendable {
    case data(Data, Bool)
    case eof
    case failed
    case timedOut
}

private func readRequestHead(
    client: ClientSocket,
    limit: Int,
    timeout: Duration
) async -> Result<HeadReadResult, HeadReadFailure> {
    let deadline = ContinuousClock.now + timeout
    let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])
    var buffer = Data()
    var pendingComplete = false
    while true {
        if let range = buffer.range(of: delimiter) {
            let headEnd = buffer.distance(from: buffer.startIndex, to: range.upperBound)
            if headEnd > limit {
                return .failure(.tooLarge)
            }
            let head = Data(buffer[buffer.startIndex..<range.lowerBound])
            let leftover = Data(buffer[range.upperBound...])
            return .success(HeadReadResult(head: head, leftover: leftover, peerComplete: pendingComplete))
        }
        if buffer.count >= limit {
            return .failure(.tooLarge)
        }
        if pendingComplete {
            return .failure(.closed)
        }
        let now = ContinuousClock.now
        guard now < deadline else { return .failure(.timedOut) }
        let remaining = now.duration(to: deadline)
        switch await receiveWithTimeout(client: client, timeout: remaining) {
        case .timedOut:
            return .failure(.timedOut)
        case .failed:
            return .failure(.failed)
        case .eof:
            return .failure(.closed)
        case .data(let data, let isComplete):
            buffer.append(data)
            pendingComplete = isComplete
        }
    }
}

private func receiveWithTimeout(client: ClientSocket, timeout: Duration) async -> TimedReceive {
    await withTaskGroup(of: TimedReceive.self) { group in
        group.addTask {
            switch await client.receive() {
            case .data(let data, let isComplete):
                return .data(data, isComplete)
            case .eof:
                return .eof
            case .failed:
                return .failed
            }
        }
        group.addTask {
            try? await Task.sleep(for: timeout)
            return .timedOut
        }
        guard let first = await group.next() else { return .timedOut }
        group.cancelAll()
        if case .timedOut = first {
            client.cancel()
        }
        return first
    }
}

private func bodyPump(
    client: ClientSocket,
    stream: any PortPreviewStream,
    framing: AuthenticatedLoopbackRelay.BodyFraming,
    initial: Data,
    peerComplete: Bool
) async -> BodyOutcome {
    switch framing {
    case .none:
        return await finishBodyRead(client: client, isComplete: peerComplete)

    case .contentLength(let total):
        var remaining = total
        if !initial.isEmpty {
            do {
                try await stream.write(initial)
            } catch {
                return .writeFailed
            }
            remaining -= UInt64(initial.count)
        }
        while true {
            if remaining == 0 {
                return await finishBodyRead(client: client, isComplete: peerComplete)
            }
            if peerComplete { return .clientClosed }
            switch await client.receive() {
            case .data(let data, let isComplete):
                if UInt64(data.count) > remaining { return .protocolViolation }
                do {
                    try await stream.write(data)
                } catch {
                    return .writeFailed
                }
                remaining -= UInt64(data.count)
                if remaining == 0 {
                    return await finishBodyRead(client: client, isComplete: isComplete)
                }
                if isComplete { return .clientClosed }
            case .eof, .failed:
                return .clientClosed
            }
        }

    case .chunked:
        var parser = ChunkedRequestParser()
        if !initial.isEmpty {
            let step = await forwardChunked(initial, parser: parser, stream: stream)
            parser = step.parser
            if let outcome = step.outcome { return outcome }
            if step.done {
                return await finishBodyRead(client: client, isComplete: peerComplete)
            }
        }
        if peerComplete { return .clientClosed }
        while true {
            switch await client.receive() {
            case .data(let data, let isComplete):
                let step = await forwardChunked(data, parser: parser, stream: stream)
                parser = step.parser
                if let outcome = step.outcome { return outcome }
                if step.done {
                    return await finishBodyRead(client: client, isComplete: isComplete)
                }
                if isComplete { return .clientClosed }
            case .eof, .failed:
                return .clientClosed
            }
        }
    }
}

private func forwardChunked(
    _ data: Data,
    parser: ChunkedRequestParser,
    stream: any PortPreviewStream
) async -> (parser: ChunkedRequestParser, done: Bool, outcome: BodyOutcome?) {
    var working = parser
    let consumed: (forward: Data, leftover: Data)
    do {
        consumed = try working.consume(data)
    } catch {
        return (working, false, .protocolViolation)
    }
    if !consumed.leftover.isEmpty {
        return (working, false, .protocolViolation)
    }
    if !consumed.forward.isEmpty {
        do {
            try await stream.write(consumed.forward)
        } catch {
            return (working, false, .writeFailed)
        }
    }
    return (working, working.isDone, nil)
}

private func finishBodyRead(client: ClientSocket, isComplete: Bool) async -> BodyOutcome {
    if isComplete { return .halfClosed }
    return await monitorClientAfterBody(client: client)
}

private func monitorClientAfterBody(client: ClientSocket) async -> BodyOutcome {
    while true {
        switch await client.receive() {
        case .data:
            return .protocolViolation
        case .eof:
            return .halfClosed
        case .failed:
            return .clientClosed
        }
    }
}

private struct ChunkedRequestParser: Sendable {
    enum ParseError: Error, Equatable, Sendable {
        case malformed
    }

    private enum State: Sendable {
        case sizeLine([UInt8])
        case data(remaining: UInt64)
        case dataTerminator(remaining: Int)
        case trailers([UInt8])
        case done
    }

    private var state: State = .sizeLine([])
    private var trailerBytes = 0
    private static let maxLineBytes = 4096
    private static let maxTrailerBytes = 8192

    var isDone: Bool {
        if case .done = state { return true }
        return false
    }

    mutating func consume(_ input: Data) throws -> (forward: Data, leftover: Data) {
        let bytes = [UInt8](input)
        var index = 0
        var forward = Data()
        forward.reserveCapacity(bytes.count)
        while index < bytes.count {
            switch state {
            case .done:
                return (forward, Data(bytes[index...]))

            case .sizeLine(var line):
                var complete = false
                while index < bytes.count {
                    let byte = bytes[index]
                    line.append(byte)
                    index += 1
                    if line.count > Self.maxLineBytes { throw ParseError.malformed }
                    if line.count >= 2, line[line.count - 2] == 0x0D, line[line.count - 1] == 0x0A {
                        complete = true
                        break
                    }
                }
                if complete {
                    let size = try Self.parseChunkSize(Array(line.dropLast(2)))
                    forward.append(contentsOf: line)
                    state = size == 0 ? .trailers([]) : .data(remaining: size)
                } else {
                    state = .sizeLine(line)
                }

            case .data(var remaining):
                let available = UInt64(bytes.count - index)
                let take = Int(min(remaining, available))
                if take > 0 {
                    forward.append(contentsOf: bytes[index..<(index + take)])
                    index += take
                    remaining -= UInt64(take)
                }
                if remaining == 0 {
                    state = .dataTerminator(remaining: 2)
                } else {
                    state = .data(remaining: remaining)
                }

            case .dataTerminator(var remaining):
                while remaining > 0, index < bytes.count {
                    let byte = bytes[index]
                    let expected: UInt8 = remaining == 2 ? 0x0D : 0x0A
                    guard byte == expected else { throw ParseError.malformed }
                    forward.append(byte)
                    index += 1
                    remaining -= 1
                }
                if remaining == 0 {
                    state = .sizeLine([])
                } else {
                    state = .dataTerminator(remaining: remaining)
                }

            case .trailers(var line):
                var complete = false
                while index < bytes.count {
                    let byte = bytes[index]
                    line.append(byte)
                    index += 1
                    trailerBytes += 1
                    if trailerBytes > Self.maxTrailerBytes { throw ParseError.malformed }
                    if line.count > Self.maxLineBytes { throw ParseError.malformed }
                    if line.count >= 2, line[line.count - 2] == 0x0D, line[line.count - 1] == 0x0A {
                        complete = true
                        break
                    }
                }
                if complete {
                    let content = Array(line.dropLast(2))
                    if content.isEmpty {
                        forward.append(contentsOf: line)
                        state = .done
                    } else {
                        try Self.validateTrailerLine(content)
                        forward.append(contentsOf: line)
                        state = .trailers([])
                    }
                } else {
                    state = .trailers(line)
                }
            }
        }
        return (forward, Data())
    }

    private static func parseChunkSize(_ bytes: [UInt8]) throws -> UInt64 {
        let separator = bytes.firstIndex(of: 0x3B)
        let sizeBytes = separator.map { Array(bytes[..<$0]) } ?? bytes
        if let separator {
            let extensionBytes = bytes[(separator + 1)...]
            guard extensionBytes.allSatisfy({ $0 >= 0x20 && $0 != 0x7F }) else {
                throw ParseError.malformed
            }
        }
        guard !sizeBytes.isEmpty, sizeBytes.count <= 16 else { throw ParseError.malformed }
        var value: UInt64 = 0
        for byte in sizeBytes {
            let digit: UInt64
            switch byte {
            case 0x30...0x39:
                digit = UInt64(byte - 0x30)
            case 0x41...0x46:
                digit = UInt64(byte - 0x41 + 10)
            case 0x61...0x66:
                digit = UInt64(byte - 0x61 + 10)
            default:
                throw ParseError.malformed
            }
            guard value <= (UInt64.max - digit) / 16 else { throw ParseError.malformed }
            value = value * 16 + digit
        }
        return value
    }

    private static func validateTrailerLine(_ line: [UInt8]) throws {
        guard let colon = line.firstIndex(of: 0x3A) else { throw ParseError.malformed }
        let nameBytes = line[..<colon]
        guard !nameBytes.isEmpty else { throw ParseError.malformed }
        for byte in nameBytes where !AuthenticatedLoopbackRelay.isTokenByte(byte) {
            throw ParseError.malformed
        }
        for byte in line[(colon + 1)...] {
            if byte < 0x20 || byte == 0x7F { throw ParseError.malformed }
        }
    }
}

private enum ResponseReadError: Error {
    case headTooLarge
    case earlyEOF
}

private struct ParsedResponseHead {
    let isInterim: Bool
    let forwardedHead: Data
}

private func responsePump(
    client: ClientSocket, stream: any PortPreviewStream
) async -> ResponseOutcome {
    let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])
    var buffer = Data()
    var interimResponses = 0
    while true {
        let read: (head: Data, remainder: Data)?
        do {
            read = try await readResponseHead(
                from: stream, buffer: buffer, delimiter: delimiter,
                maxBytes: AuthenticatedLoopbackRelay.maxResponseHeadBytes)
        } catch {
            await client.sendErrorAndClose(status: 502, reason: "Bad Gateway")
            return .upstreamFailed
        }
        guard let read else {
            await client.sendErrorAndClose(status: 502, reason: "Bad Gateway")
            return .upstreamFailed
        }
        buffer = read.remainder
        guard let parsed = parseResponseHead(read.head) else {
            await client.sendErrorAndClose(status: 502, reason: "Bad Gateway")
            return .upstreamFailed
        }
        if parsed.isInterim {
            interimResponses += 1
            if interimResponses > AuthenticatedLoopbackRelay.maxInterimResponses {
                await client.sendErrorAndClose(status: 502, reason: "Bad Gateway")
                return .upstreamFailed
            }
            do {
                try await client.send(parsed.forwardedHead)
            } catch {
                return .clientWriteFailed
            }
            continue
        }
        do {
            try await client.send(parsed.forwardedHead)
        } catch {
            return .clientWriteFailed
        }
        break
    }
    if !buffer.isEmpty {
        let body = buffer
        buffer = Data()
        do {
            try await client.send(body)
        } catch {
            return .clientWriteFailed
        }
    }
    while true {
        let chunk: Data?
        do {
            chunk = try await stream.read()
        } catch {
            return .upstreamFailed
        }
        guard let chunk else { break }
        if chunk.isEmpty { continue }
        do {
            try await client.send(chunk)
        } catch {
            return .clientWriteFailed
        }
    }
    await client.finish()
    return .completed
}

private func readResponseHead(
    from stream: any PortPreviewStream,
    buffer: Data,
    delimiter: Data,
    maxBytes: Int
) async throws -> (head: Data, remainder: Data)? {
    var local = buffer
    while true {
        if let range = local.range(of: delimiter) {
            let headEnd = local.distance(from: local.startIndex, to: range.upperBound)
            if headEnd > maxBytes { throw ResponseReadError.headTooLarge }
            let head = Data(local[local.startIndex..<range.lowerBound])
            let remainder = Data(local[range.upperBound...])
            return (head, remainder)
        }
        if local.count > maxBytes { throw ResponseReadError.headTooLarge }
        guard let chunk = try await stream.read() else {
            if local.isEmpty { return nil }
            throw ResponseReadError.earlyEOF
        }
        if !chunk.isEmpty { local.append(chunk) }
    }
}

private func parseResponseHead(_ head: Data) -> ParsedResponseHead? {
    guard let text = String(data: head, encoding: .utf8) else { return nil }
    let lines = text.components(separatedBy: "\r\n")
    guard let statusLine = lines.first, !statusLine.isEmpty,
        statusLine.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F })
    else { return nil }
    let parts = statusLine.split(separator: " ", omittingEmptySubsequences: true)
    guard parts.count >= 2, parts[0].hasPrefix("HTTP/"),
        parts[1].count == 3, parts[1].allSatisfy({ $0.isASCII && $0.isNumber }),
        let status = Int(parts[1]), (100...599).contains(status), status != 101
    else { return nil }
    let stripped: Set<String> = [
        "connection", "proxy-connection", "upgrade", "keep-alive", "te",
    ]
    var kept: [String] = []
    for line in lines.dropFirst() {
        if line.isEmpty { return nil }
        guard let colon = line.firstIndex(of: ":") else { return nil }
        let name = String(line[..<colon])
        guard !name.isEmpty, name.unicodeScalars.allSatisfy(AuthenticatedLoopbackRelay.isTokenCharacter)
        else { return nil }
        if stripped.contains(name.lowercased()) { continue }
        let value = line[line.index(after: colon)...]
            .trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        guard !value.unicodeScalars.contains(where: {
            ($0.value < 0x20 && $0.value != 0x09) || $0.value == 0x7F
        }) else { return nil }
        kept.append("\(name): \(value)")
    }
    let isInterim = (100...199).contains(status)
    var out = "\(statusLine)\r\n"
    for line in kept {
        out += line + "\r\n"
    }
    if !isInterim {
        out += "Connection: close\r\n"
    }
    out += "\r\n"
    return ParsedResponseHead(isInterim: isInterim, forwardedHead: Data(out.utf8))
}

