import SwiftUI
import UIKit

/// Focused single-card triage sheet for clearing every item in the Action Queue
/// ("1 of N" stepper, full scrollable prompt context, verified inline choices with
/// live-recheck answering and auto-advance, plus Open Chat / Open Terminal / Dismiss).
struct ActionQueueTriageSheet: View {
    let store: ActionQueueStore
    let hostFilter: Set<Host.ID>
    var terminal: TerminalSettings? = nil
    var fullMessageText: @MainActor (ConsoleAgent.ID) -> String? = { _ in nil }
    let onOpenChat: @MainActor (ConsoleAgent.ID) -> Void
    let onOpenTerminal: @MainActor (ConsoleAgent.ID) -> Void
    let onDismissItem: @MainActor (ConsoleAgent.ID) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.themeColors) private var themeColors
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.fitsAgentDetailToWindow) private var fitsAgentDetailToWindow
    @AppStorage(ChatTextSettings.sizeOffsetKey) private var storedChatSize = ChatTextSettings.defaultPercent
    @AppStorage(AgentDisplayDensity.key) private var density = AgentDisplayDensity.defaultValue
    @AppStorage(ChatTextSettings.useTerminalFontKey) private var useTerminalFont = false
    @AppStorage(ChatTextSettings.fontKey) private var chatFont = ChatFontOption.system
    @State private var selectedID: ConsoleAgent.ID?
    @State private var cardHeight: CGFloat = 0
    @State private var markdownCache: [String: [ChatMarkdownBlock]] = [:]
    @State private var markdownCacheOrder: [String] = []

    private var chatReadingStyle: ChatReadingStyle {
        if useTerminalFont, let terminal {
            return .terminal(terminal.fonts.selection, points: Int(terminal.zoom.fontSize))
        }
        return .proportional
    }

    private var chatThemeColors: ThemeColors {
        ChatVisualStyle.themeColors(for: themeColors.colorScheme ?? colorScheme)
    }

    private var isCompactHeight: Bool {
        verticalSizeClass == .compact || fitsAgentDetailToWindow || (cardHeight > 0 && cardHeight <= 680)
    }

    private var items: [ActionQueueItem] {
        store.items(filteredByHostIDs: hostFilter)
    }

    private var currentIndex: Int? {
        guard !items.isEmpty else { return nil }
        if let selectedID, let idx = items.firstIndex(where: { $0.id == selectedID }) {
            return idx
        }
        return 0
    }

    private var currentItem: ActionQueueItem? {
        guard let index = currentIndex, items.indices.contains(index) else { return nil }
        return items[index]
    }

    var body: some View {
        NavigationStack {
            Group {
                if let item = currentItem, let index = currentIndex {
                    triageCard(item: item, index: index, total: items.count)
                } else {
                    allClearView
                }
            }
            .background(chatThemeColors.background.ignoresSafeArea())
            .navigationTitle("Needs You")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                if let index = currentIndex, items.count > 1 {
                    ToolbarItem(placement: .topBarTrailing) {
                        stepperControls(index: index, total: items.count)
                    }
                }
            }
        }
        .keepsToolbarHorizontalOnOuterDisplay()
        .wearsTheme(chatThemeColors)
        .environment(\.agentDisplayDensity, density)
        .environment(\.chatTextPercent, ChatTextSettings.percent(stored: storedChatSize))
        .environment(\.chatFont, chatFont)
        .environment(\.chatReadingStyle, chatReadingStyle)
        .task(id: currentItem?.id) {
            guard let item = currentItem, item.isBlocked else { return }
            await store.enrich(agentID: item.id, force: false)
        }
        .onChange(of: items.map(\.id)) { _, nextIDs in
            if let current = selectedID, !nextIDs.contains(current) {
                selectedID = nextIDs.first
            } else if selectedID == nil {
                selectedID = nextIDs.first
            }
        }
        .accessibilityIdentifier("action-queue.triage-sheet")
    }

    private func stepperControls(index: Int, total: Int) -> some View {
        HStack(spacing: 6) {
            Text(String(localized: "\(index + 1) of \(total)"))
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(.secondary)
            Button {
                moveSelection(by: -1)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.caption.weight(.semibold))
            }
            .disabled(index <= 0)
            .accessibilityLabel("Previous item")

            Button {
                moveSelection(by: 1)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
            }
            .disabled(index >= total - 1)
            .accessibilityLabel("Next item")
        }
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
            Text("No agents are waiting for input or review.")
        } actions: {
            Button("Done") { dismiss() }
                .buttonStyle(.borderedProminent)
        }
        .accessibilityIdentifier("action-queue.triage.all-clear")
    }

    private func partitionedChoices(for item: ActionQueueItem) -> (
        primary: ActionQueueChoice?,
        decline: ActionQueueChoice?,
        extra: [ActionQueueChoice]
    ) {
        let all = item.inlineChoices
        let primary = all.first(where: { $0.isPrimary })
        let decline = all.first(where: { $0.isDestructive && $0.id != primary?.id })
        let extra = all.filter { $0.id != primary?.id && $0.id != decline?.id }
        return (primary, decline, extra)
    }

    private func triageCard(item: ActionQueueItem, index: Int, total: Int) -> some View {
        let compact = isCompactHeight
        let parts = partitionedChoices(for: item)
        let showsExtraInBody = compact && item.isBlocked && !item.isProcessing && !parts.extra.isEmpty
        return VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    itemHeader(item)
                    promptBody(item)
                    if let notice = item.inlineNotice {
                        noticeBanner(notice, accent: Color(uiColor: item.kind.inkUIColor))
                    }
                    if showsExtraInBody {
                        VStack(alignment: .leading, spacing: 8) {
                            if parts.primary != nil || parts.decline != nil {
                                Text("More Options")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                            ForEach(parts.extra) { choice in
                                triageChoiceButton(choice, for: item, isCompact: true)
                            }
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .opacity(item.isProcessing ? 0.62 : 1)
            }
            .scrollBounceBehavior(.basedOnSize)

            Divider()

            triageActions(item: item, index: index, total: total, compact: compact, parts: parts)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(chatThemeColors.raised)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded() } action: { height in
            if abs(height - cardHeight) > 0.5 { cardHeight = height }
        }
    }

    private func itemHeader(_ item: ActionQueueItem) -> some View {
        HStack(alignment: .center, spacing: 10) {
            AgentStatusAvatar(
                mark: AgentKindMark(kind: item.agent.agent.kind),
                status: item.agent.agent.status,
                diameter: 36)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(verbatim: item.displayTitle)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(.currentDate, format: AgentPreviewAge(since: item.waitingSince))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 6) {
                    Text(verbatim: item.harnessLabel)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color(uiColor: item.kind.inkUIColor))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color(uiColor: item.kind.tintUIColor).opacity(0.15), in: Capsule())
                    AgentStatusBadge(status: item.agent.agent.status, isCompact: true)
                    if let workspace = item.workspaceSubtitle, !workspace.isEmpty {
                        Text(verbatim: workspace)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func promptBody(_ item: ActionQueueItem) -> some View {
        let richDetail: String? = {
            if item.isBlocked {
                return item.fullDetailText
            }
            return fullMessageText(item.id) ?? item.fullDetailText
        }()
        let showsHeading = item.promptTitle != nil || item.isBlocked
        VStack(alignment: .leading, spacing: 8) {
            if showsHeading {
                HStack(alignment: .center, spacing: 8) {
                    Text(verbatim: item.promptTitle ?? defaultSectionTitle(for: item.kind))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer(minLength: 4)
                    if item.isBlocked {
                        Button {
                            Task { @MainActor in
                                await store.enrich(agentID: item.id, force: true)
                            }
                        } label: {
                            Label("Refresh", systemImage: "arrow.clockwise")
                                .labelStyle(.iconOnly)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .disabled(item.prompt.state == .loading || item.execution.isSending)
                        .accessibilityLabel("Refresh live prompt")
                    }
                }
            }

            if item.prompt.state == .loading {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Reading live prompt...")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(ThemeVeil.control, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else if let detail = richDetail, !detail.isEmpty {
                if item.isMonospacedDetail {
                    Text(verbatim: detail)
                        .font(.footnote.monospaced())
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(ThemeVeil.control, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                } else {
                    Group {
                        if let blocks = markdownCache[detail] {
                            ChatMarkdownView(blocks: blocks)
                        } else {
                            Text(verbatim: detail)
                                .font(.body)
                                .foregroundStyle(.primary)
                        }
                    }
                    .modifier(TriageChatBodyFontModifier())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(chatThemeColors.raised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .task(id: detail) {
                        guard markdownCache[detail] == nil else { return }
                        let parsed = ChatMarkdown.blocks(from: detail)
                        guard !Task.isCancelled else { return }
                        if markdownCacheOrder.count >= 16, let evicted = markdownCacheOrder.first {
                            markdownCacheOrder.removeFirst()
                            markdownCache.removeValue(forKey: evicted)
                        }
                        markdownCache[detail] = parsed
                        markdownCacheOrder.append(detail)
                    }
                }
            } else {
                Text(verbatim: item.summaryText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(ThemeVeil.control, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }

    private func noticeBanner(_ text: String, accent: Color) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(accent)
                .padding(.top, 2)
                .accessibilityHidden(true)
            Text(verbatim: text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(ThemeVeil.strip, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    @ViewBuilder
    private func triageActions(
        item: ActionQueueItem,
        index: Int,
        total: Int,
        compact: Bool,
        parts: (primary: ActionQueueChoice?, decline: ActionQueueChoice?, extra: [ActionQueueChoice])
    ) -> some View {
        VStack(spacing: compact ? 8 : 10) {
            if item.isBlocked {
                switch item.execution {
                case .sending, .sent:
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text(verbatim: item.execution.processingStatusText ?? String(localized: "Verifying prompt and sending..."))
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, compact ? 8 : 10)
                case .idle, .failed:
                    if compact {
                        if parts.primary != nil || parts.decline != nil {
                            compactDecisionRow(primary: parts.primary, decline: parts.decline, for: item)
                        }
                    } else if !item.inlineChoices.isEmpty {
                        VStack(spacing: 8) {
                            ForEach(item.inlineChoices) { choice in
                                triageChoiceButton(choice, for: item)
                            }
                        }
                    }
                }

                HStack(spacing: compact ? 8 : 10) {
                    Button {
                        dismiss()
                        onOpenChat(item.id)
                    } label: {
                        Label(
                            compact ? String(localized: "Chat") : String(localized: "Open Chat"),
                            systemImage: "bubble.left.and.bubble.right")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, compact ? 8 : 10)
                            .background(ThemeVeil.control, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Button {
                        dismiss()
                        onOpenTerminal(item.id)
                    } label: {
                        Label(
                            compact ? String(localized: "Terminal") : String(localized: "Open Terminal"),
                            systemImage: "terminal")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, compact ? 8 : 10)
                            .background(ThemeVeil.control, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Button {
                        let nextID = nextIDAfterRemoving(item.id)
                        onDismissItem(item.id)
                        selectedID = nextID
                    } label: {
                        Image(systemName: "xmark")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, compact ? 12 : 14)
                            .padding(.vertical, compact ? 8 : 10)
                            .background(ThemeVeil.control, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss from Queue")
                    .accessibilityIdentifier("action-queue.triage.dismiss")
                }
            } else {
                HStack(spacing: compact ? 8 : 10) {
                    Button {
                        dismiss()
                        onOpenChat(item.id)
                    } label: {
                        Label(
                            compact ? String(localized: "Chat") : String(localized: "Open Chat"),
                            systemImage: "bubble.left.and.bubble.right")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, compact ? 10 : 12)
                            .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Button {
                        let nextID = nextIDAfterRemoving(item.id)
                        onDismissItem(item.id)
                        selectedID = nextID
                    } label: {
                        Label("Dismiss", systemImage: "checkmark.circle")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, compact ? 10 : 12)
                            .background(ThemeVeil.control, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Mark Read")
                }
            }
        }
    }

    private func compactDecisionRow(
        primary: ActionQueueChoice?,
        decline: ActionQueueChoice?,
        for item: ActionQueueItem
    ) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                if let decline {
                    compactDecisionButton(decline, for: item, expands: primary == nil, singleLineFixed: true)
                }
                if let primary {
                    compactDecisionButton(primary, for: item, expands: true, singleLineFixed: true)
                }
            }
            .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 8) {
                if let primary {
                    compactDecisionButton(primary, for: item, expands: true, singleLineFixed: false)
                }
                if let decline {
                    compactDecisionButton(decline, for: item, expands: true, singleLineFixed: false)
                }
            }
        }
    }

    private func compactDecisionButton(
        _ choice: ActionQueueChoice,
        for item: ActionQueueItem,
        expands: Bool,
        singleLineFixed: Bool
    ) -> some View {
        Button {
            let nextID = nextIDAfterRemoving(item.id)
            Task { @MainActor in
                let succeeded = await store.performChoice(choice, for: item.id)
                if succeeded, let nextID {
                    selectedID = nextID
                }
            }
        } label: {
            Text(verbatim: choice.label)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(choiceForeground(choice))
                .lineLimit(singleLineFixed ? 1 : 2)
                .fixedSize(horizontal: singleLineFixed, vertical: !singleLineFixed)
                .frame(maxWidth: expands ? .infinity : nil, minHeight: 38)
                .padding(.horizontal, 14)
                .padding(.vertical, 2)
                .background(choiceBackground(choice), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("action-queue.triage.choice.\(choice.id)")
    }

    private func triageChoiceButton(
        _ choice: ActionQueueChoice,
        for item: ActionQueueItem,
        isCompact: Bool = false
    ) -> some View {
        Button {
            let nextID = nextIDAfterRemoving(item.id)
            Task { @MainActor in
                let succeeded = await store.performChoice(choice, for: item.id)
                if succeeded, let nextID {
                    selectedID = nextID
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: choice.label)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(choiceForeground(choice))
                    Spacer(minLength: 4)
                    if choice.projectAllowRules != nil {
                        Text("Project")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                    } else if choice.isPersistentOrModeSwitch {
                        Text("Persists")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                }
                if let detail = choice.detail, !detail.isEmpty {
                    Text(verbatim: detail)
                        .font(choice.projectAllowRules != nil ? .caption.monospaced() : .caption)
                        .foregroundStyle(choice.isPrimary ? .white.opacity(0.85) : .secondary)
                        .lineLimit(isCompact ? 1 : 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, isCompact ? 12 : 14)
            .padding(.vertical, isCompact ? 8 : 11)
            .background(choiceBackground(choice), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("action-queue.triage.choice.\(choice.id)")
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

    private func defaultSectionTitle(for kind: ActionQueueKind) -> String {
        switch kind {
        case .blocked:
            String(localized: "Waiting for input")
        case .error:
            String(localized: "Error reported")
        case .done:
            String(localized: "Turn finished")
        }
    }

    private func moveSelection(by delta: Int) {
        guard let index = currentIndex else { return }
        let target = index + delta
        guard items.indices.contains(target) else { return }
        selectedID = items[target].id
    }

    private func nextIDAfterRemoving(_ id: ConsoleAgent.ID) -> ConsoleAgent.ID? {
        let remaining = items.filter { $0.id != id }
        guard !remaining.isEmpty else { return nil }
        if let index = items.firstIndex(where: { $0.id == id }) {
            let nextIdx = min(index, remaining.count - 1)
            return remaining[nextIdx].id
        }
        return remaining.first?.id
    }
}

private struct TriageChatBodyFontModifier: ViewModifier {
    @Environment(\.chatFonts) private var chatFonts

    func body(content: Content) -> some View {
        content.font(chatFonts.body)
    }
}

/// Compact toolbar pill surfacing "Needs You" count without adding a jumping
/// inline section above the Agents list. Tapping opens `ActionQueueTriageSheet`
/// directly in place.
struct ActionQueueToolbarButton: View {
    let store: ActionQueueStore
    let hostFilter: Set<Host.ID>
    let onOpenTriage: @MainActor () -> Void

    private var items: [ActionQueueItem] {
        store.items(filteredByHostIDs: hostFilter)
    }

    private var hasUrgentItem: Bool {
        items.contains { $0.kind == .blocked || $0.kind == .error }
    }

    private var accentInk: Color {
        Color(uiColor: hasUrgentItem ? AgentStatusPalette.redInk : AgentStatusPalette.greenInk)
    }

    private var accentWash: Color {
        Color(uiColor: hasUrgentItem ? AgentStatusPalette.red : AgentStatusPalette.green)
    }

    var body: some View {
        let count = items.count
        if count > 0 {
            Button(action: onOpenTriage) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(accentInk)
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                    Text(verbatim: "\(count)")
                        .font(.caption.weight(.bold).monospacedDigit())
                        .foregroundStyle(accentInk)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(accentWash.opacity(0.18), in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "Needs You, \(count) items"))
            .accessibilityHint(String(localized: "Opens Needs You triage"))
            .accessibilityIdentifier("console.agents.needsYou")
        }
    }
}
