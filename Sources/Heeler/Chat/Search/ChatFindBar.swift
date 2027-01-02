import Observation
import SwiftUI

/// Observable controller for Find-in-Chat. Wire into `AgentChatSurfaceView` with:
/// ```swift
/// @State private var findState = ChatFindState()
/// // In toolbar/menu: Button("Find", systemImage: "magnifyingglass") { findState.present() }
/// // Above/below header: if findState.isPresented { ChatFindBar(state: findState, onJump: { rowID in ... }) }
/// // On rows change: .onChange(of: timeline.state.revision) { findState.updateRows(timeline.state.rows) }
/// ```
@MainActor
@Observable
final class ChatFindState {
    var isPresented = false
    var query = ""
    private(set) var result: ChatFindResult = .empty
    private(set) var currentIndex = 0
    private(set) var scrollRequestNonce = 0
    private(set) var focusRequestNonce = 0

    var currentMatch: ChatFindMatch? {
        guard result.matches.indices.contains(currentIndex) else { return nil }
        return result.matches[currentIndex]
    }

    var totalMatches: Int { result.matches.count }

    var counterText: String {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        guard !result.matches.isEmpty else { return String(localized: "No matches") }
        let suffix = result.isTruncated ? "+" : ""
        return "\(currentIndex + 1) / \(result.matches.count)\(suffix)"
    }

    func present() {
        isPresented = true
        focusRequestNonce &+= 1
    }

    func dismiss() {
        isPresented = false
        query = ""
        result = .empty
        currentIndex = 0
    }

    func updateQuery(_ nextQuery: String, rows: [ChatRow]) {
        query = nextQuery
        recompute(rows: rows, preservingMatch: false)
    }

    func updateRows(_ rows: [ChatRow]) {
        guard isPresented, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        recompute(rows: rows, preservingMatch: true)
    }

    @discardableResult
    func nextMatch() -> ChatFindMatch? {
        guard !result.matches.isEmpty else { return nil }
        currentIndex = (currentIndex + 1) % result.matches.count
        scrollRequestNonce &+= 1
        return result.matches[currentIndex]
    }

    @discardableResult
    func previousMatch() -> ChatFindMatch? {
        guard !result.matches.isEmpty else { return nil }
        currentIndex = (currentIndex - 1 + result.matches.count) % result.matches.count
        scrollRequestNonce &+= 1
        return result.matches[currentIndex]
    }

    @discardableResult
    func selectMatch(at index: Int) -> ChatFindMatch? {
        guard result.matches.indices.contains(index) else { return nil }
        currentIndex = index
        scrollRequestNonce &+= 1
        return result.matches[currentIndex]
    }

    private func recompute(rows: [ChatRow], preservingMatch: Bool) {
        let previous = preservingMatch ? currentMatch : nil
        let next = ChatFindEngine.search(query: query, in: rows)
        result = next
        guard !next.matches.isEmpty else {
            currentIndex = 0
            return
        }
        if let previous,
            let kept = next.matches.firstIndex(where: { $0.rowID == previous.rowID && $0.matchIndex == previous.matchIndex })
                ?? next.matches.firstIndex(where: { $0.rowID == previous.rowID })
        {
            currentIndex = kept
        } else {
            currentIndex = next.matches.count - 1
            if !preservingMatch {
                scrollRequestNonce &+= 1
            }
        }
    }
}

/// Compact Find-in-Chat control bar: search field, `3 / 14` match counter,
/// previous/next chevrons, and Done button with hardware keyboard navigation.
struct ChatFindBar: View {
    @Bindable var state: ChatFindState
    let rows: () -> [ChatRow]
    let onJump: (ChatRowID) -> Void

    @Environment(\.chatFonts) private var chatFonts
    @FocusState private var isFieldFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(chatFonts.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)

                TextField("Find in chat", text: Binding(
                    get: { state.query },
                    set: { newValue in
                        state.updateQuery(newValue, rows: rows())
                        if let match = state.currentMatch {
                            onJump(match.rowID)
                        }
                    }))
                    .font(chatFonts.subheadline)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .focused($isFieldFocused)
                    .onSubmit {
                        if let match = state.nextMatch() {
                            onJump(match.rowID)
                        }
                    }
                    .onKeyPress(.escape) {
                        state.dismiss()
                        return .handled
                    }
                    .onKeyPress(.return, phases: .down) { press in
                        let match = press.modifiers.contains(.shift) ? state.previousMatch() : state.nextMatch()
                        if let match { onJump(match.rowID) }
                        return .handled
                    }
                    .accessibilityIdentifier("chat.find.input")

                if !state.query.isEmpty {
                    Button {
                        state.updateQuery("", rows: rows())
                        isFieldFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(chatFonts.footnote)
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                    .accessibilityIdentifier("chat.find.clear")
                }
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 34)
            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            if !state.counterText.isEmpty {
                Text(verbatim: state.counterText)
                    .font(chatFonts.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
                    .accessibilityIdentifier("chat.find.count")
            }

            HStack(spacing: 2) {
                Button {
                    if let match = state.previousMatch() {
                        onJump(match.rowID)
                    }
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.footnote.weight(.semibold))
                        .frame(width: 30, height: 32)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .disabled(state.totalMatches == 0)
                .accessibilityLabel("Previous match")
                .accessibilityIdentifier("chat.find.prev")

                Button {
                    if let match = state.nextMatch() {
                        onJump(match.rowID)
                    }
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.footnote.weight(.semibold))
                        .frame(width: 30, height: 32)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .disabled(state.totalMatches == 0)
                .accessibilityLabel("Next match")
                .accessibilityIdentifier("chat.find.next")
            }

            Button("Done") {
                isFieldFocused = false
                state.dismiss()
            }
            .font(chatFonts.subheadline.weight(.semibold))
            .accessibilityIdentifier("chat.find.done")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .frame(maxWidth: ChatTimelineMetrics.maximumContentWidth)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.find.bar")
        .onAppear { isFieldFocused = true }
        .onChange(of: state.focusRequestNonce) { _, _ in isFieldFocused = true }
    }
}
