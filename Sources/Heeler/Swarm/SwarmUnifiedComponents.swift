import Observation
import SwiftUI
import UIKit

// MARK: - Unified Post Model

struct SwarmUnifiedBoardRow: Sendable, Equatable {
    let post: SwarmPost
    let citedIDs: [SwarmPostID]
    let opensDetail: Bool
    let isHighlighted: Bool
    let isFirst: Bool
    let isLast: Bool
    let showsChannel: Bool
    let accessibilityPrefix: String

    var extent: ChatRowExtent {
        let previewBytes =
            opensDetail
            ? min(post.singleLinePreview.utf8.count, 120)
            : min(post.text.utf8.count, 130)
        return ChatRowExtent(
            textBytes: previewBytes,
            blocks: 1,
            chrome: 44,
            inset: opensDetail ? 112 : 60)
    }
}

/// Off-main-actor Markdown parsing and row memoization for any `SwarmSource`
/// keyed by `SwarmPostID` (reusing `ChatSwarmBlockCache`).
@MainActor
@Observable
final class SwarmBoardListModel {
    private struct RowMemo {
        var source: SwarmUnifiedBoardRow
        var revision: Int
    }

    private(set) var blocksRevision = 0

    @ObservationIgnored private let blockCache = ChatSwarmBlockCache<SwarmPostID>()
    @ObservationIgnored private var trackedScopeID: String?
    @ObservationIgnored private var rowMemos: [SwarmPostID: RowMemo] = [:]
    @ObservationIgnored private var lastRowRevision = 0
    @ObservationIgnored private(set) var measuredHeights: [SwarmPostID: ChatMeasuredHeight] = [:]
    @ObservationIgnored private var scopeGeneration = 0
    @ObservationIgnored private var lastScopeKey: String?
    @ObservationIgnored private var liveIDs: Set<SwarmPostID>?

    init() {
        blockCache.onChange = { [weak self] in
            self?.blocksRevision &+= 1
        }
    }

    func ensureBlocks(scopeID: String, posts: [SwarmPost]) {
        if trackedScopeID != scopeID {
            reset()
            trackedScopeID = scopeID
            blockCache.setScope(scopeID)
        }
        blockCache.enqueue(posts.map { (id: $0.id, parserKey: $0.id.accessibilityKey, source: $0.text) })
    }

    func parsedBlocks(for id: SwarmPostID, text: String) -> [ChatMarkdownBlock]? {
        let _ = blocksRevision
        return blockCache.blocks(for: id, text: text)
    }

    func buildState(
        scopeID: String,
        filter: SwarmPostFilter,
        posts: [SwarmPost],
        knownIDs: Set<SwarmPostID>,
        highlightedID: SwarmPostID?,
        accessibilityPrefix: String,
        defaultChannel: String? = "main"
    ) -> ChatSwarmListState<SwarmPostID, SwarmUnifiedBoardRow> {
        if trackedScopeID != scopeID {
            reset()
            trackedScopeID = scopeID
            blockCache.setScope(scopeID)
        }
        let key = "\(scopeID)|\(filter.scopeKey)"
        if lastScopeKey != key {
            lastScopeKey = key
            scopeGeneration &+= 1
        }
        var deduped: [SwarmPost] = []
        deduped.reserveCapacity(posts.count)
        var seen: Set<SwarmPostID> = []
        for post in posts where seen.insert(post.id).inserted {
            deduped.append(post)
        }

        var items: [ChatSwarmListItem<SwarmPostID, SwarmUnifiedBoardRow>] = []
        items.reserveCapacity(deduped.count)
        let lastIndex = deduped.count - 1

        for (index, post) in deduped.enumerated() {
            let cited = post.resolvedCitations(in: knownIDs)
            let opensDetail = post.isLongPost || post.isBrief || !cited.isEmpty
            let showsChannel = post.channel != nil && post.channel != defaultChannel
            let row = SwarmUnifiedBoardRow(
                post: post,
                citedIDs: cited,
                opensDetail: opensDetail,
                isHighlighted: highlightedID == post.id,
                isFirst: index == 0,
                isLast: index == lastIndex,
                showsChannel: showsChannel,
                accessibilityPrefix: accessibilityPrefix)
            let revision: Int
            if let old = rowMemos[post.id], old.source == row {
                revision = old.revision
            } else {
                lastRowRevision &+= 1
                revision = lastRowRevision
                rowMemos[post.id] = RowMemo(source: row, revision: revision)
            }
            items.append(
                ChatSwarmListItem(
                    id: post.id,
                    payload: row,
                    revision: revision,
                    topSpacing: 0,
                    seed: .assistant,
                    extent: row.extent,
                    copyText: post.text.isEmpty ? nil : post.text))
        }

        forgetPosts(notIn: knownIDs)
        return ChatSwarmListState(generation: scopeGeneration, items: items)
    }

    private func forgetPosts(notIn live: Set<SwarmPostID>) {
        liveIDs = live
        if rowMemos.keys.contains(where: { !live.contains($0) }) {
            rowMemos = rowMemos.filter { live.contains($0.key) }
        }
        blockCache.prune(keeping: live)
        if measuredHeights.keys.contains(where: { !live.contains($0) }) {
            measuredHeights = measuredHeights.filter { live.contains($0.key) }
        }
    }

    func recordMeasuredHeight(_ height: ChatMeasuredHeight, for id: SwarmPostID) {
        if let live = liveIDs, !live.contains(id) { return }
        measuredHeights[id] = height
    }

    func forgetMeasuredHeights(keeping kept: Set<SwarmPostID>) {
        measuredHeights = measuredHeights.filter { kept.contains($0.key) }
    }

    func settled() async {
        await blockCache.settled()
    }

    func reset() {
        blockCache.reset()
        trackedScopeID = nil
        rowMemos.removeAll()
        measuredHeights.removeAll()
        lastScopeKey = nil
        liveIDs = nil
    }
}

// MARK: - Shared Post Marks, Filter Bar & Status Bar

struct SwarmPostMark: View {
    let isDone: Bool

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: isDone ? "checkmark" : "exclamationmark.triangle")
                .accessibilityHidden(true)
            if isDone {
                Text("Done")
            } else {
                Text("Stall")
            }
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(ChatBackgroundWorkPalette.statusInk(isDone ? .completed : .failed))
        .fixedSize()
    }
}

struct SwarmPostFilterBar: View {
    let options: [SwarmPostFilter.Option]
    let selection: SwarmPostFilter
    var loadedOnlyCaption: String? = nil
    let onSelect: (SwarmPostFilter) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(options) { @Sendable option in
                    MainActorContent {
                        chip(option)
                    }
                }
                if let loadedOnlyCaption {
                    Text(verbatim: loadedOnlyCaption)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .padding(.leading, 4)
                        .fixedSize()
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 7)
        }
        .frame(maxWidth: ChatTimelineMetrics.maximumContentWidth, alignment: .leading)
        .frame(maxWidth: .infinity)
    }

    private func chip(_ option: SwarmPostFilter.Option) -> some View {
        let isSelected = selection == option.filter
        let ink: Color =
            switch option.kind {
            case .done:
                ChatBackgroundWorkPalette.statusInk(.completed)
            case .stall:
                ChatBackgroundWorkPalette.statusInk(.failed)
            case .archivedChannel:
                isSelected ? .primary : Color(uiColor: .tertiaryLabel)
            case .neutral:
                isSelected ? .primary : .secondary
            }
        let fill: Color =
            switch option.kind {
            case .done where isSelected:
                ChatBackgroundWorkPalette.statusInk(.completed).opacity(0.18)
            case .stall where isSelected:
                ChatBackgroundWorkPalette.statusInk(.failed).opacity(0.18)
            default:
                isSelected ? Color.primary.opacity(0.14) : Color.primary.opacity(0.06)
            }

        return Button {
            onSelect(option.filter)
        } label: {
            HStack(spacing: 4) {
                if option.kind == .done {
                    Image(systemName: "checkmark")
                        .font(.caption2.weight(.bold))
                        .accessibilityHidden(true)
                } else if option.kind == .stall {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.caption2.weight(.bold))
                        .accessibilityHidden(true)
                }
                Text(verbatim: option.count.map { "\(option.label) (\($0))" } ?? option.label)
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(ink)
            .padding(.horizontal, 11)
            .frame(minHeight: 30)
            .background(Capsule().fill(fill))
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

struct SwarmHeaderStatusSummary: Equatable {
    let activeCount: Int
    let waitingCount: Int
    let postCount: Int
    let isOffline: Bool
    let isArchived: Bool
    let hasSystemAlerts: Bool
    let dotStatuses: [AgySwarmSnapshot.MemberStatus]
}

struct SwarmHeaderStatusBarView: View, Equatable {
    let summary: SwarmHeaderStatusSummary

    var body: some View {
        HStack(spacing: 8) {
            if !summary.dotStatuses.isEmpty {
                ChatSwarmStatusDots(statuses: summary.dotStatuses)
                    .grayscale(summary.isOffline || summary.isArchived ? 1 : 0)
                    .opacity(summary.isOffline || summary.isArchived ? 0.5 : 1)
            }

            Text(verbatim: summaryText)
                .font(.footnote.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Spacer(minLength: 0)

            if summary.isArchived {
                Label("Archived", systemImage: "archivebox")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
            } else if summary.isOffline {
                Text("Offline")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(ChatBackgroundWorkPalette.statusInk(.stopped))
            } else if summary.hasSystemAlerts {
                HStack(spacing: 5) {
                    Image(systemName: "exclamationmark.triangle")
                        .accessibilityHidden(true)
                    Text("Needs attention")
                }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(ChatBackgroundWorkPalette.statusInk(.failed))
            }
        }
    }

    private var summaryText: String {
        var parts: [String] = []
        if summary.activeCount > 0 {
            parts.append(String(localized: "\(summary.activeCount) active"))
        }
        if summary.waitingCount > 0 {
            parts.append(String(localized: "\(summary.waitingCount) waiting"))
        }
        if summary.isArchived {
            parts.append(String(localized: "\(summary.postCount) loaded"))
        } else {
            parts.append("#\(summary.postCount)")
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Shared Directory Row & Post Detail Reader

struct SwarmPostDirectoryRow: View {
    let row: SwarmUnifiedBoardRow
    let openDetail: () -> Void

    private var post: SwarmPost { row.post }

    private var rowShape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: row.isFirst ? 14 : 0,
            bottomLeadingRadius: row.isLast ? 14 : 0,
            bottomTrailingRadius: row.isLast ? 14 : 0,
            topTrailingRadius: row.isFirst ? 14 : 0,
            style: .continuous)
    }

    var body: some View {
        Button(action: openDetail) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    heading
                    preview
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if row.opensDetail {
                    HStack(spacing: 6) {
                        if post.lineCount > 2 {
                            Text("\(post.lineCount) lines")
                                .font(.caption2.weight(.medium).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    Color.primary.opacity(0.08),
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        ChatStripChevron()
                    }
                    .fixedSize()
                }
            }
            .padding(.horizontal, ChatSheetStyle.rowInset)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                rowShape
                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
                    .overlay {
                        if row.isHighlighted {
                            rowShape.fill(ChatSwarmPalette.accentWash)
                        }
                    }
            }
            .contentShape(rowShape)
            .chatRowDivider(!row.isFirst, inset: ChatSheetStyle.rowInset)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("\(row.accessibilityPrefix).\(post.id.accessibilityKey)")
    }

    private var heading: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(verbatim: post.id.displayLabel)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .fixedSize()

            Text(verbatim: "@\(post.author)")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .layoutPriority(1)

            if let route {
                Text(verbatim: route)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if post.isBrief {
                Text("Brief")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(
                        Color.primary.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .fixedSize()
            } else if post.isDone {
                SwarmPostMark(isDone: true)
            } else if post.isStall {
                SwarmPostMark(isDone: false)
            }

            if let clock = post.time {
                Text(verbatim: clock)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Color(uiColor: .tertiaryLabel))
                    .fixedSize()
            }
        }
    }

    @ViewBuilder
    private var preview: some View {
        if row.opensDetail {
            Text(verbatim: post.singleLinePreview)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
        } else {
            Text(verbatim: post.text.trimmingCharacters(in: .whitespacesAndNewlines))
                .font(.footnote)
                .foregroundStyle(.primary)
                .lineLimit(3)
                .multilineTextAlignment(.leading)
        }
    }

    private var route: String? {
        var parts: [String] = []
        if let recipient = post.recipients {
            parts.append("→ \(recipient)")
        }
        if row.showsChannel, let channel = post.channel {
            parts.append("#\(channel)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// Full Markdown reader for a single `SwarmPost`, with resolvable citation pills,
/// optional author jump, copy feedback, and sequential prev/next paging.
struct SwarmPostDetailReader: View {
    let scopeID: String
    let posts: [SwarmPost]
    let allKnownIDs: Set<SwarmPostID>
    let boardModel: SwarmBoardListModel
    let initialID: SwarmPostID
    var defaultChannel: String? = "main"
    var accessibilityPrefix = "swarms.board.post.detail"
    var onOpenAuthor: ((String) -> Void)? = nil

    @State private var currentID: SwarmPostID
    @State private var copyCount = 0

    init(
        scopeID: String,
        posts: [SwarmPost],
        allKnownIDs: Set<SwarmPostID>,
        boardModel: SwarmBoardListModel,
        initialID: SwarmPostID,
        defaultChannel: String? = "main",
        accessibilityPrefix: String = "swarms.board.post.detail",
        onOpenAuthor: ((String) -> Void)? = nil
    ) {
        self.scopeID = scopeID
        self.posts = posts
        self.allKnownIDs = allKnownIDs
        self.boardModel = boardModel
        self.initialID = initialID
        self.defaultChannel = defaultChannel
        self.accessibilityPrefix = accessibilityPrefix
        self.onOpenAuthor = onOpenAuthor
        _currentID = State(initialValue: initialID)
    }

    var body: some View {
        let currentIndex = posts.firstIndex { $0.id == currentID }
        let post = currentIndex.map { posts[$0] } ?? posts.first { $0.id == currentID }
        let previousPost: SwarmPost? =
            if let idx = currentIndex, idx > 0 { posts[idx - 1] } else { nil }
        let nextPost: SwarmPost? =
            if let idx = currentIndex, idx + 1 < posts.count { posts[idx + 1] } else { nil }

        Group {
            if let post {
                let cited = post.resolvedCitations(in: allKnownIDs)
                let blocks = boardModel.parsedBlocks(for: post.id, text: post.text)

                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            Color.clear
                                .frame(height: 0)
                                .id("post-top")

                            metadataCard(post: post, citedIDs: cited)

                            Group {
                                if let blocks {
                                    ChatMarkdownView(blocks: blocks)
                                } else {
                                    Text(verbatim: post.text)
                                        .font(.body)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                            .textSelection(.enabled)
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 12)
                        .padding(.bottom, 24)
                        .frame(maxWidth: ChatTimelineMetrics.maximumContentWidth, alignment: .leading)
                        .frame(maxWidth: .infinity)
                    }
                    .onChange(of: currentID) { _, _ in
                        copyCount = 0
                        proxy.scrollTo("post-top", anchor: .top)
                    }
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if posts.count > 1, let currentIndex {
                        pagerBar(index: currentIndex, total: posts.count, previous: previousPost, next: nextPost)
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            UIPasteboard.general.string = post.text
                            copyCount &+= 1
                        } label: {
                            Image(systemName: copyCount != 0 ? "checkmark" : "doc.on.doc")
                        }
                        .accessibilityLabel(copyCount != 0 ? String(localized: "Copied") : String(localized: "Copy Post"))
                        .accessibilityIdentifier("\(accessibilityPrefix).copy")
                    }
                }
            } else {
                ContentUnavailableView(
                    "Post Unavailable",
                    systemImage: "doc.text",
                    description: Text("This post is no longer on the board."))
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle(String(localized: "Post \(currentID.displayLabel)"))
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier(accessibilityPrefix)
        .task(id: copyCount) {
            guard copyCount != 0 else { return }
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            copyCount = 0
        }
        .task(id: "\(scopeID)|\(currentID.accessibilityKey)|\(posts.count)") {
            let targets = [post, previousPost, nextPost].compactMap(\.self)
            guard !targets.isEmpty else { return }
            boardModel.ensureBlocks(scopeID: scopeID, posts: targets)
        }
    }

    private func metadataCard(post: SwarmPost, citedIDs: [SwarmPostID]) -> some View {
        let routeParts: [String] = {
            var parts: [String] = []
            if let recipient = post.recipients {
                parts.append("→ \(recipient)")
            }
            if let channel = post.channel, channel != defaultChannel {
                parts.append("#\(channel)")
            }
            return parts
        }()

        return ChatSheetSection {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if let onOpenAuthor {
                        Button {
                            onOpenAuthor(post.author)
                        } label: {
                            HStack(spacing: 3) {
                                Text(verbatim: "@\(post.author)")
                                    .font(.callout.weight(.semibold))
                                    .foregroundStyle(.tint)
                                Image(systemName: "chevron.right")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.tint)
                                    .accessibilityHidden(true)
                            }
                        }
                        .buttonStyle(.plain)
                        .lineLimit(1)
                        .layoutPriority(1)
                    } else {
                        Text(verbatim: "@\(post.author)")
                            .font(.callout.weight(.semibold))
                            .lineLimit(1)
                            .layoutPriority(1)
                    }

                    if !routeParts.isEmpty {
                        Text(verbatim: routeParts.joined(separator: " · "))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    if post.isBrief {
                        Text("Brief")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    } else if post.isDone {
                        SwarmPostMark(isDone: true)
                    } else if post.isStall {
                        SwarmPostMark(isDone: false)
                    }
                }

                HStack(spacing: 10) {
                    let metaParts: [String] = {
                        var parts: [String] = []
                        if let clock = post.time {
                            parts.append(clock)
                        }
                        if post.lineCount > 0 {
                            parts.append(String(localized: "\(post.lineCount) lines"))
                        }
                        return parts
                    }()
                    if !metaParts.isEmpty {
                        Text(verbatim: metaParts.joined(separator: " · "))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    if !citedIDs.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.turn.up.left")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.tint)
                                    .accessibilityHidden(true)
                                ForEach(citedIDs, id: \.self) { @Sendable cited in
                                    MainActorContent {
                                        Button {
                                            currentID = cited
                                        } label: {
                                            Text(verbatim: cited.displayLabel)
                                                .font(.system(.caption, design: .monospaced).weight(.semibold))
                                                .foregroundStyle(.tint)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(
                                                    Color.accentColor.opacity(0.14),
                                                    in: Capsule())
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, ChatSheetStyle.rowInset)
            .padding(.vertical, 11)
        }
    }

    private func pagerBar(index: Int, total: Int, previous: SwarmPost?, next: SwarmPost?) -> some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 12) {
                Button {
                    if let previous { currentID = previous.id }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.caption.weight(.semibold))
                            .accessibilityHidden(true)
                        if let previous {
                            Text(verbatim: previous.id.displayLabel)
                                .font(.system(.footnote, design: .monospaced).weight(.semibold))
                        } else {
                            Text("Previous")
                                .font(.footnote.weight(.semibold))
                        }
                    }
                    .padding(.horizontal, 12)
                    .frame(minHeight: 36)
                    .background(Color.primary.opacity(0.08), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(previous == nil)
                .opacity(previous == nil ? 0.4 : 1)
                .accessibilityLabel(String(localized: "Previous post"))
                .accessibilityIdentifier("\(accessibilityPrefix).prev")

                Spacer(minLength: 4)

                Text(verbatim: "\(index + 1) / \(total)")
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)

                Spacer(minLength: 4)

                Button {
                    if let next { currentID = next.id }
                } label: {
                    HStack(spacing: 4) {
                        if let next {
                            Text(verbatim: next.id.displayLabel)
                                .font(.system(.footnote, design: .monospaced).weight(.semibold))
                        } else {
                            Text("Next")
                                .font(.footnote.weight(.semibold))
                        }
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, 12)
                    .frame(minHeight: 36)
                    .background(Color.primary.opacity(0.08), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(next == nil)
                .opacity(next == nil ? 0.4 : 1)
                .accessibilityLabel(String(localized: "Next post"))
                .accessibilityIdentifier("\(accessibilityPrefix).next")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(maxWidth: ChatTimelineMetrics.maximumContentWidth)
            .frame(maxWidth: .infinity)
            .background(.bar)
        }
    }
}

// MARK: - Bidirectional Room Composer

/// Room-level broadcast / `@member` composer for CLI swarm rooms, wired to
/// `SwarmRoomsClient.post(room:recipients:body:)` with explicit recipient picker,
/// sending indicator, draft-preserving error notice, and sent confirmation.
struct SwarmRoomComposerBar: View {
    let recipients: [String]
    let send: @MainActor (_ recipients: String, _ body: String) async throws -> Void

    @State private var selectedRecipient = "all"
    @State private var draft = ""
    @State private var isSending = false
    @State private var sendError: String?
    @State private var sentNotice: String?

    private var trimmedDraft: String {
        draft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var recipientLabel: String {
        selectedRecipient == "all" ? String(localized: "@all") : "@\(selectedRecipient)"
    }

    private var wireRecipient: String {
        selectedRecipient == "all" ? "all" : "@\(selectedRecipient)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let sendError {
                Label {
                    Text(verbatim: sendError)
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                        .accessibilityHidden(true)
                }
                .font(.caption)
                .foregroundStyle(.errorInk)
                .lineLimit(3)
                .accessibilityIdentifier("swarms.composer.error")
            } else if let sentNotice {
                Text(verbatim: sentNotice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("swarms.composer.sent")
            }

            HStack(alignment: .bottom, spacing: 8) {
                Menu {
                    Button {
                        selectedRecipient = "all"
                    } label: {
                        if selectedRecipient == "all" {
                            Label("Broadcast (@all)", systemImage: "checkmark")
                        } else {
                            Label("Broadcast (@all)", systemImage: "megaphone")
                        }
                    }
                    let members = recipients.filter { $0 != "all" }
                    if !members.isEmpty {
                        Divider()
                        ForEach(members, id: \.self) { member in
                            Button {
                                selectedRecipient = member
                            } label: {
                                if selectedRecipient == member {
                                    Label("@\(member)", systemImage: "checkmark")
                                } else {
                                    Text(verbatim: "@\(member)")
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: selectedRecipient == "all" ? "megaphone" : "at")
                            .font(.caption2.weight(.semibold))
                            .accessibilityHidden(true)
                        Text(verbatim: recipientLabel)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .accessibilityHidden(true)
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 36)
                    .background(Color.primary.opacity(0.08), in: Capsule())
                }
                .disabled(isSending)
                .accessibilityLabel("Recipient")
                .accessibilityValue(recipientLabel)
                .accessibilityIdentifier("swarms.composer.recipient")

                HStack(alignment: .bottom, spacing: 4) {
                    TextField(
                        selectedRecipient == "all"
                            ? String(localized: "Broadcast to room…")
                            : String(localized: "Message @\(selectedRecipient)…"),
                        text: $draft,
                        axis: .vertical
                    )
                    .lineLimit(1...4)
                    .textFieldStyle(.plain)
                    .padding(.leading, 12)
                    .padding(.vertical, 8)
                    .disabled(isSending)
                    .accessibilityIdentifier("swarms.composer.input")

                    Button {
                        Task { await submit() }
                    } label: {
                        if isSending {
                            ProgressView()
                                .controlSize(.small)
                                .frame(width: 30, height: 30)
                        } else {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.title2)
                                .frame(width: 32, height: 32)
                        }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(canSend ? Color.accentColor : Color.secondary)
                    .disabled(!canSend)
                    .padding(.trailing, 4)
                    .padding(.bottom, 2)
                    .accessibilityLabel("Send message")
                    .accessibilityIdentifier("swarms.composer.send")
                }
                .frame(minHeight: 36)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(maxWidth: ChatTimelineMetrics.maximumContentWidth)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("swarms.composer")
        .onChange(of: recipients) { _, available in
            if selectedRecipient != "all", !available.contains(selectedRecipient) {
                selectedRecipient = "all"
            }
        }
        .task(id: sentNotice) {
            guard sentNotice != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            sentNotice = nil
        }
    }

    private var canSend: Bool {
        !isSending && !trimmedDraft.isEmpty
    }

    private func submit() async {
        let message = trimmedDraft
        guard !isSending, !message.isEmpty else { return }
        let targetWire = wireRecipient
        let targetLabel = recipientLabel
        isSending = true
        sendError = nil
        sentNotice = nil
        defer { isSending = false }
        do {
            try await send(targetWire, message)
            draft = ""
            sentNotice = String(localized: "Sent to \(targetLabel)")
        } catch {
            sendError = (error as? SwarmRoomsError)?.errorDescription
                ?? String(localized: "Could not send the message.")
        }
    }
}
