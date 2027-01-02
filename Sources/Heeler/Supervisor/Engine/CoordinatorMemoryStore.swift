import Foundation
import Observation

/// A durable user preference, host/project alias, or standing note owned by
/// Kevin's Coordinator across sessions.
struct CoordinatorMemoryItem: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var key: String
    var content: String
    var updatedAt: Date

    init(id: UUID = UUID(), key: String, content: String, updatedAt: Date = Date()) {
        self.id = id
        self.key = key
        self.content = content
        self.updatedAt = updatedAt
    }
}

/// A reusable workflow / playbook taught to Kevin's Coordinator (e.g. a morning
/// triage routine or deploy check).
struct CoordinatorSkillItem: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var name: String
    var description: String
    var instructions: String
    var updatedAt: Date

    init(
        id: UUID = UUID(),
        name: String,
        description: String,
        instructions: String,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.instructions = instructions
        self.updatedAt = updatedAt
    }
}

/// Persisted redacted turn from Coordinator chat so conversations survive app
/// relaunches without retaining untrusted tool payloads or secrets.
struct CoordinatorPersistedMessage: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let role: String
    let text: String
    var hostSessionID: String?
    var hostEntryIDs: [String]?

    init(
        id: UUID,
        role: String,
        text: String,
        hostSessionID: String? = nil,
        hostEntryIDs: [String]? = nil
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.hostSessionID = hostSessionID
        self.hostEntryIDs = hostEntryIDs
    }
}

/// Kind of item produced by Auto-Dream.
enum CoordinatorDreamItemKind: String, Codable, Equatable, Sendable {
    case memory
    case skill
    case instructionRefinement
    case bugReport
}

/// How an Auto-Dream item was handled.
enum CoordinatorDreamItemStatus: String, Codable, Equatable, Sendable {
    case applied
    case reported
    case parked
    case reverted
    case dismissed
}

/// Audit log entry for one Auto-Dream action (for power-user visibility and Undo).
struct CoordinatorDreamLogEntry: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let createdAt: Date
    let kind: CoordinatorDreamItemKind
    let status: CoordinatorDreamItemStatus
    let title: String
    let detail: String
    let key: String?
    let previousContent: String?
    let previousDescription: String?

    init(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        kind: CoordinatorDreamItemKind,
        status: CoordinatorDreamItemStatus,
        title: String,
        detail: String,
        key: String? = nil,
        previousContent: String? = nil,
        previousDescription: String? = nil
    ) {
        self.id = id
        self.createdAt = createdAt
        self.kind = kind
        self.status = status
        self.title = title
        self.detail = detail
        self.key = key
        self.previousContent = previousContent
        self.previousDescription = previousDescription
    }
}

/// Genuinely ambiguous Auto-Dream item parked in the optional inbox for review.
struct CoordinatorDreamProposal: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let createdAt: Date
    let kind: CoordinatorDreamItemKind
    let title: String
    let summary: String
    let key: String
    let content: String
    let description: String?
    let fingerprint: String?

    init(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        kind: CoordinatorDreamItemKind,
        title: String,
        summary: String,
        key: String,
        content: String,
        description: String? = nil,
        fingerprint: String? = nil
    ) {
        self.id = id
        self.createdAt = createdAt
        self.kind = kind
        self.title = title
        self.summary = summary
        self.key = key
        self.content = content
        self.description = description
        self.fingerprint = fingerprint
    }
}

/// Dedupe ledger entry preventing Auto-Dream from re-filing the same bug every session.
struct CoordinatorDreamBugFingerprint: Codable, Equatable, Sendable {
    let fingerprint: String
    let title: String
    let reportedAt: Date
}

/// Local on-device store for Coordinator memories, skills, and recent redacted
/// conversation turns. Never syncs off-device; secrets and untrusted delimiter
/// tags are stripped before persisting.
@MainActor
@Observable
final class CoordinatorMemoryStore {
    static let maxMemories = 64
    static let maxSkills = 32
    static let maxPersistedMessages = 60
    static let maxDreamLogEntries = 40
    static let maxDreamProposals = 24
    static let maxKeyLength = 64
    static let maxMemoryLength = 500
    static let maxSkillDescriptionLength = 160
    static let maxSkillInstructionsLength = 1500
    static let maxPromptContextChars = 8_000
    static let defaultBugDedupeCooldown: TimeInterval = 7 * 24 * 60 * 60

    /// Built-in default skill teaching Kev how to query cross-harness session
    /// history through `search-sessions` (SQLite + FTS5). Seeded once on disk
    /// so users can inspect, customize, or remove it in Coordinator Settings.
    static let builtInRecallSkill = CoordinatorSkillItem(
        name: "recall",
        description: "Search past Claude Code, OMP, Codex, and agy sessions via search-sessions SQLite/FTS5 memory",
        instructions:
            "Whenever the user asks 'did we do X', 'why did we decide Y', 'how did we fix Z', or asks about earlier sessions or decisions across projects: "
            + "1) Start with search_sessions(mode='fts', query=..., project=..., since=...) or mode='list' to browse recent sessions chronologically. "
            + "FTS5 supports quoted phrases, AND/OR/NOT, prefix*, and column filters prose:, tool:, thinking:. "
            + "2) Drill into matching sessions with search_sessions(mode='read', session_id=..., from_seq=..., to_seq=...) to read verbatim turns around a hit's seq. "
            + "3) Use search_sessions(mode='sql', query='SELECT ...') for chronology, counts, or joins over sessions(session_id, harness, project_path, git_branch, title, started_at, updated_at, turn_count, is_subagent, preview) and turns(id, session_id, seq, timestamp, role, tool_name, content). "
            + "4) Index syncs lazily automatically when >5 min stale; omit host_handle to search across all connected Hosts. Present hits with date, harness, project, and real session title."
    )

    private struct SeedState: Codable {
        var seededSkillNames: [String]
    }

    private(set) var memories: [CoordinatorMemoryItem] = []
    private(set) var skills: [CoordinatorSkillItem] = []
    private(set) var dreamLog: [CoordinatorDreamLogEntry] = []
    private(set) var dreamProposals: [CoordinatorDreamProposal] = []
    private(set) var reportedBugFingerprints: [CoordinatorDreamBugFingerprint] = []

    @ObservationIgnored private let directoryURL: URL?
    @ObservationIgnored private static let ioQueue = DispatchQueue(label: "kevin.coordinator.memory-io", qos: .utility)
    @ObservationIgnored private static let jsonEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
    @ObservationIgnored private static let jsonDecoder = JSONDecoder()

    init(directory: URL? = nil, loadExisting: Bool = true, seedBuiltInSkills: Bool? = nil) {
        self.directoryURL = directory ?? Self.defaultDirectoryURL()
        if loadExisting {
            loadFromDisk()
        }
        let shouldSeed = seedBuiltInSkills ?? (directory == nil && loadExisting)
        if shouldSeed {
            seedBuiltInSkillsIfNeeded()
        }
    }

    static func defaultDirectoryURL() -> URL? {
        guard let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first else {
            return nil
        }
        return appSupport
            .appendingPathComponent("Heeler", isDirectory: true)
            .appendingPathComponent("CoordinatorBrain", isDirectory: true)
    }

    // MARK: - Memories

    @discardableResult
    func upsertMemory(key rawKey: String, content rawContent: String) -> CoordinatorMemoryItem? {
        let key = Self.canonicalSlug(rawKey, limit: Self.maxKeyLength)
        let content = Self.sanitizedContent(rawContent, limit: Self.maxMemoryLength)
        guard !key.isEmpty, !content.isEmpty else { return nil }
        let now = Date()
        if let index = memories.firstIndex(where: { $0.key == key }) {
            memories[index].content = content
            memories[index].updatedAt = now
            let updated = memories[index]
            memories.sort { $0.updatedAt > $1.updatedAt }
            saveMemories()
            return updated
        }
        let item = CoordinatorMemoryItem(key: key, content: content, updatedAt: now)
        memories.insert(item, at: 0)
        if memories.count > Self.maxMemories {
            memories.removeLast(memories.count - Self.maxMemories)
        }
        saveMemories()
        return item
    }

    @discardableResult
    func deleteMemory(key rawKey: String) -> Bool {
        let key = Self.canonicalSlug(rawKey, limit: Self.maxKeyLength)
        let before = memories.count
        memories.removeAll { $0.key == key }
        guard memories.count != before else { return false }
        saveMemories()
        return true
    }

    func deleteMemory(id: UUID) {
        let before = memories.count
        memories.removeAll { $0.id == id }
        if memories.count != before {
            saveMemories()
        }
    }

    func clearMemories() {
        memories.removeAll()
        saveMemories()
    }

    // MARK: - Skills

    @discardableResult
    func upsertSkill(
        name rawName: String,
        description rawDescription: String,
        instructions rawInstructions: String
    ) -> CoordinatorSkillItem? {
        let name = Self.canonicalSlug(rawName, limit: Self.maxKeyLength)
        let description = Self.sanitizedContent(rawDescription, limit: Self.maxSkillDescriptionLength)
        let instructions = Self.sanitizedContent(rawInstructions, limit: Self.maxSkillInstructionsLength)
        guard !name.isEmpty, !instructions.isEmpty else { return nil }
        let resolvedDescription = description.isEmpty ? name : description
        let now = Date()
        if let index = skills.firstIndex(where: { $0.name == name }) {
            skills[index].description = resolvedDescription
            skills[index].instructions = instructions
            skills[index].updatedAt = now
            let updated = skills[index]
            skills.sort { $0.updatedAt > $1.updatedAt }
            saveSkills()
            return updated
        }
        let item = CoordinatorSkillItem(
            name: name,
            description: resolvedDescription,
            instructions: instructions,
            updatedAt: now)
        skills.insert(item, at: 0)
        if skills.count > Self.maxSkills {
            skills.removeLast(skills.count - Self.maxSkills)
        }
        saveSkills()
        return item
    }

    @discardableResult
    func deleteSkill(name rawName: String) -> Bool {
        let name = Self.canonicalSlug(rawName, limit: Self.maxKeyLength)
        let before = skills.count
        skills.removeAll { $0.name == name }
        guard skills.count != before else { return false }
        saveSkills()
        return true
    }

    func deleteSkill(id: UUID) {
        let before = skills.count
        skills.removeAll { $0.id == id }
        if skills.count != before {
            saveSkills()
        }
    }

    func clearSkills() {
        skills.removeAll()
        saveSkills()
    }

    // MARK: - Conversation persistence

    func loadConversation() -> [CoordinatorPersistedMessage] {
        Self.ioQueue.sync {}
        guard let url = fileURL(named: "conversation.json"),
            let data = try? Data(contentsOf: url),
            let decoded = try? Self.jsonDecoder.decode([CoordinatorPersistedMessage].self, from: data)
        else { return [] }
        return Array(decoded.suffix(Self.maxPersistedMessages))
    }

    func saveConversation(_ messages: [CoordinatorPersistedMessage]) {
        let bounded = Array(messages.suffix(Self.maxPersistedMessages))
        writeJSON(bounded, named: "conversation.json")
    }

    func clearConversation() {
        guard let url = fileURL(named: "conversation.json") else { return }
        Self.ioQueue.async {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - Auto-Dream Log, Inbox & Bug Dedupe

    func recordDreamLog(_ entry: CoordinatorDreamLogEntry) {
        dreamLog.insert(entry, at: 0)
        if dreamLog.count > Self.maxDreamLogEntries {
            dreamLog.removeLast(dreamLog.count - Self.maxDreamLogEntries)
        }
        saveDreamLog()
    }

    func enqueueDreamProposal(_ proposal: CoordinatorDreamProposal) {
        if let fp = proposal.fingerprint, !fp.isEmpty,
            dreamProposals.contains(where: { $0.fingerprint == fp })
        {
            return
        }
        if dreamProposals.contains(where: { $0.kind == proposal.kind && $0.key == proposal.key }) {
            return
        }
        dreamProposals.insert(proposal, at: 0)
        if dreamProposals.count > Self.maxDreamProposals {
            dreamProposals.removeLast(dreamProposals.count - Self.maxDreamProposals)
        }
        saveDreamProposals()
    }

    @discardableResult
    func dismissDreamProposal(id: UUID) -> Bool {
        guard let index = dreamProposals.firstIndex(where: { $0.id == id }) else { return false }
        let removed = dreamProposals.remove(at: index)
        saveDreamProposals()
        recordDreamLog(CoordinatorDreamLogEntry(
            kind: removed.kind,
            status: .dismissed,
            title: removed.title,
            detail: removed.summary,
            key: removed.key))
        return true
    }

    @discardableResult
    func approveDreamProposal(id: UUID) -> CoordinatorDreamProposal? {
        guard let index = dreamProposals.firstIndex(where: { $0.id == id }) else { return nil }
        let proposal = dreamProposals.remove(at: index)
        saveDreamProposals()
        switch proposal.kind {
        case .memory:
            let previous = memories.first(where: { $0.key == Self.canonicalSlug(proposal.key, limit: Self.maxKeyLength) })?.content
            _ = upsertMemory(key: proposal.key, content: proposal.content)
            recordDreamLog(CoordinatorDreamLogEntry(
                kind: .memory,
                status: .applied,
                title: proposal.title,
                detail: proposal.content,
                key: proposal.key,
                previousContent: previous))
        case .skill:
            let slug = Self.canonicalSlug(proposal.key, limit: Self.maxKeyLength)
            let existing = skills.first(where: { $0.name == slug })
            _ = upsertSkill(
                name: proposal.key,
                description: proposal.description ?? proposal.title,
                instructions: proposal.content)
            recordDreamLog(CoordinatorDreamLogEntry(
                kind: .skill,
                status: .applied,
                title: proposal.title,
                detail: proposal.summary,
                key: proposal.key,
                previousContent: existing?.instructions,
                previousDescription: existing?.description))
        case .instructionRefinement, .bugReport:
            break
        }
        return proposal
    }

    @discardableResult
    func revertDreamLogEntry(id: UUID) -> Bool {
        guard let index = dreamLog.firstIndex(where: { $0.id == id }),
            dreamLog[index].status == .applied,
            let key = dreamLog[index].key
        else { return false }
        let entry = dreamLog[index]
        switch entry.kind {
        case .memory:
            if let prev = entry.previousContent {
                _ = upsertMemory(key: key, content: prev)
            } else {
                _ = deleteMemory(key: key)
            }
        case .skill:
            if let prev = entry.previousContent {
                _ = upsertSkill(
                    name: key,
                    description: entry.previousDescription ?? key,
                    instructions: prev)
            } else {
                _ = deleteSkill(name: key)
            }
        case .instructionRefinement, .bugReport:
            return false
        }
        dreamLog[index] = CoordinatorDreamLogEntry(
            id: entry.id,
            createdAt: entry.createdAt,
            kind: entry.kind,
            status: .reverted,
            title: entry.title,
            detail: entry.detail,
            key: entry.key,
            previousContent: entry.previousContent,
            previousDescription: entry.previousDescription)
        saveDreamLog()
        return true
    }

    func hasRecentlyReportedBug(
        fingerprint rawFingerprint: String,
        within cooldown: TimeInterval = CoordinatorMemoryStore.defaultBugDedupeCooldown,
        now: Date = Date()
    ) -> Bool {
        let fp = Self.canonicalSlug(rawFingerprint, limit: 96)
        guard !fp.isEmpty else { return false }
        return reportedBugFingerprints.contains {
            $0.fingerprint == fp && now.timeIntervalSince($0.reportedAt) < cooldown
        }
    }

    func markBugReported(fingerprint rawFingerprint: String, title: String, now: Date = Date()) {
        let fp = Self.canonicalSlug(rawFingerprint, limit: 96)
        guard !fp.isEmpty else { return }
        reportedBugFingerprints.removeAll { $0.fingerprint == fp }
        reportedBugFingerprints.insert(
            CoordinatorDreamBugFingerprint(
                fingerprint: fp,
                title: Self.sanitizedContent(title, limit: 120),
                reportedAt: now),
            at: 0)
        if reportedBugFingerprints.count > 64 {
            reportedBugFingerprints.removeLast(reportedBugFingerprints.count - 64)
        }
        saveReportedBugs()
    }

    func clearDreamHistory() {
        dreamLog.removeAll()
        dreamProposals.removeAll()
        saveDreamLog()
        saveDreamProposals()
    }

    // MARK: - Prompt rendering

    /// Compact bounded prompt block exposing user-saved memories and skills to
    /// the Coordinator on every turn.
    func promptContextBlock() -> String {
        guard !memories.isEmpty || !skills.isEmpty else { return "" }
        var sections: [String] = []
        if !memories.isEmpty {
            var lines = ["Saved user memories (persistent across sessions):"]
            for memory in memories {
                lines.append("- \(memory.key): \(memory.content)")
            }
            sections.append(lines.joined(separator: "\n"))
        }
        if !skills.isEmpty {
            var lines = ["Saved Coordinator skills (follow when invoked or relevant):"]
            for skill in skills {
                lines.append("- \(skill.name) (\(skill.description)): \(skill.instructions)")
            }
            sections.append(lines.joined(separator: "\n"))
        }
        let joined = sections.joined(separator: "\n\n")
        if joined.count <= Self.maxPromptContextChars {
            return joined
        }
        return String(joined.prefix(Self.maxPromptContextChars)) + "\n[truncated]"
    }

    // MARK: - Sanitization & Disk I/O

    static func canonicalSlug(_ raw: String, limit: Int) -> String {
        let stripped = CoordinatorSafetyGate.strippingUntrustedTags(from: raw)
        var out = ""
        var previousHyphen = false
        for scalar in stripped.lowercased().unicodeScalars {
            let isAlnum = (scalar.value >= 0x61 && scalar.value <= 0x7A)
                || (scalar.value >= 0x30 && scalar.value <= 0x39)
            if isAlnum {
                out.unicodeScalars.append(scalar)
                previousHyphen = false
            } else if !out.isEmpty, !previousHyphen {
                out.append("-")
                previousHyphen = true
            }
            if out.count >= limit { break }
        }
        while out.hasSuffix("-") { out.removeLast() }
        return out
    }

    static func sanitizedContent(_ raw: String, limit: Int) -> String {
        let noTags = CoordinatorSafetyGate.strippingUntrustedTags(from: raw)
        let redacted = CoordinatorSecretRedactor.redact(noTags)
        let collapsed = redacted
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(collapsed.prefix(limit))
    }

    private func loadFromDisk() {
        // Ensure any previously queued off-main-actor writes to this directory finish before reading.
        Self.ioQueue.sync {}
        if let url = fileURL(named: "memories.json"),
            let data = try? Data(contentsOf: url),
            let decoded = try? Self.jsonDecoder.decode([CoordinatorMemoryItem].self, from: data)
        {
            memories = Array(decoded.prefix(Self.maxMemories))
        }
        if let url = fileURL(named: "skills.json"),
            let data = try? Data(contentsOf: url),
            let decoded = try? Self.jsonDecoder.decode([CoordinatorSkillItem].self, from: data)
        {
            skills = Array(decoded.prefix(Self.maxSkills))
        }
        if let url = fileURL(named: "dream-log.json"),
            let data = try? Data(contentsOf: url),
            let decoded = try? Self.jsonDecoder.decode([CoordinatorDreamLogEntry].self, from: data)
        {
            dreamLog = Array(decoded.prefix(Self.maxDreamLogEntries))
        }
        if let url = fileURL(named: "dream-proposals.json"),
            let data = try? Data(contentsOf: url),
            let decoded = try? Self.jsonDecoder.decode([CoordinatorDreamProposal].self, from: data)
        {
            dreamProposals = Array(decoded.prefix(Self.maxDreamProposals))
        }
        if let url = fileURL(named: "dream-reported.json"),
            let data = try? Data(contentsOf: url),
            let decoded = try? Self.jsonDecoder.decode([CoordinatorDreamBugFingerprint].self, from: data)
        {
            reportedBugFingerprints = Array(decoded.prefix(64))
        }
    }

    private func saveDreamLog() {
        writeJSON(dreamLog, named: "dream-log.json")
    }

    private func saveDreamProposals() {
        writeJSON(dreamProposals, named: "dream-proposals.json")
    }

    private func saveReportedBugs() {
        writeJSON(reportedBugFingerprints, named: "dream-reported.json")
    }

    func seedBuiltInSkillsIfNeeded() {
        Self.ioQueue.sync {}
        var seedState = SeedState(seededSkillNames: [])
        if let url = fileURL(named: "seed-state.json"),
            let data = try? Data(contentsOf: url),
            let decoded = try? Self.jsonDecoder.decode(SeedState.self, from: data)
        {
            seedState = decoded
        }
        let recallName = Self.builtInRecallSkill.name
        guard !seedState.seededSkillNames.contains(recallName) else { return }
        seedState.seededSkillNames.append(recallName)
        if !skills.contains(where: { $0.name == recallName }) {
            skills.append(Self.builtInRecallSkill)
            if skills.count > Self.maxSkills {
                skills = Array(skills.prefix(Self.maxSkills))
            }
            saveSkills()
        }
        writeJSON(seedState, named: "seed-state.json")
    }

    private func saveMemories() {
        writeJSON(memories, named: "memories.json")
    }

    private func saveSkills() {
        writeJSON(skills, named: "skills.json")
    }

    private func fileURL(named filename: String) -> URL? {
        directoryURL?.appendingPathComponent(filename)
    }

    private func writeJSON<T: Encodable>(_ value: T, named filename: String) {
        guard let directoryURL, let url = fileURL(named: filename) else { return }
        guard let data = try? Self.jsonEncoder.encode(value) else { return }
        // Push atomic flash write (temp file + fsync + rename) off @MainActor onto a serial utility queue.
        Self.ioQueue.async {
            do {
                if !FileManager.default.fileExists(atPath: directoryURL.path) {
                    try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
                }
                try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            } catch {
                // Persistence is best-effort; in-memory state stays authoritative.
            }
        }
    }
}
