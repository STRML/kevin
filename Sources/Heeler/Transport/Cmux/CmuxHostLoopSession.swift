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
/// sent later. One that goes unanswered is dead before its caller hears so: it
/// is dropped if still unwritten, and the Host refuses it past its deadline.
actor CmuxHostLoopSession {
    static let pingInterval = Duration.seconds(5)
    /// A loop silent this long is taken for lost.
    static let silenceLimit = Duration.seconds(20)
    static let replyLimit = Duration.seconds(10)
    /// The most commands that may await an answer at once.
    static let pendingLimit = 128
    private static let closeTimeout = Duration.seconds(2)

    private struct Pending {
        let command: CmuxCommand
        let continuation: CheckedContinuation<CmuxReply, any Error>?
        var timeout: Task<Void, Never>?
    }

    private struct Outgoing {
        /// Nil for a ping.
        let id: Int?
        let line: Data
    }

    private final class Live {
        let id = UUID()
        let channel: any WindowsTerminalExecChannel
        /// Nil while cmux is not answering the loop.
        var generation: Int?
        /// The Host's clock less this session's, as the least delayed line gave it.
        var hostClockOffset: Double?
        /// The attachment that stands for each surface.
        var attached: [String: CmuxAttachment] = [:]
        var pending: [Int: Pending] = [:]
        var lastID = 0
        var unwritten: [Outgoing] = []
        var isWriting = false
        var pinging: Task<Void, Never>?

        init(channel: any WindowsTerminalExecChannel) {
            self.channel = channel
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
    private let epoch = ContinuousClock.now
    private var live: Live?
    private var openings = 0

    init(
        exec: any CmuxHostExec,
        viewports: CmuxViewportLedger = CmuxViewportLedger(),
        pingInterval: Duration = pingInterval,
        silenceLimit: Duration = silenceLimit,
        replyLimit: Duration = replyLimit
    ) {
        self.exec = exec
        self.viewports = viewports
        self.pingInterval = pingInterval
        self.silenceLimit = silenceLimit
        self.replyLimit = replyLimit
    }

    var pendingCount: Int { live?.pending.count ?? 0 }

    private var elapsed: Double { (ContinuousClock.now - epoch) / .seconds(1) }

    /// Starts the loop, replacing any earlier one. The stream ends when the
    /// exec does and throws when it fails or goes silent. Cancelling it, or
    /// letting go of it, closes the exec, which has the loop release every size
    /// it set. A screen not yet read is replaced by its attachment's next one.
    func events() async throws -> AsyncThrowingStream<CmuxEvent, any Error> {
        openings += 1
        let opening = openings
        await stop()
        let script = CmuxHostLoop.script(.loop, client: viewports.client)
        let channel = try await exec.openCmuxHostLoop(Data(script.utf8))
        guard opening == openings else {
            try? await channel.close(timeout: Self.closeTimeout)
            throw CancellationError()
        }
        let next = Live(channel: channel)
        live = next
        return stream(from: channel, id: next.id)
    }

    /// Ends the loop. Commands already written end as unknown.
    func stop() async {
        guard let current = live else { return }
        end(current.id)
        try? await current.channel.close(timeout: Self.closeTimeout)
    }

    /// Sends one command and waits for the loop's answer. `generation` pins it
    /// to the cmux connection the caller saw; nil takes the current one.
    @discardableResult
    func send(_ command: CmuxCommand, generation: Int? = nil) async throws -> CmuxReply {
        guard let current = live, let now = current.generation else { throw CmuxFailure.notConnected }
        if let generation, generation != now {
            throw Self.refusal(.stale, "The command was for an earlier cmux connection")
        }
        if let attachment = command.attachmentThatMustStand,
            current.attached[attachment.surfaceID] != attachment
        {
            throw Self.refusal(.notAttached, "The terminal is not attached")
        }
        guard current.pending.count < Self.pendingLimit else {
            throw Self.refusal(.busy, "Too many commands are waiting")
        }
        return try await withCheckedThrowingContinuation { continuation in
            enqueue(command, on: current, generation: now, continuation: continuation)
        }
    }

    private static func refusal(_ code: CmuxCommandError.Code, _ message: String) -> CmuxFailure {
        .command(CmuxCommandError(code: code, message: message))
    }

    private func enqueue(
        _ command: CmuxCommand, on current: Live, generation: Int,
        continuation: CheckedContinuation<CmuxReply, any Error>?
    ) {
        // Without the Host's clock a command could not be given a deadline.
        guard let offset = current.hostClockOffset else {
            continuation?.resume(throwing: CmuxFailure.notConnected)
            return
        }
        current.lastID += 1
        let id = current.lastID
        let line: Data
        do {
            line = try command.line(
                id: id, generation: generation, deadline: elapsed + offset + replyLimit / .seconds(1))
        } catch {
            continuation?.resume(throwing: error)
            return
        }
        if case .viewport(let attachment, _, _) = command { viewports.insert(attachment) }
        current.pending[id] = Pending(command: command, continuation: continuation)
        let session = current.id
        current.pending[id]?.timeout = Task { [weak self, replyLimit] in
            guard (try? await Task.sleep(for: replyLimit)) != nil else { return }
            await self?.expire(id, of: session)
        }
        write(Outgoing(id: id, line: line), to: current)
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
            do {
                try await current.channel.write(next.line, timeout: replyLimit)
            } catch {
                // A ping that cannot be written shows up as the exec ending.
                if let id = next.id { resolve(id, of: session, with: .failure(CmuxFailure.deliveryUnknown)) }
            }
        }
        if let current = live, current.id == session { current.isWriting = false }
    }

    private func expire(_ id: Int, of session: UUID) {
        guard let current = live, current.id == session else { return }
        let waiting = current.unwritten.firstIndex { $0.id == id }
        if let waiting { current.unwritten.remove(at: waiting) }
        let failure: CmuxFailure = waiting == nil ? .deliveryUnknown : .notConnected
        resolve(id, of: session, with: .failure(failure))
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

    private func ping(_ session: UUID) {
        guard let current = live, current.id == session,
            !current.unwritten.contains(where: { $0.id == nil })
        else { return }
        write(Outgoing(id: nil, line: CmuxCommand.ping), to: current)
    }

    private func stream(
        from channel: any WindowsTerminalExecChannel, id: UUID
    ) -> AsyncThrowingStream<CmuxEvent, any Error> {
        let queue = CmuxEventQueue()
        Task { [weak self, silenceLimit] in
            var reader = CmuxHostLoop.Reader()
            var failure: (any Error)?
            do {
                while let bytes = try await channel.read(maximumBytes: 64 * 1024, timeout: silenceLimit) {
                    let events = reader.read(bytes)
                    if let time = reader.takeHostTime() { await self?.observe(hostTime: time, of: id) }
                    for event in events {
                        guard await self?.receive(event, of: id) == true else { continue }
                        await queue.put(event)
                    }
                }
            } catch {
                failure = error
            }
            await self?.end(id)
            try? await channel.close(timeout: Self.closeTimeout)
            await queue.finish(throwing: failure)
        }
        let lease = CmuxStreamLease { [weak self] in
            Task {
                await self?.end(id)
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

    private func observe(hostTime: Double, of session: UUID) {
        guard let current = live, current.id == session else { return }
        current.hostClockOffset = max(current.hostClockOffset ?? -.infinity, hostTime - elapsed)
    }

    /// Notes what an event changes, and says whether the caller is told of it.
    private func receive(_ event: CmuxEvent, of session: UUID) -> Bool {
        guard let current = live, current.id == session else { return false }
        // Until the loop speaks, the shell may still be reading its input.
        if current.pinging == nil { current.pinging = pings(session) }
        switch event {
        case .connected(let generation, _):
            current.generation = generation
            current.attached = [:]
            for attachment in viewports.attachments {
                enqueue(.clearViewport(attachment), on: current, generation: generation, continuation: nil)
            }
        case .unavailable:
            current.generation = nil
            current.attached = [:]
        case .detached(_, let attachment, let reason):
            current.forget(attachment)
            // The pane, or the Mac, has dropped its size with it.
            if reason != .disconnected { viewports.remove(attachment) }
        case .result(let id, let result):
            note(result, of: id, on: current)
            resolve(id, of: session, with: result.mapError(Self.failure))
            return false
        case .alive:
            return false
        case .inventory, .grid, .viewportLost:
            break
        }
        return true
    }

    private static func failure(_ error: CmuxCommandError) -> CmuxFailure {
        error.code == .unknownDelivery ? .deliveryUnknown : .command(error)
    }

    private func note(_ result: Result<CmuxReply, CmuxCommandError>, of id: Int, on current: Live) {
        guard let command = current.pending[id]?.command else { return }
        let reply = try? result.get()
        switch command {
        case .attach:
            guard let attachment = reply?.attachment else { return }
            current.attached[attachment.surfaceID] = attachment
        case .detach(let attachment):
            current.forget(attachment)
            if reply?.sizeReleased == true { viewports.remove(attachment) }
        case .clearViewport(let attachment):
            // Cleared, or the pane is gone and took the size with it.
            if reply != nil || result.isNotFound { viewports.remove(attachment) }
        case .closeSurface(let attachment, _):
            guard reply != nil else { return }
            current.forget(attachment)
            viewports.remove(attachment)
        case .input, .key, .viewport, .settle, .createTerminal, .closeWorkspace:
            break
        }
    }

    private func end(_ session: UUID) {
        guard let current = live, current.id == session else { return }
        live = nil
        current.pinging?.cancel()
        let unwritten = Set(current.unwritten.compactMap(\.id))
        for (id, pending) in current.pending {
            pending.timeout?.cancel()
            let failure: CmuxFailure = unwritten.contains(id) ? .notConnected : .deliveryUnknown
            pending.continuation?.resume(throwing: failure)
        }
        current.pending = [:]
        current.unwritten = []
    }
}

/// Events waiting for their reader. A screen replaces the one still waiting for
/// its attachment, and an inventory the one before it, so a slow reader holds a
/// bounded amount. Nothing else is dropped.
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
            if let index = waiting.firstIndex(where: { $0.paints(frame.attachment) }) {
                waiting[index] = event
                return
            }
        case .inventory:
            waiting.removeAll { if case .inventory = $0 { true } else { false } }
        case .connected, .unavailable, .detached, .viewportLost, .result, .alive:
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

extension CmuxEvent {
    fileprivate func paints(_ attachment: CmuxAttachment) -> Bool {
        guard case .grid(let frame) = self else { return false }
        return frame.attachment == attachment
    }
}

extension Result<CmuxReply, CmuxCommandError> {
    fileprivate var isNotFound: Bool {
        guard case .failure(let error) = self else { return false }
        return error.code == .notFound
    }
}

extension CmuxCommand {
    fileprivate var attachmentThatMustStand: CmuxAttachment? {
        if case .clearViewport = self { return nil }
        return attachment
    }
}
