import Darwin
import Foundation
import OSLog

/// Chat's on-device cache: one JSON document per conversation under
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

    private let root: URL
    private let policy: ChatCachePolicy
    private let now: @Sendable () -> Date
    /// Where the Host's trusted key is read, which names the machine a saved
    /// Agent directory belongs to.
    private let knownHosts: any KnownHostsStore
    private var allowedHosts: Set<UUID>?
    private var removedHosts: Set<UUID> = []
    private var knownTotalBytes: Int64?
    private var pruneScheduled = false

    init(
        root: URL = FileChatTranscriptCache.defaultRoot,
        policy: ChatCachePolicy = ChatCachePolicy(),
        now: @escaping @Sendable () -> Date = { Date() },
        knownHosts: any KnownHostsStore = UserDefaultsKnownHostsStore.shared
    ) {
        self.root = root
        self.policy = policy
        self.now = now
        self.knownHosts = knownHosts
    }

    private var fileManager: FileManager { .default }
    private nonisolated var versionRoot: URL { root.appending(path: Self.versionDirectory, directoryHint: .isDirectory) }

    private nonisolated func hostDirectory(_ hostID: UUID) -> URL {
        versionRoot.appending(path: hostID.uuidString.lowercased(), directoryHint: .isDirectory)
    }

    private nonisolated func fileURL(_ key: ChatCacheKey) -> URL {
        hostDirectory(key.hostID).appending(path: "\(key.storageName).json", directoryHint: .notDirectory)
    }

    private nonisolated func agentDirectoryURL(_ hostID: UUID) -> URL {
        hostDirectory(hostID).appending(path: "agents.json", directoryHint: .notDirectory)
    }

    // MARK: ChatTranscriptCache

    nonisolated func load(_ key: ChatCacheKey) async -> ChatCacheLoadResult {
        do {
            let document: ChatCacheDocument? = try await read(fileURL(key)) { data in
                guard let document = try? Self.decoder.decode(ChatCacheDocument.self, from: data),
                    document.formatVersion == ChatCacheDocument.currentFormatVersion,
                    document.key == key
                else { return nil }
                return (document, true)
            }
            return document.map(ChatCacheLoadResult.hit) ?? .miss
        } catch {
            return .unavailable
        }
    }

    func save(_ document: ChatCacheDocument) {
        guard isAllowed(document.key.hostID) else { return }
        let url = fileURL(document.key)
        guard let data = encodeWithinBudget(document) else {
            removeFile(url)
            return
        }
        write(data, to: url, hostID: document.key.hostID)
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
        guard isAllowed(host.id) else { return }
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
        do {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let data = try file.readToEnd() ?? Data()
            guard let result = decode(data) else {
                await removeCorruptFile(url, matching: data)
                return nil
            }
            if result.touch {
                // The descriptor still names the file we read after an atomic replacement or eviction.
                let seconds = now().timeIntervalSince1970
                let whole = floor(seconds)
                let time = timespec(tv_sec: Int(whole), tv_nsec: Int((seconds - whole) * 1_000_000_000))
                _ = futimens(file.fileDescriptor, [time, time])
            }
            return result.value
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return nil
        } catch {
            Self.logFailure("read", error)
            throw error
        }
    }

    private func removeCorruptFile(_ url: URL, matching bytes: Data) {
        guard (try? Data(contentsOf: url)) == bytes else { return }
        removeFile(url)
    }

    private func write(_ data: Data, to url: URL, hostID: UUID) {
        if knownTotalBytes == nil, !fileManager.fileExists(atPath: root.path) {
            knownTotalBytes = 0
        }
        let previousSize = fileSize(url)
        do {
            try ensureDirectory(hostDirectory(hostID))
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutableURL = url
            try mutableURL.setResourceValues(values)
        } catch {
            Self.logFailure("write", error)
            removeFile(url)
            return
        }
        if let previousTotal = knownTotalBytes {
            let total = previousTotal - previousSize + Int64(data.count)
            knownTotalBytes = total
            if total > policy.totalBudget { prune() }
        } else if !pruneScheduled {
            pruneScheduled = true
            Task(priority: .utility) { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                await self?.pruneIfUnmeasured()
            }
        }
    }

    private func pruneIfUnmeasured() {
        pruneScheduled = false
        if knownTotalBytes == nil { prune() }
    }

    func remove(_ key: ChatCacheKey) {
        removeFile(fileURL(key))
    }

    func retainHosts(_ hostIDs: Set<UUID>) {
        removedHosts.subtract(hostIDs)
        allowedHosts = hostIDs
        let keep = Set(hostIDs.map { $0.uuidString.lowercased() })
        var removedFolders = 0
        for url in contents(of: versionRoot) where !keep.contains(url.lastPathComponent) {
            removeFile(url)
            removedFolders += 1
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
        let directory = hostDirectory(hostID)
        guard fileManager.fileExists(atPath: directory.path) else { return }
        removeFile(directory)
        Self.log.info("Chat cache sweep removed 1 host folder (reason=hostRemoved)")
    }

    func removeAll() {
        removeFile(root)
        knownTotalBytes = 0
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
        var removedFolders = 0
        var removedFiles = 0
        for url in contents(of: root) where url.lastPathComponent != Self.versionDirectory {
            removeFile(url)
            removedFiles += 1
        }
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey]
        var documents: [(url: URL, size: Int64, modified: Date)] = []
        let expiry = now().addingTimeInterval(-policy.maxAge)
        for hostDirectory in contents(of: versionRoot) {
            guard UUID(uuidString: hostDirectory.lastPathComponent) != nil else {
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
            for url in contents(of: hostDirectory) {
                guard url.pathExtension == "json" else {
                    removeFile(url)
                    removedFiles += 1
                    continue
                }
                guard let values = try? url.resourceValues(forKeys: Set(keys)) else {
                    // Keep files whose metadata could not be read rather than
                    // treating them as expired.
                    continue
                }
                guard values.isDirectory != true else {
                    removeFile(url)
                    removedFolders += 1
                    continue
                }
                guard let modified = values.contentModificationDate else {
                    continue
                }
                guard modified >= expiry else {
                    removeFile(url)
                    removedFiles += 1
                    continue
                }
                documents.append((url, Int64(values.fileSize ?? 0), modified))
            }
        }
        var total = documents.reduce(Int64(0)) { $0 + $1.size }
        if total > policy.totalBudget {
            for document in documents.sorted(by: { $0.modified < $1.modified }) {
                guard total > policy.lowWater else { break }
                removeFile(document.url)
                removedFiles += 1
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
    private func encodeWithinBudget(_ document: ChatCacheDocument) -> Data? {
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
            return data.count <= policy.maxDocumentBytes ? data : nil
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
        return trimmedData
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
            attributes: [.protectionKey: FileProtectionType.complete])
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

    private func removeFile(_ url: URL) {
        do {
            try fileManager.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            return
        } catch {
            Self.logFailure("remove", error)
        }
        knownTotalBytes = nil
    }

    private static func logFailure(_ operation: String, _ error: any Error) {
        let error = error as NSError
        log.error(
            "Chat cache \(operation, privacy: .public) failed: \(error.domain, privacy: .public) \(error.code, privacy: .public)"
        )
    }
}
