import SwiftUI

/// A live room's posts as a list, newest first: the newest posts the tail read and the live ones merged in. The
/// interactive terminal board is one tap away.
struct SwarmNativeBoardView: View {
    let store: SwarmHiveStore
    let openTerminal: () -> Void
    /// Whether the tab is on screen: the board reads its room only while it is.
    let isActive: Bool

    private static let refreshEvery: Duration = .seconds(4)

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                Button("Open in terminal", systemImage: "terminal", action: openTerminal)
                    .buttonStyle(.bordered)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("swarms.board.openTerminal")
                content
            }
            .padding(16)
        }
        .refreshable { await store.refreshBoard() }
        .accessibilityIdentifier("swarms.board")
        .task(id: isActive) { if isActive { await keepFresh() } }
    }

    @ViewBuilder
    private var content: some View {
        if store.board.isEmpty {
            if let error = store.postsError {
                Text(verbatim: error).foregroundStyle(.errorInk)
            } else if store.hasLoadedPosts {
                ContentUnavailableView(
                    "No Posts Yet", systemImage: "bubble.left.and.bubble.right",
                    description: Text("Posts members send in this room appear here."))
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 120)
            }
        } else {
            ForEach(store.board.posts.reversed()) { post in
                SwarmBoardPostRow(post: post)
            }
        }
    }

    private func keepFresh() async {
        while !Task.isCancelled {
            await store.refreshBoard()
            try? await Task.sleep(for: Self.refreshEvery)
        }
    }
}

private struct SwarmBoardPostRow: View {
    let post: SwarmPost

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(verbatim: post.author).font(.subheadline.weight(.semibold)).lineLimit(1)
                if let recipients = post.recipients {
                    Image(systemName: "arrow.right").font(.caption2).foregroundStyle(.secondary).accessibilityHidden(true)
                    Text(verbatim: recipients).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Text(verbatim: post.text)
                .font(.callout)
                .lineLimit(8)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("swarms.board.post.\(identifier)")
    }

    private var identifier: String {
        switch post.id {
        case .stream(let id): id
        case .seq(let seq): String(seq)
        }
    }
}
