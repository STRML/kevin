import SwiftUI

/// A dialog the parsers could not name: its rows as the terminal shows them,
/// a button per numbered option, and the keys to finish it.
struct GenericDialogCard: View {
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.fitsAgentDetailToWindow) private var fitsAgentDetailToWindow
    let excerpt: GenericDialogExcerpt
    let store: BlockedCardStore
    let maxHeight: CGFloat
    let openTerminal: () -> Void
    @State private var showsKeys = false
    @State private var topChromeHeight: CGFloat = 0
    @State private var bottomChromeHeight: CGFloat = 0

    private var numbers: [Int] { excerpt.numbered.keys.sorted() }
    private var isReady: Bool { store.takesAnswers }
    private var isCompactLayout: Bool {
        verticalSizeClass == .compact || fitsAgentDetailToWindow || maxHeight <= 360
    }
    private var isVeryCompactHeight: Bool {
        verticalSizeClass == .compact || maxHeight <= 280
    }
    private var stackSpacing: CGFloat {
        isVeryCompactHeight ? 6 : (isCompactLayout ? 8 : 10)
    }
    private var edgeFadeHeight: CGFloat {
        isVeryCompactHeight ? 10 : (isCompactLayout ? 14 : 24)
    }
    private var outerVerticalPadding: CGFloat {
        isVeryCompactHeight ? 16 : (isCompactLayout ? 20 : 24)
    }
    private var scrollingMaxHeight: CGFloat {
        let fixedChrome =
            outerVerticalPadding
            + topChromeHeight
            + stackSpacing
            + (bottomChromeHeight > 0 ? bottomChromeHeight + stackSpacing : 0)
        return max(isVeryCompactHeight ? 68 : 96, maxHeight - fixedChrome)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: stackSpacing) {
                BlockedCardHeader(
                    title: String(localized: "Waiting for Input"), detail: nil, isActing: store.progress == .acting,
                    collapse: { store.isCollapsed = true })
                if !excerpt.reason.isEmpty {
                    BlockedCardText(excerpt.reason)
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded() } action: { height in
                if abs(height - topChromeHeight) > 0.5 { topChromeHeight = height }
            }

            if isCompactLayout {
                // On compact heights, numbered options scroll together with the
                // terminal excerpt so 4+ options plus the keypad never overflow.
                BlockedScrollingContent(maxHeight: scrollingMaxHeight, edgeFadeHeight: edgeFadeHeight) {
                    VStack(alignment: .leading, spacing: stackSpacing) {
                        ChatTerminalBlock {
                            GenericExcerptView(texts: excerpt.displayLines ?? excerpt.rows.map(\.text))
                        }
                        if !numbers.isEmpty {
                            numberedOptions
                        }
                    }
                }
                .padding(.top, stackSpacing)
            } else {
                // The options stay in view below the rows, which scroll.
                // The box holds still and its rows scroll inside it, so a long
                // excerpt keeps its corners.
                ChatTerminalBlock {
                    BlockedScrollingContent(maxHeight: scrollingMaxHeight, edgeFadeHeight: edgeFadeHeight) {
                        GenericExcerptView(texts: excerpt.displayLines ?? excerpt.rows.map(\.text))
                    }
                }
                .padding(.top, stackSpacing)
            }

            bottomChrome
                .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded() } action: { height in
                    if abs(height - bottomChromeHeight) > 0.5 { bottomChromeHeight = height }
                }
                .padding(.top, bottomChromeHeight > 0 ? stackSpacing : 0)
        }
    }

    private var bottomChrome: some View {
        VStack(alignment: .leading, spacing: stackSpacing) {
            // Heeler can't tell which answer goes on, so none leads.
            if !isCompactLayout && !numbers.isEmpty {
                numberedOptions
            }
            // Without options to press, the keys are the way through.
            if numbers.isEmpty || showsKeys {
                BlockedKeyPad(store: store, isCompact: isCompactLayout)
            }
            // A step that stopped part way gives its reason as both.
            BlockedCardFooter(
                notice: store.notice == excerpt.reason ? nil : store.notice, isReady: isReady,
                keys: numbers.isEmpty ? nil : $showsKeys, openTerminal: openTerminal)
        }
    }

    private var numberedOptions: some View {
        BlockedOptionGroup {
            ForEach(Array(numbers.enumerated()), id: \.element) { @Sendable index, number in
                MainActorContent {
                    BlockedOptionRow(
                        label: "\(number). \(excerpt.numbered[number] ?? "")",
                        isCompact: isCompactLayout
                    ) {
                        Task { await store.press(number: number) }
                    }
                    .divided(index > 0)
                }
            }
        }
        .disabled(!isReady)
    }
}

/// herdr says Blocked, and the screen shows nothing Heeler recognizes. The
/// calls the conversation still has open show here to read, without a button
/// that answers them: only a dialog on screen can be answered. Without one,
/// the key pad goes over the screen, or where the program's prompt would act
/// on its keys, the store's note says why it is Blocked in their place.
struct UnreadableDialogCard: View {
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.fitsAgentDetailToWindow) private var fitsAgentDetailToWindow
    let store: BlockedCardStore
    let maxHeight: CGFloat
    let openTerminal: () -> Void
    @State private var chromeHeight: CGFloat = 0

    private var isCompactLayout: Bool {
        verticalSizeClass == .compact || fitsAgentDetailToWindow
    }
    private var spacing: CGFloat { isCompactLayout ? 8 : 10 }

    var body: some View {
        let requests = store.unreadRequests
        VStack(alignment: .leading, spacing: spacing) {
            BlockedCardHeader(
                title: String(localized: "Waiting for Input"), detail: nil, isActing: store.progress == .acting,
                collapse: { store.isCollapsed = true })
            if !requests.isEmpty {
                conversation(requests)
            } else if let note = store.unreadableNote {
                BlockedCardText(note)
            } else {
                BlockedCardText(
                    String(localized: "The Agent is waiting on something Kevin can't read. Answer with these keys or in the terminal."))
                BlockedKeyPad(store: store, isCompact: isCompactLayout)
            }
            BlockedCardFooter(notice: store.notice, isReady: store.takesAnswers, openTerminal: openTerminal)
        }
    }

    @ViewBuilder
    private func conversation(_ requests: [ChatPendingRequest]) -> some View {
        VStack(alignment: .leading, spacing: spacing) {
            Label("Read only, from the conversation", systemImage: "eye")
                .font(.footnote.weight(.medium))
                .foregroundStyle(.secondary)
            BlockedCardText(
                store.unreadableNote
                    ?? String(localized: "Kevin can't read the Agent's prompt right now. It may be waiting on one of these. Check again, or answer in the terminal."))
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded() } action: { chromeHeight = $0 }
        BlockedScrollingContent(maxHeight: max(96, maxHeight - chromeHeight - Self.controlsHeight)) {
            VStack(alignment: .leading, spacing: spacing) {
                ForEach(requests, id: \.entryID) { @Sendable request in
                    MainActorContent {
                        BlockedRequestSummary(request: request, isCompact: isCompactLayout)
                    }
                }
            }
        }
        .accessibilityIdentifier("chat.blocked.unread-requests")
        Button {
            store.readNow()
        } label: {
            Label("Check Again", systemImage: "arrow.clockwise")
        }
        .buttonStyle(BlockedButtonStyle(isCompact: isCompactLayout))
        .accessibilityIdentifier("chat.blocked.check-again")
    }

    /// The header, Check Again and the footer, around the calls.
    private static let controlsHeight: CGFloat = 160
}

/// One open call in the conversation's words, whole: nothing here acts.
private struct BlockedRequestSummary: View {
    @Environment(\.chatFonts) private var chatFonts
    let request: ChatPendingRequest
    let isCompact: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if request.questions.isEmpty {
                Text(verbatim: request.toolName)
                    .font(chatFonts.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                call
            } else {
                ForEach(Array(request.questions.enumerated()), id: \.offset) { @Sendable _, question in
                    MainActorContent { asked(question) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var call: some View {
        if let detail = request.detail, !detail.isEmpty {
            BlockedCardText(detail)
        }
        if ["ExitPlanMode", "exit_plan_mode", "ExitSpecMode"].contains(request.toolName) {
            BlockedPlanBox(text: request.summary)
        } else if !request.summary.isEmpty {
            BlockedCodeBox(text: request.summary, isCommand: request.kind == .command, isCompact: isCompact)
        }
        if let changes = request.fileChanges {
            let rows = BlockedRequestMatch.agyChangeRows(changes)
            if !rows.isEmpty {
                BlockedChangeBox(lines: rows, marksChanges: true, isCompact: isCompact)
            }
        }
    }

    private func asked(_ question: ChatQuestion) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let header = question.header, !header.isEmpty {
                Text(verbatim: header)
                    .font(chatFonts.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            Text(verbatim: question.text)
                .font(chatFonts.body.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
                .copiesQuestion(question)
            ForEach(Array(question.options.enumerated()), id: \.offset) { @Sendable _, option in
                MainActorContent {
                    BlockedCardText("• " + [option.label, option.detail].compactMap { $0 }.joined(separator: ": "))
                }
            }
        }
    }
}

/// The keys for a prompt Heeler can't read: the tools dock's Agent page.
struct BlockedKeyPad: View {
    let store: BlockedCardStore
    var isCompact = false

    var body: some View {
        AgentQuickKeyPad(isEnabled: store.progress != .acting && !store.isDisarmed, insets: EdgeInsets()) { key in
            guard let name = key.herdrKeyName else { return }
            Task { await store.sendKeys([name]) }
        }
        .frame(height: isCompact ? 96 : 124)
    }
}

/// The rows as the terminal shows them, or as the parser cleaned them up.
/// Rules become lines: drawn in characters, they would wrap at a phone's
/// width.
private struct GenericExcerptView: View {
    @Environment(\.chatFonts) private var chatFonts
    let texts: [String]

    private enum Line {
        case text(String)
        case rule
        case gap
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(lines.enumerated()), id: \.offset) { @Sendable _, line in
                MainActorContent {
                    switch line {
                    case .text(let text):
                        Text(verbatim: text)
                            .fixedSize(horizontal: false, vertical: true)
                    case .rule:
                        Divider()
                            .padding(.vertical, 4)
                    case .gap:
                        Spacer()
                            .frame(height: 6)
                    }
                }
            }
        }
        .font(chatFonts.caption.monospaced())
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    /// Trailing padding dropped, blank runs folded to one gap, none at
    /// either end.
    private var lines: [Line] {
        var lines: [Line] = []
        for row in texts {
            let text = String(row.reversed().drop(while: \.isWhitespace).reversed())
            if text.isEmpty {
                if let last = lines.last, case .gap = last { continue }
                if !lines.isEmpty { lines.append(.gap) }
            } else if Self.isRule(text) {
                lines.append(.rule)
            } else {
                lines.append(.text(text))
            }
        }
        if let last = lines.last, case .gap = last { lines.removeLast() }
        return lines
    }

    private static let ruleCharacters: Set<Character> = ["─", "━", "═", "╌", "╍", "┄", "┈", "▔", "▁"]

    private static func isRule(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return trimmed.count >= 3 && trimmed.allSatisfy(ruleCharacters.contains)
    }
}
