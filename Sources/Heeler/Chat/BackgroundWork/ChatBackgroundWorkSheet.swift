import CoreText
import SwiftUI
import UIKit

/// Everything Chat lists as Background Work, opened from the strip over
/// the Composer: running work, work no read vouches for, then what finished
/// since the user's latest message, each a group of rows. A Workflow opens
/// to the agents its journal lists, and a Command to its whole command.
/// Like the strip, it only shows; nothing here stops work.
struct ChatBackgroundWorkSheet: View {
    let chat: AgentChatStore
    let isHostConnected: Bool
    /// The presenting surface's: inside the sheet, the size class
    /// describes the sheet, not the screen.
    let sheetPresentation: ConsoleSheetPresentation

    /// Rows opened by the user, plus an initial Workflow `focus` when that
    /// Workflow already has agent rows to show.
    @State private var expandedCards: Set<String>
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.calendar) private var calendar

    init(
        chat: AgentChatStore, isHostConnected: Bool, focus: String?, sheetPresentation: ConsoleSheetPresentation
    ) {
        self.chat = chat
        self.isHostConnected = isHostConnected
        self.sheetPresentation = sheetPresentation
        if let focus,
            chat.backgroundWork.rows.first(where: { $0.item.id == focus })?.progress?.agents.isEmpty == false
        {
            _expandedCards = State(initialValue: [focus])
        } else {
            _expandedCards = State(initialValue: [])
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if presentation(at: .now).ticks {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        page(presentation(at: context.date))
                    }
                } else {
                    page(presentation(at: .now))
                }
            }
            .navigationTitle("Background Work")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .modifier(ConsoleStatusSheetPresentationModifier(presentation: sheetPresentation))
        .accessibilityIdentifier("chat.background-work.sheet")
        // A new message, or another conversation, leaves nothing to show.
        .onChange(of: chat.backgroundWork.rows.isEmpty) { _, isEmpty in
            if isEmpty { dismiss() }
        }
    }

    private func presentation(at now: Date) -> ChatBackgroundWorkPresentation {
        ChatBackgroundWorkPresentation(
            work: chat.backgroundWork, isHostConnected: isHostConnected, now: now, locale: locale,
            calendar: calendar)
    }

    private func page(_ presentation: ChatBackgroundWorkPresentation) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                section(String(localized: "Running"), rows: presentation.running)
                section(String(localized: "Not updating"), rows: presentation.notUpdating)
                section(
                    String(localized: "Finished"), rows: presentation.finished,
                    footer: String(localized: "Finished work leaves this list when you send your next message."))
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 20)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .consoleSheetPage()
    }

    @ViewBuilder
    private func section(
        _ title: String, rows: [ChatBackgroundWorkPresentation.Row], footer: String? = nil
    ) -> some View {
        if !rows.isEmpty {
            ChatSheetSection(title: "\(title) · \(rows.count)", footer: footer) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { @Sendable index, row in
                    MainActorContent {
                        card(for: row, isDivided: index > 0)
                    }
                }
            }
        }
    }

    private func card(for row: ChatBackgroundWorkPresentation.Row, isDivided: Bool) -> some View {
        let item = chat.backgroundWork.rows.first { $0.id == row.id }?.item
        let session = chat.droidSessionID
        return ChatBackgroundWorkActivityCard(row: row, expandedCards: $expandedCards, isDivided: isDivided,
            inspectDroid: item.flatMap { task in
                guard chat.program == .droid, isHostConnected, let session, task.allowsDroidTaskPanel, task.state == .running else { return nil }
                return { stop in await chat.inspectDroidTask(task, session: session, stop: stop) }
            })
    }
}

/// One piece of Background Work on the sheet: its state as a glyph, what
/// it is, and its kind and time on a line under that; then what it runs in
/// a terminal block, or a Workflow's progress and, once opened, its agents.
/// It shows a chevron and opens on a tap only when that reveals something:
/// a Workflow's agents, a command on several lines, or text cut short.
struct ChatBackgroundWorkActivityCard: View {
    let row: ChatBackgroundWorkPresentation.Row
    @Binding var expandedCards: Set<String>
    /// Whether another row of its group stands over it.
    var isDivided = false
    var inspectDroid: (@MainActor (Bool) async -> String)? = nil
    @State private var taskOutput: String?
    @State private var actingOnTask = false

    @State private var headlineIsTruncated = false
    @State private var terminalIsTruncated = false
    @ScaledMetric(relativeTo: .callout) private var glyphColumn: CGFloat = 18
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isExpandable: Bool {
        inspectDroid != nil || row.reportedOutput != nil || row.hasIntrinsicExpandableContent || headlineIsTruncated || terminalIsTruncated
    }

    private var isExpanded: Bool {
        isExpandable && expandedCards.contains(row.id)
    }

    private func run(_ action: @escaping @MainActor (Bool) async -> String, stop: Bool) {
        guard !actingOnTask else { return }
        actingOnTask = true
        Task {
            taskOutput = await action(stop)
            actingOnTask = false
        }
    }

    private func toggleExpand() {
        guard isExpandable else { return }
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
            if expandedCards.contains(row.id) {
                expandedCards.remove(row.id)
            } else {
                expandedCards.insert(row.id)
            }
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: ChatSheetStyle.glyphSpacing) {
            ChatBackgroundWorkGlyph(status: row.status, size: .large)
                .frame(width: glyphColumn)
            VStack(alignment: .leading, spacing: 0) {
                if isExpandable {
                    header
                        .contentShape(.rect)
                        .onTapGesture(perform: toggleExpand)
                } else {
                    header
                }
                if let preview = row.terminalPreview {
                    terminal(shown: isExpanded ? (row.fullTerminalText ?? preview) : preview, preview: preview)
                        .padding(.top, 8)
                }
                if isExpanded, let inspectDroid {
                    HStack {
                        Button("View Output") { run(inspectDroid, stop: false) }
                        Button("Stop Task", role: .destructive) { run(inspectDroid, stop: true) }
                    }
                    .buttonStyle(.bordered)
                    .disabled(actingOnTask)
                    .padding(.top, 8)
                }
                if isExpanded, let status = row.exitCode {
                    Text("Exit code \(status)")
                        .font(.caption.monospaced())
                }
                if isExpanded, let output = row.reportedOutput ?? taskOutput, !output.isEmpty {
                    Text(verbatim: output)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .padding(.top, 8)
                }
                if let fraction = row.fraction {
                    workflowProgress(fraction)
                }
                if isExpanded, !row.agents.isEmpty {
                    agents
                        .padding(.top, 6)
                }
                if let usage = row.usage {
                    Text(verbatim: usage)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.top, 2)
                }
            }
        }
        .padding(.horizontal, ChatSheetStyle.rowInset)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .chatRowDivider(isDivided, inset: ChatSheetStyle.rowInset + glyphColumn + ChatSheetStyle.glyphSpacing)
        .onChange(of: row.terminalPreview == nil) { _, isNil in
            if isNil { terminalIsTruncated = false }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel([row.accessibilityLabel, row.detail, row.usage].compactMap(\.self).joined(separator: ", "))
        .accessibilityIdentifier("chat.background-work.sheet.\(row.id)")
    }

    /// A Command with no summary of its own is named by its kind, so its
    /// command shows once, in the terminal block.
    private var headline: String {
        row.cardHeadline ?? row.kindBadge
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: headline)
                    .font(.callout)
                    .lineLimit(isExpanded ? nil : 3)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .modifier(
                        ChatTextTruncationProbe(
                            text: headline, font: .callout, textStyle: .callout, lineLimit: 3,
                            isTruncated: $headlineIsTruncated))
                if let meta {
                    Text(meta)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            if isExpandable {
                ChatSheetDisclosureChevron(isExpanded: isExpanded)
            }
        }
    }

    /// The kind, then what the glyph alone leaves open (that it failed or
    /// was stopped, or why it shows no time), then its time, the one part
    /// set in the terminal's face.
    private var meta: AttributedString? {
        var parts: [AttributedString] = []
        if row.cardHeadline != nil {
            parts.append(AttributedString(row.kindBadge))
        }
        switch row.status {
        case .failed:
            var word = AttributedString(row.status.badgeLabel)
            word.swiftUI.foregroundColor = ChatBackgroundWorkPalette.statusInk(.failed)
            parts.append(word)
        case .stopped:
            parts.append(AttributedString(row.status.badgeLabel))
        case .unconfirmed, .quiet:
            if let note = row.note { parts.append(AttributedString(note)) }
        case .running, .completed:
            break
        }
        if let time = row.time {
            var text = AttributedString(time)
            text.swiftUI.font = .system(.caption, design: .monospaced)
            if row.status == .running {
                text.swiftUI.foregroundColor = ChatBackgroundWorkPalette.statusInk(.running)
            }
            parts.append(text)
        }
        guard var line = parts.first else { return nil }
        for part in parts.dropFirst() {
            line += AttributedString(" · ")
            line += part
        }
        return line
    }

    @ViewBuilder
    private func terminal(shown text: String, preview: String) -> some View {
        let block = ChatTerminalBlock(cornerRadius: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                if row.kind == .command {
                    Text(verbatim: "$ ")
                        .foregroundStyle(ChatTerminalBlockStyle.prompt)
                        .accessibilityHidden(true)
                }
                Text(verbatim: Self.unprompted(text))
                    .lineLimit(isExpanded ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .modifier(
                        ChatTextTruncationProbe(
                            text: Self.unprompted(preview), font: .caption, textStyle: .caption1, isCode: true,
                            lineLimit: 2, isTruncated: $terminalIsTruncated))
            }
            .font(.system(.caption, design: .monospaced))
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }

        if !isExpandable || isExpanded {
            block.textSelection(.enabled)
        } else {
            block
                .contentShape(.rect)
                .onTapGesture(perform: toggleExpand)
        }
    }

    /// The command without the prompt its row carries: the block draws one.
    private static func unprompted(_ text: String) -> String {
        text.hasPrefix("$ ") ? String(text.dropFirst(2)) : text
    }

    @ViewBuilder
    private func workflowProgress(_ fraction: ChatBackgroundWorkPresentation.Fraction) -> some View {
        let progress = VStack(alignment: .leading, spacing: 4) {
            if !row.status.isFinished {
                ProgressView(
                    value: Double(min(fraction.done, fraction.total)),
                    total: Double(max(fraction.total, 1)))
                    .progressViewStyle(.linear)
                    .tint(ChatBackgroundWorkPalette.workflowTint)
                    .padding(.top, 8)
            }
            Text(
                verbatim: row.status.isFinished
                    ? String(localized: "\(fraction.done) of \(fraction.total) agents done")
                    : String(localized: "\(fraction.done) of \(fraction.total) agents done so far"))
                .font(row.status.isFinished ? .footnote : .caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }

        if isExpandable {
            progress
                .contentShape(.rect)
                .onTapGesture(perform: toggleExpand)
        } else {
            progress
        }
    }

    private var agents: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(row.agents) { @Sendable agent in
                MainActorContent {
                    ChatBackgroundWorkAgentRow(agent: agent)
                }
            }
        }
    }
}

/// One agent a Workflow ran, by the label its program gave it, and the
/// phase it ran in.
private struct ChatBackgroundWorkAgentRow: View {
    let agent: ChatBackgroundWorkPresentation.Agent

    @ScaledMetric(relativeTo: .caption) private var glyphColumn: CGFloat = 14

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            ChatBackgroundWorkGlyph(status: agent.status)
                .frame(width: glyphColumn)
            Text(verbatim: agent.label)
                .font(.caption.monospaced())
                .lineLimit(2)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let phase = agent.phase {
                Text(verbatim: phase)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(minHeight: 28)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(agent.accessibilityLabel)
    }
}

@MainActor
private enum ChatTextTruncationMeasurementCache {
    struct FontKey: Hashable {
        let textStyleRaw: String
        let contentSizeRaw: String
        let percent: Int
        let reading: ChatReadingStyle
        let chatFont: ChatFontOption
        let isCode: Bool
        let usesChatFonts: Bool
    }

    struct WidthKey: Hashable {
        let text: String
        let fontKey: FontKey
    }

    private static var fontCache: [FontKey: UIFont] = [:]
    private static var singleLineWidthCache: [WidthKey: CGFloat] = [:]

    static func resolveFont(
        textStyle: UIFont.TextStyle,
        dynamicTypeSize: DynamicTypeSize,
        chatFonts: ChatSemanticFonts,
        chatFont: ChatFontOption,
        isCode: Bool,
        usesChatFonts: Bool
    ) -> (font: UIFont, key: FontKey) {
        let contentSize = UIContentSizeCategory(dynamicTypeSize)
        let key = FontKey(
            textStyleRaw: textStyle.rawValue,
            contentSizeRaw: contentSize.rawValue,
            percent: usesChatFonts ? chatFonts.percent : 100,
            reading: usesChatFonts ? chatFonts.reading : .inherited,
            chatFont: usesChatFonts ? chatFont : .system,
            isCode: isCode,
            usesChatFonts: usesChatFonts)
        if let hit = fontCache[key] {
            return (hit, key)
        }
        if fontCache.count >= 32 {
            fontCache.removeAll(keepingCapacity: true)
        }
        let traits = UITraitCollection(preferredContentSizeCategory: contentSize)
        let built: UIFont
        if usesChatFonts, case .terminal = chatFonts.reading {
            built = chatFonts.reading.uiFont(for: textStyle, traits: traits, percent: chatFonts.percent)
        } else {
            let preferred = UIFont.preferredFont(forTextStyle: textStyle, compatibleWith: traits)
            let pointSize = usesChatFonts ? preferred.pointSize * CGFloat(chatFonts.percent) / 100 : preferred.pointSize
            let design: UIFontDescriptor.SystemDesign
            if isCode {
                design = .monospaced
            } else if usesChatFonts {
                switch chatFont {
                case .system: design = .default
                case .rounded: design = .rounded
                case .serif: design = .serif
                case .monospaced: design = .monospaced
                }
            } else {
                design = .default
            }
            let descriptor = preferred.fontDescriptor.withDesign(design) ?? preferred.fontDescriptor
            built = UIFont(descriptor: descriptor, size: pointSize)
        }
        fontCache[key] = built
        return (built, key)
    }

    static func singleLineWidth(of text: String, font: UIFont, fontKey: FontKey) -> CGFloat {
        if text.utf8.count <= 512 {
            let key = WidthKey(text: text, fontKey: fontKey)
            if let hit = singleLineWidthCache[key] {
                return hit
            }
            let measured = (text as NSString).size(withAttributes: [.font: font]).width
            if singleLineWidthCache.count >= 512 {
                singleLineWidthCache.removeAll(keepingCapacity: true)
            }
            singleLineWidthCache[key] = measured
            return measured
        }
        return (text as NSString).size(withAttributes: [.font: font]).width
    }

    static func isTruncated(
        text: String,
        probeWidth: CGFloat,
        lineLimit: Int,
        font: UIFont,
        fontKey: FontKey
    ) -> Bool {
        guard !text.isEmpty, lineLimit > 0 else { return false }
        let hasNewline = text.contains("\n")
        if lineLimit == 1 {
            if hasNewline { return true }
            return singleLineWidth(of: text, font: font, fontKey: fontKey) > probeWidth
        }
        if !hasNewline, singleLineWidth(of: text, font: font, fontKey: fontKey) <= probeWidth {
            return false
        }
        let attr = NSAttributedString(string: text, attributes: [.font: font])
        let framesetter = CTFramesetterCreateWithAttributedString(attr)
        let path = CGPath(rect: CGRect(x: 0, y: 0, width: probeWidth, height: 100_000), transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
        let visibleRange = CTFrameGetVisibleStringRange(frame)
        let lines = CTFrameGetLines(frame) as NSArray
        let lineCount = lines.count + (text.hasSuffix("\n") ? 1 : 0)
        return lineCount > lineLimit || visibleRange.length < attr.length
    }
}

/// Measures whether `text` truncates at `lineLimit` inside the modified view's
/// resolved width, keeping the answer stable even while the visible text is
/// expanded (`lineLimit(nil)`).
struct ChatTextTruncationProbe: ViewModifier {
    let text: String
    let font: Font
    var textStyle: UIFont.TextStyle? = nil
    var isCode = false
    var usesChatFonts = false
    let lineLimit: Int
    /// Extra width an inline trailing chevron took once truncation became true,
    /// added back to the probe width so showing the chevron cannot oscillate.
    var trailingAllowance: CGFloat = 0
    @Binding var isTruncated: Bool

    @State private var measuredWidth: CGFloat = 0
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.chatFonts) private var chatFonts
    @Environment(\.chatFont) private var chatFont

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                measuredWidth = width
                recompute(width: width)
            }
            .onChange(of: text) { _, _ in
                if measuredWidth > 0 {
                    recompute(width: measuredWidth)
                } else if isTruncated {
                    isTruncated = false
                }
            }
            .onChange(of: dynamicTypeSize) { _, _ in
                recompute(width: measuredWidth)
            }
            .onChange(of: chatFonts.percent) { _, _ in
                if usesChatFonts { recompute(width: measuredWidth) }
            }
            .onChange(of: chatFonts.reading) { _, _ in
                if usesChatFonts { recompute(width: measuredWidth) }
            }
            .onChange(of: chatFont) { _, _ in
                if usesChatFonts { recompute(width: measuredWidth) }
            }
    }

    private func resolvedTextStyle() -> UIFont.TextStyle {
        if let textStyle { return textStyle }
        if font == .subheadline || font == chatFonts.subheadline { return .subheadline }
        if font == .callout || font == chatFonts.callout { return .callout }
        if font == .caption || font == chatFonts.caption { return .caption1 }
        if font == .caption2 || font == chatFonts.caption2 { return .caption2 }
        if font == .footnote || font == chatFonts.footnote { return .footnote }
        if font == .headline || font == chatFonts.headline { return .headline }
        return .body
    }

    private func recompute(width: CGFloat) {
        guard width > 0 else { return }
        let probeWidth = max(1, width + trailingAllowance + 1)
        let (uiFont, fontKey) = ChatTextTruncationMeasurementCache.resolveFont(
            textStyle: resolvedTextStyle(),
            dynamicTypeSize: dynamicTypeSize,
            chatFonts: chatFonts,
            chatFont: chatFont,
            isCode: isCode,
            usesChatFonts: usesChatFonts)
        let truncated = ChatTextTruncationMeasurementCache.isTruncated(
            text: text,
            probeWidth: probeWidth,
            lineLimit: lineLimit,
            font: uiFont,
            fontKey: fontKey)
        if isTruncated != truncated {
            isTruncated = truncated
        }
    }
}
