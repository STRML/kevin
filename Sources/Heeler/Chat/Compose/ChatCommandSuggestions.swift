import SwiftUI

/// Trailing `@file` trigger extracted from a Composer draft while avoiding
/// false positives on email addresses or mid-word `@` signs.
struct ChatFileCompletion: Equatable, Sendable {
    let token: String
    let query: String

    static func detect(draft: String) -> ChatFileCompletion? {
        guard let last = draft.last, !last.isWhitespace else { return nil }
        let tokenStart: String.Index
        if let boundary = draft.lastIndex(where: { $0.isWhitespace || $0 == "(" || $0 == "[" || $0 == "\"" }) {
            tokenStart = draft.index(after: boundary)
        } else {
            tokenStart = draft.startIndex
        }
        let token = draft[tokenStart...]
        guard token.first == "@" else { return nil }
        let query = token.dropFirst()
        guard !query.contains(where: \.isWhitespace) else { return nil }
        return ChatFileCompletion(token: String(token), query: String(query))
    }

    /// Ranks candidate paths against `query`: exact basename, basename prefix,
    /// full-path prefix, basename substring, then path substring, preserving
    /// input recency order within each tier.
    func matches(in paths: [String], limit: Int = 30) -> [String] {
        guard limit > 0 else { return [] }
        var seen: Set<String> = []
        var unique: [String] = []
        unique.reserveCapacity(paths.count)
        for raw in paths {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            unique.append(trimmed)
        }
        let needle = query.lowercased()
        guard !needle.isEmpty else {
            return Array(unique.prefix(limit))
        }

        var scored: [(rank: Int, order: Int, path: String)] = []
        for (index, path) in unique.enumerated() {
            let lowerPath = path.lowercased()
            let basename = lowerPath.split(separator: "/").last.map(String.init) ?? lowerPath
            let rank: Int?
            if basename == needle {
                rank = 0
            } else if basename.hasPrefix(needle) {
                rank = 1
            } else if lowerPath.hasPrefix(needle) {
                rank = 2
            } else if basename.contains(needle) {
                rank = 3
            } else if lowerPath.contains(needle) {
                rank = 4
            } else {
                rank = nil
            }
            if let rank {
                scored.append((rank, index, path))
            }
        }
        scored.sort { ($0.rank, $0.order) < ($1.rank, $1.order) }
        return scored.prefix(limit).map(\.path)
    }

    static func insertionText(for path: String) -> String {
        let sanitized = String(path.unicodeScalars.filter { scalar in
            scalar.value >= 0x20 && scalar.value != 0x7F && scalar != "\""
        })
        guard !sanitized.isEmpty else { return "" }
        if sanitized.contains(where: \.isWhitespace) {
            return "@\"\(sanitized)\" "
        }
        return "@\(sanitized) "
    }
}

/// Extracts recently touched file paths from transcript entries in
/// most-recent-first order for `@file` completion.
enum ChatFilePathExtractor {
    static func extractPaths(
        from entries: [ChatEntry],
        workspaceRoot: String? = nil,
        limit: Int = 100
    ) -> [String] {
        guard limit > 0 else { return [] }
        let cleanedRoot: String? = workspaceRoot.flatMap { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        var seen: Set<String> = []
        var result: [String] = []

        func record(_ raw: String?) {
            guard result.count < limit, let raw else { return }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 400, !trimmed.contains(where: \.isNewline) else { return }
            let cleaned = ChatFileChanges.displayPath(trimmed, in: cleanedRoot)
            if seen.insert(cleaned).inserted {
                result.append(cleaned)
            }
        }

        for entry in entries.reversed() {
            if result.count >= limit { break }
            switch entry.content {
            case .tool(let tool):
                if let files = tool.fileChanges?.files {
                    for file in files { record(file.path) }
                }
                record(tool.imagePath)
                switch tool.kind {
                case .fileRead, .fileEdit, .fileWrite, .listing:
                    if tool.title.contains("/") || (!tool.title.contains(where: \.isWhitespace) && tool.title.contains(".")) {
                        record(tool.title)
                    }
                default:
                    break
                }
            case .user(let user):
                for path in user.imagePaths { record(path) }
            case .plan(let plan):
                record(plan.filePath)
            default:
                break
            }
        }
        return result
    }
}

/// Leading `/` snippet trigger matcher preserving catalog order within each
/// relevance tier so thumb muscle memory stays intact on bare `/`.
enum ChatSnippetCompletion {
    static func matches(for draft: String, in snippets: [Snippet], limit: Int = 20) -> [Snippet]? {
        guard draft.hasPrefix("/"), limit > 0 else { return nil }
        let query = draft.dropFirst()
        guard !query.contains(where: \.isWhitespace), !query.contains("/") else { return nil }
        let needle = String(query)
        guard !needle.isEmpty else {
            return Array(snippets.prefix(limit))
        }
        let lowered = needle.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        var scored: [(rank: Int, order: Int, snippet: Snippet)] = []
        for (index, snippet) in snippets.enumerated() {
            let title = snippet.title.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            let body = snippet.body.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            let rank: Int?
            if !title.isEmpty, title.hasPrefix(lowered) {
                rank = 0
            } else if !title.isEmpty, title.contains(lowered) {
                rank = 1
            } else if body.hasPrefix(lowered) {
                rank = 2
            } else if body.contains(lowered) {
                rank = 3
            } else {
                rank = nil
            }
            if let rank {
                scored.append((rank, index, snippet))
            }
        }
        scored.sort { ($0.rank, $0.order) < ($1.rank, $1.order) }
        return scored.prefix(limit).map(\.snippet)
    }
}

/// Chat's `/` menu above the Composer's text: commands, skills, and optional
/// snippets matched by a leading `/`. Tapping one completes it in the draft and
/// sends nothing; an unavailable command stays visible but cannot be picked.
struct ChatCommandSuggestions: View {
    @Environment(\.chatFonts) private var chatFonts
    let commands: [ChatCommand]
    var snippets: [Snippet] = []
    var skillsPhase: SkillsPaneStore.Phase? = nil
    var onRetrySkills: (() -> Void)? = nil
    let onSelect: (ChatCommand) -> Void
    var onSelectSnippet: ((Snippet) -> Void)? = nil
    let onDismiss: () -> Void
    /// Initialized from the row count so one match never flashes at the full cap
    /// height and pushes the conversation above the keyboard.
    @State private var listHeight: CGFloat?

    private static let maximumListHeight: CGFloat = 176
    private static let estimatedRowHeight: CGFloat = 46

    private var totalRows: Int {
        commands.count + (onSelectSnippet == nil ? 0 : snippets.count)
    }

    private var resolvedHeight: CGFloat {
        let estimated = min(CGFloat(max(1, totalRows)) * Self.estimatedRowHeight, Self.maximumListHeight)
        return min(listHeight ?? estimated, Self.maximumListHeight)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(headerTitle)
                    .font(chatFonts.caption.weight(.semibold))
                    .textCase(.uppercase)
                    .foregroundStyle(.secondary)
                if skillsPhase == .loading {
                    ProgressView()
                        .controlSize(.small)
                } else if case .failed = skillsPhase, let onRetrySkills {
                    Button("Retry", action: onRetrySkills)
                        .font(chatFonts.caption)
                }
                Spacer(minLength: 0)
                Button {
                    onDismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(chatFonts.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss Commands")
            }
            if case .failed(let message) = skillsPhase {
                Text(message)
                    .font(chatFonts.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .padding(.bottom, totalRows == 0 ? 6 : 2)
            }
            if totalRows > 0 {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(commands) { @Sendable command in
                            MainActorContent {
                                row(for: command)
                            }
                        }
                        if !snippets.isEmpty, onSelectSnippet != nil {
                            if !commands.isEmpty {
                                HStack(spacing: 6) {
                                    Text("Snippets")
                                        .font(chatFonts.caption2.weight(.semibold))
                                        .textCase(.uppercase)
                                        .foregroundStyle(.tertiary)
                                    Divider()
                                }
                                .padding(.top, 6)
                                .padding(.bottom, 2)
                            }
                            ForEach(snippets) { @Sendable snippet in
                                MainActorContent {
                                    snippetRow(for: snippet)
                                }
                            }
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.height
                    } action: { height in
                        listHeight = height
                    }
                }
                .frame(height: resolvedHeight)
                .scrollBounceBehavior(.basedOnSize)
            } else if skillsPhase == .loading {
                Text("Loading skills…")
                    .font(chatFonts.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 6)
            }
            Divider()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(headerTitle)
        .accessibilityIdentifier("chat.command-menu")
    }

    private var headerTitle: LocalizedStringKey {
        if commands.isEmpty && !snippets.isEmpty {
            "Snippets"
        } else {
            "Commands"
        }
    }

    private func row(for command: ChatCommand) -> some View {
        Button {
            onSelect(command)
        } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text("/\(command.name)")
                    .font(chatFonts.subheadline.weight(.medium))
                    .fontDesign(.monospaced)
                    .foregroundStyle(command.isEnabled ? .primary : .secondary)
                    .lineLimit(1)
                if let summary = command.isEnabled ? command.summary : String(localized: "Available once the Agent is idle") {
                    Text(summary)
                        .font(chatFonts.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 7)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!command.isEnabled)
        .accessibilityLabel("/\(command.name)")
        .accessibilityHint("Completes the command without sending it")
    }

    private func snippetRow(for snippet: Snippet) -> some View {
        Button {
            onSelectSnippet?(snippet)
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: snippet.displayTitle)
                        .font(chatFonts.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if let subtitle = snippet.displaySubtitle {
                        Text(verbatim: subtitle)
                            .font(chatFonts.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                Text("Snippet")
                    .font(chatFonts.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.07), in: Capsule())
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 7)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(snippet.displayTitle)
        .accessibilityHint("Inserts the snippet without sending it")
        .accessibilityIdentifier("chat.autocomplete.snippet.\(snippet.id.uuidString)")
    }
}

/// Accessible, height-stable `@file` completion strip above the Composer.
struct ChatFilePathSuggestions: View {
    @Environment(\.chatFonts) private var chatFonts
    let trigger: ChatFileCompletion
    let paths: [String]
    let onSelect: (String) -> Void
    let onDismiss: () -> Void
    @State private var listHeight: CGFloat?

    private static let maximumListHeight: CGFloat = 176
    private static let estimatedRowHeight: CGFloat = 42

    private var resolvedHeight: CGFloat {
        let estimated = min(CGFloat(max(1, paths.count)) * Self.estimatedRowHeight, Self.maximumListHeight)
        return min(listHeight ?? estimated, Self.maximumListHeight)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("Files")
                    .font(chatFonts.caption.weight(.semibold))
                    .textCase(.uppercase)
                    .foregroundStyle(.secondary)
                if !trigger.query.isEmpty {
                    Text(verbatim: trigger.token)
                        .font(chatFonts.caption.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Button {
                    onDismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(chatFonts.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss File Suggestions")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(paths, id: \.self) { @Sendable path in
                        MainActorContent {
                            row(for: path)
                        }
                    }
                }
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height
                } action: { height in
                    listHeight = height
                }
            }
            .frame(height: resolvedHeight)
            .scrollBounceBehavior(.basedOnSize)
            Divider()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Files")
        .accessibilityIdentifier("chat.autocomplete.file-menu")
    }

    private func row(for path: String) -> some View {
        let parts = path.split(separator: "/")
        let basename = parts.last.map(String.init) ?? path
        let directory = parts.count > 1 ? parts.dropLast().joined(separator: "/") : nil
        return Button {
            onSelect(path)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "doc.text")
                    .font(chatFonts.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: basename)
                        .font(chatFonts.subheadline.weight(.medium))
                        .fontDesign(.monospaced)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if let directory {
                        Text(verbatim: directory)
                            .font(chatFonts.caption)
                            .fontDesign(.monospaced)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 6)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(path)
        .accessibilityHint("Inserts a file reference without sending it")
        .accessibilityIdentifier("chat.autocomplete.file.\(basename)")
    }
}
