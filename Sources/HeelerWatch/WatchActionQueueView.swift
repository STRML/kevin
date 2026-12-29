import SwiftUI

struct WatchActionQueueView: View {
    let store: WatchAppStore

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            List {
                if let banner = store.statusBanner {
                    Section {
                        WatchBannerView(banner: banner) {
                            store.dismissBanner()
                        }
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                    }
                }

                if !store.isPhoneReachable || store.isStale(at: context.date) || store.isSyncing {
                    Section {
                        WatchConnectionStatusPill(store: store)
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    }
                }

                if store.actionItems.isEmpty {
                    Section {
                        emptyState
                            .listRowBackground(Color.clear)
                    }
                } else {
                    Section {
                        ForEach(store.actionItems) { item in
                            NavigationLink {
                                WatchActionDetailView(store: store, agentID: item.id)
                            } label: {
                                actionRow(item)
                            }
                        }
                    }
                }
            }
            .refreshable {
                await store.refresh(enrichAgentID: nil)
            }
            .navigationTitle("Needs You")
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .font(.title2)
                .foregroundStyle(WatchAgentStatus.done.mochaInk)
                .accessibilityHidden(true)

            Text("All clear")
                .font(.headline)

            Text(activeCountLabel)
                .font(.caption2)
                .foregroundStyle(.secondary)

            Button {
                Task { await store.refresh(enrichAgentID: nil) }
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
                    .font(.caption)
            }
            .buttonStyle(.bordered)
            .disabled(!store.isPhoneReachable || store.isSyncing)
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }

    private var activeCountLabel: String {
        let working = store.snapshot?.counts.working ?? 0
        if working == 1 {
            return String(localized: "1 agent working")
        }
        return String(localized: "\(working) agents working")
    }

    private func actionRow(_ item: WatchActionItem) -> some View {
        let status = item.kind.agentStatus
        return VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .center, spacing: 6) {
                Circle()
                    .fill(status.mochaInk)
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                Text(item.displayTitle)
                    .font(.footnote.weight(.semibold))
                    .lineLimit(2)
            }

            HStack(spacing: 4) {
                Text(locationCaption(item))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(item.waitingSince, style: .relative)
                    .monospacedDigit()
            }
            .font(.caption2)
            .foregroundStyle(.secondary)

            if !item.summaryText.isEmpty {
                Text(item.summaryText)
                    .font(.caption2)
                    .foregroundStyle(.primary.opacity(0.88))
                    .lineLimit(2)
            }

            if store.isUncertain(item.id) {
                Text("Outcome unknown - check on iPhone")
                    .font(.caption2)
                    .foregroundStyle(WatchAgentStatus.working.mochaInk)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private func locationCaption(_ item: WatchActionItem) -> String {
        if let workspace = item.workspaceSubtitle, !workspace.isEmpty {
            return "\(item.hostName) · \(workspace)"
        }
        return item.hostName
    }
}

extension WatchActionKind {
    var agentStatus: WatchAgentStatus {
        switch self {
        case .blocked: .blocked
        case .error: .error
        case .done: .done
        }
    }

    var displayTitle: String {
        switch self {
        case .blocked: String(localized: "Blocked")
        case .error: String(localized: "Error")
        case .done: String(localized: "Done")
        }
    }
}
