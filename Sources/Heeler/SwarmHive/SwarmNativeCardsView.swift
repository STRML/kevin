import SwiftUI

/// A room's members as cards, one each: name and state, seat and model, the task it is on and the last post it sent.
/// Tapping one opens the member, as a hexagon in the hive does.
struct SwarmNativeCardsView: View {
    let store: SwarmHiveStore
    let showTerminalBoard: () -> Void
    /// Whether the tab is on screen: the cards read their room only while it is.
    var isActive = true
    @State private var selected: SwarmHiveBee?

    private static let activityDebounce: Duration = .milliseconds(300)

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                content
            }
            .padding(16)
        }
        .refreshable { await refresh() }
        .accessibilityIdentifier("swarms.cards")
        .task(id: isActive) {
            guard isActive else { return }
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
        let store = self.store
        let signal = RosterWakeSignal()
        async let posts: Void = store.watchPosts {
            signal.signal()
        }
        async let roster: Void = Self.keepRosterFresh(store: store, signal: signal)
        _ = await (posts, roster)
    }

    @MainActor
    private static func keepRosterFresh(store: SwarmHiveStore, signal: RosterWakeSignal) async {
        var interval = SwarmHiveStore.rosterMinInterval
        while !Task.isCancelled {
            let changed = await store.refreshRoster()
            signal.resetPending()
            guard !Task.isCancelled else { return }
            interval = SwarmHiveStore.nextRosterInterval(after: interval, changed: changed)
            let wokeByActivity = await signal.sleep(for: interval)
            guard !Task.isCancelled else { return }
            if wokeByActivity {
                interval = SwarmHiveStore.rosterMinInterval
                try? await Task.sleep(for: Self.activityDebounce)
                signal.resetPending()
            }
        }
    }
}

@MainActor
private final class RosterWakeSignal {
    private var pending = false
    private var generation: UInt64 = 0
    private var waiter: CheckedContinuation<Bool, Never>?
    private var timerTask: Task<Void, Never>?

    func signal() {
        if let waiter {
            self.waiter = nil
            timerTask?.cancel()
            timerTask = nil
            waiter.resume(returning: true)
        } else {
            pending = true
        }
    }

    func resetPending() {
        pending = false
    }

    func sleep(for duration: Duration) async -> Bool {
        if pending {
            pending = false
            return true
        }
        generation &+= 1
        let currentGen = generation
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                    return
                }
                self.waiter = continuation
                self.timerTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: duration)
                    self?.finish(generation: currentGen, wokeByActivity: false)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.finish(generation: currentGen, wokeByActivity: false)
            }
        }
    }

    private func finish(generation expected: UInt64, wokeByActivity: Bool) {
        guard generation == expected, let waiter else { return }
        self.waiter = nil
        timerTask?.cancel()
        timerTask = nil
        waiter.resume(returning: wokeByActivity)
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
