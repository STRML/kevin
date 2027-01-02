import SwiftUI
import UIKit

/// O(1) bounded LRU map used for Markdown native caches so full caches evict
/// their least-recently-used entry instead of wiping all entries at once.
struct ChatBoundedLRUCache<Key: Hashable, Value> {
    private struct Node {
        var value: Value
        var prev: Key?
        var next: Key?
    }

    private var entries: [Key: Node] = [:]
    private var head: Key?
    private var tail: Key?
    let capacity: Int

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    var count: Int { entries.count }

    func contains(_ key: Key) -> Bool {
        entries[key] != nil
    }

    func peek(_ key: Key) -> Value? {
        entries[key]?.value
    }

    mutating func value(for key: Key) -> Value? {
        guard let node = entries[key] else { return nil }
        moveToFront(key)
        return node.value
    }

    mutating func insert(_ value: Value, for key: Key) {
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
        while entries.count > capacity {
            removeLeastRecent()
        }
    }

    @discardableResult
    mutating func removeLeastRecent() -> Value? {
        guard let evicted = tail else { return nil }
        return removeNode(evicted)
    }

    @discardableResult
    mutating func removeAll(where shouldRemove: (Key) -> Bool) -> Int {
        var removed = 0
        var current = head
        while let key = current {
            let next = entries[key]?.next
            if shouldRemove(key) {
                _ = removeNode(key)
                removed += 1
            }
            current = next
        }
        return removed
    }

    mutating func removeAll(keepingCapacity: Bool = false) {
        entries.removeAll(keepingCapacity: keepingCapacity)
        head = nil
        tail = nil
    }

    private mutating func moveToFront(_ key: Key) {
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

    private mutating func removeNode(_ key: Key) -> Value? {
        guard let node = entries.removeValue(forKey: key) else { return nil }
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
        return node.value
    }
}

/// Strictly bounded LRU cache of rendered Markdown / code `AttributedString`s on
/// `@MainActor`, avoiding repeated run-walking and inline-code wrapping across
/// UIKit cell measurement and configuration while staying capped and purging on
/// memory pressure or chat disappear.
@MainActor
final class ChatMarkdownRenderCache {
    static let shared = ChatMarkdownRenderCache()
    static let defaultMaximumEntries = 200
    static let maximumCachedCharacters = 24 * 1_024

    enum Mode: Hashable {
        case text(inlineCode: Font?, tint: Color, opensImages: Bool, enablesFileLinks: Bool)
        case code(language: String?, opensImages: Bool, enablesFileLinks: Bool)
    }

    enum SourceKey: Hashable {
        case block(UInt64)
        case content(AttributedString)
    }

    struct Key: Hashable {
        let source: SourceKey
        let font: Font
        let mode: Mode
    }

    private var entries: ChatBoundedLRUCache<Key, AttributedString>
    private var nativeBlockEntries: ChatBoundedLRUCache<NativeBlockKey, ChatMarkdownNativePreparedBlock>
    private var nativeFontPacks: [ChatMarkdownNativeStyleKey: ChatMarkdownNativeFontPack] = [:]

    struct NativeBlockKey: Hashable {
        let blockID: UInt64
        let styleKey: ChatMarkdownNativeStyleKey
        let isQuoted: Bool
    }

    init(
        maximumEntries: Int = ChatMarkdownRenderCache.defaultMaximumEntries,
        maximumNativeBlockEntries: Int? = nil,
        observesMemoryWarning: Bool = true
    ) {
        let cappedEntries = max(1, maximumEntries)
        self.entries = ChatBoundedLRUCache(capacity: cappedEntries)
        let nativeLimit = maximumNativeBlockEntries.map { max(1, $0) } ?? max(128, cappedEntries * 2)
        self.nativeBlockEntries = ChatBoundedLRUCache(capacity: nativeLimit)
        if observesMemoryWarning {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleMemoryWarningNotification),
                name: UIApplication.didReceiveMemoryWarningNotification,
                object: nil)
        }
    }

    var count: Int { entries.count }
    var nativeBlockCount: Int { nativeBlockEntries.count }

    func hasNativePreparedBlock(for key: NativeBlockKey) -> Bool {
        nativeBlockEntries.contains(key)
    }

    func removeAll() {
        entries.removeAll()
        nativeBlockEntries.removeAll()
        nativeFontPacks.removeAll()
    }

    func nativeFontPack(
        for key: ChatMarkdownNativeStyleKey,
        builder: () -> ChatMarkdownNativeFontPack
    ) -> ChatMarkdownNativeFontPack {
        if let hit = nativeFontPacks[key] { return hit }
        if nativeFontPacks.count >= 16 {
            nativeFontPacks.removeAll(keepingCapacity: true)
        }
        let pack = builder()
        nativeFontPacks[key] = pack
        return pack
    }

    func nativePreparedBlock(
        for key: NativeBlockKey,
        builder: () -> ChatMarkdownNativePreparedBlock
    ) -> ChatMarkdownNativePreparedBlock {
        if let hit = nativeBlockEntries.value(for: key) { return hit }
        let built = builder()
        nativeBlockEntries.insert(built, for: key)
        return built
    }

    /// A prepared block already in the cache. What a streamed answer's tail
    /// looks like between two tokens is only looked up, never stored: a long
    /// answer's would push out every settled block.
    func cachedNativePreparedBlock(for key: NativeBlockKey) -> ChatMarkdownNativePreparedBlock? {
        nativeBlockEntries.value(for: key)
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
        tint: Color = Color(uiColor: .link),
        blockID: UInt64? = nil
    ) -> AttributedString {
        guard blockID != nil || content.characters.count <= Self.maximumCachedCharacters else {
            return computeText(
                content, in: font, opensImages: opensImages,
                enablesFileLinks: enablesFileLinks, inlineCode: inlineCode, tint: tint)
        }
        let key = Key(
            source: blockID.map(SourceKey.block) ?? .content(content),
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
        enablesFileLinks: Bool,
        blockID: UInt64? = nil
    ) -> AttributedString {
        let normalizedLanguage = ChatCodeSyntaxHighlighter.canonicalLanguage(language)
        guard normalizedLanguage != nil || opensImages || enablesFileLinks else { return content }
        guard blockID != nil || content.characters.count <= Self.maximumCachedCharacters else {
            return computeCode(
                content, language: normalizedLanguage,
                opensImages: opensImages, enablesFileLinks: enablesFileLinks)
        }
        let key = Key(
            source: blockID.map(SourceKey.block) ?? .content(content),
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
        entries.value(for: key)
    }

    private func insert(_ value: AttributedString, for key: Key) {
        entries.insert(value, for: key)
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
    @ScaledMetric(relativeTo: .body) private var standardIndent: CGFloat = 18
    @ScaledMetric(relativeTo: .subheadline) private var minimumColumnWidth: CGFloat = 112
    @Environment(\.openURL) private var openURL
    @Environment(\.chatReadingStyle) private var reading
    @Environment(\.chatFonts) private var chatFonts
    @Environment(\.chatFont) private var chatFont
    @Environment(\.agentDisplayDensity) private var density
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.chatFileOpener) private var fileOpener
    @Environment(\.chatHostLinkOpener) private var hostLinkOpener
    @Environment(\.themeColors) private var themeColors
    @Environment(\.displayScale) private var displayScale
    @Environment(\.chatImageOpener) private var imageOpener
    @Environment(\.chatMarkdownReadsAsOne) private var readsAsOne
    @Environment(\.chatMarkdownOffersCopy) private var offersCopy
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled

    private struct BlockEntry: Identifiable {
        let block: ChatMarkdownBlock
        let topGap: CGFloat
        var id: UInt64 { block.renderID }
    }

    private func nativeTypography() -> ChatMarkdownNativeTypography {
        ChatMarkdownNativeTypography.make(
            chatFonts: chatFonts,
            reading: reading,
            chatFont: chatFont,
            colorScheme: colorScheme,
            density: density,
            themeColors: themeColors,
            displayScale: displayScale,
            isMuted: isMuted,
            usesFootnoteScale: usesFootnoteScale,
            nextLineGap: nextLineGap,
            blankLineGap: blankLineGap,
            aboveHeadingGap: aboveHeadingGap,
            belowHeadingGap: belowHeadingGap,
            standardIndent: standardIndent,
            minimumColumnWidth: minimumColumnWidth,
            canOpenImages: imageOpener != nil,
            canOpenFiles: fileOpener != nil)
    }

    private func linkActions() -> ChatMarkdownLinkActions {
        ChatMarkdownLinkActions(
            imageOpener: imageOpener,
            fileOpener: fileOpener,
            hostLinkOpener: hostLinkOpener,
            openURL: { url in openURL(url) })
    }

    @ViewBuilder
    var body: some View {
        let _ = PerfTrace.count("ChatMarkdownView.body")
        let _ = PerfTrace.count("ChatMarkdownView.blocks", blocks.count)
        let isVoiceOverRunning = voiceOverEnabled || UIAccessibility.isVoiceOverRunning
        if !blocks.isEmpty, readsAsOne, !isVoiceOverRunning {
            ChatMarkdownNativeDocumentView(
                blocks: blocks,
                typography: nativeTypography(),
                linkActions: linkActions(),
                offersCopy: offersCopy)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            let style = ChatMarkdownBlockStyle(
                chatFonts: chatFonts,
                themeColors: themeColors,
                displayScale: displayScale,
                indent: ChatMarkdownNativeTypography.indent(for: chatFonts.reading, standardIndent: standardIndent),
                canOpenImages: imageOpener != nil,
                canOpenFiles: fileOpener != nil,
                isMuted: isMuted,
                usesFootnoteScale: usesFootnoteScale)
            let stack = VStack(alignment: .leading, spacing: 0) {
                if blocks.count == 1 {
                    ChatMarkdownBlockView(block: blocks[0], style: style)
                } else if !blocks.isEmpty {
                    let entries = blockEntries()
                    ForEach(entries) { @Sendable entry in
                        MainActorContent {
                            ChatMarkdownBlockView(block: entry.block, style: style)
                                .padding(.top, entry.topGap)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if blocks.contains(where: \.hasAnyLinks) {
                stack.chatMessageLinks(opener: imageOpener)
            } else {
                stack
            }
        }
    }

    private func blockEntries() -> [BlockEntry] {
        var entries: [BlockEntry] = []
        entries.reserveCapacity(blocks.count)
        let factor: CGFloat = (usesFootnoteScale || reading != .inherited) ? 0.55 : 1
        for index in blocks.indices {
            let block = blocks[index]
            let topGap = ChatMarkdownNativeTypography.gap(
                before: block,
                previous: index > 0 ? blocks[index - 1] : nil,
                factor: factor,
                nextLineGap: nextLineGap,
                blankLineGap: blankLineGap,
                aboveHeadingGap: aboveHeadingGap,
                belowHeadingGap: belowHeadingGap)
            entries.append(BlockEntry(block: block, topGap: topGap))
        }
        return entries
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
            if run[ChatMathScriptAttribute.self] != nil {
                return true
            }
            return opensImages && run[ChatImageLink.PathAttribute.self] != nil
        }
        guard needsTransform else { return content }
        var result = tintingCode(boldingStrongEmphasis(content, in: font), opensImages: opensImages)
        for run in result.runs {
            let isBoldRun = run[AttributeScopes.SwiftUIAttributes.FontAttribute.self] != nil
            let isCodeRun = run.inlinePresentationIntent?.contains(.code) == true
            if isCodeRun {
                let runFont = run[AttributeScopes.SwiftUIAttributes.FontAttribute.self] ?? font
                result[run.range].font = runFont.monospaced()
            }
            if let script = run[ChatMathScriptAttribute.self] {
                let baseScriptFont: Font = isCodeRun ? Font.caption2.monospaced() : Font.caption2
                result[run.range].font = isBoldRun ? baseScriptFont.weight(.bold) : baseScriptFont
                result[run.range].baselineOffset = script == .superscript ? 5 : -3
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
            if let script = run[ChatMathScriptAttribute.self] {
                let baseScriptFont: Font = isCode ? Font.caption2.monospaced() : Font.caption2
                piece.font = isStrong ? baseScriptFont.weight(.bold) : baseScriptFont
                piece.baselineOffset = script == .superscript ? 5 : -3
            }
            intent.remove(.stronglyEmphasized)
            piece.inlinePresentationIntent = intent.isEmpty ? nil : intent
            if opensImages, let path = run[ChatImageLink.PathAttribute.self] {
                piece.link = ChatImageLink.url(for: path, title: run[ChatImageLink.TitleAttribute.self])
            }
            if isCode && piece.link == nil {
                piece.foregroundColor = tint
                piece.backgroundColor = ChatVisualStyle.inlineCodeBackground
            }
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
                     tint: Color = Color(uiColor: .link), enablesFileLinks: Bool = false,
                     blockID: UInt64? = nil) -> Text {
        let span = PerfTrace.begin("chat.markdown.text")
        defer { PerfTrace.end(span) }
        let styled = ChatMarkdownRenderCache.shared.renderedText(
            content, in: font, opensImages: opensImages, enablesFileLinks: enablesFileLinks,
            inlineCode: inlineCode, tint: tint, blockID: blockID)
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
    /// Whether a long press on a block offers to copy it. Chat's rows have a
    /// menu of their own for that.
    @Entry var chatMarkdownOffersCopy = true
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

struct ChatMarkdownLinkActions {
    let imageOpener: ChatImageOpener?
    let fileOpener: (@MainActor (String, String?) -> Void)?
    let hostLinkOpener: ChatHostLinkOpener?
    let openURL: (@MainActor (URL) -> Void)?

    @MainActor
    func handle(_ url: URL) -> OpenURLAction.Result {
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
        if let openURL {
            openURL(url)
            return .handled
        }
        return .systemAction
    }
}

private struct ChatMessageLinks: ViewModifier {
    let imageOpener: ChatImageOpener?
    @Environment(\.chatFileOpener) private var fileOpener
    @Environment(\.chatHostLinkOpener) private var hostLinkOpener

    func body(content: Content) -> some View {
        let actions = ChatMarkdownLinkActions(
            imageOpener: imageOpener,
            fileOpener: fileOpener,
            hostLinkOpener: hostLinkOpener,
            openURL: nil)
        content.environment(\.openURL, OpenURLAction { url in
            actions.handle(url)
        })
    }
}

/// Shared quote-bar + list-indent container used by both `ChatMarkdownBlockView`
/// and `GitHubBodyView`.
struct ChatMarkdownIndented<Content: View>: View {
    let listDepth: Int
    let quoteDepth: Int
    let isListItem: Bool
    let isMuted: Bool
    @ScaledMetric(relativeTo: .body) private var standardIndent: CGFloat = 18
    @Environment(\.chatFonts) private var chatFonts
    @ViewBuilder let content: () -> Content

    init(
        listDepth: Int,
        quoteDepth: Int,
        isListItem: Bool = false,
        isMuted: Bool = false,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.listDepth = listDepth
        self.quoteDepth = quoteDepth
        self.isListItem = isListItem
        self.isMuted = isMuted
        self.content = content
    }

    private var leadingIndent: CGFloat {
        guard listDepth > 0 else { return 0 }
        let indent = ChatMarkdownNativeTypography.indent(for: chatFonts.reading, standardIndent: standardIndent)
        return CGFloat(isListItem ? listDepth - 1 : listDepth) * indent
    }

    var body: some View {
        if quoteDepth == 0 {
            content()
                .foregroundStyle(isMuted ? .secondary : .primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, leadingIndent)
        } else {
            HStack(alignment: .top, spacing: 8) {
                ForEach(0..<quoteDepth, id: \.self) { @Sendable _ in
                    MainActorContent {
                        Capsule()
                            .fill(Color(uiColor: .tertiaryLabel))
                            .frame(width: 3)
                    }
                }
                content()
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.leading, leadingIndent)
        }
    }
}

private struct ChatMarkdownBlockStyle {
    let chatFonts: ChatSemanticFonts
    let themeColors: ThemeColors
    let displayScale: CGFloat
    let indent: CGFloat
    let canOpenImages: Bool
    let canOpenFiles: Bool
    let isMuted: Bool
    let usesFootnoteScale: Bool

    var bodyFont: Font {
        usesFootnoteScale ? chatFonts.footnote : chatFonts.body
    }

    func headingFont(_ level: Int) -> Font {
        if usesFootnoteScale {
            return (level <= 2 ? chatFonts.subheadline : chatFonts.footnote).weight(.bold)
        }
        return ChatMarkdownView.headingFont(level, fonts: chatFonts)
    }
}

private struct ChatMarkdownBlockView: View {
    let block: ChatMarkdownBlock
    let style: ChatMarkdownBlockStyle

    private var bodyFont: Font { style.bodyFont }
    private var chatFonts: ChatSemanticFonts { style.chatFonts }
    private var indent: CGFloat { style.indent }

    private var isListItem: Bool {
        if case .listItem = block.kind { return true }
        return false
    }

    var body: some View {
        ChatMarkdownIndented(
            listDepth: block.listDepth,
            quoteDepth: block.quoteDepth,
            isListItem: isListItem,
            isMuted: style.isMuted
        ) {
            content
        }
    }

    @ViewBuilder
    private var content: some View {
        switch block.kind {
        case .paragraph:
            if block.isDisplayMath {
                styledText(in: bodyFont)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 4)
            } else {
                styledText(in: bodyFont)
            }
        case .heading(let level):
            styledText(in: style.headingFont(level))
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
                opensImages: style.canOpenImages && block.hasImageLinks,
                enablesFileLinks: style.canOpenFiles && block.hasFileLinks)
        case .table:
            if let table = block.table {
                ChatMarkdownTableView(table: table)
            } else {
                Text(verbatim: block.text).font(bodyFont)
            }
        case .thematicBreak:
            Rectangle()
                .fill(Color(uiColor: .separator))
                .frame(height: 1 / max(style.displayScale, 1))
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
        let opensImages = style.canOpenImages && block.hasImageLinks
        let enablesFileLinks = style.canOpenFiles && block.hasFileLinks
        if !block.hasStrongOrCode && !opensImages && !enablesFileLinks {
            Text(block.content)
                .font(font)
        } else if chatFonts.reading != .inherited || chatFonts.percent != 100 || opensImages {
            ChatMarkdownView.text(
                block.content, in: font, opensImages: opensImages,
                inlineCode: chatFonts.reading == .inherited ? nil : chatFonts.inlineCode,
                tint: style.themeColors.inlineCode, enablesFileLinks: enablesFileLinks,
                blockID: block.renderID)
                .font(font)
        } else {
            Text(ChatMarkdownRenderCache.shared.renderedText(
                block.content, in: font, opensImages: false, enablesFileLinks: enablesFileLinks,
                blockID: block.renderID))
                .font(font)
        }
    }
}

struct ChatMarkdownCodeBlockView: View {
    @Environment(\.agentDisplayDensity) private var density
    @Environment(\.chatFonts) private var chatFonts
    @Environment(\.chatFont) private var chatFont
    @Environment(\.colorScheme) private var colorScheme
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
            enablesFileLinks: enablesFileLinks,
            blockID: block.renderID)
    }

    @ViewBuilder
    var body: some View {
        let isVoiceOverRunning = voiceOverEnabled || UIAccessibility.isVoiceOverRunning
        if !opensImages, !enablesFileLinks, !(readsAsOne && isVoiceOverRunning) {
            ChatMarkdownNativeCodeBlockView(
                block: block,
                language: language,
                typography: ChatMarkdownNativeTypography.make(
                    chatFonts: chatFonts,
                    reading: chatFonts.reading,
                    chatFont: chatFont,
                    colorScheme: colorScheme,
                    density: density,
                    themeColors: themeColors,
                    displayScale: displayScale,
                    isMuted: false,
                    usesFootnoteScale: false))
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
            VStack(alignment: .leading, spacing: 0) {
                header
                Rectangle()
                    .fill(ChatVisualStyle.codeBorder)
                    .frame(height: hairline)
                    .accessibilityHidden(true)
                codeBody
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ChatVisualStyle.codeCardBackground, in: shape)
            .clipShape(shape)
            .overlay(
                shape
                    .strokeBorder(ChatVisualStyle.codeBorder, lineWidth: 1)
                    .allowsHitTesting(false))
            .onDisappear {
                resetTask?.cancel()
                resetTask = nil
            }
        }
    }

    private var header: some View {
        let copyShape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        return HStack(spacing: 8) {
            if let label = language?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
                Text(label)
                    .font(chatFonts.caption2.monospaced().weight(.medium))
                    .foregroundStyle(ChatVisualStyle.dimInk)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Button(action: copyCode) {
                HStack(spacing: 4) {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 10.5, weight: .semibold))
                    Text(copied ? String(localized: "Copied") : String(localized: "Copy"))
                        .font(chatFonts.caption2.monospaced().weight(.medium))
                }
                .foregroundStyle(copied ? ChatVisualStyle.emeraldPillInk : ChatVisualStyle.mutedInk)
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(copied ? ChatVisualStyle.emeraldPillFill : Color.clear, in: copyShape)
                .overlay(
                    copyShape
                        .strokeBorder(copied ? ChatVisualStyle.emeraldPillBorder : ChatVisualStyle.codeBorder, lineWidth: 1)
                        .allowsHitTesting(false))
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(copied ? String(localized: "Copied code") : String(localized: "Copy code"))
            .accessibilityIdentifier("chat.code-block.copy")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(ChatVisualStyle.codeHeaderBackground)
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
        ChatMarkdownView.copyCodeToPasteboard(block.text)
        copied = true
        resetTask?.cancel()
        resetTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1_600))
            guard !Task.isCancelled else { return }
            copied = false
        }
    }
}

extension ChatMarkdownView {
    @MainActor
    static func copyCodeToPasteboard(_ code: String) {
        UIPasteboard.general.string = code
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
}

/// Lightweight, single-pass syntax highlighter for Chat fenced code blocks and
/// opened Host files. Keeps tokenization bounded and uses adaptive light/dark
/// editorial tints so code stays legible without neon clash.
enum ChatCodeSyntaxHighlighter {
    static let maximumCharacters = 12 * 1_024
    /// Larger UTF-16 budget for full opened files in `HostFileTextView`, where
    /// tokenization runs off `@MainActor` and TextKit 1 lays out lines lazily.
    static let fileMaximumUTF16 = 512 * 1_024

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
        case markup
        case css
        case ruby
        case lua
        case php
        case hcl
        case ini
    }

    enum TokenKind: Sendable, Equatable, Hashable {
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
        case "python", "py", "py3", "pyi": return .python
        case "js", "jsx", "javascript", "ts", "tsx", "typescript", "mjs", "cjs", "mts", "cts": return .javascript
        case "rust", "rs": return .rust
        case "go", "golang": return .go
        case "zig", "zon": return .zig
        case "c", "h", "cpp", "c++", "cc", "cxx", "hh", "hpp", "hxx", "objc", "obj-c", "m", "mm", "metal", "java",
            "kt", "kts", "kotlin", "cs", "csharp", "proto", "protobuf", "glsl", "wgsl", "cuda", "cu", "cuh":
            return .cLike
        case "sh", "bash", "zsh", "shell", "fish", "console", "dockerfile", "makefile", "mk", "justfile", "cmake":
            return .shell
        case "json", "jsonc", "jsonl", "geojson", "xcconfig-json", "arb": return .json
        case "yaml", "yml", "toml": return .yaml
        case "sql", "sqlite", "postgres", "postgresql": return .sql
        case "diff", "patch": return .diff
        case "nix": return .nix
        case "html", "htm", "xml", "svg", "plist", "xib", "storyboard", "xhtml", "xsl", "xslt": return .markup
        case "css", "scss", "sass", "less": return .css
        case "rb", "ruby", "gemspec", "rake": return .ruby
        case "lua": return .lua
        case "php", "phtml": return .php
        case "hcl", "tf", "tfvars", "terraform": return .hcl
        case "ini", "cfg", "conf", "env", "properties", "xcconfig", "editorconfig", "gitignore", "dockerignore":
            return .ini
        default: return nil
        }
    }

    /// Resolves a syntax family from a file name (extensionless files, dotfiles,
    /// and standard extensions) for opened files in `HostFilePreview`.
    nonisolated static func family(forFileName fileName: String) -> Family? {
        let base = (fileName as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !base.isEmpty else { return nil }
        switch base {
        case "dockerfile", "containerfile", "makefile", "gnumakefile", "justfile", "cmakelists.txt",
            ".zshrc", ".zprofile", ".zshenv", ".bashrc", ".bash_profile", ".profile", "procfile":
            return .shell
        case "gemfile", "podfile", "fastfile", "appfile", "deliverfile", "matchfile", "gymfile", "scanfile",
            "brewfile", "rakefile", "vagrantfile":
            return .ruby
        case "package.resolved", "flake.lock", ".prettierrc", ".eslintrc", ".babelrc", "tsconfig.json":
            return .json
        case ".env", ".gitignore", ".gitattributes", ".gitmodules", ".dockerignore", ".editorconfig", ".npmrc",
            ".yarnrc", "config":
            return .ini
        case "cargo.lock":
            return .yaml
        default:
            break
        }
        if base.hasPrefix("dockerfile.") { return .shell }
        if base.hasPrefix(".env.") { return .ini }
        if base.hasSuffix(".pbxproj") { return .cLike }
        let ext = (base as NSString).pathExtension
        guard !ext.isEmpty else { return nil }
        return family(for: ext)
    }

    private nonisolated static let keywordUIColor = ChatVisualStyle.syntaxKeywordUIColor
    private nonisolated static let typeNameUIColor = ChatVisualStyle.syntaxTypeUIColor
    private nonisolated static let stringUIColor = ChatVisualStyle.syntaxStringUIColor
    private nonisolated static let numberUIColor = ChatVisualStyle.syntaxNumberUIColor
    private nonisolated static let attributeUIColor = ChatVisualStyle.syntaxAttributeUIColor

    nonisolated static func uiColor(for kind: TokenKind) -> UIColor {
        switch kind {
        case .keyword: keywordUIColor
        case .typeName: typeNameUIColor
        case .string: stringUIColor
        case .comment: .secondaryLabel
        case .number: numberUIColor
        case .attribute: attributeUIColor
        case .diffAdded: ChatVisualStyle.syntaxDiffAddedUIColor
        case .diffRemoved: ChatVisualStyle.syntaxDiffRemovedUIColor
        }
    }

    nonisolated static func color(for kind: TokenKind) -> Color {
        Color(uiColor: uiColor(for: kind))
    }

    /// Tokenizes a full opened file off `@MainActor` up to `maxUTF16` UTF-16
    /// code units. Returns an empty array for unsupported file types or files
    /// exceeding the cap.
    nonisolated static func highlightText(
        _ source: String,
        fileName: String,
        maxUTF16: Int = fileMaximumUTF16
    ) -> [Span] {
        guard !source.isEmpty,
              source.utf16.count <= maxUTF16,
              let family = family(forFileName: fileName)
        else { return [] }
        return tokenize(source, family: family)
    }

    nonisolated static func highlightedNSAttributedString(
        _ source: String,
        language: String?,
        font: UIFont,
        defaultColor: UIColor = .label
    ) -> NSAttributedString {
        attributedCode(
            source, spans: highlightSpans(source, language: language), font: font, defaultColor: defaultColor)
    }

    /// The tokens of a fenced block's code; none for a language without a
    /// tokenizer or a block past `maximumCharacters`.
    nonisolated static func highlightSpans(_ source: String, language: String?) -> [Span] {
        guard let family = family(for: language), !source.isEmpty, source.count <= maximumCharacters else { return [] }
        return tokenize(source, family: family)
    }

    nonisolated static func attributedCode(
        _ source: String,
        spans: [Span],
        font: UIFont,
        defaultColor: UIColor
    ) -> NSAttributedString {
        let result = NSMutableAttributedString(string: source, attributes: [
            .font: font,
            .foregroundColor: defaultColor,
        ])
        let totalUTF16 = result.length
        for span in spans {
            guard span.lowerUTF16 >= 0, span.upperUTF16 <= totalUTF16, span.upperUTF16 > span.lowerUTF16 else {
                continue
            }
            result.addAttribute(
                .foregroundColor,
                value: uiColor(for: span.kind),
                range: NSRange(location: span.lowerUTF16, length: span.upperUTF16 - span.lowerUTF16))
        }
        return result
    }

    nonisolated static func highlight(_ content: AttributedString, language: String?) -> AttributedString {
        guard let family = family(for: language) else { return content }
        let source = String(content.characters)
        guard !source.isEmpty, source.count <= maximumCharacters else { return content }
        let spans = tokenize(source, family: family)
        guard !spans.isEmpty else { return content }

        // Collect link ranges once up front instead of re-scanning `.runs` on every token span.
        let linkRanges: [Range<AttributedString.Index>] = content.runs.compactMap { run in
            let isLink = run.link != nil
                || run[ChatImageLink.PathAttribute.self] != nil
                || run[ChatFileLink.self] != nil
            return isLink ? run.range : nil
        }
        var result = content
        var utf16Cursor = source.utf16.startIndex
        var utf16Offset = 0
        var linkIndex = 0
        for span in spans {
            if span.lowerUTF16 < utf16Offset {
                utf16Cursor = source.utf16.startIndex
                utf16Offset = 0
                linkIndex = 0
            }
            let loUTF16 = source.utf16.index(utf16Cursor, offsetBy: span.lowerUTF16 - utf16Offset)
            let hiUTF16 = source.utf16.index(loUTF16, offsetBy: span.upperUTF16 - span.lowerUTF16)
            utf16Cursor = hiUTF16
            utf16Offset = span.upperUTF16
            guard let loStr = loUTF16.samePosition(in: source),
                  let hiStr = hiUTF16.samePosition(in: source),
                  let loAttr = AttributedString.Index(loStr, within: result),
                  let hiAttr = AttributedString.Index(hiStr, within: result),
                  loAttr < hiAttr
            else { continue }
            while linkIndex < linkRanges.count, linkRanges[linkIndex].upperBound <= loAttr {
                linkIndex += 1
            }
            if linkIndex < linkRanges.count, linkRanges[linkIndex].lowerBound < hiAttr {
                continue
            }
            result[loAttr..<hiAttr].foregroundColor = color(for: span.kind)
        }
        return result
    }

    struct Span: Sendable, Equatable {
        let lowerUTF16: Int
        let upperUTF16: Int
        let kind: TokenKind
    }

    private struct KeywordTable: Sendable {
        /// Packed 1..8-byte ASCII keywords stored in a Swift stdlib `Set<UInt64>`
        /// (compiled `-O`, zero heap allocation per lookup).
        private let shortPacked: Set<UInt64>
        private let longWords: Set<String>
        let minLen: Int
        let maxLen: Int

        nonisolated init(_ words: Set<String>) {
            var shortSet: Set<UInt64> = []
            var longSet: Set<String> = []
            shortSet.reserveCapacity(words.count)
            var lo = Int.max
            var hi = 0
            for word in words {
                let utf8 = word.utf8
                let count = utf8.count
                lo = min(lo, count)
                hi = max(hi, count)
                if count <= 8 {
                    var packed: UInt64 = UInt64(count)
                    for b in utf8 {
                        packed = (packed << 8) | UInt64(b)
                    }
                    shortSet.insert(packed)
                } else {
                    longSet.insert(word)
                }
            }
            shortPacked = shortSet
            longWords = longSet
            minLen = lo
            maxLen = hi
        }

        nonisolated func contains(
            _ buf: UnsafeBufferPointer<UInt8>,
            start: Int,
            end: Int,
            lowercased: Bool
        ) -> Bool {
            let len = end - start
            guard len >= minLen, len <= maxLen else { return false }
            if len <= 8 {
                var packed: UInt64 = UInt64(len)
                if lowercased {
                    for p in start..<end {
                        let b = buf[p]
                        let lb = (b >= 0x41 && b <= 0x5A) ? (b &+ 0x20) : b
                        packed = (packed << 8) | UInt64(lb)
                    }
                } else {
                    for p in start..<end {
                        packed = (packed << 8) | UInt64(buf[p])
                    }
                }
                return shortPacked.contains(packed)
            }
            guard !longWords.isEmpty else { return false }
            let word = String(decoding: buf[start..<end], as: UTF8.self)
            return longWords.contains(lowercased ? word.lowercased() : word)
        }
    }

    nonisolated static func tokenize(_ source: String, family: Family) -> [Span] {
        switch family {
        case .diff:
            return tokenizeDiff(source)
        case .markup:
            return tokenizeMarkup(source)
        case .css:
            return tokenizeCSS(source)
        case .ini:
            return tokenizeINI(source)
        default:
            break
        }
        if let result = source.utf8.withContiguousStorageIfAvailable({ buf in
            tokenizeUTF8(buf, family: family)
        }) {
            return result
        }
        let bytes = Array(source.utf8)
        return bytes.withUnsafeBufferPointer { buf in
            tokenizeUTF8(buf, family: family)
        }
    }

    nonisolated private static func tokenizeUTF8(
        _ buf: UnsafeBufferPointer<UInt8>,
        family: Family
    ) -> [Span] {
        let n = buf.count
        var spans: [Span] = []
        spans.reserveCapacity(max(8, n / 16))
        let keywordTable = Self.keywordTable(for: family)
        let hashComments =
            family == .python || family == .shell || family == .yaml || family == .nix
            || family == .ruby || family == .php || family == .hcl
        let slashComments =
            family != .python && family != .shell && family != .yaml && family != .nix
            && family != .sql && family != .ruby && family != .lua
        let dashComments = family == .sql || family == .lua
        let supportsSingleQuoteString = family != .rust && family != .json
        let supportsBacktickString =
            family == .javascript || family == .go || family == .shell || family == .sql || family == .ruby
        let isSQL = family == .sql

        // utf16Offset(at: i) == i - utf16Bias.
        // Only non-ASCII bytes (>= 0x80) update `utf16Bias`.
        var utf16Bias = 0
        @inline(__always) func advanceBias(_ byte: UInt8) {
            if byte >= 0x80 {
                if byte < 0xC0 {
                    utf16Bias += 1
                } else if byte >= 0xF0 {
                    utf16Bias -= 1
                }
            }
        }

        var i = 0
        while i < n {
            let c = buf[i]

            if c >= 0x80 {
                advanceBias(c)
                i += 1
                continue
            }

            // Line comments: //, #, --
            if slashComments, c == 0x2F, i + 1 < n, buf[i + 1] == 0x2F {
                let startU16 = i - utf16Bias
                i += 2
                while i < n {
                    let b = buf[i]
                    if b == 0x0A { break }
                    if b >= 0x80 { advanceBias(b) }
                    i += 1
                }
                spans.append(Span(lowerUTF16: startU16, upperUTF16: i - utf16Bias, kind: .comment))
                continue
            }
            if slashComments, c == 0x2F, i + 1 < n, buf[i + 1] == 0x2A {
                let startU16 = i - utf16Bias
                i += 2
                while i + 1 < n, !(buf[i] == 0x2A && buf[i + 1] == 0x2F) {
                    let b = buf[i]
                    if b >= 0x80 { advanceBias(b) }
                    i += 1
                }
                let closeEnd = min(n, i + 2)
                while i < closeEnd {
                    let b = buf[i]
                    if b >= 0x80 { advanceBias(b) }
                    i += 1
                }
                spans.append(Span(lowerUTF16: startU16, upperUTF16: i - utf16Bias, kind: .comment))
                continue
            }
            if hashComments, c == 0x23 {
                let startU16 = i - utf16Bias
                i += 1
                while i < n {
                    let b = buf[i]
                    if b == 0x0A { break }
                    if b >= 0x80 { advanceBias(b) }
                    i += 1
                }
                spans.append(Span(lowerUTF16: startU16, upperUTF16: i - utf16Bias, kind: .comment))
                continue
            }
            if dashComments, c == 0x2D, i + 1 < n, buf[i + 1] == 0x2D {
                let startU16 = i - utf16Bias
                i += 2
                while i < n {
                    let b = buf[i]
                    if b == 0x0A { break }
                    if b >= 0x80 { advanceBias(b) }
                    i += 1
                }
                spans.append(Span(lowerUTF16: startU16, upperUTF16: i - utf16Bias, kind: .comment))
                continue
            }

            // Strings: ", ', `
            if c == 0x22
                || (supportsSingleQuoteString && c == 0x27)
                || (supportsBacktickString && c == 0x60)
            {
                let quote = c
                let startU16 = i - utf16Bias
                i += 1
                while i < n {
                    let b = buf[i]
                    if b == 0x5C, i + 1 < n {
                        let escaped = buf[i + 1]
                        if escaped >= 0x80 { advanceBias(escaped) }
                        i += 2
                        continue
                    }
                    if b == quote {
                        i += 1
                        break
                    }
                    if b == 0x0A, quote != 0x60 {
                        break
                    }
                    if b >= 0x80 { advanceBias(b) }
                    i += 1
                }
                let endU16 = i - utf16Bias
                if family == .json, quote == 0x22 {
                    var j = i
                    while j < n, buf[j] == 0x20 || buf[j] == 0x09 { j += 1 }
                    let kind: TokenKind = (j < n && buf[j] == 0x3A) ? .typeName : .string
                    spans.append(Span(lowerUTF16: startU16, upperUTF16: endU16, kind: kind))
                } else {
                    spans.append(Span(lowerUTF16: startU16, upperUTF16: endU16, kind: .string))
                }
                continue
            }

            // Attributes / preprocessor directives: @MainActor, #if, @decorator, PHP $var, Ruby :symbol
            if (c == 0x40
                || (c == 0x23 && (family == .swift || family == .cLike || family == .rust))
                || (c == 0x24 && family == .php)
                || (c == 0x3A && family == .ruby && (i == 0 || !isIdentContinueByte(buf[i - 1])))),
               i + 1 < n, isIdentStartByte(buf[i + 1])
            {
                let startU16 = i - utf16Bias
                i += 2
                while i < n, isIdentContinueByte(buf[i]) { i += 1 }
                spans.append(Span(lowerUTF16: startU16, upperUTF16: i - utf16Bias, kind: .attribute))
                continue
            }

            // Numbers
            if isDigitByte(c), (i == 0 || !isIdentContinueByte(buf[i - 1])) {
                let startU16 = i - utf16Bias
                i += 1
                while i < n, isNumberContinueByte(buf[i]) { i += 1 }
                spans.append(Span(lowerUTF16: startU16, upperUTF16: i - utf16Bias, kind: .number))
                continue
            }

            // Identifiers, keywords, YAML/TOML keys, and UpperCamelCase types
            if isIdentStartByte(c) {
                let start = i
                let startU16 = i - utf16Bias
                i += 1
                while i < n, isIdentContinueByte(buf[i]) || (family == .yaml && (buf[i] == 0x2D || buf[i] == 0x2E)) {
                    i += 1
                }
                let endU16 = i - utf16Bias
                if family == .yaml {
                    var j = i
                    while j < n, buf[j] == 0x20 || buf[j] == 0x09 { j += 1 }
                    if j < n, buf[j] == 0x3A || buf[j] == 0x3D {
                        spans.append(Span(lowerUTF16: startU16, upperUTF16: endU16, kind: .typeName))
                        continue
                    }
                }
                if keywordTable.contains(buf, start: start, end: i, lowercased: isSQL) {
                    spans.append(Span(lowerUTF16: startU16, upperUTF16: endU16, kind: .keyword))
                } else if family != .shell, family != .yaml, family != .json, family != .sql,
                          isUpperCamelTypeBytes(buf: buf, start: start, end: i)
                {
                    spans.append(Span(lowerUTF16: startU16, upperUTF16: endU16, kind: .typeName))
                }
                continue
            }

            i += 1
        }
        return spans
    }

    nonisolated private static func tokenizeMarkup(_ source: String) -> [Span] {
        let units = Array(source.utf16)
        let n = units.count
        var spans: [Span] = []
        var i = 0
        while i < n {
            if units[i] == 0x3C { // '<'
                // HTML/XML comment: <!-- ... -->
                if i + 3 < n, units[i + 1] == 0x21, units[i + 2] == 0x2D, units[i + 3] == 0x2D {
                    let start = i
                    i += 4
                    while i + 2 < n, !(units[i] == 0x2D && units[i + 1] == 0x2D && units[i + 2] == 0x3E) {
                        i += 1
                    }
                    i = min(n, i + 3)
                    spans.append(Span(lowerUTF16: start, upperUTF16: i, kind: .comment))
                    continue
                }
                // Tag start: <tag, </tag, <?xml, <!DOCTYPE
                var j = i + 1
                if j < n, units[j] == 0x2F || units[j] == 0x3F || units[j] == 0x21 { j += 1 }
                let nameStart = j
                while j < n, isIdentContinue(units[j]) || units[j] == 0x2D || units[j] == 0x3A { j += 1 }
                if j > nameStart {
                    spans.append(Span(lowerUTF16: nameStart, upperUTF16: j, kind: .keyword))
                }
                i = j
                // Inside tag: highlight attribute names and quoted values until '>'
                while i < n, units[i] != 0x3E {
                    let c = units[i]
                    if c == 0x22 || c == 0x27 {
                        let quote = c
                        let start = i
                        i += 1
                        while i < n, units[i] != quote { i += 1 }
                        if i < n { i += 1 }
                        spans.append(Span(lowerUTF16: start, upperUTF16: i, kind: .string))
                        continue
                    }
                    if isIdentStart(c) {
                        let start = i
                        i += 1
                        while i < n, isIdentContinue(units[i]) || units[i] == 0x2D || units[i] == 0x3A { i += 1 }
                        spans.append(Span(lowerUTF16: start, upperUTF16: i, kind: .attribute))
                        continue
                    }
                    i += 1
                }
                if i < n { i += 1 }
                continue
            }
            i += 1
        }
        return spans
    }

    nonisolated private static func tokenizeCSS(_ source: String) -> [Span] {
        let units = Array(source.utf16)
        let n = units.count
        var spans: [Span] = []
        var i = 0
        while i < n {
            let c = units[i]
            if c == 0x2F, i + 1 < n, units[i + 1] == 0x2A {
                let start = i
                i += 2
                while i + 1 < n, !(units[i] == 0x2A && units[i + 1] == 0x2F) { i += 1 }
                i = min(n, i + 2)
                spans.append(Span(lowerUTF16: start, upperUTF16: i, kind: .comment))
                continue
            }
            if c == 0x2F, i + 1 < n, units[i + 1] == 0x2F {
                let start = i
                i += 2
                while i < n, units[i] != 0x0A { i += 1 }
                spans.append(Span(lowerUTF16: start, upperUTF16: i, kind: .comment))
                continue
            }
            if c == 0x22 || c == 0x27 {
                let quote = c
                let start = i
                i += 1
                while i < n {
                    if units[i] == 0x5C, i + 1 < n { i += 2; continue }
                    if units[i] == quote { i += 1; break }
                    if units[i] == 0x0A { break }
                    i += 1
                }
                spans.append(Span(lowerUTF16: start, upperUTF16: i, kind: .string))
                continue
            }
            if c == 0x40, i + 1 < n, isIdentStart(units[i + 1]) {
                let start = i
                i += 2
                while i < n, isIdentContinue(units[i]) || units[i] == 0x2D { i += 1 }
                spans.append(Span(lowerUTF16: start, upperUTF16: i, kind: .keyword))
                continue
            }
            if c == 0x23, i + 1 < n, isIdentContinue(units[i + 1]) {
                let start = i
                i += 2
                while i < n, isIdentContinue(units[i]) || units[i] == 0x2D { i += 1 }
                spans.append(Span(lowerUTF16: start, upperUTF16: i, kind: .number))
                continue
            }
            if isDigit(c), (i == 0 || !isIdentContinue(units[i - 1])) {
                let start = i
                i += 1
                while i < n, isDigit(units[i]) || units[i] == 0x2E || units[i] == 0x25 || (units[i] >= 0x61 && units[i] <= 0x7A) {
                    i += 1
                }
                spans.append(Span(lowerUTF16: start, upperUTF16: i, kind: .number))
                continue
            }
            if isIdentStart(c) || (c == 0x2D && i + 1 < n && (units[i + 1] == 0x2D || isIdentStart(units[i + 1]))) {
                let start = i
                i += 1
                while i < n, isIdentContinue(units[i]) || units[i] == 0x2D { i += 1 }
                var j = i
                while j < n, units[j] == 0x20 || units[j] == 0x09 { j += 1 }
                if j < n, units[j] == 0x3A {
                    spans.append(Span(lowerUTF16: start, upperUTF16: i, kind: .typeName))
                }
                continue
            }
            i += 1
        }
        return spans
    }

    nonisolated private static func tokenizeINI(_ source: String) -> [Span] {
        let units = Array(source.utf16)
        let n = units.count
        var spans: [Span] = []
        var i = 0
        while i < n {
            let lineStart = i
            while i < n, units[i] != 0x0A { i += 1 }
            let lineEnd = i
            var p = lineStart
            while p < lineEnd, units[p] == 0x20 || units[p] == 0x09 { p += 1 }
            if p < lineEnd {
                let first = units[p]
                if first == 0x23 || first == 0x3B { // '#' or ';'
                    spans.append(Span(lowerUTF16: p, upperUTF16: lineEnd, kind: .comment))
                } else if first == 0x5B { // '[section]'
                    spans.append(Span(lowerUTF16: p, upperUTF16: lineEnd, kind: .typeName))
                } else {
                    var eq = p
                    while eq < lineEnd, units[eq] != 0x3D { eq += 1 }
                    if eq < lineEnd {
                        var keyEnd = eq
                        while keyEnd > p, units[keyEnd - 1] == 0x20 || units[keyEnd - 1] == 0x09 { keyEnd -= 1 }
                        if keyEnd > p {
                            spans.append(Span(lowerUTF16: p, upperUTF16: keyEnd, kind: .attribute))
                        }
                        var v = eq + 1
                        while v < lineEnd, units[v] == 0x20 || units[v] == 0x09 { v += 1 }
                        if v < lineEnd {
                            if units[v] == 0x22 || units[v] == 0x27 {
                                spans.append(Span(lowerUTF16: v, upperUTF16: lineEnd, kind: .string))
                            } else if isDigit(units[v]) {
                                spans.append(Span(lowerUTF16: v, upperUTF16: lineEnd, kind: .number))
                            } else {
                                let value = String(decoding: units[v..<lineEnd], as: UTF16.self).lowercased()
                                if value == "true" || value == "false" || value == "yes" || value == "no" {
                                    spans.append(Span(lowerUTF16: v, upperUTF16: lineEnd, kind: .keyword))
                                } else {
                                    spans.append(Span(lowerUTF16: v, upperUTF16: lineEnd, kind: .string))
                                }
                            }
                        }
                    }
                }
            }
            if i < n, units[i] == 0x0A { i += 1 }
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

    nonisolated private static func isDigitByte(_ b: UInt8) -> Bool { b >= 0x30 && b <= 0x39 }

    nonisolated private static func isIdentStartByte(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || b == 0x5F
    }

    nonisolated private static func isIdentContinueByte(_ b: UInt8) -> Bool {
        isIdentStartByte(b) || isDigitByte(b)
    }

    nonisolated private static func isNumberContinueByte(_ b: UInt8) -> Bool {
        isDigitByte(b) || b == 0x5F || b == 0x2E
            || (b >= 0x41 && b <= 0x46) || (b >= 0x61 && b <= 0x66)
            || b == 0x78 || b == 0x58 || b == 0x62 || b == 0x6F
    }

    nonisolated private static func isUpperCamelTypeBytes(buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Bool {
        guard end - start >= 2, buf[start] >= 0x41, buf[start] <= 0x5A else { return false }
        for idx in (start + 1)..<end where buf[idx] >= 0x61 && buf[idx] <= 0x7A {
            return true
        }
        return false
    }

    private nonisolated static let swiftKeywords: Set<String> = [
        "actor", "as", "async", "await", "break", "case", "catch", "class", "continue", "default",
        "defer", "do", "else", "enum", "extension", "fallthrough", "false", "fileprivate", "final",
        "for", "func", "guard", "if", "import", "in", "init", "inout", "internal", "is", "let",
        "mutating", "nil", "nonisolated", "open", "override", "private", "protocol", "public",
        "repeat", "return", "self", "Self", "some", "static", "struct", "super", "switch", "throw",
        "throws", "true", "try", "typealias", "var", "where", "while",
    ]
    private nonisolated static let pythonKeywords: Set<String> = [
        "and", "as", "assert", "async", "await", "break", "class", "continue", "def", "del", "elif",
        "else", "except", "False", "finally", "for", "from", "global", "if", "import", "in", "is",
        "lambda", "match", "None", "nonlocal", "not", "or", "pass", "raise", "return", "True", "try",
        "while", "with", "yield",
    ]
    private nonisolated static let javascriptKeywords: Set<String> = [
        "as", "async", "await", "break", "case", "catch", "class", "const", "continue", "default",
        "delete", "do", "else", "enum", "export", "extends", "false", "finally", "for", "from",
        "function", "if", "implements", "import", "in", "instanceof", "interface", "let", "new",
        "null", "of", "private", "protected", "public", "readonly", "return", "static", "super",
        "switch", "this", "throw", "true", "try", "type", "typeof", "undefined", "var", "void", "while",
    ]
    private nonisolated static let rustKeywords: Set<String> = [
        "as", "async", "await", "break", "const", "continue", "crate", "dyn", "else", "enum", "extern",
        "false", "fn", "for", "if", "impl", "in", "let", "loop", "match", "mod", "move", "mut", "pub",
        "ref", "return", "self", "Self", "static", "struct", "super", "trait", "true", "type",
        "unsafe", "use", "where", "while",
    ]
    private nonisolated static let goKeywords: Set<String> = [
        "break", "case", "chan", "const", "continue", "default", "defer", "else", "fallthrough",
        "false", "for", "func", "go", "goto", "if", "import", "interface", "map", "nil", "package",
        "range", "return", "select", "struct", "switch", "true", "type", "var",
    ]
    private nonisolated static let zigKeywords: Set<String> = [
        "align", "allowzero", "and", "anyframe", "anytype", "asm", "async", "await", "break", "catch",
        "comptime", "const", "continue", "defer", "else", "enum", "errdefer", "error", "export",
        "extern", "false", "fn", "for", "if", "inline", "linksection", "noalias", "nosuspend", "null",
        "or", "orelse", "packed", "pub", "resume", "return", "struct", "suspend", "switch", "test",
        "threadlocal", "true", "try", "undefined", "union", "unreachable", "var", "volatile", "while",
    ]
    private nonisolated static let cLikeKeywords: Set<String> = [
        "auto", "bool", "break", "case", "catch", "char", "class", "const", "constexpr", "continue",
        "default", "delete", "device", "do", "double", "else", "enum", "explicit", "extern", "false",
        "float", "for", "if", "inline", "int", "kernel", "long", "namespace", "new", "noexcept",
        "nullptr", "NULL", "override", "private", "protected", "public", "return", "short", "signed",
        "sizeof", "static", "struct", "switch", "template", "this", "thread", "threadgroup", "throw",
        "true", "try", "typedef", "typename", "union", "unsigned", "using", "virtual", "void", "while",
    ]
    private nonisolated static let shellKeywords: Set<String> = [
        "case", "do", "done", "elif", "else", "esac", "export", "fi", "for", "function", "if", "in",
        "local", "readonly", "return", "set", "shift", "then", "trap", "unset", "until", "while",
    ]
    private nonisolated static let jsonKeywords: Set<String> = ["true", "false", "null"]
    private nonisolated static let yamlKeywords: Set<String> = ["true", "false", "null", "yes", "no"]
    private nonisolated static let sqlKeywords: Set<String> = [
        "add", "all", "alter", "and", "as", "asc", "between", "by", "case", "create", "delete", "desc",
        "distinct", "drop", "else", "end", "exists", "false", "from", "group", "having", "in", "index",
        "inner", "insert", "into", "is", "join", "left", "like", "limit", "not", "null", "offset", "on",
        "or", "order", "outer", "primary", "right", "select", "set", "table", "then", "true", "union",
        "update", "values", "when", "where", "with",
    ]
    private nonisolated static let nixKeywords: Set<String> = [
        "assert", "builtins", "else", "false", "if", "import", "in", "inherit", "let", "null", "or",
        "rec", "then", "true", "with",
    ]
    private nonisolated static let rubyKeywords: Set<String> = [
        "alias", "and", "begin", "break", "case", "class", "def", "defined?", "do", "else", "elsif",
        "end", "ensure", "false", "for", "if", "in", "module", "next", "nil", "not", "or", "redo",
        "require", "require_relative", "rescue", "retry", "return", "self", "super", "then", "true",
        "undef", "unless", "until", "when", "while", "yield",
    ]
    private nonisolated static let luaKeywords: Set<String> = [
        "and", "break", "do", "else", "elseif", "end", "false", "for", "function", "goto", "if", "in",
        "local", "nil", "not", "or", "repeat", "return", "then", "true", "until", "while",
    ]
    private nonisolated static let phpKeywords: Set<String> = [
        "abstract", "and", "array", "as", "break", "callable", "case", "catch", "class", "clone",
        "const", "continue", "declare", "default", "do", "echo", "else", "elseif", "empty", "enum",
        "extends", "false", "final", "finally", "fn", "for", "foreach", "function", "global", "if",
        "implements", "include", "instanceof", "interface", "isset", "match", "namespace", "new", "null",
        "or", "private", "protected", "public", "readonly", "require", "return", "static", "switch",
        "throw", "trait", "true", "try", "unset", "use", "var", "while", "yield",
    ]
    private nonisolated static let hclKeywords: Set<String> = [
        "data", "dynamic", "else", "false", "for", "for_each", "if", "in", "locals", "module", "null",
        "output", "provider", "resource", "terraform", "true", "variable",
    ]
    private nonisolated static let emptyKeywords: Set<String> = []

    private nonisolated static let swiftKeywordTable = KeywordTable(swiftKeywords)
    private nonisolated static let pythonKeywordTable = KeywordTable(pythonKeywords)
    private nonisolated static let javascriptKeywordTable = KeywordTable(javascriptKeywords)
    private nonisolated static let rustKeywordTable = KeywordTable(rustKeywords)
    private nonisolated static let goKeywordTable = KeywordTable(goKeywords)
    private nonisolated static let zigKeywordTable = KeywordTable(zigKeywords)
    private nonisolated static let cLikeKeywordTable = KeywordTable(cLikeKeywords)
    private nonisolated static let shellKeywordTable = KeywordTable(shellKeywords)
    private nonisolated static let jsonKeywordTable = KeywordTable(jsonKeywords)
    private nonisolated static let yamlKeywordTable = KeywordTable(yamlKeywords)
    private nonisolated static let sqlKeywordTable = KeywordTable(sqlKeywords)
    private nonisolated static let nixKeywordTable = KeywordTable(nixKeywords)
    private nonisolated static let rubyKeywordTable = KeywordTable(rubyKeywords)
    private nonisolated static let luaKeywordTable = KeywordTable(luaKeywords)
    private nonisolated static let phpKeywordTable = KeywordTable(phpKeywords)
    private nonisolated static let hclKeywordTable = KeywordTable(hclKeywords)
    private nonisolated static let emptyKeywordTable = KeywordTable(emptyKeywords)

    nonisolated private static func keywordTable(for family: Family) -> KeywordTable {
        switch family {
        case .swift: swiftKeywordTable
        case .python: pythonKeywordTable
        case .javascript: javascriptKeywordTable
        case .rust: rustKeywordTable
        case .go: goKeywordTable
        case .zig: zigKeywordTable
        case .cLike: cLikeKeywordTable
        case .shell: shellKeywordTable
        case .json: jsonKeywordTable
        case .yaml: yamlKeywordTable
        case .sql: sqlKeywordTable
        case .nix: nixKeywordTable
        case .ruby: rubyKeywordTable
        case .lua: luaKeywordTable
        case .php: phpKeywordTable
        case .hcl: hclKeywordTable
        case .diff, .markup, .css, .ini: emptyKeywordTable
        }
    }
}

struct ChatMarkdownTableView: View {
    @Environment(\.agentDisplayDensity) private var density
    @Environment(\.chatFonts) private var chatFonts
    @Environment(\.chatFont) private var chatFont
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    @Environment(\.chatFileOpener) private var fileOpener
    @Environment(\.themeColors) private var themeColors
    let table: ChatMarkdownBlock.Table
    @ScaledMetric(relativeTo: .subheadline) private var minimumColumnWidth: CGFloat = 112
    @Environment(\.chatImageOpener) private var imageOpener
    @Environment(\.chatMarkdownReadsAsOne) private var readsAsOne
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled

    @ViewBuilder
    var body: some View {
        let isVoiceOverRunning = voiceOverEnabled || UIAccessibility.isVoiceOverRunning
        if !table.hasAnyLinks, !isVoiceOverRunning {
            ChatMarkdownNativeTableView(
                table: table,
                typography: ChatMarkdownNativeTypography.make(
                    chatFonts: chatFonts,
                    reading: chatFonts.reading,
                    chatFont: chatFont,
                    colorScheme: colorScheme,
                    density: density,
                    themeColors: themeColors,
                    displayScale: displayScale,
                    isMuted: false,
                    usesFootnoteScale: false,
                    minimumColumnWidth: minimumColumnWidth))
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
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

    struct Cache {
        var width: CGFloat = -1
        var heights: [CGFloat] = []
    }

    func makeCache(subviews: Subviews) -> Cache {
        Cache()
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.width = -1
        cache.heights.removeAll(keepingCapacity: true)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let width = max(proposal.width ?? 0, CGFloat(columns) * minimumColumnWidth)
        let heights = rowHeights(width: width, subviews: subviews, cache: &cache)
        return CGSize(width: width, height: heights.reduce(0, +))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        guard columns > 0 else { return }
        let width = bounds.width / CGFloat(columns)
        let heights = rowHeights(width: bounds.width, subviews: subviews, cache: &cache)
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

    private func rowHeights(width: CGFloat, subviews: Subviews, cache: inout Cache) -> [CGFloat] {
        guard columns > 0 else { return [] }
        if abs(cache.width - width) < 0.25, !cache.heights.isEmpty {
            return cache.heights
        }
        let cellProposal = ProposedViewSize(width: width / CGFloat(columns), height: nil)
        let computed = stride(from: 0, to: subviews.count, by: columns).map { start in
            subviews[start..<min(start + columns, subviews.count)]
                .map { $0.sizeThatFits(cellProposal).height }.max() ?? 0
        }
        cache.width = width
        cache.heights = computed
        return computed
    }
}

// MARK: - Native UIKit Markdown Rendering

struct ChatMarkdownNativeStyleKey: Hashable, Sendable {
    let size: DynamicTypeSize
    let percent: Int
    let reading: ChatReadingStyle
    let chatFont: ChatFontOption
    let colorScheme: ColorScheme
    let isMuted: Bool
    let usesFootnoteScale: Bool
    let inlineCodeRGBA: UInt64
    let canOpenImages: Bool
    let canOpenFiles: Bool
}

struct ChatMarkdownNativeTypography: Equatable, Sendable {
    let size: DynamicTypeSize
    let percent: Int
    let reading: ChatReadingStyle
    let chatFont: ChatFontOption
    let colorScheme: ColorScheme
    let density: AgentDisplayDensity
    let themeColors: ThemeColors
    let displayScale: CGFloat
    let isMuted: Bool
    let usesFootnoteScale: Bool
    let nextLineGap: CGFloat
    let blankLineGap: CGFloat
    let aboveHeadingGap: CGFloat
    let belowHeadingGap: CGFloat
    let standardIndent: CGFloat
    let minimumColumnWidth: CGFloat
    let canOpenImages: Bool
    let canOpenFiles: Bool
    /// Resolved once here: it names every prepared block, and its inline code
    /// color takes a UIKit color resolution.
    let styleKey: ChatMarkdownNativeStyleKey

    init(
        size: DynamicTypeSize, percent: Int, reading: ChatReadingStyle, chatFont: ChatFontOption,
        colorScheme: ColorScheme, density: AgentDisplayDensity, themeColors: ThemeColors, displayScale: CGFloat,
        isMuted: Bool, usesFootnoteScale: Bool, nextLineGap: CGFloat, blankLineGap: CGFloat,
        aboveHeadingGap: CGFloat, belowHeadingGap: CGFloat, standardIndent: CGFloat, minimumColumnWidth: CGFloat,
        canOpenImages: Bool = false, canOpenFiles: Bool = false
    ) {
        self.size = size
        self.percent = percent
        self.reading = reading
        self.chatFont = chatFont
        self.colorScheme = colorScheme
        self.density = density
        self.themeColors = themeColors
        self.displayScale = displayScale
        self.isMuted = isMuted
        self.usesFootnoteScale = usesFootnoteScale
        self.nextLineGap = nextLineGap
        self.blankLineGap = blankLineGap
        self.aboveHeadingGap = aboveHeadingGap
        self.belowHeadingGap = belowHeadingGap
        self.standardIndent = standardIndent
        self.minimumColumnWidth = minimumColumnWidth
        self.canOpenImages = canOpenImages
        self.canOpenFiles = canOpenFiles
        styleKey = ChatMarkdownNativeStyleKey(
            size: size,
            percent: percent,
            reading: reading,
            chatFont: chatFont,
            colorScheme: colorScheme,
            isMuted: isMuted,
            usesFootnoteScale: usesFootnoteScale,
            inlineCodeRGBA: Self.resolvedRGBA(of: themeColors.inlineCode, colorScheme: colorScheme),
            canOpenImages: canOpenImages,
            canOpenFiles: canOpenFiles)
    }

    /// What `ChatMarkdownView` reads from its environment, from a cell's
    /// traits instead, with the same metrics.
    init(traits: UITraitCollection, isMuted: Bool, canOpenImages: Bool, canOpenFiles: Bool) {
        let body = UIFontMetrics(forTextStyle: .body)
        func scaled(_ value: CGFloat) -> CGFloat { body.scaledValue(for: value, compatibleWith: traits) }
        self.init(
            size: DynamicTypeSize(traits.preferredContentSizeCategory) ?? .large,
            percent: traits[ChatPercentTrait.self],
            reading: traits[ChatReadingTrait.self],
            chatFont: traits.chatFont,
            colorScheme: traits.userInterfaceStyle == .dark ? .dark : .light,
            density: traits[ChatDensityTrait.self],
            themeColors: .system,
            displayScale: traits.displayScale,
            isMuted: isMuted,
            usesFootnoteScale: false,
            nextLineGap: scaled(4),
            blankLineGap: scaled(16),
            aboveHeadingGap: scaled(24),
            belowHeadingGap: scaled(12),
            standardIndent: scaled(18),
            minimumColumnWidth: UIFontMetrics(forTextStyle: .subheadline).scaledValue(for: 112, compatibleWith: traits),
            canOpenImages: canOpenImages,
            canOpenFiles: canOpenFiles)
    }

    static func make(
        chatFonts: ChatSemanticFonts,
        reading: ChatReadingStyle,
        chatFont: ChatFontOption,
        colorScheme: ColorScheme,
        density: AgentDisplayDensity,
        themeColors: ThemeColors,
        displayScale: CGFloat,
        isMuted: Bool,
        usesFootnoteScale: Bool,
        nextLineGap: CGFloat = 4,
        blankLineGap: CGFloat = 16,
        aboveHeadingGap: CGFloat = 24,
        belowHeadingGap: CGFloat = 12,
        standardIndent: CGFloat = 18,
        minimumColumnWidth: CGFloat = 112,
        canOpenImages: Bool = false,
        canOpenFiles: Bool = false
    ) -> ChatMarkdownNativeTypography {
        ChatMarkdownNativeTypography(
            size: chatFonts.size,
            percent: chatFonts.percent,
            reading: reading,
            chatFont: chatFont,
            colorScheme: colorScheme,
            density: density,
            themeColors: themeColors,
            displayScale: displayScale,
            isMuted: isMuted,
            usesFootnoteScale: usesFootnoteScale,
            nextLineGap: nextLineGap,
            blankLineGap: blankLineGap,
            aboveHeadingGap: aboveHeadingGap,
            belowHeadingGap: belowHeadingGap,
            standardIndent: standardIndent,
            minimumColumnWidth: minimumColumnWidth,
            canOpenImages: canOpenImages,
            canOpenFiles: canOpenFiles)
    }

    static func indent(for reading: ChatReadingStyle, standardIndent: CGFloat) -> CGFloat {
        reading == .inherited ? standardIndent : standardIndent * 2 / 3
    }

    var indent: CGFloat {
        Self.indent(for: reading, standardIndent: standardIndent)
    }

    var gapFactor: CGFloat {
        (usesFootnoteScale || reading != .inherited) ? 0.55 : 1
    }

    var hairline: CGFloat {
        1 / max(displayScale, 1)
    }

    var listMarkerSpacing: CGFloat {
        reading == .inherited ? 6 : 3
    }

    static func gap(
        before block: ChatMarkdownBlock,
        previous: ChatMarkdownBlock?,
        factor: CGFloat,
        nextLineGap: CGFloat,
        blankLineGap: CGFloat,
        aboveHeadingGap: CGFloat,
        belowHeadingGap: CGFloat
    ) -> CGFloat {
        guard let previous else { return 0 }
        guard block.blankLineBefore else { return factor * nextLineGap }
        if case .heading = previous.kind {
            return factor * belowHeadingGap
        }
        if case .heading = block.kind {
            return factor * aboveHeadingGap
        }
        return factor * blankLineGap
    }

    func gap(before index: Int, in blocks: [ChatMarkdownBlock]) -> CGFloat {
        guard index > 0 else { return 0 }
        return Self.gap(
            before: blocks[index],
            previous: blocks[index - 1],
            factor: gapFactor,
            nextLineGap: nextLineGap,
            blankLineGap: blankLineGap,
            aboveHeadingGap: aboveHeadingGap,
            belowHeadingGap: belowHeadingGap)
    }

    private static func resolvedRGBA(of color: Color, colorScheme: ColorScheme) -> UInt64 {
        let traits = UITraitCollection(userInterfaceStyle: colorScheme == .dark ? .dark : .light)
        let resolved = UIColor(color).resolvedColor(with: traits)
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        resolved.getRed(&r, green: &g, blue: &b, alpha: &a)
        let rb = UInt64(max(0, min(255, Int((r * 255).rounded()))))
        let gb = UInt64(max(0, min(255, Int((g * 255).rounded()))))
        let bb = UInt64(max(0, min(255, Int((b * 255).rounded()))))
        let ab = UInt64(max(0, min(255, Int((a * 255).rounded()))))
        return (rb << 24) | (gb << 16) | (bb << 8) | ab
    }
}

@MainActor
final class ChatMarkdownNativeFontPack {
    let body: UIFont
    let listMarker: UIFont
    let taskSymbol: UIFont
    let heading1: UIFont
    let heading2: UIFont
    let heading3: UIFont
    let tableHeader: UIFont
    let tableBody: UIFont
    let codeBody: UIFont
    let codeHeaderLang: UIFont
    let codeHeaderCopy: UIFont
    let reading: ChatReadingStyle
    let inlineCodeReadingRegular: UIFont?
    let inlineCodeReadingBold: UIFont?
    let primaryColor: UIColor
    let secondaryColor: UIColor
    let inlineCodeColor: UIColor
    let linkColor: UIColor
    let canOpenImages: Bool
    let canOpenFiles: Bool

    static let leftParagraphStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.alignment = .left
        style.lineBreakMode = .byWordWrapping
        return style
    }()

    static let centerParagraphStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineBreakMode = .byWordWrapping
        return style
    }()

    static let rightParagraphStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.alignment = .right
        style.lineBreakMode = .byWordWrapping
        return style
    }()

    static func paragraphStyle(for alignment: ChatMarkdownBlock.Table.Alignment) -> NSParagraphStyle {
        switch alignment {
        case .left: leftParagraphStyle
        case .center: centerParagraphStyle
        case .right: rightParagraphStyle
        }
    }

    init(typography: ChatMarkdownNativeTypography) {
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(typography.size))
        let reading = typography.reading
        let percent = typography.percent
        let design = Self.uiDesign(for: typography.chatFont)

        self.reading = reading
        let bodyStyle: UIFont.TextStyle =
            typography.usesFootnoteScale ? .footnote : (reading == .proportional ? .subheadline : .body)
        self.body = Self.resolveFont(
            style: bodyStyle, weight: nil, monospaced: false, monospacedDigits: false,
            reading: reading, design: design, traits: traits, percent: percent)
        self.listMarker = Self.resolveFont(
            style: bodyStyle, weight: nil, monospaced: false, monospacedDigits: true,
            reading: reading, design: design, traits: traits, percent: percent)
        self.taskSymbol = Self.resolveFont(
            style: .subheadline, weight: nil, monospaced: false, monospacedDigits: false,
            reading: reading, design: design, traits: traits, percent: percent)

        if typography.usesFootnoteScale {
            let h12 = Self.resolveFont(
                style: .subheadline, weight: .bold, monospaced: false, monospacedDigits: false,
                reading: reading, design: design, traits: traits, percent: percent)
            let h3 = Self.resolveFont(
                style: .footnote, weight: .bold, monospaced: false, monospacedDigits: false,
                reading: reading, design: design, traits: traits, percent: percent)
            self.heading1 = h12
            self.heading2 = h12
            self.heading3 = h3
        } else {
            self.heading1 = Self.resolveFont(
                style: .title2, weight: .bold, monospaced: false, monospacedDigits: false,
                reading: reading, design: design, traits: traits, percent: percent)
            self.heading2 = Self.resolveFont(
                style: .title3, weight: .bold, monospaced: false, monospacedDigits: false,
                reading: reading, design: design, traits: traits, percent: percent)
            self.heading3 = Self.resolveFont(
                style: reading == .proportional ? .subheadline : .body, weight: .bold,
                monospaced: false, monospacedDigits: false,
                reading: reading, design: design, traits: traits, percent: percent)
        }

        self.tableHeader = Self.resolveFont(
            style: .subheadline, weight: .semibold, monospaced: false, monospacedDigits: false,
            reading: reading, design: design, traits: traits, percent: percent)
        self.tableBody = Self.resolveFont(
            style: .subheadline, weight: nil, monospaced: false, monospacedDigits: false,
            reading: reading, design: design, traits: traits, percent: percent)
        self.codeBody = Self.resolveFont(
            style: .footnote, weight: nil, monospaced: true, monospacedDigits: false,
            reading: reading, design: design, traits: traits, percent: percent)
        self.codeHeaderLang = Self.resolveFont(
            style: .caption2, weight: .medium, monospaced: true, monospacedDigits: false,
            reading: reading, design: design, traits: traits, percent: percent)
        self.codeHeaderCopy = Self.resolveFont(
            style: .caption2, weight: .medium, monospaced: false, monospacedDigits: false,
            reading: reading, design: design, traits: traits, percent: percent)

        if reading != .inherited {
            let refBody = reading.uiFont(for: .body, traits: traits, percent: percent)
            let codeSize = refBody.pointSize * 0.9
            if case .terminal = reading {
                let regular = refBody.withSize(codeSize)
                self.inlineCodeReadingRegular = regular
                self.inlineCodeReadingBold = Self.applyingTraits(to: regular, bold: true, italic: false, monospaced: false)
            } else {
                self.inlineCodeReadingRegular = UIFont.monospacedSystemFont(ofSize: codeSize, weight: .regular)
                self.inlineCodeReadingBold = UIFont.monospacedSystemFont(ofSize: codeSize, weight: .bold)
            }
        } else {
            self.inlineCodeReadingRegular = nil
            self.inlineCodeReadingBold = nil
        }

        self.primaryColor = typography.isMuted ? .secondaryLabel : .label
        self.secondaryColor = .secondaryLabel
        self.inlineCodeColor = UIColor(typography.themeColors.inlineCode)
        self.linkColor = .link
        self.canOpenImages = typography.canOpenImages
        self.canOpenFiles = typography.canOpenFiles
    }

    func headingFont(_ level: Int) -> UIFont {
        switch level {
        case 1: heading1
        case 2: heading2
        default: heading3
        }
    }

    func attributedString(
        runs: [ChatMarkdownBlockPayload.Run],
        plainText: String,
        hasAnyInlineIntent: Bool,
        hasAnyLinks: Bool = false,
        enablesImageSymbols: Bool = true,
        baseFont: UIFont,
        baseColor: UIColor,
        paragraphStyle: NSParagraphStyle = ChatMarkdownNativeFontPack.leftParagraphStyle
    ) -> NSAttributedString {
        if !hasAnyInlineIntent && !hasAnyLinks {
            return NSAttributedString(
                string: plainText,
                attributes: [
                    .font: baseFont,
                    .foregroundColor: baseColor,
                    .paragraphStyle: paragraphStyle,
                ])
        }
        let result = NSMutableAttributedString()
        var previousImagePath: String?
        for run in runs {
            let isStrong = run.intent.contains(.stronglyEmphasized)
            let isEm = run.intent.contains(.emphasized)
            let isCode = run.intent.contains(.code)
            let isStrike = run.intent.contains(.strikethrough)
            let imagePath = canOpenImages ? run.imagePath : nil
            let linkURL = imagePath == nil
                ? (hasAnyLinks && canOpenFiles ? run.fileLink : nil) ?? run.link
                : run.imageLink
            var attributes: [NSAttributedString.Key: Any] = [
                .paragraphStyle: paragraphStyle,
            ]
            let pieceText: String
            if isCode {
                if reading != .inherited, let regCode = inlineCodeReadingRegular, let boldCode = inlineCodeReadingBold {
                    pieceText = run.wrappedCode ?? run.text
                    let codeBase = isStrong ? boldCode : regCode
                    attributes[.font] = isEm
                        ? Self.applyingTraits(to: codeBase, bold: false, italic: true, monospaced: false)
                        : codeBase
                    attributes[.foregroundColor] = linkURL == nil ? inlineCodeColor : linkColor
                    if linkURL == nil {
                        attributes[.backgroundColor] = ChatVisualStyle.inlineCodeBackgroundUIColor
                    }
                } else {
                    pieceText = run.text
                    attributes[.font] = Self.applyingTraits(
                        to: baseFont, bold: isStrong, italic: isEm, monospaced: true)
                    attributes[.foregroundColor] = linkURL == nil ? baseColor : linkColor
                    if imagePath == nil {
                        attributes[.backgroundColor] = UIColor.tertiarySystemFill
                    }
                }
            } else {
                pieceText = run.text
                attributes[.font] = (isStrong || isEm)
                    ? Self.applyingTraits(to: baseFont, bold: isStrong, italic: isEm, monospaced: false)
                    : baseFont
                attributes[.foregroundColor] = linkURL == nil ? baseColor : linkColor
            }
            if let linkURL {
                attributes[.link] = linkURL
            }
            if isStrike {
                attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            if let script = run.script {
                let runFont = (attributes[.font] as? UIFont) ?? baseFont
                let scriptSize = max(9, (runFont.pointSize * 0.72).rounded())
                attributes[.font] = runFont.withSize(scriptSize)
                switch script {
                case .superscript:
                    attributes[.baselineOffset] = (runFont.pointSize * 0.34).rounded()
                case .subscriptLevel:
                    attributes[.baselineOffset] = -(runFont.pointSize * 0.18).rounded()
                }
            }
            if enablesImageSymbols, let imagePath, imagePath != previousImagePath, let linkURL {
                let symbol = ChatImageLink.mediaKind(for: imagePath) == .video ? "film" : "photo"
                let config = UIImage.SymbolConfiguration(font: baseFont)
                if let image = UIImage(systemName: symbol, withConfiguration: config)?
                    .withTintColor(linkColor, renderingMode: .alwaysOriginal)
                {
                    let attachment = NSTextAttachment()
                    attachment.image = image
                    let size = image.size
                    attachment.bounds = CGRect(
                        x: 0,
                        y: ((baseFont.capHeight - size.height) / 2).rounded(),
                        width: size.width,
                        height: size.height)
                    let symbolAttr = NSMutableAttributedString(attachment: attachment)
                    symbolAttr.append(NSAttributedString(string: "\u{00A0}"))
                    symbolAttr.addAttributes([
                        .font: baseFont,
                        .foregroundColor: linkColor,
                        .link: linkURL,
                        .paragraphStyle: paragraphStyle,
                    ], range: NSRange(location: 0, length: symbolAttr.length))
                    result.append(symbolAttr)
                }
            }
            previousImagePath = imagePath
            result.append(NSAttributedString(string: pieceText, attributes: attributes))
        }
        return result
    }

    private static func uiDesign(for option: ChatFontOption) -> UIFontDescriptor.SystemDesign {
        switch option {
        case .system: .default
        case .rounded: .rounded
        case .serif: .serif
        case .monospaced: .monospaced
        }
    }

    private static func resolveFont(
        style: UIFont.TextStyle,
        weight: UIFont.Weight?,
        monospaced: Bool,
        monospacedDigits: Bool,
        reading: ChatReadingStyle,
        design: UIFontDescriptor.SystemDesign,
        traits: UITraitCollection,
        percent: Int
    ) -> UIFont {
        if case .terminal = reading {
            let base = reading.uiFont(for: style, traits: traits, percent: percent)
            var descriptor = base.fontDescriptor
            if let weight {
                if weight == .bold, let boldDesc = descriptor.withSymbolicTraits(descriptor.symbolicTraits.union(.traitBold)) {
                    descriptor = boldDesc
                } else {
                    descriptor = descriptor.addingAttributes([
                        .traits: [UIFontDescriptor.TraitKey.weight: weight.rawValue],
                    ])
                }
            }
            return UIFont(descriptor: descriptor, size: base.pointSize)
        }
        let preferred = UIFont.preferredFont(forTextStyle: style, compatibleWith: traits)
        let pointSize = preferred.pointSize * CGFloat(percent) / 100
        let chosenDesign: UIFontDescriptor.SystemDesign = monospaced ? .monospaced : design
        var descriptor = preferred.fontDescriptor.withDesign(chosenDesign) ?? preferred.fontDescriptor
        if let weight {
            if weight == .bold {
                if let boldDesc = descriptor.withSymbolicTraits(descriptor.symbolicTraits.union(.traitBold)) {
                    descriptor = boldDesc
                }
            } else {
                descriptor = descriptor.addingAttributes([
                    .traits: [UIFontDescriptor.TraitKey.weight: weight.rawValue],
                ])
            }
        }
        if monospacedDigits {
            descriptor = descriptor.addingAttributes([
                .featureSettings: [[
                    UIFontDescriptor.FeatureKey.type: kNumberSpacingType,
                    UIFontDescriptor.FeatureKey.selector: kMonospacedNumbersSelector,
                ]],
            ])
        }
        return UIFont(descriptor: descriptor, size: pointSize)
    }

    private static func applyingTraits(
        to font: UIFont,
        bold: Bool,
        italic: Bool,
        monospaced: Bool
    ) -> UIFont {
        var descriptor = font.fontDescriptor
        if monospaced, let mono = descriptor.withDesign(.monospaced) {
            descriptor = mono
        }
        var symbolic = descriptor.symbolicTraits
        if bold { symbolic.insert(.traitBold) }
        if italic { symbolic.insert(.traitItalic) }
        if let updated = descriptor.withSymbolicTraits(symbolic) {
            descriptor = updated
        }
        return UIFont(descriptor: descriptor, size: font.pointSize)
    }
}

/// Markdown blocks as VoiceOver reads them.
enum ChatMarkdownSpeech {
    static func label(for blocks: [ChatMarkdownBlock]) -> String {
        blocks.map { label(for: $0) }.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    static func label(for block: ChatMarkdownBlock) -> String {
        switch block.kind {
        case .listItem(let marker):
            guard let task = taskLabel(for: marker) else { return block.text }
            return joined([task, String(block.content.characters)])
        case .code(let language):
            return joined([language ?? "", block.text])
        case .table:
            guard let table = block.table else { return block.text }
            return rows(of: table).map { joined($0.map(\.label)) }.joined(separator: "\n")
        default:
            return block.text
        }
    }

    static func taskLabel(for marker: String) -> String? {
        switch marker {
        case ChatMarkdownBlock.openTask:
            String(localized: "Unchecked", comment: "VoiceOver: a task in a message's or description's checklist that is not done.")
        case ChatMarkdownBlock.doneTask:
            String(localized: "Checked", comment: "VoiceOver: a task in a message's or description's checklist that is done.")
        default:
            nil
        }
    }

    struct Cell {
        let row: Int
        let column: Int
        let label: String
    }

    /// A value is read after its column's name ("Route, exec"), as a data
    /// table's cells are, so the header row, which those names repeat, is
    /// left out. A table of only a header row reads it as text.
    static func rows(of table: ChatMarkdownBlock.Table) -> [[Cell]] {
        func text(_ row: Int, _ column: Int) -> String {
            guard table.rows[row].indices.contains(column) else { return "" }
            return String(table.rows[row][column].characters).trimmingCharacters(in: .whitespaces)
        }
        return ((table.rows.count > 1 ? 1 : 0)..<table.rows.count).map { row in
            table.columns.indices.compactMap { column in
                let value = text(row, column)
                guard !value.isEmpty else { return nil }
                return Cell(row: row, column: column, label: row == 0 ? value : joined([text(0, column), value]))
            }
        }
    }

    /// The links a block holds, in reading order. One link can span several
    /// runs, as one with a bold word does.
    static func links(
        in block: ChatMarkdownBlock, opensImages: Bool, opensFiles: Bool
    ) -> [(title: String, url: URL)] {
        guard block.hasAnyLinks else { return [] }
        return links(
            in: [block.content] + (block.table?.rows.flatMap { $0 } ?? []),
            opensImages: opensImages, opensFiles: opensFiles)
    }

    static func links(
        in contents: [AttributedString], opensImages: Bool, opensFiles: Bool
    ) -> [(title: String, url: URL)] {
        var links: [(title: String, url: URL)] = []
        for content in contents {
            var previous: URL?
            for run in ChatMarkdownBlockPayload.runs(of: content) {
                let url = (opensImages ? run.imageLink : nil) ?? (opensFiles ? run.fileLink : nil) ?? run.link
                defer { previous = url }
                guard let url else { continue }
                if url == previous {
                    links[links.count - 1].title += run.text
                } else {
                    links.append((run.text, url))
                }
            }
        }
        return links
    }

    /// What a message read as one element still offers from inside it. Images
    /// are left to the element, which names each of a message's once.
    @MainActor
    static func innerActions(
        of blocks: [ChatMarkdownBlock], linkActions: ChatMarkdownLinkActions
    ) -> [(name: String, perform: @MainActor () -> Void)] {
        blocks.flatMap { block in
            var actions: [(name: String, perform: @MainActor () -> Void)] =
                links(in: block, opensImages: false, opensFiles: linkActions.fileOpener != nil).map { link in
                    (link.title, { _ = linkActions.handle(link.url) })
                }
            if case .code = block.kind {
                actions.append((String(localized: "Copy code"), { ChatMarkdownView.copyCodeToPasteboard(block.text) }))
            }
            return actions
        }
    }

    private static func joined(_ parts: [String]) -> String {
        parts.filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

/// What drawing a block needs from its parsed text, worked out off the main
/// actor by `ChatRowBuilder`: a code block's tokens, and the runs of styled or
/// linked text and of a table's cells. Plain values only; fonts and colors
/// are applied on the main actor.
struct ChatMarkdownBlockPayload: Sendable {
    struct Run: Sendable {
        let text: String
        /// Inline code with its break controls, as the reading styles draw it.
        let wrappedCode: String?
        let intent: InlinePresentationIntent
        let script: ChatMathScript?
        let link: URL?
        let fileLink: URL?
        let imagePath: String?
        let imageLink: URL?
    }

    struct Cell: Sendable {
        let text: String
        let hasInlineIntent: Bool
        let hasLinks: Bool
        let runs: [Run]
    }

    let codeSpans: [ChatCodeSyntaxHighlighter.Span]
    let runs: [Run]
    let cells: [[Cell]]

    nonisolated init(_ block: ChatMarkdownBlock) {
        if case .code(let language) = block.kind {
            codeSpans = ChatCodeSyntaxHighlighter.highlightSpans(block.text, language: language)
            runs = []
            cells = []
            return
        }
        codeSpans = []
        runs = block.hasAnyInlineIntent || block.hasAnyLinks ? Self.runs(of: block.content) : []
        cells = block.table.map(Self.cells) ?? []
    }

    nonisolated static func cells(of table: ChatMarkdownBlock.Table) -> [[Cell]] {
        table.rows.map { $0.map(cell) }
    }

    nonisolated static func runs(of content: AttributedString) -> [Run] {
        ChatFileLink.enabling(in: content, enabled: true).runs.map { run in
            let text = String(content[run.range].characters)
            let intent = run.inlinePresentationIntent ?? []
            let isFile = run[ChatFileLink.self] != nil
            let imagePath = run[ChatImageLink.PathAttribute.self]
            return Run(
                text: text,
                wrappedCode: intent.contains(.code) ? ChatMarkdownView.wrappingInlineCode(text) : nil,
                intent: intent,
                script: run[ChatMathScriptAttribute.self],
                link: isFile ? nil : run.link,
                fileLink: isFile ? run.link : nil,
                imagePath: imagePath,
                imageLink: imagePath.flatMap { ChatImageLink.url(for: $0, title: run[ChatImageLink.TitleAttribute.self]) })
        }
    }

    private nonisolated static func cell(_ content: AttributedString) -> Cell {
        let runs = runs(of: content)
        return Cell(
            text: String(content.characters),
            hasInlineIntent: runs.contains { !$0.intent.isEmpty || $0.script != nil },
            hasLinks: runs.contains { $0.link != nil || $0.fileLink != nil || $0.imagePath != nil },
            runs: runs)
    }
}

struct ChatMarkdownNativePreparedTableCell {
    let text: NSAttributedString
    let singleLineCandidate: Bool
}

struct ChatMarkdownNativePreparedTable {
    let columns: [ChatMarkdownBlock.Table.Alignment]
    let rows: [[ChatMarkdownNativePreparedTableCell]]
    let headerLineHeight: CGFloat
    let bodyLineHeight: CGFloat

    @MainActor
    static func build(
        from cells: [[ChatMarkdownBlockPayload.Cell]],
        columns: [ChatMarkdownBlock.Table.Alignment],
        fonts: ChatMarkdownNativeFontPack
    ) -> ChatMarkdownNativePreparedTable {
        let empty = ChatMarkdownBlockPayload.Cell(text: "", hasInlineIntent: false, hasLinks: false, runs: [])
        let rows = cells.enumerated().map { rowIndex, row in
            columns.enumerated().map { column, alignment in
                let cell = row.indices.contains(column) ? row[column] : empty
                return ChatMarkdownNativePreparedTableCell(
                    text: fonts.attributedString(
                        runs: cell.runs,
                        plainText: cell.text,
                        hasAnyInlineIntent: cell.hasInlineIntent,
                        hasAnyLinks: cell.hasLinks,
                        baseFont: rowIndex == 0 ? fonts.tableHeader : fonts.tableBody,
                        baseColor: .label,
                        paragraphStyle: ChatMarkdownNativeFontPack.paragraphStyle(for: alignment)),
                    singleLineCandidate: !cell.text.contains("\n") && cell.text.utf16.count <= 90)
            }
        }
        return ChatMarkdownNativePreparedTable(
            columns: columns,
            rows: rows,
            headerLineHeight: ceil(fonts.tableHeader.lineHeight),
            bodyLineHeight: ceil(fonts.tableBody.lineHeight))
    }
}

enum ChatMarkdownNativePreparedBlock {
    case text(NSAttributedString, singleLineCandidate: Bool, fallbackLineHeight: CGFloat)
    case listItem(
        marker: NSAttributedString,
        markerSize: CGSize,
        body: NSAttributedString,
        singleLineCandidate: Bool,
        fallbackLineHeight: CGFloat)
    case code(NSAttributedString, measuredSize: CGSize, headerLanguage: String?)
    case table(ChatMarkdownNativePreparedTable)
    case thematicBreak

    @MainActor
    static func build(
        from block: ChatMarkdownBlock,
        payload: ChatMarkdownBlockPayload? = nil,
        fonts: ChatMarkdownNativeFontPack
    ) -> ChatMarkdownNativePreparedBlock {
        let payload = payload ?? ChatMarkdownBlockPayload(block)
        let baseColor = block.quoteDepth > 0 ? fonts.secondaryColor : fonts.primaryColor
        switch block.kind {
        case .paragraph:
            let paragraphFont = block.isDisplayMath
                ? fonts.body.withSize(fonts.body.pointSize + 1)
                : fonts.body
            let paragraphStyle = block.isDisplayMath
                ? ChatMarkdownNativeFontPack.paragraphStyle(for: .center)
                : ChatMarkdownNativeFontPack.leftParagraphStyle
            let attr = fonts.attributedString(
                runs: payload.runs,
                plainText: block.text,
                hasAnyInlineIntent: block.hasAnyInlineIntent,
                hasAnyLinks: block.hasAnyLinks,
                baseFont: paragraphFont,
                baseColor: baseColor,
                paragraphStyle: paragraphStyle)
            let single = !block.isDisplayMath && !block.text.contains("\n") && block.text.utf16.count <= 90
            return .text(attr, singleLineCandidate: single, fallbackLineHeight: ceil(paragraphFont.lineHeight))

        case .heading(let level):
            let font = fonts.headingFont(level)
            let attr = fonts.attributedString(
                runs: payload.runs,
                plainText: block.text,
                hasAnyInlineIntent: block.hasAnyInlineIntent,
                hasAnyLinks: block.hasAnyLinks,
                baseFont: font,
                baseColor: baseColor)
            let single = !block.text.contains("\n") && block.text.utf16.count <= 90
            return .text(attr, singleLineCandidate: single, fallbackLineHeight: ceil(font.lineHeight))

        case .listItem(let marker):
            let taskSymbol: String? = switch marker {
            case ChatMarkdownBlock.openTask: "square"
            case ChatMarkdownBlock.doneTask: "checkmark.square"
            default: nil
            }
            let markerAttr: NSAttributedString
            if let taskSymbol,
                let image = UIImage(
                    systemName: taskSymbol,
                    withConfiguration: UIImage.SymbolConfiguration(font: fonts.taskSymbol))?
                    .withTintColor(.secondaryLabel, renderingMode: .alwaysOriginal)
            {
                let attachment = NSTextAttachment()
                attachment.image = image
                attachment.bounds = CGRect(
                    x: 0,
                    y: ((fonts.body.capHeight - image.size.height) / 2).rounded(),
                    width: image.size.width,
                    height: image.size.height)
                markerAttr = NSAttributedString(attachment: attachment)
            } else {
                markerAttr = NSAttributedString(
                    string: marker,
                    attributes: [
                        .font: fonts.listMarker,
                        .foregroundColor: UIColor.secondaryLabel,
                    ])
            }
            let rawMarkerSize = markerAttr.size()
            let markerSize = CGSize(width: ceil(rawMarkerSize.width), height: ceil(rawMarkerSize.height))
            let bodyPlain = String(block.content.characters)
            let bodyAttr = fonts.attributedString(
                runs: payload.runs,
                plainText: bodyPlain,
                hasAnyInlineIntent: block.hasAnyInlineIntent,
                hasAnyLinks: block.hasAnyLinks,
                baseFont: fonts.body,
                baseColor: baseColor)
            let single = !bodyPlain.contains("\n") && bodyPlain.utf16.count <= 90
            return .listItem(
                marker: markerAttr,
                markerSize: markerSize,
                body: bodyAttr,
                singleLineCandidate: single,
                fallbackLineHeight: ceil(fonts.body.lineHeight))

        case .code(let language):
            var highlighted: NSAttributedString = ChatCodeSyntaxHighlighter.attributedCode(
                block.text,
                spans: payload.codeSpans,
                font: fonts.codeBody,
                defaultColor: .label)
            let opensImages = fonts.canOpenImages && block.hasImageLinks
            let enablesFileLinks = fonts.canOpenFiles && block.hasFileLinks
            if opensImages || enablesFileLinks {
                let linked = NSMutableAttributedString(attributedString: highlighted)
                let withFiles = enablesFileLinks ? ChatFileLink.enabling(in: block.content, enabled: true) : block.content
                let withImages = ChatMarkdownView.codeText(withFiles, opensImages: opensImages)
                var utf16Offset = 0
                for run in withImages.runs {
                    let runLen = String(withImages[run.range].characters).utf16.count
                    if let url = run.link, utf16Offset + runLen <= linked.length {
                        let range = NSRange(location: utf16Offset, length: runLen)
                        linked.addAttributes([.link: url, .foregroundColor: fonts.linkColor], range: range)
                    }
                    utf16Offset += runLen
                }
                highlighted = linked
            }
            let measured = measureCodeSize(highlighted, font: fonts.codeBody)
            let trimmed = language?.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = (trimmed?.isEmpty == false) ? trimmed : nil
            return .code(highlighted, measuredSize: measured, headerLanguage: label)

        case .table:
            if let table = block.table {
                return .table(ChatMarkdownNativePreparedTable.build(from: payload.cells, columns: table.columns, fonts: fonts))
            }
            let attr = NSAttributedString(
                string: block.text,
                attributes: [
                    .font: fonts.body,
                    .foregroundColor: baseColor,
                    .paragraphStyle: ChatMarkdownNativeFontPack.leftParagraphStyle,
                ])
            return .text(attr, singleLineCandidate: false, fallbackLineHeight: ceil(fonts.body.lineHeight))

        case .thematicBreak:
            return .thematicBreak

        case .html:
            let attr = NSAttributedString(
                string: block.text,
                attributes: [
                    .font: fonts.body,
                    .foregroundColor: baseColor,
                    .paragraphStyle: ChatMarkdownNativeFontPack.leftParagraphStyle,
                ])
            let single = !block.text.contains("\n") && block.text.utf16.count <= 90
            return .text(attr, singleLineCandidate: single, fallbackLineHeight: ceil(fonts.body.lineHeight))
        }
    }

    @MainActor
    static func measureAttributedHeight(
        _ text: NSAttributedString,
        maxWidth: CGFloat,
        singleLineCandidate: Bool,
        fallbackLineHeight: CGFloat
    ) -> CGFloat {
        guard text.length > 0 else { return fallbackLineHeight }
        let clampedWidth = max(1, maxWidth)
        if singleLineCandidate {
            let oneLine = text.size()
            if oneLine.width <= clampedWidth {
                return max(fallbackLineHeight, ceil(oneLine.height))
            }
        }
        let rect = text.boundingRect(
            with: CGSize(width: clampedWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            context: nil)
        return max(fallbackLineHeight, ceil(rect.height))
    }

    @MainActor
    static func measureCodeSize(_ text: NSAttributedString, font: UIFont) -> CGSize {
        let lineHeight = ceil(font.lineHeight)
        guard text.length > 0 else { return CGSize(width: 1, height: lineHeight) }
        let rect = text.boundingRect(
            with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            context: nil)
        var height = ceil(rect.height)
        if text.string.hasSuffix("\n") {
            height += lineHeight
        }
        return CGSize(width: max(1, ceil(rect.width)), height: max(lineHeight, height))
    }
}

@MainActor
private enum ChatMarkdownNativeTableRenderer {
    static func measure(
        _ prepared: ChatMarkdownNativePreparedTable,
        availableWidth: CGFloat,
        minimumColumnWidth: CGFloat
    ) -> (totalWidth: CGFloat, rowHeights: [CGFloat], totalHeight: CGFloat) {
        let colCount = prepared.columns.count
        guard colCount > 0 else { return (availableWidth, [], 0) }
        let totalWidth = max(availableWidth, CGFloat(colCount) * minimumColumnWidth)
        let colWidth = totalWidth / CGFloat(colCount)
        let cellTextWidth = max(1, colWidth - 16)
        var rowHeights: [CGFloat] = []
        rowHeights.reserveCapacity(prepared.rows.count)
        var totalHeight: CGFloat = 0
        for (rowIndex, row) in prepared.rows.enumerated() {
            let fallback = rowIndex == 0 ? prepared.headerLineHeight : prepared.bodyLineHeight
            var maxCellHeight: CGFloat = fallback
            for cell in row {
                let h = ChatMarkdownNativePreparedBlock.measureAttributedHeight(
                    cell.text,
                    maxWidth: cellTextWidth,
                    singleLineCandidate: cell.singleLineCandidate,
                    fallbackLineHeight: fallback)
                if h > maxCellHeight { maxCellHeight = h }
            }
            let rowHeight = maxCellHeight + 16
            rowHeights.append(rowHeight)
            totalHeight += rowHeight
        }
        return (totalWidth, rowHeights, totalHeight)
    }

    static func draw(
        _ prepared: ChatMarkdownNativePreparedTable,
        totalWidth: CGFloat,
        rowHeights: [CGFloat],
        in context: CGContext,
        origin: CGPoint,
        raisedColor: UIColor,
        backgroundColor: UIColor,
        clipsRoundedBorder: Bool,
        visibleXRange: Range<CGFloat>? = nil,
        visibleYRange: Range<CGFloat>? = nil
    ) {
        let colCount = prepared.columns.count
        guard colCount > 0, !rowHeights.isEmpty else { return }
        let totalHeight = rowHeights.reduce(0, +)
        let tableRect = CGRect(x: origin.x, y: origin.y, width: totalWidth, height: totalHeight)
        let colWidth = totalWidth / CGFloat(colCount)

        let colLower: Int
        let colUpper: Int
        if let visibleXRange {
            colLower = max(0, Int(floor((visibleXRange.lowerBound - origin.x) / colWidth)))
            colUpper = min(colCount, Int(ceil((visibleXRange.upperBound - origin.x) / colWidth)))
        } else {
            colLower = 0
            colUpper = colCount
        }
        let fillMinX = visibleXRange.map { max(origin.x, $0.lowerBound) } ?? origin.x
        let fillMaxX = visibleXRange.map { min(origin.x + totalWidth, $0.upperBound) } ?? (origin.x + totalWidth)

        context.saveGState()
        if clipsRoundedBorder {
            let clipPath = UIBezierPath(roundedRect: tableRect, cornerRadius: 8)
            clipPath.addClip()
        }

        backgroundColor.setFill()
        if visibleXRange != nil || visibleYRange != nil {
            let fillMinY = visibleYRange.map { max(origin.y, $0.lowerBound) } ?? origin.y
            let fillMaxY = visibleYRange.map { min(origin.y + totalHeight, $0.upperBound) } ?? (origin.y + totalHeight)
            if fillMaxX > fillMinX, fillMaxY > fillMinY {
                context.fill(CGRect(x: fillMinX, y: fillMinY, width: fillMaxX - fillMinX, height: fillMaxY - fillMinY))
            }
        } else {
            context.fill(tableRect)
        }

        if let firstRowHeight = rowHeights.first,
           fillMaxX > fillMinX,
           visibleYRange.map({ (origin.y + firstRowHeight) > $0.lowerBound }) ?? true
        {
            raisedColor.setFill()
            context.fill(CGRect(x: fillMinX, y: origin.y, width: fillMaxX - fillMinX, height: firstRowHeight))
        }

        var rowY = origin.y
        if colLower < colUpper {
            for (rowIndex, row) in prepared.rows.enumerated() {
                let rowHeight = rowHeights[rowIndex]
                let rowMaxY = rowY + rowHeight
                if let visibleYRange {
                    if rowMaxY <= visibleYRange.lowerBound {
                        rowY = rowMaxY
                        continue
                    }
                    if rowY >= visibleYRange.upperBound {
                        break
                    }
                }
                let cellHeight = max(1, rowHeight - 16)
                for col in colLower..<colUpper where row.indices.contains(col) {
                    let cell = row[col]
                    guard cell.text.length > 0 else { continue }
                    let cellRect = CGRect(
                        x: origin.x + CGFloat(col) * colWidth + 8,
                        y: rowY + 8,
                        width: max(1, colWidth - 16),
                        height: cellHeight)
                    cell.text.draw(
                        with: cellRect,
                        options: [.usesLineFragmentOrigin, .usesFontLeading],
                        context: nil)
                }
                rowY = rowMaxY
            }
        }

        context.setStrokeColor(UIColor.separator.cgColor)
        context.setLineWidth(0.5)
        context.beginPath()
        if fillMaxX > fillMinX {
            var gridY = origin.y
            for rowHeight in rowHeights {
                gridY += rowHeight
                let lineY = gridY - 0.25
                if let visibleYRange {
                    if lineY < visibleYRange.lowerBound - 1 { continue }
                    if lineY > visibleYRange.upperBound + 1 { break }
                }
                context.move(to: CGPoint(x: fillMinX, y: lineY))
                context.addLine(to: CGPoint(x: fillMaxX, y: lineY))
            }
        }
        let colStartY = visibleYRange.map { max(origin.y, $0.lowerBound) } ?? origin.y
        let colEndY = visibleYRange.map { min(origin.y + totalHeight, $0.upperBound) } ?? (origin.y + totalHeight)
        if colEndY > colStartY, colLower < colUpper {
            for col in max(1, colLower)...min(colCount, colUpper + 1) {
                let lineX = origin.x + CGFloat(col) * colWidth - 0.25
                if let visibleXRange, (lineX < visibleXRange.lowerBound - 1 || lineX > visibleXRange.upperBound + 1) {
                    continue
                }
                context.move(to: CGPoint(x: lineX, y: colStartY))
                context.addLine(to: CGPoint(x: lineX, y: colEndY))
            }
        }
        context.strokePath()
        context.restoreGState()

        if clipsRoundedBorder {
            let borderPath = UIBezierPath(roundedRect: tableRect.insetBy(dx: 0.25, dy: 0.25), cornerRadius: 8)
            borderPath.lineWidth = 0.5
            UIColor.separator.setStroke()
            borderPath.stroke()
        }
    }
}

@MainActor
class ChatMarkdownStripCanvasView: UIView {
    static let maxTileWidth: CGFloat = 512
    static let maxStripHeight: CGFloat = 512
    private static let tileOverscan: CGFloat = 256
    private static let maxViewportWidthCap: CGFloat = 1_536
    private static let maxViewportHeightCap: CGFloat = 1_536
    private static let maxRetainedHiddenTiles = 6

    private struct TileKey: Hashable {
        let col: Int
        let row: Int
    }

    private var activeTiles: [TileKey: ChatMarkdownBlockLayer] = [:]
    private var tilePool: [ChatMarkdownBlockLayer] = []
    private var contentDirty = false
    private var observedAncestorIDs: [ObjectIdentifier] = []
    private var viewportObservations: [NSKeyValueObservation] = []

    var stripsOpaque: Bool { false }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    var activeStripFrames: [CGRect] {
        activeTiles.values
            .map(\.frame)
            .sorted { lhs, rhs in
                if lhs.minY != rhs.minY { return lhs.minY < rhs.minY }
                return lhs.minX < rhs.minX
            }
    }

    var hasAnyStripContents: Bool {
        activeTiles.values.contains { $0.contents != nil }
            || tilePool.contains { $0.contents != nil }
    }

    func displayActiveTilesIfNeeded() {
        for tile in activeTiles.values {
            tile.displayIfNeeded()
        }
    }

    private var resolvedContentsScale: CGFloat {
        max(window?.screen.scale ?? 0, traitCollection.displayScale, 2.0)
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        refreshScrollObservationsIfNeeded()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        refreshScrollObservationsIfNeeded()
        guard !activeTiles.isEmpty else { return }
        let scale = resolvedContentsScale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        for tile in activeTiles.values where tile.contentsScale != scale {
            tile.contentsScale = scale
            tile.invalidateRenderedContent()
        }
    }

    func markContentDirty() {
        contentDirty = true
        setNeedsLayout()
    }

    func invalidateRenderedStrips() {
        guard !activeTiles.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        for tile in activeTiles.values {
            tile.invalidateRenderedContent()
        }
    }

    func resetStripsForPool() {
        observedAncestorIDs.removeAll()
        viewportObservations.removeAll()
        contentDirty = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        recycleAllActiveTiles()
        CATransaction.commit()
        layer.contents = nil
        frame = .zero
    }

    fileprivate func makeTilePayload(rect: CGRect) -> ChatMarkdownBlockLayer.Payload? {
        nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        refreshScrollObservationsIfNeeded()
        updateVisibleTiles()
    }

    func updateVisibleTiles() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let totalWidth = bounds.width
        let totalHeight = bounds.height
        guard totalWidth > 0, totalHeight > 0 else {
            recycleAllActiveTiles()
            return
        }

        let visible = visibleViewportRect()
        guard !visible.isNull, visible.width > 0, visible.height > 0 else {
            recycleAllActiveTiles()
            return
        }

        let expanded = visible
            .insetBy(dx: -Self.tileOverscan, dy: -Self.tileOverscan)
            .intersection(bounds)
        guard !expanded.isNull, expanded.width > 0, expanded.height > 0 else {
            recycleAllActiveTiles()
            return
        }

        let minCol = max(0, Int(floor(expanded.minX / Self.maxTileWidth)))
        let maxCol = max(minCol, Int(floor(max(expanded.minX, expanded.maxX - 0.5) / Self.maxTileWidth)))
        let minRow = max(0, Int(floor(expanded.minY / Self.maxStripHeight)))
        let maxRow = max(minRow, Int(floor(max(expanded.minY, expanded.maxY - 0.5) / Self.maxStripHeight)))

        var neededKeys = Set<TileKey>()
        neededKeys.reserveCapacity((maxCol - minCol + 1) * (maxRow - minRow + 1))
        for row in minRow...maxRow {
            for col in minCol...maxCol {
                neededKeys.insert(TileKey(col: col, row: row))
            }
        }

        for (key, tile) in activeTiles where !neededKeys.contains(key) {
            activeTiles.removeValue(forKey: key)
            recycle(tile)
        }

        let contentChanged = contentDirty
        let scale = resolvedContentsScale
        let opaque = stripsOpaque

        for row in minRow...maxRow {
            let y = CGFloat(row) * Self.maxStripHeight
            let height = min(Self.maxStripHeight, totalHeight - y)
            for col in minCol...maxCol {
                let x = CGFloat(col) * Self.maxTileWidth
                let width = min(Self.maxTileWidth, totalWidth - x)
                let key = TileKey(col: col, row: row)
                let tileRect = CGRect(x: x, y: y, width: width, height: height)

                if let existing = activeTiles[key] {
                    if contentChanged || existing.frame != tileRect || existing.contentsScale != scale || existing.isOpaque != opaque {
                        guard let payload = makeTilePayload(rect: tileRect) else {
                            recycleAllActiveTiles()
                            return
                        }
                        existing.configure(
                            renderKey: nil,
                            payload: payload,
                            frame: tileRect,
                            contentsScale: scale,
                            isOpaque: opaque)
                    }
                    continue
                }

                guard let payload = makeTilePayload(rect: tileRect) else {
                    recycleAllActiveTiles()
                    return
                }
                let tile: ChatMarkdownBlockLayer
                if let pooled = tilePool.popLast() {
                    tile = pooled
                } else {
                    tile = ChatMarkdownBlockLayer()
                    layer.addSublayer(tile)
                }
                tile.configure(
                    renderKey: nil,
                    payload: payload,
                    frame: tileRect,
                    contentsScale: scale,
                    isOpaque: opaque)
                activeTiles[key] = tile
            }
        }
        contentDirty = false
    }

    private func visibleViewportRect() -> CGRect {
        var visible = bounds
        var ancestor = superview
        while let view = ancestor {
            if view is UIScrollView || view.clipsToBounds || view is UIWindow {
                let converted = convert(view.bounds, from: view)
                visible = visible.intersection(converted)
                if visible.isNull || visible.isEmpty { return .null }
            }
            ancestor = view.superview
        }
        if visible.width > Self.maxViewportWidthCap || visible.height > Self.maxViewportHeightCap {
            visible = CGRect(
                x: visible.minX,
                y: visible.minY,
                width: min(visible.width, Self.maxViewportWidthCap),
                height: min(visible.height, Self.maxViewportHeightCap))
        }
        return visible
    }

    private func recycle(_ tile: ChatMarkdownBlockLayer) {
        tile.resetForPool()
        if tilePool.count < Self.maxRetainedHiddenTiles {
            tilePool.append(tile)
        } else {
            tile.removeFromSuperlayer()
        }
    }

    private func recycleAllActiveTiles() {
        for tile in activeTiles.values {
            recycle(tile)
        }
        activeTiles.removeAll(keepingCapacity: true)
    }

    private func refreshScrollObservationsIfNeeded() {
        var ancestors: [UIView] = []
        var ancestor = superview
        while let view = ancestor {
            ancestors.append(view)
            ancestor = view.superview
        }
        let ids = ancestors.map(ObjectIdentifier.init)
        guard ids != observedAncestorIDs else { return }
        observedAncestorIDs = ids

        var observations: [NSKeyValueObservation] = []
        let lastScrollIndex = ancestors.lastIndex { $0 is UIScrollView }
        for (index, view) in ancestors.enumerated() {
            if let scrollView = view as? UIScrollView {
                observations.append(scrollView.observe(\.contentOffset, options: [.new]) { [weak self] _, _ in
                    MainActor.assumeIsolated {
                        self?.updateVisibleTiles()
                    }
                })
                observations.append(scrollView.layer.observe(\.bounds, options: [.new]) { [weak self] _, _ in
                    MainActor.assumeIsolated {
                        self?.updateVisibleTiles()
                    }
                })
            }
            if let lastScrollIndex, index < lastScrollIndex {
                observations.append(view.layer.observe(\.position, options: [.new]) { [weak self] _, _ in
                    MainActor.assumeIsolated {
                        self?.updateVisibleTiles()
                    }
                })
            }
        }
        viewportObservations = observations
    }
}

@MainActor
final class ChatMarkdownTableGridUIView: ChatMarkdownStripCanvasView {
    private var prepared: ChatMarkdownNativePreparedTable?
    private var rowHeights: [CGFloat] = []
    private var totalWidth: CGFloat = 0
    private var raisedColor: UIColor = .secondarySystemBackground
    private var tableBackgroundColor: UIColor = .systemBackground
    private var colorScheme: ColorScheme = .light

    override var stripsOpaque: Bool { true }

    var hasRetainedPayload: Bool {
        prepared != nil || !rowHeights.isEmpty
    }

    func configure(
        prepared: ChatMarkdownNativePreparedTable,
        totalWidth: CGFloat,
        rowHeights: [CGFloat],
        raisedColor: UIColor,
        backgroundColor: UIColor,
        colorScheme: ColorScheme
    ) {
        self.prepared = prepared
        self.totalWidth = totalWidth
        self.rowHeights = rowHeights
        self.raisedColor = raisedColor
        self.tableBackgroundColor = backgroundColor
        self.colorScheme = colorScheme
        markContentDirty()
    }

    func resetForPool() {
        accessibilityElements = nil
        prepared = nil
        rowHeights = []
        totalWidth = 0
        resetStripsForPool()
    }

    fileprivate override func makeTilePayload(rect: CGRect) -> ChatMarkdownBlockLayer.Payload? {
        guard let prepared else { return nil }
        return ChatMarkdownBlockLayer.Payload(
            colorScheme: colorScheme,
            stripOffsetX: rect.minX,
            stripOffsetY: rect.minY,
            localQuoteBars: [],
            kind: .inlineTable(
                prepared: prepared,
                totalWidth: totalWidth,
                rowHeights: rowHeights,
                origin: .zero,
                raisedColor: raisedColor,
                backgroundColor: tableBackgroundColor,
                clipsRoundedBorder: false,
                visibleXRange: rect.minX..<rect.maxX,
                visibleYRange: rect.minY..<rect.maxY))
    }
}

@MainActor
final class ChatMarkdownTableScrollUIView: UIView {
    fileprivate let scrollView = UIScrollView()
    let gridView = ChatMarkdownTableGridUIView()
    fileprivate var lastBlockID: UInt64?
    private var lastTable: ChatMarkdownBlock.Table?
    private var lastTypography: ChatMarkdownNativeTypography?
    private var prepared: ChatMarkdownNativePreparedTable?
    private var cachedWidthHalfPt: Int = -1
    private var cachedLayout: (totalWidth: CGFloat, rowHeights: [CGFloat], totalHeight: CGFloat)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerRadius = 8
        layer.borderWidth = 0.5
        layer.borderColor = UIColor.separator.cgColor
        clipsToBounds = true
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = true
        scrollView.alwaysBounceVertical = false
        scrollView.alwaysBounceHorizontal = false
        scrollView.isDirectionalLockEnabled = true
        scrollView.addSubview(gridView)
        addSubview(scrollView)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _: UITraitCollection) in
            self.layer.borderColor = UIColor.separator.cgColor
            self.gridView.invalidateRenderedStrips()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    var hasRetainedPayload: Bool {
        prepared != nil || gridView.hasRetainedPayload
    }

    func resetForPool() {
        lastBlockID = nil
        lastTable = nil
        lastTypography = nil
        prepared = nil
        cachedWidthHalfPt = -1
        cachedLayout = nil
        scrollView.contentOffset = .zero
        scrollView.contentSize = .zero
        gridView.resetForPool()
        isHidden = true
        frame = .zero
    }

    func configure(
        blockID: UInt64?,
        prepared: ChatMarkdownNativePreparedTable,
        totalWidth: CGFloat,
        rowHeights: [CGFloat],
        totalHeight: CGFloat,
        typography: ChatMarkdownNativeTypography
    ) {
        if let blockID, lastBlockID == blockID, lastTypography == typography,
           let cached = cachedLayout,
           abs(cached.totalWidth - totalWidth) < 0.01,
           abs(cached.totalHeight - totalHeight) < 0.01,
           cached.rowHeights == rowHeights
        {
            return
        }
        overrideUserInterfaceStyle = typography.colorScheme == .dark ? .dark : .light
        if let blockID, lastBlockID != blockID {
            scrollView.contentOffset = .zero
        }
        lastBlockID = blockID
        lastTypography = typography
        self.prepared = prepared
        cachedWidthHalfPt = -1
        cachedLayout = (totalWidth, rowHeights, totalHeight)
        gridView.configure(
            prepared: prepared,
            totalWidth: totalWidth,
            rowHeights: rowHeights,
            raisedColor: UIColor(typography.themeColors.raised),
            backgroundColor: UIColor(typography.themeColors.background),
            colorScheme: typography.colorScheme)
        let styleTraits = UITraitCollection(userInterfaceStyle: typography.colorScheme == .dark ? .dark : .light)
        layer.borderColor = UIColor.separator.resolvedColor(with: styleTraits).cgColor
        setNeedsLayout()
    }

    func applyStandalone(table: ChatMarkdownBlock.Table, typography: ChatMarkdownNativeTypography) {
        if lastTable == table, lastTypography == typography { return }
        if lastTable != table {
            scrollView.contentOffset = .zero
        }
        lastTable = table
        lastTypography = typography
        overrideUserInterfaceStyle = typography.colorScheme == .dark ? .dark : .light
        let styleKey = typography.styleKey
        let fonts = ChatMarkdownRenderCache.shared.nativeFontPack(for: styleKey) {
            ChatMarkdownNativeFontPack(typography: typography)
        }
        prepared = ChatMarkdownNativePreparedTable.build(
            from: ChatMarkdownBlockPayload.cells(of: table), columns: table.columns, fonts: fonts)
        cachedWidthHalfPt = -1
        cachedLayout = nil
        let styleTraits = UITraitCollection(userInterfaceStyle: typography.colorScheme == .dark ? .dark : .light)
        layer.borderColor = UIColor.separator.resolvedColor(with: styleTraits).cgColor
        invalidateIntrinsicContentSize()
        setNeedsLayout()
    }

    func resolveStandaloneLayout(forWidth rawWidth: CGFloat) -> (totalWidth: CGFloat, rowHeights: [CGFloat], totalHeight: CGFloat) {
        let width = max(1, rawWidth)
        let widthHalfPt = Int((width * 2).rounded())
        if cachedWidthHalfPt == widthHalfPt, let cachedLayout {
            return cachedLayout
        }
        guard let prepared, let typography = lastTypography else {
            return (width, [], 0)
        }
        let measured = ChatMarkdownNativeTableRenderer.measure(
            prepared,
            availableWidth: width,
            minimumColumnWidth: typography.minimumColumnWidth)
        cachedWidthHalfPt = widthHalfPt
        cachedLayout = measured
        return measured
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0 else { return }
        scrollView.frame = bounds
        let layout: (totalWidth: CGFloat, rowHeights: [CGFloat], totalHeight: CGFloat)
        if let existing = cachedLayout, lastTable == nil {
            layout = existing
        } else {
            layout = resolveStandaloneLayout(forWidth: bounds.width)
            if let prepared, let typography = lastTypography {
                gridView.configure(
                    prepared: prepared,
                    totalWidth: layout.totalWidth,
                    rowHeights: layout.rowHeights,
                    raisedColor: UIColor(typography.themeColors.raised),
                    backgroundColor: UIColor(typography.themeColors.background),
                    colorScheme: typography.colorScheme)
            }
        }
        let contentSize = CGSize(width: layout.totalWidth, height: layout.totalHeight)
        gridView.frame = CGRect(origin: .zero, size: contentSize)
        scrollView.contentSize = contentSize
        let overflows = layout.totalWidth > bounds.width + 0.5
        scrollView.isScrollEnabled = overflows
        scrollView.bounces = overflows
    }
}

private struct ChatMarkdownNativeTableView: UIViewRepresentable {
    let table: ChatMarkdownBlock.Table
    let typography: ChatMarkdownNativeTypography

    func makeUIView(context: Context) -> ChatMarkdownTableScrollUIView {
        let view = ChatMarkdownTableScrollUIView()
        view.applyStandalone(table: table, typography: typography)
        return view
    }

    func updateUIView(_ uiView: ChatMarkdownTableScrollUIView, context: Context) {
        uiView.applyStandalone(table: table, typography: typography)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ChatMarkdownTableScrollUIView, context: Context) -> CGSize? {
        let fallback = CGFloat(table.columns.count) * typography.minimumColumnWidth
        guard let targetWidth = ChatMarkdownNativeDocumentView.resolvedProposalWidth(proposal, uiView: uiView, fallback: fallback) else {
            return .zero
        }
        let layout = uiView.resolveStandaloneLayout(forWidth: targetWidth)
        return CGSize(width: targetWidth, height: layout.totalHeight)
    }
}

@MainActor
final class ChatMarkdownCodeCanvasUIView: ChatMarkdownStripCanvasView {
    private var attributedCode: NSAttributedString?
    private var codeSize: CGSize = .zero
    private var horizontalPadding: CGFloat = 8
    private var verticalPadding: CGFloat = 7
    private var colorScheme: ColorScheme = .light

    var hasRetainedPayload: Bool {
        attributedCode != nil
    }

    func configure(
        code: NSAttributedString,
        codeSize: CGSize,
        horizontalPadding: CGFloat,
        verticalPadding: CGFloat,
        colorScheme: ColorScheme
    ) {
        if attributedCode === code,
           self.codeSize == codeSize,
           self.horizontalPadding == horizontalPadding,
           self.verticalPadding == verticalPadding,
           self.colorScheme == colorScheme
        {
            return
        }
        self.attributedCode = code
        self.codeSize = codeSize
        self.horizontalPadding = horizontalPadding
        self.verticalPadding = verticalPadding
        self.colorScheme = colorScheme
        markContentDirty()
    }

    func resetForPool() {
        attributedCode = nil
        codeSize = .zero
        resetStripsForPool()
    }

    fileprivate override func makeTilePayload(rect: CGRect) -> ChatMarkdownBlockLayer.Payload? {
        guard let attributedCode else { return nil }
        let drawRect = CGRect(
            x: horizontalPadding,
            y: verticalPadding,
            width: codeSize.width,
            height: codeSize.height)
        return ChatMarkdownBlockLayer.Payload(
            colorScheme: colorScheme,
            stripOffsetX: rect.minX,
            stripOffsetY: rect.minY,
            localQuoteBars: [],
            kind: .text(attributedCode, drawRect))
    }
}

@MainActor
final class ChatMarkdownCodeCopyButton: UIControl {
    private let iconView = UIImageView()
    private let titleLabel = UILabel()
    private var copied = false

    private static let iconConfig = UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
    private static let copyImage = UIImage(systemName: "doc.on.doc", withConfiguration: iconConfig)
    private static let copiedImage = UIImage(systemName: "checkmark", withConfiguration: iconConfig)

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        layer.cornerRadius = 5
        layer.cornerCurve = .continuous
        layer.borderWidth = 1
        layer.borderColor = ChatVisualStyle.codeBorderUIColor.cgColor
        clipsToBounds = true
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityIdentifier = "chat.code-block.copy"

        iconView.contentMode = .scaleAspectFit
        iconView.isUserInteractionEnabled = false
        titleLabel.isUserInteractionEnabled = false
        titleLabel.numberOfLines = 1
        addSubview(iconView)
        addSubview(titleLabel)
        applyVisualState()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _: UITraitCollection) in
            self.applyVisualState()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    func setFont(_ font: UIFont) {
        if titleLabel.font != font {
            titleLabel.font = font
            setNeedsLayout()
        }
    }

    func setCopied(_ isCopied: Bool) {
        guard copied != isCopied else { return }
        copied = isCopied
        applyVisualState()
        setNeedsLayout()
    }

    private func applyVisualState() {
        let tint: UIColor = copied ? ChatVisualStyle.emeraldPillInkUIColor : ChatVisualStyle.mutedInkUIColor
        let border = copied
            ? UIColor(ChatVisualStyle.emeraldPillBorder)
            : ChatVisualStyle.codeBorderUIColor
        backgroundColor = copied ? UIColor(ChatVisualStyle.emeraldPillFill) : .clear
        layer.borderColor = border.resolvedColor(with: traitCollection).cgColor
        iconView.image = copied ? Self.copiedImage : Self.copyImage
        iconView.tintColor = tint
        titleLabel.text = copied ? String(localized: "Copied") : String(localized: "Copy")
        titleLabel.textColor = tint
        accessibilityLabel = copied ? String(localized: "Copied code") : String(localized: "Copy code")
    }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.6 : 1.0 }
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let iconSize = iconView.image?.size ?? CGSize(width: 12, height: 12)
        let titleSize = titleLabel.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        let width = 7 + ceil(iconSize.width) + 4 + ceil(titleSize.width) + 7
        let height = 3 + max(ceil(iconSize.height), ceil(titleSize.height)) + 3
        return CGSize(width: width, height: height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = 5
        let iconSize = iconView.image?.size ?? CGSize(width: 12, height: 12)
        let titleSize = titleLabel.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: bounds.height))
        let iconW = ceil(iconSize.width)
        let iconH = ceil(iconSize.height)
        iconView.frame = CGRect(
            x: 7,
            y: (bounds.height - iconH) / 2,
            width: iconW,
            height: iconH)
        let titleX = iconView.frame.maxX + 4
        let titleH = ceil(titleSize.height)
        titleLabel.frame = CGRect(
            x: titleX,
            y: (bounds.height - titleH) / 2,
            width: max(0, bounds.width - titleX - 7),
            height: titleH)
    }
}

@MainActor
final class ChatMarkdownCodeCardUIView: UIView {
    private let headerView = UIView()
    private let languageLabel = UILabel()
    let copyButton = ChatMarkdownCodeCopyButton()
    private let hairlineView = UIView()
    fileprivate let scrollView = UIScrollView()
    let canvasView = ChatMarkdownCodeCanvasUIView()

    fileprivate var blockID: UInt64 = 0
    private var rawCode: String = ""
    private var lastHeaderLanguage: String?
    private var lastHighlightedCode: NSAttributedString?
    private var codeSize: CGSize = .zero
    private var headerHeight: CGFloat = 28
    private var hairlineHeight: CGFloat = 0.5
    fileprivate var horizontalPadding: CGFloat = 8
    fileprivate var verticalPadding: CGFloat = 7
    private var resetTask: Task<Void, Never>?
    private var lastTypography: ChatMarkdownNativeTypography?

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerRadius = 8
        layer.cornerCurve = .continuous
        layer.borderWidth = 1
        layer.borderColor = ChatVisualStyle.codeBorderUIColor.cgColor
        clipsToBounds = true

        headerView.backgroundColor = ChatVisualStyle.codeHeaderBackgroundUIColor
        languageLabel.textColor = ChatVisualStyle.dimInkUIColor
        languageLabel.numberOfLines = 1
        languageLabel.lineBreakMode = .byTruncatingTail
        copyButton.addTarget(self, action: #selector(handleCopyTap), for: .touchUpInside)
        headerView.addSubview(languageLabel)
        headerView.addSubview(copyButton)

        hairlineView.backgroundColor = ChatVisualStyle.codeBorderUIColor
        hairlineView.isAccessibilityElement = false

        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.alwaysBounceVertical = false
        scrollView.alwaysBounceHorizontal = false
        scrollView.isDirectionalLockEnabled = true
        scrollView.addSubview(canvasView)

        addSubview(headerView)
        addSubview(hairlineView)
        addSubview(scrollView)

        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _: UITraitCollection) in
            self.layer.borderColor = ChatVisualStyle.codeBorderUIColor.resolvedColor(with: self.traitCollection).cgColor
            self.canvasView.invalidateRenderedStrips()
        }
    }

    var hasRetainedPayload: Bool {
        lastHighlightedCode != nil || !rawCode.isEmpty || canvasView.hasRetainedPayload
    }

    func resetForPool() {
        resetTask?.cancel()
        resetTask = nil
        copyButton.setCopied(false)
        blockID = 0
        rawCode = ""
        lastHeaderLanguage = nil
        lastHighlightedCode = nil
        codeSize = .zero
        lastTypography = nil
        scrollView.contentOffset = .zero
        scrollView.contentSize = .zero
        canvasView.resetForPool()
        isHidden = true
        frame = .zero
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            resetTask?.cancel()
            resetTask = nil
        }
    }

    static func metrics(
        codeSize: CGSize,
        headerLanguage: String?,
        fonts: ChatMarkdownNativeFontPack,
        density: AgentDisplayDensity,
        hairline: CGFloat
    ) -> (headerHeight: CGFloat, verticalPadding: CGFloat, horizontalPadding: CGFloat, totalHeight: CGFloat) {
        let copyHeight = max(ceil(fonts.codeHeaderCopy.lineHeight), 13) + 6
        let langHeight = headerLanguage != nil ? ceil(fonts.codeHeaderLang.lineHeight) : 0
        let headerHeight = max(copyHeight, langHeight) + 10
        let hPad = density.codeInset
        let vPad = max(6, density.codeInset - 1)
        let bodyHeight = codeSize.height + 2 * vPad
        return (headerHeight, vPad, hPad, headerHeight + hairline + bodyHeight)
    }

    func configure(
        blockID: UInt64,
        rawCode: String,
        highlightedCode: NSAttributedString,
        codeSize: CGSize,
        headerLanguage: String?,
        fonts: ChatMarkdownNativeFontPack,
        typography: ChatMarkdownNativeTypography
    ) {
        if self.blockID == blockID,
           self.lastTypography == typography,
           self.codeSize == codeSize,
           self.lastHeaderLanguage == headerLanguage,
           self.lastHighlightedCode === highlightedCode
        {
            return
        }
        let blockChanged = self.blockID != blockID
        if blockChanged {
            resetTask?.cancel()
            resetTask = nil
            copyButton.setCopied(false)
            scrollView.contentOffset = .zero
        }
        self.blockID = blockID
        self.rawCode = rawCode
        self.lastHeaderLanguage = headerLanguage
        self.lastHighlightedCode = highlightedCode
        self.codeSize = codeSize
        self.lastTypography = typography
        overrideUserInterfaceStyle = typography.colorScheme == .dark ? .dark : .light
        let styleTraits = UITraitCollection(userInterfaceStyle: typography.colorScheme == .dark ? .dark : .light)
        backgroundColor = ChatVisualStyle.codeCardBackgroundUIColor.resolvedColor(with: styleTraits)
        headerView.backgroundColor = ChatVisualStyle.codeHeaderBackgroundUIColor.resolvedColor(with: styleTraits)
        hairlineView.backgroundColor = ChatVisualStyle.codeBorderUIColor.resolvedColor(with: styleTraits)
        layer.borderColor = ChatVisualStyle.codeBorderUIColor.resolvedColor(with: styleTraits).cgColor

        let m = Self.metrics(
            codeSize: codeSize,
            headerLanguage: headerLanguage,
            fonts: fonts,
            density: typography.density,
            hairline: typography.hairline)
        self.headerHeight = m.headerHeight
        self.hairlineHeight = typography.hairline
        self.horizontalPadding = m.horizontalPadding
        self.verticalPadding = m.verticalPadding

        languageLabel.text = headerLanguage
        languageLabel.isHidden = headerLanguage == nil
        languageLabel.font = fonts.codeHeaderLang
        copyButton.setFont(fonts.codeHeaderCopy)

        canvasView.configure(
            code: highlightedCode,
            codeSize: codeSize,
            horizontalPadding: m.horizontalPadding,
            verticalPadding: m.verticalPadding,
            colorScheme: typography.colorScheme)
        setNeedsLayout()
    }

    func applyStandalone(block: ChatMarkdownBlock, language: String?, typography: ChatMarkdownNativeTypography) {
        if blockID == block.renderID, lastTypography == typography { return }
        let styleKey = typography.styleKey
        let fonts = ChatMarkdownRenderCache.shared.nativeFontPack(for: styleKey) {
            ChatMarkdownNativeFontPack(typography: typography)
        }
        let key = ChatMarkdownRenderCache.NativeBlockKey(
            blockID: block.renderID,
            styleKey: styleKey,
            isQuoted: false)
        let prepared = ChatMarkdownRenderCache.shared.nativePreparedBlock(for: key) {
            ChatMarkdownNativePreparedBlock.build(from: block, fonts: fonts)
        }
        guard case .code(let highlighted, let measured, let headerLang) = prepared else { return }
        configure(
            blockID: block.renderID,
            rawCode: block.text,
            highlightedCode: highlighted,
            codeSize: measured,
            headerLanguage: headerLang,
            fonts: fonts,
            typography: typography)
        invalidateIntrinsicContentSize()
    }

    var standaloneHeight: CGFloat {
        headerHeight + hairlineHeight + codeSize.height + 2 * verticalPadding
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0 else { return }
        let width = bounds.width
        headerView.frame = CGRect(x: 0, y: 0, width: width, height: headerHeight)

        let buttonSize = copyButton.sizeThatFits(CGSize(width: width, height: headerHeight))
        let buttonX = max(10, width - 10 - buttonSize.width)
        copyButton.frame = CGRect(
            x: buttonX,
            y: (headerHeight - buttonSize.height) / 2,
            width: buttonSize.width,
            height: buttonSize.height)

        if !languageLabel.isHidden {
            let langHeight = ceil(languageLabel.font.lineHeight)
            let langWidth = max(0, buttonX - 10 - 8)
            languageLabel.frame = CGRect(
                x: 10,
                y: (headerHeight - langHeight) / 2,
                width: langWidth,
                height: langHeight)
        }

        hairlineView.frame = CGRect(x: 0, y: headerHeight, width: width, height: hairlineHeight)
        let bodyY = headerHeight + hairlineHeight
        let bodyHeight = max(0, bounds.height - bodyY)
        scrollView.frame = CGRect(x: 0, y: bodyY, width: width, height: bodyHeight)

        let contentWidth = codeSize.width + 2 * horizontalPadding
        let contentHeight = codeSize.height + 2 * verticalPadding
        canvasView.frame = CGRect(x: 0, y: 0, width: max(width, contentWidth), height: contentHeight)
        scrollView.contentSize = CGSize(width: contentWidth, height: contentHeight)
        let overflows = contentWidth > width + 0.5
        scrollView.bounces = overflows
        scrollView.isScrollEnabled = overflows
    }

    @objc private func handleCopyTap() {
        ChatMarkdownView.copyCodeToPasteboard(rawCode)
        copyButton.setCopied(true)
        setNeedsLayout()
        resetTask?.cancel()
        resetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1_600))
            guard !Task.isCancelled, let self else { return }
            self.copyButton.setCopied(false)
            self.setNeedsLayout()
        }
    }
}

private struct ChatMarkdownNativeCodeBlockView: UIViewRepresentable {
    let block: ChatMarkdownBlock
    let language: String?
    let typography: ChatMarkdownNativeTypography

    func makeUIView(context: Context) -> ChatMarkdownCodeCardUIView {
        let view = ChatMarkdownCodeCardUIView()
        view.applyStandalone(block: block, language: language, typography: typography)
        return view
    }

    func updateUIView(_ uiView: ChatMarkdownCodeCardUIView, context: Context) {
        uiView.applyStandalone(block: block, language: language, typography: typography)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ChatMarkdownCodeCardUIView, context: Context) -> CGSize? {
        guard let targetWidth = ChatMarkdownNativeDocumentView.resolvedProposalWidth(proposal, uiView: uiView, fallback: 320) else {
            return .zero
        }
        return CGSize(width: targetWidth, height: uiView.standaloneHeight)
    }
}

private final class ChatMarkdownBlockLayer: CALayer {
    enum LocalGeometry: Equatable {
        case text(CGRect)
        case listItem(marker: CGRect, body: CGRect)
        case inlineTable(origin: CGPoint, totalWidth: CGFloat, rowHeights: [CGFloat])
        case thematicBreak(CGRect)
        case quoteBarsOnly
    }

    struct RenderKey: Equatable {
        let blockID: UInt64
        let widthHalfPt: Int
        let styleKey: ChatMarkdownNativeStyleKey
        let colorScheme: ColorScheme
        let themeColors: ThemeColors
        let contentsScale: CGFloat
        let stripIndex: Int
        let stripOffsetY: CGFloat
        let localSize: CGSize
        let localQuoteBars: [CGRect]
        let localGeometry: LocalGeometry
    }

    enum PayloadKind {
        case text(NSAttributedString, CGRect)
        case listItem(marker: NSAttributedString, markerFrame: CGRect, body: NSAttributedString, bodyFrame: CGRect)
        case inlineTable(
            prepared: ChatMarkdownNativePreparedTable,
            totalWidth: CGFloat,
            rowHeights: [CGFloat],
            origin: CGPoint,
            raisedColor: UIColor,
            backgroundColor: UIColor,
            clipsRoundedBorder: Bool = true,
            visibleXRange: Range<CGFloat>? = nil,
            visibleYRange: Range<CGFloat>? = nil)
        case thematicBreak(CGRect)
        case quoteBarsOnly
    }

    struct Payload {
        let colorScheme: ColorScheme
        var stripOffsetX: CGFloat = 0
        let stripOffsetY: CGFloat
        let localQuoteBars: [CGRect]
        let kind: PayloadKind
    }

    // Accessed exclusively on @MainActor (`ChatMarkdownDocumentUIView` and `drawOnMainActor`).
    private nonisolated(unsafe) var renderKey: RenderKey?
    private nonisolated(unsafe) var payload: Payload?

    override init() {
        super.init()
        isOpaque = false
        needsDisplayOnBoundsChange = false
    }

    override init(layer: Any) {
        super.init(layer: layer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func action(forKey event: String) -> (any CAAction)? {
        NSNull()
    }

    override func draw(in ctx: CGContext) {
        nonisolated(unsafe) let layer = self
        nonisolated(unsafe) let context = ctx
        MainActor.assumeIsolated {
            layer.drawOnMainActor(in: context)
        }
    }

    @MainActor
    func configure(
        renderKey: RenderKey?,
        payload: Payload,
        frame: CGRect,
        contentsScale: CGFloat,
        isOpaque: Bool = false
    ) {
        if self.isOpaque != isOpaque {
            self.isOpaque = isOpaque
        }
        if self.contentsScale != contentsScale {
            self.contentsScale = contentsScale
        }
        if self.frame != frame {
            self.frame = frame
        }
        if isHidden {
            isHidden = false
        }
        if let renderKey, self.renderKey == renderKey {
            return
        }
        self.renderKey = renderKey
        self.payload = payload
        setNeedsDisplay()
    }

    @MainActor
    func invalidateRenderedContent() {
        renderKey = nil
        setNeedsDisplay()
    }

    @MainActor
    func resetForPool() {
        renderKey = nil
        payload = nil
        isHidden = true
        contents = nil
    }

    @MainActor
    private func drawOnMainActor(in ctx: CGContext) {
        guard let payload else { return }
        let styleTraits = UITraitCollection(
            userInterfaceStyle: payload.colorScheme == .dark ? .dark : .light)
        styleTraits.performAsCurrent {
            ctx.saveGState()
            defer { ctx.restoreGState() }
            UIGraphicsPushContext(ctx)
            defer { UIGraphicsPopContext() }

            if payload.stripOffsetX != 0 || payload.stripOffsetY != 0 {
                ctx.translateBy(x: -payload.stripOffsetX, y: -payload.stripOffsetY)
            }

            if !payload.localQuoteBars.isEmpty {
                UIColor.tertiaryLabel.setFill()
                for bar in payload.localQuoteBars {
                    UIBezierPath(roundedRect: bar, cornerRadius: 1.5).fill()
                }
            }

            switch payload.kind {
            case .text(let attr, let frame):
                attr.draw(with: frame, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)

            case .listItem(let marker, let markerFrame, let body, let bodyFrame):
                marker.draw(with: markerFrame, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
                body.draw(with: bodyFrame, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)

            case .inlineTable(
                let prepared, let totalWidth, let rowHeights, let origin,
                let raisedColor, let bgColor, let clipsRoundedBorder, let visibleXRange, let visibleYRange):
                ChatMarkdownNativeTableRenderer.draw(
                    prepared,
                    totalWidth: totalWidth,
                    rowHeights: rowHeights,
                    in: ctx,
                    origin: origin,
                    raisedColor: raisedColor,
                    backgroundColor: bgColor,
                    clipsRoundedBorder: clipsRoundedBorder,
                    visibleXRange: visibleXRange,
                    visibleYRange: visibleYRange)

            case .thematicBreak(let frame):
                UIColor.separator.setFill()
                ctx.fill(frame)

            case .quoteBarsOnly:
                break
            }
        }
    }
}

@MainActor
final class ChatMarkdownDocumentUIView: UIView {
    private static let maxUnslicedBlockHeight: CGFloat = 1_024
    private static let blockStripHeight: CGFloat = 512
    private static let maxPooledBlockLayers = 96

    private struct BlockLayerSlotKey: Hashable {
        let blockID: UInt64
        let stripIndex: Int
        let occurrence: Int
    }

    private struct LayoutItem {
        enum Kind {
            case text(NSAttributedString, CGRect)
            case listItem(marker: NSAttributedString, markerFrame: CGRect, body: NSAttributedString, bodyFrame: CGRect)
            case code(
                blockID: UInt64,
                rawCode: String,
                highlighted: NSAttributedString,
                codeSize: CGSize,
                headerLanguage: String?,
                frame: CGRect)
            case inlineTable(
                prepared: ChatMarkdownNativePreparedTable,
                totalWidth: CGFloat,
                rowHeights: [CGFloat],
                frame: CGRect)
            case scrollingTable(
                blockID: UInt64,
                prepared: ChatMarkdownNativePreparedTable,
                totalWidth: CGFloat,
                rowHeights: [CGFloat],
                totalHeight: CGFloat,
                frame: CGRect)
            case thematicBreak(CGRect)
        }

        let blockID: UInt64
        let hasLinks: Bool
        let blockFrame: CGRect
        let quoteBars: [CGRect]
        let kind: Kind
    }

    private struct LayoutSnapshot {
        let widthHalfPt: Int
        let width: CGFloat
        let totalHeight: CGFloat
        let items: [LayoutItem]
    }

    private struct LayoutEnvironmentKey: Equatable {
        let widthHalfPt: Int
        let styleKey: ChatMarkdownNativeStyleKey
        let colorScheme: ColorScheme
        let themeColors: ThemeColors
        let contentsScale: CGFloat
    }

    private struct LaidOutItemPrefixState {
        let slotKeyEnd: Int
        let codeCardsEnd: Int
        let tableScrollsEnd: Int
    }

    private var currentBlocks: [ChatMarkdownBlock] = []
    private var currentRenderIDs: [UInt64] = []
    private var currentTypography: ChatMarkdownNativeTypography?
    private var currentStyleKey: ChatMarkdownNativeStyleKey?
    private var currentFonts: ChatMarkdownNativeFontPack?
    private var preparedBlocks: [ChatMarkdownNativePreparedBlock] = []
    private var cachedLayout: LayoutSnapshot?
    private var previousLayout: LayoutSnapshot?
    private var previousLayoutValidPrefixCount = 0

    // Per-block width->height caches kept across streaming tail edits when typography is unchanged.
    private var blockHeightCache = ChatBoundedLRUCache<UInt64, (widthHalfPt: Int, height: CGFloat)>(capacity: 512)
    private var tableLayoutCache = ChatBoundedLRUCache<UInt64, (widthHalfPt: Int, totalWidth: CGFloat, rowHeights: [CGFloat], totalHeight: CGFloat)>(capacity: 128)

    // Pooled block layers live under a backing-free container behind interactive subviews.
    private let blockContentLayer = CALayer()
    private var activeBlockLayers: [BlockLayerSlotKey: ChatMarkdownBlockLayer] = [:]
    private var blockLayerPool: [ChatMarkdownBlockLayer] = []
    private var lastLayoutEnv: LayoutEnvironmentKey?
    private var laidOutPrefixLimit = 0
    private var laidOutItems: [LaidOutItemPrefixState] = []
    private var laidOutSlotKeys: [BlockLayerSlotKey] = []

    // Pooled child views reused across cell recycling with zero allocations on steady-state scroll.
    private(set) var codeCardPool: [ChatMarkdownCodeCardUIView] = []
    private(set) var tableScrollPool: [ChatMarkdownTableScrollUIView] = []
    var linkActions: ChatMarkdownLinkActions?
    /// Whether a long press offers to copy the block under it.
    var offersCopy = false {
        didSet {
            guard offersCopy != oldValue else { return }
            if offersCopy {
                addInteraction(copyMenu)
                addGestureRecognizer(copyPress)
            } else {
                removeInteraction(copyMenu)
                removeGestureRecognizer(copyPress)
            }
        }
    }
    private lazy var copyMenu = UIEditMenuInteraction(delegate: self)
    private lazy var copyPress = UILongPressGestureRecognizer(target: self, action: #selector(showCopyMenu(_:)))
    private var cachedElements: [Any]?
    private var blockElements: [UInt64: (frame: CGRect, elements: [UIAccessibilityElement])] = [:]
    private lazy var linkTapGesture: UITapGestureRecognizer = {
        let gesture = UITapGestureRecognizer(target: self, action: #selector(handleLinkTap(_:)))
        gesture.cancelsTouchesInView = false
        gesture.delegate = self
        return gesture
    }()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .topLeft
        blockContentLayer.masksToBounds = false
        blockContentLayer.actions = [
            "bounds": NSNull(),
            "position": NSNull(),
            "frame": NSNull(),
            "sublayers": NSNull(),
        ]
        layer.insertSublayer(blockContentLayer, at: 0)
        addGestureRecognizer(linkTapGesture)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _: UITraitCollection) in
            self.markActiveBlockLayersDirty()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    private var resolvedContentsScale: CGFloat {
        max(window?.screen.scale ?? 0, traitCollection.displayScale, 2.0)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard !activeBlockLayers.isEmpty else { return }
        let scale = resolvedContentsScale
        var invalidatedAny = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        for blockLayer in activeBlockLayers.values where blockLayer.contentsScale != scale {
            blockLayer.contentsScale = scale
            blockLayer.invalidateRenderedContent()
            invalidatedAny = true
        }
        if invalidatedAny {
            lastLayoutEnv = nil
            laidOutPrefixLimit = 0
        }
    }

    private func markActiveBlockLayersDirty() {
        lastLayoutEnv = nil
        laidOutPrefixLimit = 0
        guard !activeBlockLayers.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        for blockLayer in activeBlockLayers.values {
            blockLayer.invalidateRenderedContent()
        }
    }

    /// `payloads` holds what `ChatRowBuilder` prepared for some of `blocks`.
    /// `isRevision` says the blocks are a newer state of the message shown.
    func apply(
        blocks: [ChatMarkdownBlock], typography: ChatMarkdownNativeTypography,
        payloads: [UInt64: ChatMarkdownBlockPayload] = [:], isRevision: Bool = false
    ) {
        let typographyChanged = currentTypography != typography
        var commonPrefix = 0
        if !typographyChanged {
            let limit = min(blocks.count, currentBlocks.count, currentRenderIDs.count, preparedBlocks.count)
            while commonPrefix < limit,
                  blocks[commonPrefix].renderID == currentRenderIDs[commonPrefix],
                  blocks[commonPrefix].quoteDepth == currentBlocks[commonPrefix].quoteDepth,
                  blocks[commonPrefix].listDepth == currentBlocks[commonPrefix].listDepth,
                  blocks[commonPrefix].blankLineBefore == currentBlocks[commonPrefix].blankLineBefore
            {
                commonPrefix += 1
            }
            if commonPrefix == blocks.count && blocks.count == currentBlocks.count {
                return
            }
        }

        if typographyChanged {
            currentTypography = typography
            currentStyleKey = typography.styleKey
            overrideUserInterfaceStyle = typography.colorScheme == .dark ? .dark : .light
            blockHeightCache.removeAll(keepingCapacity: true)
            tableLayoutCache.removeAll(keepingCapacity: true)
            blockElements = [:]
            previousLayout = nil
            previousLayoutValidPrefixCount = 0
            lastLayoutEnv = nil
            laidOutPrefixLimit = 0
        } else {
            laidOutPrefixLimit = min(laidOutPrefixLimit, commonPrefix)
        }

        let styleKey: ChatMarkdownNativeStyleKey
        let fonts: ChatMarkdownNativeFontPack
        if !typographyChanged, let existingStyleKey = currentStyleKey, let existingFonts = currentFonts {
            styleKey = existingStyleKey
            fonts = existingFonts
        } else {
            let resolvedStyleKey = currentStyleKey ?? typography.styleKey
            currentStyleKey = resolvedStyleKey
            let resolvedFonts = ChatMarkdownRenderCache.shared.nativeFontPack(for: resolvedStyleKey) {
                ChatMarkdownNativeFontPack(typography: typography)
            }
            currentFonts = resolvedFonts
            styleKey = resolvedStyleKey
            fonts = resolvedFonts
        }

        currentBlocks = blocks
        cachedElements = nil

        if commonPrefix == 0 {
            currentRenderIDs.removeAll(keepingCapacity: true)
            preparedBlocks.removeAll(keepingCapacity: true)
        } else {
            if currentRenderIDs.count > commonPrefix {
                currentRenderIDs.removeLast(currentRenderIDs.count - commonPrefix)
            }
            if preparedBlocks.count > commonPrefix {
                preparedBlocks.removeLast(preparedBlocks.count - commonPrefix)
            }
        }
        currentRenderIDs.reserveCapacity(blocks.count)
        preparedBlocks.reserveCapacity(blocks.count)

        let isTransient = !typographyChanged && (isRevision || commonPrefix > 0)
        let cache = ChatMarkdownRenderCache.shared
        for index in commonPrefix..<blocks.count {
            let block = blocks[index]
            currentRenderIDs.append(block.renderID)
            let key = ChatMarkdownRenderCache.NativeBlockKey(
                blockID: block.renderID,
                styleKey: styleKey,
                isQuoted: block.quoteDepth > 0)
            let build = {
                ChatMarkdownNativePreparedBlock.build(from: block, payload: payloads[block.renderID], fonts: fonts)
            }
            preparedBlocks.append(
                isTransient
                    ? cache.cachedNativePreparedBlock(for: key) ?? build()
                    : cache.nativePreparedBlock(for: key, builder: build))
        }

        if typographyChanged {
            cachedLayout = nil
        } else if let existingLayout = cachedLayout {
            previousLayout = existingLayout
            previousLayoutValidPrefixCount = min(commonPrefix, existingLayout.items.count)
            cachedLayout = nil
        } else if previousLayout != nil {
            previousLayoutValidPrefixCount = min(previousLayoutValidPrefixCount, commonPrefix)
        }

        invalidateIntrinsicContentSize()
        setNeedsLayout()
    }

    func resolveLayout(forWidth rawWidth: CGFloat) -> CGSize {
        let snapshot = buildOrReuseSnapshot(forWidth: rawWidth)
        return CGSize(width: snapshot.width, height: snapshot.totalHeight)
    }

    private func buildOrReuseSnapshot(forWidth rawWidth: CGFloat) -> LayoutSnapshot {
        let width = max(1, rawWidth)
        let widthHalfPt = Int((width * 2).rounded())
        if let cached = cachedLayout, cached.widthHalfPt == widthHalfPt {
            return cached
        }
        guard let typography = currentTypography, let fonts = currentFonts else {
            return LayoutSnapshot(widthHalfPt: widthHalfPt, width: width, totalHeight: 0, items: [])
        }

        var items: [LayoutItem] = []
        items.reserveCapacity(currentBlocks.count)
        let indent = typography.indent
        let markerSpacing = typography.listMarkerSpacing
        let hairline = typography.hairline
        var y: CGFloat = 0

        let reuseCount: Int
        let consumedPreviousLayout: Bool
        if let prev = previousLayout,
           prev.widthHalfPt == widthHalfPt,
           previousLayoutValidPrefixCount > 0,
           previousLayoutValidPrefixCount <= prev.items.count,
           previousLayoutValidPrefixCount <= currentBlocks.count
        {
            reuseCount = previousLayoutValidPrefixCount
            items.append(contentsOf: prev.items[0..<reuseCount])
            y = prev.items[reuseCount - 1].blockFrame.maxY
            consumedPreviousLayout = true
        } else {
            reuseCount = 0
            consumedPreviousLayout = false
        }

        for index in reuseCount..<currentBlocks.count {
            let block = currentBlocks[index]
            let prepared = preparedBlocks[index]
            if index > 0 {
                y += typography.gap(before: index, in: currentBlocks)
            }

            let leadingIndent: CGFloat
            if block.listDepth > 0 {
                if case .listItem = block.kind {
                    leadingIndent = CGFloat(block.listDepth - 1) * indent
                } else {
                    leadingIndent = CGFloat(block.listDepth) * indent
                }
            } else {
                leadingIndent = 0
            }

            let quoteOffset = CGFloat(block.quoteDepth) * 11
            let contentX = leadingIndent + quoteOffset
            let contentWidth = max(1, width - contentX)
            let contentWidthHalfPt = Int((contentWidth * 2).rounded())

            let blockHeight: CGFloat
            let itemKind: LayoutItem.Kind

            switch prepared {
            case .text(let attr, let singleLineCandidate, let fallbackLineHeight):
                let height: CGFloat
                if let hit = blockHeightCache.value(for: block.renderID), hit.widthHalfPt == contentWidthHalfPt {
                    height = hit.height
                } else {
                    height = ChatMarkdownNativePreparedBlock.measureAttributedHeight(
                        attr,
                        maxWidth: contentWidth,
                        singleLineCandidate: singleLineCandidate,
                        fallbackLineHeight: fallbackLineHeight)
                    blockHeightCache.insert((contentWidthHalfPt, height), for: block.renderID)
                }
                blockHeight = height
                itemKind = .text(attr, CGRect(x: contentX, y: y, width: contentWidth, height: height))

            case .listItem(let markerAttr, let markerSize, let bodyAttr, let singleLineCandidate, let fallbackLineHeight):
                let markerColWidth = max(indent - 6, markerSize.width)
                let markerX = contentX + markerColWidth - markerSize.width
                let bodyX = contentX + markerColWidth + markerSpacing
                let bodyWidth = max(1, width - bodyX)
                let bodyWidthHalfPt = Int((bodyWidth * 2).rounded())
                let bodyHeight: CGFloat
                if let hit = blockHeightCache.value(for: block.renderID), hit.widthHalfPt == bodyWidthHalfPt {
                    bodyHeight = hit.height
                } else {
                    bodyHeight = ChatMarkdownNativePreparedBlock.measureAttributedHeight(
                        bodyAttr,
                        maxWidth: bodyWidth,
                        singleLineCandidate: singleLineCandidate,
                        fallbackLineHeight: fallbackLineHeight)
                    blockHeightCache.insert((bodyWidthHalfPt, bodyHeight), for: block.renderID)
                }
                blockHeight = max(markerSize.height, bodyHeight)
                itemKind = .listItem(
                    marker: markerAttr,
                    markerFrame: CGRect(x: markerX, y: y, width: markerSize.width, height: markerSize.height),
                    body: bodyAttr,
                    bodyFrame: CGRect(x: bodyX, y: y, width: bodyWidth, height: bodyHeight))

            case .code(let highlighted, let codeSize, let headerLanguage):
                let m = ChatMarkdownCodeCardUIView.metrics(
                    codeSize: codeSize,
                    headerLanguage: headerLanguage,
                    fonts: fonts,
                    density: typography.density,
                    hairline: hairline)
                blockHeight = m.totalHeight
                itemKind = .code(
                    blockID: block.renderID,
                    rawCode: block.text,
                    highlighted: highlighted,
                    codeSize: codeSize,
                    headerLanguage: headerLanguage,
                    frame: CGRect(x: contentX, y: y, width: contentWidth, height: blockHeight))

            case .table(let preparedTable):
                let measured: (totalWidth: CGFloat, rowHeights: [CGFloat], totalHeight: CGFloat)
                if let hit = tableLayoutCache.value(for: block.renderID), hit.widthHalfPt == contentWidthHalfPt {
                    measured = (hit.totalWidth, hit.rowHeights, hit.totalHeight)
                } else {
                    measured = ChatMarkdownNativeTableRenderer.measure(
                        preparedTable,
                        availableWidth: contentWidth,
                        minimumColumnWidth: typography.minimumColumnWidth)
                    tableLayoutCache.insert(
                        (contentWidthHalfPt, measured.totalWidth, measured.rowHeights, measured.totalHeight),
                        for: block.renderID)
                }
                blockHeight = measured.totalHeight
                let frame = CGRect(x: contentX, y: y, width: contentWidth, height: blockHeight)
                if measured.totalWidth <= contentWidth + 0.5 {
                    itemKind = .inlineTable(
                        prepared: preparedTable,
                        totalWidth: measured.totalWidth,
                        rowHeights: measured.rowHeights,
                        frame: frame)
                } else {
                    itemKind = .scrollingTable(
                        blockID: block.renderID,
                        prepared: preparedTable,
                        totalWidth: measured.totalWidth,
                        rowHeights: measured.rowHeights,
                        totalHeight: measured.totalHeight,
                        frame: frame)
                }

            case .thematicBreak:
                blockHeight = 8 + hairline
                itemKind = .thematicBreak(CGRect(x: contentX, y: y + 4, width: contentWidth, height: hairline))
            }

            var quoteBars: [CGRect] = []
            if block.quoteDepth > 0 {
                quoteBars.reserveCapacity(block.quoteDepth)
                for q in 0..<block.quoteDepth {
                    quoteBars.append(CGRect(
                        x: leadingIndent + CGFloat(q) * 11,
                        y: y,
                        width: 3,
                        height: blockHeight))
                }
            }

            items.append(LayoutItem(
                blockID: block.renderID,
                hasLinks: block.hasAnyLinks,
                blockFrame: CGRect(x: leadingIndent, y: y, width: max(1, width - leadingIndent), height: blockHeight),
                quoteBars: quoteBars,
                kind: itemKind))
            y += blockHeight
        }

        let snapshot = LayoutSnapshot(widthHalfPt: widthHalfPt, width: width, totalHeight: y, items: items)
        cachedLayout = snapshot
        if consumedPreviousLayout {
            previousLayout = nil
            previousLayoutValidPrefixCount = 0
        }
        return snapshot
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, let typography = currentTypography, let fonts = currentFonts else { return }
        let snapshot = buildOrReuseSnapshot(forWidth: bounds.width)
        let styleKey = currentStyleKey ?? typography.styleKey
        currentStyleKey = styleKey
        let scale = resolvedContentsScale
        let currentEnv = LayoutEnvironmentKey(
            widthHalfPt: snapshot.widthHalfPt,
            styleKey: styleKey,
            colorScheme: typography.colorScheme,
            themeColors: typography.themeColors,
            contentsScale: scale)

        let itemCount = snapshot.items.count
        let envUnchanged = (lastLayoutEnv == currentEnv)
        let prefixCount = envUnchanged
            ? min(laidOutPrefixLimit, laidOutItems.count, itemCount)
            : 0

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        if blockContentLayer.frame != bounds {
            blockContentLayer.frame = bounds
        }

        if envUnchanged && prefixCount == itemCount && prefixCount == laidOutItems.count {
            return
        }

        var usedCodeCards: Int
        var usedTableScrolls: Int
        var tailPreviousActive: [BlockLayerSlotKey: ChatMarkdownBlockLayer]

        if prefixCount > 0 {
            let prefixState = laidOutItems[prefixCount - 1]
            let slotStart = prefixState.slotKeyEnd
            usedCodeCards = prefixState.codeCardsEnd
            usedTableScrolls = prefixState.tableScrollsEnd

            let tailSlotCount = laidOutSlotKeys.count - slotStart
            tailPreviousActive = Dictionary(minimumCapacity: tailSlotCount)
            if tailSlotCount > 0 {
                for slotIndex in slotStart..<laidOutSlotKeys.count {
                    let key = laidOutSlotKeys[slotIndex]
                    if let layer = activeBlockLayers.removeValue(forKey: key) {
                        tailPreviousActive[key] = layer
                    }
                }
                laidOutSlotKeys.removeLast(tailSlotCount)
            }
            if laidOutItems.count > prefixCount {
                laidOutItems.removeLast(laidOutItems.count - prefixCount)
            }
        } else {
            usedCodeCards = 0
            usedTableScrolls = 0
            tailPreviousActive = activeBlockLayers
            activeBlockLayers.removeAll(keepingCapacity: true)
            laidOutSlotKeys.removeAll(keepingCapacity: true)
            laidOutItems.removeAll(keepingCapacity: true)
        }

        laidOutItems.reserveCapacity(itemCount)

        var cachedRaisedColor: UIColor?
        var cachedBgColor: UIColor?
        func resolvedTableColors() -> (raised: UIColor, bg: UIColor) {
            let raised = cachedRaisedColor ?? {
                let c = UIColor(typography.themeColors.raised)
                cachedRaisedColor = c
                return c
            }()
            let bg = cachedBgColor ?? {
                let c = UIColor(typography.themeColors.background)
                cachedBgColor = c
                return c
            }()
            return (raised, bg)
        }

        func placeBlockLayers(
            blockID: UInt64,
            origin: CGPoint,
            layerWidth: CGFloat,
            totalHeight: CGFloat,
            localQuoteBars: [CGRect],
            localGeometry: ChatMarkdownBlockLayer.LocalGeometry,
            payloadKind: ChatMarkdownBlockLayer.PayloadKind,
            isLastItem: Bool
        ) {
            guard layerWidth > 0, totalHeight > 0 else { return }
            let stripCount: Int
            if totalHeight > Self.maxUnslicedBlockHeight {
                stripCount = Int(ceil(totalHeight / Self.blockStripHeight))
            } else {
                stripCount = 1
            }

            for stripIndex in 0..<stripCount {
                let stripOffsetY = stripCount == 1 ? 0 : CGFloat(stripIndex) * Self.blockStripHeight
                let stripHeight = stripCount == 1
                    ? totalHeight
                    : min(Self.blockStripHeight, totalHeight - stripOffsetY)
                guard stripHeight > 0 else { continue }

                var occurrence = 0
                var slotKey = BlockLayerSlotKey(blockID: blockID, stripIndex: stripIndex, occurrence: occurrence)
                while activeBlockLayers[slotKey] != nil {
                    occurrence += 1
                    slotKey = BlockLayerSlotKey(blockID: blockID, stripIndex: stripIndex, occurrence: occurrence)
                }

                let blockLayer: ChatMarkdownBlockLayer
                if let reused = tailPreviousActive.removeValue(forKey: slotKey) {
                    blockLayer = reused
                } else if isLastItem,
                          stripIndex == stripCount - 1,
                          tailPreviousActive.count == 1,
                          let orphanKey = tailPreviousActive.keys.first,
                          let orphan = tailPreviousActive.removeValue(forKey: orphanKey)
                {
                    blockLayer = orphan
                } else if let pooled = blockLayerPool.popLast() {
                    blockLayer = pooled
                } else {
                    blockLayer = ChatMarkdownBlockLayer()
                    blockContentLayer.addSublayer(blockLayer)
                }

                let stripFrame = CGRect(
                    x: origin.x,
                    y: origin.y + stripOffsetY,
                    width: layerWidth,
                    height: stripHeight)
                let renderKey = ChatMarkdownBlockLayer.RenderKey(
                    blockID: blockID,
                    widthHalfPt: snapshot.widthHalfPt,
                    styleKey: styleKey,
                    colorScheme: typography.colorScheme,
                    themeColors: typography.themeColors,
                    contentsScale: scale,
                    stripIndex: stripIndex,
                    stripOffsetY: stripOffsetY,
                    localSize: CGSize(width: layerWidth, height: stripHeight),
                    localQuoteBars: localQuoteBars,
                    localGeometry: localGeometry)
                let payload = ChatMarkdownBlockLayer.Payload(
                    colorScheme: typography.colorScheme,
                    stripOffsetY: stripOffsetY,
                    localQuoteBars: localQuoteBars,
                    kind: payloadKind)
                blockLayer.configure(
                    renderKey: renderKey,
                    payload: payload,
                    frame: stripFrame,
                    contentsScale: scale)
                activeBlockLayers[slotKey] = blockLayer
                laidOutSlotKeys.append(slotKey)
            }
        }

        for itemIndex in prefixCount..<itemCount {
            let item = snapshot.items[itemIndex]
            let isLastItem = (itemIndex == itemCount - 1)
            let origin = item.blockFrame.origin
            let localQuoteBars: [CGRect] = item.quoteBars.isEmpty
                ? []
                : item.quoteBars.map { $0.offsetBy(dx: -origin.x, dy: -origin.y) }

            switch item.kind {
            case .code(let blockID, let rawCode, let highlighted, let codeSize, let headerLanguage, let frame):
                let card: ChatMarkdownCodeCardUIView
                if usedCodeCards < codeCardPool.count {
                    card = codeCardPool[usedCodeCards]
                } else {
                    card = ChatMarkdownCodeCardUIView()
                    codeCardPool.append(card)
                    addSubview(card)
                }
                usedCodeCards += 1
                card.isHidden = false
                card.configure(
                    blockID: blockID,
                    rawCode: rawCode,
                    highlightedCode: highlighted,
                    codeSize: codeSize,
                    headerLanguage: headerLanguage,
                    fonts: fonts,
                    typography: typography)
                if card.frame != frame {
                    card.frame = frame
                }
                if !localQuoteBars.isEmpty, let lastBar = localQuoteBars.last {
                    placeBlockLayers(
                        blockID: item.blockID,
                        origin: origin,
                        layerWidth: max(3, lastBar.maxX),
                        totalHeight: item.blockFrame.height,
                        localQuoteBars: localQuoteBars,
                        localGeometry: .quoteBarsOnly,
                        payloadKind: .quoteBarsOnly,
                        isLastItem: isLastItem)
                }

            case .scrollingTable(let blockID, let prepared, let totalWidth, let rowHeights, let totalHeight, let frame):
                let tableScroll: ChatMarkdownTableScrollUIView
                if usedTableScrolls < tableScrollPool.count {
                    tableScroll = tableScrollPool[usedTableScrolls]
                } else {
                    tableScroll = ChatMarkdownTableScrollUIView()
                    tableScrollPool.append(tableScroll)
                    addSubview(tableScroll)
                }
                usedTableScrolls += 1
                tableScroll.isHidden = false
                tableScroll.configure(
                    blockID: blockID,
                    prepared: prepared,
                    totalWidth: totalWidth,
                    rowHeights: rowHeights,
                    totalHeight: totalHeight,
                    typography: typography)
                if tableScroll.frame != frame {
                    tableScroll.frame = frame
                }
                if !localQuoteBars.isEmpty, let lastBar = localQuoteBars.last {
                    placeBlockLayers(
                        blockID: item.blockID,
                        origin: origin,
                        layerWidth: max(3, lastBar.maxX),
                        totalHeight: item.blockFrame.height,
                        localQuoteBars: localQuoteBars,
                        localGeometry: .quoteBarsOnly,
                        payloadKind: .quoteBarsOnly,
                        isLastItem: isLastItem)
                }

            case .text(let attr, let frame):
                let localFrame = frame.offsetBy(dx: -origin.x, dy: -origin.y)
                let layerWidth = max(item.blockFrame.width, localFrame.maxX)
                placeBlockLayers(
                    blockID: item.blockID,
                    origin: origin,
                    layerWidth: layerWidth,
                    totalHeight: item.blockFrame.height,
                    localQuoteBars: localQuoteBars,
                    localGeometry: .text(localFrame),
                    payloadKind: .text(attr, localFrame),
                    isLastItem: isLastItem)

            case .listItem(let marker, let markerFrame, let body, let bodyFrame):
                let localMarker = markerFrame.offsetBy(dx: -origin.x, dy: -origin.y)
                let localBody = bodyFrame.offsetBy(dx: -origin.x, dy: -origin.y)
                let layerWidth = max(item.blockFrame.width, max(localMarker.maxX, localBody.maxX))
                placeBlockLayers(
                    blockID: item.blockID,
                    origin: origin,
                    layerWidth: layerWidth,
                    totalHeight: item.blockFrame.height,
                    localQuoteBars: localQuoteBars,
                    localGeometry: .listItem(marker: localMarker, body: localBody),
                    payloadKind: .listItem(marker: marker, markerFrame: localMarker, body: body, bodyFrame: localBody),
                    isLastItem: isLastItem)

            case .inlineTable(let prepared, let totalWidth, let rowHeights, let frame):
                let localOrigin = CGPoint(x: frame.minX - origin.x, y: frame.minY - origin.y)
                let layerWidth = ceil(max(item.blockFrame.width, localOrigin.x + totalWidth))
                let colors = resolvedTableColors()
                placeBlockLayers(
                    blockID: item.blockID,
                    origin: origin,
                    layerWidth: layerWidth,
                    totalHeight: item.blockFrame.height,
                    localQuoteBars: localQuoteBars,
                    localGeometry: .inlineTable(origin: localOrigin, totalWidth: totalWidth, rowHeights: rowHeights),
                    payloadKind: .inlineTable(
                        prepared: prepared,
                        totalWidth: totalWidth,
                        rowHeights: rowHeights,
                        origin: localOrigin,
                        raisedColor: colors.raised,
                        backgroundColor: colors.bg),
                    isLastItem: isLastItem)

            case .thematicBreak(let frame):
                let localFrame = frame.offsetBy(dx: -origin.x, dy: -origin.y)
                let layerWidth = max(item.blockFrame.width, localFrame.maxX)
                placeBlockLayers(
                    blockID: item.blockID,
                    origin: origin,
                    layerWidth: layerWidth,
                    totalHeight: item.blockFrame.height,
                    localQuoteBars: localQuoteBars,
                    localGeometry: .thematicBreak(localFrame),
                    payloadKind: .thematicBreak(localFrame),
                    isLastItem: isLastItem)
            }

            laidOutItems.append(LaidOutItemPrefixState(
                slotKeyEnd: laidOutSlotKeys.count,
                codeCardsEnd: usedCodeCards,
                tableScrollsEnd: usedTableScrolls))
        }

        for unused in tailPreviousActive.values {
            unused.resetForPool()
            if blockLayerPool.count < Self.maxPooledBlockLayers {
                blockLayerPool.append(unused)
            } else {
                unused.removeFromSuperlayer()
            }
        }

        for index in usedCodeCards..<codeCardPool.count {
            codeCardPool[index].resetForPool()
        }
        if codeCardPool.count > max(6, usedCodeCards) {
            for extra in codeCardPool[max(6, usedCodeCards)...] {
                extra.removeFromSuperview()
            }
            codeCardPool.removeSubrange(max(6, usedCodeCards)...)
        }

        for index in usedTableScrolls..<tableScrollPool.count {
            tableScrollPool[index].resetForPool()
        }
        if tableScrollPool.count > max(4, usedTableScrolls) {
            for extra in tableScrollPool[max(4, usedTableScrolls)...] {
                extra.removeFromSuperview()
            }
            tableScrollPool.removeSubrange(max(4, usedTableScrolls)...)
        }

        lastLayoutEnv = currentEnv
        laidOutPrefixLimit = itemCount
        cachedElements = nil
    }

    func linkURL(at point: CGPoint) -> URL? {
        guard let snapshot = cachedLayout else { return nil }
        for item in snapshot.items where item.hasLinks && item.blockFrame.contains(point) {
            switch item.kind {
            case .text(let attr, let frame):
                if let url = Self.linkURL(in: attr, in: frame, at: point) { return url }
            case .listItem(_, _, let body, let bodyFrame):
                if let url = Self.linkURL(in: body, in: bodyFrame, at: point) { return url }
            case .inlineTable(let prepared, let totalWidth, let rowHeights, let frame):
                if let url = Self.tableLinkURL(
                    prepared: prepared, totalWidth: totalWidth, rowHeights: rowHeights,
                    origin: frame.origin, at: point) { return url }
            case .scrollingTable(let blockID, let prepared, let totalWidth, let rowHeights, _, let frame):
                if frame.contains(point),
                    let tableScroll = tableScrollPool.first(where: { !$0.isHidden && $0.lastBlockID == blockID })
                {
                    let gridPoint = tableScroll.gridView.convert(point, from: self)
                    let scrollPoint = tableScroll.scrollView.convert(point, from: self)
                    if tableScroll.scrollView.bounds.contains(scrollPoint),
                        let url = Self.tableLinkURL(
                            prepared: prepared, totalWidth: totalWidth, rowHeights: rowHeights,
                            origin: .zero, at: gridPoint)
                    {
                        return url
                    }
                }
            case .code(let blockID, _, let highlighted, let codeSize, _, let frame):
                if frame.contains(point),
                    let card = codeCardPool.first(where: { !$0.isHidden && $0.blockID == blockID })
                {
                    let scrollPoint = card.scrollView.convert(point, from: self)
                    guard card.scrollView.bounds.contains(scrollPoint) else { continue }
                    let canvasPoint = card.canvasView.convert(point, from: self)
                    let codeRect = CGRect(
                        x: card.horizontalPadding,
                        y: card.verticalPadding,
                        width: codeSize.width,
                        height: codeSize.height)
                    if let url = Self.linkURL(in: highlighted, in: codeRect, at: canvasPoint) { return url }
                }
            case .thematicBreak:
                continue
            }
        }
        return nil
    }

    @objc private func handleLinkTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended,
            let url = linkURL(at: gesture.location(in: self)),
            let linkActions
        else { return }
        _ = linkActions.handle(url)
    }

    private static func tableLinkURL(
        prepared: ChatMarkdownNativePreparedTable,
        totalWidth: CGFloat,
        rowHeights: [CGFloat],
        origin: CGPoint,
        at point: CGPoint
    ) -> URL? {
        let colCount = prepared.columns.count
        guard colCount > 0, !rowHeights.isEmpty else { return nil }
        let colWidth = totalWidth / CGFloat(colCount)
        let col = Int(floor((point.x - origin.x) / colWidth))
        guard col >= 0, col < colCount else { return nil }
        var rowY = origin.y
        for (rowIndex, rowHeight) in rowHeights.enumerated() {
            if point.y >= rowY && point.y < rowY + rowHeight {
                guard prepared.rows.indices.contains(rowIndex),
                    prepared.rows[rowIndex].indices.contains(col) else { return nil }
                let cellRect = CGRect(
                    x: origin.x + CGFloat(col) * colWidth + 8,
                    y: rowY + 8,
                    width: max(1, colWidth - 16),
                    height: max(1, rowHeight - 16))
                return linkURL(in: prepared.rows[rowIndex][col].text, in: cellRect, at: point)
            }
            rowY += rowHeight
        }
        return nil
    }

    private static func linkURL(in attr: NSAttributedString, in rect: CGRect, at point: CGPoint) -> URL? {
        guard rect.contains(point), attr.length > 0 else { return nil }
        var hasAnyLink = false
        attr.enumerateAttribute(.link, in: NSRange(location: 0, length: attr.length), options: []) { value, _, stop in
            if value != nil {
                hasAnyLink = true
                stop.pointee = true
            }
        }
        guard hasAnyLink else { return nil }
        let storage = NSTextStorage(attributedString: attr)
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: max(1, rect.width), height: max(1, rect.height)))
        container.lineFragmentPadding = 0
        container.maximumNumberOfLines = 0
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        layoutManager.ensureLayout(for: container)
        let localPoint = CGPoint(x: point.x - rect.minX, y: point.y - rect.minY)
        var fraction: CGFloat = 0
        let glyphIndex = layoutManager.glyphIndex(for: localPoint, in: container, fractionOfDistanceThroughGlyph: &fraction)
        guard glyphIndex < layoutManager.numberOfGlyphs else { return nil }
        let glyphRect = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyphIndex, length: 1), in: container)
        guard glyphRect.contains(localPoint) else { return nil }
        let charIndex = layoutManager.characterIndexForGlyph(at: glyphIndex)
        guard charIndex < attr.length else { return nil }
        return attr.attribute(.link, at: charIndex, effectiveRange: nil) as? URL
    }

    // MARK: Accessibility

    /// One element a block, a table's cells apart, each with its links as
    /// actions, and every code block's Copy button. Built only when something
    /// asks; a block that did not change keeps its elements, so VoiceOver
    /// keeps its place while an answer streams.
    override var accessibilityElements: [Any]? {
        get {
            if let cachedElements { return cachedElements }
            guard bounds.width > 0 else { return [] }
            layoutIfNeeded()
            let snapshot = buildOrReuseSnapshot(forWidth: bounds.width)
            var kept: [UInt64: (frame: CGRect, elements: [UIAccessibilityElement])] = [:]
            var built: [Any] = []
            for (block, item) in zip(currentBlocks, snapshot.items) {
                let elements: [UIAccessibilityElement]
                if let known = blockElements[block.renderID], known.frame == item.blockFrame {
                    elements = known.elements
                } else {
                    elements = makeElements(for: block, item)
                }
                kept[block.renderID] = (item.blockFrame, elements)
                switch item.kind {
                case .scrollingTable(let blockID, _, _, _, _, _):
                    guard let table = tableScrollPool.first(where: { $0.lastBlockID == blockID }) else { continue }
                    table.gridView.accessibilityElements = elements
                    built.append(table.gridView)
                case .code(let blockID, _, _, _, _, _):
                    if let card = codeCardPool.first(where: { !$0.isHidden && $0.blockID == blockID }) {
                        built.append(card.copyButton)
                    }
                    built += elements
                default:
                    built += elements
                }
            }
            blockElements = kept
            cachedElements = built
            return built
        }
        set {}
    }

    private func makeElements(for block: ChatMarkdownBlock, _ item: LayoutItem) -> [UIAccessibilityElement] {
        switch item.kind {
        case .inlineTable(_, let totalWidth, let rowHeights, let frame):
            return cellElements(of: block, in: self, origin: frame.origin, totalWidth: totalWidth, rowHeights: rowHeights)
        case .scrollingTable(let blockID, _, let totalWidth, let rowHeights, _, _):
            guard let table = tableScrollPool.first(where: { $0.lastBlockID == blockID }) else { return [] }
            return cellElements(
                of: block, in: table.gridView, origin: .zero, totalWidth: totalWidth, rowHeights: rowHeights)
        default:
            let label = ChatMarkdownSpeech.label(for: block)
            guard !label.isEmpty else { return [] }
            let isHeading = if case .heading = block.kind { true } else { false }
            return [element(
                in: self, label: label, frame: item.blockFrame, traits: isHeading ? .header : .staticText,
                links: ChatMarkdownSpeech.links(in: block, opensImages: opensImages, opensFiles: opensFiles))]
        }
    }

    private func cellElements(
        of block: ChatMarkdownBlock, in container: UIView, origin: CGPoint, totalWidth: CGFloat, rowHeights: [CGFloat]
    ) -> [UIAccessibilityElement] {
        guard let table = block.table, !table.columns.isEmpty else { return [] }
        let columnWidth = totalWidth / CGFloat(table.columns.count)
        return ChatMarkdownSpeech.rows(of: table).flatMap { $0 }.map { cell in
            element(
                in: container, label: cell.label,
                frame: CGRect(
                    x: origin.x + CGFloat(cell.column) * columnWidth,
                    y: origin.y + rowHeights.prefix(cell.row).reduce(0, +),
                    width: columnWidth, height: rowHeights[cell.row]),
                traits: .staticText,
                links: ChatMarkdownSpeech.links(
                    in: [table.rows[cell.row][cell.column]], opensImages: opensImages, opensFiles: opensFiles))
        }
    }

    private func element(
        in container: UIView, label: String, frame: CGRect, traits: UIAccessibilityTraits,
        links: [(title: String, url: URL)]
    ) -> UIAccessibilityElement {
        let element = UIAccessibilityElement(accessibilityContainer: container)
        element.accessibilityLabel = label
        element.accessibilityTraits = traits
        element.accessibilityFrameInContainerSpace = frame
        element.accessibilityCustomActions = links.map { link in
            UIAccessibilityCustomAction(name: link.title) { [weak self] _ in
                guard let linkActions = self?.linkActions else { return false }
                _ = linkActions.handle(link.url)
                return true
            }
        }
        return element
    }

    private var opensImages: Bool { currentTypography?.canOpenImages == true }
    private var opensFiles: Bool { currentTypography?.canOpenFiles == true }

    // MARK: Copying

    /// The text a long press at `point` copies: the block there, without the
    /// list marker that is drawn beside it.
    func copyText(at point: CGPoint) -> String? {
        guard let index = cachedLayout?.items.firstIndex(where: { $0.blockFrame.contains(point) }) else { return nil }
        let block = currentBlocks[index]
        let text = if case .listItem = block.kind { String(block.content.characters) } else { block.text }
        return text.isEmpty ? nil : text
    }

    @objc private func showCopyMenu(_ press: UILongPressGestureRecognizer) {
        let point = press.location(in: self)
        guard press.state == .began, copyText(at: point) != nil else { return }
        copyMenu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: point))
    }
}

extension ChatMarkdownDocumentUIView: @MainActor UIEditMenuInteractionDelegate {
    func editMenuInteraction(
        _ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration,
        suggestedActions: [UIMenuElement]
    ) -> UIMenu? {
        guard let text = copyText(at: configuration.sourcePoint) else { return nil }
        return UIMenu(children: [
            UIAction(title: String(localized: "Copy"), image: UIImage(systemName: "doc.on.doc")) { _ in
                UIPasteboard.general.string = text
            }
        ])
    }
}

extension ChatMarkdownDocumentUIView: UIGestureRecognizerDelegate {
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === linkTapGesture {
            return linkURL(at: gestureRecognizer.location(in: self)) != nil
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }
}

private struct ChatMarkdownNativeDocumentView: UIViewRepresentable {
    let blocks: [ChatMarkdownBlock]
    let typography: ChatMarkdownNativeTypography
    let linkActions: ChatMarkdownLinkActions
    let offersCopy: Bool

    static func resolvedProposalWidth(_ proposal: ProposedViewSize, uiView: UIView, fallback: CGFloat) -> CGFloat? {
        if let width = proposal.width, width <= 0 {
            return nil
        }
        if let width = proposal.width, width.isFinite {
            return width
        }
        return uiView.bounds.width > 0 ? uiView.bounds.width : fallback
    }

    func makeUIView(context: Context) -> ChatMarkdownDocumentUIView {
        let view = ChatMarkdownDocumentUIView()
        update(view)
        return view
    }

    func updateUIView(_ uiView: ChatMarkdownDocumentUIView, context: Context) {
        update(uiView)
    }

    private func update(_ view: ChatMarkdownDocumentUIView) {
        view.linkActions = linkActions
        view.offersCopy = offersCopy
        view.apply(blocks: blocks, typography: typography)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ChatMarkdownDocumentUIView, context: Context) -> CGSize? {
        guard let targetWidth = Self.resolvedProposalWidth(proposal, uiView: uiView, fallback: 320) else {
            return .zero
        }
        return uiView.resolveLayout(forWidth: targetWidth)
    }
}
