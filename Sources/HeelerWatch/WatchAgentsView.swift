import SwiftUI

struct WatchAgentsView: View {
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

                if store.sortedAgents.isEmpty {
                    Section {
                        VStack(spacing: 8) {
                            Text("No agents")
                                .font(.headline)
                            Button {
                                Task { await store.refresh(enrichAgentID: nil) }
                            } label: {
                                Label("Refresh", systemImage: "arrow.clockwise")
                                    .font(.caption)
                            }
                            .buttonStyle(.bordered)
                            .disabled(!store.isPhoneReachable || store.isSyncing)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .listRowBackground(Color.clear)
                    }
                } else {
                    Section {
                        ForEach(store.sortedAgents) { agent in
                            NavigationLink {
                                WatchAgentDetailView(store: store, agentID: agent.id)
                            } label: {
                                agentRow(agent)
                            }
                        }
                    }
                }
            }
            .refreshable {
                await store.refresh(enrichAgentID: nil)
            }
            .navigationTitle("Agents")
        }
    }

    private func agentRow(_ agent: WatchAgentSummary) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .center, spacing: 6) {
                Circle()
                    .fill(agent.status.mochaInk)
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)

                Text(agent.displayTitle)
                    .font(.footnote.weight(.semibold))
                    .lineLimit(2)

                Spacer(minLength: 2)

                if agent.isPinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Pinned")
                }

                if agent.isUnread {
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 6, height: 6)
                        .accessibilityLabel("Unread")
                }
            }

            Text(locationCaption(agent))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private func locationCaption(_ agent: WatchAgentSummary) -> String {
        if let workspace = agent.workspaceSubtitle, !workspace.isEmpty {
            return "\(agent.hostName) · \(workspace)"
        }
        return agent.hostName
    }
}

extension WatchAgentStatus {
    var displayTitle: String {
        switch self {
        case .blocked: String(localized: "Blocked")
        case .error: String(localized: "Error")
        case .working: String(localized: "Working")
        case .done: String(localized: "Done")
        case .idle: String(localized: "Idle")
        case .unknown: String(localized: "Unknown")
        }
    }
}
