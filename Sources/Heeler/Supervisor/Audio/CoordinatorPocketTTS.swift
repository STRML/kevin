import Foundation
import HeelerVoice
import os

/// On-device PocketTTS Small (18M) CoreML/ANE streaming text-to-speech provider.
///
/// Uses a single `MLState` multifunction package on the Neural Engine with the
/// Mimi decoder in fp32 on CPU. Model weights are never bundled in the app IPA:
/// they download on explicit user request into a backup-excluded subdirectory
/// of Application Support and unload from RAM on backgrounding / memory warning.
actor PocketTTSCoreMLProvider: CoordinatorLocalTTSProvider {
    enum PocketError: Error, Equatable, Sendable, LocalizedError {
        case notDownloaded
        case storageUnavailable
        case emptyOutput
        case timedOut

        var errorDescription: String? {
            switch self {
            case .notDownloaded:
                String(localized: "Download the PocketTTS voice model in Coordinator Settings first.")
            case .storageUnavailable:
                String(localized: "Could not access local storage for the PocketTTS voice model.")
            case .emptyOutput:
                String(localized: "PocketTTS speech synthesis produced no audio.")
            case .timedOut:
                String(localized: "PocketTTS synthesis timed out.")
            }
        }
    }

    struct VoiceOption: Identifiable, Equatable, Hashable, Sendable {
        let id: String
        let label: String
    }

    static let curatedVoices: [VoiceOption] = [
        VoiceOption(id: "alba", label: "Alba (Default)"),
        VoiceOption(id: "marius", label: "Marius"),
        VoiceOption(id: "javert", label: "Javert"),
        VoiceOption(id: "jean", label: "Jean"),
        VoiceOption(id: "fantine", label: "Fantine"),
        VoiceOption(id: "cosette", label: "Cosette"),
        VoiceOption(id: "eponine", label: "Eponine"),
        VoiceOption(id: "azelma", label: "Azelma"),
    ]

    private static let logger = Logger(subsystem: "com.samuelreed.kevin", category: "PocketTTS")
    private var models: CoordinatorTTSModelDirectory
    private var manager: PocketTtsSmallManager?
    private var activeDownloadTask: Task<Int64, Error>?
    private var activePrepareTask: Task<PocketTtsSmallManager, Error>?
    private var availableVoiceIDs: Set<String> = Set(curatedVoices.map(\.id))

    init(directory: URL? = nil) {
        self.models = CoordinatorTTSModelDirectory(
            override: directory, folder: "PocketTTS18m", readyMarkerFilename: ".pocket-tts-18m-ready")
    }

    static func resolvedVoice(_ raw: String, allowed: Set<String> = Set(curatedVoices.map(\.id))) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, allowed.contains(trimmed) else {
            return PocketTtsSmallModel.english18m.defaultVoice
        }
        return trimmed
    }

    // MARK: - CoordinatorLocalTTSProvider

    func status() async -> CoordinatorLocalTTSState {
        if activeDownloadTask != nil {
            return .downloading
        }
        guard let installed = models.installed() else {
            return .notDownloaded
        }
        return .ready(byteCount: installed.bytes)
    }

    func isInstalled() async -> Bool {
        models.installed() != nil
    }

    func downloadAndPrepare(voice: String) async throws -> Int64 {
        if let activeDownloadTask {
            return try await activeDownloadTask.value
        }
        guard let root = models.root else {
            throw PocketError.storageUnavailable
        }
        let chosenVoice = Self.resolvedVoice(voice, allowed: availableVoiceIDs)
        let marker = models.marker(in: root)
        let task = Task<Int64, Error> {
            try CoordinatorTTSModelDirectory.prepare(at: root)
            let created = PocketTtsSmallManager(
                model: .english18m,
                defaultVoice: chosenVoice,
                computeUnits: .cpuAndNeuralEngine,
                mimiPrecision: .fp32)
            try await created.initialize(directory: root)
            try Task.checkCancellation()
            try Data("ok".utf8).write(to: marker, options: .atomic)
            let bytes = CoordinatorTTSModelDirectory.byteCount(at: root)
            let voices = (try? await created.availableVoices()) ?? []
            await self.installPreparedManager(created, root: root, byteCount: bytes, voices: voices)
            return bytes
        }
        activeDownloadTask = task
        defer { activeDownloadTask = nil }
        return try await task.value
    }

    func prewarm(voice: String) async {
        guard let root = models.installedRoot else { return }
        let chosenVoice = Self.resolvedVoice(voice, allowed: availableVoiceIDs)
        let started = ContinuousClock.now
        guard let activeManager = try? await Self.runWithTimeout(seconds: 15, operation: {
            try await self.ensurePreparedManager(root: root, voice: chosenVoice)
        }) else {
            Self.logger.error("PocketTTS prewarm timed out or failed")
            return
        }
        await activeManager.setDefaultVoice(chosenVoice)
        let elapsedMs = CoordinatorTTSModelDirectory.milliseconds(started.duration(to: .now))
        Self.logger.info("PocketTTS prewarm ready in \(elapsedMs, format: .fixed(precision: 0))ms (voice=\(chosenVoice, privacy: .public))")
    }

    func synthesize(text: String, voice: String, speed: Double) async throws -> Data {
        _ = speed
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return Data() }
        guard let root = models.installedRoot else {
            throw PocketError.notDownloaded
        }
        let chosenVoice = Self.resolvedVoice(voice, allowed: availableVoiceIDs)
        let started = ContinuousClock.now
        let wav: Data
        do {
            wav = try await Self.runWithTimeout(seconds: 6) {
                let activeManager = try await self.ensurePreparedManager(root: root, voice: chosenVoice)
                return try await activeManager.synthesize(text: trimmed, voice: chosenVoice)
            }
        } catch {
            Self.logger.error("PocketTTS synth failed (chars=\(trimmed.count)): \(error.localizedDescription, privacy: .public)")
            throw error
        }
        let elapsedMs = CoordinatorTTSModelDirectory.milliseconds(started.duration(to: .now))
        Self.logger.info("PocketTTS synth ok in \(elapsedMs, format: .fixed(precision: 0))ms (chars=\(trimmed.count), bytes=\(wav.count))")
        guard !wav.isEmpty else { throw PocketError.emptyOutput }
        return wav
    }

    /// True non-blocking timeout: unlike `withThrowingTaskGroup`, returns
    /// immediately on deadline even when CoreML ignores task cancellation.
    private static func runWithTimeout<T: Sendable>(
        seconds: Double,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let state = TimeoutGate<T>()
        return try await withCheckedThrowingContinuation { continuation in
            state.install(continuation)
            let work = Task.detached(priority: .userInitiated) {
                do {
                    let value = try await operation()
                    state.resolve(.success(value))
                } catch {
                    state.resolve(.failure(error))
                }
            }
            Task.detached(priority: .userInitiated) {
                try? await Task.sleep(for: .seconds(seconds))
                if state.resolve(.failure(PocketError.timedOut)) {
                    work.cancel()
                }
            }
        }
    }

    private final class TimeoutGate<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Error>?
        private var settled = false

        func install(_ cont: CheckedContinuation<T, Error>) {
            lock.lock()
            continuation = cont
            lock.unlock()
        }

        @discardableResult
        func resolve(_ result: Result<T, Error>) -> Bool {
            lock.lock()
            guard !settled, let cont = continuation else {
                lock.unlock()
                return false
            }
            settled = true
            continuation = nil
            lock.unlock()
            cont.resume(with: result)
            return true
        }
    }

    func unloadFromMemory() async {
        activePrepareTask?.cancel()
        activePrepareTask = nil
        manager = nil
    }

    func removeDownloadedModel() async throws {
        activeDownloadTask?.cancel()
        activeDownloadTask = nil
        await unloadFromMemory()
        try models.remove()
    }

    // MARK: - Helpers

    private func ensurePreparedManager(root: URL, voice: String) async throws -> PocketTtsSmallManager {
        if let existing = manager {
            return existing
        }
        if let existingTask = activePrepareTask {
            return try await existingTask.value
        }
        let task = Task<PocketTtsSmallManager, Error> {
            let created = PocketTtsSmallManager(
                model: .english18m,
                defaultVoice: voice,
                computeUnits: .cpuAndNeuralEngine,
                mimiPrecision: .fp32)
            try await created.initialize(directory: root)
            return created
        }
        activePrepareTask = task
        do {
            let created = try await task.value
            activePrepareTask = nil
            manager = created
            if let voices = try? await created.availableVoices(), !voices.isEmpty {
                availableVoiceIDs = Set(voices)
            }
            return created
        } catch {
            activePrepareTask = nil
            throw error
        }
    }

    private func installPreparedManager(
        _ prepared: PocketTtsSmallManager,
        root: URL,
        byteCount: Int64,
        voices: [String]
    ) {
        manager = prepared
        models.didInstall(at: root, bytes: byteCount)
        if !voices.isEmpty {
            availableVoiceIDs = Set(voices)
        }
    }
}
