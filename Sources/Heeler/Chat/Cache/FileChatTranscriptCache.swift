import Darwin
import Foundation
import OSLog
import Synchronization
#if canImport(UIKit)
import UIKit
#endif

/// Chat's on-device cache: one JSON document per conversation (plus an optional
/// append-only `.delta.ndjson` sidecar for incremental saves) under
/// `Caches/HeelerChatCache/v1/<host-id>/`, written with complete file
/// protection and excluded from backup.
///
/// The cache is bounded by size (least recently used first) and age, and is
/// cleared per Host when the Host is removed. A document that cannot be read
/// because the device is locked is kept; one that cannot be decoded is
/// deleted. Errors are logged by domain and code only, never with paths,
/// ids or content.
actor FileChatTranscriptCache: ChatTranscriptCache {
    static let defaultRoot = URL.cachesDirectory.appending(path: "HeelerChatCache", directoryHint: .isDirectory)

    private static let log = Logger(subsystem: AppIdentity.bundleID, category: "ChatCache")
    private static let versionDirectory = "v1"
    private static let deltaSuffix = ".delta.ndjson"
    private static let maxDeltaBytes: Int64 = 256 * 1024
    private static let maxDeltaLines = 200
    private static let maxDeltaReplacedEntries = 32
    private static let maxDeltaAppendedEntries = 128
    private static let maxCachedBaselines = 1

    private struct FileIdentity: Equatable, Sendable {
        let inode: UInt64
        let size: Int64
    }

    private struct OptionalPatch<Value: Codable & Sendable>: Codable, Sendable {
        let value: Value?
    }

    private enum TurnsPatch: Codable, Sendable {
        case replace([ChatTurn]?)
        case tail(dropLast: Int, appended: [ChatTurn])
    }

    private struct DeltaRecord: Codable, Sendable {
        let formatVersion: Int
        let key: ChatCacheKey
        let baseEntryCount: Int
        let baseLastEntryID: ChatEntryID?
        let baseCoverageEnd: UInt64
        let baseSavedAt: Date
        let dropLastCount: Int
        let appendedEntries: [ChatEntry]
        let coverageEnd: UInt64
        let savedAt: Date
        let title: String?
        let latestPromptOffset: UInt64?
        let model: String?
        let effort: String?
        let permissionMode: String?
        let tailAnchor: Data?
        let hadTransientState: Bool?
        let olderAwaitsUser: Bool?
        let backgroundWorkPatch: OptionalPatch<[ChatBackgroundWorkItem]>?
        let turnsPatch: TurnsPatch?
    }

    private struct SavedBaseline: Sendable {
        let storageName: String
        let adapterRevision: Int
        let transcriptPath: String
        let head: Data
        let coverageStart: UInt64
        let reachedStart: Bool
        let precedingTurnEnd: ChatTurnEnd?
        let localization: String?
        var entries: [ChatEntry]
        var coverageEnd: UInt64
        var savedAt: Date
        var backgroundWork: [ChatBackgroundWorkItem]?
        var turns: [ChatTurn]?
        var baseIdentity: FileIdentity
        var deltaIdentity: FileIdentity?
        var deltaBytes: Int64
        var deltaLineCount: Int
        var lastUsed: UInt64
    }

    private let root: URL
    private let policy: ChatCachePolicy
    private let now: @Sendable () -> Date
    private struct LockState: Sendable {
        var isLocked = false
        var epoch: UInt64 = 0
    }

    /// Test seam overriding the lock-state observer when non-nil.
    private let protectedDataAvailableOverride: (@Sendable () -> Bool)?
    private let lockState = Mutex(LockState())
    private let notificationCenter: NotificationCenter
    /// Test seam observing non-protected-data error logs when non-nil.
    private let onErrorLog: (@Sendable (String, NSError) -> Void)?
    /// Where the Host's trusted key is read, which names the machine a saved
    /// Agent directory belongs to.
    private let knownHosts: any KnownHostsStore
    private var allowedHosts: Set<UUID>?
    private var removedHosts: Set<UUID> = []
    private var knownTotalBytes: Int64?
    private var pruneScheduled = false
    private var savedBaselines: [ChatCacheKey: SavedBaseline] = [:]
    private var baselineGeneration: UInt64 = 0
    #if canImport(UIKit)
    nonisolated(unsafe) private var memoryWarningObserver: NSObjectProtocol?
    nonisolated(unsafe) private var lockObserver: NSObjectProtocol?
    nonisolated(unsafe) private var unlockObserver: NSObjectProtocol?
    #endif

    init(
        root: URL = FileChatTranscriptCache.defaultRoot,
        policy: ChatCachePolicy = ChatCachePolicy(),
        now: @escaping @Sendable () -> Date = { Date() },
        knownHosts: any KnownHostsStore = UserDefaultsKnownHostsStore.shared,
        protectedDataAvailable: (@Sendable () -> Bool)? = nil,
        onErrorLog: (@Sendable (String, NSError) -> Void)? = nil,
        notificationCenter: NotificationCenter = .default
    ) {
        self.root = root
        self.policy = policy
        self.now = now
        self.knownHosts = knownHosts
        self.protectedDataAvailableOverride = protectedDataAvailable
        self.onErrorLog = onErrorLog
        self.notificationCenter = notificationCenter
        #if canImport(UIKit)
        memoryWarningObserver = notificationCenter.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            Task { await self.clearSavedBaselines() }
        }
        lockObserver = notificationCenter.addObserver(
            forName: UIApplication.protectedDataWillBecomeUnavailableNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.setProtectedDataLocked(true)
        }
        unlockObserver = notificationCenter.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.setProtectedDataLocked(false)
        }
        syncProtectedDataLockState()
        #endif
    }

    #if canImport(UIKit)
    deinit {
        if let memoryWarningObserver {
            notificationCenter.removeObserver(memoryWarningObserver)
        }
        if let lockObserver {
            notificationCenter.removeObserver(lockObserver)
        }
        if let unlockObserver {
            notificationCenter.removeObserver(unlockObserver)
        }
    }
    #endif

    private nonisolated var isProtectedDataLocked: Bool {
        lockState.withLock { $0.isLocked }
    }

    private nonisolated func setProtectedDataLocked(_ locked: Bool) {
        lockState.withLock { state in
            state.isLocked = locked
            state.epoch &+= 1
        }
    }

    private nonisolated func syncProtectedDataLockState() {
        #if canImport(UIKit)
        guard protectedDataAvailableOverride == nil else { return }
        let epochAtCall = lockState.withLock { $0.epoch }
        if Thread.isMainThread {
            let available = MainActor.assumeIsolated { UIApplication.shared.isProtectedDataAvailable }
            lockState.withLock { state in
                guard state.epoch == epochAtCall else { return }
                state.isLocked = !available
                state.epoch &+= 1
            }
        } else {
            Task { @MainActor [weak self] in
                guard let self else { return }
                let available = UIApplication.shared.isProtectedDataAvailable
                self.lockState.withLock { state in
                    guard state.epoch == epochAtCall else { return }
                    state.isLocked = !available
                    state.epoch &+= 1
                }
            }
        }
        #endif
    }

    private nonisolated var canOpenProtectedFiles: Bool {
        if let override = protectedDataAvailableOverride { return override() }
        return !isProtectedDataLocked
    }

    nonisolated static func isProtectedDataError(_ error: any Error) -> Bool {
        let nsError = error as NSError
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError,
            underlying.domain == NSPOSIXErrorDomain
        {
            return underlying.code == POSIXError.EPERM.rawValue
        }
        if nsError.domain == NSPOSIXErrorDomain {
            return nsError.code == POSIXError.EPERM.rawValue
        }
        if nsError.domain == NSCocoaErrorDomain {
            return nsError.code == CocoaError.fileReadNoPermission.rawValue
                || nsError.code == CocoaError.fileWriteNoPermission.rawValue
        }
        return false
    }

    func clearSavedBaselines() {
        savedBaselines.removeAll()
    }

    private var fileManager: FileManager { .default }
    private nonisolated var versionRoot: URL { root.appending(path: Self.versionDirectory, directoryHint: .isDirectory) }

    private nonisolated func hostDirectory(_ hostID: UUID) -> URL {
        versionRoot.appending(path: hostID.uuidString.lowercased(), directoryHint: .isDirectory)
    }

    private nonisolated func fileURL(hostID: UUID, storageName: String) -> URL {
        hostDirectory(hostID).appending(path: "\(storageName).json", directoryHint: .notDirectory)
    }

    private nonisolated func deltaURL(hostID: UUID, storageName: String) -> URL {
        hostDirectory(hostID).appending(path: "\(storageName)\(Self.deltaSuffix)", directoryHint: .notDirectory)
    }

    private nonisolated func fileURL(_ key: ChatCacheKey) -> URL {
        fileURL(hostID: key.hostID, storageName: key.storageName)
    }

    private nonisolated func deltaURL(_ key: ChatCacheKey) -> URL {
        deltaURL(hostID: key.hostID, storageName: key.storageName)
    }

    private nonisolated func agentDirectoryURL(_ hostID: UUID) -> URL {
        hostDirectory(hostID).appending(path: "agents.json", directoryHint: .notDirectory)
    }

    // MARK: ChatTranscriptCache

    nonisolated func load(_ key: ChatCacheKey) async -> ChatCacheLoadResult {
        guard canOpenProtectedFiles else { return .unavailable }
        let storageName = key.storageName
        let baseURL = fileURL(hostID: key.hostID, storageName: storageName)
        let sidecarURL = deltaURL(hostID: key.hostID, storageName: storageName)
        do {
            let baseFile = try FileHandle(forReadingFrom: baseURL)
            defer { try? baseFile.close() }
            let baseData = try baseFile.readToEnd() ?? Data()
            let baseIdentity = Self.fileIdentity(descriptor: baseFile.fileDescriptor)
            let decoder = Self.decoder
            guard let baseDocument = try? decoder.decode(ChatCacheDocument.self, from: baseData),
                baseDocument.formatVersion == ChatCacheDocument.currentFormatVersion,
                baseDocument.key == key
            else {
                await removeCorruptDocument(key: key, baseURL: baseURL, deltaURL: sidecarURL, matching: baseData)
                return .miss
            }
            let touchDate = now()
            Self.touch(descriptor: baseFile.fileDescriptor, at: touchDate)

            let deltaFile: FileHandle
            do {
                deltaFile = try FileHandle(forReadingFrom: sidecarURL)
            } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                return .hit(baseDocument)
            } catch {
                if Self.isProtectedDataError(error) { setProtectedDataLocked(true) }
                logFailure("read", error)
                return .unavailable
            }
            defer { try? deltaFile.close() }
            let deltaData = try deltaFile.readToEnd() ?? Data()
            if deltaData.isEmpty {
                Self.touch(descriptor: deltaFile.fileDescriptor, at: touchDate)
                return .hit(baseDocument)
            }

            guard let merged = Self.replayDeltaLines(deltaData, onto: baseDocument) else {
                await removeCorruptDelta(
                    key: key, baseURL: baseURL, baseIdentity: baseIdentity,
                    deltaURL: sidecarURL, matching: deltaData)
                return .hit(baseDocument)
            }
            Self.touch(descriptor: deltaFile.fileDescriptor, at: touchDate)
            return .hit(merged)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return .miss
        } catch {
            if Self.isProtectedDataError(error) { setProtectedDataLocked(true) }
            logFailure("read", error)
            return .unavailable
        }
    }

    func save(_ document: ChatCacheDocument) {
        guard isAllowed(document.key.hostID), canOpenProtectedFiles else { return }
        if tryAppendDelta(document) {
            return
        }
        let storageName = savedBaselines[document.key]?.storageName ?? document.key.storageName
        let baseURL = fileURL(hostID: document.key.hostID, storageName: storageName)
        let sidecarURL = deltaURL(hostID: document.key.hostID, storageName: storageName)
        guard let encoded = encodeWithinBudget(document) else {
            savedBaselines.removeValue(forKey: document.key)
            removeFile(baseURL)
            removeFile(sidecarURL)
            return
        }
        guard write(encoded.data, to: baseURL, hostID: document.key.hostID, removingSidecar: sidecarURL) else {
            savedBaselines.removeValue(forKey: document.key)
            return
        }
        guard let baseIdentity = Self.fileIdentity(baseURL) else {
            savedBaselines.removeValue(forKey: document.key)
            return
        }
        recordBaseline(
            for: encoded.document, storageName: storageName,
            baseIdentity: baseIdentity, deltaIdentity: nil, deltaBytes: 0, deltaLineCount: 0)
    }

    private func tryAppendDelta(_ document: ChatCacheDocument) -> Bool {
        guard canOpenProtectedFiles,
            document.formatVersion == ChatCacheDocument.currentFormatVersion,
            var baseline = savedBaselines[document.key],
            baseline.deltaLineCount < Self.maxDeltaLines,
            baseline.deltaBytes < Self.maxDeltaBytes,
            document.adapterRevision == baseline.adapterRevision,
            document.transcriptPath == baseline.transcriptPath,
            document.head == baseline.head,
            document.coverageStart == baseline.coverageStart,
            document.reachedStart == baseline.reachedStart,
            document.precedingTurnEnd == baseline.precedingTurnEnd,
            document.localization == baseline.localization
        else { return false }

        let oldCount = baseline.entries.count
        let newCount = document.entries.count
        let commonLimit = min(oldCount, newCount)
        var firstDiff = commonLimit
        for index in 0..<commonLimit {
            let old = baseline.entries[index]
            let new = document.entries[index]
            if old.hasSameStorage(as: new) { continue }
            if old == new { continue }
            firstDiff = index
            break
        }
        let dropLastCount = oldCount - firstDiff
        let appendedCount = newCount - firstDiff
        guard dropLastCount <= Self.maxDeltaReplacedEntries,
            appendedCount <= Self.maxDeltaAppendedEntries
        else { return false }

        let baseURL = fileURL(hostID: document.key.hostID, storageName: baseline.storageName)
        let sidecarURL = deltaURL(hostID: document.key.hostID, storageName: baseline.storageName)
        guard Self.fileIdentity(baseURL) == baseline.baseIdentity else { return false }
        if baseline.deltaLineCount == 0 {
            guard Self.fileIdentity(sidecarURL) == nil else { return false }
        } else {
            guard Self.fileIdentity(sidecarURL) == baseline.deltaIdentity else { return false }
        }

        let turnsPatch = Self.makeTurnsPatch(from: baseline.turns, to: document.turns)
        let backgroundWorkPatch: OptionalPatch<[ChatBackgroundWorkItem]>? =
            document.backgroundWork == baseline.backgroundWork ? nil : OptionalPatch(value: document.backgroundWork)
        let record = DeltaRecord(
            formatVersion: document.formatVersion,
            key: document.key,
            baseEntryCount: oldCount,
            baseLastEntryID: baseline.entries.last?.id,
            baseCoverageEnd: baseline.coverageEnd,
            baseSavedAt: baseline.savedAt,
            dropLastCount: dropLastCount,
            appendedEntries: appendedCount > 0 ? Array(document.entries[firstDiff...]) : [],
            coverageEnd: document.coverageEnd,
            savedAt: document.savedAt,
            title: document.title,
            latestPromptOffset: document.latestPromptOffset,
            model: document.model,
            effort: document.effort,
            permissionMode: document.permissionMode,
            tailAnchor: document.tailAnchor,
            hadTransientState: document.hadTransientState,
            olderAwaitsUser: document.olderAwaitsUser,
            backgroundWorkPatch: backgroundWorkPatch,
            turnsPatch: turnsPatch)

        guard var lineData = try? Self.encoder.encode(record) else { return false }
        lineData.append(UInt8(ascii: "\n"))

        let projectedDeltaBytes = baseline.deltaBytes + Int64(lineData.count)
        guard projectedDeltaBytes <= Self.maxDeltaBytes,
            baseline.baseIdentity.size + projectedDeltaBytes <= Int64(policy.maxDocumentBytes)
        else { return false }

        if knownTotalBytes == nil, !fileManager.fileExists(atPath: root.path) {
            knownTotalBytes = 0
        }

        do {
            guard canOpenProtectedFiles else { return false }
            if baseline.deltaLineCount == 0 {
                try lineData.write(to: sidecarURL, options: [.atomic, .completeFileProtectionUnlessOpen])
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                var mutableURL = sidecarURL
                try mutableURL.setResourceValues(values)
            } else {
                let handle = try FileHandle(forWritingTo: sidecarURL)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: lineData)
            }
        } catch {
            if Self.isProtectedDataError(error) { setProtectedDataLocked(true) }
            logFailure("append", error)
            return false
        }

        guard let deltaIdentity = Self.fileIdentity(sidecarURL) else {
            return false
        }
        baseline.entries = document.entries
        baseline.coverageEnd = document.coverageEnd
        baseline.savedAt = document.savedAt
        baseline.backgroundWork = document.backgroundWork
        baseline.turns = document.turns
        baseline.deltaIdentity = deltaIdentity
        baseline.deltaBytes = deltaIdentity.size
        baseline.deltaLineCount += 1
        storeBaseline(baseline, for: document.key)

        if let previousTotal = knownTotalBytes {
            let total = previousTotal + Int64(lineData.count)
            knownTotalBytes = total
            if total > policy.totalBudget { prune() }
        } else if !pruneScheduled {
            scheduleUnmeasuredPrune()
        }
        return true
    }

    private func recordBaseline(
        for document: ChatCacheDocument, storageName: String,
        baseIdentity: FileIdentity, deltaIdentity: FileIdentity?,
        deltaBytes: Int64, deltaLineCount: Int
    ) {
        let baseline = SavedBaseline(
            storageName: storageName,
            adapterRevision: document.adapterRevision,
            transcriptPath: document.transcriptPath,
            head: document.head,
            coverageStart: document.coverageStart,
            reachedStart: document.reachedStart,
            precedingTurnEnd: document.precedingTurnEnd,
            localization: document.localization,
            entries: document.entries,
            coverageEnd: document.coverageEnd,
            savedAt: document.savedAt,
            backgroundWork: document.backgroundWork,
            turns: document.turns,
            baseIdentity: baseIdentity,
            deltaIdentity: deltaIdentity,
            deltaBytes: deltaBytes,
            deltaLineCount: deltaLineCount,
            lastUsed: 0)
        storeBaseline(baseline, for: document.key)
    }

    private func storeBaseline(_ baseline: SavedBaseline, for key: ChatCacheKey) {
        baselineGeneration &+= 1
        var updated = baseline
        updated.lastUsed = baselineGeneration
        savedBaselines[key] = updated
        if savedBaselines.count > Self.maxCachedBaselines,
            let oldestKey = savedBaselines.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key
        {
            savedBaselines.removeValue(forKey: oldestKey)
        }
    }

    private func invalidateBaseline(hostID: UUID, storageName: String) {
        savedBaselines = savedBaselines.filter { key, baseline in
            !(key.hostID == hostID && baseline.storageName == storageName)
        }
    }

    nonisolated func loadAgentDirectory(for host: Host) async -> ChatAgentDirectory.Contents {
        let hostKeys = await ChatAgentDirectory.trustedHostKeys(for: host.id, in: knownHosts)
        let contents: ChatAgentDirectory.Contents? = try? await read(agentDirectoryURL(host.id)) { data in
            guard let directory = try? Self.decoder.decode(ChatAgentDirectory.self, from: data) else { return nil }
            let contents = directory.contents(for: host, hostKeys: hostKeys)
            return (contents, contents != .init())
        }
        return contents ?? .init()
    }

    func saveAgentDirectory(_ contents: ChatAgentDirectory.Contents, for host: Host) async {
        let hostKeys = await ChatAgentDirectory.trustedHostKeys(for: host.id, in: knownHosts)
        guard isAllowed(host.id), canOpenProtectedFiles else { return }
        let url = agentDirectoryURL(host.id)
        let directory = ChatAgentDirectory(contents, for: host, hostKeys: hostKeys)
        guard !directory.agents.isEmpty || directory.workspaces?.isEmpty == false || directory.sidebarSnapshot != nil,
            let data = try? Self.encoder.encode(directory), data.count <= policy.maxDocumentBytes
        else {
            removeFile(url)
            return
        }
        write(data, to: url, hostID: host.id)
    }

    nonisolated func agentDirectoryBelongs(to host: Host) async -> Bool {
        let hostKeys = await ChatAgentDirectory.trustedHostKeys(for: host.id, in: knownHosts)
        let belongs: Bool? = try? await read(agentDirectoryURL(host.id)) { data in
            guard let directory = try? Self.decoder.decode(ChatAgentDirectory.self, from: data) else { return nil }
            return (directory.belongs(to: host, hostKeys: hostKeys), false)
        }
        return belongs ?? true
    }

    private nonisolated func read<Value: Sendable>(
        _ url: URL, decode: @Sendable (Data) -> (value: Value, touch: Bool)?
    ) async throws -> Value? {
        guard canOpenProtectedFiles else { return nil }
        do {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let data = try file.readToEnd() ?? Data()
            guard let result = decode(data) else {
                await removeCorruptFile(url, matching: data)
                return nil
            }
            if result.touch {
                Self.touch(descriptor: file.fileDescriptor, at: now())
            }
            return result.value
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return nil
        } catch {
            if Self.isProtectedDataError(error) { setProtectedDataLocked(true) }
            logFailure("read", error)
            throw error
        }
    }

    private func removeCorruptFile(_ url: URL, matching bytes: Data) {
        guard (try? Data(contentsOf: url)) == bytes else { return }
        removeFile(url)
    }

    private func removeCorruptDocument(key: ChatCacheKey, baseURL: URL, deltaURL: URL, matching bytes: Data) {
        guard (try? Data(contentsOf: baseURL)) == bytes else { return }
        savedBaselines.removeValue(forKey: key)
        removeFile(baseURL)
        removeFile(deltaURL)
    }

    private func removeCorruptDelta(
        key: ChatCacheKey, baseURL: URL, baseIdentity: FileIdentity?,
        deltaURL: URL, matching bytes: Data
    ) {
        guard let baseIdentity, Self.fileIdentity(baseURL) == baseIdentity,
            (try? Data(contentsOf: deltaURL)) == bytes
        else { return }
        savedBaselines.removeValue(forKey: key)
        removeFile(deltaURL)
    }

    @discardableResult
    private func write(_ data: Data, to url: URL, hostID: UUID, removingSidecar sidecarURL: URL? = nil) -> Bool {
        guard canOpenProtectedFiles else { return false }
        if knownTotalBytes == nil, !fileManager.fileExists(atPath: root.path) {
            knownTotalBytes = 0
        }
        let previousSize = fileSize(url)
        let previousSidecarSize = sidecarURL.map(fileSize) ?? 0
        var didWrite = false
        do {
            try ensureDirectory(hostDirectory(hostID))
            try data.write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
            didWrite = true
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutableURL = url
            try mutableURL.setResourceValues(values)
        } catch {
            if Self.isProtectedDataError(error) {
                syncProtectedDataLockState()
            }
            logFailure("write", error)
            if didWrite && !Self.isProtectedDataError(error) {
                removeFile(url)
                if let sidecarURL { removeFile(sidecarURL) }
            }
            return false
        }
        var sidecarRemovedCleanly = true
        if let sidecarURL {
            sidecarRemovedCleanly = removeSidecarQuietly(sidecarURL)
        }
        if !sidecarRemovedCleanly {
            knownTotalBytes = nil
        } else if let previousTotal = knownTotalBytes {
            let total = max(0, previousTotal - previousSize - previousSidecarSize + Int64(data.count))
            knownTotalBytes = total
            if total > policy.totalBudget { prune() }
        } else if !pruneScheduled {
            scheduleUnmeasuredPrune()
        }
        return true
    }

    private func scheduleUnmeasuredPrune() {
        pruneScheduled = true
        Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            await self?.pruneIfUnmeasured()
        }
    }

    private func pruneIfUnmeasured() {
        pruneScheduled = false
        if knownTotalBytes == nil { prune() }
    }

    func remove(_ key: ChatCacheKey) {
        let storageName = savedBaselines.removeValue(forKey: key)?.storageName ?? key.storageName
        removeFile(fileURL(hostID: key.hostID, storageName: storageName))
        removeFile(deltaURL(hostID: key.hostID, storageName: storageName))
    }

    func retainHosts(_ hostIDs: Set<UUID>) {
        removedHosts.subtract(hostIDs)
        allowedHosts = hostIDs
        savedBaselines = savedBaselines.filter { hostIDs.contains($0.key.hostID) }
        let keep = Set(hostIDs.map { $0.uuidString.lowercased() })
        var removedFolders = 0
        for url in contents(of: versionRoot) where !keep.contains(url.lastPathComponent) {
            if removeFile(url) {
                removedFolders += 1
            }
        }
        if removedFolders > 0 {
            Self.log.info(
                "Chat cache sweep removed \(removedFolders, privacy: .public) host folders (retained=\(hostIDs.count, privacy: .public), reason=retainHosts)"
            )
        }
        knownTotalBytes = nil
    }

    func removeHost(_ hostID: UUID) {
        removedHosts.insert(hostID)
        allowedHosts?.remove(hostID)
        savedBaselines = savedBaselines.filter { $0.key.hostID != hostID }
        let directory = hostDirectory(hostID)
        guard fileManager.fileExists(atPath: directory.path) else { return }
        if removeFile(directory) {
            Self.log.info("Chat cache sweep removed 1 host folder (reason=hostRemoved)")
        }
    }

    func removeAll() {
        savedBaselines.removeAll()
        let removed = removeFile(root)
        knownTotalBytes = removed ? 0 : nil
    }

    func diskUsage() -> Int64 {
        if let knownTotalBytes { return knownTotalBytes }
        prune()
        return knownTotalBytes ?? 0
    }

    /// Deletes leftovers outside the current version, documents past the age
    /// limit, then the least recently used until usage is under the low-water
    /// mark, and finally empty Host directories.
    func prune() {
        guard canOpenProtectedFiles else { return }
        var removedFolders = 0
        var removedFiles = 0
        for url in contents(of: root) where url.lastPathComponent != Self.versionDirectory {
            removeFile(url)
            removedFiles += 1
        }
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey]
        var documents: [(hostID: UUID, storageName: String, urls: [URL], size: Int64, modified: Date)] = []
        let expiry = now().addingTimeInterval(-policy.maxAge)
        for hostDirectory in contents(of: versionRoot) {
            guard let hostID = UUID(uuidString: hostDirectory.lastPathComponent) else {
                removeFile(hostDirectory)
                removedFolders += 1
                continue
            }
            guard let isDirectory = try? hostDirectory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory else {
                continue
            }
            guard isDirectory else {
                removeFile(hostDirectory)
                removedFiles += 1
                continue
            }
            var baseFiles: [String: (url: URL, size: Int64, modified: Date)] = [:]
            var deltaFiles: [String: (url: URL, size: Int64, modified: Date)] = [:]
            var unreadableBaseStems: Set<String> = []
            for url in contents(of: hostDirectory) {
                let fileName = url.lastPathComponent
                let isJSON = url.pathExtension == "json"
                let deltaStem = isJSON ? nil : Self.deltaStorageName(for: fileName)
                guard isJSON || deltaStem != nil else {
                    removeFile(url)
                    removedFiles += 1
                    continue
                }
                guard let values = try? url.resourceValues(forKeys: Set(keys)) else {
                    // Keep files whose metadata could not be read rather than
                    // treating them as expired.
                    if isJSON {
                        unreadableBaseStems.insert(url.deletingPathExtension().lastPathComponent)
                    }
                    continue
                }
                guard values.isDirectory != true else {
                    removeFile(url)
                    removedFolders += 1
                    continue
                }
                guard let modified = values.contentModificationDate else {
                    if isJSON {
                        unreadableBaseStems.insert(url.deletingPathExtension().lastPathComponent)
                    }
                    continue
                }
                let entry = (url: url, size: Int64(values.fileSize ?? 0), modified: modified)
                if isJSON {
                    baseFiles[url.deletingPathExtension().lastPathComponent] = entry
                } else if let deltaStem {
                    deltaFiles[deltaStem] = entry
                }
            }
            for (stem, base) in baseFiles {
                let delta = deltaFiles.removeValue(forKey: stem)
                let modified = delta.map { max(base.modified, $0.modified) } ?? base.modified
                let size = base.size + (delta?.size ?? 0)
                let urls = delta.map { [base.url, $0.url] } ?? [base.url]
                guard modified >= expiry else {
                    for url in urls {
                        removeFile(url)
                        removedFiles += 1
                    }
                    invalidateBaseline(hostID: hostID, storageName: stem)
                    continue
                }
                documents.append((hostID, stem, urls, size, modified))
            }
            for (stem, orphan) in deltaFiles where !unreadableBaseStems.contains(stem) {
                removeFile(orphan.url)
                removedFiles += 1
                invalidateBaseline(hostID: hostID, storageName: stem)
            }
        }
        var total = documents.reduce(Int64(0)) { $0 + $1.size }
        if total > policy.totalBudget {
            for document in documents.sorted(by: { $0.modified < $1.modified }) {
                guard total > policy.lowWater else { break }
                for url in document.urls {
                    removeFile(url)
                    removedFiles += 1
                }
                invalidateBaseline(hostID: document.hostID, storageName: document.storageName)
                total -= document.size
            }
        }
        for hostDirectory in contents(of: versionRoot) where contents(of: hostDirectory).isEmpty {
            removeFile(hostDirectory)
            removedFolders += 1
        }
        if removedFolders > 0 || removedFiles > 0 {
            Self.log.info(
                "Chat cache sweep removed \(removedFolders, privacy: .public) host folders and \(removedFiles, privacy: .public) files (reason=prune)"
            )
        }
        knownTotalBytes = total
    }

    // MARK: Helpers

    private nonisolated static func deltaStorageName(for fileName: String) -> String? {
        guard fileName.hasSuffix(Self.deltaSuffix) else { return nil }
        let stem = String(fileName.dropLast(Self.deltaSuffix.count))
        guard !stem.isEmpty, stem != "agents" else { return nil }
        return stem
    }

    private nonisolated static func makeTurnsPatch(from old: [ChatTurn]?, to new: [ChatTurn]?) -> TurnsPatch? {
        guard old != new else { return nil }
        guard let old, let new else { return .replace(new) }
        let commonLimit = min(old.count, new.count)
        var firstDiff = commonLimit
        for index in 0..<commonLimit where old[index] != new[index] {
            firstDiff = index
            break
        }
        let dropLast = old.count - firstDiff
        let appendCount = new.count - firstDiff
        if dropLast <= 8, appendCount <= 16 {
            return .tail(dropLast: dropLast, appended: appendCount > 0 ? Array(new[firstDiff...]) : [])
        }
        return .replace(new)
    }

    /// Replays `.delta.ndjson` sidecar lines onto `document` atomically.
    /// Returns `nil` without mutating `document` if any line is invalid or stale.
    nonisolated static func replayDeltaLines(_ data: Data, onto document: ChatCacheDocument) -> ChatCacheDocument? {
        let decoder = Self.decoder
        var merged = document
        for line in data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true) {
            guard let record = try? decoder.decode(DeltaRecord.self, from: Data(line)),
                apply(record, to: &merged)
            else { return nil }
        }
        return merged
    }

    private nonisolated static func apply(_ record: DeltaRecord, to document: inout ChatCacheDocument) -> Bool {
        guard record.formatVersion == document.formatVersion,
            record.key == document.key,
            record.baseEntryCount == document.entries.count,
            record.baseLastEntryID == document.entries.last?.id,
            record.baseCoverageEnd == document.coverageEnd,
            abs(record.baseSavedAt.timeIntervalSince(document.savedAt)) <= 0.001,
            record.dropLastCount >= 0,
            record.dropLastCount <= document.entries.count
        else { return false }

        if let turnsPatch = record.turnsPatch {
            switch turnsPatch {
            case .replace(let turns):
                document.turns = turns
            case .tail(let dropLast, let appended):
                guard var turns = document.turns, dropLast >= 0, dropLast <= turns.count else {
                    return false
                }
                if dropLast > 0 { turns.removeLast(dropLast) }
                if !appended.isEmpty { turns.append(contentsOf: appended) }
                document.turns = turns
            }
        }

        if record.dropLastCount > 0 {
            document.entries.removeLast(record.dropLastCount)
        }
        if !record.appendedEntries.isEmpty {
            document.entries.append(contentsOf: record.appendedEntries)
        }
        document.coverageEnd = record.coverageEnd
        document.savedAt = record.savedAt
        document.title = record.title
        document.latestPromptOffset = record.latestPromptOffset
        document.model = record.model
        document.effort = record.effort
        document.permissionMode = record.permissionMode
        document.tailAnchor = record.tailAnchor
        document.hadTransientState = record.hadTransientState
        document.olderAwaitsUser = record.olderAwaitsUser
        if let backgroundWorkPatch = record.backgroundWorkPatch {
            document.backgroundWork = backgroundWorkPatch.value
        }
        return true
    }

    private nonisolated static func touch(descriptor: Int32, at date: Date) {
        // The descriptor still names the file we read after an atomic replacement or eviction.
        let seconds = date.timeIntervalSince1970
        let whole = floor(seconds)
        let time = timespec(tv_sec: Int(whole), tv_nsec: Int((seconds - whole) * 1_000_000_000))
        _ = futimens(descriptor, [time, time])
    }

    private nonisolated static func fileIdentity(_ url: URL) -> FileIdentity? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        return FileIdentity(inode: info.st_ino, size: Int64(info.st_size))
    }

    private nonisolated static func fileIdentity(descriptor: Int32) -> FileIdentity? {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return nil }
        return FileIdentity(inode: info.st_ino, size: Int64(info.st_size))
    }

    private func isAllowed(_ hostID: UUID) -> Bool {
        guard !removedHosts.contains(hostID) else { return false }
        return allowedHosts?.contains(hostID) ?? true
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }()

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }

    /// The document's bytes, keeping only its newest entries when the whole
    /// document is over the size limit. Nil when even that does not fit.
    private func encodeWithinBudget(_ document: ChatCacheDocument) -> (data: Data, document: ChatCacheDocument)? {
        // Fast pre-trim when obviously over budget so huge transcripts don't
        // pay for two full JSON encodes on every write.
        var candidate = document
        if candidate.entries.count > 64 {
            let estimatedBytes = Self.estimatedEntryBytes(candidate.entries)
            if estimatedBytes > policy.maxDocumentBytes {
                var keptBytes = 0
                let budget = Int(Double(policy.maxDocumentBytes) * 0.92)
                var startIndex = candidate.entries.count
                while startIndex > 0 {
                    let next = Self.estimatedBytes(of: candidate.entries[startIndex - 1])
                    if keptBytes + next > budget, startIndex < candidate.entries.count { break }
                    keptBytes += next
                    startIndex -= 1
                }
                if startIndex > 0 {
                    candidate.entries = Array(candidate.entries[startIndex...])
                    candidate.reachedStart = false
                    candidate.coverageStart = candidate.entries.first?.sourceOffset ?? document.coverageStart
                }
            }
        }
        guard let data = try? Self.encoder.encode(candidate) else { return nil }
        guard data.count > policy.maxDocumentBytes, !candidate.entries.isEmpty else {
            return data.count <= policy.maxDocumentBytes ? (data, candidate) : nil
        }
        // Entries are roughly even in size; keep the share that should fit,
        // with room for the document's other fields.
        let share = Double(policy.maxDocumentBytes) / Double(data.count) * 0.9
        let keep = max(0, Int(Double(candidate.entries.count) * share))
        var trimmed = candidate
        trimmed.entries = Array(candidate.entries.suffix(keep))
        trimmed.reachedStart = false
        trimmed.coverageStart = trimmed.entries.first?.sourceOffset ?? document.coverageStart
        guard let trimmedData = try? Self.encoder.encode(trimmed),
            trimmedData.count <= policy.maxDocumentBytes
        else { return nil }
        return (trimmedData, trimmed)
    }

    private static func estimatedEntryBytes(_ entries: [ChatEntry]) -> Int {
        var total = 0
        for entry in entries {
            total += estimatedBytes(of: entry)
        }
        return total
    }

    private static func estimatedBytes(of entry: ChatEntry) -> Int {
        let base = 96 + entry.id.rawValue.utf8.count
        switch entry.content {
        case .user(let message):
            return base + message.text.utf8.count
        case .assistant(let message):
            return base + message.text.utf8.count
        case .reasoning(let reasoning):
            return base + reasoning.text.utf8.count
        case .tool(let tool):
            var bytes = base + tool.name.utf8.count + tool.title.utf8.count + (tool.subtitle?.utf8.count ?? 0)
            if let preview = tool.preview {
                bytes += preview.text.utf8.count
            }
            return bytes
        case .plan(let plan):
            return base + plan.text.utf8.count
        case .questions(let set):
            return base + set.questions.reduce(0) { $0 + $1.text.utf8.count + $1.options.count * 32 }
        case .notice(let notice):
            return base + notice.title.utf8.count + (notice.detail?.utf8.count ?? 0)
        case .divider(let divider):
            return base + (divider.detail?.utf8.count ?? 0)
        }
    }

    private func ensureDirectory(_ directory: URL) throws {
        try fileManager.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUnlessOpen])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableDirectory = directory
        try mutableDirectory.setResourceValues(values)
    }

    private func contents(of directory: URL) -> [URL] {
        (try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey]))
            ?? []
    }

    private func fileSize(_ url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    @discardableResult
    private func removeFile(_ url: URL) -> Bool {
        do {
            try fileManager.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            return true
        } catch {
            if Self.isProtectedDataError(error) {
                syncProtectedDataLockState()
            }
            logFailure("remove", error)
            return false
        }
        knownTotalBytes = nil
        return true
    }

    private func removeSidecarQuietly(_ url: URL) -> Bool {
        do {
            try fileManager.removeItem(at: url)
            return true
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            return true
        } catch {
            if Self.isProtectedDataError(error) {
                syncProtectedDataLockState()
            }
            logFailure("remove", error)
            return false
        }
    }

    private nonisolated func logFailure(_ operation: String, _ error: any Error) {
        let error = error as NSError
        if Self.isProtectedDataError(error) {
            Self.log.debug(
                "Chat cache \(operation, privacy: .public) deferred while protected data is locked: \(error.domain, privacy: .public) \(error.code, privacy: .public)"
            )
            return
        }
        onErrorLog?(operation, error)
        Self.log.error(
            "Chat cache \(operation, privacy: .public) failed: \(error.domain, privacy: .public) \(error.code, privacy: .public)"
        )
    }
}
