import Foundation
import Synchronization

/// The execs the host loop runs through.
protocol CmuxHostExec: Sendable {
    /// Runs a `CmuxProbe` script in one bounded exec.
    func runCmuxProbe(_ script: Data) async throws -> GitExecResult

    /// Opens one long exec of `/bin/sh -s` given a `CmuxHostLoop` script. The
    /// channel stays open for the commands that follow it.
    func openCmuxHostLoop(_ script: Data) async throws -> any WindowsTerminalExecChannel
}

/// This install's identity at one Host, and the sizes it set there that are not
/// known to be released. Keep one per Host and hand it to each new connection:
/// its loop then retires the earlier one and clears what that one left. cmux
/// also forgets a size a few seconds after a loop stops renewing it.
final class CmuxViewportLedger: Sendable {
    let client: String
    private let sized = Mutex(Set<CmuxAttachment>())

    init(client: String = UUID().uuidString.lowercased()) {
        self.client = client
    }

    var attachments: Set<CmuxAttachment> {
        sized.withLock { $0 }
    }

    func insert(_ attachment: CmuxAttachment) {
        sized.withLock { _ = $0.insert(attachment) }
    }

    func remove(_ attachment: CmuxAttachment) {
        sized.withLock { _ = $0.remove(attachment) }
    }
}

/// The app's end of one Host's loop: its events, and the commands it takes.
///
/// A command is written once, to the exec and the cmux connection that were
/// there when it was sent. With neither, it is refused; nothing waits to be
/// sent later. One whose caller stops waiting, by its reply limit or by
/// cancellation, is dropped if still unwritten. One being written then takes
/// the exec with it, and the Host refuses one past its deadline. A detach and a
/// clear only give a size back, so they are sent and carried out however late.
actor CmuxHostLoopSession {
    static let pingInterval = Duration.seconds(5)
    /// A loop silent this long is taken for lost.
    static let silenceLimit = Duration.seconds(12)
    static let replyLimit = Duration.seconds(10)
    /// The most commands that may await an answer at once.
    static let pendingLimit = 128
    private static let closeTimeout = Duration.seconds(2)
    private static let outboundLivenessMin = Duration.milliseconds(7000)
    private static let outboundLivenessMax = Duration.seconds(8)
    private static let defaultRTT = Duration.milliseconds(250)
    private static let maxRTTSample = Duration.seconds(60)
    /// How much of the reply limit the Host has to act in, so that it stops first.
    private static let hostShare = 0.95
    /// What an old reading of the Host's clock gives up each second, more than two clocks drift.
    private static let clockDrift = 0.001
    /// What a command that must start by a time has to reach the Host in, beyond that time.
    private static let transitAllowance = Duration.seconds(1)

    private struct Pending {
        let command: CmuxCommand
        let continuation: CheckedContinuation<CmuxReply, any Error>?
        var timeout: Task<Void, Never>?
        var sentAt: ContinuousClock.Instant?
    }

    private struct Outgoing {
        /// Nil for a ping.
        let id: Int?
        let line: Data
        /// When its sender stops waiting; nil for a line that is sent however late.
        let expiry: ContinuousClock.Instant?
        /// A line not started by then is dropped. One started keeps its write time.
        var sendBy: ContinuousClock.Instant?
        var cancellation: CmuxCancellation?
        /// Set by the caller to take back a line that has not started out. One
        /// started is left to finish whole, so the channel never sees half a line.
        var withdrawal: CmuxCancellation?
        /// True for the one-shot cache-miss script payload (not a ping).
        var isBootstrapPayload = false
    }

    private struct HostClock {
        /// The Host's clock less this session's.
        let offset: Double
        let readAt: Double

        func offset(at time: Double) -> Double {
            offset - (time - readAt) * clockDrift
        }
    }

    private struct ProbeWaiter {
        let continuation: CheckedContinuation<Bool, Never>
        let timeout: Task<Void, Never>
    }

    private final class Live {
        let id = UUID()
        let channel: any WindowsTerminalExecChannel
        let disposition = CmuxStreamDisposition()
        /// Nil while cmux is not answering the loop.
        var generation: Int?
        /// As the least delayed line of late gave it.
        var hostClock: HostClock?
        /// The attachment that stands for each surface.
        var attached: [String: CmuxAttachment] = [:]
        /// Attachments with a full-frame `settle` requested after a wire-delta decode failure.
        var gridResyncPending: Set<CmuxAttachment> = []
        var pending: [Int: Pending] = [:]
        /// Sent, and given up on before their answers: what one did still counts.
        var abandoned: [Int: CmuxCommand] = [:]
        var lastID = 0
        var unwritten: [Outgoing] = []
        var isWriting = false
        var writing: (id: Int?, task: Task<Void, any Error>)?
        var pinging: Task<Void, Never>?
        var probeWaiters: [UUID: ProbeWaiter] = [:]
        var lastPingSentAt: ContinuousClock.Instant?
        var lastInboundAt: ContinuousClock.Instant?
        var awaitingOutboundResponseSince: ContinuousClock.Instant?
        var outboundLivenessTask: Task<Void, Never>?

        init(channel: any WindowsTerminalExecChannel) {
            self.channel = channel
        }

        func nextID() -> Int {
            lastID += 1
            return lastID
        }

        func forget(_ attachment: CmuxAttachment) {
            if attached[attachment.surfaceID] == attachment { attached[attachment.surfaceID] = nil }
        }
    }

    private let exec: any CmuxHostExec
    private let viewports: CmuxViewportLedger
    private let pingInterval: Duration
    private let silenceLimit: Duration
    private let replyLimit: Duration
    private let now: @Sendable () -> ContinuousClock.Instant
    private let epoch: ContinuousClock.Instant
    private var live: Live?
    private var openings = 0
    /// Done when the latest `events()` call has, which the next one waits for.
    private var latestOpening: Task<Void, Never>?
    /// Done when every channel being closed is.
    private var closing: Task<Void, Never>?
    private(set) var smoothedRTT: Duration?
    private nonisolated let latencyBox = Mutex<Duration?>(nil)
    private let logSpool: AppLogSpool

    /// Most recent smoothed round-trip latency observed on the active loop.
    nonisolated var latency: Duration? { latencyBox.withLock { $0 } }

    /// Actor-isolated alias for the active loop's smoothed round-trip latency.
    var currentLatency: Duration? { smoothedRTT }

    init(
        exec: any CmuxHostExec,
        viewports: CmuxViewportLedger = CmuxViewportLedger(),
        pingInterval: Duration = pingInterval,
        silenceLimit: Duration = silenceLimit,
        replyLimit: Duration = replyLimit,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        logSpool: AppLogSpool = .shared
    ) {
        self.exec = exec
        self.viewports = viewports
        self.pingInterval = pingInterval
        self.silenceLimit = silenceLimit
        self.replyLimit = replyLimit
        self.now = now
        self.epoch = now()
        self.logSpool = logSpool
    }

    var pendingCount: Int { live?.pending.count ?? 0 }

    private var elapsed: Double { (now() - epoch) / .seconds(1) }

    /// Starts the loop, replacing any earlier one. The stream ends when the
    /// exec does and throws when it fails or goes silent. Cancelling it, or
    /// letting go of it, closes the exec, which has the loop release every size
    /// it set. A screen not yet read is replaced by its attachment's next one.
    func events() async throws -> AsyncThrowingStream<CmuxEvent, any Error> {
        openings += 1
        let opening = openings
        // One exec is launched at a time, once the one before it is closed. A
        // loop retires whichever of its client started before it, so one
        // launched late would retire its own replacement.
        let earlier = latestOpening
        let (finished, finish) = AsyncStream.makeStream(of: Never.self)
        latestOpening = Task { for await _ in finished {} }
        defer { finish.finish() }
        await earlier?.value
        if let live { await closeIntentionally(live.id) }
        await closing?.value
        guard isWanted(opening) else { throw CancellationError() }
        let script = CmuxHostLoop.cachedScript(.loop, client: viewports.client)
        let channel = try await exec.openCmuxHostLoop(Data(script.utf8))
        guard isWanted(opening) else {
            await shut(channel)
            throw CancellationError()
        }
        let next = Live(channel: channel)
        live = next
        return stream(from: channel, id: next.id, disposition: next.disposition)
    }

    /// Ends the loop. Commands already written end as unknown.
    func stop() async {
        openings += 1
        if let live { await closeIntentionally(live.id) }
    }

    /// Proves the live host loop responds within `timeout` by sending an
    /// immediate ping and waiting for any inbound frame. Returns `false` if no
    /// loop is live, the loop ends, or `timeout` elapses silently.
    func probe(timeout: Duration = .milliseconds(1500)) async -> Bool {
        guard let current = live else { return false }
        let session = current.id
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled, let live = self.live, live.id == session else {
                    continuation.resume(returning: false)
                    return
                }
                let timeoutTask = Task { [weak self] in
                    guard (try? await Task.sleep(for: timeout)) != nil else { return }
                    await self?.expireProbe(waiterID, of: session)
                }
                live.probeWaiters[waiterID] = ProbeWaiter(continuation: continuation, timeout: timeoutTask)
                self.ping(session)
            }
        } onCancel: {
            Task { await self.expireProbe(waiterID, of: session) }
        }
    }

    private func expireProbe(_ id: UUID, of session: UUID) {
        guard let current = live, current.id == session,
              let waiter = current.probeWaiters.removeValue(forKey: id)
        else { return }
        waiter.timeout.cancel()
        waiter.continuation.resume(returning: false)
    }

    private func isWanted(_ opening: Int) -> Bool {
        opening == openings && !Task.isCancelled
    }

    private func closeIntentionally(_ session: UUID) async {
        guard let current = live, current.id == session else { return }
        current.disposition.markIntentionallyClosed()
        await close(session)
    }

    private func close(_ session: UUID) async {
        guard let current = live, current.id == session else { return }
        end(session)
        await shut(current.channel)
    }

    private func beginShut(_ channel: any WindowsTerminalExecChannel) -> Task<Void, Never> {
        let earlier = closing
        let next = Task {
            await earlier?.value
            try? await channel.close(timeout: Self.closeTimeout)
        }
        closing = next
        return next
    }

    private func shut(_ channel: any WindowsTerminalExecChannel) async {
        await beginShut(channel).value
    }

    /// Sends one command and waits for the loop's answer. `generation` pins it
    /// to the cmux connection the caller saw; nil takes the current one. A
    /// cancelled call throws `CancellationError` when nothing was sent, and
    /// `deliveryUnknown` when the command may already be on its way, as a
    /// detach or a clear always may.
    @discardableResult
    func send(
        _ command: CmuxCommand, generation: Int? = nil, withdrawal: CmuxCancellation? = nil
    ) async throws -> CmuxReply {
        if !command.isRelease { try Task.checkCancellation() }
        guard let current = live, let now = current.generation else {
            if case .clearViewport(let attachment) = command {
                return CmuxReply(surfaceID: attachment.surfaceID)
            }
            AppLog.event(.error, .cmux, "cmux command failed: host loop not connected", fields: ["command": "\(command)"])
            throw CmuxFailure.notConnected
        }
        if let generation, generation != now {
            AppLog.event(
                .warn, .cmux, "cmux command refused: stale connection generation",
                fields: ["command": "\(command)", "requestedGen": "\(generation)", "liveGen": "\(now)"])
            throw Self.refusal(.stale, "The command was for an earlier cmux connection")
        }
        if let attachment = command.attachmentThatMustStand,
            current.attached[attachment.surfaceID] != attachment
        {
            AppLog.event(
                .error, .cmux, "cmux pane unreachable: surface is not attached",
                fields: [
                    "command": "\(command)",
                    "surface": attachment.surfaceID,
                    "attachedCount": "\(current.attached.count)",
                ])
            throw Self.refusal(.notAttached, "The terminal is not attached")
        }
        guard command.isRelease || current.pending.count < Self.pendingLimit else {
            AppLog.event(
                .warn, .cmux, "cmux command refused: pending command queue full",
                fields: ["command": "\(command)", "pendingCount": "\(current.pending.count)"])
            throw Self.refusal(.busy, "Too many commands are waiting")
        }
        let session = current.id
        let id = current.nextID()
        let cancellation = command.isRelease ? nil : CmuxCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                enqueue(
                    command, id: id, on: current, generation: now, cancellation: cancellation,
                    withdrawal: withdrawal, continuation: continuation)
            }
        } onCancel: {
            cancellation?.cancel()
            Task { await self.withdraw(id, of: session, unsent: CancellationError()) }
        }
    }

    private static func refusal(_ code: CmuxCommandError.Code, _ message: String) -> CmuxFailure {
        .command(CmuxCommandError(code: code, message: message))
    }

    private func enqueue(
        _ command: CmuxCommand, id: Int, on current: Live, generation: Int,
        cancellation: CmuxCancellation? = nil, withdrawal: CmuxCancellation? = nil,
        continuation: CheckedContinuation<CmuxReply, any Error>? = nil
    ) {
        if cancellation?.isCancelled == true || withdrawal?.isCancelled == true {
            continuation?.resume(throwing: CancellationError())
            return
        }
        // Without the Host's clock a command could not be given a deadline.
        guard let clock = current.hostClock else {
            continuation?.resume(throwing: CmuxFailure.notConnected)
            return
        }
        let time = elapsed
        var window = replyLimit / .seconds(1) * Self.hostShare
        if let sendBy = command.sendBy {
            let left = max(now().duration(to: sendBy), .zero) + Self.transitAllowance
            window = min(window, left / .seconds(1))
        }
        let deadline = time + clock.offset(at: time) + window
        let line: Data
        do {
            line = try command.line(id: id, generation: generation, deadline: deadline)
        } catch {
            continuation?.resume(throwing: error)
            return
        }
        if case .viewport(let attachment, _, _, _) = command { viewports.insert(attachment) }
        current.pending[id] = Pending(command: command, continuation: continuation)
        let session = current.id
        current.pending[id]?.timeout = Task { [weak self, replyLimit] in
            guard (try? await Task.sleep(for: replyLimit)) != nil else { return }
            await self?.withdraw(id, of: session, unsent: CmuxFailure.notConnected)
        }
        let expiry = command.isRelease ? nil : now().advanced(by: replyLimit)
        write(
            Outgoing(
                id: id, line: line, expiry: expiry, sendBy: command.sendBy, cancellation: cancellation,
                withdrawal: withdrawal),
            to: current)
    }

    /// Writes one line at a time, so the Host reads them in the order sent and
    /// a line can still be withdrawn until its turn.
    private func write(_ outgoing: Outgoing, to current: Live) {
        current.unwritten.append(outgoing)
        guard !current.isWriting else { return }
        current.isWriting = true
        let session = current.id
        Task { await drain(session) }
    }

    private func drain(_ session: UUID) async {
        while let current = live, current.id == session, !current.unwritten.isEmpty {
            let next = current.unwritten.removeFirst()
            let remaining = next.expiry.map { now().duration(to: $0) } ?? replyLimit
            let isCancelled = next.cancellation?.isCancelled == true || next.withdrawal?.isCancelled == true
            let isStale = next.sendBy.map { now() >= $0 } ?? false
            if isCancelled || isStale || remaining <= .zero {
                let unsent: any Error = isCancelled ? CancellationError() : CmuxFailure.notConnected
                if let id = next.id { resolve(id, of: session, with: .failure(unsent)) }
                continue
            }
            let writeStartedAt = ContinuousClock.now
            if let id = next.id {
                current.pending[id]?.sentAt = writeStartedAt
            } else if !next.isBootstrapPayload {
                current.lastPingSentAt = writeStartedAt
            }
            let writing = Task { [channel = current.channel] in
                try await channel.write(next.line, timeout: remaining)
            }
            current.writing = (next.id, writing)
            do {
                try await writing.value
            } catch {
                if let id = next.id { resolve(id, of: session, with: .failure(CmuxFailure.deliveryUnknown)) }
                // Part of the line may have gone, and the next would be read as its rest.
                await close(session)
                return
            }
            current.writing = nil
            if let current = live, current.id == session {
                let alreadyAnsweredByInbound = current.lastInboundAt.map { $0 >= writeStartedAt } ?? false
                if !alreadyAnsweredByInbound {
                    let expectsReply = next.id.map { current.pending[$0] != nil }
                        ?? (current.lastPingSentAt == writeStartedAt)
                    if expectsReply {
                        armOutboundLivenessIfNeeded(on: current)
                    }
                }
            }
        }
        if let current = live, current.id == session { current.isWriting = false }
    }

    /// Gives up on a command whose caller will wait no longer. A release stays
    /// on its way.
    private func withdraw(_ id: Int, of session: UUID, unsent: any Error) {
        guard let current = live, current.id == session, let command = current.pending[id]?.command
        else { return }
        if !command.isRelease {
            if let waiting = current.unwritten.firstIndex(where: { $0.id == id }) {
                current.unwritten.remove(at: waiting)
                resolve(id, of: session, with: .failure(unsent))
                return
            }
            if current.writing?.id == id { current.writing?.task.cancel() }
        }
        current.abandoned[id] = command
        resolve(id, of: session, with: .failure(CmuxFailure.deliveryUnknown))
    }

    private func resolve(_ id: Int, of session: UUID, with result: Result<CmuxReply, any Error>) {
        guard let current = live, current.id == session,
            let pending = current.pending.removeValue(forKey: id)
        else { return }
        pending.timeout?.cancel()
        pending.continuation?.resume(with: result)
    }

    private func pings(_ session: UUID) -> Task<Void, Never> {
        Task { [weak self, pingInterval] in
            while (try? await Task.sleep(for: pingInterval)) != nil {
                await self?.ping(session)
            }
        }
    }

    private func supplyScriptPayload(of session: UUID) {
        guard let current = live, current.id == session else { return }
        let expiry = now().advanced(by: replyLimit)
        write(
            Outgoing(id: nil, line: CmuxHostLoop.compressedPayloadLine, expiry: expiry, isBootstrapPayload: true),
            to: current)
    }

    private func requestGridResync(for attachments: [CmuxAttachment], of session: UUID) {
        guard let current = live, current.id == session,
              let generation = current.generation,
              current.hostClock != nil
        else { return }
        for attachment in attachments {
            guard current.attached[attachment.surfaceID] == attachment else { continue }
            guard current.gridResyncPending.insert(attachment).inserted else { continue }
            guard current.pending.count < Self.pendingLimit else {
                current.gridResyncPending.remove(attachment)
                continue
            }
            AppLog.event(
                .warn, .cmux, "cmux grid decode failed; requesting full-frame settle",
                fields: ["surface": attachment.surfaceID])
            enqueue(.settle(attachment), id: current.nextID(), on: current, generation: generation)
        }
    }

    private func ping(_ session: UUID) {
        guard let current = live, current.id == session,
            !current.unwritten.contains(where: { $0.id == nil })
        else { return }
        let expiry = now().advanced(by: replyLimit)
        write(Outgoing(id: nil, line: CmuxCommand.ping, expiry: expiry), to: current)
    }

    private func stream(
        from channel: any WindowsTerminalExecChannel, id: UUID, disposition: CmuxStreamDisposition
    ) -> AsyncThrowingStream<CmuxEvent, any Error> {
        let queue = CmuxEventQueue()
        let logSpool = self.logSpool
        Task { [weak self, silenceLimit, logSpool, disposition] in
            var reader = CmuxHostLoop.Reader(gridDecoder: { line, previous in
                do {
                    return try CmuxGrid.decodeWireEnvelope(from: line, previous: previous as? CmuxGrid)
                } catch {
                    AppLog.event(
                        .warn, .cmux, "cmux grid wire envelope decode failed",
                        fields: ["error": AppLog.describeError(error)],
                        to: logSpool)
                    return nil
                }
            })
            var failure: (any Error)?
            do {
                while true {
                    let readTimeout = await self?.activeReadTimeout(of: id) ?? silenceLimit
                    guard let bytes = try await channel.read(maximumBytes: 64 * 1024, timeout: readTimeout) else {
                        break
                    }
                    if !bytes.isEmpty { await self?.noteBytesReceived(of: id) }
                    let events = reader.read(bytes)
                    if reader.takeNeedsScriptPayload() {
                        await self?.supplyScriptPayload(of: id)
                    }
                    let resyncAttachments = reader.takeGridResyncAttachments()
                    if !resyncAttachments.isEmpty {
                        await self?.requestGridResync(for: resyncAttachments, of: id)
                    }
                    if let time = reader.takeHostTime() { await self?.observe(hostTime: time, of: id) }
                    for event in events {
                        guard let told = await self?.receive(event, of: id) else { continue }
                        await queue.put(told)
                    }
                }
            } catch {
                failure = error
            }
            let closingTask = await self?.finishStream(of: id)
            let (outboundExpired, intentionallyClosed) = disposition.take()
            if failure == nil, outboundExpired {
                failure = TransportError.timedOut
            }
            if intentionallyClosed && !outboundExpired {
                failure = nil
            } else if let streamFailure = failure, !(streamFailure is CancellationError) {
                if !outboundExpired && Self.isExpectedSuspensionDrop(streamFailure) {
                    AppLog.event(
                        .info, .cmux, "cmux host loop stream dropped (suspension/channel closed)",
                        fields: [
                            "error": AppLog.describeError(streamFailure),
                        ],
                        to: logSpool)
                } else {
                    AppLog.event(
                        .error, .cmux, "cmux host loop stream ended with error",
                        fields: [
                            "outboundExpired": "\(outboundExpired)",
                            "error": AppLog.describeError(streamFailure),
                        ],
                        to: logSpool)
                }
            }
            if let closingTask {
                await closingTask.value
            } else {
                try? await channel.close(timeout: Self.closeTimeout)
            }
            await queue.finish(throwing: failure)
        }
        let lease = CmuxStreamLease { [weak self, disposition] in
            Task {
                if let self {
                    await self.closeIntentionally(id)
                } else {
                    disposition.markIntentionallyClosed()
                }
                // A read in flight ends with its channel.
                try? await channel.close(timeout: Self.closeTimeout)
                await queue.finish(throwing: nil)
            }
        }
        return AsyncThrowingStream(unfolding: {
            try await withTaskCancellationHandler {
                try await queue.next()
            } onCancel: {
                lease.release()
            }
        })
    }

    private static func isExpectedSuspensionDrop(_ error: any Error) -> Bool {
        if let transportError = error as? TransportError,
            case .channelFailed = transportError
        {
            return true
        }
        let described = String(describing: error)
        return described == "connectionInvalidated"
            || described == "channelFailed"
            || described.hasPrefix("channelFailed(")
    }

    private func noteBytesReceived(of session: UUID) {
        guard let current = live, current.id == session else { return }
        current.lastInboundAt = ContinuousClock.now
        current.awaitingOutboundResponseSince = nil
        current.outboundLivenessTask?.cancel()
        current.outboundLivenessTask = nil
        guard !current.probeWaiters.isEmpty else { return }
        let waiters = current.probeWaiters
        current.probeWaiters.removeAll()
        for waiter in waiters.values {
            waiter.timeout.cancel()
            waiter.continuation.resume(returning: true)
        }
    }

    private func recordRTTSample(_ sample: Duration) {
        let clamped = min(max(sample, .zero), Self.maxRTTSample)
        if let existing = smoothedRTT {
            smoothedRTT = (existing * 3 + clamped) / 4
        } else {
            smoothedRTT = clamped
        }
        latencyBox.withLock { $0 = smoothedRTT }
    }

    private func outboundLivenessWindow() -> Duration {
        let rtt = smoothedRTT ?? Self.defaultRTT
        let adaptive = min(Self.outboundLivenessMax, max(Self.outboundLivenessMin, rtt * 6))
        return min(silenceLimit, adaptive)
    }

    private func activeReadTimeout(of session: UUID) -> Duration {
        guard let current = live, current.id == session,
            let awaitingSince = current.awaitingOutboundResponseSince
        else {
            return silenceLimit
        }
        let window = outboundLivenessWindow()
        let deadline = awaitingSince.advanced(by: window)
        let remaining = max(.milliseconds(1), ContinuousClock.now.duration(to: deadline))
        return min(silenceLimit, remaining)
    }

    private func armOutboundLivenessIfNeeded(on current: Live) {
        guard current.awaitingOutboundResponseSince == nil else { return }
        let window = outboundLivenessWindow()
        current.awaitingOutboundResponseSince = ContinuousClock.now
        let session = current.id
        current.outboundLivenessTask = Task { [weak self] in
            do {
                try await Task.sleep(for: window)
            } catch {
                return
            }
            await self?.expireOutboundLiveness(of: session)
        }
    }

    private func expireOutboundLiveness(of session: UUID) async {
        guard let current = live, current.id == session,
            current.awaitingOutboundResponseSince != nil
        else { return }
        current.disposition.markOutboundExpired()
        await close(session)
    }

    private func finishStream(of session: UUID) -> Task<Void, Never>? {
        guard let current = live, current.id == session else { return nil }
        end(session)
        return beginShut(current.channel)
    }

    private func observe(hostTime: Double, of session: UUID) {
        guard let current = live, current.id == session else { return }
        let time = elapsed
        let held = current.hostClock?.offset(at: time) ?? -.infinity
        current.hostClock = HostClock(offset: max(held, hostTime - time), readAt: time)
    }

    /// Notes what an event changes, and gives what the caller is told of it.
    private func receive(_ event: CmuxEvent, of session: UUID) -> CmuxEvent? {
        guard let current = live, current.id == session else { return nil }
        // Until the loop speaks, the shell may still be reading its input.
        if current.pinging == nil { current.pinging = pings(session) }
        switch event {
        case .connected(let generation, _):
            current.generation = generation
            current.attached = [:]
            current.gridResyncPending.removeAll()
            for attachment in viewports.attachments {
                guard current.pending.count < Self.pendingLimit else { break }
                enqueue(.clearViewport(attachment), id: current.nextID(), on: current, generation: generation)
            }
        case .unavailable:
            AppLog.event(.warn, .cmux, "cmux host loop reported unavailable")
            current.generation = nil
            current.attached = [:]
            current.gridResyncPending.removeAll()
        case .detached(_, let attachment, let reason):
            current.forget(attachment)
            current.gridResyncPending.remove(attachment)
            // The pane, or the Mac, has dropped its size with it.
            if reason != .disconnected { viewports.remove(attachment) }
        case .result(let id, let result):
            if let sentAt = current.pending[id]?.sentAt {
                recordRTTSample(sentAt.duration(to: .now))
            }
            if let late = current.abandoned.removeValue(forKey: id) {
                return settle(result, ofAbandoned: late, on: current)
            }
            if let command = current.pending[id]?.command {
                if case .failure(let cmdError) = result {
                    AppLog.event(
                        .error, .cmux, "cmux host command failed",
                        fields: [
                            "command": "\(command)",
                            "errorCode": "\(cmdError.code)",
                            "errorMessage": cmdError.message,
                        ])
                }
                note(result, of: command, on: current)
            }
            resolve(id, of: session, with: result.mapError(Self.failure))
            return nil
        case .alive:
            if let pingSentAt = current.lastPingSentAt {
                current.lastPingSentAt = nil
                recordRTTSample(pingSentAt.duration(to: .now))
            }
            // A view of a pane tells a quiet link from a dead one by these.
            break
        case .inventory(let generation, _):
            guard generation == current.generation else { return nil }
        case .grid(let frame):
            if frame.decodedGrid != nil {
                current.gridResyncPending.remove(frame.attachment)
            }
        case .viewportLost:
            break
        }
        return event
    }

    /// An attach nobody waits for is undone. The Host has by then replaced
    /// whatever stood for the surface, which its owner is told.
    private func settle(
        _ result: Result<CmuxReply, CmuxCommandError>, ofAbandoned command: CmuxCommand, on current: Live
    ) -> CmuxEvent? {
        guard command.isAttach, let attachment = (try? result.get())?.attachment,
            let generation = current.generation
        else {
            note(result, of: command, on: current)
            return nil
        }
        if (try? result.get())?.viewportApplied == true { viewports.insert(attachment) }
        let replaced = current.attached.removeValue(forKey: attachment.surfaceID)
        enqueue(.detach(attachment), id: current.nextID(), on: current, generation: generation)
        return replaced.map { .detached(generation: generation, attachment: $0, reason: .closed) }
    }

    private static func failure(_ error: CmuxCommandError) -> CmuxFailure {
        error.code == .unknownDelivery ? .deliveryUnknown : .command(error)
    }

    private func note(_ result: Result<CmuxReply, CmuxCommandError>, of command: CmuxCommand, on current: Live) {
        let reply = try? result.get()
        switch command {
        case .attach, .attachWithViewport:
            guard let attachment = reply?.attachment else { return }
            if reply?.viewportApplied == true { viewports.insert(attachment) }
            current.attached[attachment.surfaceID] = attachment
        case .detach(let attachment):
            current.forget(attachment)
            if reply?.sizeReleased == true { viewports.remove(attachment) }
        case .clearViewport(let attachment):
            // Cleared, or the host permanently rejected this attachment so retrying on reconnect is futile.
            if reply != nil || result.isTerminalClearError { viewports.remove(attachment) }
        case .closeSurface(let attachment, _):
            guard reply != nil else { return }
            current.forget(attachment)
            viewports.remove(attachment)
        case .settle(let attachment):
            if case .failure = result {
                current.gridResyncPending.remove(attachment)
            }
        case .refresh, .input, .key, .viewport, .scroll, .click, .wheel, .createTerminal, .createWorkspace, .closeWorkspace,
            .acpmuxRead, .acpmuxPrompt, .acpmuxCancel, .feedList, .feedReply:
            break
        }
    }

    private func end(_ session: UUID) {
        guard let current = live, current.id == session else { return }
        live = nil
        current.pinging?.cancel()
        current.outboundLivenessTask?.cancel()
        current.outboundLivenessTask = nil
        current.awaitingOutboundResponseSince = nil
        current.writing?.task.cancel()
        smoothedRTT = nil
        latencyBox.withLock { $0 = nil }
        let unwritten = Set(current.unwritten.compactMap(\.id))
        for (id, pending) in current.pending {
            pending.timeout?.cancel()
            let failure: CmuxFailure = unwritten.contains(id) ? .notConnected : .deliveryUnknown
            pending.continuation?.resume(throwing: failure)
        }
        current.pending = [:]
        current.unwritten = []
        for waiter in current.probeWaiters.values {
            waiter.timeout.cancel()
            waiter.continuation.resume(returning: false)
        }
        current.probeWaiters.removeAll()
    }
}

/// Set the moment a sender's task is cancelled, ahead of the actor hearing of it,
/// or when a caller takes back a command that has not started out.
final class CmuxCancellation: Sendable {
    private let cancelled = Mutex(false)

    var isCancelled: Bool { cancelled.withLock { $0 } }

    func cancel() {
        cancelled.withLock { $0 = true }
    }
}

/// Events waiting for their reader. A screen replaces the one still waiting for
/// its surface, and goes with its attachment or its connection; an inventory
/// replaces the one before it. So a slow reader holds a bounded number of
/// screens. Nothing else is dropped.
private actor CmuxEventQueue {
    private var waiting: [CmuxEvent] = []
    private var reader: CheckedContinuation<CmuxEvent?, any Error>?
    private var isFinished = false
    private var failure: (any Error)?

    func put(_ event: CmuxEvent) {
        guard !isFinished else { return }
        if let reader {
            self.reader = nil
            reader.resume(returning: event)
            return
        }
        switch event {
        case .grid(let frame):
            if let index = waiting.firstIndex(where: { $0.screen?.attachment == frame.attachment }) {
                waiting[index] = event
                return
            }
            waiting.removeAll { $0.screen?.surfaceID == frame.surfaceID }
        case .detached(_, let attachment, _):
            waiting.removeAll { $0.screen?.attachment == attachment }
        case .connected, .unavailable:
            waiting.removeAll { $0.screen != nil }
        case .inventory(let generation, let inventory):
            if let index = waiting.firstIndex(where: { if case .inventory = $0 { true } else { false } }),
               case .inventory(let oldGeneration, let previous) = waiting.remove(at: index),
               oldGeneration == generation {
                waiting.append(.inventory(generation: generation, inventory.replacing(previous)))
                return
            }
        case .alive:
            waiting.removeAll { if case .alive = $0 { true } else { false } }
        case .viewportLost, .result:
            break
        }
        waiting.append(event)
    }

    func finish(throwing error: (any Error)?) {
        guard !isFinished else { return }
        isFinished = true
        guard let reader else {
            failure = error
            return
        }
        self.reader = nil
        if let error {
            reader.resume(throwing: error)
        } else {
            reader.resume(returning: nil)
        }
    }

    func next() async throws -> CmuxEvent? {
        if !waiting.isEmpty { return waiting.removeFirst() }
        if isFinished {
            guard let error = failure else { return nil }
            failure = nil
            throw error
        }
        return try await withCheckedThrowingContinuation { reader = $0 }
    }
}

/// Held by the event stream, so that letting go of the stream releases the exec.
private final class CmuxStreamLease: Sendable {
    let release: @Sendable () -> Void

    init(release: @escaping @Sendable () -> Void) {
        self.release = release
    }

    deinit {
        release()
    }
}

private final class CmuxStreamDisposition: Sendable {
    private struct State {
        var outboundExpired = false
        var intentionallyClosed = false
    }

    private let state = Mutex(State())

    func markOutboundExpired() {
        state.withLock { $0.outboundExpired = true }
    }

    func markIntentionallyClosed() {
        state.withLock { $0.intentionallyClosed = true }
    }

    func take() -> (outboundExpired: Bool, intentionallyClosed: Bool) {
        state.withLock { current in
            let result = (current.outboundExpired, current.intentionallyClosed)
            current = State()
            return result
        }
    }
}

extension CmuxEvent {
    fileprivate var screen: CmuxGridFrame? {
        guard case .grid(let frame) = self else { return nil }
        return frame
    }
}

extension Result<CmuxReply, CmuxCommandError> {
    fileprivate var isTerminalClearError: Bool {
        guard case .failure(let error) = self else { return false }
        switch error.code {
        case .notFound, .stale, .revoked, .invalid:
            return true
        default:
            return false
        }
    }
}

extension CmuxCommand {
    fileprivate var isAttach: Bool {
        switch self {
        case .attach, .attachWithViewport: true
        default: false
        }
    }

    /// The time it must have started out by, for one that does.
    fileprivate var sendBy: ContinuousClock.Instant? {
        switch self {
        case .scroll(_, _, _, _, let sendBy), .click(_, _, _, let sendBy), .wheel(_, _, _, _, let sendBy):
            return sendBy
        default: return nil
        }
    }

    /// Whether it only gives a size back.
    fileprivate var isRelease: Bool {
        switch self {
        case .detach, .clearViewport: true
        case .attach, .attachWithViewport, .refresh, .input, .key, .viewport, .settle, .scroll, .click, .wheel, .createTerminal, .createWorkspace, .closeSurface,
            .closeWorkspace, .acpmuxRead, .acpmuxPrompt, .acpmuxCancel, .feedList, .feedReply:
            false
        }
    }

    fileprivate var attachmentThatMustStand: CmuxAttachment? {
        if case .clearViewport = self { return nil }
        return attachment
    }
}
