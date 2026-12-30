import SwiftUI

/// Several questions at once (ADR 0024), answered on the card one at a time
/// and sent together: the store then answers the dialog page by page,
/// checking each page before its keys. Back changes an answer, since
/// nothing has gone to the program yet. On Antigravity CLI, Skip skips the
/// page the card shows and goes out with the answers, since Esc in the
/// terminal would skip the question on screen, the first.
struct QuestionFormCard: View {
    @Environment(\.chatFonts) private var chatFonts
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.fitsAgentDetailToWindow) private var fitsAgentDetailToWindow
    let card: BlockedCard
    let form: QuestionForm
    let store: BlockedCardStore
    let maxHeight: CGFloat
    @State private var draft: QuestionFormDraft
    @State private var headerHeight: CGFloat = 0
    @State private var bottomChromeHeight: CGFloat = 0
    @FocusState private var isTextFocused: Bool

    init(card: BlockedCard, form: QuestionForm, store: BlockedCardStore, maxHeight: CGFloat) {
        self.card = card
        self.form = form
        self.store = store
        self.maxHeight = maxHeight
        // Options already checked in the terminal stay checked.
        let shown = card.dialog.options.filter { $0.role == .answer }
        let checked = Set(
            shown.enumerated().compactMap { idx, option -> Int? in
                guard card.dialog.focus.checked.contains(option.ordinal) else { return nil }
                if card.dialog.isScrolled, let number = option.number, number > 0 {
                    return number - 1
                }
                return idx
            })
        _draft = State(initialValue: QuestionFormDraft(form: form, checked: checked))
    }

    private var question: ChatQuestion { draft.question }
    private var page: Int { draft.page }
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
            + headerHeight
            + stackSpacing
            + (bottomChromeHeight > 0 ? bottomChromeHeight + stackSpacing : 0)
        return max(isVeryCompactHeight ? 68 : 96, maxHeight - fixedChrome)
    }

    private var detail: String {
        draft.isSkipped
            ? String(
                localized: "\(page + 1) of \(form.questions.count), skipped",
                comment: "Question card header: the current question of the total, which is skipped")
            : String(localized: "\(page + 1) of \(form.questions.count)")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            BlockedCardHeader(
                symbol: card.dialog.symbol, title: String(localized: "Question"), detail: detail,
                isActing: store.progress == .acting, collapse: { store.isCollapsed = true })
            .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded() } action: { height in
                if abs(height - headerHeight) > 0.5 { headerHeight = height }
            }
            BlockedScrollingContent(maxHeight: scrollingMaxHeight, edgeFadeHeight: edgeFadeHeight) {
                VStack(alignment: .leading, spacing: stackSpacing) {
                    prompt
                    options
                    if let preview {
                        BlockedOptionPreview(text: preview)
                    }
                }
                .disabled(!isReady)
            }
            // A page starts at its top.
            .id(page)
            .padding(.top, stackSpacing)
            bottomChrome
                .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded() } action: { height in
                    if abs(height - bottomChromeHeight) > 0.5 { bottomChromeHeight = height }
                }
                .padding(.top, bottomChromeHeight > 0 ? stackSpacing : 0)
        }
    }

    private var bottomChrome: some View {
        VStack(alignment: .leading, spacing: stackSpacing) {
            // Below the scrolling part, so the field stays in view over the
            // keyboard it raises.
            controls
                .disabled(!isReady)
            if form.skipsPageByPage {
                BlockedCardFooter(
                    notice: store.notice, stopTitle: card.dialog.stopTitle, isReady: isReady,
                    canStop: isReady && !draft.isSkipped, stop: skip)
            } else {
                BlockedCardFooter(
                    notice: store.notice, stopTitle: card.dialog.stopTitle, isReady: isReady, canStop: store.canStop,
                    stop: stop,
                    asideTitle: chat?.label, aside: chatInstead)
            }
        }
    }

    private var prompt: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let header = question.header, !header.isEmpty {
                Text(verbatim: header)
                    .font(chatFonts.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            Text(verbatim: question.text)
                .font(chatFonts.body.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// One list either way: check boxes where any number answer, else
    /// marks that show which one does.
    private var options: some View {
        BlockedOptionGroup {
            ForEach(Array(question.options.enumerated()), id: \.offset) { @Sendable index, option in
                MainActorContent {
                    if question.isMultiSelect {
                        BlockedOptionRow(
                            label: option.label, detail: option.detail, mark: .check(draft.isChecked(index)),
                            isCompact: isCompactLayout
                        ) {
                            draft.toggle(index)
                        }
                        .divided(index > 0)
                    } else {
                        BlockedOptionRow(
                            label: option.label, detail: option.detail, mark: .choice(draft.isChosen(index)),
                            isCompact: isCompactLayout
                        ) {
                            choose(index)
                        }
                        .divided(index > 0)
                    }
                }
            }
        }
    }

    /// The chosen option's preview, on a question whose options have them.
    private var preview: String? {
        guard question.hasPreviews else { return nil }
        return question.options.indices.first(where: draft.isChosen).flatMap { question.options[$0].preview }
    }

    /// Claude's `Chat about this`: no answers, a conversation instead. It
    /// stands apart from the options, which it isn't one of.
    private var chat: DialogOption? {
        card.dialog.options.first { $0.role == .chat }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: stackSpacing) {
            // Antigravity CLI's multi-select page takes one too: its
            // `Write-in...` goes with the checks. Claude's page for a
            // question with previews has no row to type into.
            if !question.hasPreviews, !question.isMultiSelect || form.writesInWithSelection {
                let targetPage = page
                BlockedTextField(
                    placeholder: String(localized: "Type your own answer"),
                    text: Binding(
                        get: { draft.texts.indices.contains(targetPage) ? draft.texts[targetPage] : "" },
                        set: { draft.type($0, at: targetPage) }),
                    isFocused: $isTextFocused,
                    isCompact: isCompactLayout)
                .id(targetPage)
            }
            HStack(spacing: 8) {
                if page > 0 {
                    Button {
                        go(to: page - 1)
                    } label: {
                        Label("Back", systemImage: "chevron.backward")
                    }
                    .buttonStyle(BlockedButtonStyle(isCompact: isCompactLayout))
                }
                BlockedPrimaryButton(
                    title: draft.isLastPage ? String(localized: "Submit Answers") : String(localized: "Next"),
                    isCompact: isCompactLayout,
                    action: advance
                )
                .disabled(draft.isLastPage ? draft.answers == nil : draft.answer(at: page) == nil)
            }
        }
    }

    // MARK: Answers

    /// An option answers a single-select question and moves on, as a digit
    /// does in the terminal; the last page waits for Submit. Beside
    /// previews the page stays, to compare them.
    private func choose(_ index: Int) {
        isTextFocused = false
        draft.choose(index)
    }

    private func advance() {
        if draft.isLastPage {
            guard let answers = draft.answers else { return }
            isTextFocused = false
            Task { await store.submit(answers, shownCard: card) }
        } else {
            go(to: page + 1)
        }
    }

    private func go(to target: Int) {
        isTextFocused = false
        draft.go(to: target)
    }

    /// Antigravity CLI's Skip: the page the card shows goes out skipped
    /// with the answers (`QuestionFormDraft.skip`).
    private func skip() {
        isTextFocused = false
        draft.skip()
    }

    private func stop() {
        isTextFocused = false
        Task { await store.perform(.dismiss, shownCard: card) }
    }

    private func chatInstead() {
        guard let chat else { return }
        isTextFocused = false
        Task { await store.perform(.choose(ordinal: chat.ordinal), shownCard: card) }
    }
}
