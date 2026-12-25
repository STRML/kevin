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

    final class DescriptorBackend: Sendable {
        private struct State {
            var closed = false
            var activeOperations = 0
            var release: (@Sendable () -> Void)?
        }

        let fd: Int32
        private let state: Mutex<State>

        init(fd: Int32, release: @escaping @Sendable () -> Void) {
            self.fd = fd
            self.state = Mutex(State(release: release))
        }

        var isClosed: Bool {
            state.withLock { $0.closed }
        }

        func beginOperation() -> Bool {
            state.withLock { inner in
                guard !inner.closed else { return false }
                inner.activeOperations += 1
                return true
            }
        }

        func endOperation() {
            let finalizer: (closeFD: Bool, release: (@Sendable () -> Void)?) = state.withLock { inner in
                inner.activeOperations -= 1
                guard inner.closed, inner.activeOperations == 0 else {
                    return (false, nil)
                }
                let release = inner.release
                inner.release = nil
                return (true, release)
            }
            if finalizer.closeFD {
                _ = Darwin.close(fd)
                finalizer.release?()
            }
        }

        func close() {
            let action: (shouldShutdown: Bool, closeFD: Bool, release: (@Sendable () -> Void)?) = state.withLock { inner in
                guard !inner.closed else { return (false, false, nil) }
                inner.closed = true
                if inner.activeOperations == 0 {
                    let release = inner.release
                    inner.release = nil
                    return (false, true, release)
                }
                inner.activeOperations += 1
                return (true, false, nil)
            }
            if action.shouldShutdown {
                _ = Darwin.shutdown(fd, SHUT_RDWR)
                endOperation()
            } else if action.closeFD {
                _ = Darwin.close(fd)
                action.release?()
            }
        }
    }

    final class NetworkBackend: Sendable {
        private struct Waiter {
            let id: UUID
            let continuation: CheckedContinuation<Data?, any Error>
        }

        private struct State {
            var bufferedChunks: [Data] = []
            var eof = false
            var terminalError: (any Error)?
            var closed = false
            var receiveInFlight = false
            var waiters: [Waiter] = []
            var registeringWaiters: Set<UUID> = []
            var abortedWaiters: [UUID: any Error] = [:]
        }

        let connection: NWConnection
        private let state = Mutex(State())

        init(connection: NWConnection) {
            self.connection = connection
        }

        func send(_ data: Data, until deadline: ContinuousClock.Instant) async throws {
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else {
                connection.cancel()
                throw TransportError.timedOut
            }
            if Task.isCancelled {
                throw CancellationError()
            }

            let gate = Mutex<CheckedContinuation<Void, any Error>?>(nil)
            let resultBox = Mutex<Result<Void, any Error>?>(nil)
            @Sendable @discardableResult func resolve(_ result: Result<Void, any Error>) -> Bool {
                let outcome: (won: Bool, continuation: CheckedContinuation<Void, any Error>?) = resultBox.withLock { existing in
                    guard existing == nil else { return (false, nil) }
                    existing = result
                    let cont = gate.withLock { current in
                        defer { current = nil }
                        return current
                    }
                    return (true, cont)
                }
                outcome.continuation?.resume(with: result)
                return outcome.won
            }

            let timeoutTask = Task { [connection] in
                do {
                    try await Task.sleep(for: remaining)
                } catch {
                    return
                }
                if resolve(.failure(TransportError.timedOut)) {
                    connection.cancel()
                }
            }
            defer { timeoutTask.cancel() }

            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    let alreadyResolved = resultBox.withLock { existing -> Result<Void, any Error>? in
                        if existing == nil {
                            gate.withLock { $0 = continuation }
                        }
                        return existing
                    }
                    if let alreadyResolved {
                        continuation.resume(with: alreadyResolved)
                        return
                    }
                    connection.send(content: data, completion: .contentProcessed { error in
                        if let error {
                            resolve(.failure(TransportError.sshUnreachable(detail: error.localizedDescription)))
                        } else {
                            resolve(.success(()))
                        }
                    })
                }
            } onCancel: {
                if resolve(.failure(CancellationError())) {
                    connection.cancel()
                }
            }
        }

        func receive(until deadline: ContinuousClock.Instant) async throws -> Data? {
            if Task.isCancelled {
                throw CancellationError()
            }
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else {
                throw TransportError.timedOut
            }

            let waiterID = UUID()
            state.withLock { $0.registeringWaiters.insert(waiterID) }
            defer {
                state.withLock {
                    $0.registeringWaiters.remove(waiterID)
                    _ = $0.abortedWaiters.removeValue(forKey: waiterID)
                }
            }
            let timeoutTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: remaining)
                } catch {
                    return
                }
                self?.failWaiter(id: waiterID, error: TransportError.timedOut)
            }
            defer { timeoutTask.cancel() }

            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data?, any Error>) in
                    enum Immediate {
                        case value(Data?)
                        case error(any Error)
                        case wait(startReceive: Bool)
                    }
                    let action: Immediate = state.withLock { inner in
                        inner.registeringWaiters.remove(waiterID)
                        if let aborted = inner.abortedWaiters.removeValue(forKey: waiterID) {
                            return .error(aborted)
                        }
                        if Task.isCancelled {
                            return .error(CancellationError())
                        }
                        if ContinuousClock.now >= deadline {
                            return .error(TransportError.timedOut)
                        }
                        if !inner.bufferedChunks.isEmpty {
                            return .value(inner.bufferedChunks.removeFirst())
                        }
                        if let error = inner.terminalError {
                            return .error(error)
                        }
                        if inner.eof || inner.closed {
                            return .value(nil)
                        }
                        inner.waiters.append(Waiter(id: waiterID, continuation: continuation))
                        let shouldStart = !inner.receiveInFlight
                        if shouldStart {
                            inner.receiveInFlight = true
                        }
                        return .wait(startReceive: shouldStart)
                    }
                    switch action {
                    case .value(let data):
                        continuation.resume(returning: data)
                    case .error(let error):
                        continuation.resume(throwing: error)
                    case .wait(let startReceive):
                        if startReceive {
                            startNextReceive()
                        }
                    }
                }
            } onCancel: { [weak self] in
                self?.failWaiter(id: waiterID, error: CancellationError())
            }
        }

        func close() {
            let pending: [Waiter] = state.withLock { inner in
                guard !inner.closed else { return [] }
                inner.closed = true
                let drained = inner.waiters
                inner.waiters.removeAll()
                return drained
            }
            connection.cancel()
            for waiter in pending {
                waiter.continuation.resume(returning: nil)
            }
        }

        private func startNextReceive() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] content, _, isComplete, error in
                self?.handleReceiveCompletion(content: content, isComplete: isComplete, error: error)
            }
        }

        private func handleReceiveCompletion(content: Data?, isComplete: Bool, error: NWError?) {
            let delivery: (waiter: Waiter?, result: Result<Data?, any Error>, startAnother: Bool) = state.withLock { inner in
                inner.receiveInFlight = false
                let result: Result<Data?, any Error>
                if let error {
                    let mapped = TransportError.sshUnreachable(detail: error.localizedDescription)
                    result = .failure(mapped)
                    if inner.waiters.isEmpty {
                        inner.terminalError = mapped
                    }
                } else if let content, !content.isEmpty {
                    result = .success(content)
                    if inner.waiters.isEmpty {
                        inner.bufferedChunks.append(content)
                    }
                    if isComplete {
                        inner.eof = true
                    }
                } else if isComplete || inner.closed {
                    result = .success(nil)
                    inner.eof = true
                } else {
                    result = .success(Data())
                }

                let waiter = inner.waiters.isEmpty ? nil : inner.waiters.removeFirst()
                let shouldStartAnother = !inner.waiters.isEmpty && !inner.closed && !inner.eof && inner.terminalError == nil
                if shouldStartAnother {
                    inner.receiveInFlight = true
                }
                return (waiter, result, shouldStartAnother)
            }

            delivery.waiter?.continuation.resume(with: delivery.result)
            if delivery.startAnother {
                startNextReceive()
            }
        }

        private func failWaiter(id: UUID, error: any Error) {
            let waiter: Waiter? = state.withLock { inner in
                if let index = inner.waiters.firstIndex(where: { $0.id == id }) {
                    return inner.waiters.remove(at: index)
                }
                if inner.registeringWaiters.contains(id) {
                    inner.abortedWaiters[id] = error
                }
                return nil
            }
            waiter?.continuation.resume(throwing: error)
        }
    }

    enum ManagedBackend: Sendable {
        case network(NetworkBackend)
        case descriptor(DescriptorBackend)

        func close() {
            switch self {
            case .network(let network):
                network.close()
            case .descriptor(let descriptor):
                descriptor.close()
            }
        }
    }

    private let backend: ManagedBackend
    private let readQueue: DispatchQueue
    private let writeQueue: DispatchQueue
    private let compressEnabled: Bool
    private let streamInflater: StreamInflater?
    private var txCipher: NoiseIK.CipherState
    private var rxCipher: NoiseIK.CipherState
    private var frameDecoder: NoiseIK.LengthFrameDecoder
    private var pendingPlaintext = Data()
    private var lastInboundAt = ContinuousClock.now
    private var closed = false

    private init(
        backend: ManagedBackend,
        readQueue: DispatchQueue,
        writeQueue: DispatchQueue,
        compressEnabled: Bool,
        streamInflater: StreamInflater?,
        txCipher: NoiseIK.CipherState,
        rxCipher: NoiseIK.CipherState,
        frameDecoder: NoiseIK.LengthFrameDecoder,
        initialPlaintext: Data
    ) {
        self.backend = backend
        self.readQueue = readQueue
        self.writeQueue = writeQueue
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
        let readQueue = DispatchQueue(label: "com.samuelreed.kevin.fast-edge.read", qos: .userInitiated)
        let writeQueue = DispatchQueue(label: "com.samuelreed.kevin.fast-edge.write", qos: .userInitiated)
        let backend: ManagedBackend
        if let overlay {
            let remaining = max(.milliseconds(100), ContinuousClock.now.duration(to: deadline))
            let dialed = try await overlay.dial(host, port, remaining)
            let descriptor = DescriptorBackend(fd: dialed.descriptor, release: dialed.release)
            do {
                try Self.setNonBlocking(dialed.descriptor)
            } catch {
                descriptor.close()
                throw error
            }
            var one: Int32 = 1
            _ = setsockopt(dialed.descriptor, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
            backend = .descriptor(descriptor)
        } else {
            let connection = try await openNWConnection(host: host, port: port, queue: readQueue, until: deadline)
            backend = .network(NetworkBackend(connection: connection))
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
            try await sendRaw(msg1Frame, over: backend, queue: writeQueue, until: deadline)

            var decoder = NoiseIK.LengthFrameDecoder()
            var msg2Frame: Data?
            var extraFrames: [Data] = []
            while msg2Frame == nil {
                guard let chunk = try await receiveRaw(over: backend, queue: readQueue, until: deadline),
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
                try await sendRaw(scriptFrame, over: backend, queue: writeQueue, until: deadline)
            }

            var initialPlain = Data()
            for frame in extraFrames {
                let decrypted = try rx.decrypt(ciphertext: frame)
                initialPlain.append(
                    try Self.decodeTransportPayload(decrypted, compress: compressEnabled, streamInflater: streamInflater))
            }

            return CmuxFastEdgeChannel(
                backend: backend,
                readQueue: readQueue,
                writeQueue: writeQueue,
                compressEnabled: compressEnabled,
                streamInflater: streamInflater,
                txCipher: tx,
                rxCipher: rx,
                frameDecoder: decoder,
                initialPlaintext: initialPlain)
        } catch {
            backend.close()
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
            try await Self.sendRaw(framed, over: backend, queue: writeQueue, until: deadline)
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
            let chunk: Data?
            do {
                chunk = try await Self.receiveRaw(over: backend, queue: readQueue, until: deadline)
            } catch TransportError.timedOut {
                if timeout >= CmuxHostLoopSession.silenceLimit
                    || ContinuousClock.now >= lastInboundAt.advanced(by: CmuxHostLoopSession.silenceLimit)
                {
                    closeNow()
                    throw TransportError.timedOut
                }
                return Data()
            }
            guard let chunk else {
                closeNow()
                return nil
            }
            if chunk.isEmpty { continue }
            lastInboundAt = ContinuousClock.now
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
        backend.close()
    }

    // MARK: - Raw TCP / NWConnection I/O

    static func setNonBlocking(_ fd: Int32) throws {
        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        guard flags >= 0, Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw TransportError.sshUnreachable(
                detail: "Fast-edge descriptor non-blocking setup failed (errno \(errno)).")
        }
        var one: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw TransportError.sshUnreachable(
                detail: "Fast-edge descriptor SO_NOSIGPIPE setup failed (errno \(errno)).")
        }
    }

    static func openNWConnection(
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
        let resultBox = Mutex<Result<Void, any Error>?>(nil)
        @Sendable @discardableResult func resolve(_ result: Result<Void, any Error>) -> Bool {
            let outcome: (won: Bool, cont: CheckedContinuation<Void, any Error>?) = resultBox.withLock { existing in
                guard existing == nil else { return (false, nil) }
                existing = result
                let cont = gate.withLock { c in
                    defer { c = nil }
                    return c
                }
                return (true, cont)
            }
            outcome.cont?.resume(with: result)
            return outcome.won
        }

        let timeoutTask = Task {
            let remaining = ContinuousClock.now.duration(to: deadline)
            if remaining > .zero {
                do {
                    try await Task.sleep(for: remaining)
                } catch {
                    return
                }
            }
            if resolve(.failure(TransportError.timedOut)) {
                connection.cancel()
            }
        }
        defer { timeoutTask.cancel() }

        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    let alreadyResolved = resultBox.withLock { existing -> Result<Void, any Error>? in
                        if existing == nil { gate.withLock { $0 = continuation } }
                        return existing
                    }
                    if let alreadyResolved {
                        continuation.resume(with: alreadyResolved)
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
                if resolve(.failure(TransportError.cancelled)) {
                    connection.cancel()
                }
            }
        } catch {
            connection.cancel()
            throw error
        }
        return connection
    }

    static func sendRaw(
        _ data: Data,
        over backend: ManagedBackend,
        queue: DispatchQueue,
        until deadline: ContinuousClock.Instant
    ) async throws {
        switch backend {
        case .network(let network):
            try await network.send(data, until: deadline)
        case .descriptor(let descriptor):
            if Task.isCancelled {
                throw CancellationError()
            }
            let aborted = Mutex<Bool>(false)
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    queue.async {
                        guard descriptor.beginOperation() else {
                            continuation.resume(
                                throwing: TransportError.sshUnreachable(
                                    detail: String(localized: "The fast-edge channel is closed.")))
                            return
                        }
                        defer { descriptor.endOperation() }
                        let fd = descriptor.fd
                        var offset = 0
                        let total = data.count
                        let result: Result<Void, any Error> = data.withUnsafeBytes { raw in
                            guard let base = raw.baseAddress else { return .success(()) }
                            while offset < total {
                                if descriptor.isClosed {
                                    return .failure(TransportError.sshUnreachable(
                                        detail: String(localized: "The fast-edge channel is closed.")))
                                }
                                if aborted.withLock({ $0 }) {
                                    return .failure(CancellationError())
                                }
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
                                    let waitMs = max(1, min(50, Self.remainingMillis(until: deadline)))
                                    let polled = Darwin.poll(&pfd, 1, Int32(waitMs))
                                    if polled < 0 {
                                        if errno == EINTR { continue }
                                        return .failure(TransportError.sshUnreachable(
                                            detail: "Fast-edge write poll failed (errno \(errno))."))
                                    }
                                    if polled > 0, (pfd.revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 {
                                        return .failure(TransportError.sshUnreachable(
                                            detail: "Fast-edge write socket closed (revents \(pfd.revents))."))
                                    }
                                } else {
                                    return .failure(TransportError.sshUnreachable(detail: "Fast-edge write failed (errno \(errno))."))
                                }
                            }
                            return .success(())
                        }
                        continuation.resume(with: result)
                    }
                }
            } onCancel: {
                aborted.withLock { $0 = true }
            }
        }
    }

    static func receiveRaw(
        over backend: ManagedBackend,
        queue: DispatchQueue,
        until deadline: ContinuousClock.Instant
    ) async throws -> Data? {
        switch backend {
        case .network(let network):
            return try await network.receive(until: deadline)
        case .descriptor(let descriptor):
            if Task.isCancelled {
                throw CancellationError()
            }
            let aborted = Mutex<Bool>(false)
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data?, any Error>) in
                    queue.async {
                        guard descriptor.beginOperation() else {
                            continuation.resume(returning: nil)
                            return
                        }
                        defer { descriptor.endOperation() }
                        let fd = descriptor.fd
                        var buf = [UInt8](repeating: 0, count: 64 * 1024)
                        while true {
                            if descriptor.isClosed {
                                continuation.resume(returning: nil)
                                return
                            }
                            if aborted.withLock({ $0 }) {
                                continuation.resume(throwing: CancellationError())
                                return
                            }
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
                                let waitMs = max(1, min(50, Self.remainingMillis(until: deadline)))
                                let polled = Darwin.poll(&pfd, 1, Int32(waitMs))
                                if polled < 0 {
                                    if errno == EINTR { continue }
                                    continuation.resume(
                                        throwing: TransportError.sshUnreachable(
                                            detail: "Fast-edge read poll failed (errno \(errno))."))
                                    return
                                }
                                if polled > 0 {
                                    if (pfd.revents & Int16(POLLERR | POLLNVAL)) != 0 {
                                        continuation.resume(
                                            throwing: TransportError.sshUnreachable(
                                                detail: "Fast-edge read socket error (revents \(pfd.revents))."))
                                        return
                                    }
                                    if (pfd.revents & Int16(POLLHUP)) != 0, (pfd.revents & Int16(POLLIN)) == 0 {
                                        continuation.resume(returning: nil)
                                        return
                                    }
                                }
                            } else {
                                continuation.resume(throwing: TransportError.sshUnreachable(detail: "Fast-edge read failed (errno \(errno))."))
                                return
                            }
                        }
                    }
                }
            } onCancel: {
                aborted.withLock { $0 = true }
            }
        }
    }

    private static func remainingMillis(until deadline: ContinuousClock.Instant) -> Int {
        let rem = ContinuousClock.now.duration(to: deadline)
        let c = rem.components
        return max(0, Int(c.seconds * 1000 + c.attoseconds / 1_000_000_000_000_000))
    }
}
