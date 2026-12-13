import SwiftUI

/// The in-app Agent Notification banner (#77): a rich top overlay modeled after
/// the Action Queue mini-card, showing the Agent's avatar, session name, workspace,
/// live prompt/question, and inline Allow/Deny choices directly from the banner.
struct AgentNotificationBannerView: View {
    let banner: AgentNotificationBanner
    var agent: ConsoleAgent? = nil
    var actionQueue: ActionQueueStore? = nil
    var onDismiss: () -> Void = {}
    var onPauseAutoDismiss: () -> Void = {}
    var onResumeAutoDismiss: (Duration?) -> Void = { _ in }
    let onTap: () -> Void
    @State private var dragOffset: CGFloat = 0
    @State private var didExtendForChoices = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.themeColors) private var themeColors

    private var queueItem: ActionQueueItem? {
        actionQueue?.item(for: banner.target.agentID)
    }

    private var isProcessing: Bool {
        queueItem?.isProcessing == true
    }

    private var resolvedStatus: AgentStatus {
        agent?.agent.status ?? queueItem?.agent.agent.status ?? statusFromAlert
    }

    private var statusFromAlert: AgentStatus {
        let lowered = banner.alert.body.lowercased()
        if lowered.contains("error") { return .error }
        if lowered.contains("done") { return .done }
        return .blocked
    }

    private var resolvedKind: String {
        agent?.agent.kind ?? queueItem?.agent.agent.kind ?? ""
    }

    private var sessionTitle: String {
        if let queueItem, !queueItem.displayTitle.isEmpty {
            return queueItem.displayTitle
        }
        if let agent {
            return AgentTerminalView.displayTitle(for: agent)
        }
        return banner.alert.title
    }

    private var workspaceSubtitle: String? {
        let raw = queueItem?.workspaceSubtitle
            ?? agent?.workspaceContext
            ?? agent?.repoName
            ?? agent?.workspaceLabel
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
            !trimmed.isEmpty,
            trimmed.caseInsensitiveCompare(sessionTitle) != .orderedSame
        else { return nil }
        return trimmed
    }

    private var accentInk: Color {
        if isProcessing { return Color(uiColor: .tertiaryLabel) }
        switch resolvedStatus {
        case .blocked, .error:
            return Color(uiColor: AgentStatusPalette.redInk)
        case .done:
            return Color(uiColor: AgentStatusPalette.greenInk)
        default:
            return Color.accentColor
        }
    }

    private var accentWash: Color {
        if isProcessing { return Color(uiColor: .tertiaryLabel) }
        switch resolvedStatus {
        case .blocked, .error:
            return Color(uiColor: AgentStatusPalette.red)
        case .done:
            return Color(uiColor: AgentStatusPalette.green)
        default:
            return Color.accentColor
        }
    }

    private var promptTitle: String? {
        guard let title = queueItem?.promptTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
            !title.isEmpty
        else { return nil }
        return title
    }

    private var detailText: String {
        if let queueItem {
            if queueItem.isBlocked {
                switch queueItem.prompt.state {
                case .dialog, .generic:
                    return queueItem.summaryText
                case .loading, .idle:
                    return banner.alert.body
                case .needsTerminal, .failed:
                    return queueItem.fallbackSummary ?? banner.alert.body
                }
            }
            if let fallback = queueItem.fallbackSummary, !fallback.isEmpty {
                return fallback
            }
        }
        return banner.alert.body
    }

    private var isMonospacedDetail: Bool {
        queueItem?.isMonospacedDetail == true
    }

    private var inlineChoices: [ActionQueueChoice] {
        guard let queueItem, queueItem.isBlocked else { return [] }
        return queueItem.primaryInlineChoices
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Button(action: onTap) {
                    HStack(alignment: .top, spacing: 10) {
                        if !resolvedKind.isEmpty {
                            AgentStatusAvatar(
                                mark: AgentKindMark(kind: resolvedKind),
                                status: resolvedStatus,
                                diameter: 30)
                                .padding(.top, 1)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(verbatim: sessionTitle)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                if let workspaceSubtitle {
                                    Text(verbatim: workspaceSubtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            if let promptTitle, promptTitle != detailText {
                                Text(verbatim: promptTitle)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.primary.opacity(0.9))
                                    .lineLimit(1)
                            }
                            if queueItem?.prompt.state == .loading {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.mini)
                                    Text("Checking prompt...")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            } else {
                                Text(verbatim: detailText)
                                    .font(isMonospacedDetail ? .caption.monospaced() : .footnote)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .frame(width: 24, height: 24)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")
                .accessibilityIdentifier("console.agentNotificationBanner.dismiss")
            }

            if let queueItem, queueItem.isBlocked {
                blockedActionRow(for: queueItem)
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 10)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(accentInk)
                .frame(width: 3)
                .padding(.vertical, 10)
                .padding(.leading, 4)
                .accessibilityHidden(true)
        }
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(accentWash.opacity(0.26), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
        .frame(maxWidth: 520)
        .padding(.horizontal)
        .offset(y: min(0, dragOffset))
        .gesture(
            DragGesture(minimumDistance: 8)
                .onChanged { value in
                    dragOffset = min(0, value.translation.height)
                }
                .onEnded { value in
                    if value.translation.height < -24 || value.predictedEndTranslation.height < -48 {
                        onDismiss()
                    } else {
                        withAnimation(reduceMotion ? nil : .snappy) {
                            dragOffset = 0
                        }
                    }
                }
        )
        .task(id: banner.target.agentID) {
            didExtendForChoices = false
            guard let actionQueue, queueItem?.isBlocked == true else { return }
            await actionQueue.enrich(agentID: banner.target.agentID, force: false)
        }
        .onChange(of: inlineChoices.isEmpty) { _, isEmpty in
            if !isEmpty, !didExtendForChoices, !isProcessing {
                didExtendForChoices = true
                onResumeAutoDismiss(.seconds(10))
            }
        }
        .onChange(of: isProcessing) { _, processing in
            if processing {
                onDismiss()
            }
        }
        .onChange(of: queueItem?.isBlocked) { wasBlocked, isBlocked in
            if wasBlocked == true, isBlocked != true {
                onDismiss()
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("console.agentNotificationBanner")
    }

    private var actionRowLeadingInset: CGFloat {
        (resolvedKind.isEmpty || horizontalSizeClass == .compact) ? 0 : 40
    }

    @ViewBuilder
    private func blockedActionRow(for item: ActionQueueItem) -> some View {
        switch item.execution {
        case .sending, .sent:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                Text(verbatim: item.execution.processingStatusText ?? String(localized: "Sending..."))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.leading, actionRowLeadingInset)
        case .idle, .failed:
            if !inlineChoices.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(inlineChoices) { choice in
                            Button {
                                performInlineChoice(choice, for: item.id)
                            } label: {
                                Text(verbatim: choice.compactLabel)
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                    .foregroundStyle(choiceForeground(choice))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(choiceBackground(choice), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("console.agentNotificationBanner.choice.\(choice.id)")
                        }
                    }
                }
                .padding(.leading, actionRowLeadingInset)
            }
            if case .failed(let message) = item.execution {
                Text(verbatim: message)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .padding(.leading, actionRowLeadingInset)
            }
        }
    }

    private func performInlineChoice(_ choice: ActionQueueChoice, for agentID: ConsoleAgent.ID) {
        guard let actionQueue else { return }
        onDismiss()
        Task { @MainActor in
            _ = await actionQueue.performChoice(choice, for: agentID)
        }
    }

    private func choiceForeground(_ choice: ActionQueueChoice) -> Color {
        if choice.isPrimary { return .white }
        if choice.isDestructive { return Color(uiColor: AgentStatusPalette.redInk) }
        return .primary
    }

    private func choiceBackground(_ choice: ActionQueueChoice) -> Color {
        if choice.isPrimary { return Color.accentColor }
        if choice.isDestructive { return Color(uiColor: AgentStatusPalette.red).opacity(0.16) }
        return ThemeVeil.control
    }
}

#Preview {
    AgentNotificationBannerView(
        banner: AgentNotificationBanner(
            target: AgentNotificationTarget(hostID: UUID(), paneID: "wV:p1"),
            alert: AgentNotificationAlert(
                title: "heeler · claude",
                body: "Blocked — waiting for input"))
    ) {}
}
