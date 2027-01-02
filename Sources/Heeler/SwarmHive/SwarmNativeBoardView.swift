import SwiftUI

/// A CLI room's unified native Markdown board (live or archived): capsule filter
/// chips over loaded posts, compact inset-grouped rows powered by the recycled
/// `ChatSwarmListView`, a pushed Markdown post detail reader with citation jumps,
/// bounded older-post expansion (100 to 500), and a room-level broadcast / `@member`
/// composer for live rooms.
struct SwarmNativeBoardView: View {
    let store: SwarmHiveStore
    /// Whether the tab is on screen: the board reads its room only while it is.
    let isActive: Bool
    /// Optional hook when embedded in `SwarmsTabView`'s `NavigationStack`; when nil,
    /// the board presents the post detail reader in its own sheet.
    var onOpenPost: ((SwarmPostID) -> Void)? = nil
    /// Optional callback notifying the host container when the board is viewing a pushed detail.
    var onOpenTerminal: (() -> Void)? = nil

    @State private var boardModel = SwarmBoardListModel()
    @State private var selectedFilter: SwarmPostFilter = .all
    @State private var highlightedID: SwarmPostID?
    @State private var scrollRequest: ChatSwarmScrollRequest<SwarmPostID>?
    @State private var scrollNonce = 0
    @State private var sheetPostID: SwarmPostID?

    private var scopeID: String {
        switch store.source {
        case .live(let room): "live:\(room)"
        case .archived(let archiveID): "archived:\(archiveID)"
        }
    }

    private var filterOptions: [SwarmPostFilter.Option] {
        let memberOrder = (store.hive?.bees ?? []).map(\.id)
        return SwarmPostFilter.options(
            posts: store.board.posts,
            memberOrder: memberOrder,
            includesCountsOnLoaded: true)
    }

    private var filteredPosts: [SwarmPost] {
        guard selectedFilter != .all else { return store.board.posts }
        return store.board.posts.filter { selectedFilter.matches($0) }
    }

    private var statusSummary: SwarmHeaderStatusSummary {
        let bees = store.hive?.bees ?? []
        return SwarmHeaderStatusSummary(
            activeCount: bees.count { $0.status == .working },
            waitingCount: bees.count { $0.status == .waiting },
            postCount: store.board.posts.count,
            isOffline: false,
            isArchived: store.isArchived,
            hasSystemAlerts: bees.contains { $0.status == .blocked },
            dotStatuses: bees.filter { $0.status != .gone }.map { bee in
                switch bee.status {
                case .working: .working
                case .blocked: .error
                case .waiting: .waiting
                case .gone, .retired: .killed
                }
            })
    }

    var body: some View {
        let options = filterOptions
        let hasFilters = !options.isEmpty
        VStack(spacing: 0) {
            VStack(spacing: 6) {
                SwarmHeaderStatusBarView(summary: statusSummary)
                    .padding(.horizontal, 16)
                    .padding(.top, 2)
                    .padding(.bottom, hasFilters ? 2 : 6)
                    .frame(maxWidth: ChatTimelineMetrics.maximumContentWidth)
                    .frame(maxWidth: .infinity)

                if hasFilters {
                    SwarmPostFilterBar(
                        options: options,
                        selection: selectedFilter,
                        loadedOnlyCaption: store.mayHaveMoreOlderPosts
                            ? String(localized: "Loaded \(store.board.posts.count)")
                            : nil,
                        onSelect: { selectedFilter = $0 })
                }

                if store.canLoadOlderPosts || store.isLoadingOlderPosts {
                    olderPostsBar
                }

                if let error = store.postsError, !store.board.isEmpty {
                    Label {
                        Text(verbatim: error)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle")
                            .accessibilityHidden(true)
                    }
                    .font(.caption)
                    .foregroundStyle(.errorInk)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 4)
                    .frame(maxWidth: ChatTimelineMetrics.maximumContentWidth, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("swarms.board.error")
                }
            }

            Divider()

            boardBody
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if store.canPost {
                SwarmRoomComposerBar(recipients: store.availableRecipients) { recipients, body in
                    try await store.sendMessage(recipients: recipients, body: body)
                    await store.refreshBoard()
                }
            }
        }
        .accessibilityIdentifier("swarms.board")
        .task(id: isActive) {
            guard isActive else { return }
            await keepFresh()
        }
        .task(id: highlightedID) {
            guard let id = highlightedID else { return }
            try? await Task.sleep(for: .seconds(1.6))
            guard !Task.isCancelled else { return }
            if highlightedID == id { highlightedID = nil }
        }
        .sheet(item: $sheetPostID) { postID in
            NavigationStack {
                SwarmPostDetailReader(
                    scopeID: scopeID,
                    posts: filteredPosts.contains(where: { $0.id == postID }) ? filteredPosts : store.board.posts,
                    allKnownIDs: store.board.knownIDs,
                    boardModel: boardModel,
                    initialID: postID,
                    defaultChannel: nil,
                    accessibilityPrefix: "swarms.board.post.detail"
                )
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { sheetPostID = nil }
                    }
                }
            }
            .presentationDetents([.large, .fraction(0.75)])
        }
    }

    private var olderPostsBar: some View {
        Button {
            Task {
                let anchor = filteredPosts.first?.id
                let added = await store.loadOlderPosts()
                if added > 0, let anchor {
                    scrollNonce &+= 1
                    scrollRequest = ChatSwarmScrollRequest(nonce: scrollNonce, target: anchor)
                    highlightedID = anchor
                }
            }
        } label: {
            HStack(spacing: 6) {
                if store.isLoadingOlderPosts {
                    ProgressView()
                        .controlSize(.small)
                    Text("Loading older posts…")
                } else {
                    Image(systemName: "arrow.up.circle")
                        .accessibilityHidden(true)
                    Text("Load older posts (up to \(min(store.tailLimit + SwarmHiveStore.tailExpansionStep, SwarmHiveStore.maxTailLimit)))")
                }
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: 32)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(store.isLoadingOlderPosts)
        .padding(.horizontal, 16)
        .padding(.bottom, 4)
        .frame(maxWidth: ChatTimelineMetrics.maximumContentWidth)
        .frame(maxWidth: .infinity)
        .accessibilityIdentifier("swarms.board.loadOlder")
    }

    @ViewBuilder
    private var boardBody: some View {
        if store.board.isEmpty {
            ScrollView {
                Group {
                    if let error = store.postsError {
                        VStack(spacing: 12) {
                            ContentUnavailableView(
                                "Couldn't Load Board",
                                systemImage: "exclamationmark.triangle",
                                description: Text(verbatim: error))
                            if let onOpenTerminal {
                                Button("Open in terminal", action: onOpenTerminal)
                                    .buttonStyle(.bordered)
                                    .accessibilityIdentifier("swarms.board.openTerminalFallback")
                            }
                        }
                    } else if store.hasLoadedPosts {
                        ContentUnavailableView(
                            store.isArchived ? "No Archived Posts" : "No Posts Yet",
                            systemImage: store.isArchived ? "archivebox" : "bubble.left.and.bubble.right",
                            description: Text(
                                store.isArchived
                                    ? "This archive contains no readable posts."
                                    : "Posts members send in this room appear here."))
                    } else {
                        ProgressView()
                            .frame(maxWidth: .infinity, minHeight: 160)
                    }
                }
                .padding(.vertical, 36)
            }
            .refreshable { await store.refreshBoard() }
        } else if filteredPosts.isEmpty {
            ScrollView {
                ContentUnavailableView {
                    Label("No Matching Posts", systemImage: "line.3.horizontal.decrease.circle")
                } description: {
                    Text("No loaded posts match the current filter.")
                } actions: {
                    Button("Show All Posts") {
                        selectedFilter = .all
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.vertical, 36)
            }
            .refreshable { await store.refreshBoard() }
        } else {
            let listState = boardModel.buildState(
                scopeID: scopeID,
                filter: selectedFilter,
                posts: filteredPosts,
                knownIDs: store.board.knownIDs,
                highlightedID: highlightedID,
                accessibilityPrefix: "swarms.board.post",
                defaultChannel: nil)

            ChatSwarmListView(
                state: listState,
                scrollRequest: scrollRequest,
                initialMeasuredHeights: boardModel.measuredHeights,
                onMeasure: { id, height in
                    boardModel.recordMeasuredHeight(height, for: id)
                },
                onForgetMeasurements: { kept in
                    boardModel.forgetMeasuredHeights(keeping: kept)
                },
                accessibilityIdentifier: "swarms.board.list"
            ) { item in
                SwarmPostDirectoryRow(
                    row: item.payload,
                    openDetail: { openPost(item.id) })
            }
        }
    }

    private func openPost(_ id: SwarmPostID) {
        if let onOpenPost {
            onOpenPost(id)
        } else {
            sheetPostID = id
        }
    }

    private func keepFresh() async {
        if store.isArchived {
            await store.refreshBoard()
            return
        }
        async let roster: Void = loadRosterIfNeeded()
        async let watch: Void = store.watchPosts()
        _ = await (roster, watch)
    }

    private func loadRosterIfNeeded() async {
        if store.hive == nil {
            await store.refresh()
        }
    }
}

extension SwarmPostID: Identifiable {
    var id: Self { self }
}
