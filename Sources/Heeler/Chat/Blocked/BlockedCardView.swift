import SwiftUI

extension BlockedCard {
    /// Multiple-choice questions open in a full-height resizable drawer so all
    /// options are visible at once, while letting the user drag down to peek
    /// at conversation scrollback.
    var opensFullScreenDrawer: Bool {
        if QuestionForm(card: self) != nil { return true }
        switch dialog.kind {
        case .claudeQuestion, .codexQuestion, .codexAsyncQuestion, .ompQuestion,
             .grokQuestion, .openCodeQuestion, .agyQuestion, .devinQuestion,
             .droidQuestion, .claudeQuestionReview, .ompQuestionReview,
             .droidQuestionReview:
            return true
        default:
            return false
        }
    }
}

enum BlockedDrawerDetent: Equatable, Sendable {
    case full
    case standard
    case peek
}

enum BlockedDrawerSnapOutcome: Equatable, Sendable {
    case detent(BlockedDrawerDetent)
    case collapse
}

/// Pure height and drag-snap math for the resizable blocked-card drawer.
struct BlockedDrawerSizing: Equatable, Sendable {
    let standardMaxHeight: CGFloat
    let fullMaxHeight: CGFloat
    let defaultsToFull: Bool

    init(standardMaxHeight: CGFloat, fullMaxHeight: CGFloat?, defaultsToFull: Bool) {
        let safeStandard = max(120, standardMaxHeight)
        self.standardMaxHeight = safeStandard
        self.fullMaxHeight = max(safeStandard, fullMaxHeight ?? safeStandard)
        self.defaultsToFull = defaultsToFull
    }

    var isResizable: Bool {
        fullMaxHeight > peekMaxHeight + 24
    }

    var defaultDetent: BlockedDrawerDetent {
        defaultsToFull ? .full : .standard
    }

    var peekMaxHeight: CGFloat {
        let target = (fullMaxHeight * 0.42).rounded()
        return min(standardMaxHeight, max(180, target))
    }

    var collapseThreshold: CGFloat {
        max(120, peekMaxHeight - 64)
    }

    func height(for detent: BlockedDrawerDetent) -> CGFloat {
        switch detent {
        case .full: fullMaxHeight
        case .standard: standardMaxHeight
        case .peek: peekMaxHeight
        }
    }

    func draggedHeight(from startHeight: CGFloat, translationY: CGFloat) -> CGFloat {
        let clampedStart = min(max(startHeight, 132), fullMaxHeight)
        return min(fullMaxHeight, max(132, (clampedStart - translationY).rounded()))
    }

    func snapOutcome(
        from startHeight: CGFloat,
        translationY: CGFloat,
        predictedEndTranslationY: CGFloat
    ) -> BlockedDrawerSnapOutcome {
        let projected = startHeight - predictedEndTranslationY
        if projected < collapseThreshold {
            return .collapse
        }
        let candidates: [BlockedDrawerDetent] =
            if defaultsToFull {
                [.full, .peek]
            } else if fullMaxHeight - standardMaxHeight > 40, standardMaxHeight - peekMaxHeight > 40 {
                [.full, .standard, .peek]
            } else {
                [.full, .peek]
            }
        let clampedProjected = min(fullMaxHeight, max(peekMaxHeight, projected))
        let best = candidates.min { abs(height(for: $0) - clampedProjected) < abs(height(for: $1) - clampedProjected) }
            ?? defaultDetent
        return .detent(best)
    }

    func toggledDetent(from current: BlockedDrawerDetent) -> BlockedDrawerDetent {
        if defaultsToFull {
            return current == .full ? .peek : .full
        }
        switch current {
        case .full: return .standard
        case .standard: return .full
        case .peek: return .standard
        }
    }
}

/// A Blocked Agent's dialog in the Composer's place (ADR 0024): the
/// program's own choices as native buttons, answered with keys. Labels are
/// the program's text. The first plain way to go on is the card's one
/// filled button, with the decline beside it in the destructive color. The
/// options that also save a rule or switch the permission mode fold under
/// one row below, and say what they keep when shown. Nothing asks for
/// confirmation and nothing can be undone, as in the terminal.
struct BlockedCardView: View {
    let store: BlockedCardStore
    /// The tallest the card's content grows before it scrolls in standard mode.
    let maxHeight: CGFloat
    /// Full available height for full-screen drawers (multiple-choice questions
    /// open here by default; any card can be dragged up to this height or down
    /// to peek at scrollback).
    var fullMaxHeight: CGFloat? = nil
    let openTerminal: () -> Void
    @State private var userDetent: BlockedDrawerDetent?
    @State private var dragStartHeight: CGFloat?
    @State private var dragTranslationY: CGFloat = 0
    @State private var measuredCardHeight: CGFloat = 0
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.fitsAgentDetailToWindow) private var fitsAgentDetailToWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let grabberStripHeight: CGFloat = 18

    private var activeCard: BlockedCard? {
        if case .card(let card) = store.content { return card }
        return nil
    }

    private var drawerSizing: BlockedDrawerSizing {
        BlockedDrawerSizing(
            standardMaxHeight: maxHeight,
            fullMaxHeight: fullMaxHeight,
            defaultsToFull: activeCard?.opensFullScreenDrawer == true)
    }

    private var activeDetent: BlockedDrawerDetent {
        userDetent ?? drawerSizing.defaultDetent
    }

    /// The receipt that stands in the card's place.
    private var shownDelivery: AnswerDelivery? {
        store.delivery.flatMap { $0.replacesCard ? $0 : nil }
    }

    private var showsResizeGrabber: Bool {
        shownDelivery == nil
            && !store.isCollapsed
            && store.content != nil
            && drawerSizing.isResizable
    }

    private var effectiveMaxHeight: CGFloat {
        if let dragStartHeight {
            return drawerSizing.draggedHeight(from: dragStartHeight, translationY: dragTranslationY)
        }
        return drawerSizing.height(for: activeDetent)
    }

    private var contentMaxHeight: CGFloat {
        let grabberReserve = showsResizeGrabber ? Self.grabberStripHeight : 0
        return max(120, effectiveMaxHeight - grabberReserve)
    }

    private var isCompactLayout: Bool {
        verticalSizeClass == .compact || fitsAgentDetailToWindow || contentMaxHeight <= 360
    }

    private var isVeryCompactHeight: Bool {
        verticalSizeClass == .compact || contentMaxHeight <= 280
    }

    private var cardPadding: EdgeInsets {
        let topBase: CGFloat = isVeryCompactHeight ? 8 : (isCompactLayout ? 10 : 12)
        let top: CGFloat = showsResizeGrabber ? max(2, topBase - 8) : topBase
        if isVeryCompactHeight {
            return EdgeInsets(top: top, leading: 10, bottom: 8, trailing: 10)
        } else if isCompactLayout {
            return EdgeInsets(top: top, leading: 10, bottom: 10, trailing: 10)
        } else {
            return EdgeInsets(top: top, leading: 12, bottom: 12, trailing: 12)
        }
    }

    private func toggleDrawerDetent() {
        let next = drawerSizing.toggledDetent(from: activeDetent)
        if reduceMotion {
            userDetent = next
        } else {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                userDetent = next
            }
        }
    }

    private var resizeGrabber: some View {
        Capsule()
            .fill(Color.secondary.opacity(0.45))
            .frame(width: 36, height: 4)
            .frame(maxWidth: .infinity)
            .frame(height: Self.grabberStripHeight)
            .contentShape(.rect)
            .onTapGesture {
                toggleDrawerDetent()
            }
            .gesture(
                DragGesture(minimumDistance: 6, coordinateSpace: .global)
                    .onChanged { value in
                        if dragStartHeight == nil {
                            let base = drawerSizing.height(for: activeDetent)
                            dragStartHeight = measuredCardHeight > 0 ? min(base, measuredCardHeight) : base
                        }
                        dragTranslationY = value.translation.height
                    }
                    .onEnded { value in
                        let start = dragStartHeight ?? drawerSizing.height(for: activeDetent)
                        let outcome = drawerSizing.snapOutcome(
                            from: start,
                            translationY: value.translation.height,
                            predictedEndTranslationY: value.predictedEndTranslation.height)
                        let apply = {
                            dragStartHeight = nil
                            dragTranslationY = 0
                            switch outcome {
                            case .detent(let detent):
                                userDetent = detent
                            case .collapse:
                                userDetent = nil
                                store.isCollapsed = true
                            }
                        }
                        if reduceMotion {
                            apply()
                        } else {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.86), apply)
                        }
                    }
            )
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(activeDetent == .full ? String(localized: "Resize drawer down") : String(localized: "Expand drawer"))
            .accessibilityHint(String(localized: "Drag up or down to resize, or tap to toggle between full height and peek view."))
            .accessibilityAction { toggleDrawerDetent() }
            .accessibilityIdentifier("chat.blocked-card.grabber")
    }

    var body: some View {
        VStack(spacing: 0) {
            if showsResizeGrabber {
                resizeGrabber
            }
            Group {
                if let delivery = shownDelivery, let card = delivery.request.card {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(verbatim: card.dialog.subject.question ?? card.dialog.title)
                            .font(.headline).lineLimit(3)
                        AnswerDeliveryRow(delivery: delivery, store: store)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .opacity(delivery.phase == .sent ? 0.68 : 1)
                } else if store.isCollapsed {
                    BlockedCollapsedBar(store: store)
                } else {
                    switch store.content {
                    case .card(let card):
                        Group {
                            if let draft = store.formDraft(for: card) {
                                QuestionFormCard(card: card, draft: draft, store: store, maxHeight: contentMaxHeight)
                            } else {
                                BlockedDialogCard(card: card, store: store, maxHeight: contentMaxHeight)
                            }
                        }
                        .id(store.dialogGeneration)
                    case .generic(let excerpt):
                        GenericDialogCard(excerpt: excerpt, store: store, maxHeight: contentMaxHeight, openTerminal: openTerminal)
                    case .unreadable:
                        UnreadableDialogCard(store: store, maxHeight: contentMaxHeight, openTerminal: openTerminal)
                    case .none:
                        BlockedReadingCard()
                    }
                }
            }
            .padding(cardPadding)
        }
        .background(ChatVisualStyle.approvalCardBackground, in: BlockedCardStyle.cardShape)
        .overlay(
            BlockedCardStyle.cardShape
                .strokeBorder(ChatVisualStyle.approvalCardBorder, lineWidth: 1)
                .allowsHitTesting(false))
        .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded() } action: { height in
            if abs(height - measuredCardHeight) > 0.5 { measuredCardHeight = height }
        }
        .onChange(of: store.dialogGeneration) { _, _ in
            userDetent = nil
            dragStartHeight = nil
            dragTranslationY = 0
        }
        .onChange(of: store.isCollapsed) { wasCollapsed, isCollapsed in
            if wasCollapsed && !isCollapsed {
                userDetent = nil
                dragStartHeight = nil
                dragTranslationY = 0
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.blocked-card")
    }
}

/// herdr reports the Agent Blocked and no read has shown its dialog yet
/// (`BlockedCardStore.replacesComposer`). The status chip already says
/// Blocked, so the place only shows that Chat is reading.
private struct BlockedReadingCard: View {
    var body: some View {
        ProgressView()
            .frame(maxWidth: .infinity, minHeight: 44)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Reading the Agent's screen")
            .accessibilityIdentifier("chat.blocked-reading")
    }
}

struct AnswerDeliveryRow: View {
    let delivery: AnswerDelivery
    let store: BlockedCardStore

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            switch delivery.phase {
            case .answering: ProgressView().controlSize(.small)
            case .sent: Image(systemName: "checkmark.circle.fill").foregroundStyle(.secondary)
            case .notDelivered: Image(systemName: "exclamationmark.circle")
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: delivery.request.selection).lineLimit(3)
                switch delivery.phase {
                case .answering: Text("Answering")
                case .sent: Text("Sent")
                case .notDelivered: Text("Not delivered")
                }
            }
            .accessibilityElement(children: .combine)
            if delivery.phase == .notDelivered {
                Button("Retry") { Task { await store.retryDelivery(delivery) } }
                    .buttonStyle(.bordered)
                    .disabled(delivery.awaitingReconnect || store.isDisarmed)
                    .accessibilityIdentifier("chat.answer.retry")
            }
        }
        .accessibilityIdentifier("chat.answer.delivery")
    }
}

// MARK: - Known dialogs

private struct BlockedDialogCard: View {
    @Environment(\.chatFonts) private var chatFonts
    let card: BlockedCard
    let store: BlockedCardStore
    let maxHeight: CGFloat
    @State private var text = ""
    @State private var isAddingNote = false
    @State private var isEditingProjectRule = false
    @State private var projectRuleText = ""
    /// Whether the answers past the decision show (`moreAnswers`).
    @State private var showsMoreAnswers = false
    @State private var selection: Set<Int>
    /// The answer tapped beside the previews, by ordinal, until the
    /// terminal's focus has followed it (`showPreview`).
    @State private var previewChoice: Int?
    @State private var headerHeight: CGFloat = 0
    @State private var bottomChromeHeight: CGFloat = 0
    @FocusState private var isTextFocused: Bool
    @FocusState private var isProjectRuleFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.fitsAgentDetailToWindow) private var fitsAgentDetailToWindow

    init(card: BlockedCard, store: BlockedCardStore, maxHeight: CGFloat) {
        self.card = card
        self.store = store
        self.maxHeight = maxHeight
        _selection = State(initialValue: card.dialog.focus.checked)
    }

    private var dialog: BlockedDialog { card.dialog }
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
    private var isReady: Bool {
        store.takesAnswers && (!dialog.program.pinsComposerToSession || (card.target != nil
            && ([.devinWorkspaceTrust, .droidWorkspaceTrust].contains(dialog.kind) || card.request?.callID != nil)))
    }
    private var hasText: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var headerDetail: String? {
        if dialog.kind == .devinQuestion, let questions = card.request?.questions, questions.count > 1,
           let index = questions.firstIndex(where: { $0.text == dialog.subject.question }) {
            return String(localized: "\(index + 1) of \(questions.count)")
        }
        return dialog.positionLabel ?? dialog.pageLabel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            BlockedCardHeader(
                symbol: dialog.symbol, title: dialog.cardTitle, detail: headerDetail,
                isActing: store.progress == .acting,
                lineLimit: dialog.asksInTitle ? nil : 2,
                addNote: offersHeaderNoteAction ? {
                    isAddingNote = true
                    isTextFocused = true
                } : nil,
                isReady: isReady,
                collapse: { store.isCollapsed = true })
            .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded() } action: { height in
                if abs(height - headerHeight) > 0.5 { headerHeight = height }
            }
            BlockedScrollingContent(maxHeight: scrollingMaxHeight, edgeFadeHeight: edgeFadeHeight) {
                VStack(alignment: .leading, spacing: stackSpacing) {
                    if let source {
                        Label {
                            Text(verbatim: source)
                        } icon: {
                            Image(systemName: "arrow.triangle.branch")
                        }
                        .font(chatFonts.footnote.weight(.medium))
                        .foregroundStyle(.secondary)
                    }
                    content
                    // A note or project-rule editor takes the answers' place:
                    // its buttons send the same answers with it.
                    if !isAddingNote && !isEditingProjectRule {
                        choices
                    }
                }
                .disabled(!isReady)
            }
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
            if pinsChoices && !isAddingNote && !isEditingProjectRule {
                pinnedDecision
                    .disabled(!isReady)
            }
            // Below the scrolling part, so a field stays in view over the
            // keyboard it raises.
            textEntry
                .disabled(!isReady)
            if canGoBackQuestion {
                Button {
                    perform(.previousQuestion)
                } label: {
                    Label("Back", systemImage: "chevron.backward")
                }
                .buttonStyle(BlockedButtonStyle(isCompact: true))
                .disabled(!isReady || dialog.answersHeld || dialog.hasTypedText || dialog.focus.feedbackOrdinal != nil)
                .accessibilityIdentifier("chat.blocked.question.back")
            }
            // Above Stop, under any field: what Stop does.
            if [.ompQuestion, .ompQuestionReview].contains(dialog.kind) {
                Text("Stop cancels the question and ends Oh My Pi's turn.")
                    .font(chatFonts.footnote)
                    .foregroundStyle(.secondary)
            }
            BlockedCardFooter(
                notice: store.notice, stopTitle: stopTitle, isReady: isReady, canStop: store.canStop,
                stop: { perform(.dismiss) },
                asideTitle: chat?.label,
                aside: {
                    if let chat { perform(.choose(ordinal: chat.ordinal)) }
                })
        }
    }

    /// Claude's `Chat about this`: no answer, a conversation instead. It
    /// stands apart from the answers, as on a question form.
    private var chat: DialogOption? {
        dialog.options.first { $0.role == .chat }
    }

    private var isWorkspaceTrust: Bool {
        [.claudeWorkspaceTrust, .codexWorkspaceTrust, .agyWorkspaceTrust, .devinWorkspaceTrust, .droidWorkspaceTrust]
            .contains(dialog.kind)
    }

    private var usesDecisionLayout: Bool {
        if dialog.subject.showsPreviews { return false }
        if dialog.kind == .ompQuestion {
            if dialog.focus.notesText != nil { return false }
            if case .select = dialog.subject.ompFieldKind { return false }
            if case .text = dialog.subject.ompFieldKind { return false }
        }
        if isMultiSelect { return false }
        return true
    }

    /// The primary approval/decline decision and remaining options for
    /// non-trust dialogs that have a lead action.
    private var decisionParts: (lead: DialogOption, decline: DialogOption?, rest: [DialogOption])? {
        guard usesDecisionLayout, !isWorkspaceTrust else { return nil }
        let buttons = dialog.options.filter { ![.otherText, .next, .chat].contains($0.role) }
        guard let lead = buttons.first(where: { [.approve, .trust, .submit].contains($0.role) }) else { return nil }
        let decline = buttons.first { $0.role == .decline }
        let rest = buttons.filter { $0.ordinal != lead.ordinal && $0.ordinal != decline?.ordinal }
        return (lead, decline, rest)
    }

    /// Trust screens and permission/decision cards pin their primary answers
    /// below the scrolling content so the command, diff, or plan scrolls while
    /// primary Allow / Decline buttons stay visible and tappable.
    private var pinsChoices: Bool {
        isWorkspaceTrust || decisionParts != nil
    }

    private var supportsNoteEntry: Bool {
        switch dialog.kind {
        case .claudeBash, .claudeFileEdit, .claudeFileCreate, .claudeFileRead:
            true
        case .agyCommand where dialog.subject.toolName == nil:
            true
        default:
            false
        }
    }

    private var offersHeaderNoteAction: Bool {
        supportsNoteEntry && !isAddingNote && !isEditingProjectRule
    }

    private var measuredFixedChromeHeight: CGFloat {
        outerVerticalPadding
            + headerHeight
            + stackSpacing
            + (bottomChromeHeight > 0 ? bottomChromeHeight + stackSpacing : 0)
    }

    private var scrollingMaxHeight: CGFloat {
        let floor: CGFloat = isVeryCompactHeight ? 68 : 96
        return max(floor, maxHeight - measuredFixedChromeHeight)
    }

    /// Esc, named for what it does when no option sends it. While an answer
    /// is unconfirmed the options wait, decline too, so Esc shows as the
    /// way out; it says Stop then, rather than repeat the declining option.
    private var stopTitle: String? {
        if dialog.stopsFromCard { return dialog.stopTitle }
        return dialog.canStop && store.progress == .unconfirmed ? String(localized: "Stop") : nil
    }

    /// Who asked, when a subagent did.
    private var source: String? {
        guard let suffix = dialog.sourceSuffix, !suffix.isEmpty else { return nil }
        return suffix.prefix(1).uppercased() + suffix.dropFirst()
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        let subject = dialog.subject
        switch dialog.kind {
        case .devinPermission, .droidPermission:
            BlockedCodeBox(text: card.request?.summary ?? subject.command ?? subject.filePath ?? "",
                           isCommand: subject.command != nil, isCompact: isCompactLayout)
            if let patch = card.patch {
                BlockedChangeBox(lines: patch.components(separatedBy: "\n"), marksChanges: true, isCompact: isCompactLayout)
            }
            if let change = card.request?.fileChanges?.files.first {
                BlockedChangeBox(lines: change.hunks.flatMap(\.lines), marksChanges: true, isCompact: isCompactLayout)
                if !change.isComplete { Text("Diff excerpt").font(chatFonts.caption).foregroundStyle(.secondary) }
            } else if !subject.changeLines.isEmpty {
                BlockedChangeBox(lines: subject.changeLines, marksChanges: true, isCompact: isCompactLayout)
            }
        case .devinQuestion, .droidQuestion, .droidQuestionReview:
            BlockedCardText(dialog.body.joined(separator: "\n"))
                .copiesQuestion(card.fullQuestion)
        case .devinPlan, .droidSpec, .droidSpecAutonomy, .droidSpecFeedback:
            BlockedPlanBox(text: card.request?.summary ?? dialog.body.joined(separator: "\n"))
        case .claudeBash:
            if let description = card.request?.detail ?? subject.commandDescription {
                BlockedCardText(description)
            }
            BlockedCodeBox(text: card.request?.summary ?? subject.command ?? "", isCommand: true, isCompact: isCompactLayout)
        case .codexExec:
            if let reason = subject.reason {
                BlockedCardText(reason)
            }
            BlockedCodeBox(text: subject.command ?? card.request?.summary ?? "", isCommand: true, isCompact: isCompactLayout)
        case .claudeFileEdit, .claudeFileCreate:
            BlockedCodeBox(text: card.request?.summary ?? subject.filePath ?? "", isCompact: isCompactLayout)
            if !subject.changeLines.isEmpty {
                BlockedChangeBox(lines: subject.changeLines, marksChanges: dialog.kind == .claudeFileEdit, isCompact: isCompactLayout)
            }
        case .claudeFileRead:
            BlockedCodeBox(text: card.request?.summary ?? subject.filePath ?? "", isCompact: isCompactLayout)
        case .codexPatch:
            if let description = dialog.body.first(where: { $0.hasPrefix("Description:") }) {
                BlockedCardText(
                    description.dropFirst("Description:".count).trimmingCharacters(in: .whitespaces))
            }
            BlockedCodeBox(text: subject.destinations.joined(separator: "\n"), isCompact: isCompactLayout)
        case .claudeFetch:
            BlockedCodeBox(text: card.request?.summary ?? subject.url ?? "", isCompact: isCompactLayout)
            if let prompt = card.request?.detail ?? subject.prompt {
                BlockedCardText(prompt)
            }
        case .claudePlan:
            // The call's Markdown unless the screen shows another plan; the
            // screen's rows leave out the question the options answer.
            let shown = dialog.body.filter { !$0.hasPrefix("Claude has written up a plan") }
            BlockedPlanBox(text: BlockedRequestMatch.claudePlanText(call: card.request?.summary, shownRows: shown))
        case .claudeQuestion, .codexQuestion, .codexAsyncQuestion, .ompQuestion, .grokQuestion, .openCodeQuestion,
            .agyQuestion:
            VStack(alignment: .leading, spacing: 4) {
                // Codex's asynchronous questions name their page by the
                // question itself, and `Question i/n` shows in the header
                // as `i of n`, so neither repeats here.
                if let progress = dialog.progress, dialog.kind != .codexAsyncQuestion, dialog.questionPage == nil {
                    Text(verbatim: progress)
                        .font(chatFonts.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                if subject.clippedQuestionIndicator != nil, card.askedQuestion == nil {
                    Text("Only part of this question fits on the terminal screen.")
                        .font(chatFonts.footnote)
                        .foregroundStyle(.secondary)
                }
                if dialog.kind == .ompQuestion {
                    let shownQuestion = subject.question ?? dialog.title
                    let contextLines = dialog.body.filter { $0 != shownQuestion }
                    if !contextLines.isEmpty {
                        BlockedCardText(contextLines.joined(separator: "\n"))
                            .padding(.bottom, 2)
                    }
                }
                Text(verbatim: card.fullQuestion.text)
                    .font(chatFonts.body.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .copiesQuestion(card.fullQuestion)
                if case .text(_, _, _, let rangeHint?, _) = subject.ompFieldKind {
                    Text(verbatim: rangeHint)
                        .font(chatFonts.footnote)
                        .foregroundStyle(.secondary)
                }
                if let fieldError = ompFieldError {
                    Label {
                        Text(verbatim: fieldError)
                            .foregroundStyle(.secondary)
                    } icon: {
                        Image(systemName: "exclamationmark.circle")
                            .foregroundStyle(BlockedCardStyle.caution)
                    }
                    .font(chatFonts.footnote)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        case .claudeQuestionReview, .ompQuestionReview:
            // Not on the answers' fill: these rows answer nothing.
            VStack(alignment: .leading, spacing: 10) {
                if subject.reviewAnswers.isEmpty {
                    ForEach(Array(dialog.body.enumerated()), id: \.offset) { @Sendable _, line in
                        MainActorContent {
                            Text(verbatim: line)
                                .font(chatFonts.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    ForEach(Array(subject.reviewAnswers.enumerated()), id: \.offset) { @Sendable index, pair in
                        MainActorContent {
                            if index > 0 {
                                Divider()
                            }
                            VStack(alignment: .leading, spacing: 1) {
                                Text(verbatim: pair.question)
                                    .font(chatFonts.footnote)
                                    .foregroundStyle(.secondary)
                                if pair.answer.isEmpty {
                                    Text("Not answered")
                                        .foregroundStyle(.secondary)
                                } else {
                                    Text(verbatim: pair.answer)
                                }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 2)
        case .claudeWorkspaceTrust, .codexWorkspaceTrust, .agyWorkspaceTrust, .devinWorkspaceTrust, .droidWorkspaceTrust:
            if [.devinWorkspaceTrust, .droidWorkspaceTrust].contains(dialog.kind), let host = store.hostName { BlockedCardText(host) }
            BlockedCodeBox(text: subject.workspacePath ?? "", isCompact: isCompactLayout)
            // Codex's note on a folder below a repository's root, then the
            // root.
            ForEach(Array(dialog.body.filter { $0 != subject.workspacePath }.enumerated()), id: \.offset) { @Sendable item in
                MainActorContent {
                    if item.element == subject.workspaceRoot {
                        BlockedCodeBox(text: item.element, isCompact: isCompactLayout)
                    } else {
                        BlockedCardText(item.element)
                    }
                }
            }
        case .codexAsyncCollapsed:
            BlockedCardText(dialog.collapsedQuestionsNote)
        case .ompApproval:
            if let reason = subject.reason {
                BlockedCardText(reason)
            }
            if let command = subject.command {
                BlockedCodeBox(text: card.request?.summary ?? command, isCommand: true, isCompact: isCompactLayout)
            }
            // The other rows OMP gives the tool, such as `Origin:`.
            let details = dialog.body.filter { !$0.hasPrefix("Command:") && !$0.hasPrefix("Reason:") }
            ForEach(Array(details.enumerated()), id: \.offset) { @Sendable item in
                MainActorContent {
                    BlockedCardText(item.element)
                }
            }
        case .grokPermission:
            grokPermission
        case .grokCancelTurn:
            BlockedCardText(String(localized: "Subagents are still running."))
            if let count = dialog.body.first {
                BlockedCardText(count)
            }
        case .grokFork:
            BlockedCardText(
                String(localized: "Either answer forks this conversation and moves Grok Build to the fork. Chat stays here and holds messages until you switch back with /resume in the terminal."))
        case .openCodePermission:
            // The action and its target, then OpenCode's lines about it; a
            // command has only its `$` line, shown as the target instead.
            if let target = dialog.body.first ?? card.request?.summary ?? subject.command {
                BlockedCodeBox(text: target, isCommand: dialog.body.isEmpty && subject.command != nil, isCompact: isCompactLayout)
            }
            let notes = subject.notes.filter { !dialog.body.isEmpty || !$0.hasPrefix("$ ") }
            ForEach(Array(notes.enumerated()), id: \.offset) { @Sendable item in
                MainActorContent {
                    BlockedCardText(item.element)
                }
            }
            if let focused = dialog.focus.focusedOrdinal, focused != 1, let option = dialog.option(focused) {
                BlockedCardText(String(localized: "Selected in the terminal: \(option.label)"))
            }
        case .agyCommand:
            if dialog.subject.toolName == "plan" {
                BlockedPlanBox(text: dialog.body.joined(separator: "\n"))
            } else {
                if let summary = card.request?.detail {
                    BlockedCardText(summary)
                }
                // What the screen shows; the call fills in only what it cut.
                BlockedCodeBox(
                    text: BlockedRequestMatch.agyRequest(on: dialog, call: card.request),
                    isCommand: dialog.subject.toolName == nil,
                    isCompact: isCompactLayout)
            }
        case .agySubagentApproval:
            BlockedCodeBox(
                text: subject.command ?? dialog.body.joined(separator: "\n"),
                isCommand: subject.command != nil,
                isCompact: isCompactLayout)
        case .agyFileEdit, .agyFileCreate:
            BlockedCodeBox(text: BlockedRequestMatch.agyRequest(on: dialog, call: card.request), isCompact: isCompactLayout)
            let lines = BlockedRequestMatch.agyChanges(on: dialog, call: card.request)
            if !lines.isEmpty {
                BlockedChangeBox(lines: lines, marksChanges: true, isCompact: isCompactLayout)
            }
        case .agyFileAccess:
            let path = BlockedRequestMatch.agyRequest(on: dialog, call: card.request)
            let display: String = if let action = subject.toolName, !action.isEmpty, !path.hasPrefix("\(action): ") {
                "\(action): \(path)"
            } else {
                path
            }
            BlockedCodeBox(text: display, isCompact: isCompactLayout)
            let notes = Array(dialog.body.dropFirst())
            if !notes.isEmpty {
                BlockedCardText(notes.joined(separator: "\n"))
            }
        case .codexNetwork:
            EmptyView()
        }
    }

    /// A command under its description; a file by itself, since the title
    /// names the tool; else the card's own words, unless the title already
    /// asks them, as before a subagent starts.
    @ViewBuilder
    private var grokPermission: some View {
        let subject = dialog.subject
        if let command = subject.command {
            if let description = subject.commandDescription {
                BlockedCardText(description)
            }
            BlockedCodeBox(text: card.request?.summary ?? command, isCommand: true, isCompact: isCompactLayout)
        } else if let path = subject.filePath {
            BlockedCodeBox(text: card.request?.summary ?? path, isCompact: isCompactLayout)
        } else if let description = dialog.body.first, !dialog.asksInTitle {
            BlockedCardText(description)
        }
    }

    // MARK: Choices

    /// Matches the planners: Claude's page with a `Next` button, and
    /// Antigravity CLI's answers with check boxes. Oh My Pi's stay in the
    /// terminal.
    private var canGoBackQuestion: Bool {
        if dialog.kind == .agyQuestion, let page = dialog.questionPage, page.index > 1 {
            return true
        }
        if dialog.kind == .claudeQuestionReview {
            return true
        }
        if dialog.kind == .claudeQuestion,
            dialog.subject.questionHeaders.count > 1,
            dialog.progress == nil || dialog.progress != dialog.subject.questionHeaders.first
        {
            return true
        }
        return false
    }

    private var isMultiSelect: Bool { dialog.isMultiSelect }

    /// What sends a multi-select page's answers: Claude's button, or
    /// Antigravity CLI's Enter, which turns to the next question until the
    /// last. Also what sends the answer chosen beside its preview: Claude's
    /// Enter, and an Oh My Pi HTML form's text or dropdown field.
    private var selectionTitle: String {
        if let button = dialog.options.first(where: { $0.role == .next }) { return button.label }
        // A page of Claude's or Oh My Pi's multi-question form turns to the
        // next question, or to the review page, which submits.
        if [.claudeQuestion, .ompQuestion].contains(dialog.kind), dialog.subject.questionHeaders.count > 1 {
            return String(localized: "Next")
        }
        return dialog.questionPage.map { $0.index < $0.count } == true
            ? String(localized: "Next")
            : String(localized: "Submit", comment: "Sends the chosen answers on a question's last page")
    }

    /// Antigravity CLI's `Write-in...` or Oh My Pi 19.2.1's `Other:` on a
    /// multi-select question. Enter in its field submits the checked answers
    /// with the text, so the field goes with Submit rather than a Send of its
    /// own.
    private var writeInWithSelection: DialogOption? {
        guard [.agyQuestion, .ompQuestion].contains(dialog.kind), isMultiSelect else { return nil }
        return dialog.options.first { $0.role == .otherText && $0.input != nil }
    }

    /// Sends the checked answers, with `text` written in where given.
    private func selectionButton(writing text: String?) -> some View {
        BlockedPrimaryButton(title: selectionTitle, isCompact: isCompactLayout) {
            perform(.submitSelection(selection, text: text))
        }
        .disabled((selection.isEmpty && text == nil) || dialog.answersHeld)
    }

    /// The answer the terminal has the focus on, which Enter gives. None
    /// while `Chat about this` has it.
    private var focusedAnswer: Int? {
        dialog.options.first { $0.isFocused && $0.role == .answer }?.ordinal
    }

    /// The answer the card marks: the one just tapped, else the terminal's.
    private var chosenAnswer: Int? { previewChoice ?? focusedAnswer }

    /// The preview under the answers: the call's for the chosen answer, or
    /// without a matching call the lines the box shows, which are those of
    /// the answer the terminal is on.
    private var shownPreview: String? {
        if card.askedQuestion != nil { return chosenAnswer.flatMap(dialog.option).flatMap(card.asked)?.preview }
        let lines = dialog.subject.previewLines
        guard focusedAnswer != nil, !lines.isEmpty else { return nil }
        return lines.joined(separator: "\n")
    }

    /// What the box says it left out of the preview shown from the screen.
    private var previewCutNote: String? {
        card.askedQuestion == nil ? dialog.subject.previewCutNote : nil
    }

    /// A question with previews: its answers as one list where one is
    /// chosen, with that one's preview under them. Choosing gives no
    /// answer, as in the terminal, where Enter does (`previewAnswer`): it
    /// moves the terminal's focus, and the box draws that answer's preview.
    @ViewBuilder
    private var previewChoices: some View {
        optionRows(dialog.options.filter { $0.role == .answer }) { option in
            let asked = card.asked(option)
            return BlockedOptionRow(
                label: asked?.label ?? option.label, detail: asked?.detail,
                mark: .choice(option.ordinal == chosenAnswer),
                isCompact: isCompactLayout
            ) {
                showPreview(of: option.ordinal)
            }
        }
        if let shownPreview {
            BlockedOptionPreview(text: shownPreview)
                // The box still shows the last answer's until the focus moves.
                .opacity(previewChoice == nil || card.askedQuestion != nil ? 1 : 0.4)
            if let previewCutNote {
                Text("Claude Code's terminal cuts this preview: \(previewCutNote)")
                    .font(chatFonts.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func showPreview(of ordinal: Int) {
        guard ordinal != focusedAnswer, previewChoice == nil else { return }
        previewChoice = ordinal
        Task {
            await store.perform(.focus(ordinal: ordinal), shownCard: card)
            previewChoice = nil
        }
    }

    @ViewBuilder
    private var choices: some View {
        if dialog.subject.showsPreviews {
            previewChoices
        } else if dialog.kind == .ompQuestion, dialog.focus.notesText != nil {
            EmptyView()
        } else if dialog.kind == .ompQuestion,
            case .select(let currentLabel, let total, _, _) = dialog.subject.ompFieldKind
        {
            ompSelectChoices(currentLabel: currentLabel, total: total)
                .disabled(dialog.answersHeld)
        } else if dialog.kind == .ompQuestion, case .text = dialog.subject.ompFieldKind {
            EmptyView()
        } else if isMultiSelect {
            optionRows(dialog.options.filter { $0.role == .answer }) { option in
                BlockedOptionRow(
                    label: option.label, detail: card.asked(option)?.detail ?? option.detail,
                    mark: .check(selection.contains(option.ordinal)),
                    accessory: noteAccessory(option),
                    isCompact: isCompactLayout
                ) {
                    selection.formSymmetricDifference([option.ordinal])
                }
            }
            .disabled(dialog.answersHeld)
            // With a field, Submit goes under it (`textEntry`).
            if writeInWithSelection == nil {
                selectionButton(writing: nil)
            }
        } else if let parts = decisionParts {
            // Primary Allow / Decline buttons stay pinned below `BlockedScrollingContent`.
            // Secondary options and project rules scroll above them so expanding
            // More Options never pushes the primary decision offscreen.
            let projectPermission = agyProjectPermission
            if projectPermission != nil || !parts.rest.isEmpty {
                VStack(spacing: stackSpacing) {
                    if let projectPermission {
                        if isVeryCompactHeight {
                            moreAnswers(parts.rest, projectPermission: projectPermission)
                        } else {
                            agyProjectAllowRow(
                                context: projectPermission.context,
                                inference: projectPermission.inference)
                            moreAnswers(parts.rest)
                        }
                    } else {
                        moreAnswers(parts.rest)
                    }
                }
                .disabled(dialog.answersHeld)
            }
        } else if !isWorkspaceTrust {
            let buttons = dialog.options.filter { ![.otherText, .next, .chat].contains($0.role) }
            optionRows(buttons, row: answerRow)
                .disabled(dialog.answersHeld)
        }
        if let note = dialog.note {
            Text(verbatim: note)
                .font(chatFonts.footnote)
                .foregroundStyle(.secondary)
        }
        switch dialog.kind {
        case .codexAsyncCollapsed:
            BlockedPrimaryButton(title: String(localized: "Answer Questions"), isCompact: isCompactLayout) {
                perform(.expandQuestions)
            }
        case .codexAsyncQuestion:
            Button {
                perform(.skipQuestion)
            } label: {
                Text("Skip Question")
                    .frame(minHeight: isCompactLayout ? 36 : 44)
                    .contentShape(.rect)
            }
            .font(chatFonts.subheadline)
            .buttonStyle(.borderless)
        case .grokQuestion where dialog.options.contains(where: { $0.role == .otherText }):
            Text("Type your own answer in the terminal.")
                .font(chatFonts.footnote)
                .foregroundStyle(.secondary)
        case .ompQuestion, .ompQuestionReview:
            let typesInTerminal = dialog.options.contains(where: { $0.role == .otherText && $0.input == nil })
            if dialog.focus.composerDraftGuard || dialog.focus.keysMissOptions || typesInTerminal {
                VStack(alignment: .leading, spacing: 4) {
                    if dialog.focus.composerDraftGuard {
                        Text(verbatim: DialogPlanError.composerDraft.message)
                    } else if dialog.focus.keysMissOptions {
                        Text("Oh My Pi's question doesn't have focus. Press ↑ in the terminal to return to it, or Stop to cancel.")
                    }
                    if typesInTerminal {
                        Text("Type your own answer in the terminal.")
                    }
                }
                .font(chatFonts.footnote)
                .foregroundStyle(.secondary)
            }
        case .openCodeQuestion:
            Text("Type your own answer in the terminal.")
                .font(chatFonts.footnote)
                .foregroundStyle(.secondary)
        default:
            EmptyView()
        }
    }

    private var ompFieldError: String? {
        switch dialog.subject.ompFieldKind {
        case .choice(let error), .select(_, _, _, let error), .text(_, _, _, _, let error):
            error
        case nil:
            nil
        }
    }

    private func ompSelectCurrentIndex(total: Int) -> Int {
        if let focused = dialog.focus.focusedOrdinal, (1...total).contains(focused) { return focused }
        if let known = dialog.options.first(where: { !$0.label.isEmpty })?.ordinal, (1...total).contains(known) {
            return known
        }
        return 1
    }

    private static func selectOptionMatches(_ candidate: String, shown: String) -> Bool {
        let cand = DialogRowScanner.comparable(candidate)
        let cur = DialogRowScanner.comparable(shown)
        if cand == cur { return true }
        if shown.hasSuffix("…") {
            let prefix = DialogRowScanner.comparable(String(shown.dropLast()))
            return !prefix.isEmpty && cand.hasPrefix(prefix)
        }
        return false
    }

    /// An Oh My Pi 19.2.1 `<select>` dropdown: lists every option from the
    /// matched transcript `ask` call when available, falling back to a stepper
    /// over the screen's `‹ Label ›  i/N` indicator when no transcript call is
    /// matched.
    @ViewBuilder
    private func ompSelectChoices(currentLabel: String, total: Int) -> some View {
        let currentIndex = ompSelectCurrentIndex(total: total)
        if let asked = card.askedQuestion, asked.options.count == total,
            Self.selectOptionMatches(asked.options[currentIndex - 1].label, shown: currentLabel)
        {
            BlockedOptionGroup {
                ForEach(Array(asked.options.enumerated()), id: \.offset) { @Sendable index, option in
                    MainActorContent {
                        let ordinal = index + 1
                        BlockedOptionRow(
                            label: option.label, detail: option.detail, mark: .choice(ordinal == currentIndex),
                            isCompact: isCompactLayout
                        ) {
                            perform(.choose(ordinal: ordinal))
                        }
                        .divided(index > 0)
                    }
                }
            }
        } else {
            VStack(alignment: .leading, spacing: stackSpacing) {
                HStack(spacing: 8) {
                    Button {
                        perform(.focus(ordinal: currentIndex - 1))
                    } label: {
                        Image(systemName: "chevron.left")
                            .frame(minWidth: 32, minHeight: 32)
                    }
                    .buttonStyle(BlockedButtonStyle(isCompact: true))
                    .disabled(currentIndex <= 1)
                    .accessibilityLabel("Previous Option")

                    VStack(spacing: 2) {
                        Text(verbatim: currentLabel)
                            .font(chatFonts.callout.weight(.semibold))
                            .multilineTextAlignment(.center)
                        Text(String(localized: "\(currentIndex) of \(total)"))
                            .font(chatFonts.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)

                    Button {
                        perform(.focus(ordinal: currentIndex + 1))
                    } label: {
                        Image(systemName: "chevron.right")
                            .frame(minWidth: 32, minHeight: 32)
                    }
                    .buttonStyle(BlockedButtonStyle(isCompact: true))
                    .disabled(currentIndex >= total)
                    .accessibilityLabel("Next Option")
                }
                BlockedPrimaryButton(title: selectionTitle, isCompact: isCompactLayout) {
                    perform(.choose(ordinal: currentIndex))
                }
            }
        }
    }

    /// Primary decision buttons pinned below the scrolling content (`pinsChoices`).
    @ViewBuilder
    private var pinnedDecision: some View {
        if isWorkspaceTrust {
            trustChoices
        } else if let parts = decisionParts {
            decision(going: [parts.lead], leaving: parts.decline.map { [$0] } ?? [])
                .disabled(dialog.answersHeld)
        }
    }

    /// A trust screen's answers, pinned below its text by `pinsChoices`.
    private var trustChoices: some View {
        decision(
            going: dialog.options.filter { $0.role == .trust }, leaving: dialog.options.filter { $0.role != .trust }
        )
        .disabled(dialog.answersHeldByDraft)
    }

    /// The answers that make a card's one decision share a row whatever
    /// order the program lists them in: leaving on the left at its label's
    /// width, going on filled on the right and taking the rest. Labels too
    /// long for one row stack, going on first. Keys follow ordinals, not
    /// this order.
    private func decision(going: [DialogOption], leaving: [DialogOption]) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                decisionButtons(leaving + going, going: going, stacked: false)
            }
            // As tall as each other where one has a second line.
            .fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 8) {
                decisionButtons(going + leaving, going: going, stacked: true)
            }
        }
    }

    private func decisionButtons(_ options: [DialogOption], going: [DialogOption], stacked: Bool) -> some View {
        ForEach(options, id: \.ordinal) { @Sendable option in
            MainActorContent {
                let goes = going.contains { $0.ordinal == option.ordinal }
                Button {
                    perform(.choose(ordinal: option.ordinal))
                } label: {
                    VStack(spacing: 1) {
                        Text(verbatim: option.label)
                        if let detail = option.detail, !detail.isEmpty, detail != option.label {
                            Text(verbatim: detail)
                                .font(chatFonts.caption)
                                .opacity(0.8)
                        }
                    }
                    .frame(maxWidth: stacked || goes ? .infinity : nil, maxHeight: stacked ? nil : .infinity)
                    .padding(.horizontal, stacked || goes ? 0 : 4)
                }
                .buttonStyle(BlockedButtonStyle(tone: goes ? .filled : .destructive, isCompact: isCompactLayout))
            }
        }
    }

    /// The answers past the decision, which allow and also save a rule or
    /// switch the mode. They fold under one row until asked for: a card
    /// opens on its decision, and each of these takes lines to say what it
    /// keeps. Open, every one shows whole.
    @ViewBuilder
    private func moreAnswers(
        _ options: [DialogOption],
        projectPermission: (
            context: AgyProjectConfigStore.ProjectContext,
            inference: AgyProjectPermissionRule.Inference
        )? = nil
    ) -> some View {
        if !options.isEmpty || projectPermission != nil {
            BlockedOptionGroup {
                Button {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
                        showsMoreAnswers.toggle()
                    }
                } label: {
                    HStack(spacing: 8) {
                        Text(
                            String(
                                localized: "Dialog More Options", defaultValue: "More Options",
                                comment: "Row on a Blocked card that shows the dialog's other answers, not more settings")
                        )
                        .font(chatFonts.callout)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.down")
                            .font(chatFonts.footnote.weight(.semibold))
                            .rotationEffect(.degrees(showsMoreAnswers ? 180 : 0))
                            .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: showsMoreAnswers)
                            .accessibilityHidden(true)
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, BlockedCardStyle.rowInset)
                    .frame(maxWidth: .infinity, minHeight: isCompactLayout ? 38 : 44, alignment: .leading)
                    .contentShape(.rect)
                }
                .buttonStyle(BlockedRowStyle())
                .accessibilityValue(showsMoreAnswers ? String(localized: "Expanded") : String(localized: "Collapsed"))
                if showsMoreAnswers {
                    if let projectPermission {
                        agyProjectAllowRowContent(
                            context: projectPermission.context,
                            inference: projectPermission.inference)
                        .overlay(alignment: .top) { Divider() }
                    }
                    ForEach(options, id: \.ordinal) { @Sendable option in
                        MainActorContent {
                            answerRow(option)
                                .divided(true)
                        }
                    }
                }
            }
        }
    }

    private func answerRow(_ option: DialogOption) -> BlockedOptionRow {
        BlockedOptionRow(
            label: option.label, detail: card.asked(option)?.detail ?? option.detail, emphasis: emphasis(of: option),
            accessory: noteAccessory(option),
            isCompact: isCompactLayout
        ) {
            perform(.choose(ordinal: option.ordinal))
        }
    }

    /// Oh My Pi 19.2.1's HTML form: a radio or checkbox option opens its
    /// note editor in the terminal, which the card then shows
    /// (`ompTextEntry`). The option's choice stays as it was.
    private func noteAccessory(_ option: DialogOption) -> BlockedOptionRow.Accessory? {
        guard dialog.kind == .ompQuestion, case .choice = dialog.subject.ompFieldKind, option.role == .answer
        else { return nil }
        let label = option.label
        let ordinal = option.ordinal
        return if dialog.focus.notedOrdinals.contains(ordinal) {
            BlockedOptionRow.Accessory(
                title: String(localized: "Edit Note"), systemImage: "square.and.pencil",
                accessibilityLabel: String(localized: "Edit Note for \(label)")
            ) { perform(.openNote(ordinal: ordinal)) }
        } else {
            BlockedOptionRow.Accessory(
                title: String(localized: "Add Note"), systemImage: "plus.bubble",
                accessibilityLabel: String(localized: "Add Note for \(label)")
            ) { perform(.openNote(ordinal: ordinal)) }
        }
    }

    /// `options` as one list, or nothing for none.
    @ViewBuilder
    private func optionRows(
        _ options: [DialogOption], row: @escaping @MainActor (DialogOption) -> BlockedOptionRow
    ) -> some View {
        if !options.isEmpty {
            BlockedOptionGroup {
                ForEach(Array(options.enumerated()), id: \.element.ordinal) { @Sendable index, option in
                    MainActorContent {
                        row(option)
                            .divided(index > 0)
                    }
                }
            }
        }
    }

    private func emphasis(of option: DialogOption) -> BlockedOptionEmphasis {
        switch option.role {
        case .decline, .exitProgram: .destructive
        case .approvePersistent: .caution(option.persistenceNote(program: dialog.program))
        case .approveModeSwitch: .caution(String(localized: "Switches the permission mode."))
        default: .plain
        }
    }

    // MARK: Typed answers

    @ViewBuilder
    private var textEntry: some View {
        if isEditingProjectRule, let projectPermission = agyProjectPermission {
            agyProjectRuleEditor(
                context: projectPermission.context,
                inference: projectPermission.inference)
        } else {
            standardTextEntry
        }
    }

    @ViewBuilder
    private var standardTextEntry: some View {
        switch dialog.kind {
        case .claudeBash, .claudeFileEdit, .claudeFileCreate, .claudeFileRead:
            noteEntry
        case .claudePlan:
            if let field = dialog.options.last(where: { $0.role == .otherText && $0.input != nil }) {
                planFeedback(field)
            }
        case .agyCommand where dialog.subject.toolName == nil:
            noteEntry
        case .claudeQuestion where dialog.subject.showsPreviews:
            previewAnswer
        case .claudeQuestion, .agyQuestion, .devinQuestion, .droidQuestion, .droidSpecFeedback:
            // agy's `Write-in...` names a row, not what to type: its fields
            // say what the form's pages say. Claude's card keeps the row
            // label Claude draws.
            if writeInWithSelection != nil {
                VStack(alignment: .leading, spacing: stackSpacing) {
                    BlockedTextField(
                        placeholder: String(localized: "Type your own answer"), text: $text, isFocused: $isTextFocused,
                        isCompact: isCompactLayout)
                    selectionButton(writing: hasText ? text : nil)
                }
            } else if !isMultiSelect,
                let field = dialog.options.first(where: { $0.role == .otherText && $0.input != nil })
            {
                HStack(spacing: 8) {
                    BlockedTextField(
                        placeholder: [.agyQuestion, .devinQuestion].contains(dialog.kind)
                            ? String(localized: "Type your own answer") : field.label,
                        text: $text, isFocused: $isTextFocused, isCompact: isCompactLayout)
                    Button("Send") { perform(.respond(ordinal: field.ordinal, text: text)) }
                        .buttonStyle(BlockedButtonStyle(isCompact: isCompactLayout))
                        .disabled(!hasText)
                }
            }
        case .ompQuestion:
            // An opened note brings its saved text to edit, in focus.
            ompTextEntry
                .onChange(of: dialog.focus.notesText == nil, initial: true) { wasClosed, closed in
                    text = closed ? "" : dialog.focus.notesText ?? ""
                    // After the update that adds the field, which can't
                    // take focus before it exists.
                    if wasClosed, !closed { Task { isTextFocused = true } }
                }
        case .codexQuestion:
            // `None of the above` answers as it is, or with notes.
            if let field = dialog.options.first(where: { $0.role == .otherText }) {
                VStack(alignment: .leading, spacing: stackSpacing) {
                    BlockedTextField(
                        placeholder: String(localized: "Add details"), text: $text, isFocused: $isTextFocused,
                        isCompact: isCompactLayout)
                    Button {
                        perform(hasText ? .respond(ordinal: field.ordinal, text: text) : .choose(ordinal: field.ordinal))
                    } label: {
                        Text(verbatim: field.label)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(BlockedButtonStyle(isCompact: isCompactLayout))
                }
            }
        default:
            EmptyView()
        }
    }

    /// Oh My Pi 19.2.1 HTML form typed input: `<input>`, `<textarea>`, radio
    /// or checkbox `Other:`, and an open inline option note editor.
    @ViewBuilder
    private var ompTextEntry: some View {
        if let openNote = dialog.focus.notesText {
            let target = dialog.subject.ompNoteTarget ?? String(localized: "Option")
            let ordinal = dialog.focus.focusedOrdinal ?? 1
            VStack(alignment: .leading, spacing: stackSpacing) {
                Text(String(localized: "Note for \(target)"))
                    .font(chatFonts.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
                BlockedTextField(
                    placeholder: String(localized: "Add a note"), text: $text, isFocused: $isTextFocused,
                    isCompact: isCompactLayout)
                Text("Oh My Pi sends a note only with a chosen option.")
                    .font(chatFonts.footnote)
                    .foregroundStyle(.secondary)
                // Blank text removes a saved note, as Enter does in the
                // terminal; the same text saves it unchanged.
                let removes = !openNote.isEmpty && !hasText
                let unchanged =
                    !openNote.isEmpty
                    && text.trimmingCharacters(in: .whitespaces) == openNote.trimmingCharacters(in: .whitespaces)
                HStack(spacing: 8) {
                    Button("Keep") { perform(.focus(ordinal: ordinal)) }
                        .buttonStyle(BlockedButtonStyle(isCompact: isCompactLayout))
                    Button {
                        perform(unchanged ? .choose(ordinal: ordinal) : .amend(ordinal: ordinal, note: text))
                    } label: {
                        Text(removes ? "Remove Note" : "Save Note")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(BlockedButtonStyle(tone: .filled, isCompact: isCompactLayout))
                    .disabled(openNote.isEmpty && !hasText)
                }
            }
            .disabled(dialog.answersHeld)
        } else if case .text(let isMultiline, let isNumber, let isRequired, _, _) = dialog.subject.ompFieldKind {
            VStack(alignment: .leading, spacing: stackSpacing) {
                if let existing = dialog.focus.inputText {
                    BlockedCardText(existing)
                    BlockedPrimaryButton(title: selectionTitle, isCompact: isCompactLayout) {
                        perform(.choose(ordinal: 1))
                    }
                    Text("Edit or clear this value in the terminal.")
                        .font(chatFonts.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    let placeholder = ompFieldPlaceholder(isMultiline: isMultiline, isNumber: isNumber)
                    BlockedTextField(
                        placeholder: placeholder, text: $text, isFocused: $isTextFocused,
                        isMultiline: isMultiline,
                        keyboardType: isNumber ? .numbersAndPunctuation : .default,
                        isCompact: isCompactLayout)
                    BlockedPrimaryButton(
                        title: !isRequired && !hasText ? String(localized: "Skip") : selectionTitle,
                        isCompact: isCompactLayout
                    ) {
                        perform(hasText ? .respond(ordinal: 1, text: text) : .choose(ordinal: 1))
                    }
                    .disabled(isRequired && !hasText)
                }
            }
            .disabled(dialog.answersHeld)
        } else if writeInWithSelection != nil {
            VStack(alignment: .leading, spacing: stackSpacing) {
                BlockedTextField(
                    placeholder: String(localized: "Type your own answer"), text: $text, isFocused: $isTextFocused,
                    isCompact: isCompactLayout)
                selectionButton(writing: hasText ? text : nil)
            }
            .disabled(dialog.answersHeld)
        } else if !isMultiSelect,
            let field = dialog.options.first(where: { $0.role == .otherText && $0.input != nil })
        {
            HStack(spacing: 8) {
                BlockedTextField(
                    placeholder: String(localized: "Type your own answer"), text: $text, isFocused: $isTextFocused,
                    isCompact: isCompactLayout)
                Button("Send") { perform(.respond(ordinal: field.ordinal, text: text)) }
                    .buttonStyle(BlockedButtonStyle(isCompact: isCompactLayout))
                    .disabled(!hasText)
            }
            .disabled(dialog.answersHeld)
        }
    }

    private func ompFieldPlaceholder(isMultiline: Bool, isNumber: Bool) -> String {
        if let option = dialog.options.first, case .placeholder(let shown) = option.input, !shown.isEmpty {
            return shown
        }
        if isMultiline { return String(localized: "Type your notes") }
        if isNumber { return String(localized: "Enter a number") }
        return String(localized: "Type your answer")
    }

    /// Notes the terminal already holds for a question with previews, in
    /// its open field or kept by the closed one. They go with the answer,
    /// and Heeler adds none to them.
    private var terminalNotes: String? {
        if let saved = dialog.focus.savedNotes { return saved }
        guard let open = dialog.focus.notesText, !open.isEmpty else { return nil }
        return open
    }

    /// Sends the answer chosen beside its preview, with the question's
    /// notes when the field has any: Claude's `n`.
    private var previewAnswer: some View {
        VStack(alignment: .leading, spacing: stackSpacing) {
            if let terminalNotes {
                BlockedCardText(String(localized: "Notes from the terminal: \(terminalNotes)"))
            } else {
                BlockedTextField(
                    placeholder: String(localized: "Add notes"), text: $text, isFocused: $isTextFocused,
                    isCompact: isCompactLayout)
            }
            BlockedPrimaryButton(title: selectionTitle, isCompact: isCompactLayout) {
                guard let chosenAnswer else { return }
                perform(
                    hasText && terminalNotes == nil
                        ? .amend(ordinal: chosenAnswer, note: text) : .choose(ordinal: chosenAnswer))
            }
            .disabled(chosenAnswer == nil)
        }
    }

    /// Claude's Tab on `Yes` or `No`: the answer with a note. While the
    /// field is open its two buttons stand in for the answers, declining on
    /// the left as on a trust screen. When idle, the note icon lives in
    /// `BlockedCardHeader` so it takes zero vertical space below the buttons.
    @ViewBuilder
    private var noteEntry: some View {
        if isAddingNote {
            VStack(spacing: stackSpacing) {
                BlockedTextField(
                    placeholder: String(
                        localized: "Tell \(dialog.program.chatName) what to do",
                        comment: "Placeholder of the note field on a permission card: the program's name"),
                    text: $text, isFocused: $isTextFocused, isCompact: isCompactLayout)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        noteEntryButtons(stacked: false)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    VStack(spacing: 8) {
                        noteEntryButtons(stacked: true)
                    }
                }
                .disabled(!hasText)
                Button {
                    isAddingNote = false
                    text = ""
                } label: {
                    Text("Cancel")
                        .frame(minHeight: isCompactLayout ? 36 : 44)
                        .contentShape(.rect)
                }
                .font(chatFonts.subheadline)
                .buttonStyle(.borderless)
            }
        }
    }

    @ViewBuilder
    private func noteEntryButtons(stacked: Bool) -> some View {
        let decline = dialog.options.first(where: { $0.role == .decline })
        let allow = dialog.options.first(where: { $0.role == .approve })
        if stacked {
            if let allow {
                allowWithNoteButton(allow, stacked: true)
            }
            if let decline {
                declineWithNoteButton(decline, stacked: true)
            }
        } else {
            if let decline {
                declineWithNoteButton(decline, stacked: false)
            }
            if let allow {
                allowWithNoteButton(allow, stacked: false)
            }
        }
    }

    private func declineWithNoteButton(_ decline: DialogOption, stacked: Bool) -> some View {
        Button {
            perform(.amend(ordinal: decline.ordinal, note: text))
        } label: {
            Text("Decline with Note")
                .frame(maxWidth: .infinity, maxHeight: stacked ? nil : .infinity)
        }
        .buttonStyle(BlockedButtonStyle(tone: .destructive, isCompact: isCompactLayout))
    }

    private func allowWithNoteButton(_ allow: DialogOption, stacked: Bool) -> some View {
        Button {
            perform(.amend(ordinal: allow.ordinal, note: text))
        } label: {
            Text("Allow with Note")
                .frame(maxWidth: .infinity, maxHeight: stacked ? nil : .infinity)
        }
        .buttonStyle(BlockedButtonStyle(tone: .filled, isCompact: isCompactLayout))
    }

    /// The plan's feedback row: sent back, or approved with the note, which
    /// takes the first approval option and its mode.
    private func planFeedback(_ field: DialogOption) -> some View {
        let approvesWithNote = field.detail?.hasPrefix("shift+tab to approve") == true
        let approval = dialog.options.first { $0.role != .otherText }
        return VStack(alignment: .leading, spacing: stackSpacing) {
            BlockedTextField(
                placeholder: field.label, text: $text, isFocused: $isTextFocused, isCompact: isCompactLayout)
            HStack(spacing: 8) {
                Button("Send Back") { perform(.respond(ordinal: field.ordinal, text: text)) }
                if approvesWithNote {
                    Button("Approve with Note") { perform(.approvePlan(note: text)) }
                }
            }
            .buttonStyle(BlockedButtonStyle(isCompact: true))
            .disabled(!hasText)
            if approvesWithNote, let approval {
                Text("Approve with Note picks “\(approval.label)”.")
                    .font(chatFonts.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var agyProjectPermission: (
        context: AgyProjectConfigStore.ProjectContext,
        inference: AgyProjectPermissionRule.Inference
    )? {
        guard dialog.program == .agy,
            let context = store.agyProjectContext,
            let inference = AgyProjectPermissionRule.infer(
                for: dialog,
                request: card.request,
                agentDirectory: context.directory,
                projectRoot: context.canonicalProjectRoot),
            BlockedCardStore.agyProjectApprovalOrdinal(in: dialog, for: inference.primary.rules) != nil
        else { return nil }
        return (context, inference)
    }

    private var agyDefaultRuleWrapper: String {
        switch dialog.kind {
        case .agyFileEdit, .agyFileCreate: "write_file"
        case .agyFileAccess: AgyProjectPermissionRule.fileAccessRuleKind(for: dialog.subject.toolName)
        case .agyCommand where dialog.subject.toolName == "call_mcp_tool": "mcp"
        default: "command"
        }
    }

    private func projectAllowTitle(for context: AgyProjectConfigStore.ProjectContext) -> String {
        if let name = context.displayName, !name.isEmpty {
            return String(localized: "Always allow for \(name)")
        }
        return String(localized: "Always allow for this project")
    }

    private func projectAllowFootnote(for context: AgyProjectConfigStore.ProjectContext) -> String {
        let slug = AgyProjectConfigStore.sanitizeProjectSlug(context.displayName ?? "project")
        return String(localized: "Saves to ~/.gemini/config/projects/\(slug).json")
    }

    private func agyProjectAllowRow(
        context: AgyProjectConfigStore.ProjectContext,
        inference: AgyProjectPermissionRule.Inference
    ) -> some View {
        BlockedOptionGroup {
            agyProjectAllowRowContent(context: context, inference: inference)
        }
    }

    private func agyProjectAllowRowContent(
        context: AgyProjectConfigStore.ProjectContext,
        inference: AgyProjectPermissionRule.Inference
    ) -> some View {
        HStack(spacing: 0) {
            Button {
                performProjectAllow(rules: inference.primary.rules)
            } label: {
                VStack(alignment: .leading, spacing: isCompactLayout ? 2 : 3) {
                    Text(verbatim: projectAllowTitle(for: context))
                        .font(chatFonts.callout.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(isCompactLayout ? 1 : nil)
                    Text(verbatim: inference.primary.displayRuleText)
                        .font(chatFonts.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(isCompactLayout ? 1 : nil)
                        .fixedSize(horizontal: false, vertical: !isCompactLayout)
                    if !isCompactLayout {
                        Label {
                            Text(verbatim: projectAllowFootnote(for: context))
                        } icon: {
                            Image(systemName: "folder.badge.plus")
                        }
                        .font(chatFonts.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 1)
                    }
                }
                .multilineTextAlignment(.leading)
                .padding(.horizontal, BlockedCardStyle.rowInset)
                .padding(.vertical, isCompactLayout ? 7 : 10)
                .frame(maxWidth: .infinity, minHeight: isCompactLayout ? 38 : 44, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(BlockedRowStyle())
            .accessibilityIdentifier("chat.blocked.agy-project-allow")

            Button {
                projectRuleText = inference.primary.displayRuleText
                isEditingProjectRule = true
                isProjectRuleFocused = true
            } label: {
                Label("Edit", systemImage: "square.and.pencil")
                    .labelStyle(.iconOnly)
                    .font(chatFonts.callout)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, BlockedCardStyle.rowInset)
                    .frame(minWidth: isCompactLayout ? 38 : 44, minHeight: isCompactLayout ? 38 : 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Edit project rule")
            .accessibilityIdentifier("chat.blocked.agy-project-allow.edit")
        }
    }

    private func agyProjectRuleEditor(
        context: AgyProjectConfigStore.ProjectContext,
        inference: AgyProjectPermissionRule.Inference
    ) -> some View {
        let editedRules = AgyProjectPermissionRule.normalizeEditedRules(
            projectRuleText, defaultWrapper: agyDefaultRuleWrapper)
        return VStack(alignment: .leading, spacing: stackSpacing) {
            Text(verbatim: projectAllowTitle(for: context))
                .font(chatFonts.footnote.weight(.semibold))
                .foregroundStyle(.primary)

            if inference.allSuggestions.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(inference.allSuggestions.enumerated()), id: \.offset) { _, suggestion in
                            let selected = projectRuleText.trimmingCharacters(in: .whitespacesAndNewlines)
                                == suggestion.displayRuleText
                            Button {
                                projectRuleText = suggestion.displayRuleText
                            } label: {
                                Text(verbatim: suggestion.label)
                                    .font(chatFonts.caption.monospaced())
                                    .lineLimit(1)
                                    .foregroundStyle(selected ? .white : .primary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(selected ? Color.accentColor : ThemeVeil.control, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            BlockedTextField(
                placeholder: String(localized: "command(...)"),
                text: $projectRuleText,
                isFocused: $isProjectRuleFocused,
                isMultiline: projectRuleText.contains("\n"),
                isCompact: isCompactLayout)
                .font(chatFonts.caption.monospaced())
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityIdentifier("chat.blocked.agy-project-allow.field")

            Text(verbatim: projectAllowFootnote(for: context))
                .font(chatFonts.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Button("Cancel") {
                    isProjectRuleFocused = false
                    isEditingProjectRule = false
                    projectRuleText = ""
                }
                .buttonStyle(BlockedButtonStyle(isCompact: isCompactLayout))
                Button {
                    performProjectAllow(rules: editedRules)
                } label: {
                    Text("Save & Allow")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(BlockedButtonStyle(tone: .filled, isCompact: isCompactLayout))
                .disabled(editedRules.isEmpty)
                .accessibilityIdentifier("chat.blocked.agy-project-allow.save")
            }
        }
    }

    private func performProjectAllow(rules: [String]) {
        isTextFocused = false
        isProjectRuleFocused = false
        isEditingProjectRule = false
        Task { await store.allowForAgyProject(rules: rules, shownCard: card) }
    }

    private func perform(_ action: DialogAction) {
        isTextFocused = false
        isProjectRuleFocused = false
        Task { await store.perform(action, shownCard: card) }
    }
}

/// The card folded away, with Stop still at hand.
private struct BlockedCollapsedBar: View {
    @Environment(\.chatFonts) private var chatFonts
    let store: BlockedCardStore
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var dialog: BlockedDialog? {
        if case .card(let card) = store.content { return card.dialog }
        return nil
    }

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                // One line can't hold the buttons at these sizes: the title
                // goes above them, and a long button wraps.
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        icon
                        title
                    }
                    HStack(spacing: 10) {
                        buttons
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(spacing: 10) {
                    icon
                    title
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    // Only the title gives way on a narrow screen.
                    buttons
                        .lineLimit(1)
                        .fixedSize()
                }
            }
        }
        .font(chatFonts.subheadline)
    }

    private var icon: some View {
        BlockedCardSymbol(name: dialog?.symbol ?? BlockedCardStyle.unknownSymbol)
    }

    private var title: some View {
        Text(verbatim: dialog?.cardTitle ?? String(localized: "Waiting for Input"))
            .font(chatFonts.subheadline.weight(.semibold))
    }

    @ViewBuilder
    private var buttons: some View {
        if case .card(let shown) = store.content, shown.dialog.canStop {
            Button(shown.dialog.stopTitle, role: .destructive) {
                Task { await store.perform(.dismiss, shownCard: shown) }
            }
            .buttonStyle(.borderless)
            .disabled(!store.canStop)
        }
        Button {
            store.isCollapsed = false
        } label: {
            Label("Show", systemImage: "chevron.up")
                .labelStyle(.titleAndIcon)
                .padding(.horizontal, 12)
                .frame(minHeight: 36)
                .background(ThemeVeil.control, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

extension DialogOption {
    /// What a persistent approval keeps, for its caution line. Claude Code
    /// 2.1.301's `always allow access to <dir> from this project` adds the
    /// folder for the session and saves no rule; its `don't ask again`
    /// options and Codex 0.162.1's `(a)`/`(p)` ones save one. Oh My Pi
    /// 18.12's `Approve <tool> for this session` saves none and stops asking
    /// until the session ends. Grok Build's `Always allow: <prefix>` saves
    /// the rule for the project's folder, where it outlives the session,
    /// and `allow all edits during this session` saves none (the 1.0.45
    /// source, `permission/hub_gate.rs`; not captured live). OpenCode
    /// 2.0.32's `Always allow` saves a rule for the project whose patterns
    /// reach past the request: `*` for most tools, a command's first words
    /// (`rm *` for `rm -rf build`), or a subagent's type. OpenCode lists
    /// them only while that option has focus, which the card's keys pass
    /// straight through. Recheck when a program's version changes.
    func persistenceNote(program: ChatProgram) -> String {
        let folded = DialogRowScanner.comparable(label.lowercased())
        switch program {
        case .omp:
            // The prefix and suffix are Oh My Pi's own label, matched.
            let prefix = "Approve ", suffix = " for this session"
            guard label.hasPrefix(prefix) && label.hasSuffix(suffix) && label.count > prefix.count + suffix.count
            else { return String(localized: "Oh My Pi won't ask again for this tool in this session.") }
            let subject = String(label.dropFirst(prefix.count).dropLast(suffix.count))
            return String(localized: "Oh My Pi won't ask again for \(subject) in this session.")
        case .claude where folded.contains(DialogRowScanner.comparable("always allow access to")):
            return String(localized: "Lets Claude work in this folder for the session.")
        case .grok where folded.contains(DialogRowScanner.comparable("all edits during this session")):
            return String(localized: "Grok Build won't ask about edits again in this session.")
        case .grok:
            return String(localized: "Grok Build saves this rule for the project and won't ask again.")
        case .agy where folded.contains(DialogRowScanner.comparable("persist to settings.json")):
            return String(
                localized: "Saves a rule in Antigravity CLI's settings, so commands that start this way aren't asked about again.")
        case .agy where folded.contains(DialogRowScanner.comparable("persist to ")):
            return String(
                localized: "Saves a rule for this project in Antigravity CLI, so this isn't asked again.")
        case .agy where folded.contains(DialogRowScanner.comparable("in this conversation")):
            return String(
                localized: "Antigravity CLI won't ask again in this conversation for commands that start this way.")
        case .devin:
            if label.hasSuffix("Session") { return String(localized: "Allows this rule for the current Devin session.") }
            if label.hasSuffix("Project") { return String(localized: "Saves this permission for the project.") }
            return String(localized: "Saves this permission for future Devin sessions.")
        case .claude, .codex, .pi, .agy, .droid, .amp:
            return String(localized: "Saves a rule, so this isn't asked again.")
        case .opencode:
            return String(localized: "Saves an OpenCode rule for this project that can allow more than this request.")
        }
    }
}

private extension BlockedDialog {
    /// Codex's and Antigravity CLI's `Question i/n` as the header's page
    /// indicator, `i of n` as a question form shows it; a single question
    /// has no pages.
    var pageLabel: String? {
        guard let page = questionPage, page.count > 1 else { return nil }
        return String(localized: "\(page.index) of \(page.count)")
    }

    var cardTitle: String {
        switch kind {
        case .claudeQuestion, .codexQuestion, .codexAsyncQuestion, .ompQuestion, .grokQuestion, .openCodeQuestion,
            .agyQuestion, .devinQuestion:
            String(localized: "Question")
        case .codexAsyncCollapsed: String(localized: "Questions")
        case .ompApproval: subject.toolName.map { String(localized: "Allow \($0)") } ?? String(localized: "Allow Tool")
        case .grokCancelTurn: String(localized: "Subagents Still Running")
        // The program's own title stays the page's progress, which the
        // planner matches; the card says it in the user's language.
        case .claudeQuestionReview: String(localized: "Review your answers")
        case .ompQuestionReview: String(localized: "Review answers")
        default: title.hasSuffix(":") ? String(title.dropLast()) : title
        }
    }

    /// The note on Codex's folded questions, whose title is its own
    /// `2 questions`: the count, in the user's words.
    var collapsedQuestionsNote: String {
        guard let count = Int(title.prefix { $0.isNumber }) else {
            return String(localized: "Codex asked questions. Its turn goes on, and the answers go with its next step.")
        }
        return count == 1
            ? String(localized: "Codex asked \(count) question. Its turn goes on, and the answers go with its next step.")
            : String(localized: "Codex asked \(count) questions. Its turn goes on, and the answers go with its next step.")
    }

    /// Whether Stop does something a card can name: the planner refuses it
    /// on Codex's asynchronous question, on Grok Build's questions and
    /// subagent panel, where Esc only parks the keyboard or keeps the turn
    /// running, and on Antigravity CLI's trust prompt, where what Esc does
    /// isn't known.
    var canStop: Bool {
        ![.codexAsyncQuestion, .grokQuestion, .grokCancelTurn, .grokFork, .agyWorkspaceTrust, .agySubagentApproval].contains(kind)
    }

    /// Whether the open card offers Esc itself: only when no option
    /// already sends it.
    var stopsFromCard: Bool {
        canStop && !options.contains { [.decline, .exitProgram, .cancel].contains($0.role) }
    }
}

extension BlockedDialog {
    /// What the dialog asks about, as the symbol beside its title. A
    /// program's one dialog for every tool goes by what it shows.
    var symbol: String {
        switch kind {
        case .claudeBash, .codexExec: "terminal"
        case .agyCommand:
            subject.toolName == "plan" ? "list.bullet" : subject.toolName != nil ? "hand.raised" : "terminal"
        case .agySubagentApproval:
            subject.command != nil ? "terminal" : "hand.raised"
        case .claudeFileEdit, .claudeFileCreate, .codexPatch, .agyFileEdit, .agyFileCreate: "pencil"
        case .claudeFileRead: "doc.text"
        case .agyFileAccess:
            AgyProjectPermissionRule.fileAccessRuleKind(for: subject.toolName) == "write_file" ? "pencil" : "doc.text"
        case .claudeFetch, .codexNetwork: "globe"
        case .claudePlan, .devinPlan, .droidSpec, .droidSpecAutonomy, .droidSpecFeedback: "list.bullet"
        case .claudeQuestion, .claudeQuestionReview, .codexQuestion, .codexAsyncCollapsed, .codexAsyncQuestion,
            .ompQuestion, .ompQuestionReview, .grokQuestion, .openCodeQuestion, .agyQuestion, .devinQuestion, .droidQuestion, .droidQuestionReview:
            "questionmark.circle"
        case .claudeWorkspaceTrust, .codexWorkspaceTrust, .agyWorkspaceTrust, .devinWorkspaceTrust, .droidWorkspaceTrust: "folder"
        case .grokCancelTurn, .grokFork: "arrow.triangle.branch"
        case .ompApproval, .grokPermission, .openCodePermission, .devinPermission, .droidPermission:
            subject.command != nil ? "terminal" : subject.filePath != nil ? "doc.text" : "hand.raised"
        }
    }

    /// What Stop does, for the folded card, a question form and an open
    /// card whose options don't send it: it quits Claude Code or Codex on
    /// the trust dialog (Codex without `--no-daemon` goes back to its Agent
    /// Command Center instead), only denies an Oh My Pi approval, presses a
    /// Grok Build permission's reject row, rejects an OpenCode permission,
    /// dismisses an OpenCode question, as OpenCode's `esc dismiss` says,
    /// and skips an Antigravity CLI question, as its `esc Skip` says: on a
    /// card the question on screen, on a form the page it shows, sent with
    /// the answers (`QuestionFormDraft.skip`); the turn goes on.
    var stopTitle: String {
        switch kind {
        case .claudeWorkspaceTrust: String(localized: "Exit Claude Code")
        case .codexWorkspaceTrust: options.first { $0.role == .decline }?.label ?? String(localized: "Quit Codex")
        case .ompApproval, .grokPermission: String(localized: "Deny")
        case .openCodePermission: String(localized: "Reject")
        case .openCodeQuestion: String(localized: "Dismiss")
        case .devinQuestion: String(localized: "Cancel Question")
        case .agyQuestion:
            String(localized: "Skip", comment: "On an Antigravity CLI question card: skips the question shown")
        default: String(localized: "Stop")
        }
    }
}

// MARK: - Parts

enum BlockedCardStyle {
    /// Outer approval card shell.
    static let cardShape = RoundedRectangle(cornerRadius: 12, style: .continuous)
    /// Buttons, fields and the answers' list.
    static let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
    /// A list row's inset, and a field's.
    static let rowInset: CGFloat = 14
    /// For a dialog Heeler can't name.
    static let unknownSymbol = "ellipsis.rectangle"
    /// A row's line about what else choosing it does.
    static let caution = ChatVisualStyle.amberInk
}

/// What a dialog asks about, in a column as wide for every glyph so titles
/// line up. The column grows with the text, or a large glyph would reach
/// the title beside it.
private struct BlockedCardSymbol: View {
    @Environment(\.chatFonts) private var chatFonts
    let name: String
    @ScaledMetric(relativeTo: .body) private var width: CGFloat = 22

    var body: some View {
        Image(systemName: name)
            .font(chatFonts.body.weight(.medium))
            .foregroundStyle(.secondary)
            .frame(width: width)
            .accessibilityHidden(true)
    }
}

struct BlockedCardHeader: View {
    @Environment(\.chatFonts) private var chatFonts
    /// What the dialog asks about (`BlockedDialog.symbol`).
    var symbol = BlockedCardStyle.unknownSymbol
    let title: String
    let detail: String?
    let isActing: Bool
    /// Nil for a title the Agent wrote, which shows every line.
    var lineLimit: Int? = 2
    /// Optional compact header trigger to open the inline note composer without
    /// consuming a vertical row below the primary Allow / Decline buttons.
    var addNote: (() -> Void)? = nil
    var isReady: Bool = true
    let collapse: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            BlockedCardSymbol(name: symbol)
            Text(verbatim: title)
                .font(chatFonts.headline)
                .lineLimit(lineLimit)
                .accessibilityAddTraits(.isHeader)
            if let detail {
                Text(verbatim: detail)
                    .font(chatFonts.footnote)
                    .foregroundStyle(.secondary)
            }
            if isActing {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Answering")
            }
            Spacer(minLength: 8)
            if let addNote {
                Button(action: addNote) {
                    Image(systemName: "text.bubble")
                        .font(chatFonts.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 36, height: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .disabled(!isReady)
                .accessibilityLabel("Add Note")
                .accessibilityIdentifier("chat.blocked.add-note")
                .padding(.vertical, -8)
            }
            Button(action: collapse) {
                Image(systemName: "chevron.down")
                    .font(chatFonts.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
            }
            // Plain, so the chevron stays gray rather than take the tint.
            .buttonStyle(.plain)
            .accessibilityLabel("Minimize")
            .accessibilityIdentifier("chat.blocked.minimize")
            // A full touch target in a header one line tall, its chevron
            // near the card's edge.
            .padding(.vertical, -8)
            .padding(.trailing, -12)
        }
    }
}

struct BlockedCardFooter: View {
    @Environment(\.chatFonts) private var chatFonts
    let notice: String?
    var stopTitle: String? = nil
    let isReady: Bool
    /// Whether Stop acts, when it may while the rest waits.
    var canStop: Bool? = nil
    var stop: () -> Void = {}
    /// A quieter way out than Stop, at the trailing edge: Claude's `Chat
    /// about this` on a question form.
    var asideTitle: String? = nil
    var aside: () -> Void = {}
    /// Shows or hides the key pad, where options cover most answers.
    var keys: Binding<Bool>? = nil
    var openTerminal: (() -> Void)? = nil

    private var hasControls: Bool {
        stopTitle != nil || asideTitle != nil || keys != nil || openTerminal != nil
    }

    var body: some View {
        if notice != nil || hasControls {
            VStack(alignment: .leading, spacing: 6) {
                if let notice {
                    Label {
                        Text(verbatim: notice)
                            .foregroundStyle(.secondary)
                    } icon: {
                        Image(systemName: "exclamationmark.circle")
                            .foregroundStyle(BlockedCardStyle.caution)
                    }
                    .font(chatFonts.footnote)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("chat.blocked-card.notice")
                }
                if hasControls {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) {
                            leadingControls
                                .lineLimit(1)
                                .fixedSize()
                            Spacer(minLength: 4)
                            trailingControls
                                .lineLimit(1)
                                .fixedSize()
                        }

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 12) {
                                leadingControls
                                trailingControls
                            }
                            .lineLimit(1)
                            .fixedSize()
                        }
                        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                    }
                    .font(chatFonts.subheadline)
                    .buttonStyle(.borderless)
                }
            }
        }
    }

    @ViewBuilder
    private var leadingControls: some View {
        if let stopTitle {
            Button(stopTitle, role: .destructive, action: stop)
                .disabled(!(canStop ?? isReady))
        }
        if let keys {
            Button {
                keys.wrappedValue.toggle()
            } label: {
                Label(keys.wrappedValue ? "Hide Keys" : "Keys", systemImage: "keyboard")
            }
        }
    }

    @ViewBuilder
    private var trailingControls: some View {
        if let asideTitle {
            Button(asideTitle, action: aside)
                .disabled(!isReady)
        }
        if let openTerminal {
            Button(action: openTerminal) {
                Label("Open in Terminal", systemImage: "terminal")
            }
        }
    }
}

/// The filled button that sends what a card holds. A card's lead answer is
/// filled the same way, beside its decline, so a card fills one or the
/// other.
struct BlockedPrimaryButton: View {
    let title: String
    var isCompact = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(verbatim: title)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(BlockedButtonStyle(tone: .filled, isCompact: isCompact))
    }
}

/// A card's buttons that stand by themselves: the filled one, and quiet
/// ones on the fill the answers' list has.
struct BlockedButtonStyle: ButtonStyle {
    @Environment(\.chatFonts) private var chatFonts
    enum Tone {
        case filled
        case quiet
        case destructive
    }

    var tone: Tone = .quiet
    /// A smaller button, for a step beside a field rather than an answer.
    var isCompact = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(isCompact ? chatFonts.subheadline : tone == .filled ? chatFonts.body.weight(.semibold) : chatFonts.body.weight(.medium))
            .multilineTextAlignment(.center)
            .foregroundStyle(foreground)
            .padding(.horizontal, BlockedCardStyle.rowInset)
            .padding(.vertical, isCompact ? 6 : 9)
            .frame(minHeight: isCompact ? 38 : 42)
            .background(fill, in: BlockedCardStyle.shape)
            .overlay(
                BlockedCardStyle.shape
                    .strokeBorder(border, lineWidth: 1)
                    .allowsHitTesting(false))
            .contentShape(BlockedCardStyle.shape)
            .opacity(configuration.isPressed ? 0.65 : isEnabled ? 1 : 0.45)
    }

    private var foreground: Color {
        switch tone {
        case .filled: ChatVisualStyle.emeraldPillInk
        case .quiet: .primary
        case .destructive: ChatVisualStyle.diffRemovedInk
        }
    }

    private var fill: Color {
        switch tone {
        case .filled: ChatVisualStyle.emeraldPillFill
        case .quiet: ChatVisualStyle.approvalSecondaryFill
        case .destructive: ChatVisualStyle.rosePillFill
        }
    }

    private var border: Color {
        switch tone {
        case .filled: ChatVisualStyle.emeraldPillBorder
        case .quiet: ChatVisualStyle.approvalSecondaryBorder
        case .destructive: ChatVisualStyle.rosePillBorder
        }
    }
}

enum BlockedOptionEmphasis: Equatable {
    case plain
    case destructive
    /// Plain, with a line saying what else choosing it does.
    case caution(String)
}

/// A card's answers as the rows of one list: a question's, or the ones past
/// a card's decision.
struct BlockedOptionGroup<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            content
        }
        .background(ChatVisualStyle.approvalOptionSurface, in: BlockedCardStyle.shape)
        .clipShape(BlockedCardStyle.shape)
        .overlay(
            BlockedCardStyle.shape
                .strokeBorder(ChatVisualStyle.approvalSecondaryBorder, lineWidth: 1)
                .allowsHitTesting(false))
    }
}

/// One answer in a `BlockedOptionGroup`.
struct BlockedOptionRow: View {
    @Environment(\.chatFonts) private var chatFonts
    /// What a row that holds a choice shows before its label.
    enum Mark: Equatable {
        case none
        /// One of several, where one answers.
        case choice(Bool)
        /// One of several, where any number answer.
        case check(Bool)
    }

    /// A second button at the row's end, which acts on the option without
    /// choosing it.
    struct Accessory {
        let title: String
        let systemImage: String
        let accessibilityLabel: String
        let action: () -> Void
    }

    let label: String
    var detail: String? = nil
    var emphasis: BlockedOptionEmphasis = .plain
    var mark: Mark = .none
    var accessory: Accessory? = nil
    var isCompact = false
    let action: () -> Void

    var body: some View {
        if let accessory {
            HStack(spacing: 0) {
                choice
                Button(action: accessory.action) {
                    Label(accessory.title, systemImage: accessory.systemImage)
                        .font(chatFonts.footnote.weight(.medium))
                        .padding(.trailing, BlockedCardStyle.rowInset)
                        .padding(.leading, 8)
                        .frame(minHeight: isCompact ? 38 : 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.borderless)
                .fixedSize()
                .accessibilityLabel(accessory.accessibilityLabel)
            }
        } else {
            choice
        }
    }

    private var choice: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: Self.markSpacing) {
                markSymbol
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: label)
                        .font(chatFonts.callout.weight(isOn ? .semibold : .regular))
                        .foregroundStyle(emphasis == .destructive ? Color.red : .primary)
                    if let detail, !detail.isEmpty, detail != label {
                        Text(verbatim: detail)
                            .font(chatFonts.footnote)
                            .foregroundStyle(.secondary)
                    }
                    if case .caution(let warning) = emphasis {
                        Label(warning, systemImage: "exclamationmark.triangle.fill")
                            .font(chatFonts.caption)
                            .foregroundStyle(BlockedCardStyle.caution)
                            .padding(.top, 1)
                    }
                }
                .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, BlockedCardStyle.rowInset)
            .padding(.vertical, isCompact ? 7 : 10)
            .frame(maxWidth: .infinity, minHeight: isCompact ? 38 : 44, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(BlockedRowStyle())
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    /// The row under a line that starts where its label does; a list's
    /// first row has none.
    func divided(_ shows: Bool) -> some View {
        overlay(alignment: .top) {
            if shows {
                Divider()
                    .padding(.leading, BlockedCardStyle.rowInset + (mark == .none ? 0 : Self.markWidth + Self.markSpacing))
            }
        }
    }

    private static let markWidth: CGFloat = 22
    private static let markSpacing: CGFloat = 12

    private var isOn: Bool {
        mark == .choice(true) || mark == .check(true)
    }

    @ViewBuilder
    private var markSymbol: some View {
        let name: String? = switch mark {
        case .none: nil
        case .choice(let isOn): isOn ? "checkmark.circle.fill" : "circle"
        case .check(let isOn): isOn ? "checkmark.square.fill" : "square"
        }
        if let name {
            Image(systemName: name)
                .font(chatFonts.title3)
                .foregroundStyle(isOn ? Color.accentColor : Color(uiColor: .tertiaryLabel))
                .frame(width: Self.markWidth)
                .accessibilityHidden(true)
        }
    }
}

private struct BlockedRowStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            // A shape, as a diff's tints are (`BlockedChangeBox`).
            .background { Rectangle().fill(configuration.isPressed ? ThemeVeil.control : .clear) }
            .opacity(isEnabled ? 1 : 0.45)
    }
}

struct BlockedTextField: View {
    let placeholder: String
    @Binding var text: String
    var isFocused: FocusState<Bool>.Binding
    var isMultiline = false
    var keyboardType: UIKeyboardType = .default
    var isCompact = false

    var body: some View {
        HStack(alignment: isMultiline ? .top : .center, spacing: 10) {
            Image(systemName: "pencil")
                .foregroundStyle(.secondary)
                .padding(.top, isMultiline ? 4 : 0)
                .accessibilityHidden(true)
            Group {
                if isMultiline {
                    TextField(placeholder, text: $text, axis: .vertical)
                        .lineLimit(3...6)
                } else {
                    TextField(placeholder, text: $text)
                        .submitLabel(.done)
                }
            }
            .focused(isFocused)
            .keyboardType(keyboardType)
        }
        .padding(.horizontal, BlockedCardStyle.rowInset)
        .padding(.vertical, isMultiline ? (isCompact ? 8 : 10) : 0)
        .frame(minHeight: isCompact ? 40 : 46)
        // A card short of room squeezes the row, and the lines it holds
        // would spill out over the card.
        .fixedSize(horizontal: false, vertical: isMultiline)
        .background(ChatVisualStyle.approvalOptionSurface, in: BlockedCardStyle.shape)
        .overlay {
            BlockedCardStyle.shape.strokeBorder(
                isFocused.wrappedValue ? ChatVisualStyle.emerald : ChatVisualStyle.approvalSecondaryBorder,
                lineWidth: isFocused.wrappedValue ? 1.5 : 1)
        }
        // The whole row takes the tap, not only the text's line.
        .contentShape(BlockedCardStyle.shape)
        .onTapGesture { isFocused.wrappedValue = true }
    }
}

struct BlockedCardText: View {
    @Environment(\.chatFonts) private var chatFonts
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(verbatim: text)
            .font(chatFonts.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

extension View {
    /// A long press copies the question, or the whole of it with its options.
    func copiesQuestion(_ question: ChatQuestion) -> some View {
        contentShape(.rect)
            .contextMenu {
                Button(String(localized: "Copy"), systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = question.text
                }
                Button(String(localized: "Copy Message"), systemImage: "text.bubble") {
                    UIPasteboard.general.string = question.copiedMessage
                }
            }
    }
}

struct BlockedQuestionPrompt: View {
    @Environment(\.chatFonts) private var chatFonts
    let question: ChatQuestion

    var body: some View {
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
        }
    }
}

/// What a card quotes from the terminal: a command behind the shell's `$`,
/// or a path, an address or a folder as it is.
struct BlockedCodeBox: View {
    let text: String
    var isCommand = false
    var isCompact = false

    var body: some View {
        ChatTerminalText(text: text, isCommand: isCommand, isSmall: isCompact, lineLimit: nil)
    }
}

/// What choosing a question's option gives, as the Agent wrote it for the
/// box Claude Code draws beside the options: a mockup, a snippet, a
/// diagram. Monospaced on the terminal's black, as that box is, and without
/// the fences of a code block, which the box leaves out too. A line wider
/// than the card scrolls sideways rather than wraps, so columns stay
/// aligned.
struct BlockedOptionPreview: View {
    @Environment(\.chatFonts) private var chatFonts
    let text: String

    var body: some View {
        ChatTerminalBlock {
            ScrollView(.horizontal) {
                Text(verbatim: Self.shown(text))
                    .font(chatFonts.caption.monospaced())
                    .textSelection(.enabled)
                    .fixedSize()
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        }
        .accessibilityIdentifier("chat.blocked-card.preview")
    }

    nonisolated static func shown(_ preview: String) -> String {
        preview.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }
            .joined(separator: "\n")
            .trimmingCharacters(in: .newlines)
    }
}

/// A file dialog's content: an edit's lines tinted by their `+` or `-`
/// mark, which follows the line number.
struct BlockedChangeBox: View {
    let lines: [String]
    let marksChanges: Bool
    var isCompact = false

    var body: some View {
        ChatTerminalChangeLines(lines: lines, marks: marksChanges ? .numbered : .none, isSmall: isCompact)
    }
}

struct BlockedPlanBox: View {
    @Environment(\.chatFonts) private var chatFonts
    let text: String
    @State private var blocks: [ChatMarkdownBlock] = []
    @State private var parsedText: String?

    var body: some View {
        Group {
            if parsedText == text {
                ChatMarkdownView(blocks: blocks)
            } else {
                Text(verbatim: text)
                    .font(chatFonts.body)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, BlockedCardStyle.rowInset)
        .padding(.vertical, 12)
        .background(ThemeVeil.control, in: BlockedCardStyle.shape)
        .task(id: text) {
            let source = text
            let parsed = await Task.detached(priority: .userInitiated) {
                ChatMarkdown.blocks(from: source)
            }.value
            guard !Task.isCancelled else { return }
            blocks = parsed
            parsedText = source
        }
    }
}

/// Grows with its content up to `maxHeight`, then scrolls. A smaller parent
/// proposal, such as the room above a keyboard, also limits the viewport.
/// A flat cut reads as the card's end, so an option cut there would hide
/// the answers past it, a decline too. An edge fades instead while more
/// waits past it, and the scroll indicator flashes once the content
/// overflows, as the card shows or later. Content that fits draws as it is.
struct BlockedScrollingContent<Content: View>: View {
    let maxHeight: CGFloat
    var edgeFadeHeight: CGFloat = 24
    @ViewBuilder let content: Content
    @State private var contentHeight: CGFloat = 0
    @State private var hidden = BlockedEdgeFade.Hidden()
    @State private var flashes = 0

    var body: some View {
        let height = min(max(contentHeight, 1), maxHeight)
        ScrollView {
            content
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        .frame(minHeight: 0, idealHeight: height, maxHeight: height)
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicatorsFlash(trigger: flashes)
        .modifier(BlockedEdgeFade(hidden: $hidden, edgeFadeHeight: edgeFadeHeight))
        // On appearing as well as on a change, and a beat later: an overflow
        // read in the commit that inserts the card bumps the trigger before
        // its scroll view can show the bar (live 2026-11-09). A passing
        // overflow, such as the 1 pt first layout's, cancels before it.
        .task(id: hidden.overflows) {
            guard hidden.overflows, (try? await Task.sleep(for: .milliseconds(300))) != nil else { return }
            flashes += 1
        }
    }
}

private struct BlockedEdgeFade: ViewModifier {
    struct Hidden: Equatable {
        var above = false
        var below = false

        var overflows: Bool { above || below }
    }

    @Binding var hidden: Hidden
    var edgeFadeHeight: CGFloat = 24

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: Hidden.self) { geometry in
                let offset = geometry.contentOffset.y + geometry.contentInsets.top
                return Hidden(
                    above: offset > 1,
                    below: offset + geometry.containerSize.height < geometry.contentSize.height - 1)
            } action: { _, next in
                hidden = next
            }
            .mask {
                VStack(spacing: 0) {
                    edge(hides: hidden.above, from: .bottom, to: .top)
                    Rectangle()
                    edge(hides: hidden.below, from: .top, to: .bottom)
                }
            }
    }

    private func edge(hides: Bool, from start: UnitPoint, to end: UnitPoint) -> some View {
        LinearGradient(colors: [.black, .black.opacity(hides ? 0 : 1)], startPoint: start, endPoint: end)
            .frame(height: edgeFadeHeight)
    }
}
