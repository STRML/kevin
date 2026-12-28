import Foundation

/// Loads inline HTML previews for `.html`/`.htm` files linked in Chat
/// assistant replies, mirroring `ChatImageThumbnails`: reads only while a row
/// is on screen, one file at a time over Chat's Host connection, cached in a
/// memory-bounded `NSCache`, and leaves files over `automaticBytes` for a tap.
@MainActor
@Observable
final class ChatHTMLPreviews {
    struct Page: Equatable, Sendable {
        let html: String
        let title: String?
    }

    enum Phase: Equatable {
        case loading
        case loaded(Page)
        case large(bytes: UInt64)
        case offline
        case failed(String)
    }

    struct Stamp: Hashable, Sendable {
        let size: UInt64
        let modificationTime: UInt32?
    }

    struct Source: Sendable {
        var resolve: @MainActor @Sendable (String) async throws -> String
        var files: ChatHostFiles

        init(resolve: @escaping @MainActor @Sendable (String) async throws -> String, files: ChatHostFiles) {
            self.resolve = resolve
            self.files = files
        }
    }

    nonisolated static let automaticBytes: UInt64 = HostFileHTMLAssets.inlineCardLimit

    private var phases: [String: Phase] = [:]
    @ObservationIgnored private var source: Source
    @ObservationIgnored private let cache: ChatHTMLPreviewCache
    @ObservationIgnored private let scope = UUID()
    @ObservationIgnored private var shown: [String: Int] = [:]
    @ObservationIgnored private var queue: [String] = []
    @ObservationIgnored private var current: Run?
    @ObservationIgnored private var runs = 0
    @ObservationIgnored private var stamps: [String: Stamp] = [:]
    @ObservationIgnored private var isHostConnected = true

    private struct Run {
        let path: String
        let id: Int
        let task: Task<Void, Never>
    }

    init(source: Source, cache: ChatHTMLPreviewCache = .shared) {
        self.source = source
        self.cache = cache
    }

    func setResolver(_ resolve: @escaping @MainActor @Sendable (String) async throws -> String) {
        source.resolve = resolve
    }

    func phase(of path: String) -> Phase {
        phases[path] ?? .loading
    }

    func appear(_ path: String) {
        shown[path, default: 0] += 1
        guard shown[path] == 1 else { return }
        if let kept = kept(path) { phases[path] = .loaded(kept) }
        enqueue(path)
    }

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
        phases[path] = nil
    }

    func retry(_ path: String) {
        guard shown[path] != nil else { return }
        enqueue(path)
    }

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

    private func kept(_ path: String) -> Page? {
        stamps[path].flatMap { cache.page(for: .init(scope: scope, path: path, stamp: $0)) }
    }

    private func enqueue(_ path: String) {
        guard current?.path != path, !queue.contains(path) else { return }
        guard isHostConnected else {
            if kept(path) == nil { phases[path] = .offline }
            return
        }
        if case .loaded? = phases[path] {} else { phases[path] = .loading }
        queue.append(path)
        startNext()
    }

    private func startNext() {
        guard current == nil else { return }
        while !queue.isEmpty {
            let path = queue.removeFirst()
            guard shown[path] != nil else { continue }
            runs += 1
            let id = runs
            let request = Request(path: path, scope: scope)
            let source = source
            let cache = cache
            let task = Task { [weak self] in
                let outcome = await Self.load(request, source: source, cache: cache)
                self?.finish(id, outcome)
            }
            current = Run(path: path, id: id, task: task)
            return
        }
    }

    private func finish(_ id: Int, _ outcome: Outcome) {
        guard let run = current, run.id == id else { return }
        current = nil
        defer { startNext() }
        let path = run.path
        guard shown[path] != nil else { return }
        switch outcome {
        case .page(let page, let stamp):
            stamps[path] = stamp
            phases[path] = .loaded(page)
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

    private struct Request: Sendable {
        let path: String
        let scope: UUID
    }

    private enum Outcome: Sendable {
        case page(Page, Stamp)
        case large(UInt64)
        case failed(String, reachedHost: Bool)
    }

    private nonisolated static func load(
        _ request: Request, source: Source, cache: ChatHTMLPreviewCache
    ) async -> Outcome {
        do {
            let written = request.path.hasPrefix("./") ? String(request.path.dropFirst(2)) : request.path
            let resolved = try await source.resolve(written)
            guard RemoteFilePath.isAcceptable(resolved) else {
                return .failed(String(localized: "Couldn't open this page"), reachedHost: true)
            }
            guard let status = try await source.files.status(resolved) else {
                return .failed(HostFilesFailure.missing.fileMessage, reachedHost: true)
            }
            guard status.kind == .regular, let size = status.size else {
                return .failed(String(localized: "This is not an HTML file"), reachedHost: true)
            }
            let stamp = Stamp(size: size, modificationTime: status.modificationTime)
            let key = ChatHTMLPreviewCache.Key(scope: request.scope, path: request.path, stamp: stamp)
            if let kept = cache.page(for: key) { return .page(kept, stamp) }
            guard size <= automaticBytes else { return .large(size) }
            guard let data = try await source.files.read(path: resolved, from: 0, to: size, chunk: 64 << 10),
                  HostFileText.looksLikeText(data)
            else {
                return .failed(String(localized: "Couldn't read this page"), reachedHost: true)
            }
            try Task.checkCancellation()
            let rawHTML = HostFileText.decode(data)
            let files = source.files
            let inlined = await HostFileHTMLAssets.inlined(rawHTML, at: resolved) { assetPath in
                await Self.readAsset(at: assetPath, files: files)
            }
            try Task.checkCancellation()
            let page = Page(html: inlined.html, title: inlined.title)
            cache.insert(page, cost: max(1, page.html.utf8.count), for: key)
            return .page(page, stamp)
        } catch is CancellationError {
            return .failed(String(localized: "Cancelled"), reachedHost: false)
        } catch {
            let failure = HostFilesFailure(error)
            let reachedHost: Bool = switch failure {
            case .missing, .denied, .unavailable: true
            case .other: false
            }
            return .failed(failure.fileMessage, reachedHost: reachedHost)
        }
    }

    nonisolated static func readAsset(at path: String, files: ChatHostFiles) async -> Data? {
        guard RemoteFilePath.isAcceptable(path) else { return nil }
        guard let status = try? await files.status(path),
              status.kind == .regular,
              let size = status.size,
              size > 0,
              size <= HostFileHTMLAssets.assetFileLimit
        else {
            return nil
        }
        return try? await files.read(path: path, from: 0, to: size, chunk: 64 << 10)
    }
}

/// Bounded in-memory cache of inlined HTML pages across Chat; evicted
/// automatically by `NSCache` under memory pressure.
final class ChatHTMLPreviewCache: @unchecked Sendable {
    struct Key: Hashable, Sendable {
        let scope: UUID
        let path: String
        let stamp: ChatHTMLPreviews.Stamp

        fileprivate var name: NSString {
            let time = stamp.modificationTime.map(String.init) ?? "-"
            return "\(scope.uuidString)\n\(stamp.size)\n\(time)\n\(path)" as NSString
        }
    }

    private final class Box: NSObject {
        let page: ChatHTMLPreviews.Page
        init(_ page: ChatHTMLPreviews.Page) { self.page = page }
    }

    static let shared = ChatHTMLPreviewCache()

    private let cache: NSCache<NSString, Box>

    init(totalCostLimit: Int = 12 << 20, countLimit: Int = 12) {
        let cache = NSCache<NSString, Box>()
        cache.totalCostLimit = totalCostLimit
        cache.countLimit = countLimit
        self.cache = cache
    }

    func page(for key: Key) -> ChatHTMLPreviews.Page? {
        cache.object(forKey: key.name)?.page
    }

    func insert(_ page: ChatHTMLPreviews.Page, cost: Int, for key: Key) {
        cache.setObject(Box(page), forKey: key.name, cost: cost)
    }
}
