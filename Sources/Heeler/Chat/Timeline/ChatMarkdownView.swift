import SwiftUI
import UIKit

/// Strictly bounded LRU cache of rendered Markdown / code `AttributedString`s on
/// `@MainActor`, avoiding repeated run-walking and inline-code wrapping across
/// UIKit cell measurement and configuration while staying capped and purging on
/// memory pressure or chat disappear.
@MainActor
final class ChatMarkdownRenderCache {
    static let shared = ChatMarkdownRenderCache()
    static let defaultMaximumEntries = 1_000
    static let maximumCachedCharacters = 48 * 1_024

    enum Mode: Hashable {
        case text(inlineCode: Font?, tint: Color, opensImages: Bool, enablesFileLinks: Bool)
        case code(language: String?, opensImages: Bool, enablesFileLinks: Bool)
    }

    struct Key: Hashable {
        let source: AttributedString
        let font: Font
        let mode: Mode
    }

    private struct Node {
        var value: AttributedString
        var prev: Key?
        var next: Key?
    }

    private var entries: [Key: Node] = [:]
    private var head: Key?
    private var tail: Key?
    private let maximumEntries: Int

    init(maximumEntries: Int = ChatMarkdownRenderCache.defaultMaximumEntries, observesMemoryWarning: Bool = true) {
        self.maximumEntries = max(1, maximumEntries)
        if observesMemoryWarning {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleMemoryWarningNotification),
                name: UIApplication.didReceiveMemoryWarningNotification,
                object: nil)
        }
    }

    var count: Int { entries.count }

    func removeAll() {
        entries.removeAll()
        head = nil
        tail = nil
    }

    @objc private func handleMemoryWarningNotification() {
        removeAll()
    }

    func renderedText(
        _ content: AttributedString,
        in font: Font,
        opensImages: Bool,
        enablesFileLinks: Bool = false,
        inlineCode: Font? = nil,
        tint: Color = Color(uiColor: .link)
    ) -> AttributedString {
        guard content.characters.count <= Self.maximumCachedCharacters else {
            return computeText(
                content, in: font, opensImages: opensImages,
                enablesFileLinks: enablesFileLinks, inlineCode: inlineCode, tint: tint)
        }
        let key = Key(
            source: content,
            font: font,
            mode: .text(
                inlineCode: inlineCode,
                tint: tint,
                opensImages: opensImages,
                enablesFileLinks: enablesFileLinks))
        if let hit = touchAndRead(key) { return hit }
        let rendered = computeText(
            content, in: font, opensImages: opensImages,
            enablesFileLinks: enablesFileLinks, inlineCode: inlineCode, tint: tint)
        insert(rendered, for: key)
        return rendered
    }

    func renderedCode(
        _ content: AttributedString,
        language: String? = nil,
        opensImages: Bool,
        enablesFileLinks: Bool
    ) -> AttributedString {
        let normalizedLanguage = ChatCodeSyntaxHighlighter.canonicalLanguage(language)
        guard normalizedLanguage != nil || opensImages || enablesFileLinks else { return content }
        guard content.characters.count <= Self.maximumCachedCharacters else {
            return computeCode(
                content, language: normalizedLanguage,
                opensImages: opensImages, enablesFileLinks: enablesFileLinks)
        }
        let key = Key(
            source: content,
            font: .body,
            mode: .code(language: normalizedLanguage, opensImages: opensImages, enablesFileLinks: enablesFileLinks))
        if let hit = touchAndRead(key) { return hit }
        let rendered = computeCode(
            content, language: normalizedLanguage,
            opensImages: opensImages, enablesFileLinks: enablesFileLinks)
        insert(rendered, for: key)
        return rendered
    }

    private func computeCode(
        _ content: AttributedString,
        language: String?,
        opensImages: Bool,
        enablesFileLinks: Bool
    ) -> AttributedString {
        let highlighted = ChatCodeSyntaxHighlighter.highlight(content, language: language)
        let withFiles = enablesFileLinks ? ChatFileLink.enabling(in: highlighted, enabled: true) : highlighted
        return ChatMarkdownView.codeText(withFiles, opensImages: opensImages)
    }

    private func computeText(
        _ content: AttributedString,
        in font: Font,
        opensImages: Bool,
        enablesFileLinks: Bool,
        inlineCode: Font?,
        tint: Color
    ) -> AttributedString {
        let base = enablesFileLinks ? ChatFileLink.enabling(in: content, enabled: true) : content
        if let inlineCode {
            return ChatMarkdownView.readingText(
                base, font: font, code: inlineCode, tint: tint, opensImages: opensImages)
        }
        return ChatMarkdownView.styled(base, in: font, opensImages: opensImages)
    }

    private func touchAndRead(_ key: Key) -> AttributedString? {
        guard let node = entries[key] else { return nil }
        moveToFront(key)
        return node.value
    }

    private func insert(_ value: AttributedString, for key: Key) {
        if entries[key] != nil {
            entries[key]?.value = value
            moveToFront(key)
            return
        }
        let node = Node(value: value, prev: nil, next: head)
        if let currentHead = head {
            entries[currentHead]?.prev = key
        } else {
            tail = key
        }
        head = key
        entries[key] = node
        while entries.count > maximumEntries, let evicted = tail {
            removeNode(evicted)
        }
    }

    private func moveToFront(_ key: Key) {
        guard head != key, let node = entries[key] else { return }
        if let prev = node.prev {
            entries[prev]?.next = node.next
        }
        if let next = node.next {
            entries[next]?.prev = node.prev
        } else {
            tail = node.prev
        }
        entries[key]?.prev = nil
        entries[key]?.next = head
        if let currentHead = head {
            entries[currentHead]?.prev = key
        }
        head = key
        if tail == nil { tail = key }
    }

    private func removeNode(_ key: Key) {
        guard let node = entries.removeValue(forKey: key) else { return }
        if let prev = node.prev {
            entries[prev]?.next = node.next
        } else {
            head = node.next
        }
        if let next = node.next {
            entries[next]?.prev = node.prev
        } else {
            tail = node.prev
        }
    }
}

/// An assistant message's Markdown, one block at a time: paragraphs and
/// headings as text, list items after their markers, quotes with a bar,
/// code in a monospaced box and tables in aligned, wrapping columns.
/// Only tables too wide for the available space scroll horizontally.
///
/// Blocks sit on the next line or a blank line apart wherever Claude Code's
/// terminal puts them. A blank line before a heading is wider and one after
/// it narrower, so a heading stays with the text it introduces.
struct ChatMarkdownView: View {
    let blocks: [ChatMarkdownBlock]
    /// Text that reads as the process rather than the answer, in the
    /// secondary color as quotes are.
    var isMuted = false
    /// Smaller, quieter scale used for expanded reasoning inside a guide rail.
    var usesFootnoteScale = false
    @ScaledMetric(relativeTo: .body) private var nextLineGap: CGFloat = 4
    @ScaledMetric(relativeTo: .body) private var blankLineGap: CGFloat = 16
    @ScaledMetric(relativeTo: .body) private var aboveHeadingGap: CGFloat = 24
    @ScaledMetric(relativeTo: .body) private var belowHeadingGap: CGFloat = 12
    @Environment(\.chatReadingStyle) private var reading
    @Environment(\.chatImageOpener) private var imageOpener

    var body: some View {
        let _ = PerfTrace.count("ChatMarkdownView.body")
        let _ = PerfTrace.count("ChatMarkdownView.blocks", blocks.count)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(blocks.indices, id: \.self) { @Sendable index in
                MainActorContent {
                    ChatMarkdownBlockView(
                        block: blocks[index], isMuted: isMuted, usesFootnoteScale: usesFootnoteScale)
                        .padding(.top, gap(before: index))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .chatMessageLinks(opener: imageOpener)
    }

    private func gap(before index: Int) -> CGFloat {
        guard index > 0 else { return 0 }
        let factor: CGFloat = (usesFootnoteScale || reading != .inherited) ? 0.55 : 1
        let block = blocks[index]
        guard block.blankLineBefore else { return factor * nextLineGap }
        if case .heading = blocks[index - 1].kind {
            return factor * belowHeadingGap
        }
        if case .heading = block.kind {
            return factor * aboveHeadingGap
        }
        return factor * blankLineGap
    }

    /// The content with its strong emphasis bold in `font`.
    ///
    /// `Text` draws the strong intent with `Font.bold()`, which gives a text
    /// style only semibold: Chinese strokes gain about a third of a point,
    /// and with Bold Text on, strong text looks the same as the rest. A run
    /// font of an explicit bold weight draws real bold, which the intent
    /// would override, so the intent goes. Emphasis, code and strikethrough
    /// stay intents.
    nonisolated static func boldingStrongEmphasis(_ content: AttributedString, in font: Font) -> AttributedString {
        guard content.runs.contains(where: { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }) else {
            return content
        }
        var result = AttributedString()
        for run in content.runs {
            var piece = AttributedString(content[run.range])
            if var intent = run.inlinePresentationIntent, intent.contains(.stronglyEmphasized) {
                intent.remove(.stronglyEmphasized)
                piece.inlinePresentationIntent = intent.isEmpty ? nil : intent
                piece.font = font.weight(.bold)
            }
            result.append(piece)
        }
        return result
    }

    /// The content with its inline code on a tinted background.
    ///
    /// The monospaced design has no CJK glyphs, so code in Chinese would
    /// read as body text. The tint marks it in every script. Code that
    /// opens an image is a link instead (see `styled`).
    nonisolated static func tintingCode(_ content: AttributedString, opensImages: Bool = false) -> AttributedString {
        var result = content
        for run in content.runs where run.inlinePresentationIntent?.contains(.code) == true {
            if opensImages, run[ChatImageLink.PathAttribute.self] != nil { continue }
            result[run.range].backgroundColor = Color(uiColor: .tertiarySystemFill)
        }
        return result
    }

    /// Every level is bold, as Claude Code's terminal draws them, and the
    /// top two are larger than the text.
    nonisolated static func headingFont(_ level: Int, fonts: ChatSemanticFonts? = nil) -> Font {
        switch level {
        case 1: (fonts?.title2 ?? .title2).weight(.bold)
        case 2: (fonts?.title3 ?? .title3).weight(.bold)
        default: (fonts?.body ?? .body).weight(.bold)
        }
    }

    /// The content as a text block draws it in `font`.
    ///
    /// Chat's font sets a design on the whole conversation, which outranks
    /// the code intent's monospaced one; a run font outranks the design, so
    /// code keeps its face in every Chat font. Where Chat can open images,
    /// a path to one is a link in the tint color (`ChatImageLink`).
    nonisolated static func styled(_ content: AttributedString, in font: Font, opensImages: Bool = false)
        -> AttributedString
    {
        let needsTransform = content.runs.contains { run in
            if let intent = run.inlinePresentationIntent,
                intent.contains(.stronglyEmphasized) || intent.contains(.code)
            {
                return true
            }
            return opensImages && run[ChatImageLink.PathAttribute.self] != nil
        }
        guard needsTransform else { return content }
        var result = tintingCode(boldingStrongEmphasis(content, in: font), opensImages: opensImages)
        for run in result.runs {
            if run.inlinePresentationIntent?.contains(.code) == true {
                let runFont = run[AttributeScopes.SwiftUIAttributes.FontAttribute.self] ?? font
                result[run.range].font = runFont.monospaced()
            }
            if opensImages, let path = run[ChatImageLink.PathAttribute.self] {
                result[run.range].link = ChatImageLink.url(
                    for: path, title: run[ChatImageLink.TitleAttribute.self])
            }
        }
        return result
    }

    /// Break controls live only in the drawn string; row copying and selection use
    /// the original message, and link actions use their original destinations.
    nonisolated static func wrappingInlineCode(_ token: String) -> String {
        let long = token.count >= 24
        var displayed = ""
        displayed.reserveCapacity(token.utf8.count)
        var previous: Character?
        for character in token {
            if let previous {
                if long && "/_.-".contains(previous) {
                    displayed.append("\u{200B}")
                } else if !previous.isASCII || !character.isASCII ||
                            (!previous.isLetter && !previous.isNumber) || (!character.isLetter && !character.isNumber) {
                    displayed.append("\u{2060}")
                }
            }
            displayed.append(character == " " ? "\u{00A0}" : character)
            previous = character
        }
        return displayed
    }

    nonisolated static func readingText(_ content: AttributedString, font: Font, code: Font, tint: Color,
                                        opensImages: Bool) -> AttributedString {
        guard content.runs.contains(where: { $0.inlinePresentationIntent?.contains(.code) == true }) else {
            return styled(content, in: font, opensImages: opensImages)
        }
        var result = AttributedString()
        for run in content.runs {
            var intent = run.inlinePresentationIntent ?? []
            let isCode = intent.contains(.code)
            let isStrong = intent.contains(.stronglyEmphasized)
            var piece = AttributedString(content[run.range])
            if isCode {
                piece = AttributedString(wrappingInlineCode(String(piece.characters)), attributes: run.attributes)
                piece.font = isStrong ? code.weight(.bold) : code
                intent.remove(.code)
            } else if isStrong {
                piece.font = font.weight(.bold)
            }
            intent.remove(.stronglyEmphasized)
            piece.inlinePresentationIntent = intent.isEmpty ? nil : intent
            if opensImages, let path = run[ChatImageLink.PathAttribute.self] {
                piece.link = ChatImageLink.url(for: path, title: run[ChatImageLink.TitleAttribute.self])
            }
            if isCode && piece.link == nil { piece.foregroundColor = tint }
            result.append(piece)
        }
        return result
    }

    /// A code block's content as its box draws it: as written, and where
    /// Chat can open images, each line that is a path to one a link in the
    /// tint color. The line keeps the block's face and gets no photo
    /// symbol, so the block's lines stay aligned.
    nonisolated static func codeText(_ content: AttributedString, opensImages: Bool) -> AttributedString {
        guard opensImages else { return content }
        var result = content
        for run in content.runs {
            if let path = run[ChatImageLink.PathAttribute.self] {
                result[run.range].link = ChatImageLink.url(
                    for: path, title: run[ChatImageLink.TitleAttribute.self])
            }
        }
        return result
    }

    /// The content as a text block draws it in `font`: `styled`, with a
    /// photo symbol before each path that opens an image, so the link reads
    /// as a picture rather than as code or a web page.
    static func text(_ content: AttributedString, in font: Font, opensImages: Bool, inlineCode: Font? = nil,
                     tint: Color = Color(uiColor: .link), enablesFileLinks: Bool = false) -> Text {
        let span = PerfTrace.begin("chat.markdown.text")
        defer { PerfTrace.end(span) }
        let styled = ChatMarkdownRenderCache.shared.renderedText(
            content, in: font, opensImages: opensImages, enablesFileLinks: enablesFileLinks,
            inlineCode: inlineCode, tint: tint)
        guard opensImages, styled.runs.contains(where: { $0[ChatImageLink.PathAttribute.self] != nil }) else {
            return Text(styled)
        }
        var pieces: [Text] = []
        var chunk = AttributedString()
        var previousPath: String?
        for run in styled.runs {
            let path = run[ChatImageLink.PathAttribute.self]
            if let path, path != previousPath {
                if !chunk.characters.isEmpty { pieces.append(Text(chunk)) }
                chunk = AttributedString()
                // A no-break space keeps the symbol on its path's line.
                let symbol = ChatImageLink.mediaKind(for: path) == .video ? "film" : "photo"
                pieces.append(Text("\(Image(systemName: symbol))\u{00A0}").foregroundStyle(.tint))
            }
            previousPath = path
            chunk.append(styled[run.range])
        }
        if !chunk.characters.isEmpty { pieces.append(Text(chunk)) }
        return pieces.reduce(Text(verbatim: "")) { Text("\($0)\($1)") }
    }
}

/// Opens an image file a message names, by its path as written
/// (`ChatImageLink`). Rows that can open images put one in the environment.
struct ChatImageOpener {
    let open: @MainActor (String, String?) -> Void

    init(open: @escaping @MainActor (String, String?) -> Void) {
        self.open = open
    }

    init(open: @escaping @MainActor (String) -> Void) {
        self.open = { path, _ in open(path) }
    }
}

/// Opens a web link that names the Host's loopback interface, where the
/// browser would look on this device. False leaves the link to the browser.
/// Rows that can show a port preview put one in the environment.
struct ChatHostLinkOpener {
    let open: @MainActor (URL) -> Bool
}

extension EnvironmentValues {
    @Entry var chatImageOpener: ChatImageOpener? = nil
    @Entry var chatFileOpener: (@MainActor (String, String?) -> Void)? = nil
    @Entry var chatHostLinkOpener: ChatHostLinkOpener? = nil
    /// Whether VoiceOver reads the Markdown within one element, as a Chat
    /// message (`accessibilityElement(children: .combine)`). That element
    /// leaves out what a scroll view holds.
    @Entry var chatMarkdownReadsAsOne = false
}

extension View {
    /// What links in message text do: web links that pass `ChatLinkPolicy`
    /// open in the browser, or in a port preview when they name the Host's
    /// own loopback interface, and image paths in Chat's preview; nothing
    /// else the model wrote acts on the phone.
    func chatMessageLinks(opener: ChatImageOpener?) -> some View {
        modifier(ChatMessageLinks(imageOpener: opener))
    }
}

private struct ChatMessageLinks: ViewModifier {
    let imageOpener: ChatImageOpener?
    @Environment(\.chatFileOpener) private var fileOpener
    @Environment(\.chatHostLinkOpener) private var hostLinkOpener

    func body(content: Content) -> some View {
        content.environment(\.openURL, OpenURLAction { url in
            if url.scheme == "heeler-chat-file", let fileOpener,
                let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "path" })?.value {
                fileOpener(path, nil)
                return .handled
            }
            if let reference = ChatImageLink.opening(url) {
                imageOpener?.open(reference.path, reference.title)
                return imageOpener == nil ? .discarded : .handled
            }
            guard ChatLinkPolicy.allows(url) else { return .discarded }
            if let hostLinkOpener, hostLinkOpener.open(url) { return .handled }
            return .systemAction
        })
    }
}

private struct ChatMarkdownBlockView: View {
    @Environment(\.agentDisplayDensity) private var density
    @Environment(\.chatFonts) private var chatFonts
    @Environment(\.chatFileOpener) private var fileOpener
    @Environment(\.themeColors) private var themeColors
    @Environment(\.displayScale) private var displayScale
    let block: ChatMarkdownBlock
    let isMuted: Bool
    var usesFootnoteScale = false
    @ScaledMetric(relativeTo: .body) private var standardIndent: CGFloat = 18
    private var indent: CGFloat { chatFonts.reading == .inherited ? standardIndent : standardIndent * 2 / 3 }
    @Environment(\.chatImageOpener) private var imageOpener

    private var bodyFont: Font {
        usesFootnoteScale ? chatFonts.footnote : chatFonts.body
    }

    private func blockHeadingFont(_ level: Int) -> Font {
        if usesFootnoteScale {
            return (level <= 2 ? chatFonts.subheadline : chatFonts.footnote).weight(.bold)
        }
        return ChatMarkdownView.headingFont(level, fonts: chatFonts)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            ForEach(0..<block.quoteDepth, id: \.self) { @Sendable _ in
                MainActorContent {
                    Capsule()
                        .fill(Color(uiColor: .tertiaryLabel))
                        .frame(width: 3)
                }
            }
            content
                .foregroundStyle(block.quoteDepth > 0 || isMuted ? .secondary : .primary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, leadingIndent)
    }

    /// A list item's marker sits one level out from its text; a paragraph
    /// continuing an item lines up with that text.
    private var leadingIndent: CGFloat {
        guard block.listDepth > 0 else { return 0 }
        if case .listItem = block.kind {
            return CGFloat(block.listDepth - 1) * indent
        }
        return CGFloat(block.listDepth) * indent
    }

    @ViewBuilder
    private var content: some View {
        switch block.kind {
        case .paragraph:
            styledText(in: bodyFont)
        case .heading(let level):
            styledText(in: blockHeadingFont(level))
                .accessibilityAddTraits(.isHeader)
        case .listItem(let marker):
            HStack(alignment: .firstTextBaseline, spacing: chatFonts.reading == .inherited ? 6 : 3) {
                markerView(marker)
                styledText(in: bodyFont)
            }
        case .code(let language):
            ChatMarkdownCodeBlockView(
                block: block,
                language: language,
                opensImages: imageOpener != nil && block.hasImageLinks,
                enablesFileLinks: fileOpener != nil && block.hasFileLinks)
        case .table:
            if let table = block.table {
                ChatMarkdownTableView(table: table)
            } else {
                Text(verbatim: block.text).font(bodyFont)
            }
        case .thematicBreak:
            Rectangle()
                .fill(Color(uiColor: .separator))
                .frame(height: 1 / max(displayScale, 1))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
        case .html:
            Text(verbatim: block.text)
                .font(bodyFont)
        }
    }

    /// A bullet or number, or a task's box as a symbol, read-only, sized and
    /// set on the baseline like a bullet. The box's label goes on the view:
    /// on the `Text` it was lost where the marker is its own element, as in
    /// a GitHub description.
    @ViewBuilder
    private func markerView(_ marker: String) -> some View {
        let box: (symbol: String, label: Text)? = switch marker {
        case ChatMarkdownBlock.openTask:
            ("square", Text("Unchecked", comment: "VoiceOver: a task in a message's or description's checklist that is not done."))
        case ChatMarkdownBlock.doneTask:
            ("checkmark.square", Text("Checked", comment: "VoiceOver: a task in a message's or description's checklist that is done."))
        default:
            nil
        }
        let view = (box.map { Text(Image(systemName: $0.symbol)).font(chatFonts.subheadline) } ?? Text(marker))
            .font(bodyFont.monospacedDigit())
            .foregroundStyle(.secondary)
            .frame(minWidth: indent - 6, alignment: .trailing)
        if let box {
            view.accessibilityLabel(box.label)
        } else {
            view
        }
    }

    @ViewBuilder
    private func styledText(in font: Font) -> some View {
        let opensImages = imageOpener != nil && block.hasImageLinks
        let enablesFileLinks = fileOpener != nil && block.hasFileLinks
        if chatFonts.reading != .inherited || chatFonts.percent != 100 || opensImages {
            ChatMarkdownView.text(
                block.content, in: font, opensImages: opensImages,
                inlineCode: chatFonts.reading == .inherited ? nil : chatFonts.inlineCode,
                tint: themeColors.inlineCode, enablesFileLinks: enablesFileLinks)
                .font(font)
        } else {
            Text(ChatMarkdownRenderCache.shared.renderedText(
                block.content, in: font, opensImages: false, enablesFileLinks: enablesFileLinks))
                .font(font)
        }
    }
}

struct ChatMarkdownCodeBlockView: View {
    @Environment(\.agentDisplayDensity) private var density
    @Environment(\.chatFonts) private var chatFonts
    @Environment(\.themeColors) private var themeColors
    @Environment(\.displayScale) private var displayScale
    @Environment(\.chatMarkdownReadsAsOne) private var readsAsOne
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    let block: ChatMarkdownBlock
    let language: String?
    let opensImages: Bool
    let enablesFileLinks: Bool

    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?

    private var hairline: CGFloat { 1 / max(displayScale, 1) }

    private var renderedCode: AttributedString {
        ChatMarkdownRenderCache.shared.renderedCode(
            block.content,
            language: language,
            opensImages: opensImages,
            enablesFileLinks: enablesFileLinks)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            header
            Rectangle()
                .fill(Color(uiColor: .separator))
                .frame(height: hairline)
                .accessibilityHidden(true)
            codeBody
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(themeColors.raised, in: shape)
        .clipShape(shape)
        .overlay(
            shape
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                .allowsHitTesting(false))
        .onDisappear {
            resetTask?.cancel()
            resetTask = nil
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            if let label = language?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
                Text(label)
                    .font(chatFonts.caption2.monospaced().weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Button(action: copyCode) {
                HStack(spacing: 4) {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11, weight: .semibold))
                    Text(copied ? String(localized: "Copied") : String(localized: "Copy"))
                        .font(chatFonts.caption2.weight(.medium))
                }
                .foregroundStyle(copied ? Color.green : Color.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.primary.opacity(0.06), in: Capsule())
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(copied ? String(localized: "Copied code") : String(localized: "Copy code"))
            .accessibilityIdentifier("chat.code-block.copy")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.primary.opacity(0.035))
    }

    @ViewBuilder
    private var codeBody: some View {
        let codeText = Text(renderedCode)
            .font(chatFonts.footnote.monospaced())
            .foregroundStyle(.primary)
        if readsAsOne, voiceOverEnabled || UIAccessibility.isVoiceOverRunning {
            codeText
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, density.codeInset)
                .padding(.vertical, max(6, density.codeInset - 1))
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                codeText
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, density.codeInset)
                    .padding(.vertical, max(6, density.codeInset - 1))
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        }
    }

    private func copyCode() {
        UIPasteboard.general.string = block.text
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        copied = true
        resetTask?.cancel()
        resetTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1_600))
            guard !Task.isCancelled else { return }
            copied = false
        }
    }
}

/// Lightweight, single-pass syntax highlighter for Chat fenced code blocks.
/// Keeps tokenization bounded and uses adaptive light/dark editorial tints so
/// code stays legible without neon clash.
enum ChatCodeSyntaxHighlighter {
    static let maximumCharacters = 12 * 1_024

    enum Family: String, Sendable, Equatable {
        case swift
        case python
        case javascript
        case rust
        case go
        case zig
        case cLike
        case shell
        case json
        case yaml
        case sql
        case diff
        case nix
    }

    enum TokenKind: Sendable, Equatable {
        case keyword
        case typeName
        case string
        case comment
        case number
        case attribute
        case diffAdded
        case diffRemoved
    }

    nonisolated static func canonicalLanguage(_ raw: String?) -> String? {
        family(for: raw)?.rawValue
    }

    nonisolated static func family(for raw: String?) -> Family? {
        guard let raw else { return nil }
        let tag = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch tag {
        case "swift": return .swift
        case "python", "py", "py3": return .python
        case "js", "jsx", "javascript", "ts", "tsx", "typescript", "mjs", "cjs": return .javascript
        case "rust", "rs": return .rust
        case "go", "golang": return .go
        case "zig": return .zig
        case "c", "h", "cpp", "c++", "cc", "cxx", "hpp", "objc", "obj-c", "m", "mm", "metal", "java", "kt", "kotlin", "cs", "csharp":
            return .cLike
        case "sh", "bash", "zsh", "shell", "fish", "console": return .shell
        case "json", "jsonc", "jsonl": return .json
        case "yaml", "yml", "toml": return .yaml
        case "sql", "sqlite", "postgres", "postgresql": return .sql
        case "diff", "patch": return .diff
        case "nix": return .nix
        default: return nil
        }
    }

    nonisolated static func color(for kind: TokenKind) -> Color {
        switch kind {
        case .keyword:
            Color(uiColor: UIColor { traits in
                traits.userInterfaceStyle == .dark
                    ? UIColor(red: 0.78, green: 0.58, blue: 0.94, alpha: 1)
                    : UIColor(red: 0.56, green: 0.16, blue: 0.65, alpha: 1)
            })
        case .typeName:
            Color(uiColor: UIColor { traits in
                traits.userInterfaceStyle == .dark
                    ? UIColor(red: 0.45, green: 0.78, blue: 0.88, alpha: 1)
                    : UIColor(red: 0.08, green: 0.43, blue: 0.57, alpha: 1)
            })
        case .string:
            Color(uiColor: UIColor { traits in
                traits.userInterfaceStyle == .dark
                    ? UIColor(red: 0.90, green: 0.71, blue: 0.47, alpha: 1)
                    : UIColor(red: 0.67, green: 0.25, blue: 0.08, alpha: 1)
            })
        case .comment:
            Color(uiColor: .secondaryLabel)
        case .number:
            Color(uiColor: UIColor { traits in
                traits.userInterfaceStyle == .dark
                    ? UIColor(red: 0.84, green: 0.76, blue: 0.48, alpha: 1)
                    : UIColor(red: 0.11, green: 0.36, blue: 0.74, alpha: 1)
            })
        case .attribute:
            Color(uiColor: UIColor { traits in
                traits.userInterfaceStyle == .dark
                    ? UIColor(red: 0.86, green: 0.62, blue: 0.52, alpha: 1)
                    : UIColor(red: 0.58, green: 0.27, blue: 0.16, alpha: 1)
            })
        case .diffAdded:
            Color(uiColor: .systemGreen)
        case .diffRemoved:
            Color(uiColor: .systemRed)
        }
    }

    nonisolated static func highlight(_ content: AttributedString, language: String?) -> AttributedString {
        guard let family = family(for: language) else { return content }
        let source = String(content.characters)
        guard !source.isEmpty, source.count <= maximumCharacters else { return content }
        let spans = tokenize(source, family: family)
        guard !spans.isEmpty else { return content }

        var result = content
        let utf16Start = source.utf16.startIndex
        for span in spans {
            let loUTF16 = source.utf16.index(utf16Start, offsetBy: span.lowerUTF16)
            let hiUTF16 = source.utf16.index(utf16Start, offsetBy: span.upperUTF16)
            guard let loStr = loUTF16.samePosition(in: source),
                  let hiStr = hiUTF16.samePosition(in: source),
                  let loAttr = AttributedString.Index(loStr, within: result),
                  let hiAttr = AttributedString.Index(hiStr, within: result),
                  loAttr < hiAttr
            else { continue }
            let overlapsLink = result[loAttr..<hiAttr].runs.contains { run in
                run.link != nil
                    || run[ChatImageLink.PathAttribute.self] != nil
                    || run[ChatFileLink.self] != nil
            }
            guard !overlapsLink else { continue }
            result[loAttr..<hiAttr].foregroundColor = color(for: span.kind)
        }
        return result
    }

    struct Span: Sendable, Equatable {
        let lowerUTF16: Int
        let upperUTF16: Int
        let kind: TokenKind
    }

    nonisolated static func tokenize(_ source: String, family: Family) -> [Span] {
        if family == .diff {
            return tokenizeDiff(source)
        }
        let units = Array(source.utf16)
        let n = units.count
        var spans: [Span] = []
        let keywords = Self.keywords(for: family)
        let hashComments = family == .python || family == .shell || family == .yaml || family == .nix
        let slashComments = family != .python && family != .shell && family != .yaml && family != .nix && family != .sql
        let dashComments = family == .sql
        let supportsSingleQuoteString = family != .rust && family != .json
        let supportsBacktickString = family == .javascript || family == .go || family == .shell || family == .sql

        var i = 0
        while i < n {
            let c = units[i]

            // Line comments: //, #, --
            if slashComments, c == 0x2F, i + 1 < n, units[i + 1] == 0x2F {
                let start = i
                i += 2
                while i < n, units[i] != 0x0A { i += 1 }
                spans.append(Span(lowerUTF16: start, upperUTF16: i, kind: .comment))
                continue
            }
            if slashComments, c == 0x2F, i + 1 < n, units[i + 1] == 0x2A {
                let start = i
                i += 2
                while i + 1 < n, !(units[i] == 0x2A && units[i + 1] == 0x2F) { i += 1 }
                i = min(n, i + 2)
                spans.append(Span(lowerUTF16: start, upperUTF16: i, kind: .comment))
                continue
            }
            if hashComments, c == 0x23 {
                let start = i
                i += 1
                while i < n, units[i] != 0x0A { i += 1 }
                spans.append(Span(lowerUTF16: start, upperUTF16: i, kind: .comment))
                continue
            }
            if dashComments, c == 0x2D, i + 1 < n, units[i + 1] == 0x2D {
                let start = i
                i += 2
                while i < n, units[i] != 0x0A { i += 1 }
                spans.append(Span(lowerUTF16: start, upperUTF16: i, kind: .comment))
                continue
            }

            // Strings: ", ', `
            if c == 0x22
                || (supportsSingleQuoteString && c == 0x27)
                || (supportsBacktickString && c == 0x60)
            {
                let quote = c
                let start = i
                i += 1
                while i < n {
                    if units[i] == 0x5C, i + 1 < n {
                        i += 2
                        continue
                    }
                    if units[i] == quote {
                        i += 1
                        break
                    }
                    if units[i] == 0x0A, quote != 0x60 {
                        break
                    }
                    i += 1
                }
                if family == .json, quote == 0x22 {
                    // JSON object keys vs string values: peek past whitespace for ':'
                    var j = i
                    while j < n, units[j] == 0x20 || units[j] == 0x09 { j += 1 }
                    let kind: TokenKind = (j < n && units[j] == 0x3A) ? .typeName : .string
                    spans.append(Span(lowerUTF16: start, upperUTF16: i, kind: kind))
                } else {
                    spans.append(Span(lowerUTF16: start, upperUTF16: i, kind: .string))
                }
                continue
            }

            // Attributes / preprocessor directives: @MainActor, #if, @decorator
            if (c == 0x40 || (c == 0x23 && (family == .swift || family == .cLike || family == .rust))),
               i + 1 < n, isIdentStart(units[i + 1])
            {
                let start = i
                i += 2
                while i < n, isIdentContinue(units[i]) { i += 1 }
                spans.append(Span(lowerUTF16: start, upperUTF16: i, kind: .attribute))
                continue
            }

            // Numbers
            if isDigit(c), (i == 0 || !isIdentContinue(units[i - 1])) {
                let start = i
                i += 1
                while i < n, isNumberContinue(units[i]) { i += 1 }
                spans.append(Span(lowerUTF16: start, upperUTF16: i, kind: .number))
                continue
            }

            // Identifiers, keywords, and UpperCamelCase types
            if isIdentStart(c) {
                let start = i
                i += 1
                while i < n, isIdentContinue(units[i]) { i += 1 }
                let word = String(decoding: units[start..<i], as: UTF16.self)
                let lookup = family == .sql ? word.lowercased() : word
                if keywords.contains(lookup) {
                    spans.append(Span(lowerUTF16: start, upperUTF16: i, kind: .keyword))
                } else if family != .shell, family != .yaml, family != .json, family != .sql,
                          isUpperCamelType(units: units, start: start, end: i)
                {
                    spans.append(Span(lowerUTF16: start, upperUTF16: i, kind: .typeName))
                }
                continue
            }

            i += 1
        }
        return spans
    }

    nonisolated private static func tokenizeDiff(_ source: String) -> [Span] {
        var spans: [Span] = []
        let units = Array(source.utf16)
        let n = units.count
        var i = 0
        while i < n {
            let lineStart = i
            while i < n, units[i] != 0x0A { i += 1 }
            let lineEnd = i
            if lineEnd > lineStart {
                let first = units[lineStart]
                let isFileHeader = lineEnd - lineStart >= 3
                    && ((first == 0x2B && units[lineStart + 1] == 0x2B && units[lineStart + 2] == 0x2B)
                        || (first == 0x2D && units[lineStart + 1] == 0x2D && units[lineStart + 2] == 0x2D))
                if first == 0x40, lineEnd - lineStart >= 2, units[lineStart + 1] == 0x40 {
                    spans.append(Span(lowerUTF16: lineStart, upperUTF16: lineEnd, kind: .typeName))
                } else if !isFileHeader, first == 0x2B {
                    spans.append(Span(lowerUTF16: lineStart, upperUTF16: lineEnd, kind: .diffAdded))
                } else if !isFileHeader, first == 0x2D {
                    spans.append(Span(lowerUTF16: lineStart, upperUTF16: lineEnd, kind: .diffRemoved))
                }
            }
            if i < n, units[i] == 0x0A { i += 1 }
        }
        return spans
    }

    nonisolated private static func isDigit(_ u: UInt16) -> Bool { u >= 0x30 && u <= 0x39 }

    nonisolated private static func isIdentStart(_ u: UInt16) -> Bool {
        (u >= 0x41 && u <= 0x5A) || (u >= 0x61 && u <= 0x7A) || u == 0x5F
    }

    nonisolated private static func isIdentContinue(_ u: UInt16) -> Bool {
        isIdentStart(u) || isDigit(u)
    }

    nonisolated private static func isNumberContinue(_ u: UInt16) -> Bool {
        isDigit(u) || u == 0x5F || u == 0x2E
            || (u >= 0x41 && u <= 0x46) || (u >= 0x61 && u <= 0x66)
            || u == 0x78 || u == 0x58 || u == 0x62 || u == 0x6F
    }

    nonisolated private static func isUpperCamelType(units: [UInt16], start: Int, end: Int) -> Bool {
        guard end - start >= 2, units[start] >= 0x41, units[start] <= 0x5A else { return false }
        var hasLower = false
        for idx in (start + 1)..<end where units[idx] >= 0x61 && units[idx] <= 0x7A {
            hasLower = true
            break
        }
        return hasLower
    }

    nonisolated private static func keywords(for family: Family) -> Set<String> {
        switch family {
        case .swift:
            ["actor", "as", "async", "await", "break", "case", "catch", "class", "continue", "default",
             "defer", "do", "else", "enum", "extension", "fallthrough", "false", "fileprivate", "final",
             "for", "func", "guard", "if", "import", "in", "init", "inout", "internal", "is", "let",
             "mutating", "nil", "nonisolated", "open", "override", "private", "protocol", "public",
             "repeat", "return", "self", "Self", "some", "static", "struct", "super", "switch", "throw",
             "throws", "true", "try", "typealias", "var", "where", "while"]
        case .python:
            ["and", "as", "assert", "async", "await", "break", "class", "continue", "def", "del", "elif",
             "else", "except", "False", "finally", "for", "from", "global", "if", "import", "in", "is",
             "lambda", "match", "None", "nonlocal", "not", "or", "pass", "raise", "return", "True", "try",
             "while", "with", "yield"]
        case .javascript:
            ["as", "async", "await", "break", "case", "catch", "class", "const", "continue", "default",
             "delete", "do", "else", "enum", "export", "extends", "false", "finally", "for", "from",
             "function", "if", "implements", "import", "in", "instanceof", "interface", "let", "new",
             "null", "of", "private", "protected", "public", "readonly", "return", "static", "super",
             "switch", "this", "throw", "true", "try", "type", "typeof", "undefined", "var", "void", "while"]
        case .rust:
            ["as", "async", "await", "break", "const", "continue", "crate", "dyn", "else", "enum", "extern",
             "false", "fn", "for", "if", "impl", "in", "let", "loop", "match", "mod", "move", "mut", "pub",
             "ref", "return", "self", "Self", "static", "struct", "super", "trait", "true", "type",
             "unsafe", "use", "where", "while"]
        case .go:
            ["break", "case", "chan", "const", "continue", "default", "defer", "else", "fallthrough",
             "false", "for", "func", "go", "goto", "if", "import", "interface", "map", "nil", "package",
             "range", "return", "select", "struct", "switch", "true", "type", "var"]
        case .zig:
            ["align", "allowzero", "and", "anyframe", "anytype", "asm", "async", "await", "break", "catch",
             "comptime", "const", "continue", "defer", "else", "enum", "errdefer", "error", "export",
             "extern", "false", "fn", "for", "if", "inline", "linksection", "noalias", "nosuspend", "null",
             "or", "orelse", "packed", "pub", "resume", "return", "struct", "suspend", "switch", "test",
             "threadlocal", "true", "try", "undefined", "union", "unreachable", "var", "volatile", "while"]
        case .cLike:
            ["auto", "bool", "break", "case", "catch", "char", "class", "const", "constexpr", "continue",
             "default", "delete", "device", "do", "double", "else", "enum", "explicit", "extern", "false",
             "float", "for", "if", "inline", "int", "kernel", "long", "namespace", "new", "noexcept",
             "nullptr", "NULL", "override", "private", "protected", "public", "return", "short", "signed",
             "sizeof", "static", "struct", "switch", "template", "this", "thread", "threadgroup", "throw",
             "true", "try", "typedef", "typename", "union", "unsigned", "using", "virtual", "void", "while"]
        case .shell:
            ["case", "do", "done", "elif", "else", "esac", "export", "fi", "for", "function", "if", "in",
             "local", "readonly", "return", "set", "shift", "then", "trap", "unset", "until", "while"]
        case .json:
            ["true", "false", "null"]
        case .yaml:
            ["true", "false", "null", "yes", "no"]
        case .sql:
            ["add", "all", "alter", "and", "as", "asc", "between", "by", "case", "create", "delete", "desc",
             "distinct", "drop", "else", "end", "exists", "false", "from", "group", "having", "in", "index",
             "inner", "insert", "into", "is", "join", "left", "like", "limit", "not", "null", "offset", "on",
             "or", "order", "outer", "primary", "right", "select", "set", "table", "then", "true", "union",
             "update", "values", "when", "where", "with"]
        case .nix:
            ["assert", "builtins", "else", "false", "if", "import", "in", "inherit", "let", "null", "or",
             "rec", "then", "true", "with"]
        case .diff:
            []
        }
    }
}

struct ChatMarkdownTableView: View {
    @Environment(\.chatFonts) private var chatFonts
    @Environment(\.chatFileOpener) private var fileOpener
    @Environment(\.themeColors) private var themeColors
    let table: ChatMarkdownBlock.Table
    @ScaledMetric(relativeTo: .subheadline) private var minimumColumnWidth: CGFloat = 112
    @Environment(\.chatImageOpener) private var imageOpener
    @Environment(\.chatMarkdownReadsAsOne) private var readsAsOne
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled

    var body: some View {
        ViewThatFits(in: .horizontal) {
            grid
            scrollingGrid
        }
        .clipShape(.rect(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color(uiColor: .separator), lineWidth: 0.5)
        }
    }

    @ViewBuilder
    private var scrollingGrid: some View {
        if readsAsOne, voiceOverEnabled || UIAccessibility.isVoiceOverRunning {
            ScrollView(.horizontal) { grid }
                .accessibilityRepresentation { grid }
        } else {
            ScrollView(.horizontal) { grid }
        }
    }

    private var grid: some View {
        ChatMarkdownTableLayout(columns: table.columns.count, minimumColumnWidth: minimumColumnWidth) {
            ForEach(table.rows.indices, id: \.self) { @Sendable row in
                MainActorContent {
                    ForEach(table.columns.indices, id: \.self) { @Sendable column in
                        MainActorContent {
                            let alignment = alignment(for: table.columns[column])
                            cellText(row: row, column: column)
                                .font(row == 0 ? chatFonts.subheadline.weight(.semibold) : chatFonts.subheadline)
                                .multilineTextAlignment(textAlignment(for: table.columns[column]))
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
                                .padding(8)
                                .background(row == 0 ? themeColors.raised : themeColors.background)
                                .overlay(alignment: .bottom) {
                                    Rectangle().fill(Color(uiColor: .separator)).frame(height: 0.5)
                                }
                                .overlay(alignment: .trailing) {
                                    Rectangle().fill(Color(uiColor: .separator)).frame(width: 0.5)
                                }
                                .modifier(ChatMarkdownTableCellAccessibility(table: table, row: row, column: column))
                        }
                    }
                }
            }
        }
    }

    private func cellText(row: Int, column: Int) -> Text {
        let cell = table.rows[row][column]
        let opensImages = imageOpener != nil && table.hasImageLinks
        let enablesFileLinks = fileOpener != nil && table.hasFileLinks
        if chatFonts.reading != .inherited || chatFonts.percent != 100 || opensImages {
            return ChatMarkdownView.text(
                cell, in: chatFonts.subheadline, opensImages: opensImages,
                inlineCode: chatFonts.reading == .inherited ? nil : chatFonts.inlineCode,
                tint: themeColors.inlineCode, enablesFileLinks: enablesFileLinks)
        }
        return Text(ChatMarkdownRenderCache.shared.renderedText(
            cell, in: chatFonts.subheadline, opensImages: false, enablesFileLinks: enablesFileLinks))
    }

    private func alignment(for column: ChatMarkdownBlock.Table.Alignment) -> Alignment {
        switch column {
        case .left: .topLeading
        case .center: .top
        case .right: .topTrailing
        }
    }

    private func textAlignment(for column: ChatMarkdownBlock.Table.Alignment) -> TextAlignment {
        switch column {
        case .left: .leading
        case .center: .center
        case .right: .trailing
        }
    }
}

/// How VoiceOver reads a table cell. A header cell names its column; it is
/// not a heading that starts a section, and with that trait every column
/// read as one, and a message holding a table as a heading. A value is read
/// after its column's name ("Route, exec"), as a data table's cells are, so
/// the header row, which those names repeat, is not read on its own. A
/// table of only a header row reads it as text.
private struct ChatMarkdownTableCellAccessibility: ViewModifier {
    let table: ChatMarkdownBlock.Table
    let row: Int
    let column: Int

    func body(content: Content) -> some View {
        let header = String(table.rows[0][column].characters).trimmingCharacters(in: .whitespaces)
        if row == 0 {
            content.accessibilityHidden(table.rows.count > 1)
        } else if header.isEmpty || table.rows[row][column].characters.isEmpty {
            content
        } else {
            content.accessibilityLabel { label in
                Text(verbatim: header)
                label
            }
        }
    }
}

/// Measures each cell with its column width before choosing a row height.
/// A long cell therefore wraps without changing the widths in other rows.
struct ChatMarkdownTableLayout: Layout {
    let columns: Int
    let minimumColumnWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = max(proposal.width ?? 0, CGFloat(columns) * minimumColumnWidth)
        return CGSize(width: width, height: rowHeights(width: width, subviews: subviews).reduce(0, +))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard columns > 0 else { return }
        let width = bounds.width / CGFloat(columns)
        let heights = rowHeights(width: bounds.width, subviews: subviews)
        var y = bounds.minY
        for (row, height) in heights.enumerated() {
            for column in 0..<columns {
                let index = row * columns + column
                guard subviews.indices.contains(index) else { continue }
                subviews[index].place(at: CGPoint(x: bounds.minX + CGFloat(column) * width, y: y),
                    anchor: .topLeading, proposal: ProposedViewSize(width: width, height: height))
            }
            y += height
        }
    }

    private func rowHeights(width: CGFloat, subviews: Subviews) -> [CGFloat] {
        guard columns > 0 else { return [] }
        let cellProposal = ProposedViewSize(width: width / CGFloat(columns), height: nil)
        return stride(from: 0, to: subviews.count, by: columns).map { start in
            subviews[start..<min(start + columns, subviews.count)]
                .map { $0.sizeThatFits(cellProposal).height }.max() ?? 0
        }
    }
}
