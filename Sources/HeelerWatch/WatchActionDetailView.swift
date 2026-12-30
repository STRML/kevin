import SwiftUI

struct WatchActionDetailView: View {
    let store: WatchAppStore
    let agentID: WatchAgentID

    @State private var replyText = ""
    @State private var autoEnrichAttempts = 0
    @State private var autoEnrichAgentID: WatchAgentID?

    private struct EnrichKey: Equatable {
        let agentID: WatchAgentID
        let promptState: WatchPromptState?
        let isReachable: Bool
    }

    private var enrichKey: EnrichKey {
        EnrichKey(agentID: agentID, promptState: item?.promptState, isReachable: store.isPhoneReachable)
    }

    private var item: WatchActionItem? {
        store.actionItem(for: agentID)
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

                    if let item {
                        itemContent(item)
                    } else {
                        clearedState
                    }
                }
                .padding(.horizontal, 4)
                .padding(.bottom, 8)
            }
            .navigationTitle(item?.kind.displayTitle ?? String(localized: "Triage"))
            .navigationBarTitleDisplayMode(.inline)
            .task(id: enrichKey) {
                if autoEnrichAgentID != agentID {
                    autoEnrichAgentID = agentID
                    autoEnrichAttempts = 0
                }
                guard store.isPhoneReachable, let item, shouldAutoEnrich(item),
                    autoEnrichAttempts < 2
                else { return }
                autoEnrichAttempts += 1
                await store.refresh(enrichAgentID: item.id)
            }
            .onChange(of: store.isPhoneReachable) { wasReachable, isReachable in
                if !wasReachable && isReachable {
                    autoEnrichAttempts = 0
                }
            }
        }
    }

    private func shouldAutoEnrich(_ item: WatchActionItem) -> Bool {
        guard item.kind == .blocked else { return false }
        switch item.promptState {
        case .loading, .unavailable: return true
        case .choices, .needsTerminal: return false
        }
    }

    private var clearedState: some View {
        VStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .font(.title3)
                .foregroundStyle(WatchAgentStatus.done.mochaInk)
                .accessibilityHidden(true)
            Text("Handled")
                .font(.headline)
            Text("This item is no longer waiting.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private func itemContent(_ item: WatchActionItem) -> some View {
        let status = item.kind.agentStatus

        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Circle()
                    .fill(status.mochaInk)
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                Text(item.displayTitle)
                    .font(.headline)
                    .lineLimit(3)
            }

            Text(locationCaption(item))
                .font(.caption2)
                .foregroundStyle(.secondary)

            HStack(spacing: 6) {
                Text(item.harnessLabel)
                Text("·")
                Text(item.waitingSince, style: .relative)
                    .monospacedDigit()
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }

        if isUncertain {
            uncertainWarning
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

        switch item.kind {
        case .blocked:
            blockedSection(item)
        case .done:
            doneSection(item)
        case .error:
            errorSection(item)
        }
    }

    private var uncertainWarning: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label {
                Text("Outcome unknown - check on iPhone")
                    .font(.caption2.weight(.medium))
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption2)
            }
            .foregroundStyle(WatchAgentStatus.working.mochaInk)

            Button {
                Task { await store.refresh(enrichAgentID: agentID) }
            } label: {
                Label("Refresh Status", systemImage: "arrow.clockwise")
                    .font(.caption2)
            }
            .buttonStyle(.bordered)
            .disabled(!store.isPhoneReachable || store.isSyncing)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WatchAgentStatus.working.mochaTint.opacity(0.16), in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder
    private func blockedSection(_ item: WatchActionItem) -> some View {
        switch item.promptState {
        case .loading:
            VStack(spacing: 6) {
                ProgressView()
                Text("Loading prompt...")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Button {
                    Task { await store.refresh(enrichAgentID: item.id) }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                        .font(.caption2)
                }
                .buttonStyle(.bordered)
                .disabled(!store.isPhoneReachable || store.isSyncing)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)

        case .choices(let title, let summary, let detailExcerpt, let detailTruncated, let choices, let fingerprint):
            VStack(alignment: .leading, spacing: 8) {
                Text(title)
                    .font(.footnote.weight(.semibold))

                if let summary, !summary.isEmpty {
                    Text(summary)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                if let detailExcerpt, !detailExcerpt.isEmpty {
                    ScrollView {
                        Text(detailExcerpt)
                            .font(.system(.caption2, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 110)
                    .padding(6)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                }

                if detailTruncated {
                    Label {
                        Text("Truncated - open on iPhone for full command")
                            .font(.caption2.weight(.semibold))
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2)
                    }
                    .foregroundStyle(WatchAgentStatus.working.mochaInk)
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(WatchAgentStatus.working.mochaTint.opacity(0.16), in: RoundedRectangle(cornerRadius: 8))
                }

                VStack(spacing: 6) {
                    ForEach(choices) { choice in
                        choiceButton(choice, for: item, fingerprint: fingerprint)
                    }
                }
            }

        case .needsTerminal(let reason):
            needsTerminalCard(reason: reason)

        case .unavailable(let reason):
            VStack(alignment: .leading, spacing: 6) {
                if !reason.isEmpty {
                    Text(reason)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Button {
                    Task { await store.refresh(enrichAgentID: item.id) }
                } label: {
                    Label("Refresh Prompt", systemImage: "arrow.clockwise")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .disabled(!store.isPhoneReachable || store.isSyncing)
            }
        }
    }

    @ViewBuilder
    private func choiceButton(
        _ choice: WatchActionChoice,
        for item: WatchActionItem,
        fingerprint: WatchDialogFingerprint
    ) -> some View {
        let labelText = choice.compactLabel.isEmpty ? choice.label : choice.compactLabel
        if choice.isDestructive {
            Button(role: .destructive) {
                Task { await store.performChoice(choice, for: item, fingerprint: fingerprint) }
            } label: {
                Text(labelText)
                    .font(.caption.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(WatchAgentStatus.blocked.mochaInk)
            .foregroundStyle(.black)
            .disabled(controlsDisabled)
            .accessibilityLabel(choice.label)
        } else if choice.isPrimary {
            Button {
                Task { await store.performChoice(choice, for: item, fingerprint: fingerprint) }
            } label: {
                Text(labelText)
                    .font(.caption.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(WatchAgentStatus.done.mochaInk)
            .foregroundStyle(.black)
            .disabled(controlsDisabled)
            .accessibilityLabel(choice.label)
        } else {
            Button {
                Task { await store.performChoice(choice, for: item, fingerprint: fingerprint) }
            } label: {
                Text(labelText)
                    .font(.caption.weight(.medium))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(controlsDisabled)
            .accessibilityLabel(choice.label)
        }
    }

    @ViewBuilder
    private func doneSection(_ item: WatchActionItem) -> some View {
        if !item.summaryText.isEmpty {
            Text(item.summaryText)
                .font(.caption2)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        }

        Button {
            Task { await store.dismissActionItem(item) }
        } label: {
            Label("Dismiss", systemImage: "checkmark")
                .font(.caption.weight(.semibold))
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .disabled(controlsDisabled)

        if item.canSendPrompt {
            replyComposer(for: item)
        }
    }

    @ViewBuilder
    private func errorSection(_ item: WatchActionItem) -> some View {
        if !item.summaryText.isEmpty {
            Text(item.summaryText)
                .font(.caption2)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(WatchAgentStatus.error.mochaTint.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
        }

        if case .needsTerminal(let reason) = item.promptState {
            needsTerminalCard(reason: reason)
        }

        Button {
            Task { await store.dismissActionItem(item) }
        } label: {
            Label("Dismiss", systemImage: "checkmark")
                .font(.caption.weight(.semibold))
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .disabled(controlsDisabled)

        if item.canSendPrompt {
            replyComposer(for: item)
        }
    }

    private func needsTerminalCard(reason: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if !reason.isEmpty {
                Text(reason)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Label {
                Text("Open Kevin on iPhone")
                    .font(.caption.weight(.medium))
            } icon: {
                Image(systemName: "iphone")
                    .font(.caption)
            }
            .foregroundStyle(.primary)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }

    private func replyComposer(for item: WatchActionItem) -> some View {
        let canSend = !controlsDisabled && !replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(alignment: .leading, spacing: 6) {
            TextField("Reply", text: $replyText)
                .font(.caption)
                .disabled(controlsDisabled)
                .accessibilityLabel("Reply")

            Button {
                let text = replyText
                Task {
                    if await store.sendPrompt(text, to: item.id, sessionToken: item.sessionToken) {
                        replyText = ""
                    }
                }
            } label: {
                Label("Send Reply", systemImage: "paperplane.fill")
                    .font(.caption.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!canSend)
        }
        .padding(.top, 2)
    }

    private func locationCaption(_ item: WatchActionItem) -> String {
        if let workspace = item.workspaceSubtitle, !workspace.isEmpty {
            return "\(item.hostName) · \(workspace)"
        }
        return item.hostName
    }
}
