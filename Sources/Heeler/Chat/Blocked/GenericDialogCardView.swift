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
    private var isReady: Bool { store.progress == .ready }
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

/// herdr says Blocked, and the screen shows nothing Heeler recognizes. Where
/// the program's prompt would act on the key pad's keys, the store's note
/// says why it is Blocked in their place.
struct UnreadableDialogCard: View {
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.fitsAgentDetailToWindow) private var fitsAgentDetailToWindow
    let store: BlockedCardStore
    let openTerminal: () -> Void

    private var isCompactLayout: Bool {
        verticalSizeClass == .compact || fitsAgentDetailToWindow
    }

    var body: some View {
        VStack(alignment: .leading, spacing: isCompactLayout ? 8 : 10) {
            BlockedCardHeader(
                title: String(localized: "Waiting for Input"), detail: nil, isActing: store.progress == .acting,
                collapse: { store.isCollapsed = true })
            if let note = store.unreadableNote {
                BlockedCardText(note)
            } else {
                BlockedCardText(
                    String(localized: "The Agent is waiting on something Kevin can't read. Answer with these keys or in the terminal."))
                BlockedKeyPad(store: store, isCompact: isCompactLayout)
            }
            BlockedCardFooter(notice: store.notice, isReady: store.progress == .ready, openTerminal: openTerminal)
        }
    }
}

/// The keys for a prompt Heeler can't read: the tools dock's Agent page.
struct BlockedKeyPad: View {
    let store: BlockedCardStore
    var isCompact = false

    var body: some View {
        AgentQuickKeyPad(isEnabled: store.progress != .acting, insets: EdgeInsets()) { key in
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
