import Foundation

/// What image and HTML rows under Chat replies have in common: a file is read
/// only while a row shows it, one file at a time over Chat's own Host
/// connection, and a copy already read stays up while the file is checked
/// again, because an Agent often writes to one path.
@MainActor
@Observable
class ChatRowLoader<Value: Equatable & Sendable, Stamp: Hashable & Sendable> {
    enum Phase: Equatable {
        /// Waiting its turn, or reading.
        case loading
        case loaded(Value)
        /// Too large to read by itself.
        case large(bytes: UInt64)
        /// The Host is not connected, and no copy is kept.
        case offline
        /// Why it could not show.
        case failed(String)
    }

    enum Outcome: Sendable {
        case read(Value, Stamp)
        case large(UInt64)
        /// `reachedHost` when the Host answered and the file is the cause.
        case failed(String, reachedHost: Bool)
    }

    private var phases: [String: Phase] = [:]
    /// Keys this store's entries in its shared cache.
    @ObservationIgnored let scope = UUID()
    /// How many rows show each path right now.
    @ObservationIgnored private var shown: [String: Int] = [:]
    @ObservationIgnored private var queue: [String] = []
    @ObservationIgnored private var current: Run?
    @ObservationIgnored private var runs = 0
    /// What each path's file was when last read, which finds its kept copy.
    @ObservationIgnored private var stamps: [String: Stamp] = [:]
    @ObservationIgnored private var isHostConnected = true

    private struct Run {
        let path: String
        let id: Int
        let task: Task<Void, Never>
    }

    /// The read of `path`, off the main actor.
    func reader(of path: String) -> @Sendable () async -> Outcome {
        preconditionFailure("ChatRowLoader subclasses supply the read")
    }

    func cachedValue(of path: String, stamp: Stamp) -> Value? {
        preconditionFailure("ChatRowLoader subclasses supply the cache")
    }

    func phase(of path: String) -> Phase {
        phases[path] ?? .loading
    }

    /// A row showing `path` came on screen.
    func appear(_ path: String) {
        shown[path, default: 0] += 1
        guard shown[path] == 1 else { return }
        if let kept = kept(path) { phases[path] = .loaded(kept) }
        enqueue(path)
    }

    /// A row showing `path` left the screen.
    func disappear(_ path: String) {
        guard let count = shown[path] else { return }
        guard count == 1 else {
            shown[path] = count - 1
            return
        }
        shown[path] = nil
        queue.removeAll { $0 == path }
        if current?.path == path {
            current?.task.cancel()
            current = nil
            startNext()
        }
        // Only what is on screen is held here; the cache keeps a copy.
        phases[path] = nil
    }

    func isShown(_ path: String) -> Bool {
        shown[path] != nil
    }

    /// A tap on a row that could not show: tries again.
    func retry(_ path: String) {
        guard isShown(path) else { return }
        enqueue(path)
    }

    /// What the Console says of the Host's connection. Rows waiting for it
    /// load once it connects.
    func hostConnectionChanged(_ isConnected: Bool) {
        guard isConnected != isHostConnected else { return }
        isHostConnected = isConnected
        guard isConnected else { return }
        for path in shown.keys where phases[path] == .offline {
            enqueue(path)
        }
    }

    /// Resolves once no read is queued or running, for tests.
    func settled() async {
        while let run = current {
            await run.task.value
        }
    }

    private func kept(_ path: String) -> Value? {
        stamps[path].flatMap { cachedValue(of: path, stamp: $0) }
    }

    private func enqueue(_ path: String) {
        guard current?.path != path, !queue.contains(path) else { return }
        guard isHostConnected else {
            if kept(path) == nil { phases[path] = .offline }
            return
        }
        // A kept copy stays up while the file is checked.
        if case .loaded? = phases[path] {} else { phases[path] = .loading }
        queue.append(path)
        startNext()
    }

    private func startNext() {
        guard current == nil else { return }
        while !queue.isEmpty {
            let path = queue.removeFirst()
            guard isShown(path) else { continue }
            runs += 1
            let id = runs
            let read = reader(of: path)
            let task = Task { [weak self] in
                let outcome = await read()
                self?.finish(id, outcome)
            }
            current = Run(path: path, id: id, task: task)
            return
        }
    }

    private func finish(_ id: Int, _ outcome: Outcome) {
        // A read cancelled when its row left has been replaced already.
        guard let run = current, run.id == id else { return }
        current = nil
        defer { startNext() }
        let path = run.path
        guard isShown(path) else { return }
        switch outcome {
        case .read(let value, let stamp):
            stamps[path] = stamp
            phases[path] = .loaded(value)
        case .large(let bytes):
            phases[path] = .large(bytes: bytes)
        case .failed(let message, let reachedHost):
            if !reachedHost, let kept = kept(path) {
                phases[path] = .loaded(kept)
            } else if !reachedHost, !isHostConnected {
                phases[path] = .offline
            } else {
                phases[path] = .failed(message)
            }
        }
    }
}
