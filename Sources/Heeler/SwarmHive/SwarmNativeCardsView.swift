import SwiftUI

/// A room's members as cards, one each: name and state, seat and model, the task it is on and the last post it sent.
/// Tapping one opens the member, as a hexagon in the hive does.
struct SwarmNativeCardsView: View {
    @Environment(\.scenePhase) private var scenePhase
    let store: SwarmHiveStore
    let showTerminalBoard: () -> Void
    /// Whether the tab is on screen: the cards read their room only while it is.
    var isActive = true
    @State private var selected: SwarmHiveBee?

    private static let refreshEvery: Duration = .seconds(4)

    private var shouldRefresh: Bool { isActive && scenePhase == .active }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                content
            }
            .padding(16)
        }
        .refreshable { await refresh() }
        .accessibilityIdentifier("swarms.cards")
        .task(id: shouldRefresh) {
            guard shouldRefresh else { return }
            await keepFresh()
        }
        .sheet(item: $selected) { bee in
            NavigationStack {
                SwarmBeeDetailView(
                    store: store,
                    bee: bee,
                    openBoard: {
                        selected = nil
                        showTerminalBoard()
                    }
                )
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { selected = nil }
                        }
                    }
            }
            .presentationDetents([.large, .medium])
        }
    }

    @ViewBuilder
    private var content: some View {
        if let hive = store.hive {
            let cards = SwarmCards(hive: hive, posts: store.latestPosts).cards
            if cards.isEmpty {
                ContentUnavailableView("No Members", systemImage: "person.3")
            }
            ForEach(cards) { card in
                SwarmCardRow(card: card) { selected = card.bee }
            }
        } else if let error = store.error {
            VStack(alignment: .leading, spacing: 12) {
                Text(verbatim: error).foregroundStyle(.errorInk)
                Button("Show the terminal board", action: showTerminalBoard)
                    .buttonStyle(.bordered)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("swarms.cards.terminal")
            }
        } else {
            ProgressView().frame(maxWidth: .infinity, minHeight: 120)
        }
    }

    private func refresh() async {
        async let members: Void = store.refresh()
        async let posts: Void = store.refreshPosts()
        _ = await (members, posts)
    }

    private func keepFresh() async {
        while !Task.isCancelled {
            await refresh()
            try? await Task.sleep(for: Self.refreshEvery)
        }
    }
}

private struct SwarmCardRow: View {
    let card: SwarmCard
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    if card.isQueen { Image(systemName: "crown.fill").font(.caption).foregroundStyle(.yellow) }
                    Text(verbatim: card.member.id).font(.headline).lineLimit(1)
                    Spacer(minLength: 8)
                    Text(card.status.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(card.status.tint)
                }
                if let detail { Text(verbatim: detail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                if let task = card.task { Text(verbatim: task).font(.subheadline).lineLimit(2) }
                if let post = card.lastPost {
                    Text(post.plainBody)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(card.status.tint.opacity(card.status.isDim ? 0.06 : 0.12), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(card.status.tint.opacity(0.5), lineWidth: card.isQueen ? 2 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("swarms.cards.member.\(card.member.id)")
    }

    private var detail: String? {
        let parts = [card.member.role, card.member.model, card.member.harness].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
