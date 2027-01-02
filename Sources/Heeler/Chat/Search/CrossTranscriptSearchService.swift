import Foundation
import SwiftUI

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
        var attributed = AttributedString(snippet)
        let utf16 = snippet.utf16
        let start = min(max(0, snippetHighlight.lowerBound), utf16.count)
        let end = min(max(start, snippetHighlight.upperBound), utf16.count)
        guard start < end,
            let strStart = String.Index(utf16.index(utf16.startIndex, offsetBy: start), within: snippet),
            let strEnd = String.Index(utf16.index(utf16.startIndex, offsetBy: end), within: snippet),
            let attrStart = AttributedString.Index(strStart, within: attributed),
            let attrEnd = AttributedString.Index(strEnd, within: attributed)
        else { return attributed }
        attributed[attrStart..<attrEnd].inlinePresentationIntent = .stronglyEmphasized
        return attributed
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
/// directory directly, using a zero-allocation ASCII byte prefilter to skip
/// non-matching multi-megabyte JSON documents before decoding.
actor CrossTranscriptSearchService {
    static let defaultMaxHits = 100
    static let defaultMaxHitsPerConversation = 5
    private static let versionDirectory = "v1"
    private static let deltaSuffix = ".delta.ndjson"

    private struct SearchDeltaRecord: Decodable, Sendable {
        let formatVersion: Int
        let key: ChatCacheKey
        let baseEntryCount: Int
        let dropLastCount: Int
        let appendedEntries: [ChatEntry]
        let savedAt: Date
        let title: String?
    }

    private struct DirectoryEntry: Decodable, Sendable {
        let agents: [DirectoryAgent]
    }

    private struct DirectoryAgent: Decodable, Sendable {
        let terminalID: String
        let paneID: String
        let agentSession: AgentSessionInfo?
    }

    private let cacheRoot: URL
    private let protectedDataAvailable: @Sendable () -> Bool

    init(
        cacheRoot: URL = FileChatTranscriptCache.defaultRoot,
        protectedDataAvailable: @escaping @Sendable () -> Bool = { true }
    ) {
        self.cacheRoot = cacheRoot
        self.protectedDataAvailable = protectedDataAvailable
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
        guard protectedDataAvailable() else {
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

            let directoryMap = Self.loadTerminalIDMap(hostDir: hostDir, decoder: decoder)
            let files = (try? fm.contentsOfDirectory(
                at: hostDir,
                includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey])) ?? []

            var baseFiles: [String: URL] = [:]
            var deltaFiles: [String: URL] = [:]
            for file in files {
                guard (try? file.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true else { continue }
                let name = file.lastPathComponent
                if name == "agents.json" { continue }
                if file.pathExtension == "json" {
                    baseFiles[file.deletingPathExtension().lastPathComponent] = file
                } else if name.hasSuffix(Self.deltaSuffix) {
                    let stem = String(name.dropLast(Self.deltaSuffix.count))
                    if !stem.isEmpty { deltaFiles[stem] = file }
                }
            }

            // Sort stems by file modification date descending so newest conversations match first.
            let orderedStems = baseFiles.keys.sorted { lhs, rhs in
                let ld = (try? baseFiles[lhs]?.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let rd = (try? baseFiles[rhs]?.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return (ld, lhs) > (rd, rhs)
            }

            for stem in orderedStems {
                if Task.isCancelled {
                    return Self.finish(
                        query: trimmed, hits: hits, scanned: scannedFiles, prefiltered: prefilteredOutFiles,
                        skipped: skippedFiles, truncated: isTruncated, cancelled: true, maxHits: maxHits)
                }
                guard let baseURL = baseFiles[stem] else { continue }
                scannedFiles += 1

                guard let baseData = Self.readDataSafely(baseURL) else {
                    skippedFiles += 1
                    continue
                }
                let deltaData = deltaFiles[stem].flatMap(Self.readDataSafely)

                // Zero-allocation ASCII prefilter avoids decoding JSON documents that cannot match.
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

                if let deltaData, !deltaData.isEmpty {
                    Self.applyDeltaLines(deltaData, to: &document, decoder: decoder)
                }

                let found = ChatFindEngine.search(
                    query: trimmed,
                    in: document.entries,
                    maxMatches: maxHitsPerConversation)

                var convHits = 0
                let resolvedTerminalID =
                    terminalIDResolver?(document.key)
                    ?? directoryMap[document.key.conversationID.lowercased()]
                    ?? document.key.conversationID
                let hostName = hostNames[document.key.hostID]
                let offsetByEntryID = Dictionary(
                    document.entries.map { ($0.id, $0.sourceOffset) },
                    uniquingKeysWith: { first, _ in first })

                for match in found.matches.reversed() {
                    guard convHits < maxHitsPerConversation else { break }
                    let entryID = match.entryID ?? ChatEntryID("")
                    let offset = match.entryID.flatMap { offsetByEntryID[$0] } ?? 0
                    hits.append(
                        CrossTranscriptSearchHit(
                            id: "\(document.key.hostID.uuidString):\(document.key.conversationID):\(entryID.rawValue):\(offset):\(match.matchIndex)",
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
                            id: "\(document.key.hostID.uuidString):\(document.key.conversationID):title",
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
            if isTruncated && hits.count >= maxHits * 4 {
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

    private static func readDataSafely(_ url: URL) -> Data? {
        do {
            return try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            return nil
        }
    }

    private static func applyDeltaLines(_ data: Data, to document: inout ChatCacheDocument, decoder: JSONDecoder) {
        for line in data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true) {
            guard let record = try? decoder.decode(SearchDeltaRecord.self, from: Data(line)),
                record.formatVersion == document.formatVersion,
                record.key == document.key,
                record.baseEntryCount == document.entries.count,
                record.dropLastCount >= 0,
                record.dropLastCount <= document.entries.count
            else { return }
            if record.dropLastCount > 0 {
                document.entries.removeLast(record.dropLastCount)
            }
            if !record.appendedEntries.isEmpty {
                document.entries.append(contentsOf: record.appendedEntries)
            }
            document.savedAt = record.savedAt
            document.title = record.title
        }
    }

    private static func loadTerminalIDMap(hostDir: URL, decoder: JSONDecoder) -> [String: String] {
        let url = hostDir.appending(path: "agents.json", directoryHint: .notDirectory)
        guard let data = readDataSafely(url),
            let directory = try? decoder.decode(DirectoryEntry.self, from: data)
        else { return [:] }
        var map: [String: String] = [:]
        for agent in directory.agents {
            guard let value = agent.agentSession?.value, !value.isEmpty else { continue }
            map[value.lowercased()] = agent.terminalID.isEmpty ? agent.paneID : agent.terminalID
        }
        return map
    }
}

/// Ready-to-present sheet for searching across cached conversations on device.
struct CrossTranscriptSearchView: View {
    let service: CrossTranscriptSearchService
    let hostNames: [UUID: String]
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
                let found = await service.search(query: trimmed, hostNames: hostNames)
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
