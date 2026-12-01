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

/// The panes this phone has sized and not yet released. Keep one per Host and
/// hand it to each new connection, which then clears what a dropped one left.
/// cmux also forgets a size a few seconds after the loop stops renewing it.
final class CmuxViewportLedger: Sendable {
    private let sized = Mutex(Set<String>())

    var surfaces: Set<String> {
        sized.withLock { $0 }
    }

    func insert(_ surface: String) {
        sized.withLock { _ = $0.insert(surface) }
    }

    func remove(_ surface: String) {
        sized.withLock { _ = $0.remove(surface) }
    }
}

/// The app's end of one Host's loop: its events, and the commands it takes.
///
/// A command is written once, to the exec and the cmux connection that were
/// there when it was sent. With neither, it is refused; nothing waits to be
/// sent later.
actor CmuxHostLoopSession {
    static let pingInterval = Duration.seconds(5)
    /// A loop silent this long is taken for lost.
    static let silenceLimit = Duration.seconds(20)
    static let replyLimit = Duration.seconds(10)
    private static let closeTimeout = Duration.seconds(2)

    private struct Pending {
        let command: CmuxCommand
        let continuation: CheckedContinuation<CmuxReply, any Error>?
        var timeout: Task<Void, Never>?
    }

    private final class Live {
        let id = UUID()
        let channel: any WindowsTerminalExecChannel
        /// Nil while cmux is not answering the loop.
        var generation: Int?
        var attached: Set<String> = []
        var pending: [Int: Pending] = [:]
        var lastID = 0
        var lastWrite: Task<Void, Never>?
        var pinging: Task<Void, Never>?

        init(channel: any WindowsTerminalExecChannel) {
            self.channel = channel
        }
    }

    private let exec: any CmuxHostExec
    private let viewports: CmuxViewportLedger
    private let pingInterval: Duration
    private let silenceLimit: Duration
    private let replyLimit: Duration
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

    /// Starts the loop, replacing any earlier one. The stream ends when the
    /// exec does and throws when it fails or goes silent. Cancelling it closes
    /// the exec, which has the loop release every size it set.
    func events() async throws -> AsyncThrowingStream<CmuxEvent, any Error> {
        openings += 1
        let opening = openings
        await stop()
        let channel = try await exec.openCmuxHostLoop(Data(CmuxHostLoop.script(.loop).utf8))
        guard opening == openings else {
            try? await channel.close(timeout: Self.closeTimeout)
            throw CancellationError()
        }
        let next = Live(channel: channel)
        live = next
        return stream(from: channel, id: next.id)
    }

    /// Ends the loop. Commands still waiting end as unknown.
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
        if let surface = command.surfaceNeedingAttachment, !current.attached.contains(surface) {
            throw Self.refusal(.notAttached, "The terminal is not attached")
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
        current.lastID += 1
        let id = current.lastID
        let line: Data
        do {
            line = try command.line(id: id, generation: generation)
        } catch {
            continuation?.resume(throwing: error)
            return
        }
        if case .viewport(let surface, _, _) = command { viewports.insert(surface) }
        current.pending[id] = Pending(command: command, continuation: continuation)
        let session = current.id
        write(line, to: current) { [weak self] in
            await self?.resolve(id, of: session, with: .failure(CmuxFailure.deliveryUnknown))
        }
        current.pending[id]?.timeout = Task { [weak self, replyLimit] in
            guard (try? await Task.sleep(for: replyLimit)) != nil else { return }
            await self?.resolve(id, of: session, with: .failure(CmuxFailure.deliveryUnknown))
        }
    }

    /// Writes follow one another, so the Host reads lines in the order sent.
    private func write(_ line: Data, to current: Live, failed: @escaping @Sendable () async -> Void) {
        let previous = current.lastWrite
        let channel = current.channel
        let limit = replyLimit
        current.lastWrite = Task {
            await previous?.value
            do {
                try await channel.write(line, timeout: limit)
            } catch {
                await failed()
            }
        }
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
        guard let current = live, current.id == session else { return }
        // A ping that cannot be written shows up as the exec ending.
        write(CmuxCommand.ping, to: current) {}
    }

    private func stream(
        from channel: any WindowsTerminalExecChannel, id: UUID
    ) -> AsyncThrowingStream<CmuxEvent, any Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: CmuxEvent.self)
        let reading = Task { [weak self, silenceLimit] in
            var reader = CmuxHostLoop.Reader()
            var failure: (any Error)?
            do {
                while !Task.isCancelled {
                    guard let bytes = try await channel.read(maximumBytes: 64 * 1024, timeout: silenceLimit)
                    else { break }
                    for event in reader.read(bytes) {
                        guard await self?.receive(event, of: id) == true else { continue }
                        continuation.yield(event)
                    }
                }
            } catch {
                failure = error
            }
            await self?.end(id)
            try? await channel.close(timeout: Self.closeTimeout)
            continuation.finish(throwing: failure)
        }
        continuation.onTermination = { [weak self] _ in
            reading.cancel()
            Task {
                await self?.end(id)
                // A read in flight ends with its channel, not with its task.
                try? await channel.close(timeout: Self.closeTimeout)
            }
        }
        return stream
    }

    /// Notes what an event changes, and says whether the caller is told of it.
    private func receive(_ event: CmuxEvent, of session: UUID) -> Bool {
        guard let current = live, current.id == session else { return false }
        // Until the loop speaks, the shell may still be reading its input.
        if current.pinging == nil { current.pinging = pings(session) }
        switch event {
        case .connected(let generation, _):
            current.generation = generation
            current.attached = []
            for surface in viewports.surfaces {
                enqueue(.clearViewport(surfaceID: surface), on: current, generation: generation, continuation: nil)
            }
        case .unavailable:
            current.generation = nil
            current.attached = []
        case .detached(_, let surface, let reason):
            current.attached.remove(surface)
            if reason == .closed { viewports.remove(surface) }
        case .viewportLost(_, let surface, _):
            viewports.remove(surface)
        case .result(let id, let result):
            note(result, of: id, on: current)
            resolve(id, of: session, with: result.mapError(Self.failure))
            return false
        case .alive:
            return false
        case .inventory, .grid:
            break
        }
        return true
    }

    private static func failure(_ error: CmuxCommandError) -> CmuxFailure {
        error.code == .unknownDelivery ? .deliveryUnknown : .command(error)
    }

    private func note(_ result: Result<CmuxReply, CmuxCommandError>, of id: Int, on current: Live) {
        guard let command = current.pending[id]?.command else { return }
        let succeeded = (try? result.get()) != nil
        switch command {
        case .attach(let surface):
            if succeeded { current.attached.insert(surface) }
        case .detach(let surface):
            current.attached.remove(surface)
            if succeeded { viewports.remove(surface) }
        case .clearViewport(let surface):
            // Cleared, or the pane is gone and took the size with it.
            if succeeded || result.isNotFound { viewports.remove(surface) }
        case .closeSurface(let surface, _):
            if succeeded { current.attached.remove(surface) }
        case .input, .key, .viewport, .createTerminal, .closeWorkspace:
            break
        }
    }

    private func end(_ session: UUID) {
        guard let current = live, current.id == session else { return }
        live = nil
        current.pinging?.cancel()
        for pending in current.pending.values {
            pending.timeout?.cancel()
            pending.continuation?.resume(throwing: CmuxFailure.deliveryUnknown)
        }
        current.pending = [:]
    }
}

extension Result<CmuxReply, CmuxCommandError> {
    fileprivate var isNotFound: Bool {
        guard case .failure(let error) = self else { return false }
        return error.code == .notFound
    }
}

extension CmuxCommand {
    fileprivate var surfaceNeedingAttachment: String? {
        switch self {
        case .input(let surface, _, _), .key(let surface, _), .viewport(let surface, _, _): surface
        case .attach, .detach, .clearViewport, .createTerminal, .closeSurface, .closeWorkspace: nil
        }
    }
}
