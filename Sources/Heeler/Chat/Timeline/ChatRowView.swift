import SwiftUI
import UIKit

/// The widest the conversation gets on a regular-width screen; the
/// Composer and cards share it.
enum ChatTimelineMetrics {
    static let maximumContentWidth: CGFloat = 960
    static let horizontalPadding: CGFloat = 16
    static let inlineIconColumnWidth: CGFloat = 18
    static let inlineIconSpacing: CGFloat = 6
    static let inlineDetailLeadingIndent: CGFloat = inlineIconColumnWidth + inlineIconSpacing
}

extension View {
    /// Chat's centered reading column.
    func chatContentColumn() -> some View {
        padding(.horizontal, ChatTimelineMetrics.horizontalPadding)
            .frame(maxWidth: ChatTimelineMetrics.maximumContentWidth)
            .frame(maxWidth: .infinity)
    }
}

/// One timeline row. The user's messages sit in bubbles; everything the
/// Agent did runs full width.
struct ChatRowView: View {
    @Environment(\.agentDisplayDensity) private var density
    @Environment(\.chatTextPercent) private var percent
    @Environment(\.chatFonts) private var chatFonts
    let row: ChatRow
    let isExpanded: Bool
    /// The changed files whose diffs are open, by recorded path.
    var expandedFiles: Set<String> = []
    let actions: ChatRowActions

    var body: some View {
        let _ = PerfTrace.count("ChatRowView.body")
        content
            .font(chatFonts.body)
            // The cell, measured to fit the row, offers exactly that height
            // as a limit. A stack held to a limit shares it out by
            // flexibility and can cut a line from one text even though the
            // total fits, so rows always take their ideal height.
            .fixedSize(horizontal: false, vertical: true)
            // Under its group's header, as its member.
            .padding(.leading, row.isNested ? 20 : 0)
            .padding(.top, row.topSpacing(in: density, percent: percent))
            .overlay(alignment: .leading) {
                if row.isNested {
                    Rectangle()
                        .fill(ChatVisualStyle.reasoningRail)
                        .frame(width: 1.5)
                        .padding(.leading, 8.25)
                        .accessibilityHidden(true)
                }
            }
            .chatContentColumn()
            .modifier(ChatRowAccessibility(row: row, actions: actions))
            .environment(\.chatImageOpener, actions.imageOpener)
            .environment(\.chatFileOpener, actions.previewFile)
            .environment(\.chatHostLinkOpener, actions.hostLinkOpener)
            .environment(\.chatMarkdownOffersCopy, false)
    }

    @ViewBuilder
    private var content: some View {
        switch row.content {
        case .user(let message):
            ChatUserBubble(message: message, precomputedMarked: row.precomputedMarkedText)
        case .assistant(_, let blocks):
            VStack(alignment: .leading, spacing: 10) {
                ChatMarkdownView(blocks: blocks, isMuted: row.isMuted)
                if let previewFile = actions.previewFile {
                    ForEach(row.precomputedHTMLPaths, id: \.self) { path in
                        ChatHTMLPreviewCard(path: path, previews: actions.htmlPreviews) {
                            previewFile(path, nil)
                        }
                    }
                }
            }
        case .reasoning(let reasoning):
            ChatReasoningRow(reasoning: reasoning, isExpanded: isExpanded) { actions.toggle(row.id) }
        case .tool(let tool):
            if let activity = tool.subagentActivity {
                ChatSubagentActivityRow(activity: activity, isExpanded: isExpanded) { actions.toggle(row.id) }
            } else {
                let actions = actions
                ChatToolRow(
                    tool: tool, isExpanded: isExpanded, expandedFiles: expandedFiles,
                    missingOutputText: actions.missingOutputText,
                    precomputedDiffs: row.precomputedInlineDiffs,
                    toggle: { actions.toggle(row.id) },
                    files: fileActions, textActions: row.hasInnerControls ? textActions : nil,
                    thumbnails: actions.thumbnails,
                    previewImage: { path, image in actions.previewImage(path, nil, image) })
            }
        case .plan(let plan, let blocks):
            ChatPlanRow(plan: plan, blocks: blocks)
        case .questions(let questions):
            ChatQuestionsView(questions: questions)
        case .notice(let notice):
            ChatNoticeRow(notice: notice, isExpanded: isExpanded) { actions.toggle(row.id) }
        case .divider(let divider):
            ChatDividerRow(divider: divider, loadNewer: actions.loadNewer)
        case .pending(let echo):
            ChatPendingBubble(echo: echo, precomputedMarked: row.precomputedMarkedText)
        case .olderHistory(let older):
            ChatOlderHistoryRow(older: older, pull: actions.olderPull?.phase ?? .idle, loadOlder: actions.loadOlder)
        case .turnHeader(let header):
            ChatTurnHeaderRow(header: header) { actions.toggle(row.id) }
        case .toolGroup(let group):
            ChatToolGroupRow(group: group) { actions.toggle(row.id) }
        }
    }

    private var fileActions: ChatFileActions {
        let id = row.id
        let actions = actions
        return ChatFileActions(
            toggle: { actions.toggleFile(id, $0) }, showAll: { actions.showFile(id, $0) },
            retry: { actions.retryOutput(id) })
    }

    /// Copy and Select Text for a row VoiceOver can't read as one element.
    private var textActions: ChatToolRow.TextActions? {
        guard let text = row.copyText else { return nil }
        let actions = actions
        return ChatToolRow.TextActions(copy: { actions.copy(text) }, selectText: { actions.selectText(text) })
    }
}

/// Who said it, then what, for VoiceOver; Copy and Select Text mirror the
/// long-press menu. A row with controls of its own keeps them reachable,
/// and its header carries Copy and Select Text instead.
private struct ChatRowAccessibility: ViewModifier {
    let row: ChatRow
    let actions: ChatRowActions
    @Environment(\.chatImageOpener) private var imageOpener

    func body(content: Content) -> some View {
        if let text = row.copyText, !row.hasInnerControls {
            let images = row.messageImages
            if images.isEmpty {
                content
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier(row.id.accessibilityIdentifier)
                    .accessibilityAction(named: "Copy") { actions.copy(text) }
                    .accessibilityAction(named: "Select Text") { actions.selectText(text) }
                    .environment(\.chatMarkdownReadsAsOne, true)
            } else {
                content
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier(row.id.accessibilityIdentifier)
                    .accessibilityAction(named: "Copy") { actions.copy(text) }
                    .accessibilityAction(named: "Select Text") { actions.selectText(text) }
                    .accessibilityActions { imageActions(images) }
                    .environment(\.chatMarkdownReadsAsOne, true)
            }
        } else {
            content
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(row.id.accessibilityIdentifier)
        }
    }

    /// One action per image the message names, as its links open.
    private func imageActions(_ images: [ChatImageLink.Reference]) -> some View {
        let opener = imageOpener
        return ForEach(images, id: \.path) { @Sendable image in
            let name = image.title ?? RemoteHostPath.lastComponent(of: image.path)
            Button("Preview \(name)") { @MainActor in
                opener?.open(image.path, image.title)
            }
        }
    }

}

private extension ChatRowID {
    var accessibilityIdentifier: String {
        switch self {
        case .entry(let id): "chat.message.\(id.rawValue)"
        case .pending(let id): "chat.pending.\(id.uuidString)"
        case .olderHistory: "chat.older-status"
        case .liveTurn: "chat.turn.live"
        case .turn(let id): "chat.turn.\(id.rawValue)"
        case .group(let id): "chat.group.\(id.rawValue)"
        case .liveGroup(let id): "chat.group.live.\(id.rawValue)"
        }
    }
}

/// An answer's cell content without SwiftUI: the same column, spacing and
/// rail as `ChatRowView` around one `ChatMarkdownDocumentUIView`, which
/// redraws only the blocks a streamed token changed.
struct ChatMarkdownRowConfiguration: UIContentConfiguration {
    let row: ChatRow
    let actions: ChatRowActions

    func makeContentView() -> any UIView & UIContentView {
        ChatMarkdownRowContentView(self)
    }

    func updated(for state: any UIConfigurationState) -> ChatMarkdownRowConfiguration { self }
}

final class ChatMarkdownRowContentView: UIView, UIContentView {
    private let document = ChatMarkdownDocumentUIView()
    private let rail = UIView()
    private var current: ChatMarkdownRowConfiguration
    /// Resolved from the traits at the first measurement after they change.
    private var typography: ChatMarkdownNativeTypography?
    /// The row `document` last drew, whose next revision only adds to it.
    private var drawnRow: ChatRowID?
    private var needsDraw = true
    private var drawnSides: (left: CGFloat, right: CGFloat) = (0, 0)

    init(_ configuration: ChatMarkdownRowConfiguration) {
        current = configuration
        super.init(frame: .zero)
        rail.backgroundColor = UIColor(ChatVisualStyle.reasoningRail)
        addSubview(document)
        addSubview(rail)
        isAccessibilityElement = true
        accessibilityTraits = .staticText
        registerForTraitChanges([
            UITraitPreferredContentSizeCategory.self, UITraitUserInterfaceStyle.self, UITraitDisplayScale.self,
            ChatFontTrait.self, ChatPercentTrait.self, ChatDensityTrait.self, ChatReadingTrait.self,
        ]) { (self: Self, _: UITraitCollection) in
            self.typography = nil
            self.remeasure()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    var configuration: any UIContentConfiguration {
        get { current }
        set {
            guard let next = newValue as? ChatMarkdownRowConfiguration else { return }
            if next.row.isMuted != current.row.isMuted
                || (next.actions.previewFile == nil) != (current.actions.previewFile == nil)
            {
                typography = nil
            }
            current = next
            needsDraw = true
            setNeedsLayout()
        }
    }

    func supports(_ configuration: any UIContentConfiguration) -> Bool {
        configuration is ChatMarkdownRowConfiguration
    }

    override func systemLayoutSizeFitting(
        _ targetSize: CGSize, withHorizontalFittingPriority horizontalFittingPriority: UILayoutPriority,
        verticalFittingPriority: UILayoutPriority
    ) -> CGSize {
        updateTraitsIfNeeded()
        drawIfNeeded()
        let column = column(in: targetSize.width)
        return CGSize(
            width: targetSize.width,
            height: topSpacing + document.resolveLayout(forWidth: column.width - indent).height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0 else { return }
        drawIfNeeded()
        let column = column(in: bounds.width)
        document.frame = CGRect(
            x: column.x + indent, y: topSpacing, width: column.width - indent, height: bounds.height - topSpacing)
        rail.isHidden = !current.row.isNested
        rail.frame = CGRect(x: column.x + 8.25, y: 0, width: 1.5, height: bounds.height)
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        if sides != drawnSides { remeasure() }
    }

    private func remeasure() {
        drawnSides = sides
        invalidateIntrinsicContentSize()
        setNeedsLayout()
    }

    private func drawIfNeeded() {
        guard needsDraw || typography == nil, case .assistant(_, let blocks) = current.row.content else { return }
        let actions = current.actions
        let typography = typography ?? ChatMarkdownNativeTypography(
            traits: traitCollection, isMuted: current.row.isMuted, canOpenImages: true,
            canOpenFiles: actions.previewFile != nil)
        self.typography = typography
        document.linkActions = linkActions
        document.apply(
            blocks: blocks, typography: typography, payloads: current.row.precomputedMarkdown,
            isRevision: drawnRow == current.row.id)
        drawnRow = current.row.id
        needsDraw = false
    }

    private var linkActions: ChatMarkdownLinkActions {
        ChatMarkdownLinkActions(
            imageOpener: current.actions.imageOpener,
            fileOpener: current.actions.previewFile,
            hostLinkOpener: current.actions.hostLinkOpener,
            openURL: { UIApplication.shared.open($0) })
    }

    private var indent: CGFloat { current.row.isNested ? 20 : 0 }

    private var topSpacing: CGFloat {
        current.row.topSpacing(
            in: traitCollection[ChatDensityTrait.self], percent: traitCollection[ChatPercentTrait.self])
    }

    /// The sides the cell reports: a row keeps clear of those alone
    /// (`ChatHostingCell.safeAreaInsets`).
    private var sides: (left: CGFloat, right: CGFloat) {
        let insets = (superview ?? self).safeAreaInsets
        return (insets.left, insets.right)
    }

    /// `chatContentColumn`.
    private func column(in width: CGFloat) -> (x: CGFloat, width: CGFloat) {
        let sides = sides
        let available = max(0, width - sides.left - sides.right)
        let outer = min(available, ChatTimelineMetrics.maximumContentWidth)
        let padding = ChatTimelineMetrics.horizontalPadding
        return (sides.left + (available - outer) / 2 + padding, max(1 + indent, outer - 2 * padding))
    }

    // MARK: Accessibility

    private var blocks: [ChatMarkdownBlock] {
        guard case .assistant(_, let blocks) = current.row.content else { return [] }
        return blocks
    }

    override var accessibilityIdentifier: String? {
        get { current.row.id.accessibilityIdentifier }
        set {}
    }

    override var accessibilityLabel: String? {
        get { ChatMarkdownSpeech.label(for: blocks) }
        set {}
    }

    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get {
            guard let text = current.row.copyText else { return nil }
            let actions = current.actions
            var built = [
                UIAccessibilityCustomAction(name: String(localized: "Copy")) { _ in
                    actions.copy(text)
                    return true
                },
                UIAccessibilityCustomAction(name: String(localized: "Select Text")) { _ in
                    actions.selectText(text)
                    return true
                },
            ]
            built += current.row.messageImages.map { image in
                let name = image.title ?? RemoteHostPath.lastComponent(of: image.path)
                return UIAccessibilityCustomAction(name: String(localized: "Preview \(name)")) { _ in
                    actions.imageOpener.open(image.path, image.title)
                    return true
                }
            }
            built += ChatMarkdownSpeech.innerActions(of: blocks, linkActions: linkActions).map { inner in
                UIAccessibilityCustomAction(name: inner.name) { _ in
                    inner.perform()
                    return true
                }
            }
            return built
        }
        set {}
    }
}

private struct ChatBubble<Content: View>: View {
    @Environment(\.agentDisplayDensity) private var density
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        let shape = ChatVisualStyle.userBubbleShape
        HStack(spacing: 0) {
            Spacer(minLength: 48)
            content
                .padding(.horizontal, density.bubbleHorizontal)
                .padding(.vertical, density.bubbleVertical)
                .background(ChatVisualStyle.userBubbleFill, in: shape)
                .overlay(
                    shape
                        .strokeBorder(ChatVisualStyle.userBubbleBorder, lineWidth: 1)
                        .allowsHitTesting(false))
        }
    }
}

private struct ChatUserBubble: View {
    @Environment(\.chatFonts) private var chatFonts
    let message: ChatUserMessage
    var precomputedMarked: AttributedString? = nil
    @Environment(\.chatImageOpener) private var imageOpener

    var body: some View {
        let marked = precomputedMarked ?? markedContent
        ChatBubble {
            VStack(alignment: .trailing, spacing: 6) {
                messageText(marked)
                    .font(chatFonts.body)
                    .chatMessageLinks(opener: imageOpener)
                if message.imageCount > 0 || !message.attachmentLabels.isEmpty {
                    ChatAttachmentChips(message: message)
                }
            }
            // One element with one label: a label on the stack alone goes
            // to each child, and VoiceOver read the text once per chip.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityLabel(marked: marked))
        }
    }

    private func messageText(_ marked: AttributedString) -> Text {
        let body = ChatMarkdownView.text(marked, in: chatFonts.body, opensImages: imageOpener != nil)
        let text: Text
        if let command = message.command {
            let name = Text("/\(command.name)").fontDesign(.monospaced).foregroundStyle(ChatVisualStyle.cyanInk)
            text = command.arguments.isEmpty ? name : name + Text(verbatim: " ") + body
        } else {
            text = body
        }
        guard message.delivery == .queued else { return text }
        let label = Text(verbatim: ChatAttachmentChips.queuedText)
        let clock = Text(Image(systemName: "clock"))
        return text + Text(verbatim: "  ") + (clock + Text(verbatim: "\u{00a0}") + label)
            .font(chatFonts.caption)
            .foregroundStyle(.secondary)
    }

    private var markedContent: AttributedString {
        if let command = message.command {
            return command.arguments.isEmpty
                ? AttributedString()
                : ChatImageLink.marking(command.arguments, imagePaths: message.imagePaths)
        }
        return ChatImageLink.marking(message.text, imagePaths: message.imagePaths)
    }

    /// "You: text", then what the chips say.
    private func accessibilityLabel(marked: AttributedString) -> String {
        let displayText: String
        if let command = message.command {
            let arguments = String(marked.characters)
            displayText = arguments.isEmpty ? "/\(command.name)" : "/\(command.name) \(arguments)"
        } else {
            displayText = String(marked.characters)
        }
        var parts = [String(localized: "You: \(displayText)")]
        if message.imageCount > 0 {
            parts.append(message.imageCount == 1 ? String(localized: "1 image") : String(localized: "\(message.imageCount) images"))
        }
        parts += message.attachmentLabels
        if message.delivery == .queued { parts.append(ChatAttachmentChips.queuedText) }
        return parts.joined(separator: ", ")
    }
}

private struct ChatAttachmentFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 6
    var verticalSpacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        let lines = computeLines(maxWidth: maxWidth, subviews: subviews)
        let width = lines.map(\.width).max() ?? 0
        let height = lines.reduce(CGFloat(0)) { $0 + $1.height }
            + CGFloat(max(0, lines.count - 1)) * verticalSpacing
        return CGSize(width: min(width, maxWidth), height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let lines = computeLines(maxWidth: bounds.width, subviews: subviews)
        var y = bounds.minY
        for line in lines {
            var x = bounds.maxX - line.width
            for item in line.items {
                let itemY = y + (line.height - item.size.height) / 2
                subviews[item.index].place(
                    at: CGPoint(x: x, y: itemY),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(width: item.size.width, height: item.size.height))
                x += item.size.width + horizontalSpacing
            }
            y += line.height + verticalSpacing
        }
    }

    private struct LineItem {
        let index: Int
        let size: CGSize
    }

    private struct Line {
        var items: [LineItem] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func computeLines(maxWidth: CGFloat, subviews: Subviews) -> [Line] {
        var lines: [Line] = []
        var current = Line()
        let itemProposal = ProposedViewSize(width: maxWidth.isFinite ? maxWidth : nil, height: nil)
        for index in subviews.indices {
            let measured = subviews[index].sizeThatFits(itemProposal)
            let size = CGSize(width: min(measured.width, maxWidth), height: measured.height)
            let nextWidth = current.items.isEmpty ? size.width : current.width + horizontalSpacing + size.width
            if !current.items.isEmpty, nextWidth > maxWidth {
                lines.append(current)
                current = Line(items: [LineItem(index: index, size: size)], width: size.width, height: size.height)
            } else {
                current.items.append(LineItem(index: index, size: size))
                current.width = nextWidth
                current.height = max(current.height, size.height)
            }
        }
        if !current.items.isEmpty {
            lines.append(current)
        }
        return lines
    }
}

private struct ChatAttachmentChips: View {
    @Environment(\.chatFonts) private var chatFonts
    let message: ChatUserMessage

    var body: some View {
        ChatAttachmentFlowLayout(horizontalSpacing: 6, verticalSpacing: 4) {
            if message.imageCount > 0 {
                Label(
                    message.imageCount == 1 ? "1 image" : "\(message.imageCount) images",
                    systemImage: "photo")
                    .lineLimit(1)
            }
            ForEach(message.attachmentLabels.indices, id: \.self) { @Sendable index in
                MainActorContent {
                    Label(message.attachmentLabels[index], systemImage: "paperclip")
                        .lineLimit(1)
                }
            }
        }
        .font(chatFonts.caption)
        .foregroundStyle(.secondary)
    }

    static var queuedText: String {
        String(
            localized: "Queued",
            comment: "Chat: on a message the Agent's program holds in its queue and has not received yet.")
    }
}

private struct ChatPendingBubble: View {
    @Environment(\.chatFonts) private var chatFonts
    let echo: ChatPendingEcho
    var precomputedMarked: AttributedString? = nil
    @Environment(\.chatImageOpener) private var imageOpener

    var body: some View {
        let marked = precomputedMarked ?? ChatImageLink.marking(echo.text, stagedImagePaths: echo.stagedImagePaths)
        VStack(alignment: .trailing, spacing: 4) {
            ChatBubble {
                ChatMarkdownView.text(
                    marked,
                    in: chatFonts.body, opensImages: imageOpener != nil)
                    .font(chatFonts.body)
                    .chatMessageLinks(opener: imageOpener)
            }
            .opacity(echo.state == .sending ? 0.6 : 1)
            if let status {
                Label(status.text, systemImage: status.symbol)
                    .font(chatFonts.caption)
                    .foregroundStyle(status.color)
                    .multilineTextAlignment(.trailing)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .accessibilityElement(children: .combine)
    }

    private var status: (text: String, symbol: String, color: Color)? {
        switch echo.state {
        case .sending:
            (String(localized: "Sending…"), "arrow.up.circle", .secondary)
        case .sent:
            nil
        case .unconfirmed:
            (String(localized: "Sent. It hasn't appeared in the conversation yet."), "clock", .secondary)
        case .outcomeUnknown:
            (String(localized: "May or may not have reached the Agent. Check the terminal."), "exclamationmark.triangle", .orange)
        case .failed(let reason):
            (String(localized: "Not sent. \(reason)"), "exclamationmark.triangle", .errorInk)
        case .notDelivered:
            (String(localized: "Not delivered. The text is still in the Agent's input box."), "exclamationmark.triangle", .orange)
        case .discarded:
            (String(localized: "Not delivered. It's no longer in the Agent's input box."), "exclamationmark.triangle", .orange)
        case .refused(let refusal):
            (refusal, "info.circle", .secondary)
        case .misdirected:
            (String(localized: "Sent, but the Agent recorded it in another session."), "exclamationmark.triangle", .orange)
        }
    }
}

@MainActor
final class ChatReasoningMarkdownCache {
    static let shared = ChatReasoningMarkdownCache()

    private var entries: ChatBoundedLRUCache<String, (blocks: [ChatMarkdownBlock], bytes: Int)>
    private var sourceBytes = 0
    private let maximumEntries: Int
    private let maximumSourceBytes: Int

    init(
        maximumEntries: Int = 256,
        maximumSourceBytes: Int = 2 * 1_024 * 1_024,
        observesMemoryWarning: Bool = true
    ) {
        let cappedEntries = max(1, maximumEntries)
        self.maximumEntries = cappedEntries
        self.maximumSourceBytes = max(1, maximumSourceBytes)
        self.entries = ChatBoundedLRUCache(capacity: cappedEntries)
        if observesMemoryWarning {
            NotificationCenter.default.addObserver(
                self, selector: #selector(clear), name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        }
    }

    var count: Int { entries.count }

    @objc func clear() {
        entries.removeAll()
        sourceBytes = 0
    }

    func cachedBlocks(for source: String) -> [ChatMarkdownBlock]? {
        entries.value(for: source)?.blocks
    }

    func blocks(for source: String) async -> [ChatMarkdownBlock] {
        if let cached = cachedBlocks(for: source) { return cached }
        let parsed = await Self.parse(source)
        guard !Task.isCancelled else { return [] }
        let bytes = source.utf8.count
        guard bytes <= maximumSourceBytes else { return parsed }
        if let cached = cachedBlocks(for: source) { return cached }
        while (entries.count >= maximumEntries || sourceBytes + bytes > maximumSourceBytes),
              let evicted = entries.removeLeastRecent()
        {
            sourceBytes = max(0, sourceBytes - evicted.bytes)
        }
        entries.insert((blocks: parsed, bytes: bytes), for: source)
        sourceBytes += bytes
        return parsed
    }

    @concurrent private static func parse(_ source: String) async -> [ChatMarkdownBlock] {
        guard !Task.isCancelled else { return [] }
        return ChatMarkdown.blocks(from: source)
    }
}

private struct ChatAsyncMarkdown: View {
    @Environment(\.chatFonts) private var chatFonts
    let source: String
    let isMuted: Bool
    let forcesSecondaryFallback: Bool
    @State private var blocks: [ChatMarkdownBlock]

    init(source: String, isMuted: Bool, forcesSecondaryFallback: Bool = false) {
        self.source = source
        self.isMuted = isMuted
        self.forcesSecondaryFallback = forcesSecondaryFallback
        _blocks = State(initialValue: ChatReasoningMarkdownCache.shared.cachedBlocks(for: source) ?? [])
    }

    var body: some View {
        Group {
            if blocks.isEmpty {
                if forcesSecondaryFallback {
                    Text(verbatim: source)
                        .font(chatFonts.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    Text(verbatim: source)
                        .font(chatFonts.footnote)
                }
            } else {
                ChatMarkdownView(blocks: blocks, isMuted: isMuted, usesFootnoteScale: true)
            }
        }
        .task(id: source) {
            let parsed = await ChatReasoningMarkdownCache.shared.blocks(for: source)
            guard !Task.isCancelled else { return }
            if blocks != parsed {
                blocks = parsed
            }
        }
    }
}

private struct ChatReasoningRow: View {
    @Environment(\.agentDisplayDensity) private var density
    @Environment(\.chatFonts) private var chatFonts
    let reasoning: ChatReasoning
    let isExpanded: Bool
    let toggle: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(action: toggle) {
                HStack(alignment: .firstTextBaseline, spacing: ChatTimelineMetrics.inlineIconSpacing) {
                    if !reasoning.text.isEmpty {
                        Image(systemName: "chevron.right")
                            .font(chatFonts.caption2.weight(.semibold))
                            .foregroundStyle(ChatVisualStyle.dimInk)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: isExpanded)
                            .frame(width: 12, alignment: .center)
                    } else {
                        ChatInlineRowIcon(image: Image(systemName: "brain"))
                    }
                    Text(title)
                        .font(chatFonts.caption.monospaced())
                    Spacer(minLength: 0)
                }
                .foregroundStyle(ChatVisualStyle.mutedInk)
                .frame(maxWidth: .infinity, minHeight: density.toolRowHeight(hasAction: !reasoning.text.isEmpty), alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(reasoning.text.isEmpty)
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            if isExpanded {
                HStack(alignment: .top, spacing: 10) {
                    Capsule()
                        .fill(ChatVisualStyle.reasoningRail)
                        .frame(width: 1.5)
                        .accessibilityHidden(true)
                    ChatAsyncMarkdown(source: reasoning.text, isMuted: true, forcesSecondaryFallback: true)
                        .id(reasoning.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.leading, 8.25)
            }
        }
    }

    private var title: String {
        guard let milliseconds = reasoning.durationMilliseconds, milliseconds >= 1_000 else {
            return String(localized: "Reasoning")
        }
        let duration = Duration.milliseconds(milliseconds)
        return String(localized: "Thought for \(duration.formatted(.units(allowed: [.minutes, .seconds], width: .narrow)))")
    }
}

/// Calm live working status text driven solely by `ChatTurnHeaderRow`'s 1 Hz
/// `TimelineView`, avoiding continuous 120 Hz GPU mask animations.
private struct ChatWorkingStatusText: View {
    let text: String
    let elapsedSeconds: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Text(verbatim: text)
            .lineLimit(1)
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .opacity(reduceMotion ? 1.0 : (elapsedSeconds.isMultiple(of: 2) ? 1.0 : 0.72))
    }
}

/// A turn's header: "Working for 1:05" while it runs, which ticks inside
/// the cell and never changes the row; "Worked for 35s" over a finished
/// turn's folded steps. A hairline closes it, as the answer follows.
private struct ChatTurnHeaderRow: View {
    @Environment(\.agentDisplayDensity) private var density
    @Environment(\.chatFonts) private var chatFonts
    let header: ChatTurnHeader
    let toggle: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            switch header.state {
            case .working(let since):
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let interval = context.date.timeIntervalSince(since)
                    ChatWorkingStatusText(
                        text: header.workingLine(elapsed: Self.clock(interval)),
                        elapsedSeconds: max(0, Int(interval)))
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Working")
                        .accessibilityValue([Self.spoken(interval), header.spokenDetail].compactMap { $0 }.joined(separator: ", "))
                }
                .font(chatFonts.subheadline)
                .frame(maxWidth: .infinity, minHeight: density.toolHeight, alignment: .leading)
                .accessibilityAddTraits(.updatesFrequently)
            case .worked(let duration):
                Button(action: toggle) {
                    HStack(spacing: 4) {
                        Text(Self.title(duration))
                        Image(systemName: "chevron.right")
                            .font(chatFonts.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(header.isOpen ? 90 : 0))
                            .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: header.isOpen)
                        Spacer(minLength: 0)
                    }
                    .font(chatFonts.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: density.toolRowHeight(hasAction: true), alignment: .leading)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(duration.map { String(localized: "Worked for \(Self.spoken($0))") } ?? String(localized: "Details"))
                .accessibilityValue(header.isOpen ? String(localized: "Expanded") : String(localized: "Collapsed"))
                .accessibilityHint(Self.hint(isOpen: header.isOpen, steps: header.stepCount))
            }
            Rectangle()
                .fill(ChatVisualStyle.dividerLine)
                .frame(height: 1 / max(displayScale, 1))
                .accessibilityHidden(true)
        }
    }

    /// "Shows 3 steps": one whole phrase per state and count, so each
    /// language orders its verb and count.
    static func hint(isOpen: Bool, steps: Int) -> String {
        switch (isOpen, steps == 1) {
        case (true, true): String(localized: "Hides 1 step")
        case (true, false): String(localized: "Hides \(steps) steps")
        case (false, true): String(localized: "Shows 1 step")
        case (false, false): String(localized: "Shows \(steps) steps")
        }
    }

    /// "Worked for 35s", or "Details" when the records give no duration.
    static func title(_ duration: TimeInterval?) -> String {
        guard let duration else { return String(localized: "Details") }
        let seconds = max(1, Int(duration.rounded()))
        let formatted = Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow))
        return String(localized: "Worked for \(formatted)")
    }

    /// "1 minute, 5 seconds": what VoiceOver reads for a duration.
    static func spoken(_ interval: TimeInterval) -> String {
        Duration.seconds(max(1, Int(interval.rounded())))
            .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
    }

    /// "0:42", "1:05", "1:02:03".
    static func clock(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval))
        let (hours, minutes, rest) = (seconds / 3_600, seconds / 60 % 60, seconds % 60)
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, rest)
            : String(format: "%d:%02d", minutes, rest)
    }
}

/// Two or more consecutive tool calls as one compact summary pill: what they
/// did, their lines changed, and whether any is running or failed. Opening it
/// shows each call's own row below it.
private struct ChatToolGroupRow: View {
    @Environment(\.agentDisplayDensity) private var density
    @Environment(\.chatFonts) private var chatFonts
    @Environment(\.themeColors) private var themeColors
    let group: ChatToolGroup
    let toggle: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        Button(action: toggle) {
            HStack(alignment: .center, spacing: 8) {
                ChatToolBadgeIcon(kind: group.kind)
                Text(verbatim: group.summary)
                    .font(chatFonts.caption.monospaced())
                    .foregroundStyle(ChatVisualStyle.toolInk)
                    // Keep compact summaries to a single line at standard sizes so prose stays prominent.
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if let added = group.added, let removed = group.removed {
                    ChatDiffBadge(diff: ChatDiffStats(added: added, removed: removed))
                }
                if group.isRunning {
                    ChatRunningSpinner()
                } else if group.failed > 0 {
                    Label("\(group.failed) failed", systemImage: "xmark.circle")
                        .font(chatFonts.caption2.monospaced().weight(.medium))
                        .foregroundStyle(ChatVisualStyle.diffRemovedInk)
                        .labelStyle(.titleAndIcon)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(ChatVisualStyle.rosePillFill, in: Capsule())
                        .overlay(Capsule().strokeBorder(ChatVisualStyle.rosePillBorder, lineWidth: 1))
                        .fixedSize()
                }
                Image(systemName: "chevron.right")
                    .font(chatFonts.caption2.weight(.semibold))
                    .foregroundStyle(ChatVisualStyle.dimInk)
                    .rotationEffect(.degrees(group.isOpen ? 90 : 0))
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: group.isOpen)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: density.toolRowHeight(hasAction: true), alignment: .leading)
            .background(ChatVisualStyle.toolSurface, in: shape)
            .overlay(
                shape
                    .strokeBorder(ChatVisualStyle.toolBorder, lineWidth: 1)
                    .allowsHitTesting(false))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(group.isOpen ? String(localized: "Expanded") : String(localized: "Collapsed"))
        .accessibilityHint(hint)
        .accessibilityAddTraits(.isButton)
    }

    /// "Shows 3 calls": one whole phrase per state and count.
    private var hint: String {
        switch (group.isOpen, group.calls == 1) {
        case (true, true): String(localized: "Hides 1 call")
        case (true, false): String(localized: "Hides \(group.calls) calls")
        case (false, true): String(localized: "Shows 1 call")
        case (false, false): String(localized: "Shows \(group.calls) calls")
        }
    }

    private var accessibilityLabel: String {
        var parts = [group.summary]
        if let added = group.added, let removed = group.removed {
            parts.append(String(localized: "\(added) added, \(removed) removed"))
        }
        if group.isRunning {
            parts.append(String(localized: "Running"))
        } else if group.failed > 0 {
            parts.append(String(localized: "\(group.failed) failed"))
        }
        return parts.joined(separator: ", ")
    }
}

/// Recorded lifecycle events, not successful tool calls or a live worker status.
struct ChatSubagentPresentation {
    static let icon = Image("LucideBot").renderingMode(.template)
    let activity: ChatSubagentActivity

    var name: String {
        activity.agentPath?.split(separator: "/").last.map(String.init) ?? String(localized: "Unnamed subagent")
    }

    var status: String { Self.label(for: activity.events.last ?? "unknown") }
    var eventCount: String {
        activity.events.count == 1
            ? String(localized: "1 event") : String(localized: "\(activity.events.count) events")
    }

    var copyText: String {
        ([String(localized: "Subagent: \(name)"), activity.agentPath].compactMap { $0 }
            + history.map(\.label)).joined(separator: "\n")
    }

    struct EventRun: Identifiable {
        let id: Int
        let kind: String
        var count: Int

        var label: String {
            let label = ChatSubagentPresentation.label(for: kind)
            return count == 1 ? label : "\(label) ×\(count)"
        }
    }

    /// Repeated message exchanges stay available without another wall of rows.
    var history: [EventRun] {
        var runs: [EventRun] = []
        for (index, kind) in activity.events.enumerated() {
            if runs.last?.kind == kind {
                runs[runs.count - 1].count += 1
            } else {
                runs.append(EventRun(id: index, kind: kind, count: 1))
            }
        }
        return runs
    }

    /// What a recorded event says. `kind` is the record's own word, matched
    /// as written; only the label is in the app's language.
    static func label(for kind: String) -> String {
        switch kind {
        case "started": String(localized: "Started")
        case "interacted": String(localized: "Message exchanged")
        case "completed": String(localized: "Completed")
        case "interrupted": String(localized: "Interrupted")
        default: String(localized: "Activity recorded")
        }
    }

    static func symbol(for kind: String) -> String {
        switch kind {
        case "started": "play.circle"
        case "interacted": "bubble.left.and.bubble.right"
        case "completed": "checkmark.circle"
        case "interrupted": "pause.circle"
        default: "ellipsis.circle"
        }
    }
}

private struct ChatSubagentActivityRow: View {
    @Environment(\.agentDisplayDensity) private var density
    @Environment(\.chatFonts) private var chatFonts
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .caption) private var historyIconWidth: CGFloat = 18
    let activity: ChatSubagentActivity
    let isExpanded: Bool
    let toggle: () -> Void

    private var presentation: ChatSubagentPresentation { ChatSubagentPresentation(activity: activity) }

    private var hasExpandableContent: Bool {
        (activity.agentPath?.isEmpty == false) || !presentation.history.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(action: toggle) {
                HStack(alignment: .firstTextBaseline, spacing: ChatTimelineMetrics.inlineIconSpacing) {
                    ChatToolKindIcon(kind: .agent)
                    Text(verbatim: [presentation.name, presentation.status, presentation.eventCount]
                        .joined(separator: " · "))
                        .lineLimit(isExpanded || dynamicTypeSize.isAccessibilitySize ? nil : 2)
                    if hasExpandableContent {
                        Image(systemName: "chevron.right")
                            .font(chatFonts.caption2.weight(.semibold))
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: isExpanded)
                    }
                    Spacer(minLength: 0)
                }
                .font(chatFonts.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: density.toolRowHeight(hasAction: hasExpandableContent), alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(!hasExpandableContent)
            .accessibilityLabel("Subagent, \(presentation.name)")
            .accessibilityValue(
                (
                    [presentation.status, presentation.eventCount]
                    + (hasExpandableContent
                        ? [isExpanded ? String(localized: "Expanded") : String(localized: "Collapsed")]
                        : [])
                ).joined(separator: ", "))
            .accessibilityHint(
                hasExpandableContent
                    ? (isExpanded ? String(localized: "Hides activity history") : String(localized: "Shows activity history"))
                    : "")
            if isExpanded, hasExpandableContent {
                VStack(alignment: .leading, spacing: 8) {
                    if let path = activity.agentPath, !path.isEmpty {
                        Text(verbatim: path)
                            .font(chatFonts.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(presentation.history) { @Sendable event in
                        MainActorContent {
                            Label {
                                Text(event.label)
                            } icon: {
                                Image(systemName: ChatSubagentPresentation.symbol(for: event.kind))
                                    .frame(width: historyIconWidth)
                            }
                            .font(chatFonts.caption)
                            .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.leading, ChatTimelineMetrics.inlineDetailLeadingIndent)
            }
        }
    }
}

private struct ChatToolRow: View {
    @Environment(\.agentDisplayDensity) private var density
    @Environment(\.chatFonts) private var chatFonts
    @Environment(\.themeColors) private var themeColors
    struct TextActions {
        var copy: () -> Void
        var selectText: () -> Void
    }

    let tool: ChatToolActivity
    let isExpanded: Bool
    let expandedFiles: Set<String>
    let missingOutputText: String
    var precomputedDiffs: [String: ChatFileDiff] = [:]
    let toggle: () -> Void
    let files: ChatFileActions
    /// Set when the row's own controls keep VoiceOver from reading it as
    /// one element, so the header carries them.
    let textActions: TextActions?
    let thumbnails: ChatImageThumbnails?
    let previewImage: @MainActor (String, UIImage?) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var titleIsTruncated = false

    private var needsTitleTruncationProbe: Bool {
        guard !tool.hasExpandableDetails, !tool.title.contains(where: \.isNewline) else { return false }
        return dynamicTypeSize.isAccessibilitySize || tool.title.count >= 24
    }

    private var canExpand: Bool {
        tool.hasExpandableDetails || tool.title.contains(where: \.isNewline) || titleIsTruncated
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Button(action: toggle) {
                HStack(alignment: .firstTextBaseline, spacing: ChatTimelineMetrics.inlineIconSpacing) {
                    // A read that showed an image reads as one.
                    ChatToolKindIcon(
                        kind: tool.imagePath == nil ? tool.kind : .image,
                        tint: nil)
                    titleText
                        .foregroundStyle(.secondary)
                    if let diff = tool.diff {
                        ChatDiffBadge(diff: diff)
                    }
                    if tool.status != .succeeded || tool.cardAnswer == .allowed || tool.showsDiffAsOutput {
                        ChatToolStatusBadge(
                            status: tool.status, exitCode: tool.exitCode, cardAnswer: tool.cardAnswer,
                            isNotUpdating: tool.isNotUpdating, showsDonePill: tool.showsDiffAsOutput)
                    }
                    if canExpand {
                        Image(systemName: "chevron.right")
                            .font(chatFonts.caption2.weight(.semibold))
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: isExpanded)
                    }
                    Spacer(minLength: 0)
                }
                .font(chatFonts.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: density.toolRowHeight(hasAction: canExpand), alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(!canExpand)
            .accessibilityValue(canExpand ? (isExpanded ? String(localized: "Expanded") : String(localized: "Collapsed")) : "")
            .accessibilityHint(canExpand ? hint : "")
            .accessibilityActions {
                if let textActions {
                    Button("Copy", action: textActions.copy)
                    Button("Select Text", action: textActions.selectText)
                }
            }
            if let path = tool.imagePath {
                ChatImageThumbnail(path: path, thumbnails: thumbnails) { previewImage(path, $0) }
                    .padding(.leading, ChatTimelineMetrics.inlineDetailLeadingIndent)
            }
            if isExpanded, tool.hasExpandableDetails {
                details
                    .padding(.leading, ChatTimelineMetrics.inlineDetailLeadingIndent)
            }
            if let changes = tool.fileChanges, !tool.showsDiffAsOutput {
                ChatFileChangesList(
                    changes: changes, expandedFiles: expandedFiles, read: tool.outputRead,
                    missingOutputText: fileMissingOutputText, precomputedDiffs: precomputedDiffs, actions: files)
                    .padding(.leading, ChatTimelineMetrics.inlineDetailLeadingIndent)
            }
        }
        .onChange(of: tool.title) { _, _ in
            if titleIsTruncated { titleIsTruncated = false }
        }
    }

    @ViewBuilder
    private var titleText: some View {
        let base = Text(verbatim: tool.title)
            .font(chatFonts.subheadline)
            .modifier(ChatFontDesign(isCode: titleIsCode))
            .lineLimit(canExpand && isExpanded ? nil : 1)
        if needsTitleTruncationProbe {
            base.modifier(
                ChatTextTruncationProbe(
                    text: tool.title, font: chatFonts.subheadline, textStyle: .subheadline,
                    isCode: titleIsCode, usesChatFonts: true, lineLimit: 1,
                    trailingAllowance: titleIsTruncated ? 16 : 0,
                    isTruncated: $titleIsTruncated))
        } else {
            base
        }
    }

    /// What an open diff says while its lines were never read; nil for a
    /// row with no record to read them from.
    private var fileMissingOutputText: String? {
        tool.output == nil ? nil : missingOutputText
    }

    /// A call that never ran has no output: expanding it shows the whole
    /// call and any note or questions.
    private var hint: String {
        switch (isExpanded, tool.showsDiffAsOutput, tool.ran) {
        case (true, true, _): String(localized: "Hides the diff")
        case (false, true, _): String(localized: "Shows the diff")
        case (true, false, true): String(localized: "Hides the output")
        case (false, false, true): String(localized: "Shows the output")
        case (true, false, false): String(localized: "Hides the details")
        case (false, false, false): String(localized: "Shows the details")
        }
    }

    /// Commands, paths and patterns read as code. A command row with a
    /// subtitle is titled by its description, and the command moves below,
    /// unless the program put its description there (`subtitleIsProse`).
    private var titleIsCode: Bool {
        switch tool.kind {
        case .command: tool.subtitleIsProse == true || (tool.subtitle?.isEmpty ?? true)
        case .fileEdit, .fileWrite, .fileRead, .search, .listing: true
        default: false
        }
    }

    private var subtitleIsCode: Bool {
        guard tool.subtitleIsProse != true else { return false }
        return switch tool.kind {
        case .command, .fileEdit, .fileWrite, .fileRead, .search, .listing: true
        default: false
        }
    }

    @ViewBuilder
    private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let subtitle = tool.subtitle, !subtitle.isEmpty {
                Text(verbatim: subtitle)
                    .font(chatFonts.caption)
                    .modifier(ChatFontDesign(isCode: subtitleIsCode))
                    .foregroundStyle(.secondary)
            }
            if let note = tool.note, !note.isEmpty {
                Label {
                    Text(verbatim: note)
                } icon: {
                    Image(systemName: "text.bubble")
                }
                .font(chatFonts.footnote)
                .foregroundStyle(.secondary)
            }
            if !tool.questions.isEmpty {
                ChatQuestionsView(questions: tool.questions)
            }
            if tool.showsDiffAsOutput, let changes = tool.fileChanges {
                ForEach(changes.files.indices, id: \.self) { @Sendable index in
                    MainActorContent {
                        let file = changes.files[index]
                        if changes.files.count > 1 {
                            ChatFileDiffHeading(file: file, path: changes.displayPath(of: file))
                        }
                        if file.lineCount > 0 {
                            ChatInlineFileDiff(
                                file: file, read: tool.outputRead, missingOutputText: fileMissingOutputText,
                                precomputedDiff: precomputedDiffs[file.path], actions: files)
                        } else {
                            Text("No lines changed.")
                                .font(chatFonts.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } else if let preview = tool.preview {
                if !preview.text.isEmpty {
                    ChatToolOutputText(text: preview.text)
                }
                if preview.imageCount > 0 {
                    Label(
                        preview.imageCount == 1 ? "1 image" : "\(preview.imageCount) images",
                        systemImage: "photo")
                        .font(chatFonts.caption)
                        .foregroundStyle(.secondary)
                }
                if let continuation = Self.continuation(of: preview, read: tool.outputRead) {
                    Text(continuation)
                        .font(chatFonts.caption)
                        .foregroundStyle(.secondary)
                }
            } else if let read = tool.outputRead {
                if let text = Self.missingPreview(read, didRun: tool.ran) {
                    Text(text)
                        .font(chatFonts.caption)
                        .foregroundStyle(.secondary)
                }
            } else if !tool.ran {
                // A call that never ran has no output to speak of.
                EmptyView()
            } else if tool.output != nil {
                Text(missingOutputText)
                    .font(chatFonts.caption)
                    .foregroundStyle(.secondary)
            } else if tool.questions.isEmpty, tool.note == nil {
                Text(Self.noOutputText(for: tool))
                    .font(chatFonts.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// What follows a preview: the rest loading, why it could not be read,
    /// or where it goes on. A read starts only for a preview cut short.
    private static func continuation(of preview: ChatToolPreview, read: ChatToolActivity.OutputRead?) -> String? {
        switch read {
        case .loading?: String(localized: "Loading the full output…")
        case .failed(let message)?, .unavailable(let message)?: message
        case .read?, nil: preview.isTruncated ? String(localized: "Output continues in the terminal.") : nil
        }
    }

    /// What a row with nothing to read says: a call running when last seen
    /// may have printed since.
    private static func noOutputText(for tool: ChatToolActivity) -> String {
        guard tool.status == .running else { return String(localized: "No output.") }
        return tool.isNotUpdating ? String(localized: "No output when last seen.") : String(localized: "Running…")
    }

    /// What a row with no preview says about its read; nil when the read
    /// found nothing for a call that never ran.
    private static func missingPreview(_ read: ChatToolActivity.OutputRead, didRun: Bool) -> String? {
        switch read {
        case .loading: String(localized: "Loading output…")
        case .read: didRun ? String(localized: "No output.") : nil
        case .failed(let message), .unavailable(let message): message
        }
    }

    static func icon(for kind: ChatToolActivity.Kind) -> Image {
        switch kind {
        case .command: Image(systemName: "terminal")
        case .fileEdit: Image(systemName: "pencil")
        case .fileWrite: Image(systemName: "doc.badge.plus")
        case .fileRead: Image(systemName: "doc.text")
        case .search, .listing: Image(systemName: "magnifyingglass")
        case .web: Image(systemName: "globe")
        case .agent: ChatSubagentPresentation.icon
        case .question: Image(systemName: "questionmark.bubble")
        case .todo: Image(systemName: "checklist")
        case .mcp: Image(systemName: "puzzlepiece.extension")
        case .image: Image(systemName: "photo")
        case .other: Image(systemName: "wrench.and.screwdriver")
        }
    }
}

/// Leading glyph in the shared 18pt column of an inline timeline row
/// (reasoning, tool group, tool call, or notice). Every symbol and vector
/// asset is aspect-fitted inside a square box and centered on the first
/// line's cap-height, since `.resizable()` strips SF Symbols' intrinsic
/// baseline just as vector assets carry none.
private struct ChatInlineRowIcon: View {
    @ScaledMetric(relativeTo: .subheadline) private var scaledIconSize: CGFloat = 15
    @ScaledMetric(relativeTo: .subheadline) private var titleCapHeight = UIFont.systemFont(ofSize: 15).capHeight
    let image: Image

    private var iconSize: CGFloat {
        min(scaledIconSize, ChatTimelineMetrics.inlineIconColumnWidth)
    }

    var body: some View {
        image
            .resizable()
            .scaledToFit()
            .frame(width: iconSize, height: iconSize)
            .frame(width: ChatTimelineMetrics.inlineIconColumnWidth)
            .alignmentGuide(.firstTextBaseline) { [titleCapHeight] dimensions in
                dimensions[VerticalAlignment.center] + titleCapHeight / 2
            }
            .accessibilityHidden(true)
    }
}

private struct ChatToolKindIcon: View {
    let kind: ChatToolActivity.Kind
    var tint: Color? = nil

    var body: some View {
        ChatInlineRowIcon(image: ChatToolRow.icon(for: kind))
            .foregroundStyle(tint ?? ChatVisualStyle.toolBadgeColors(for: kind).ink.opacity(0.9))
    }
}

/// Compact rounded-square badge for grouped tool rows, matching Warm Obsidian's
/// colored tool markers on Emerald OLED's dark surface.
private struct ChatToolBadgeIcon: View {
    let kind: ChatToolActivity.Kind

    var body: some View {
        let palette = ChatVisualStyle.toolBadgeColors(for: kind)
        ChatToolRow.icon(for: kind)
            .resizable()
            .scaledToFit()
            .frame(width: 10.5, height: 10.5)
            .foregroundStyle(palette.ink)
            .frame(width: 18, height: 18)
            .background(palette.fill, in: RoundedRectangle(cornerRadius: 4.5, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// A tool's output text: as tall as the text up to a limit, then scrolling
/// inside, so a long output never makes the row a screen tall.
private struct ChatToolOutputText: View {
    @Environment(\.chatFonts) private var chatFonts
    let text: String
    @ScaledMetric(relativeTo: .caption) private var maximumHeight: CGFloat = 240

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        ScrollView {
            Text(verbatim: text)
                .font(chatFonts.caption.monospaced())
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(9)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxHeight: maximumHeight)
        .fixedSize(horizontal: false, vertical: true)
        .background(ChatVisualStyle.codeCardBackground, in: shape)
        .overlay(shape.strokeBorder(ChatVisualStyle.codeBorder, lineWidth: 1).allowsHitTesting(false))
    }
}

struct ChatDiffBadge: View {
    @Environment(\.chatFonts) private var chatFonts
    let diff: ChatDiffStats

    var body: some View {
        HStack(spacing: 4) {
            Text("+\(diff.added)").foregroundStyle(ChatVisualStyle.diffAddedInk)
            Text("−\(diff.removed)").foregroundStyle(ChatVisualStyle.diffRemovedInk)
        }
        .font(chatFonts.caption2.monospaced().weight(.medium))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(diff.added) added, \(diff.removed) removed")
    }
}

/// Static running indicator over a hidden subheadline glyph, aligned with
/// the title's first line without running a continuous 60-120 Hz spinner.
private struct ChatRunningSpinner: View {
    @Environment(\.chatFonts) private var chatFonts
    var body: some View {
        Text(Image(systemName: "circle"))
            .font(chatFonts.subheadline)
            .hidden()
            .overlay {
                Image(systemName: "circle.dotted")
                    .font(chatFonts.caption.weight(.semibold))
                    .foregroundStyle(ChatVisualStyle.emerald)
                    .accessibilityHidden(true)
            }
    }
}

private struct ChatToolStatusBadge: View {
    @Environment(\.chatFonts) private var chatFonts
    let status: ChatToolActivity.Status
    let exitCode: Int?
    /// Set only where the status agrees: `allowed` on a call that ran,
    /// `stopped` on one that didn't.
    var cardAnswer: ChatToolActivity.CardAnswer? = nil
    /// A running call shown while nothing live backs the timeline.
    var isNotUpdating = false
    /// When true, completed file-edit/write rows render an Emerald OLED `✓ Done` pill.
    var showsDonePill = false

    var body: some View {
        switch status {
        case .running where isNotUpdating:
            Label("Running when last seen", systemImage: "clock")
                .font(chatFonts.caption2.monospaced())
                .foregroundStyle(ChatVisualStyle.mutedInk)
                .labelStyle(.titleAndIcon)
        case .running:
            ChatRunningSpinner()
                .accessibilityLabel("Running")
        case .succeeded where cardAnswer != .allowed && showsDonePill:
            Label("Done", systemImage: "checkmark")
                .font(chatFonts.caption2.monospaced().weight(.medium))
                .foregroundStyle(ChatVisualStyle.emeraldPillInk)
                .labelStyle(.titleAndIcon)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(ChatVisualStyle.emeraldPillFill, in: Capsule())
                .overlay(Capsule().strokeBorder(ChatVisualStyle.emeraldPillBorder, lineWidth: 1))
                .fixedSize()
                .accessibilityLabel("Done")
        case .succeeded where cardAnswer != .allowed:
            Image(systemName: "checkmark")
                .font(chatFonts.caption.weight(.semibold))
                .foregroundStyle(ChatVisualStyle.emeraldPillInk)
                .accessibilityLabel("Done")
        default:
            let pill = pillColors
            Label(label, systemImage: symbol)
                .font(chatFonts.caption2.monospaced().weight(.medium))
                .foregroundStyle(pill.ink)
                .labelStyle(.titleAndIcon)
                .padding(.horizontal, 6.5)
                .padding(.vertical, 2)
                .background(pill.fill, in: Capsule())
                .overlay(Capsule().strokeBorder(pill.border, lineWidth: 1))
                .fixedSize()
        }
    }

    private var pillColors: (fill: Color, border: Color, ink: Color) {
        if cardAnswer == .stopped {
            return (ChatVisualStyle.toolSurface, ChatVisualStyle.toolBorder, ChatVisualStyle.mutedInk)
        }
        switch status {
        case .succeeded:
            return (ChatVisualStyle.emeraldPillFill, ChatVisualStyle.emeraldPillBorder, ChatVisualStyle.emeraldPillInk)
        case .awaitingApproval, .declined:
            return (ChatVisualStyle.amberPillFill, ChatVisualStyle.amberPillBorder, ChatVisualStyle.amberInk)
        case .failed:
            return (ChatVisualStyle.rosePillFill, ChatVisualStyle.rosePillBorder, ChatVisualStyle.diffRemovedInk)
        default:
            return (ChatVisualStyle.toolSurface, ChatVisualStyle.toolBorder, ChatVisualStyle.mutedInk)
        }
    }

    /// A plain success shows only its checkmark, so `succeeded` gets here
    /// only when it was allowed in Chat.
    private var label: String {
        if cardAnswer == .stopped { return String(localized: "Stopped") }
        switch status {
        case .awaitingApproval: return String(localized: "Waiting")
        case .succeeded: return String(localized: "Allowed")
        case .failed: return exitCode.map { String(localized: "Exit \($0)") } ?? String(localized: "Failed")
        case .declined: return String(localized: "Declined")
        case .interrupted: return String(localized: "Interrupted")
        case .notCompleted: return String(localized: "Not completed")
        case .noResult: return String(localized: "No result")
        case .started: return String(localized: "Started")
        case .chatInstead: return String(localized: "Chat Instead")
        case .running: return ""
        }
    }

    private var symbol: String {
        if cardAnswer == .stopped { return "stop.circle" }
        switch status {
        case .awaitingApproval: return "hand.raised"
        case .succeeded: return "checkmark"
        case .failed: return "xmark.circle"
        case .declined: return "nosign"
        case .interrupted: return "stop.circle"
        case .notCompleted, .noResult: return "minus.circle"
        case .started: return "arrow.up.forward.circle"
        case .chatInstead: return "bubble.left.and.bubble.right"
        case .running: return ""
        }
    }
}

private struct ChatPlanRow: View {
    @Environment(\.chatFonts) private var chatFonts
    @Environment(\.themeColors) private var themeColors
    let plan: ChatPlan
    let blocks: [ChatMarkdownBlock]

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "list.bullet.clipboard")
                    .foregroundStyle(ChatVisualStyle.violetBadgeInk)
                Text("Plan")
                    .font(chatFonts.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
                ChatToolStatusBadge(status: plan.status, exitCode: nil, cardAnswer: plan.cardAnswer)
            }
            ChatMarkdownView(blocks: blocks)
            if let note = plan.note, !note.isEmpty {
                Label {
                    Text(verbatim: note)
                } icon: {
                    Image(systemName: "text.bubble")
                }
                .font(chatFonts.footnote)
                .foregroundStyle(ChatVisualStyle.mutedInk)
            }
        }
        .padding(12)
        .background(ChatVisualStyle.toolSurface, in: shape)
        .overlay(shape.strokeBorder(ChatVisualStyle.toolBorder, lineWidth: 1).allowsHitTesting(false))
    }
}

private struct ChatQuestionsView: View {
    @Environment(\.chatFonts) private var chatFonts
    let questions: [ChatQuestion]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(questions.indices, id: \.self) { @Sendable index in
                MainActorContent {
                    let question = questions[index]
                    VStack(alignment: .leading, spacing: 2) {
                        if let header = question.header, !header.isEmpty {
                            Text(verbatim: header)
                                .font(chatFonts.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        Text(verbatim: question.text)
                            .font(chatFonts.subheadline)
                        if let answer = question.answer {
                            Label {
                                Text(verbatim: answer)
                            } icon: {
                                Image(systemName: "arrow.turn.down.right")
                            }
                            .font(chatFonts.subheadline.weight(.medium))
                        } else if let answer = question.queuedAnswer {
                            Label {
                                Text(verbatim: answer)
                            } icon: {
                                Image(systemName: "clock")
                            }
                            .font(chatFonts.subheadline.weight(.medium))
                            Text("Queued. Codex sends it after its next tool call.")
                                .font(chatFonts.caption)
                                .foregroundStyle(.secondary)
                        } else if question.isSkipped {
                            // In the answer's place, plain and secondary,
                            // so it reads as no answer rather than one.
                            Label {
                                Text("Skipped", comment: "In a question's answer place under a Chat tool row: the question was skipped")
                            } icon: {
                                Image(systemName: "arrow.turn.down.right")
                            }
                            .font(chatFonts.subheadline)
                            .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ChatNoticeRow: View {
    @Environment(\.agentDisplayDensity) private var density
    @Environment(\.chatFonts) private var chatFonts
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let notice: ChatNotice
    let isExpanded: Bool
    let toggle: () -> Void

    private var isUserCommand: Bool { notice.userCommandText != nil }

    var body: some View {
        if notice.isCollapsibleDetail {
            collapsibleBody
        } else {
            standardBody
        }
    }

    private var collapsibleBody: some View {
        VStack(alignment: .leading, spacing: 5) {
            Button(action: toggle) {
                HStack(alignment: .firstTextBaseline, spacing: ChatTimelineMetrics.inlineIconSpacing) {
                    ChatInlineRowIcon(image: Image(systemName: symbol))
                    Text(verbatim: notice.title)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                        .layoutPriority(2)
                    if !isExpanded, let preview = notice.collapsedDetailSummary {
                        Text(verbatim: "· \(preview)")
                            .font(chatFonts.caption)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .layoutPriority(1)
                    }
                    Image(systemName: "chevron.right")
                        .font(chatFonts.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: isExpanded)
                    Spacer(minLength: 0)
                }
                .font(chatFonts.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: density.toolRowHeight(hasAction: true), alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(notice.title)
            .accessibilityValue(isExpanded ? String(localized: "Expanded") : String(localized: "Collapsed"))
            .accessibilityHint(
                isExpanded
                    ? String(localized: "Hides command details")
                    : String(localized: "Shows command details"))
            if isExpanded, let detail = notice.detail, !detail.isEmpty {
                HStack(alignment: .top, spacing: 10) {
                    Capsule()
                        .fill(Color(uiColor: .separator))
                        .frame(width: 1.5)
                        .accessibilityHidden(true)
                    Text(verbatim: detail)
                        .font(chatFonts.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.leading, 8.25)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var standardBody: some View {
        VStack(alignment: .leading, spacing: isUserCommand ? 4 : 6) {
            if let command = notice.userCommandText {
                ChatBubble {
                    Text(verbatim: command)
                        .font(chatFonts.body)
                        .foregroundStyle(.primary)
                        .accessibilityLabel("You: \(command)")
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: ChatTimelineMetrics.inlineIconSpacing) {
                    ChatInlineRowIcon(image: Image(systemName: symbol))
                    Text(verbatim: notice.title)
                    Spacer(minLength: 0)
                }
                .font(chatFonts.subheadline)
            }
            if let detail = notice.detail, !detail.isEmpty {
                let hasWebLink = detail.range(of: "https://", options: .caseInsensitive) != nil
                    || detail.range(of: "http://", options: .caseInsensitive) != nil
                if notice.kind == .hook || hasWebLink {
                    ChatAsyncMarkdown(
                        source: detail,
                        isMuted: notice.kind != .error)
                        .id(detail)
                        .padding(.leading, isUserCommand ? 0 : ChatTimelineMetrics.inlineDetailLeadingIndent)
                } else {
                    Text(verbatim: detail)
                        .font(chatFonts.caption)
                        .lineLimit(6)
                        .padding(.leading, isUserCommand ? 0 : ChatTimelineMetrics.inlineDetailLeadingIndent)
                }
            }
            if !notice.questions.isEmpty {
                ChatQuestionsView(questions: notice.questions)
                    .padding(.leading, isUserCommand ? 0 : ChatTimelineMetrics.inlineDetailLeadingIndent)
            }
        }
        .foregroundStyle(notice.kind == .error ? AnyShapeStyle(.errorInk) : AnyShapeStyle(.secondary))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var symbol: String {
        switch notice.kind {
        case .command: "slash.circle"
        case .shellCommand: "terminal"
        case .pythonCommand: "chevron.left.forwardslash.chevron.right"
        case .taskNotification: "bell"
        case .interrupted: "stop.circle"
        case .stopped: "pause.circle"
        case .error: "exclamationmark.triangle"
        case .modelChange: "cpu"
        case .planMode: "list.bullet.clipboard"
        case .hook: "link"
        case .review: "eye"
        case .answered: "checkmark.bubble"
        case .scheduledTask: "clock.arrow.circlepath"
        case .system: "info.circle"
        }
    }
}

private struct ChatDividerRow: View {
    @Environment(\.chatFonts) private var chatFonts
    let divider: ChatDivider
    var loadNewer: () -> Void = {}
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 10) {
                line
                if divider.kind == .skippedHistory {
                    Button(action: loadNewer) {
                        Text(title)
                            .font(chatFonts.caption2.monospaced().weight(.medium))
                            .foregroundStyle(ChatVisualStyle.cyanInk)
                            .fixedSize()
                    }
                } else {
                    HStack(spacing: 6) {
                        if divider.kind == .compaction {
                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .fill(ChatVisualStyle.violetBadgeFill)
                                .frame(width: 6, height: 6)
                                .accessibilityHidden(true)
                        }
                        Text(title)
                            .font(chatFonts.caption2.monospaced().weight(.medium))
                            .foregroundStyle(ChatVisualStyle.mutedInk)
                            .fixedSize()
                    }
                }
                line
            }
            if divider.kind == .compaction, let detail = divider.detail, !detail.isEmpty {
                Text(verbatim: detail)
                    .font(chatFonts.caption)
                    .foregroundStyle(ChatVisualStyle.dimInk)
                    .lineLimit(ChatDivider.previewLines)
                    .multilineTextAlignment(.center)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: [title, divider.accessibilityPreview].compactMap { $0 }.joined(separator: ", ")))
        .onAppear { if divider.kind == .skippedHistory { loadNewer() } }
    }

    private var line: some View {
        Rectangle()
            .fill(ChatVisualStyle.dividerLine)
            .frame(height: 1 / max(displayScale, 1))
            .frame(maxWidth: .infinity)
    }

    private var title: String {
        switch divider.kind {
        case .compaction: String(localized: "Context compacted")
        case .historyUnavailable: String(localized: "Earlier messages couldn't be read")
        case .skippedHistory: String(localized: "Load later messages")
        }
    }
}

private struct ChatOlderHistoryRow: View {
    @Environment(\.chatFonts) private var chatFonts
    let older: ChatOlderHistory
    let pull: ChatOlderPull.Phase
    let loadOlder: () -> Void

    var body: some View {
        switch older {
        case .available where pull == .requested, .loading:
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel("Loading earlier messages")
                .frame(maxWidth: .infinity, minHeight: 36)
        case .available:
            // Earlier history loads automatically when the user bounces off the top;
            // keep a 1 pt sentinel with no visible "Load Earlier Messages" link.
            Color.clear
                .frame(maxWidth: .infinity, minHeight: 1, maxHeight: 1)
                .accessibilityHidden(true)
        case .failed(let message):
            VStack(spacing: 6) {
                Text(message)
                    .font(chatFonts.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("Retry", action: loadOlder)
                    .font(chatFonts.footnote)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
        case .reachedStart:
            EmptyView()
        }
    }
}
