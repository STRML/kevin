import Compression
import Darwin
import Foundation
import Network
import Synchronization
import zlib

/// Encrypted Noise IK (`Noise_IK_25519_ChaChaPoly_SHA256`) bidirectional byte
/// channel over TCP (via `NWConnection` for direct routes or a dialed file
/// descriptor for in-app overlay routes), conforming to `WindowsTerminalExecChannel`.
actor CmuxFastEdgeChannel: WindowsTerminalExecChannel {
    enum StreamBackend: Sendable {
        case network(NWConnection)
        case descriptor(Int32, release: @Sendable () -> Void)
    }

    private struct HandshakeRequest: Encodable {
        let v: Int
        let client: String
        let ts: Int64
        let scriptHash: String
        let compress: Bool
        let compressStream: Bool

        enum CodingKeys: String, CodingKey {
            case v, client, ts, compress
            case scriptHash = "script_hash"
            case compressStream = "compress_stream"
        }
    }

    private struct HandshakeAck: Decodable {
        let v: Int
        let ok: Bool
        let scriptCached: Bool
        let compress: Bool?
        let compressStream: Bool?

        enum CodingKeys: String, CodingKey {
            case v, ok, compress
            case scriptCached = "script_cached"
            case compressStream = "compress_stream"
        }
    }

    /// Persistent raw-deflate (RFC 1951, 32 KB sliding window) inflater for
    /// `Z_SYNC_FLUSH` (`0x02`) S->C frames, reusing dictionary across frames.
    final class StreamInflater: @unchecked Sendable {
        private var stream = z_stream()
        private var initialized = false

        init() throws {
            let status = inflateInit2_(
                &stream,
                -MAX_WBITS,
                ZLIB_VERSION,
                Int32(MemoryLayout<z_stream>.size))
            guard status == Z_OK else {
                throw TransportError.channelFailed(detail: String(localized: "Fast-edge stream inflater init failed."))
            }
            initialized = true
        }

        deinit {
            if initialized {
                inflateEnd(&stream)
            }
        }

        func inflateChunk(_ compressed: Data, maxBytes: Int) throws -> Data {
            guard !compressed.isEmpty else { return Data() }
            let chunkSize = 64 * 1024
            var dst = [UInt8](repeating: 0, count: chunkSize)
            var output = Data()

            try compressed.withUnsafeBytes { rawIn in
                guard let inBase = rawIn.bindMemory(to: Bytef.self).baseAddress else { return }
                stream.next_in = UnsafeMutablePointer(mutating: inBase)
                stream.avail_in = uInt(rawIn.count)

                while true {
                    let prevIn = stream.avail_in
                    var produced = 0
                    let status: Int32 = dst.withUnsafeMutableBufferPointer { dstBuf in
                        stream.next_out = dstBuf.baseAddress
                        stream.avail_out = uInt(chunkSize)
                        let rc = zlib.inflate(&stream, Z_SYNC_FLUSH)
                        produced = chunkSize - Int(stream.avail_out)
                        return rc
                    }
                    if produced > 0 {
                        if output.count + produced > maxBytes {
                            throw TransportError.channelFailed(detail: String(localized: "Fast-edge frame exceeded size limit."))
                        }
                        output.append(contentsOf: dst.prefix(produced))
                    }
                    if status == Z_STREAM_END {
                        break
                    }
                    if status == Z_BUF_ERROR {
                        if stream.avail_in == 0 && produced == 0 {
                            break
                        }
                        if stream.avail_in == prevIn && produced == 0 {
                            throw TransportError.channelFailed(detail: String(localized: "Fast-edge stream decompression stalled."))
                        }
                        continue
                    }
                    guard status == Z_OK else {
                        throw TransportError.channelFailed(detail: String(localized: "Fast-edge stream decompression failed."))
                    }
                    if stream.avail_in == 0 && produced < chunkSize {
                        break
                    }
                }
            }
            return output
        }
    }

    private static let frameTagRaw: UInt8 = 0x00
    private static let frameTagDeflate: UInt8 = 0x01
    private static let frameTagStreamDeflate: UInt8 = 0x02
    private static let compressMinBytes = 512
    private static let maxInflatedFrameBytes = 4 * 1024 * 1024

    static func encodeTransportPayload(_ data: Data, compress: Bool) -> Data {
        guard compress else { return data }
        if data.count >= compressMinBytes,
           let deflated = try? (data as NSData).compressed(using: .zlib) as Data,
           deflated.count + 1 < data.count
        {
            var out = Data(capacity: 1 + deflated.count)
            out.append(frameTagDeflate)
            out.append(deflated)
            return out
        }
        var out = Data(capacity: 1 + data.count)
        out.append(frameTagRaw)
        out.append(data)
        return out
    }

    static func decodeTransportPayload(
        _ frame: Data,
        compress: Bool,
        streamInflater: StreamInflater? = nil
    ) throws -> Data {
        guard compress else { return frame }
        guard let tag = frame.first else {
            throw TransportError.channelFailed(detail: String(localized: "Empty fast-edge transport frame."))
        }
        let body = frame.dropFirst()
        switch tag {
        case frameTagRaw:
            return Data(body)
        case frameTagDeflate:
            return try inflateRawBounded(Data(body), maxBytes: maxInflatedFrameBytes)
        case frameTagStreamDeflate:
            guard let streamInflater else {
                throw TransportError.channelFailed(detail: String(localized: "Unexpected fast-edge stream frame."))
            }
            return try streamInflater.inflateChunk(Data(body), maxBytes: maxInflatedFrameBytes)
        default:
            throw TransportError.channelFailed(detail: String(localized: "Unknown fast-edge transport frame tag."))
        }
    }

    private static func inflateRawBounded(_ compressed: Data, maxBytes: Int) throws -> Data {
        let dummy = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { dummy.deallocate() }
        var stream = compression_stream(
            dst_ptr: dummy,
            dst_size: 0,
            src_ptr: dummy,
            src_size: 0,
            state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw TransportError.channelFailed(detail: String(localized: "Fast-edge decompression init failed."))
        }
        defer { compression_stream_destroy(&stream) }

        let chunkSize = 64 * 1024
        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { dstBuffer.deallocate() }

        var output = Data()
        try compressed.withUnsafeBytes { rawBuf in
            let srcBase = rawBuf.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer(dummy)
            stream.src_ptr = srcBase
            stream.src_size = rawBuf.count
            while true {
                stream.dst_ptr = dstBuffer
                stream.dst_size = chunkSize
                let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = chunkSize - stream.dst_size
                if produced > 0 {
                    if output.count + produced > maxBytes {
                        throw TransportError.channelFailed(detail: String(localized: "Fast-edge frame exceeded size limit."))
                    }
                    output.append(dstBuffer, count: produced)
                }
                if status == COMPRESSION_STATUS_END {
                    break
                }
                if status != COMPRESSION_STATUS_OK {
                    throw TransportError.channelFailed(detail: String(localized: "Fast-edge decompression failed."))
                }
            }
        }
        return output
    }

    private let backend: StreamBackend
    private let ioQueue: DispatchQueue
    private let compressEnabled: Bool
    private let streamInflater: StreamInflater?
    private var txCipher: NoiseIK.CipherState
    private var rxCipher: NoiseIK.CipherState
    private var frameDecoder: NoiseIK.LengthFrameDecoder
    private var pendingPlaintext = Data()
    private var closed = false

    private init(
        backend: StreamBackend,
        ioQueue: DispatchQueue,
        compressEnabled: Bool,
        streamInflater: StreamInflater?,
        txCipher: NoiseIK.CipherState,
        rxCipher: NoiseIK.CipherState,
        frameDecoder: NoiseIK.LengthFrameDecoder,
        initialPlaintext: Data
    ) {
        self.backend = backend
        self.ioQueue = ioQueue
        self.compressEnabled = compressEnabled
        self.streamInflater = streamInflater
        self.txCipher = txCipher
        self.rxCipher = rxCipher
        self.frameDecoder = frameDecoder
        self.pendingPlaintext = initialPlaintext
    }

    /// Connects TCP + completes the 2-RTT Noise IK handshake (including sending
    /// the compressed script payload on a host cache miss) within `timeout`.
    static func connect(
        host: String,
        port: UInt16,
        overlay: OverlayRoute?,
        peer: FastEdgePeer,
        client: String,
        deviceKey: NoiseIK.KeyPair,
        scriptHash: String = CmuxHostLoop.programHash,
        compressedScriptPayload: Data = CmuxHostLoop.compressedPayloadLine,
        timeout: Duration = .milliseconds(1500)
    ) async throws -> CmuxFastEdgeChannel {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        let queue = DispatchQueue(label: "com.samuelreed.kevin.fast-edge.io", qos: .userInitiated)
        let backend: StreamBackend
        if let overlay {
            let remaining = max(.milliseconds(100), ContinuousClock.now.duration(to: deadline))
            let dialed = try await overlay.dial(host, port, remaining)
            var one: Int32 = 1
            _ = setsockopt(dialed.descriptor, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
            backend = .descriptor(dialed.descriptor, release: dialed.release)
        } else {
            let connection = try await openNWConnection(host: host, port: port, queue: queue, until: deadline)
            backend = .network(connection)
        }

        do {
            var initiator = try NoiseIK.Initiator(
                localStatic: deviceKey,
                remoteStaticPublicKey: peer.serverPublicKey)
            let req = HandshakeRequest(
                v: 1,
                client: client,
                ts: Int64(Date().timeIntervalSince1970 * 1000),
                scriptHash: scriptHash,
                compress: true,
                compressStream: true)
            let reqData = try JSONEncoder().encode(req)
            let msg1 = try initiator.writeMessage1(payload: reqData)
            let msg1Frame = try NoiseIK.encodeFrame(msg1)
            try await sendRaw(msg1Frame, over: backend, queue: queue, until: deadline)

            var decoder = NoiseIK.LengthFrameDecoder()
            var msg2Frame: Data?
            var extraFrames: [Data] = []
            while msg2Frame == nil {
                guard let chunk = try await receiveRaw(over: backend, queue: queue, until: deadline),
                      !chunk.isEmpty
                else {
                    throw TransportError.sshUnreachable(detail: String(localized: "Fast-edge connection closed during handshake."))
                }
                let frames = try decoder.push(chunk)
                if let first = frames.first {
                    msg2Frame = first
                    if frames.count > 1 {
                        extraFrames.append(contentsOf: frames.dropFirst())
                    }
                }
            }

            guard let msg2 = msg2Frame else {
                throw TransportError.sshUnreachable(detail: String(localized: "Missing fast-edge handshake response."))
            }
            let result = try initiator.readMessage2(msg2)
            let ack = try JSONDecoder().decode(HandshakeAck.self, from: result.payload)
            guard ack.v == 1, ack.ok else {
                throw TransportError.sshUnreachable(detail: String(localized: "Fast-edge handshake refused."))
            }

            let compressEnabled = ack.compress ?? false
            let streamInflater: StreamInflater? = (compressEnabled && (ack.compressStream ?? false))
                ? try StreamInflater()
                : nil
            var tx = result.txCipher
            var rx = result.rxCipher
            if !ack.scriptCached {
                let encoded = Self.encodeTransportPayload(compressedScriptPayload, compress: compressEnabled)
                let scriptFrame = try NoiseIK.encodeFrame(try tx.encrypt(plaintext: encoded))
                try await sendRaw(scriptFrame, over: backend, queue: queue, until: deadline)
            }

            var initialPlain = Data()
            for frame in extraFrames {
                let decrypted = try rx.decrypt(ciphertext: frame)
                initialPlain.append(
                    try Self.decodeTransportPayload(decrypted, compress: compressEnabled, streamInflater: streamInflater))
            }

            return CmuxFastEdgeChannel(
                backend: backend,
                ioQueue: queue,
                compressEnabled: compressEnabled,
                streamInflater: streamInflater,
                txCipher: tx,
                rxCipher: rx,
                frameDecoder: decoder,
                initialPlaintext: initialPlain)
        } catch {
            Self.closeBackend(backend)
            throw error
        }
    }

    var isOpen: Bool { !closed }

    func write(_ data: Data, timeout: Duration) async throws {
        guard !closed else {
            throw TransportError.sshUnreachable(detail: String(localized: "The fast-edge channel is closed."))
        }
        guard !data.isEmpty else { return }
        let deadline = ContinuousClock.now.advanced(by: timeout)
        let framed: Data
        do {
            let payload = Self.encodeTransportPayload(data, compress: compressEnabled)
            let ct = try txCipher.encrypt(plaintext: payload)
            framed = try NoiseIK.encodeFrame(ct)
        } catch {
            closeNow()
            throw TransportError.channelFailed(detail: String(localized: "Fast-edge encryption failed."))
        }
        do {
            try await Self.sendRaw(framed, over: backend, queue: ioQueue, until: deadline)
        } catch {
            closeNow()
            throw error
        }
    }

    func read(maximumBytes: Int, timeout: Duration) async throws -> Data? {
        if !pendingPlaintext.isEmpty {
            return drainPending(maximumBytes: maximumBytes)
        }
        guard !closed else { return nil }
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while pendingPlaintext.isEmpty {
            guard !closed else { return nil }
            guard let chunk = try await Self.receiveRaw(over: backend, queue: ioQueue, until: deadline) else {
                closeNow()
                return nil
            }
            if chunk.isEmpty { continue }
            do {
                let frames = try frameDecoder.push(chunk)
                for frame in frames {
                    let decrypted = try rxCipher.decrypt(ciphertext: frame)
                    pendingPlaintext.append(
                        try Self.decodeTransportPayload(decrypted, compress: compressEnabled, streamInflater: streamInflater))
                }
            } catch {
                closeNow()
                throw TransportError.channelFailed(detail: String(localized: "Fast-edge decryption failed."))
            }
        }
        return drainPending(maximumBytes: maximumBytes)
    }

    func exitStatus(timeout: Duration) async throws -> Int32 {
        0
    }

    func close(timeout: Duration) async throws {
        closeNow()
    }

    func abandon() {
        closeNow()
    }

    private func drainPending(maximumBytes: Int) -> Data {
        let count = min(max(1, maximumBytes), pendingPlaintext.count)
        let slice = Data(pendingPlaintext.prefix(count))
        pendingPlaintext.removeFirst(count)
        return slice
    }

    private func closeNow() {
        guard !closed else { return }
        closed = true
        Self.closeBackend(backend)
    }

    private static func closeBackend(_ backend: StreamBackend) {
        switch backend {
        case .network(let connection):
            connection.cancel()
        case .descriptor(_, let release):
            release()
        }
    }

    // MARK: - Raw TCP / NWConnection I/O

    private static func openNWConnection(
        host: String,
        port: UInt16,
        queue: DispatchQueue,
        until deadline: ContinuousClock.Instant
    ) async throws -> NWConnection {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw TransportError.sshUnreachable(detail: String(localized: "Invalid fast-edge port."))
        }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        tcp.keepaliveInterval = 2
        tcp.keepaliveCount = 3
        let params = NWParameters(tls: nil, tcp: tcp)
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)

        let gate = Mutex<CheckedContinuation<Void, any Error>?>(nil)
        let finished = Mutex<Bool>(false)
        @Sendable func resolve(_ result: Result<Void, any Error>) {
            let cont: CheckedContinuation<Void, any Error>? = finished.withLock { done in
                guard !done else { return nil }
                done = true
                return gate.withLock { c in
                    defer { c = nil }
                    return c
                }
            }
            cont?.resume(with: result)
        }

        let timeoutTask = Task {
            let remaining = ContinuousClock.now.duration(to: deadline)
            if remaining > .zero {
                try? await Task.sleep(for: remaining)
            }
            connection.cancel()
            resolve(.failure(TransportError.timedOut))
        }
        defer { timeoutTask.cancel() }

        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    let alreadyDone = finished.withLock { done -> Bool in
                        if !done { gate.withLock { $0 = continuation } }
                        return done
                    }
                    if alreadyDone {
                        continuation.resume(throwing: TransportError.timedOut)
                        return
                    }
                    connection.stateUpdateHandler = { state in
                        switch state {
                        case .ready:
                            connection.stateUpdateHandler = nil
                            resolve(.success(()))
                        case .failed(let err):
                            connection.stateUpdateHandler = nil
                            resolve(.failure(TransportError.sshUnreachable(detail: err.localizedDescription)))
                        case .cancelled:
                            connection.stateUpdateHandler = nil
                            resolve(.failure(TransportError.cancelled))
                        default:
                            break
                        }
                    }
                    connection.start(queue: queue)
                }
            } onCancel: {
                connection.cancel()
                resolve(.failure(TransportError.cancelled))
            }
        } catch {
            connection.cancel()
            throw error
        }
        return connection
    }

    private static func sendRaw(
        _ data: Data,
        over backend: StreamBackend,
        queue: DispatchQueue,
        until deadline: ContinuousClock.Instant
    ) async throws {
        switch backend {
        case .network(let connection):
            try await withDeadline(deadline, onTimeout: { connection.cancel() }) {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    connection.send(content: data, completion: .contentProcessed { error in
                        if let error {
                            continuation.resume(throwing: TransportError.sshUnreachable(detail: error.localizedDescription))
                        } else {
                            continuation.resume()
                        }
                    })
                }
            }
        case .descriptor(let fd, _):
            try await withDeadline(deadline, onTimeout: {}) {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    queue.async {
                        var offset = 0
                        let total = data.count
                        let result: Result<Void, any Error> = data.withUnsafeBytes { raw in
                            guard let base = raw.baseAddress else { return .success(()) }
                            while offset < total {
                                if ContinuousClock.now >= deadline {
                                    return .failure(TransportError.timedOut)
                                }
                                let wrote = Darwin.write(fd, base.advanced(by: offset), total - offset)
                                if wrote > 0 {
                                    offset += wrote
                                } else if wrote < 0, errno == EINTR {
                                    continue
                                } else if wrote < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                                    let waitMs = max(1, min(200, Self.remainingMillis(until: deadline)))
                                    _ = Darwin.poll(&pfd, 1, Int32(waitMs))
                                } else {
                                    return .failure(TransportError.sshUnreachable(detail: "Fast-edge write failed (errno \(errno))."))
                                }
                            }
                            return .success(())
                        }
                        continuation.resume(with: result)
                    }
                }
            }
        }
    }

    private static func receiveRaw(
        over backend: StreamBackend,
        queue: DispatchQueue,
        until deadline: ContinuousClock.Instant
    ) async throws -> Data? {
        switch backend {
        case .network(let connection):
            return try await withDeadline(deadline, onTimeout: { connection.cancel() }) {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data?, any Error>) in
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { content, _, isComplete, error in
                        if let error {
                            continuation.resume(throwing: TransportError.sshUnreachable(detail: error.localizedDescription))
                        } else if let content, !content.isEmpty {
                            continuation.resume(returning: content)
                        } else if isComplete {
                            continuation.resume(returning: nil)
                        } else {
                            continuation.resume(returning: Data())
                        }
                    }
                }
            }
        case .descriptor(let fd, _):
            return try await withDeadline(deadline, onTimeout: {}) {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data?, any Error>) in
                    queue.async {
                        var buf = [UInt8](repeating: 0, count: 64 * 1024)
                        while true {
                            if ContinuousClock.now >= deadline {
                                continuation.resume(throwing: TransportError.timedOut)
                                return
                            }
                            let n = Darwin.read(fd, &buf, buf.count)
                            if n > 0 {
                                continuation.resume(returning: Data(buf.prefix(n)))
                                return
                            } else if n == 0 {
                                continuation.resume(returning: nil)
                                return
                            } else if errno == EINTR {
                                continue
                            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                                let waitMs = max(1, min(200, Self.remainingMillis(until: deadline)))
                                _ = Darwin.poll(&pfd, 1, Int32(waitMs))
                            } else {
                                continuation.resume(throwing: TransportError.sshUnreachable(detail: "Fast-edge read failed (errno \(errno))."))
                                return
                            }
                        }
                    }
                }
            }
        }
    }

    private static func remainingMillis(until deadline: ContinuousClock.Instant) -> Int {
        let rem = ContinuousClock.now.duration(to: deadline)
        let c = rem.components
        return max(0, Int(c.seconds * 1000 + c.attoseconds / 1_000_000_000_000_000))
    }

    private static func withDeadline<T: Sendable>(
        _ deadline: ContinuousClock.Instant,
        onTimeout: @escaping @Sendable () -> Void,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let remaining = ContinuousClock.now.duration(to: deadline)
        guard remaining > .zero else {
            onTimeout()
            throw TransportError.timedOut
        }
        return try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: remaining)
                onTimeout()
                throw TransportError.timedOut
            }
            guard let first = try await group.next() else {
                throw TransportError.timedOut
            }
            group.cancelAll()
            return first
        }
    }
}
