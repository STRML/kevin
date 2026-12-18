import FluidAudio
import Foundation

/// On-device Kokoro-82M CoreML/ANE text-to-speech provider.
///
/// Model weights are NEVER bundled in the app IPA: they download on explicit
/// user request into a backup-excluded subdirectory of Application Support,
/// stay strictly offline during synthesis once installed, and unload from RAM
/// when the app backgrounds.
actor KokoroCoreMLTTSProvider: CoordinatorLocalTTSProvider {
    enum KokoroError: Error, Equatable, Sendable, LocalizedError {
        case notDownloaded
        case storageUnavailable
        case emptyOutput

        var errorDescription: String? {
            switch self {
            case .notDownloaded:
                String(localized: "Download the Kokoro voice model in Coordinator Settings first.")
            case .storageUnavailable:
                String(localized: "Could not access local storage for the Kokoro voice model.")
            case .emptyOutput:
                String(localized: "Kokoro speech synthesis produced no audio.")
            }
        }
    }

    struct VoiceOption: Identifiable, Equatable, Hashable, Sendable {
        let id: String
        let label: String
    }

    static let curatedVoices: [VoiceOption] = [
        VoiceOption(id: "af_heart", label: "Heart (US Female)"),
        VoiceOption(id: "af_bella", label: "Bella (US Female)"),
        VoiceOption(id: "af_nova", label: "Nova (US Female)"),
        VoiceOption(id: "af_sky", label: "Sky (US Female)"),
        VoiceOption(id: "af_sarah", label: "Sarah (US Female)"),
        VoiceOption(id: "am_adam", label: "Adam (US Male)"),
        VoiceOption(id: "am_echo", label: "Echo (US Male)"),
        VoiceOption(id: "am_michael", label: "Michael (US Male)"),
        VoiceOption(id: "bf_emma", label: "Emma (UK Female)"),
        VoiceOption(id: "bm_george", label: "George (UK Male)"),
    ]

    private static let readyMarkerFilename = ".kokoro-ane-v3-ready"
    private let rootDirectoryURL: URL?
    private var manager: KokoroAneManager?
    private var warmedVoices: Set<String> = []
    private var activeDownloadTask: Task<Int64, Error>?
    private var activePrepareTask: Task<KokoroAneManager, Error>?

    init(directory: URL? = nil) {
        self.rootDirectoryURL = directory
    }

    static func defaultModelsRoot() -> URL? {
        guard let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first else {
            return nil
        }
        return appSupport
            .appendingPathComponent("Heeler", isDirectory: true)
            .appendingPathComponent("KokoroCoreML", isDirectory: true)
    }

    static func resolvedVoice(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, KokoroAneConstants.englishVoices.contains(trimmed) else {
            return KokoroAneConstants.defaultVoice
        }
        return trimmed
    }

    static func clampedSpeed(_ speed: Double) -> Float {
        guard speed.isFinite else { return KokoroAneConstants.defaultSpeed }
        return Float(min(max(speed, 0.5), 2.0))
    }

    // MARK: - CoordinatorLocalTTSProvider

    func status() async -> CoordinatorLocalTTSState {
        if activeDownloadTask != nil {
            return .downloading
        }
        guard let root = resolvedRootURL(), isInstalledOnDisk(at: root) else {
            return .notDownloaded
        }
        return .ready(byteCount: Self.directoryByteCount(at: root))
    }

    func isInstalled() async -> Bool {
        guard let root = resolvedRootURL() else { return false }
        return isInstalledOnDisk(at: root)
    }

    func downloadAndPrepare(voice: String) async throws -> Int64 {
        if let activeDownloadTask {
            return try await activeDownloadTask.value
        }
        guard let root = resolvedRootURL() else {
            throw KokoroError.storageUnavailable
        }
        let chosenVoice = Self.resolvedVoice(voice)
        let task = Task<Int64, Error> {
            try Self.ensureBackupExcludedDirectory(at: root)
            let created = KokoroAneManager(
                variant: .english,
                defaultVoice: chosenVoice,
                directory: root,
                computeUnits: .default,
                version: .v3)
            do {
                try await created.initialize()
                try Task.checkCancellation()
                try Self.writeReadyMarker(at: root)
                let bytes = Self.directoryByteCount(at: root)
                await self.installPreparedManager(created)
                return bytes
            } catch {
                await created.cleanup()
                throw error
            }
        }
        activeDownloadTask = task
        defer { activeDownloadTask = nil }
        return try await task.value
    }

    func prewarm(voice: String) async {
        guard let root = resolvedRootURL(), isInstalledOnDisk(at: root) else { return }
        let chosenVoice = Self.resolvedVoice(voice)
        if manager != nil, warmedVoices.contains(chosenVoice) { return }
        guard let activeManager = try? await ensurePreparedManager(root: root, voice: chosenVoice) else {
            return
        }
        guard !Task.isCancelled else { return }
        if !warmedVoices.contains(chosenVoice) {
            // Run a tiny 1-word warmup so CoreML compiles & caches this voice's
            // embedding graph ahead of time instead of stalling 20s on first speech.
            if let wav = try? await activeManager.synthesize(
                text: "ok",
                voice: chosenVoice,
                speed: KokoroAneConstants.defaultSpeed
            ), !wav.isEmpty {
                warmedVoices.insert(chosenVoice)
            }
        }
    }

    func synthesize(text: String, voice: String, speed: Double) async throws -> Data {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return Data() }
        guard let root = resolvedRootURL(), isInstalledOnDisk(at: root) else {
            throw KokoroError.notDownloaded
        }
        let chosenVoice = Self.resolvedVoice(voice)
        let speedValue = Self.clampedSpeed(speed)
        let activeManager = try await ensurePreparedManager(root: root, voice: chosenVoice)
        let wav = try await activeManager.synthesize(
            text: trimmed,
            voice: chosenVoice,
            speed: speedValue)
        guard !wav.isEmpty else { throw KokoroError.emptyOutput }
        warmedVoices.insert(chosenVoice)
        return wav
    }

    private func ensurePreparedManager(root: URL, voice: String) async throws -> KokoroAneManager {
        if let existing = manager {
            return existing
        }
        if let existingTask = activePrepareTask {
            return try await existingTask.value
        }
        let task = Task<KokoroAneManager, Error> {
            let created = KokoroAneManager(
                variant: .english,
                defaultVoice: voice,
                directory: root,
                computeUnits: .default,
                version: .v3)
            try await created.initialize()
            return created
        }
        activePrepareTask = task
        do {
            let created = try await task.value
            activePrepareTask = nil
            manager = created
            return created
        } catch {
            activePrepareTask = nil
            throw error
        }
    }

    func unloadFromMemory() async {
        activePrepareTask?.cancel()
        activePrepareTask = nil
        warmedVoices.removeAll()
        let existing = manager
        manager = nil
        if let existing {
            await existing.cleanup()
        }
    }

    func removeDownloadedModel() async throws {
        activeDownloadTask?.cancel()
        activeDownloadTask = nil
        await unloadFromMemory()
        guard let root = resolvedRootURL() else { return }
        if FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.removeItem(at: root)
        }
    }

    // MARK: - Helpers

    private func installPreparedManager(_ prepared: KokoroAneManager) {
        manager = prepared
    }

    private func resolvedRootURL() -> URL? {
        rootDirectoryURL ?? Self.defaultModelsRoot()
    }

    private func isInstalledOnDisk(at root: URL) -> Bool {
        let marker = root.appendingPathComponent(Self.readyMarkerFilename)
        guard FileManager.default.fileExists(atPath: marker.path) else { return false }
        return Self.directoryByteCount(at: root) > 1024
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
        try Data("v3\n".utf8).write(to: marker, options: [.atomic])
    }

    static func directoryByteCount(at root: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                values.isRegularFile == true,
                let size = values.fileSize
            else { continue }
            total += Int64(size)
        }
        return total
    }
}
