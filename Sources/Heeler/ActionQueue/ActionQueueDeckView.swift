import SwiftUI
import UIKit

/// Pinned "Needs You" deck shown at the very top of the Agents list (above Pinned agents,
/// immune to list scroll-freeze) whenever any agent is blocked, in error, or has an
/// unacknowledged done turn.
struct ActionQueueDeckView: View {
    let store: ActionQueueStore
    let items: [ActionQueueItem]
    let onOpenTriage: @MainActor () -> Void
    let onOpenAgent: @MainActor (ConsoleAgent.ID) -> Void
    let onOpenChat: @MainActor (ConsoleAgent.ID) -> Void
    let onOpenTerminal: @MainActor (ConsoleAgent.ID) -> Void
    let onDismiss: @MainActor (ConsoleAgent.ID) -> Void

    @Environment(\.themeColors) private var themeColors

    private var visibleItems: [ActionQueueItem] {
        Array(items.prefix(2))
    }

    private var overflowCount: Int {
        max(0, items.count - visibleItems.count)
    }

    private var hasUrgentItem: Bool {
        items.contains { $0.kind == .blocked || $0.kind == .error }
    }

    private var visibleBlockedIDs: [ConsoleAgent.ID] {
        visibleItems.filter { $0.kind == .blocked }.map(\.id)
    }

    private var headerAccentInk: Color {
        Color(uiColor: hasUrgentItem ? AgentStatusPalette.redInk : AgentStatusPalette.greenInk)
    }

    private var headerAccentWash: Color {
        Color(uiColor: hasUrgentItem ? AgentStatusPalette.red : AgentStatusPalette.green)
    }

    var body: some View {
        let blockedIDs = visibleBlockedIDs
        VStack(alignment: .leading, spacing: 10) {
            headerRow
            VStack(spacing: 8) {
                ForEach(visibleItems) { item in
                    ActionQueueDeckCard(
                        item: item,
                        onPerformChoice: { choice in
                            Task { @MainActor in
                                _ = await store.performChoice(choice, for: item.id)
                            }
                        },
                        onRetry: { Task { await store.enrich(agentID: item.id, force: true) } },
                        onOpenAgent: { onOpenAgent(item.id) },
                        onOpenChat: { onOpenChat(item.id) },
                        onOpenTerminal: { onOpenTerminal(item.id) },
                        onDismiss: { onDismiss(item.id) }
                    )
                }
            }
            if overflowCount > 0 {
                Button(action: onOpenTriage) {
                    HStack(spacing: 6) {
                        Text(String(localized: "+ \(overflowCount) more · Triage all"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(ThemeVeil.control, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("action-queue.deck.triage-all")
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(themeColors.raised)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(headerAccentWash.opacity(0.28), lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("action-queue.deck")
        .task(id: store.enrichmentIDs(for: blockedIDs)) {
            guard !blockedIDs.isEmpty else { return }
            await store.enrichVisible(ids: blockedIDs)
        }
    }

    private var headerRow: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(headerAccentInk)
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)
            Text("Needs You")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
            Text(verbatim: "\(items.count)")
                .font(.caption2.weight(.bold).monospacedDigit())
                .foregroundStyle(headerAccentInk)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(headerAccentWash.opacity(0.16), in: Capsule())
                .accessibilityLabel(String(localized: "\(items.count) items needing attention"))
            Spacer(minLength: 8)
            Button(action: onOpenTriage) {
                Label("Triage", systemImage: "rectangle.stack")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(ThemeVeil.control, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("action-queue.deck.triage")
        }
    }
}

private struct ActionQueueDeckCard: View {
    let item: ActionQueueItem
    let onPerformChoice: @MainActor (ActionQueueChoice) -> Void
    let onRetry: @MainActor () -> Void
    let onOpenAgent: @MainActor () -> Void
    let onOpenChat: @MainActor () -> Void
    let onOpenTerminal: @MainActor () -> Void
    let onDismiss: @MainActor () -> Void

    private var accentInk: Color {
        item.isProcessing ? Color(uiColor: .tertiaryLabel) : Color(uiColor: item.kind.inkUIColor)
    }
    private var accentWash: Color {
        item.isProcessing ? Color(uiColor: .tertiaryLabel) : Color(uiColor: item.kind.tintUIColor)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(action: onOpenAgent) {
                VStack(alignment: .leading, spacing: 4) {
                    topLine
                    Text(verbatim: item.summaryText)
                        .font(item.isMonospacedDetail ? .caption.monospaced() : .caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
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
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }

            actionRow
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(ThemeVeil.card)
        )
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(accentInk)
                .frame(width: 3)
                .padding(.vertical, 8)
                .padding(.leading, 3)
                .accessibilityHidden(true)
        }
        .opacity(item.isProcessing ? 0.62 : 1)
        .accessibilityIdentifier("action-queue.card.\(item.id.paneID)")
    }

    private var topLine: some View {
        HStack(alignment: .center, spacing: 6) {
            Text(verbatim: item.displayTitle)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Text(verbatim: item.harnessLabel)
                .font(.caption2.weight(.medium))
                .foregroundStyle(accentInk)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(accentWash.opacity(0.15), in: Capsule())
                .fixedSize()
            Spacer(minLength: 4)
            Text(.currentDate, format: AgentPreviewAge(since: item.waitingSince))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize()
        }
        .padding(.leading, 4)
    }

    @ViewBuilder
    private var actionRow: some View {
        switch item.kind {
        case .blocked:
            blockedActionRow
        case .error, .done:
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
                .accessibilityIdentifier("action-queue.card.open")

                Button(action: onDismiss) {
                    Text("Dismiss")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(ThemeVeil.strip, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Mark Read")
                .accessibilityIdentifier("action-queue.card.dismiss")

                Spacer(minLength: 0)
            }
            .padding(.leading, 4)
        }
    }

    @ViewBuilder
    private var blockedActionRow: some View {
        HStack(spacing: 6) {
            switch item.execution {
            case .sending, .sent:
                ProgressView()
                    .controlSize(.mini)
                Text(verbatim: item.execution.processingStatusText ?? String(localized: "Sending..."))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            case .idle, .failed:
                let choices = item.primaryInlineChoices
                if !choices.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(choices) { choice in
                                ActionQueueChoiceChip(choice: choice) {
                                    onPerformChoice(choice)
                                }
                            }
                        }
                    }
                } else if item.prompt.state == .loading {
                    ProgressView()
                        .controlSize(.mini)
                    Text("Checking prompt...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Button("Open", action: onOpenAgent)
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.plain)
                        .foregroundStyle(Color.accentColor)
                } else {
                    if case .failed = item.prompt.state {
                        Button("Retry", action: onRetry)
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.plain)
                            .foregroundStyle(Color.accentColor)
                    }
                    Button(action: onOpenChat) {
                        Text("Open Chat")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(ThemeVeil.control, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button(action: onOpenTerminal) {
                        Text("Open Terminal")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(ThemeVeil.strip, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            Spacer(minLength: 0)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(6)
                    .background(ThemeVeil.strip, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss from Queue")
            .accessibilityIdentifier("action-queue.card.dismiss")
        }
        .padding(.leading, 4)
    }
}

private struct ActionQueueChoiceChip: View {
    let choice: ActionQueueChoice
    let action: @MainActor () -> Void

    var body: some View {
        Button(action: action) {
            Text(verbatim: choice.compactLabel)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .foregroundStyle(foregroundColor)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(backgroundColor, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("action-queue.choice.\(choice.id)")
    }

    private var foregroundColor: Color {
        if choice.isPrimary {
            return .white
        }
        if choice.isDestructive {
            return Color(uiColor: AgentStatusPalette.redInk)
        }
        return .primary
    }

    private var backgroundColor: Color {
        if choice.isPrimary {
            return Color.accentColor
        }
        if choice.isDestructive {
            return Color(uiColor: AgentStatusPalette.red).opacity(0.16)
        }
        return ThemeVeil.control
    }
}
