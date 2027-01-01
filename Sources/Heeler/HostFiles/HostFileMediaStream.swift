import AVFoundation
import Foundation
import Synchronization
import UniformTypeIdentifiers

/// Streams a remote Host video or audio file into `AVPlayer` on demand using
/// `AVAssetResourceLoaderDelegate` and `ChatHostFiles.read`, avoiding a
/// full-file download before playback starts.
final class HostFileMediaStream: NSObject, AVAssetResourceLoaderDelegate, Sendable {
    static let urlScheme = "heeler-sftp"
    static let maxCachedBlocks = 8
    static let maxBlockBytes = 256 << 10

    struct CachedBlock: Sendable {
        let offset: UInt64
        let data: Data
    }

    private struct DelegateRequestBox: @unchecked Sendable {
        let request: AVAssetResourceLoadingRequest
    }

    private struct State {
        var activeTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
        var activeDirectTasks: [UUID: Task<Void, Never>] = [:]
        var blockCache: [CachedBlock] = []
        var isStopped = false
    }

    let id = UUID()
    let path: String
    let fileName: String
    let kind: HostFileKind
    let size: UInt64

    private let files: ChatHostFiles
    private let pace: HostFilePace
    private let delegateQueue: DispatchQueue
    private let state = Mutex(State())

    init(
        path: String,
        fileName: String,
        kind: HostFileKind,
        size: UInt64,
        files: ChatHostFiles,
        pace: HostFilePace
    ) {
        self.path = path
        self.fileName = fileName
        self.kind = kind
        self.size = size
        self.files = files
        self.pace = pace
        self.delegateQueue = DispatchQueue(label: "com.heeler.media-stream.\(id.uuidString)")
        super.init()
    }

    deinit {
        stop()
    }

    /// The custom-scheme URL handed to `AVURLAsset` so AVFoundation routes
    /// all byte-range reads through this delegate. Fails closed to the custom
    /// scheme rather than `file://`.
    var streamURL: URL {
        var components = URLComponents()
        components.scheme = Self.urlScheme
        components.host = "media"
        components.path = "/\(id.uuidString)/\(fileName)"
        if let url = components.url {
            return url
        }
        components.path = "/\(id.uuidString)"
        if let url = components.url {
            return url
        }
        var fallback = URLComponents()
        fallback.scheme = Self.urlScheme
        fallback.host = "media"
        return fallback.url ?? URL(filePath: "/dev/null")
    }

    /// Creates an `AVURLAsset` wired to this resource loader delegate with all
    /// external media reference atoms (`rmra`/`rdrf`) forbidden.
    func makeAsset() -> AVURLAsset {
        let asset = AVURLAsset(
            url: streamURL,
            options: [
                AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
            ]
        )
        asset.resourceLoader.setDelegate(self, queue: delegateQueue)
        return asset
    }

    /// Cancels in-flight loading tasks and clears the cache without permanently
    /// poisoning the stream, so transient UI transitions (such as fullscreen
    /// presentation) can resume playback cleanly.
    func cancelActiveRequests() {
        let tasksToCancel: [Task<Void, Never>] = state.withLock { state in
            let all = Array(state.activeTasks.values) + Array(state.activeDirectTasks.values)
            state.activeTasks.removeAll()
            state.activeDirectTasks.removeAll()
            state.blockCache.removeAll()
            return all
        }
        for task in tasksToCancel {
            task.cancel()
        }
    }

    /// Permanently stops the stream, cancelling all active SFTP loading tasks
    /// and clearing the in-memory block cache.
    func stop() {
        let tasksToCancel: [Task<Void, Never>] = state.withLock { state in
            state.isStopped = true
            let all = Array(state.activeTasks.values) + Array(state.activeDirectTasks.values)
            state.activeTasks.removeAll()
            state.activeDirectTasks.removeAll()
            state.blockCache.removeAll()
            return all
        }
        for task in tasksToCancel {
            task.cancel()
        }
    }

    /// The number of cached blocks currently held in memory (for tests).
    var cachedBlockCount: Int {
        state.withLock { $0.blockCache.count }
    }

    /// Total bytes currently held in the bounded block cache (for tests).
    var cachedByteCount: Int {
        state.withLock { $0.blockCache.reduce(0) { $0 + $1.data.count } }
    }

    /// The UTI string reported to `AVAssetResourceLoadingContentInformationRequest`.
    static func contentTypeIdentifier(for fileName: String, kind: HostFileKind) -> String {
        let ext = HostFileKind.pathExtension(of: fileName)
        if !ext.isEmpty, let utType = UTType(filenameExtension: ext) {
            return utType.identifier
        }
        switch kind {
        case .video:
            return UTType.mpeg4Movie.identifier
        case .audio:
            return UTType.audio.identifier
        default:
            return UTType.movie.identifier
        }
    }

    // MARK: - AVAssetResourceLoaderDelegate

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard loadingRequest.request.url?.scheme == Self.urlScheme,
            RemoteFilePath.isAcceptable(path)
        else {
            return false
        }
        let isStopped = state.withLock { $0.isStopped }
        guard !isStopped else { return false }

        if let infoRequest = loadingRequest.contentInformationRequest {
            infoRequest.contentType = Self.contentTypeIdentifier(for: fileName, kind: kind)
            infoRequest.isByteRangeAccessSupported = true
            infoRequest.contentLength = Int64(clamping: size)
        }

        guard let dataRequest = loadingRequest.dataRequest else {
            loadingRequest.finishLoading()
            return true
        }

        let startOffset = UInt64(max(0, dataRequest.currentOffset))
        let requestedLength = UInt64(max(0, dataRequest.requestedLength))
        let toEnd = dataRequest.requestsAllDataToEndOfResource
        let requestKey = ObjectIdentifier(loadingRequest)
        let box = DelegateRequestBox(request: loadingRequest)

        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                _ = self.state.withLock { $0.activeTasks.removeValue(forKey: requestKey) }
            }
            do {
                try await self.streamRange(
                    offset: startOffset,
                    length: requestedLength,
                    toEnd: toEnd
                ) { chunk in
                    let delivered = await self.onDelegateQueue {
                        guard !box.request.isCancelled else { return false }
                        box.request.dataRequest?.respond(with: chunk)
                        return true
                    }
                    if !delivered {
                        throw CancellationError()
                    }
                }
                guard !Task.isCancelled else { return }
                await self.onDelegateQueue {
                    guard !box.request.isCancelled else { return }
                    box.request.finishLoading()
                }
            } catch {
                guard !Task.isCancelled else { return }
                await self.onDelegateQueue {
                    guard !box.request.isCancelled else { return }
                    box.request.finishLoading(with: error)
                }
            }
        }

        state.withLock { state in
            if state.isStopped {
                task.cancel()
            } else {
                state.activeTasks[requestKey] = task
            }
        }
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        let requestKey = ObjectIdentifier(loadingRequest)
        let task = state.withLock { $0.activeTasks.removeValue(forKey: requestKey) }
        task?.cancel()
    }

    // MARK: - Streaming Engine

    /// Streams `[offset, end)` in paced chunks, serving overlapping probes from
    /// the bounded LRU block cache and never buffering an open-ended range in RAM.
    func streamRange(
        offset: UInt64,
        length: UInt64,
        toEnd: Bool,
        onChunk: @Sendable (Data) async throws -> Void
    ) async throws {
        guard RemoteFilePath.isAcceptable(path) else {
            throw HostFileCopy.Failure.missing
        }
        guard offset < size else { return }
        let targetEnd: UInt64
        if toEnd {
            targetEnd = size
        } else {
            let (sum, overflow) = offset.addingReportingOverflow(length)
            targetEnd = overflow ? size : min(size, sum)
        }
        guard targetEnd > offset else { return }

        var cursor = offset

        while cursor < targetEnd {
            try Task.checkCancellation()
            let stopped = state.withLock { $0.isStopped }
            if stopped { throw CancellationError() }

            let remaining = targetEnd - cursor
            if let cached = cachedSlice(at: cursor, maxBytes: remaining) {
                try await onChunk(cached)
                cursor += UInt64(cached.count)
                continue
            }

            let fetchLimit = min(UInt64(Self.maxBlockBytes), size - cursor)
            let piece = try await HostFileCopy.piece(
                of: path,
                at: cursor,
                upTo: fetchLimit,
                size: size,
                files: files,
                pace: pace
            )
            try Task.checkCancellation()
            guard !piece.isEmpty else {
                throw HostFileCopy.Failure.changed
            }

            insertCachedBlock(offset: cursor, data: piece)
            let deliverCount = Int(min(UInt64(piece.count), remaining))
            let chunk = deliverCount == piece.count ? piece : piece.prefix(deliverCount)
            try await onChunk(chunk)
            cursor += UInt64(chunk.count)
        }
    }

    /// Starts a tracked streaming task (used by tests to verify cancellation).
    func startTrackedStream(
        offset: UInt64,
        length: UInt64,
        toEnd: Bool,
        onChunk: @escaping @Sendable (Data) -> Void,
        onComplete: @escaping @Sendable ((any Error)?) -> Void
    ) -> UUID {
        let taskID = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                _ = self.state.withLock { $0.activeDirectTasks.removeValue(forKey: taskID) }
            }
            do {
                try await self.streamRange(offset: offset, length: length, toEnd: toEnd) { chunk in
                    onChunk(chunk)
                }
                onComplete(nil)
            } catch {
                onComplete(error)
            }
        }
        state.withLock { state in
            if state.isStopped {
                task.cancel()
            } else {
                state.activeDirectTasks[taskID] = task
            }
        }
        return taskID
    }

    /// Cancels a single tracked streaming task (mirrors `resourceLoader(_:didCancel:)`).
    func cancelTrackedStream(_ taskID: UUID) {
        let task = state.withLock { $0.activeDirectTasks.removeValue(forKey: taskID) }
        task?.cancel()
    }

    private func onDelegateQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            delegateQueue.async {
                continuation.resume(returning: work())
            }
        }
    }

    // MARK: - Bounded LRU Block Cache

    private func cachedSlice(at offset: UInt64, maxBytes: UInt64) -> Data? {
        state.withLock { state in
            guard let index = state.blockCache.firstIndex(where: {
                $0.offset <= offset && offset < $0.offset + UInt64($0.data.count)
            }) else {
                return nil
            }
            let block = state.blockCache.remove(at: index)
            state.blockCache.append(block)
            let localStart = block.data.startIndex + Int(offset - block.offset)
            let available = block.data.endIndex - localStart
            let count = Int(min(UInt64(available), maxBytes))
            return block.data.subdata(in: localStart..<(localStart + count))
        }
    }

    private func insertCachedBlock(offset: UInt64, data: Data) {
        state.withLock { state in
            guard !state.isStopped else { return }
            state.blockCache.removeAll { $0.offset == offset }
            state.blockCache.append(CachedBlock(offset: offset, data: data))
            if state.blockCache.count > Self.maxCachedBlocks {
                state.blockCache.removeFirst(state.blockCache.count - Self.maxCachedBlocks)
            }
        }
    }
}
