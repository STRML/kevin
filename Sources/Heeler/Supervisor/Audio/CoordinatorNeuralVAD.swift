import Foundation
import HeelerVoice
import os

/// Optional on-device Silero neural VAD wrapper backed by FluidAudio's `VadManager`.
///
/// CoreML weights are never bundled in the IPA and never auto-downloaded silently:
/// they live in a backup-excluded `Application Support/Heeler/VadCoreML` directory
/// (mirroring `KokoroCoreMLTTSProvider`). When the model is not installed or still
/// warming, `ingestAndLatestProbability(_:)` returns `nil` synchronously so
/// `CoordinatorVAD` seamlessly falls back to its adaptive RMS detector.
final class CoordinatorNeuralVAD: Sendable {
    struct Reading: Equatable, Sendable {
        let probability: Float
        let sequence: UInt64
    }

    static let chunkSize = VadManager.chunkSize
    static let sampleRate = VadManager.sampleRate
    static let maxStaleSamples = VadManager.chunkSize * 2
    static let maxStaleAge: TimeInterval = 0.75

    private static let readyMarkerFilename = ".silero-vad-v6-ready"
    private static let maxPendingSamples = VadManager.chunkSize * 4

    private struct MutableState: Sendable {
        var isLoaded = false
        var latestProbability: Float?
        var latestProbabilitySequence: UInt64 = 0
        var latestProbabilityUpdatedAt: TimeInterval?
        var samplesIngestedSinceLastUpdate: Int = 0
        var pendingSamples: [Float] = []
        var isProcessing = false
        var resetGeneration: UInt64 = 0
    }

    private actor Core {
        private let rootDirectoryURL: URL?
        private var manager: VadManager?
        private var streamState: VadStreamState = .initial()
        private var streamGeneration: UInt64 = 0
        private var activePrepareTask: Task<VadManager, Error>?

        init(directory: URL?) {
            self.rootDirectoryURL = directory
        }

        func isInstalled() -> Bool {
            guard let root = resolvedRootURL() else { return false }
            let marker = root.appendingPathComponent(CoordinatorNeuralVAD.readyMarkerFilename)
            return FileManager.default.fileExists(atPath: marker.path)
        }

        func loadIfInstalled() async -> Bool {
            if manager != nil { return true }
            guard let root = resolvedRootURL(), isInstalled() else { return false }
            do {
                _ = try await ensureLoadedManager(root: root)
                return true
            } catch {
                return false
            }
        }

        func downloadAndWarm() async throws {
            guard let root = resolvedRootURL() else {
                throw VadError.modelLoadingFailed
            }
            if manager != nil { return }
            try CoordinatorNeuralVAD.ensureBackupExcludedDirectory(at: root)
            let created = try await ensureLoadedManager(root: root)
            try CoordinatorNeuralVAD.writeReadyMarker(at: root)
            manager = created
            streamState = await created.makeStreamState()
        }

        func processChunk(_ chunk: [Float], generation: UInt64) async -> Float? {
            guard chunk.count == VadManager.chunkSize, let manager else { return nil }
            if generation < streamGeneration {
                return nil
            }
            if generation > streamGeneration {
                streamGeneration = generation
                streamState = await manager.makeStreamState()
            }
            do {
                let result = try await manager.processStreamingChunk(chunk, state: streamState)
                guard generation == streamGeneration else { return nil }
                streamState = result.state
                return result.probability
            } catch {
                return nil
            }
        }

        func resetStreamState(generation: UInt64) async {
            guard generation >= streamGeneration else { return }
            streamGeneration = generation
            if let manager {
                streamState = await manager.makeStreamState()
            } else {
                streamState = .initial()
            }
        }

        func unloadFromMemory() async {
            activePrepareTask?.cancel()
            activePrepareTask = nil
            manager = nil
            streamState = .initial()
        }

        private func ensureLoadedManager(root: URL) async throws -> VadManager {
            if let existing = manager { return existing }
            if let existingTask = activePrepareTask {
                return try await existingTask.value
            }
            let task = Task<VadManager, Error> {
                try await VadManager(config: .default, modelDirectory: root)
            }
            activePrepareTask = task
            do {
                let created = try await task.value
                activePrepareTask = nil
                manager = created
                streamState = await created.makeStreamState()
                return created
            } catch {
                activePrepareTask = nil
                throw error
            }
        }

        private func resolvedRootURL() -> URL? {
            rootDirectoryURL ?? CoordinatorNeuralVAD.defaultModelsRoot()
        }
    }

    private let core: Core
    private let clock: @Sendable () -> TimeInterval
    private let state = OSAllocatedUnfairLock(initialState: MutableState())

    init(
        directory: URL? = nil,
        clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.core = Core(directory: directory)
        self.clock = clock
    }

    static func isReadingFresh(samplesSinceUpdate: Int, age: TimeInterval) -> Bool {
        samplesSinceUpdate <= maxStaleSamples && age >= 0 && age <= maxStaleAge
    }

    static func defaultModelsRoot() -> URL? {
        guard let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first else {
            return nil
        }
        return appSupport
            .appendingPathComponent("Heeler", isDirectory: true)
            .appendingPathComponent("VadCoreML", isDirectory: true)
    }

    /// True once the Silero CoreML model is loaded in memory and ready for inference.
    var isReady: Bool {
        state.withLock { $0.isLoaded }
    }

    /// Returns whether the model weights are already installed on disk without downloading.
    func isInstalled() async -> Bool {
        await core.isInstalled()
    }

    /// Loads the model into memory only if weights are already installed on disk.
    /// Never performs a network download.
    @discardableResult
    func loadIfInstalled() async -> Bool {
        let loaded = await core.loadIfInstalled()
        if loaded {
            state.withLock { $0.isLoaded = true }
        }
        return loaded
    }

    /// Explicitly downloads (if needed) and warms the Silero CoreML model into memory.
    func downloadAndWarm() async throws {
        try await core.downloadAndWarm()
        state.withLock { $0.isLoaded = true }
    }

    /// Releases the CoreML model and resets any cached streaming state.
    func unloadFromMemory() async {
        let generation = state.withLock { s -> UInt64 in
            s.resetGeneration &+= 1
            s.isLoaded = false
            s.latestProbability = nil
            s.latestProbabilityUpdatedAt = nil
            s.samplesIngestedSinceLastUpdate = 0
            s.pendingSamples.removeAll(keepingCapacity: false)
            return s.resetGeneration
        }
        await core.resetStreamState(generation: generation)
        await core.unloadFromMemory()
    }

    /// Resets buffered samples, cached probability, and Silero recurrent state.
    func reset() {
        let generation = state.withLock { s -> UInt64 in
            s.resetGeneration &+= 1
            s.latestProbability = nil
            s.latestProbabilityUpdatedAt = nil
            s.samplesIngestedSinceLastUpdate = 0
            s.pendingSamples.removeAll(keepingCapacity: true)
            return s.resetGeneration
        }
        let core = self.core
        Task.detached(priority: .utility) {
            await core.resetStreamState(generation: generation)
        }
    }

    /// Synchronous, non-blocking entry point safe to call from `@MainActor receivePCM`.
    ///
    /// Accumulates exact 4096-sample chunks (256 ms at 16 kHz) before invoking `VadManager`
    /// on a background task, and returns the most recently completed chunk's speech
    /// reading (or `nil` if the model is unavailable, no chunk has completed yet, or
    /// the cached score has gone stale).
    func ingestAndLatestReading(_ pcm: Data) -> Reading? {
        let now = clock()
        guard !pcm.isEmpty else {
            return state.withLock { Self.freshReading(in: $0, now: now) }
        }

        let isLoaded = state.withLock { $0.isLoaded }
        guard isLoaded else { return nil }

        let samples = Self.floatSamples(from: pcm)
        guard !samples.isEmpty else {
            return state.withLock { Self.freshReading(in: $0, now: now) }
        }

        let work: (chunk: [Float], generation: UInt64)?
        let cachedReading: Reading?
        (work, cachedReading) = state.withLock { s in
            guard s.isLoaded else { return (nil, nil) }
            s.samplesIngestedSinceLastUpdate += samples.count
            s.pendingSamples.append(contentsOf: samples)
            if s.pendingSamples.count > Self.maxPendingSamples {
                s.pendingSamples.removeFirst(s.pendingSamples.count - Self.maxPendingSamples)
            }
            let reading = Self.freshReading(in: s, now: now)
            if !s.isProcessing && s.pendingSamples.count >= Self.chunkSize {
                let chunk = Array(s.pendingSamples.prefix(Self.chunkSize))
                s.pendingSamples.removeFirst(Self.chunkSize)
                s.isProcessing = true
                return ((chunk, s.resetGeneration), reading)
            }
            return (nil, reading)
        }

        if let work {
            let core = self.core
            Task.detached(priority: .userInitiated) { [weak self] in
                guard let self else { return }
                await self.drainChunks(initialChunk: work.chunk, initialGeneration: work.generation, core: core)
            }
        }
        return cachedReading
    }

    func ingestAndLatestProbability(_ pcm: Data) -> Float? {
        ingestAndLatestReading(pcm)?.probability
    }

    private static func freshReading(in state: MutableState, now: TimeInterval) -> Reading? {
        guard state.isLoaded,
            let probability = state.latestProbability,
            let updatedAt = state.latestProbabilityUpdatedAt,
            isReadingFresh(samplesSinceUpdate: state.samplesIngestedSinceLastUpdate, age: now - updatedAt)
        else {
            return nil
        }
        return Reading(probability: probability, sequence: state.latestProbabilitySequence)
    }

    private func drainChunks(initialChunk: [Float], initialGeneration: UInt64, core: Core) async {
        var currentChunk = initialChunk
        var currentGeneration = initialGeneration

        while true {
            let probability = await core.processChunk(currentChunk, generation: currentGeneration)
            let capturedGeneration = currentGeneration
            let updatedAt = clock()
            let next: (chunk: [Float], generation: UInt64)? = state.withLock { s in
                if let probability, s.isLoaded, s.resetGeneration == capturedGeneration {
                    s.latestProbability = probability
                    s.latestProbabilitySequence &+= 1
                    s.latestProbabilityUpdatedAt = updatedAt
                    s.samplesIngestedSinceLastUpdate = 0
                }
                if s.isLoaded && s.pendingSamples.count >= Self.chunkSize {
                    let chunk = Array(s.pendingSamples.prefix(Self.chunkSize))
                    s.pendingSamples.removeFirst(Self.chunkSize)
                    return (chunk, s.resetGeneration)
                }
                s.isProcessing = false
                return nil
            }
            guard let next else { return }
            currentChunk = next.chunk
            currentGeneration = next.generation
        }
    }

    private static func floatSamples(from pcm: Data) -> [Float] {
        let sampleCount = pcm.count / MemoryLayout<Int16>.size
        guard sampleCount > 0 else { return [] }
        return pcm.withUnsafeBytes { raw in
            var result = [Float]()
            result.reserveCapacity(sampleCount)
            for index in 0..<sampleCount {
                let offset = index * 2
                let bits = UInt16(raw[offset]) | (UInt16(raw[offset + 1]) << 8)
                result.append(Float(Int16(bitPattern: bits)) / 32_768.0)
            }
            return result
        }
    }

    private static func ensureBackupExcludedDirectory(at url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? target.setResourceValues(values)
    }

    private static func writeReadyMarker(at root: URL) throws {
        let marker = root.appendingPathComponent(readyMarkerFilename)
        try Data("v6\n".utf8).write(to: marker, options: [.atomic])
    }
}
