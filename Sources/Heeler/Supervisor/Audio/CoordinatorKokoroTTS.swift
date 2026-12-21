import HeelerVoice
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

    static let defaultUnusedMaxAge: TimeInterval = 14 * 24 * 60 * 60
    private static let readyMarkerFilename = ".kokoro-ane-v3-ready"
    private static let lastUsedMarkerFilename = ".last-used"
    private let rootDirectoryURL: URL?
    private var manager: KokoroAneManager?
    private var warmedManagerLoaded = false
    private var warmedVoices: Set<String> = []
    private var cachedInstalledRoot: URL?
    private var cachedInstalledBytes: Int64?
    private var activeDownloadTask: Task<Int64, Error>?
    private var activePrepareTask: Task<KokoroAneManager, Error>?
    private(set) var lastLoadDurationMs: Double?
    private(set) var lastLoadSource: String = "cold"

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
        guard let root = resolvedRootURL(), let bytes = installedByteCount(at: root) else {
            return .notDownloaded
        }
        return .ready(byteCount: bytes)
    }

    func isInstalled() async -> Bool {
        guard let root = resolvedRootURL() else { return false }
        return installedByteCount(at: root) != nil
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
                Self.touchLastUsedMarker(at: root)
                let bytes = Self.directoryByteCount(at: root)
                await self.installPreparedManager(created, root: root, byteCount: bytes)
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
        let clock = ContinuousClock()
        let start = clock.now
        guard let root = resolvedRootURL(), installedByteCount(at: root) != nil else { return }
        let chosenVoice = Self.resolvedVoice(voice)

        // Fast path: CoreML graphs already resident and warmed in this process.
        // Switching voices only swaps a 522 KB flat fp32 voice pack; zero graph recompile needed!
        if let existing = manager, warmedManagerLoaded {
            if !warmedVoices.contains(chosenVoice) {
                await existing.setDefaultVoice(chosenVoice)
                warmedVoices.insert(chosenVoice)
            }
            let elapsed = start.duration(to: clock.now)
            lastLoadDurationMs = Self.milliseconds(from: elapsed)
            lastLoadSource = "memory-hit"
            Self.touchLastUsedMarker(at: root)
            return
        }

        let wasWarm = (manager != nil)
        guard let activeManager = try? await ensurePreparedManager(root: root, voice: chosenVoice) else {
            return
        }
        guard !Task.isCancelled else { return }
        if wasWarm && !warmedVoices.contains(chosenVoice) {
            await activeManager.setDefaultVoice(chosenVoice)
        }
        if !warmedManagerLoaded {
            // Run a single 1-word warmup ONCE per loaded manager so CoreML compiles
            // the shared ANE graph once instead of stalling on every voice switch.
            if let wav = try? await activeManager.synthesize(
                text: "ok",
                voice: chosenVoice,
                speed: KokoroAneConstants.defaultSpeed
            ), !wav.isEmpty {
                warmedManagerLoaded = true
                warmedVoices.insert(chosenVoice)
            }
        } else {
            warmedVoices.insert(chosenVoice)
        }
        let elapsed = start.duration(to: clock.now)
        lastLoadDurationMs = Self.milliseconds(from: elapsed)
        lastLoadSource = wasWarm ? "voice-pack-hit" : "cold"
    }

    func synthesize(text: String, voice: String, speed: Double) async throws -> Data {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return Data() }
        guard let root = resolvedRootURL(), installedByteCount(at: root) != nil else {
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
        warmedManagerLoaded = true
        warmedVoices.insert(chosenVoice)
        Self.touchLastUsedMarker(at: root)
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
            Self.touchLastUsedMarker(at: root)
            return created
        } catch {
            activePrepareTask = nil
            throw error
        }
    }

    func unloadFromMemory() async {
        activePrepareTask?.cancel()
        activePrepareTask = nil
        warmedManagerLoaded = false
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
        cachedInstalledRoot = nil
        cachedInstalledBytes = nil
        await unloadFromMemory()
        guard let root = resolvedRootURL() else { return }
        if FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.removeItem(at: root)
        }
    }

    @discardableResult
    func pruneIfUnused(
        maxAge: TimeInterval = KokoroCoreMLTTSProvider.defaultUnusedMaxAge,
        now: Date = Date()
    ) async -> Bool {
        guard maxAge > 0, activeDownloadTask == nil, manager == nil, activePrepareTask == nil else {
            return false
        }
        guard let root = resolvedRootURL() else { return false }
        let fm = FileManager.default
        let readyMarker = root.appendingPathComponent(Self.readyMarkerFilename)
        guard fm.fileExists(atPath: readyMarker.path) else { return false }

        let lastUsedMarker = root.appendingPathComponent(Self.lastUsedMarkerFilename)
        guard let lastUsed = Self.readLastUsedDate(from: lastUsedMarker) else {
            Self.touchLastUsedMarker(at: root, now: now)
            return false
        }
        guard now.timeIntervalSince(lastUsed) >= maxAge else { return false }
        cachedInstalledRoot = nil
        cachedInstalledBytes = nil
        do {
            try fm.removeItem(at: root)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Helpers

    private func installPreparedManager(_ prepared: KokoroAneManager, root: URL, byteCount: Int64) {
        manager = prepared
        cachedInstalledRoot = root
        cachedInstalledBytes = byteCount
    }

    private func resolvedRootURL() -> URL? {
        rootDirectoryURL ?? Self.defaultModelsRoot()
    }

    /// Cached marker check: avoids recursively enumerating hundreds/thousands of
    /// `.mlmodelc` files on every `prewarm()` / `synthesize()` call.
    private func installedByteCount(at root: URL) -> Int64? {
        let marker = root.appendingPathComponent(Self.readyMarkerFilename)
        guard FileManager.default.fileExists(atPath: marker.path) else {
            cachedInstalledRoot = nil
            cachedInstalledBytes = nil
            return nil
        }
        if cachedInstalledRoot == root, let cached = cachedInstalledBytes, cached > 1024 {
            return cached
        }
        let counted = Self.directoryByteCount(at: root)
        guard counted > 1024 else { return nil }
        cachedInstalledRoot = root
        cachedInstalledBytes = counted
        return counted
    }

    private static func milliseconds(from duration: Duration) -> Double {
        let c = duration.components
        return Double(c.seconds) * 1000.0 + Double(c.attoseconds) / 1_000_000_000_000_000.0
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

    private static func touchLastUsedMarker(at root: URL, now: Date = Date()) {
        guard FileManager.default.fileExists(atPath: root.path) else { return }
        let marker = root.appendingPathComponent(lastUsedMarkerFilename)
        try? Data("\(now.timeIntervalSince1970)\n".utf8).write(to: marker, options: [.atomic])
    }

    private static func readLastUsedDate(from url: URL) -> Date? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        if let text = try? String(contentsOf: url, encoding: .utf8),
            let seconds = TimeInterval(text.trimmingCharacters(in: .whitespacesAndNewlines)),
            seconds.isFinite, seconds > 0
        {
            return Date(timeIntervalSince1970: seconds)
        }
        return try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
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
