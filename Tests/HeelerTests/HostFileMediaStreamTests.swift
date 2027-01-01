import AVFoundation
import AVKit
import Foundation
import Synchronization
import Testing
import UniformTypeIdentifiers

@testable import Heeler

@Suite("Host file media streaming")
struct HostFileMediaStreamTests {
    private static let movieSize: UInt64 = 700_000_000

    /// Deterministic synthetic byte generator for arbitrary 64-bit offsets so a
    /// 700 MB remote movie can be verified without allocating 700 MB of RAM.
    private static func syntheticBytes(offset: UInt64, count: Int) -> Data {
        var bytes = Data(count: count)
        bytes.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for i in 0..<count {
                let pos = offset &+ UInt64(i)
                ptr[i] = UInt8(truncatingIfNeeded: (pos &* 31) ^ (pos >> 8) ^ (pos >> 16))
            }
        }
        return bytes
    }

    private actor SyntheticMovieHost {
        let size: UInt64
        let delayPerRead: Duration
        private(set) var readCalls = 0

        init(size: UInt64 = HostFileMediaStreamTests.movieSize, delayPerRead: Duration = .zero) {
            self.size = size
            self.delayPerRead = delayPerRead
        }

        nonisolated var files: ChatHostFiles {
            ChatHostFiles(
                status: { [size] _ in
                    RemoteFileStatus(kind: .regular, size: size, modificationTime: 1_700_000_000)
                },
                list: { _ in nil },
                read: { try await self.read($0) },
                home: { "/var/empty" }
            )
        }

        func read(_ range: RemoteFileRange) async throws -> RemoteFileSlice {
            if delayPerRead > .zero {
                try await Task.sleep(for: delayPerRead)
            }
            readCalls += 1
            let available = range.offset < size ? Int(min(UInt64(range.maxBytes), size - range.offset)) : 0
            let data = HostFileMediaStreamTests.syntheticBytes(offset: range.offset, count: available)
            return RemoteFileSlice(data: data, length: size)
        }
    }

    private static func makeCache(policy: HostFileCache.Policy = .init()) -> (HostFileCache, cleanup: () -> Void) {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "HostFileMediaStreamTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        return (
            HostFileCache(root: root, policy: policy),
            { try? FileManager.default.removeItem(at: root) }
        )
    }

    @MainActor
    private static func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<400 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Timed out waiting for condition")
    }

    @MainActor
    @Test("Opening a 700 MB remote movie transitions to streamingMedia in <100ms with 0 full-file reads")
    func opens700MBMovieAsStreamImmediately() async throws {
        let (cache, cleanup) = Self.makeCache()
        defer { cleanup() }
        let host = SyntheticMovieHost(size: Self.movieSize)
        let preview = HostFilePreview(
            path: "/var/empty/genealogy.mp4",
            name: "genealogy.mp4",
            size: Self.movieSize,
            modified: nil,
            files: host.files,
            hostID: UUID(),
            openedBy: "agent-1",
            cache: cache,
            pace: HostFilePace()
        )

        let started = ContinuousClock.now
        preview.open()
        try await Self.waitUntil {
            if case .streamingMedia = preview.phase { return true }
            return false
        }
        let elapsed = started.duration(to: .now)

        #expect(elapsed < .milliseconds(100))
        #expect(await host.readCalls == 0)

        guard case .streamingMedia(let stream) = preview.phase else {
            Issue.record("Expected streamingMedia phase")
            return
        }
        #expect(stream.size == Self.movieSize)
        let streamURL = try #require(stream.streamURL)
        #expect(streamURL.scheme == HostFileMediaStream.urlScheme)
        let asset = try #require(stream.makeAsset())
        #expect(asset.url == streamURL)
        #expect(asset.referenceRestrictions == .forbidAll)

        preview.discard()
    }

    @Test("makeAsset forbids all external media references and streamRange rejects unacceptable paths")
    func referenceRestrictionsAndPathValidation() async throws {
        let host = SyntheticMovieHost(size: 1024)
        let pace = await MainActor.run { HostFilePace() }
        let stream = HostFileMediaStream(
            path: "/var/empty/genealogy.mov",
            fileName: "genealogy.mov",
            kind: .video,
            size: 1024,
            files: host.files,
            pace: pace
        )
        let asset = try #require(stream.makeAsset())
        #expect(asset.referenceRestrictions == .forbidAll)
        #expect(asset.url.scheme == HostFileMediaStream.urlScheme)

        let badStream = HostFileMediaStream(
            path: "",
            fileName: "bad.mov",
            kind: .video,
            size: 1024,
            files: host.files,
            pace: pace
        )
        await #expect(throws: HostFileCopy.Failure.missing) {
            try await badStream.streamRange(offset: 0, length: 16, toEnd: false) { _ in }
        }
    }

    @MainActor
    @Test("In-flight stream read survives preview.discard() for fullscreen and stops cleanly on stop()")
    func streamSurvivesDiscardAndStopsCleanly() async throws {
        let (cache, cleanup) = Self.makeCache()
        defer { cleanup() }
        let wav = Self.makeSyntheticWAV()
        let host = RealMediaHost(bytes: wav, delayPerRead: .milliseconds(20))
        let preview = HostFilePreview(
            path: "/var/empty/tone.wav",
            name: "tone.wav",
            size: UInt64(wav.count),
            modified: nil,
            files: host.files,
            hostID: UUID(),
            openedBy: "agent-1",
            cache: cache,
            pace: HostFilePace()
        )
        preview.open()
        try await Self.waitUntil {
            if case .streamingMedia = preview.phase { return true }
            return false
        }
        guard case .streamingMedia(let stream) = preview.phase else {
            Issue.record("Expected streamingMedia phase")
            return
        }

        let asset = try #require(stream.makeAsset())
        let loadTask = Task { try await asset.load(.isPlayable) }
        try await Task.sleep(for: .milliseconds(5))
        preview.discard()
        #expect(try await loadTask.value)

        stream.stop()
        await #expect(throws: CancellationError.self) {
            try await stream.streamRange(offset: 0, length: 64, toEnd: false) { _ in }
        }
    }

    @MainActor
    @Test("HostFileMediaPlayerRepresentable dismantle pauses player, releases preview closure, and stops stream immediately")
    func mediaViewTeardownPausesReleasesAndStopsStream() async throws {
        let (cache, cleanup) = Self.makeCache()
        defer { cleanup() }
        let wav = Self.makeSyntheticWAV()
        let host = RealMediaHost(bytes: wav)
        var preview: HostFilePreview? = HostFilePreview(
            path: "/var/empty/tone.wav",
            name: "tone.wav",
            size: UInt64(wav.count),
            modified: nil,
            files: host.files,
            hostID: UUID(),
            openedBy: "agent-1",
            cache: cache,
            pace: HostFilePace()
        )
        weak var weakPreview = preview
        preview?.open()
        try await Self.waitUntil {
            if case .streamingMedia = preview?.phase { return true }
            return false
        }
        guard case .streamingMedia(let stream) = preview?.phase else {
            Issue.record("Expected streamingMedia phase")
            return
        }

        let controller = AVPlayerViewController()
        let coordinator = HostFileMediaPlayerRepresentable.Coordinator()
        do {
            let retainedPreview = try #require(preview)
            coordinator.configure(controller: controller, source: .stream(stream)) { error in
                retainedPreview.mediaPlaybackFailed(error)
            }
        }
        preview = nil
        #expect(weakPreview != nil)

        let player = try #require(controller.player)
        #expect(player.currentItem != nil)
        #expect(coordinator.statusObservation != nil)

        HostFileMediaPlayerRepresentable.dismantleUIViewController(controller, coordinator: coordinator)

        #expect(controller.player == nil)
        #expect(player.rate == 0)
        #expect(player.currentItem == nil)
        #expect(coordinator.statusObservation == nil)
        #expect(coordinator.onFailure == nil)
        #expect(coordinator.stream == nil)
        #expect(weakPreview == nil)

        await #expect(throws: CancellationError.self) {
            try await stream.streamRange(offset: 0, length: 64, toEnd: false) { _ in }
        }
    }

    @MainActor
    @Test("openIfNeeded preserves the active stream across fullscreen exit while explicit open restarts")
    func openIfNeededPreservesActiveStreamWhileExplicitOpenRestarts() async throws {
        let (cache, cleanup) = Self.makeCache()
        defer { cleanup() }
        let wav = Self.makeSyntheticWAV()
        let host = RealMediaHost(bytes: wav)
        let preview = HostFilePreview(
            path: "/var/empty/tone.wav",
            name: "tone.wav",
            size: UInt64(wav.count),
            modified: nil,
            files: host.files,
            hostID: UUID(),
            openedBy: "agent-1",
            cache: cache,
            pace: HostFilePace()
        )

        preview.openIfNeeded()
        try await Self.waitUntil {
            if case .streamingMedia = preview.phase { return true }
            return false
        }
        guard case .streamingMedia(let firstStream) = preview.phase else {
            Issue.record("Expected streamingMedia phase")
            return
        }

        preview.openIfNeeded()
        guard case .streamingMedia(let afterReappear) = preview.phase else {
            Issue.record("Expected streamingMedia phase after second openIfNeeded")
            return
        }
        #expect(afterReappear === firstStream)

        let bytes = Mutex(Data())
        try await firstStream.streamRange(offset: 0, length: 32, toEnd: false) { chunk in
            bytes.withLock { $0.append(chunk) }
        }
        #expect(bytes.withLock { $0 }.count == 32)

        preview.open()
        try await Self.waitUntil {
            if case .streamingMedia(let nextStream) = preview.phase {
                return nextStream !== firstStream
            }
            return false
        }
        await #expect(throws: CancellationError.self) {
            try await firstStream.streamRange(offset: 0, length: 32, toEnd: false) { _ in }
        }
    }

    @MainActor
    @Test("Exporting an oversized video after fullscreen discard and openIfNeeded succeeds and keeps the file on disk")
    func exportOversizedVideoSucceedsAfterFullscreenDiscardAndOpenIfNeeded() async throws {
        let (cache, cleanup) = Self.makeCache(
            policy: .init(totalBudget: 1024, lowWater: 512, maxAge: 3 * 86_400)
        )
        defer { cleanup() }
        let wav = Self.makeSyntheticWAV()
        let host = RealMediaHost(bytes: wav)
        let preview = HostFilePreview(
            path: "/var/empty/oversized.wav",
            name: "oversized.wav",
            size: UInt64(wav.count),
            modified: nil,
            files: host.files,
            hostID: UUID(),
            openedBy: "agent-1",
            cache: cache,
            pace: HostFilePace()
        )

        preview.openIfNeeded()
        try await Self.waitUntil {
            if case .streamingMedia = preview.phase { return true }
            return false
        }

        preview.discard()
        preview.openIfNeeded()
        preview.export(.share)

        try await Self.waitUntil { preview.presentedExport != nil }
        let exported = try #require(preview.presentedExport)
        #expect(FileManager.default.fileExists(atPath: exported.url.path))
        #expect(try Data(contentsOf: exported.url) == wav)
    }

    @MainActor
    @Test("Exhausted retries and changed-file errors drive preview to .failed without burning retries on non-transient errors")
    func terminalErrorsDrivePreviewToFailed() async throws {
        let (cache, cleanup) = Self.makeCache()
        defer { cleanup() }
        let wav = Self.makeSyntheticWAV()

        let changedHost = RealMediaHost(bytes: wav, reportedLengthOverride: UInt64(wav.count + 100))
        let changedPreview = HostFilePreview(
            path: "/var/empty/changed.wav",
            name: "changed.wav",
            size: UInt64(wav.count),
            modified: nil,
            files: changedHost.files,
            hostID: UUID(),
            openedBy: "agent-1",
            cache: cache,
            pace: HostFilePace()
        )
        changedPreview.open()
        try await Self.waitUntil {
            if case .streamingMedia = changedPreview.phase { return true }
            return false
        }
        guard case .streamingMedia(let changedStream) = changedPreview.phase else {
            Issue.record("Expected streamingMedia phase")
            return
        }
        await #expect(throws: HostFileCopy.Failure.changed) {
            try await changedStream.streamRange(offset: 0, length: 64, toEnd: false) { _ in }
        }
        try await Self.waitUntil {
            if case .failed = changedPreview.phase { return true }
            return false
        }
        #expect(await changedHost.readCalls == 1)

        let timeoutHost = RealMediaHost(bytes: wav, failFirstReads: 100)
        let timeoutPreview = HostFilePreview(
            path: "/var/empty/timeout.wav",
            name: "timeout.wav",
            size: UInt64(wav.count),
            modified: nil,
            files: timeoutHost.files,
            hostID: UUID(),
            openedBy: "agent-1",
            cache: cache,
            pace: HostFilePace()
        )
        timeoutPreview.open()
        try await Self.waitUntil {
            if case .streamingMedia = timeoutPreview.phase { return true }
            return false
        }
        guard case .streamingMedia(let timeoutStream) = timeoutPreview.phase else {
            Issue.record("Expected streamingMedia phase")
            return
        }
        do {
            try await timeoutStream.streamRange(offset: 0, length: 64, toEnd: false) { _ in }
            Issue.record("Expected timeout error")
        } catch {
        }
        try await Self.waitUntil {
            if case .failed = timeoutPreview.phase { return true }
            return false
        }
        #expect(await timeoutHost.readCalls == HostFileMediaStream.maxTransientRetries + 1)
    }

    @Test("Byte-range probes, 64-bit moov reads, overlapping cache hits, and bounded memory")
    func byteRangeReadsAndBoundedLRUCache() async throws {
        let host = SyntheticMovieHost(size: Self.movieSize)
        let pace = await MainActor.run { HostFilePace() }
        let stream = HostFileMediaStream(
            path: "/var/empty/genealogy.mp4",
            fileName: "genealogy.mp4",
            kind: .video,
            size: Self.movieSize,
            files: host.files,
            pace: pace
        )

        // 1. Initial 2-byte probe at offset 0.
        let probeBytes = Mutex(Data())
        try await stream.streamRange(offset: 0, length: 2, toEnd: false) { chunk in
            probeBytes.withLock { $0.append(chunk) }
        }
        #expect(probeBytes.withLock { $0 } == Self.syntheticBytes(offset: 0, count: 2))
        let readsAfterProbe = await host.readCalls
        #expect(readsAfterProbe == 1)

        // 2. Overlapping header read at offset 0..4096 hits the in-memory block cache (0 extra SFTP reads).
        let headerBytes = Mutex(Data())
        try await stream.streamRange(offset: 0, length: 4096, toEnd: false) { chunk in
            headerBytes.withLock { $0.append(chunk) }
        }
        #expect(headerBytes.withLock { $0 } == Self.syntheticBytes(offset: 0, count: 4096))
        #expect(await host.readCalls == readsAfterProbe)

        // 3. moov atom read near the end of a 700 MB file (offset 699_900_000).
        let moovOffset: UInt64 = 699_900_000
        let moovLength: UInt64 = 100_000
        let moovBytes = Mutex(Data())
        try await stream.streamRange(offset: moovOffset, length: moovLength, toEnd: false) { chunk in
            moovBytes.withLock { $0.append(chunk) }
        }
        #expect(moovBytes.withLock { $0 } == Self.syntheticBytes(offset: moovOffset, count: Int(moovLength)))

        // 4. Sequential playback across > maxCachedBlocks stays strictly bounded in memory.
        let playbackLength: UInt64 = UInt64(HostFileMediaStream.maxCachedBlocks + 4) * UInt64(HostFileMediaStream.maxBlockBytes)
        let receivedCount = Mutex(UInt64(0))
        try await stream.streamRange(offset: 1_000_000, length: playbackLength, toEnd: false) { chunk in
            receivedCount.withLock { $0 += UInt64(chunk.count) }
        }
        #expect(receivedCount.withLock { $0 } == playbackLength)
        #expect(stream.cachedBlockCount <= HostFileMediaStream.maxCachedBlocks)
        #expect(stream.cachedByteCount <= HostFileMediaStream.maxCachedBlocks * HostFileMediaStream.maxBlockBytes)

        stream.stop()
        #expect(stream.cachedBlockCount == 0)
    }

    /// Builds a valid 16-bit mono 8 kHz PCM WAV file (0.1s) in memory for
    /// real end-to-end `AVURLAsset` / `AVAssetResourceLoaderDelegate` tests.
    private static func makeSyntheticWAV(sampleCount: Int = 800) -> Data {
        let dataSize = UInt32(sampleCount * 2)
        let riffSize = UInt32(36) + dataSize
        var wav = Data()
        wav.append(contentsOf: "RIFF".utf8)
        withUnsafeBytes(of: riffSize.littleEndian) { wav.append(contentsOf: $0) }
        wav.append(contentsOf: "WAVE".utf8)
        wav.append(contentsOf: "fmt ".utf8)
        withUnsafeBytes(of: UInt32(16).littleEndian) { wav.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt16(1).littleEndian) { wav.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt16(1).littleEndian) { wav.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(8000).littleEndian) { wav.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(16000).littleEndian) { wav.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt16(2).littleEndian) { wav.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt16(16).littleEndian) { wav.append(contentsOf: $0) }
        wav.append(contentsOf: "data".utf8)
        withUnsafeBytes(of: dataSize.littleEndian) { wav.append(contentsOf: $0) }
        wav.append(Data(count: Int(dataSize)))
        return wav
    }

    private actor RealMediaHost {
        let bytes: Data
        let delayPerRead: Duration
        let reportedLengthOverride: UInt64?
        private var failuresRemaining: Int
        private(set) var readCalls = 0

        init(
            bytes: Data,
            failFirstReads: Int = 0,
            delayPerRead: Duration = .zero,
            reportedLengthOverride: UInt64? = nil
        ) {
            self.bytes = bytes
            self.failuresRemaining = failFirstReads
            self.delayPerRead = delayPerRead
            self.reportedLengthOverride = reportedLengthOverride
        }

        nonisolated var files: ChatHostFiles {
            ChatHostFiles(
                status: { [bytes] _ in
                    RemoteFileStatus(kind: .regular, size: UInt64(bytes.count), modificationTime: 1_700_000_000)
                },
                list: { _ in nil },
                read: { try await self.read($0) },
                home: { "/var/empty" }
            )
        }

        func read(_ range: RemoteFileRange) async throws -> RemoteFileSlice {
            if delayPerRead > .zero {
                try await Task.sleep(for: delayPerRead)
            }
            readCalls += 1
            if failuresRemaining > 0 {
                failuresRemaining -= 1
                throw TransportError.hostFileTimedOut
            }
            let start = min(bytes.count, Int(range.offset))
            let end = min(bytes.count, start + range.maxBytes)
            return RemoteFileSlice(
                data: bytes[start..<end],
                length: reportedLengthOverride ?? UInt64(bytes.count)
            )
        }
    }

    @Test("Cancelling or stopping an open-ended stream terminates promptly without hanging")
    func cancelAndStopOpenEndedStreams() async throws {
        let host = SyntheticMovieHost(size: Self.movieSize, delayPerRead: .milliseconds(5))
        let pace = await MainActor.run { HostFilePace() }
        let stream = HostFileMediaStream(
            path: "/var/empty/genealogy.mp4",
            fileName: "genealogy.mp4",
            kind: .video,
            size: Self.movieSize,
            files: host.files,
            pace: pace
        )

        // Test single-request cancellation via Task cancellation.
        let chunksBeforeCancel = Mutex(0)
        let streamTask = Task {
            try await stream.streamRange(offset: 0, length: 0, toEnd: true) { _ in
                chunksBeforeCancel.withLock { $0 += 1 }
            }
        }
        for _ in 0..<100 where chunksBeforeCancel.withLock({ $0 }) == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        streamTask.cancel()
        do {
            try await streamTask.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            // Expected.
        }

        // Test stop() cancelling an active open-ended stream.
        let stopTask = Task {
            try await stream.streamRange(offset: 10_000_000, length: 0, toEnd: true) { _ in }
        }
        try await Task.sleep(for: .milliseconds(10))
        stream.stop()
        do {
            try await stopTask.value
            Issue.record("Expected CancellationError after stop()")
        } catch is CancellationError {
            // Expected.
        }
        #expect(stream.cachedBlockCount == 0)
    }

    @Test("AVURLAsset loads real WAV end-to-end through resourceLoader, retries transient errors, and fails cleanly on persistent errors")
    func avURLAssetEndToEndResourceLoaderAndRetry() async throws {
        let wav = Self.makeSyntheticWAV()
        let pace = await MainActor.run { HostFilePace() }

        // 1. Happy path + transient timeout recovery (fails first 2 reads, succeeds on 3rd).
        let flakyHost = RealMediaHost(bytes: wav, failFirstReads: 2)
        let stream = HostFileMediaStream(
            path: "/var/empty/tone.wav",
            fileName: "tone.wav",
            kind: .audio,
            size: UInt64(wav.count),
            files: flakyHost.files,
            pace: pace,
            retryDelay: .milliseconds(5)
        )
        let asset = try #require(stream.makeAsset())
        let isPlayable = try await asset.load(.isPlayable)
        let duration = try await asset.load(.duration)
        #expect(isPlayable)
        #expect(duration.seconds > 0)
        #expect(await flakyHost.readCalls >= 3)
        stream.stop()

        let failingHost = RealMediaHost(bytes: wav, failFirstReads: 100)
        let failingStream = HostFileMediaStream(
            path: "/var/empty/broken.wav",
            fileName: "broken.wav",
            kind: .audio,
            size: UInt64(wav.count),
            files: failingHost.files,
            pace: pace,
            retryDelay: .milliseconds(1)
        )
        let failingAsset = try #require(failingStream.makeAsset())
        do {
            _ = try await failingAsset.load(.duration)
            Issue.record("Expected AVURLAsset load to fail when all SFTP reads fail")
        } catch {
            // Expected: resourceLoader called finishLoading(with: error).
        }
        #expect(await failingHost.readCalls >= HostFileMediaStream.maxTransientRetries + 1)
        failingStream.stop()
    }

    @Test("HostFileCache.keep never returns a deleted URL when a file exceeds lowWater or totalBudget")
    func cacheKeepOversizedFileNeverReturnsDeletedURL() async throws {
        let (cache, cleanup) = Self.makeCache(
            policy: .init(totalBudget: 1024, lowWater: 512, maxAge: 3 * 86_400)
        )
        defer { cleanup() }

        let hostID = UUID()
        let oversized = Data(repeating: 0xAB, count: 2048)
        let key = try #require(
            HostFileCache.Key(
                hostID: hostID,
                path: "/var/empty/big.mp4",
                size: UInt64(oversized.count),
                modificationTime: 100
            )
        )

        let download = try await cache.newDownload(named: "big.mp4")
        try oversized.write(to: download)

        // File exceeds both lowWater (512) and totalBudget (1024): keep must return nil
        // and leave the caller's download intact on disk instead of moving and deleting it.
        let kept = await cache.keep(download, for: key, openedBy: "agent-1")
        #expect(kept == nil)
        #expect(FileManager.default.fileExists(atPath: download.path))
        #expect(try Data(contentsOf: download) == oversized)

        await cache.discard(download)
    }

    @MainActor
    @Test("Already-cached local video still opens directly as .media(url) without streaming")
    func cachedLocalVideoOpensDirectlyAsMedia() async throws {
        let (cache, cleanup) = Self.makeCache()
        defer { cleanup() }

        let hostID = UUID()
        let smallVideo = Data(repeating: 0x42, count: 1024)
        let path = "/var/empty/clip.mp4"
        let key = try #require(
            HostFileCache.Key(
                hostID: hostID,
                path: path,
                size: UInt64(smallVideo.count),
                modificationTime: 1_700_000_000
            )
        )
        let kept = try #require(await cache.keep(smallVideo, named: "clip.mp4", for: key, openedBy: "agent-1"))

        let host = SyntheticMovieHost(size: UInt64(smallVideo.count))
        let preview = HostFilePreview(
            path: path,
            name: "clip.mp4",
            size: UInt64(smallVideo.count),
            modified: nil,
            files: host.files,
            hostID: hostID,
            openedBy: "agent-1",
            cache: cache,
            pace: HostFilePace()
        )
        preview.open()
        try await Self.waitUntil {
            if case .media = preview.phase { return true }
            return false
        }

        guard case .media(let url) = preview.phase else {
            Issue.record("Expected local .media phase for cached video")
            return
        }
        #expect(url == kept)
        #expect(await host.readCalls == 0)
    }

    @Test("Content type UTI resolves known video/audio extensions and falls back cleanly")
    func contentTypeResolution() {
        #expect(HostFileMediaStream.contentTypeIdentifier(for: "movie.mp4", kind: .video) == UTType.mpeg4Movie.identifier)
        #expect(HostFileMediaStream.contentTypeIdentifier(for: "clip.mov", kind: .video) == UTType.quickTimeMovie.identifier)
        #expect(HostFileMediaStream.contentTypeIdentifier(for: "track.mp3", kind: .audio) == UTType.mp3.identifier)
        #expect(HostFileMediaStream.contentTypeIdentifier(for: "noext", kind: .video) == UTType.mpeg4Movie.identifier)
        #expect(HostFileMediaStream.contentTypeIdentifier(for: "noext", kind: .audio) == UTType.audio.identifier)
    }
}
