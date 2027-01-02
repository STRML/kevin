import Foundation
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Jump target returned by `CrossTranscriptSearchService` referencing one
/// cached conversation hit: `(hostID, terminalID, entryOffset)`.
struct CrossTranscriptSearchHit: Identifiable, Equatable, Sendable {
    let id: String
    let hostID: UUID
    let hostName: String?
    let herdrSession: String
    let program: ChatProgram
    let conversationID: String
    let terminalID: String
    let title: String?
    let entryID: ChatEntryID
    let entryOffset: UInt64
    let field: ChatFindMatch.Field
    let snippet: String
    let snippetHighlight: Range<Int>
    let savedAt: Date

    var jumpTarget: (hostID: UUID, terminalID: String, entryOffset: UInt64) {
        (hostID, terminalID, entryOffset)
    }

    func attributedSnippet() -> AttributedString {
        ChatFindMatch.attributedSnippet(snippet, highlight: snippetHighlight)
    }
}

struct CrossTranscriptSearchResult: Equatable, Sendable {
    let query: String
    let hits: [CrossTranscriptSearchHit]
    let scannedFiles: Int
    let prefilteredOutFiles: Int
    let skippedFiles: Int
    let isTruncated: Bool
    let wasCancelled: Bool
}

/// On-demand, read-only scanner over `FileChatTranscriptCache`.
///
/// Privacy invariant (G2): NEVER writes a secondary index, FTS database, or
/// plaintext file to disk. Every query scans the existing protected cache
/// directory directly, using a raw-byte ASCII prefilter to skip non-matching
/// JSON documents before decoding.
actor CrossTranscriptSearchService {
    static let defaultMaxHits = 100
    static let defaultMaxHitsPerConversation = 5
    private static let versionDirectory = "v1"
    private static let deltaSuffix = ".delta.ndjson"

    private struct DirectoryEntry: Decodable, Sendable {
        let host: DirectoryHost?
        let agents: [DirectoryAgent]
    }

    private struct DirectoryHost: Decodable, Sendable {
        let sessionName: String
        let herdrSocketPath: String?
    }

    private struct DirectoryAgent: Decodable, Sendable {
        let terminalID: String
        let paneID: String
        let kind: String?
        let coreScope: String?
        let agentSession: AgentSessionInfo?
    }

    private struct DirectoryKey: Hashable, Sendable {
        let program: String
        let herdrSession: String
        let conversationID: String
    }

    private struct CandidateFile: Sendable {
        let hostID: UUID
        let hostDir: URL
        let stem: String
        let baseURL: URL
        let deltaURL: URL?
        let modifiedAt: Date
    }

    private enum ReadOutcome: Sendable {
        case data(Data)
        case locked
        case unavailable
    }

    private let cacheRoot: URL
    private let protectedDataAvailable: (@Sendable () -> Bool)?

    init(
        cacheRoot: URL = FileChatTranscriptCache.defaultRoot,
        protectedDataAvailable: (@Sendable () -> Bool)? = nil
    ) {
        self.cacheRoot = cacheRoot
        self.protectedDataAvailable = protectedDataAvailable
    }

    private func isProtectedDataAvailable() async -> Bool {
        if let protectedDataAvailable { return protectedDataAvailable() }
        #if canImport(UIKit)
        return await MainActor.run { UIApplication.shared.isProtectedDataAvailable }
        #else
        return true
        #endif
    }

    /// Scans cached conversations under `cacheRoot` for `query`. Respects task
    /// cancellation between hosts, files, and entries, and returns newest hits first.
    func search(
        query: String,
        hostFilter: Set<UUID>? = nil,
        hostNames: [UUID: String] = [:],
        terminalIDResolver: (@Sendable (ChatCacheKey) -> String?)? = nil,
        maxHits: Int = CrossTranscriptSearchService.defaultMaxHits,
        maxHitsPerConversation: Int = CrossTranscriptSearchService.defaultMaxHitsPerConversation
    ) async -> CrossTranscriptSearchResult {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, maxHits > 0, maxHitsPerConversation > 0 else {
            return CrossTranscriptSearchResult(
                query: trimmed, hits: [], scannedFiles: 0, prefilteredOutFiles: 0,
                skippedFiles: 0, isTruncated: false, wasCancelled: false)
        }
        guard await isProtectedDataAvailable() else {
            return CrossTranscriptSearchResult(
                query: trimmed, hits: [], scannedFiles: 0, prefilteredOutFiles: 0,
                skippedFiles: 0, isTruncated: false, wasCancelled: false)
        }

        let fm = FileManager.default
        let versionRoot = cacheRoot.appending(path: Self.versionDirectory, directoryHint: .isDirectory)
        let hostDirs = (try? fm.contentsOfDirectory(
            at: versionRoot,
            includingPropertiesForKeys: [.isDirectoryKey])) ?? []

        var hits: [CrossTranscriptSearchHit] = []
        var scannedFiles = 0
        var prefilteredOutFiles = 0
        var skippedFiles = 0
        var isTruncated = false

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970

        var candidates: [CandidateFile] = []
        for hostDir in hostDirs {
            if Task.isCancelled {
                return Self.finish(
                    query: trimmed, hits: hits, scanned: scannedFiles, prefiltered: prefilteredOutFiles,
                    skipped: skippedFiles, truncated: isTruncated, cancelled: true, maxHits: maxHits)
            }
            guard let hostID = UUID(uuidString: hostDir.lastPathComponent),
                hostFilter?.contains(hostID) ?? true,
                (try? hostDir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            else { continue }

            let files = (try? fm.contentsOfDirectory(
                at: hostDir,
                includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey])) ?? []

            var baseFiles: [String: (url: URL, modifiedAt: Date)] = [:]
            var deltaFiles: [String: (url: URL, modifiedAt: Date)] = [:]
            for file in files {
                guard let values = try? file.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey]),
                    values.isDirectory != true
                else { continue }
                let name = file.lastPathComponent
                if name == "agents.json" { continue }
                let modifiedAt = values.contentModificationDate ?? .distantPast
                if file.pathExtension == "json" {
                    baseFiles[file.deletingPathExtension().lastPathComponent] = (file, modifiedAt)
                } else if name.hasSuffix(Self.deltaSuffix) {
                    let stem = String(name.dropLast(Self.deltaSuffix.count))
                    if !stem.isEmpty { deltaFiles[stem] = (file, modifiedAt) }
                }
            }

            for (stem, base) in baseFiles {
                let delta = deltaFiles[stem]
                let modifiedAt = max(base.modifiedAt, delta?.modifiedAt ?? .distantPast)
                candidates.append(
                    CandidateFile(
                        hostID: hostID,
                        hostDir: hostDir,
                        stem: stem,
                        baseURL: base.url,
                        deltaURL: delta?.url,
                        modifiedAt: modifiedAt))
            }
        }

        candidates.sort { lhs, rhs in
            (lhs.modifiedAt, lhs.hostID.uuidString, lhs.stem) > (rhs.modifiedAt, rhs.hostID.uuidString, rhs.stem)
        }

        var directoryMaps: [UUID: [DirectoryKey: String]] = [:]
        for candidate in candidates {
            if Task.isCancelled {
                return Self.finish(
                    query: trimmed, hits: hits, scanned: scannedFiles, prefiltered: prefilteredOutFiles,
                    skipped: skippedFiles, truncated: isTruncated, cancelled: true, maxHits: maxHits)
            }
            scannedFiles += 1

            let baseData: Data
            switch Self.readDataSafely(candidate.baseURL) {
            case .data(let data):
                baseData = data
            case .locked:
                return CrossTranscriptSearchResult(
                    query: trimmed, hits: [], scannedFiles: 0, prefilteredOutFiles: 0,
                    skippedFiles: 0, isTruncated: false, wasCancelled: false)
            case .unavailable:
                skippedFiles += 1
                continue
            }

            let deltaData: Data?
            if let deltaURL = candidate.deltaURL {
                switch Self.readDataSafely(deltaURL) {
                case .data(let data):
                    deltaData = data
                case .locked:
                    return CrossTranscriptSearchResult(
                        query: trimmed, hits: [], scannedFiles: 0, prefilteredOutFiles: 0,
                        skippedFiles: 0, isTruncated: false, wasCancelled: false)
                case .unavailable:
                    deltaData = nil
                }
            } else {
                deltaData = nil
            }

            let baseMayMatch = ChatFindEngine.mayContainASCII(query: trimmed, in: baseData)
            let deltaMayMatch = deltaData.map { ChatFindEngine.mayContainASCII(query: trimmed, in: $0) } ?? false
            guard baseMayMatch || deltaMayMatch else {
                prefilteredOutFiles += 1
                continue
            }

            guard var document = try? decoder.decode(ChatCacheDocument.self, from: baseData),
                document.formatVersion == ChatCacheDocument.currentFormatVersion
            else {
                skippedFiles += 1
                continue
            }

            if let deltaData, !deltaData.isEmpty,
                let merged = FileChatTranscriptCache.replayDeltaLines(deltaData, onto: document)
            {
                document = merged
            }

            let found = ChatFindEngine.search(
                query: trimmed,
                in: Array(document.entries.reversed()),
                maxMatches: maxHitsPerConversation)
            if found.isTruncated {
                isTruncated = true
            }

            let resolvedTerminalID: String
            if let overrideID = terminalIDResolver?(document.key) {
                resolvedTerminalID = overrideID
            } else {
                let map: [DirectoryKey: String]
                if let cached = directoryMaps[candidate.hostID] {
                    map = cached
                } else {
                    let loaded = Self.loadTerminalIDMap(hostDir: candidate.hostDir, decoder: decoder)
                    directoryMaps[candidate.hostID] = loaded
                    map = loaded
                }
                let lookupKey = DirectoryKey(
                    program: document.key.program.rawValue.lowercased(),
                    herdrSession: document.key.herdrSession,
                    conversationID: document.key.conversationID.lowercased())
                resolvedTerminalID = map[lookupKey] ?? document.key.conversationID
            }
            let hostName = hostNames[document.key.hostID]
            let offsetByEntryID = Dictionary(
                document.entries.map { ($0.id, $0.sourceOffset) },
                uniquingKeysWith: { first, _ in first })
            let hitPrefix = "\(document.key.hostID.uuidString):\(document.key.herdrSession):\(document.key.program.rawValue):\(document.key.conversationID)"

            var convHits = 0
            for match in found.matches {
                guard convHits < maxHitsPerConversation else { break }
                let entryID = match.entryID ?? ChatEntryID("")
                let offset = match.entryID.flatMap { offsetByEntryID[$0] } ?? 0
                hits.append(
                    CrossTranscriptSearchHit(
                        id: "\(hitPrefix):\(entryID.rawValue):\(offset):\(match.matchIndex)",
                        hostID: document.key.hostID,
                        hostName: hostName,
                        herdrSession: document.key.herdrSession,
                        program: document.key.program,
                        conversationID: document.key.conversationID,
                        terminalID: resolvedTerminalID,
                        title: document.title,
                        entryID: entryID,
                        entryOffset: offset,
                        field: match.field,
                        snippet: match.snippet,
                        snippetHighlight: match.snippetHighlight,
                        savedAt: document.savedAt))
                convHits += 1
            }

            if convHits == 0, let title = document.title,
                let titleRange = title.range(of: trimmed, options: [.caseInsensitive, .diacriticInsensitive])
            {
                let (snippet, highlight) = ChatFindEngine.makeSnippet(in: title, matchRange: titleRange)
                hits.append(
                    CrossTranscriptSearchHit(
                        id: "\(hitPrefix):title",
                        hostID: document.key.hostID,
                        hostName: hostName,
                        herdrSession: document.key.herdrSession,
                        program: document.key.program,
                        conversationID: document.key.conversationID,
                        terminalID: resolvedTerminalID,
                        title: title,
                        entryID: ChatEntryID(""),
                        entryOffset: 0,
                        field: .message,
                        snippet: snippet,
                        snippetHighlight: highlight,
                        savedAt: document.savedAt))
            }

            if hits.count >= maxHits * 4 {
                isTruncated = true
                break
            }
        }

        return Self.finish(
            query: trimmed, hits: hits, scanned: scannedFiles, prefiltered: prefilteredOutFiles,
            skipped: skippedFiles, truncated: isTruncated, cancelled: false, maxHits: maxHits)
    }

    private static func finish(
        query: String,
        hits: [CrossTranscriptSearchHit],
        scanned: Int,
        prefiltered: Int,
        skipped: Int,
        truncated: Bool,
        cancelled: Bool,
        maxHits: Int
    ) -> CrossTranscriptSearchResult {
        let sorted = hits.sorted { lhs, rhs in
            (lhs.savedAt, lhs.entryOffset, lhs.id) > (rhs.savedAt, rhs.entryOffset, rhs.id)
        }
        let capped = Array(sorted.prefix(maxHits))
        return CrossTranscriptSearchResult(
            query: query,
            hits: capped,
            scannedFiles: scanned,
            prefilteredOutFiles: prefiltered,
            skippedFiles: skipped,
            isTruncated: truncated || sorted.count > maxHits,
            wasCancelled: cancelled)
    }

    private static func readDataSafely(_ url: URL) -> ReadOutcome {
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            return .data(try handle.readToEnd() ?? Data())
        } catch {
            if FileChatTranscriptCache.isProtectedDataError(error) {
                return .locked
            }
            return .unavailable
        }
    }

    private static func loadTerminalIDMap(hostDir: URL, decoder: JSONDecoder) -> [DirectoryKey: String] {
        let url = hostDir.appending(path: "agents.json", directoryHint: .notDirectory)
        guard case .data(let data) = readDataSafely(url),
            let directory = try? decoder.decode(DirectoryEntry.self, from: data)
        else { return [:] }
        let defaultScope: String = {
            if let socketPath = directory.host?.herdrSocketPath, !socketPath.isEmpty {
                return "path:\(socketPath)"
            }
            if let sessionName = directory.host?.sessionName, !sessionName.isEmpty {
                return "name:\(sessionName)"
            }
            return ""
        }()
        var map: [DirectoryKey: String] = [:]
        for agent in directory.agents {
            guard let value = agent.agentSession?.value, !value.isEmpty,
                let programRaw = agent.kind ?? agent.agentSession?.agent, !programRaw.isEmpty
            else { continue }
            let key = DirectoryKey(
                program: programRaw.lowercased(),
                herdrSession: agent.coreScope ?? defaultScope,
                conversationID: value.lowercased())
            map[key] = agent.terminalID.isEmpty ? agent.paneID : agent.terminalID
        }
        return map
    }
}

/// Ready-to-present sheet for searching across cached conversations on device.
struct CrossTranscriptSearchView: View {
    let service: CrossTranscriptSearchService
    let hostNames: [UUID: String]
    var hostFilter: Set<UUID>? = nil
    let onSelect: (CrossTranscriptSearchHit) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var query = ""
    @State private var result: CrossTranscriptSearchResult?
    @State private var isSearching = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if isSearching && (result == nil || result?.query != query.trimmingCharacters(in: .whitespacesAndNewlines)) {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("Searching cached conversations…")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    } else if let result, !result.query.isEmpty {
                        if result.hits.isEmpty {
                            ContentUnavailableView(
                                "No Matches",
                                systemImage: "magnifyingglass",
                                description: Text("No cached conversations matched your search."))
                                .listRowSeparator(.hidden)
                        } else {
                            ForEach(result.hits) { hit in
                                Button {
                                    onSelect(hit)
                                    dismiss()
                                } label: {
                                    CrossTranscriptHitRow(hit: hit)
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("chat.search.hit.\(hit.id)")
                            }
                        }
                    } else {
                        ContentUnavailableView(
                            "Search Cached Chats",
                            systemImage: "magnifyingglass",
                            description: Text("Searches conversations cached on this device on demand. Nothing is indexed on disk."))
                            .listRowSeparator(.hidden)
                    }
                } footer: {
                    if let result, !result.query.isEmpty {
                        Text(
                            result.isTruncated
                                ? "Showing top \(result.hits.count) matches from \(result.scannedFiles) cached chats."
                                : "\(result.hits.count) matches across \(result.scannedFiles) cached chats.")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .searchable(text: $query, prompt: "Search cached conversations")
            .navigationTitle("Search Chats")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task(id: query) {
                let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    result = nil
                    isSearching = false
                    return
                }
                isSearching = true
                try? await Task.sleep(for: .milliseconds(160))
                guard !Task.isCancelled else { return }
                let found = await service.search(query: trimmed, hostFilter: hostFilter, hostNames: hostNames)
                guard !Task.isCancelled else { return }
                result = found
                isSearching = false
            }
        }
        .accessibilityIdentifier("chat.search.sheet")
    }
}

private struct CrossTranscriptHitRow: View {
    let hit: CrossTranscriptSearchHit

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(verbatim: hit.title?.isEmpty == false ? (hit.title ?? "") : hit.conversationID)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(hit.savedAt, style: .relative)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize()
            }
            HStack(spacing: 6) {
                if let hostName = hit.hostName, !hostName.isEmpty {
                    Text(verbatim: hostName)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Text(verbatim: hit.program.rawValue)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 4))
            }
            Text(hit.attributedSnippet())
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 2)
        .contentShape(.rect)
    }
}
