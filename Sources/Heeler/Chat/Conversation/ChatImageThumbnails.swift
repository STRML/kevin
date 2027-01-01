import Foundation
import UIKit

/// The pictures image rows show under their titles (ADR 0024), read through
/// ``ChatRowLoader``, decoded small and kept in memory only. A file larger
/// than ``automaticBytes`` waits for a tap.
final class ChatImageThumbnails: ChatRowLoader<UIImage, ChatImageStamp> {
    /// How thumbnails reach the Host's files.
    struct Source: Sendable {
        /// The file's status, checked before any of it is read.
        var stamp: @Sendable (String) async throws -> ChatImageStamp
        /// The file the stamp describes.
        var read: @Sendable (String, ChatImageStamp) async throws -> Data

        init(
            stamp: @escaping @Sendable (String) async throws -> ChatImageStamp,
            read: @escaping @Sendable (String, ChatImageStamp) async throws -> Data
        ) {
            self.stamp = stamp
            self.read = read
        }

        init(files: ChatHostFiles, kept: ChatImagePreviewReader.Kept? = nil) {
            self.init(
                stamp: { try await ChatImagePreviewReader.stamp(path: $0, files: files) },
                read: { try await ChatImagePreviewReader.read(path: $0, stamp: $1, files: files, kept: kept) })
        }
    }

    /// Larger files wait for a tap: screenshots are rarely this big, and
    /// the phone may be on a metered connection.
    nonisolated static let automaticBytes: UInt64 = 8 << 20
    /// The long edge a thumbnail decodes to: its height on a 3x screen, or
    /// a row's width, with room to spare.
    nonisolated static let maximumPixelSize = 1_024

    private let source: Source
    private let cache: ChatImageThumbnailCache
    /// Paths a tap asked to read whatever their size.
    private var readsWhole: Set<String> = []

    init(source: Source, cache: ChatImageThumbnailCache = .shared) {
        self.source = source
        self.cache = cache
    }

    /// The picture a row shows for `path`, if one does.
    func image(of path: String) -> UIImage? {
        if case .loaded(let image) = phase(of: path) { image } else { nil }
    }

    /// A tap on a thumbnail that could not show: tries again, reading the
    /// file whatever its size.
    func load(_ path: String) {
        guard isShown(path) else { return }
        readsWhole.insert(path)
        retry(path)
    }

    override func reader(of path: String) -> @Sendable () async -> Outcome {
        let request = Request(path: path, readsWhole: readsWhole.contains(path), scope: scope)
        let source = source
        let cache = cache
        return { await Self.read(request, source: source, cache: cache) }
    }

    override func cachedValue(of path: String, stamp: ChatImageStamp) -> UIImage? {
        cache.image(for: .init(scope: scope, path: path, stamp: stamp))
    }

    private struct Request: Sendable {
        let path: String
        let readsWhole: Bool
        let scope: UUID
    }

    private nonisolated static func read(
        _ request: Request, source: Source, cache: ChatImageThumbnailCache
    ) async -> Outcome {
        do {
            let stamp = try await source.stamp(request.path)
            let key = ChatImageThumbnailCache.Key(scope: request.scope, path: request.path, stamp: stamp)
            if let kept = cache.image(for: key) { return .read(kept, stamp) }
            guard request.readsWhole || stamp.size <= automaticBytes else { return .large(stamp.size) }
            let data = try await source.read(request.path, stamp)
            let decoded = try await ChatImagePreviewDecoder.shared.decode(data, maximumPixelSize: maximumPixelSize)
            let image = UIImage(cgImage: decoded)
            let cost = max(
                decoded.bytesPerRow * decoded.height,
                ChatImageThumbnailCache.bitmapCost(of: image))
            cache.insert(image, cost: cost, for: key)
            return .read(image, stamp)
        } catch let error as ChatImagePreviewError {
            return .failed(error.thumbnailMessage, reachedHost: true)
        } catch {
            return .failed(String(localized: "Couldn't load this image"), reachedHost: false)
        }
    }
}

/// Decoded thumbnails across Chat, bounded by their pixel memory and
/// emptied under memory pressure. `NSCache` is safe to use from any thread.
final class ChatImageThumbnailCache: @unchecked Sendable {
    struct Key: Hashable, Sendable {
        let scope: UUID
        let path: String
        let stamp: ChatImageStamp

        fileprivate var name: NSString {
            let time = stamp.modificationTime.map(String.init) ?? "-"
            return "\(scope.uuidString)\n\(stamp.size)\n\(time)\n\(path)" as NSString
        }
    }

    static let defaultCostLimit = 24 * 1024 * 1024
    static let defaultCountLimit = 64
    static let shared = ChatImageThumbnailCache()

    private let images = NSCache<NSString, UIImage>()
    private let notificationCenter: NotificationCenter
    private var memoryWarningObserver: NSObjectProtocol?

    var totalCostLimit: Int { images.totalCostLimit }
    var countLimit: Int { images.countLimit }

    init(
        costLimit: Int = defaultCostLimit,
        countLimit: Int = defaultCountLimit,
        notificationCenter: NotificationCenter = .default
    ) {
        self.notificationCenter = notificationCenter
        images.totalCostLimit = max(0, costLimit)
        images.countLimit = max(0, countLimit)
        memoryWarningObserver = notificationCenter.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.removeAll()
        }
    }

    deinit {
        if let memoryWarningObserver {
            notificationCenter.removeObserver(memoryWarningObserver)
        }
    }

    static func bitmapCost(of image: UIImage) -> Int {
        let width = Int(image.size.width * image.scale)
        let height = Int(image.size.height * image.scale)
        let rgbaBytes = width * height * 4
        if let cgImage = image.cgImage {
            return max(1, max(rgbaBytes, cgImage.bytesPerRow * cgImage.height))
        }
        return max(1, rgbaBytes)
    }

    func image(for key: Key) -> UIImage? {
        images.object(forKey: key.name)
    }

    func insert(_ image: UIImage, cost: Int? = nil, for key: Key) {
        let resolvedCost = max(1, cost ?? Self.bitmapCost(of: image))
        images.setObject(image, forKey: key.name, cost: resolvedCost)
    }

    func removeAll() {
        images.removeAllObjects()
    }
}
