import SwiftUI

struct WatchAgentDetailView: View {
    let store: WatchAppStore
    let agentID: WatchAgentID

    @State private var promptText = ""

    private var agent: WatchAgentSummary? {
        store.agent(for: agentID)
    }

    private var isBusy: Bool {
        store.isMutating(agentID)
    }

    private var isUncertain: Bool {
        store.isUncertain(agentID)
    }

    private var controlsDisabled: Bool {
        !store.isPhoneReachable || isBusy || isUncertain
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if let banner = store.statusBanner {
                        WatchBannerView(banner: banner) {
                            store.dismissBanner()
                        }
                    }

                    if !store.isPhoneReachable || store.isStale(at: context.date) {
                        WatchConnectionStatusPill(store: store)
                    }

                    if let agent {
                        agentContent(agent)
                    } else {
                        Text("Agent unavailable")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                    }
                }
                .padding(.horizontal, 4)
                .padding(.bottom, 8)
            }
            .navigationTitle(agent?.displayTitle ?? String(localized: "Agent"))
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    @ViewBuilder
    private func agentContent(_ agent: WatchAgentSummary) -> some View {
        statusCapsule(agent.status)

        VStack(alignment: .leading, spacing: 2) {
            Text(agent.displayTitle)
                .font(.headline)
                .lineLimit(3)

            Text(locationCaption(agent))
                .font(.caption2)
                .foregroundStyle(.secondary)

            Text(agent.harnessLabel)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }

        if let preview = agent.lastMessagePreview, !preview.isEmpty {
            Text(preview)
                .font(.caption2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        }

        if isUncertain {
            Label {
                Text("Outcome unknown - check on iPhone")
                    .font(.caption2.weight(.medium))
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption2)
            }
            .foregroundStyle(WatchAgentStatus.working.mochaInk)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(WatchAgentStatus.working.mochaTint.opacity(0.16), in: RoundedRectangle(cornerRadius: 10))
        }

        if isBusy {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                Text("Sending...")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }

        if agent.status == .blocked {
            NavigationLink {
                WatchActionDetailView(store: store, agentID: agent.id)
            } label: {
                Label("Open Triage", systemImage: "exclamationmark.bubble.fill")
                    .font(.caption.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(WatchAgentStatus.blocked.mochaInk)
            .foregroundStyle(.black)
        } else {
            if agent.status == .working && agent.canStop {
                Button(role: .destructive) {
                    Task { await store.stopAgent(agent) }
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(WatchAgentStatus.blocked.mochaInk)
                .foregroundStyle(.black)
                .disabled(controlsDisabled)
            }

            if agent.canSendPrompt {
                promptComposer(for: agent)
            }
        }
    }

    private func statusCapsule(_ status: WatchAgentStatus) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(status.mochaInk)
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Text(status.displayTitle)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(status.mochaInk)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(status.mochaTint.opacity(0.18), in: Capsule())
    }

    private func promptComposer(for agent: WatchAgentSummary) -> some View {
        let canSend = !controlsDisabled && !promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(alignment: .leading, spacing: 6) {
            TextField("Send Prompt", text: $promptText)
                .font(.caption)
                .disabled(controlsDisabled)
                .accessibilityLabel("Send Prompt")

            Button {
                let text = promptText
                Task {
                    if await store.sendPrompt(text, to: agent.id, sessionToken: agent.sessionToken) {
                        promptText = ""
                    }
                }
            } label: {
                Label("Send", systemImage: "paperplane.fill")
                    .font(.caption.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!canSend)
        }
        .padding(.top, 2)
    }

    private func locationCaption(_ agent: WatchAgentSummary) -> String {
        if let workspace = agent.workspaceSubtitle, !workspace.isEmpty {
            return "\(agent.hostName) · \(workspace)"
        }
        return agent.hostName
    }
}
