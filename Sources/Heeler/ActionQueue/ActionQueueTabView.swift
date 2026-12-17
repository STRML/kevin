import SwiftUI
import UIKit

/// Dedicated first-class Queue tab surfacing every agent that needs attention:
/// blocked permission/question prompts (oldest first), errors, and finished
/// unread turns, with verified inline answering, one-tap Chat/Terminal opening,
/// focused Triage stepper, and batch Mark Read.
struct ActionQueueTabView<TabMenu: View>: View {
    let store: ActionQueueStore
    let hostFilter: Set<Host.ID>
    let onOpenTriage: @MainActor () -> Void
    let onOpenAgent: @MainActor (ConsoleAgent.ID) -> Void
    let onOpenChat: @MainActor (ConsoleAgent.ID) -> Void
    let onOpenTerminal: @MainActor (ConsoleAgent.ID) -> Void
    let onDismiss: @MainActor (ConsoleAgent.ID) -> Void
    let onDismissAllRead: @MainActor () -> Void
    var onOpenCoordinator: (@MainActor () -> Void)? = nil
    var hidesTabBar = false
    private let showsTabMenu: Bool
    @ViewBuilder private let tabMenu: () -> TabMenu

    init(
        store: ActionQueueStore,
        hostFilter: Set<Host.ID>,
        onOpenTriage: @escaping @MainActor () -> Void,
        onOpenAgent: @escaping @MainActor (ConsoleAgent.ID) -> Void,
        onOpenChat: @escaping @MainActor (ConsoleAgent.ID) -> Void,
        onOpenTerminal: @escaping @MainActor (ConsoleAgent.ID) -> Void,
        onDismiss: @escaping @MainActor (ConsoleAgent.ID) -> Void,
        onDismissAllRead: @escaping @MainActor () -> Void,
        onOpenCoordinator: (@MainActor () -> Void)? = nil,
        showsTabMenu: Bool = true,
        hidesTabBar: Bool = false,
        @ViewBuilder tabMenu: @escaping () -> TabMenu
    ) {
        self.store = store
        self.hostFilter = hostFilter
        self.onOpenTriage = onOpenTriage
        self.onOpenAgent = onOpenAgent
        self.onOpenChat = onOpenChat
        self.onOpenTerminal = onOpenTerminal
        self.onDismiss = onDismiss
        self.onDismissAllRead = onDismissAllRead
        self.onOpenCoordinator = onOpenCoordinator
        self.hidesTabBar = hidesTabBar
        self.showsTabMenu = showsTabMenu
        self.tabMenu = tabMenu
    }

    @Environment(\.themeColors) private var themeColors

    var body: some View {
        let items = store.items(filteredByHostIDs: hostFilter)
        let groups = Dictionary(grouping: items, by: \.kind)
        let blockedIDs = groups[.blocked, default: []].map(\.id)
        NavigationStack {
            Group {
                if items.isEmpty {
                    allClearView
                } else {
                    queueList(groups)
                        .refreshable { await store.enrichVisible(ids: blockedIDs, force: true) }
                }
            }
            .background(themeColors.background.ignoresSafeArea())
            .navigationTitle(ConsoleTab.queue.title)
            .toolbar {
                if showsTabMenu {
                    ToolbarItem(placement: .topBarLeading) { tabMenu() }
                }
                if !blockedIDs.isEmpty {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            Task { @MainActor in
                                await store.enrichVisible(ids: blockedIDs, force: true)
                            }
                        } label: {
                            Label("Refresh", systemImage: "arrow.clockwise")
                        }
                        .accessibilityIdentifier("action-queue.tab.refresh")
                    }
                }
                if items.count > blockedIDs.count {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            onDismissAllRead()
                        } label: {
                            Label("Mark All Read", systemImage: "checkmark.circle")
                        }
                        .accessibilityIdentifier("action-queue.tab.mark-all-read")
                    }
                }
                if let onOpenCoordinator {
                    ToolbarItem(placement: .primaryAction) {
                        Button(action: onOpenCoordinator) {
                            Label("Coordinator", systemImage: "waveform.circle")
                        }
                        .accessibilityIdentifier("action-queue.tab.coordinator")
                    }
                }
                if !items.isEmpty {
                    ToolbarItem(placement: .primaryAction) {
                        Button(action: onOpenTriage) {
                            Label("Triage", systemImage: "rectangle.stack")
                        }
                        .accessibilityIdentifier("action-queue.tab.triage")
                    }
                }
            }
        }
        .toolbarVisibility(hidesTabBar ? .hidden : .automatic, for: .tabBar)
        .task(id: store.enrichmentIDs(for: blockedIDs)) {
            guard !blockedIDs.isEmpty else { return }
            await store.enrichVisible(ids: blockedIDs)
        }
        .accessibilityIdentifier("action-queue.tab")
    }

    private var allClearView: some View {
        ContentUnavailableView {
            Label {
                Text("All Clear")
            } icon: {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Color(uiColor: AgentStatusPalette.greenInk))
            }
        } description: {
            Text("Blocked prompts, errors, and finished unread turns appear here.")
        }
        .accessibilityIdentifier("action-queue.tab.all-clear")
    }

    private func queueList(_ groups: [ActionQueueKind: [ActionQueueItem]]) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                if let blockedItems = groups[.blocked] {
                    queueSection(
                        title: String(localized: "Waiting for Input"),
                        count: blockedItems.count,
                        accent: Color(uiColor: AgentStatusPalette.redInk),
                        sectionItems: blockedItems)
                }
                if let errorItems = groups[.error] {
                    queueSection(
                        title: String(localized: "Errors"),
                        count: errorItems.count,
                        accent: Color(uiColor: AgentStatusPalette.redInk),
                        sectionItems: errorItems)
                }
                if let doneItems = groups[.done] {
                    queueSection(
                        title: String(localized: "Ready to Review"),
                        count: doneItems.count,
                        accent: Color(uiColor: AgentStatusPalette.greenInk),
                        sectionItems: doneItems)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .readableColumn()
    }

    private func queueSection(
        title: String,
        count: Int,
        accent: Color,
        sectionItems: [ActionQueueItem]
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(accent)
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text(verbatim: title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(verbatim: "\(count)")
                    .font(.caption2.weight(.bold).monospacedDigit())
                    .foregroundStyle(accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(accent.opacity(0.14), in: Capsule())
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 2)

            VStack(spacing: 10) {
                ForEach(sectionItems) { item in
                    ActionQueueTabCard(
                        item: item,
                        onPerformChoice: { choice in
                            Task { @MainActor in
                                _ = await store.performChoice(choice, for: item.id)
                            }
                        },
                        onRefreshPrompt: {
                            Task { @MainActor in
                                await store.enrich(agentID: item.id, force: true)
                            }
                        },
                        onOpenAgent: { onOpenAgent(item.id) },
                        onOpenChat: { onOpenChat(item.id) },
                        onOpenTerminal: { onOpenTerminal(item.id) },
                        onDismiss: { onDismiss(item.id) }
                    )
                }
            }
        }
    }
}

extension ActionQueueTabView where TabMenu == EmptyView {
    init(
        store: ActionQueueStore,
        hostFilter: Set<Host.ID>,
        onOpenTriage: @escaping @MainActor () -> Void,
        onOpenAgent: @escaping @MainActor (ConsoleAgent.ID) -> Void,
        onOpenChat: @escaping @MainActor (ConsoleAgent.ID) -> Void,
        onOpenTerminal: @escaping @MainActor (ConsoleAgent.ID) -> Void,
        onDismiss: @escaping @MainActor (ConsoleAgent.ID) -> Void,
        onDismissAllRead: @escaping @MainActor () -> Void,
        hidesTabBar: Bool = false
    ) {
        self.init(
            store: store,
            hostFilter: hostFilter,
            onOpenTriage: onOpenTriage,
            onOpenAgent: onOpenAgent,
            onOpenChat: onOpenChat,
            onOpenTerminal: onOpenTerminal,
            onDismiss: onDismiss,
            onDismissAllRead: onDismissAllRead,
            showsTabMenu: false,
            hidesTabBar: hidesTabBar
        ) { EmptyView() }
    }
}

private struct ActionQueueTabCard: View {
    let item: ActionQueueItem
    let onPerformChoice: @MainActor (ActionQueueChoice) -> Void
    let onRefreshPrompt: @MainActor () -> Void
    let onOpenAgent: @MainActor () -> Void
    let onOpenChat: @MainActor () -> Void
    let onOpenTerminal: @MainActor () -> Void
    let onDismiss: @MainActor () -> Void

    @Environment(\.themeColors) private var themeColors

    private var accentInk: Color {
        item.isProcessing ? Color(uiColor: .tertiaryLabel) : Color(uiColor: item.kind.inkUIColor)
    }
    private var accentWash: Color {
        item.isProcessing ? Color(uiColor: .tertiaryLabel) : Color(uiColor: item.kind.tintUIColor)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button(action: onOpenAgent) {
                VStack(alignment: .leading, spacing: 6) {
                    headerLine
                    if let title = item.promptTitle, !title.isEmpty {
                        Text(verbatim: title)
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                    }
                    Text(verbatim: item.fullDetailText ?? item.summaryText)
                        .font(item.isMonospacedDetail ? .caption.monospaced() : .subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(item.isBlocked ? 5 : 3)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)

            if let notice = item.inlineNotice, item.execution != .idle || item.inlineChoices.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Image(systemName: "info.circle")
                        .font(.caption2)
                        .foregroundStyle(accentInk)
                        .accessibilityHidden(true)
                    Text(verbatim: notice)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }

            actionsRow
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(themeColors.raised)
        )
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
                .strokeBorder(accentWash.opacity(0.22), lineWidth: 1)
        )
        .opacity(item.isProcessing ? 0.62 : 1)
        .accessibilityIdentifier("action-queue.tab.card.\(item.id.paneID)")
    }

    private var headerLine: some View {
        HStack(alignment: .center, spacing: 6) {
            Text(verbatim: item.displayTitle)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Text(verbatim: item.harnessLabel)
                .font(.caption2.weight(.medium))
                .foregroundStyle(accentInk)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(accentWash.opacity(0.15), in: Capsule())
                .fixedSize()
            if let workspace = item.workspaceSubtitle, !workspace.isEmpty {
                Text(verbatim: workspace)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Text(.currentDate, format: AgentPreviewAge(since: item.waitingSince))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize()
        }
        .padding(.leading, 4)
    }

    @ViewBuilder
    private var actionsRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            if item.isBlocked {
                switch item.execution {
                case .sending, .sent:
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text(verbatim: item.execution.processingStatusText ?? String(localized: "Sending..."))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                case .idle, .failed:
                    if !item.inlineChoices.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(item.inlineChoices) { choice in
                                    Button {
                                        onPerformChoice(choice)
                                    } label: {
                                        Text(verbatim: choice.compactLabel)
                                            .font(.caption.weight(.semibold))
                                            .lineLimit(1)
                                            .foregroundStyle(choiceForeground(choice))
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 7)
                                            .background(choiceBackground(choice), in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityIdentifier("action-queue.tab.choice.\(choice.id)")
                                }
                            }
                        }
                    } else if item.prompt.state == .loading {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text("Reading live prompt...")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                HStack(spacing: 8) {
                    Button(action: onOpenChat) {
                        Label("Chat", systemImage: "bubble.left.and.bubble.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(ThemeVeil.control, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button(action: onOpenTerminal) {
                        Label("Terminal", systemImage: "terminal")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(ThemeVeil.strip, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Spacer(minLength: 4)

                    Button(action: onRefreshPrompt) {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(6)
                            .background(ThemeVeil.strip, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(item.prompt.state == .loading || item.execution.isSending)
                    .accessibilityLabel("Refresh live prompt")

                    Button(action: onDismiss) {
                        Label("Dismiss", systemImage: "xmark")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .background(ThemeVeil.strip, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss from Queue")
                    .accessibilityIdentifier("action-queue.tab.dismiss")
                }
            } else {
                HStack(spacing: 8) {
                    Button(action: onOpenAgent) {
                        Text("Open")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(ThemeVeil.control, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button(action: onOpenTerminal) {
                        Text("Terminal")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(ThemeVeil.strip, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Spacer(minLength: 4)

                    Button(action: onDismiss) {
                        Label("Dismiss", systemImage: "checkmark")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(ThemeVeil.strip, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Mark Read")
                }
            }
        }
        .padding(.leading, 4)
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
