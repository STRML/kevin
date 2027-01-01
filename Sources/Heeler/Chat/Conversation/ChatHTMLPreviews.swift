import Foundation

/// Loads inline HTML previews for `.html`/`.htm` files linked in Chat
/// assistant replies (see ``ChatRowLoader``), cached in a memory-bounded
/// `NSCache`, leaving files over `automaticBytes` for a tap.
final class ChatHTMLPreviews: ChatRowLoader<ChatHTMLPreviews.Page, ChatHTMLPreviews.Stamp> {
    struct Page: Equatable, Sendable {
        let html: String
        let title: String?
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

    private var source: Source
    private let cache: ChatHTMLPreviewCache

    init(source: Source, cache: ChatHTMLPreviewCache = .shared) {
        self.source = source
        self.cache = cache
    }

    func setResolver(_ resolve: @escaping @MainActor @Sendable (String) async throws -> String) {
        source.resolve = resolve
    }

    override func reader(of path: String) -> @Sendable () async -> Outcome {
        let request = Request(path: path, scope: scope)
        let source = source
        let cache = cache
        return { await Self.load(request, source: source, cache: cache) }
    }

    override func cachedValue(of path: String, stamp: Stamp) -> Page? {
        cache.page(for: .init(scope: scope, path: path, stamp: stamp))
    }

    private struct Request: Sendable {
        let path: String
        let scope: UUID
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
            if let kept = cache.page(for: key) { return .read(kept, stamp) }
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
            return .read(page, stamp)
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
