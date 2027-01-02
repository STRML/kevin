import Foundation
import SwiftUI
import Testing
import UIKit

@testable import Heeler

@MainActor
@Suite("Ambition markdown and terminal surface contracts")
struct AmbitionMarkdownSurfaceTests {
    private static func makeTypography(
        canOpenImages: Bool = true,
        canOpenFiles: Bool = true
    ) -> ChatMarkdownNativeTypography {
        ChatMarkdownNativeTypography.make(
            chatFonts: ChatSemanticFonts(size: .large, percent: 100, reading: .inherited),
            reading: .inherited,
            chatFont: .system,
            colorScheme: .dark,
            density: .defaultValue,
            themeColors: .system,
            displayScale: 2,
            isMuted: false,
            usesFootnoteScale: false,
            nextLineGap: 4,
            blankLineGap: 16,
            aboveHeadingGap: 24,
            belowHeadingGap: 12,
            standardIndent: 18,
            minimumColumnWidth: 72,
            canOpenImages: canOpenImages,
            canOpenFiles: canOpenFiles)
    }

    private static func findSubviews<T: UIView>(of type: T.Type, in root: UIView) -> [T] {
        var result: [T] = []
        if let match = root as? T { result.append(match) }
        for child in root.subviews {
            result.append(contentsOf: findSubviews(of: type, in: child))
        }
        return result
    }

    // MARK: - ChatBoundedLRUCache

    @Test func boundedLRUCachePeekPreservesOrderAndRemoveAllWhereUpdatesLinks() {
        var cache = ChatBoundedLRUCache<String, Int>(capacity: 3)
        cache.insert(1, for: "a")
        cache.insert(2, for: "b")
        cache.insert(3, for: "c")

        // Peek must not promote "a".
        #expect(cache.peek("a") == 1)
        cache.insert(4, for: "d")
        #expect(cache.peek("a") == nil)
        #expect(cache.count == 3)

        let removed = cache.removeAll { $0 == "c" || $0 == "d" }
        #expect(removed == 2)
        #expect(cache.count == 1)
        #expect(cache.peek("b") == 2)
    }

    // MARK: - ChatMarkdown fence tracker & incremental math parity

    @Test func advanceFenceStateHandlesBackticksTildesIndentAndMismatch() {
        var char: Character?
        var length = 0

        #expect(!ChatMarkdown.advanceFenceState(line: "plain text", char: &char, length: &length))
        #expect(!ChatMarkdown.advanceFenceState(line: "    ```swift", char: &char, length: &length))
        #expect(ChatMarkdown.advanceFenceState(line: "   ```swift", char: &char, length: &length))
        #expect(char == "`" && length == 3)
        // Shorter or mismatched lines remain inside the fence.
        #expect(ChatMarkdown.advanceFenceState(line: "``", char: &char, length: &length))
        #expect(ChatMarkdown.advanceFenceState(line: "~~~", char: &char, length: &length))
        #expect(char == "`" && length == 3)
        // Longer matching fence closes it.
        #expect(ChatMarkdown.advanceFenceState(line: "````  ", char: &char, length: &length))
        #expect(char == nil && length == 0)
        // Tilde fence with maxLeadingSpaces: .max opens even when indented 4 spaces.
        #expect(ChatMarkdown.advanceFenceState(line: "    ~~~", char: &char, length: &length, maxLeadingSpaces: .max))
        #expect(char == "~" && length == 3)
    }

    @Test func incrementalParseMatchesFullParseForDoubleDollarAndBracketDisplayMath() {
        let prefix = String(repeating: "Line with $x^2$ and $\\alpha$. ", count: 20)
        let source = """
            \(prefix)

            $$
            a^2 + b^2 = c^2
            $$

            \\[
            E = mc^2
            \\]

            \\[\\frac{1}{2}\\]

            ```tex
            $$ignored$$
            ```
            """
        let full = ChatMarkdown.blocks(from: source)
        let (inc, _) = ChatMarkdown.blocksIncremental(from: source, previousState: nil)
        #expect(inc.map(\.kind) == full.map(\.kind))
        #expect(inc.map(\.text) == full.map(\.text))
        #expect(inc.map(\.isDisplayMath) == full.map(\.isDisplayMath))
    }

    // MARK: - Unified native ChatMarkdownDocumentUIView

    @Test func readsAsOneRendersLinksAndTasksInSingleNativeDocumentView() throws {
        let source = """
            # Title

            Visit [Example](https://example.com) and see `/var/empty/shot.png`.

            - [ ] First open task
            - [x] Second done task

            ```swift
            let x = 1
            ```

            | Col | Link |
            | --- | --- |
            | Row | [Docs](https://example.org/docs) |
            """
        let blocks = ChatMarkdown.blocks(from: source)
        #expect(blocks.contains { $0.hasAnyLinks })
        #expect(blocks.contains { $0.kind == .listItem(marker: ChatMarkdownBlock.openTask) })
        #expect(blocks.contains { $0.kind == .listItem(marker: ChatMarkdownBlock.doneTask) })

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        defer { window.isHidden = true }

        let root = ChatMarkdownView(blocks: blocks)
            .environment(\.chatMarkdownReadsAsOne, true)
            .environment(\.chatImageOpener, ChatImageOpener { _, _ in })
        let host = UIHostingController(rootView: root)
        host.view.frame = CGRect(x: 0, y: 0, width: 360, height: 800)
        window.rootViewController = host
        window.isHidden = false
        window.layoutIfNeeded()

        let docViews = Self.findSubviews(of: ChatMarkdownDocumentUIView.self, in: host.view)
        #expect(docViews.count == 1)
        let docView = try #require(docViews.first)
        #expect(docView.layer.contents == nil)

        // Task checkboxes expose their labels through accessibilityElements.
        let a11yText = (docView.accessibilityElements ?? [])
            .compactMap { ($0 as? UIAccessibilityElement)?.accessibilityLabel }
            .joined(separator: " ")
        #expect(a11yText.contains("Unchecked"))
        #expect(a11yText.contains("Checked"))

        // Hit-test the web link on the paragraph row directly.
        let docSize = docView.resolveLayout(forWidth: 360)
        docView.frame = CGRect(origin: .zero, size: docSize)
        docView.layoutIfNeeded()
        var foundLinkURL: URL?
        for y in stride(from: 0.0, through: docSize.height, by: 4.0) {
            for x in stride(from: 10.0, through: 340.0, by: 10.0) {
                if let url = docView.linkURL(at: CGPoint(x: x, y: y)), url.host == "example.com" {
                    foundLinkURL = url
                    break
                }
            }
            if foundLinkURL != nil { break }
        }
        #expect(foundLinkURL == URL(string: "https://example.com"))
        #expect(docView.linkURL(at: CGPoint(x: 355, y: 2)) == nil)
    }

    /// A GitHub body or a file preview is read and copied block by block. A
    /// Chat row has its own menu, so the document inside one offers none.
    @Test func aMountedDocumentReadsAndCopiesBlockByBlockExceptInsideAChatRow() throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        defer { window.isHidden = true }
        func mount(_ root: some View) throws -> ChatMarkdownDocumentUIView {
            let host = UIHostingController(rootView: root)
            window.rootViewController = host
            window.isHidden = false
            window.layoutIfNeeded()
            return try #require(Self.findSubviews(of: ChatMarkdownDocumentUIView.self, in: host.view).first)
        }
        func offersCopy(_ document: ChatMarkdownDocumentUIView) -> Bool {
            document.interactions.contains { $0 is UIEditMenuInteraction }
                && document.gestureRecognizers?.contains { $0 is UILongPressGestureRecognizer } == true
        }
        let blocks = ChatMarkdown.blocks(from: "# Title\n\nSee [docs](https://example.com) here.")

        var opened: [URL] = []
        let document = try mount(
            ChatMarkdownView(blocks: blocks)
                .environment(\.openURL, OpenURLAction { url in
                    opened.append(url)
                    return .handled
                }))
        let elements = try #require(document.accessibilityElements as? [UIAccessibilityElement])
        #expect(elements.map(\.accessibilityLabel) == ["Title", "See docs here."])
        let action = try #require(elements.last?.accessibilityCustomActions?.first)
        #expect(action.name == "docs")
        #expect(action.actionHandler?(action) == true)
        #expect(opened.map(\.absoluteString) == ["https://example.com"])
        #expect(offersCopy(document))
        let title = try #require(elements.first).accessibilityFrameInContainerSpace
        #expect(document.copyText(at: CGPoint(x: title.midX, y: title.midY)) == "Title")

        let plan = ChatRow(
            id: .entry(ChatEntryID("plan")),
            content: .plan(ChatPlan(text: "# Title", status: .succeeded), blocks: blocks), revision: 1, topSpacing: 0)
        let actions = ChatRowActions(
            toggle: { _ in }, loadOlder: {}, copy: { _ in }, selectText: { _ in }, missingOutputText: "")
        let hosted = try mount(ChatRowView(row: plan, isExpanded: false, actions: actions))
        #expect(!offersCopy(hosted))
    }

    @Test func nativeFontPackAddsImageAttachmentOnlyWhenEnabled() throws {
        let blocks = ChatMarkdown.blocks(from: "Open `/var/empty/shot.png` now.")
        let block = try #require(blocks.first)
        #expect(block.hasImageLinks)

        let fonts = ChatMarkdownNativeFontPack(typography: Self.makeTypography(canOpenImages: true))
        let withSymbol = fonts.attributedString(
            runs: ChatMarkdownBlockPayload.runs(of: block.content),
            plainText: block.text,
            hasAnyInlineIntent: block.hasAnyInlineIntent,
            hasAnyLinks: block.hasAnyLinks,
            enablesImageSymbols: true,
            baseFont: fonts.body,
            baseColor: .label)
        let withoutSymbol = fonts.attributedString(
            runs: ChatMarkdownBlockPayload.runs(of: block.content),
            plainText: block.text,
            hasAnyInlineIntent: block.hasAnyInlineIntent,
            hasAnyLinks: block.hasAnyLinks,
            enablesImageSymbols: false,
            baseFont: fonts.body,
            baseColor: .label)

        var sawAttachment = false
        withSymbol.enumerateAttribute(.attachment, in: NSRange(location: 0, length: withSymbol.length)) { value, _, _ in
            if value is NSTextAttachment { sawAttachment = true }
        }
        var sawAttachmentDisabled = false
        withoutSymbol.enumerateAttribute(.attachment, in: NSRange(location: 0, length: withoutSymbol.length)) { value, _, _ in
            if value is NSTextAttachment { sawAttachmentDisabled = true }
        }
        #expect(sawAttachment)
        #expect(!sawAttachmentDisabled)
    }

    @Test func nativeTypographyGapMatchesHeadingAndReadingScaleRules() throws {
        let heading = try #require(ChatMarkdown.blocks(from: "# Heading").first)
        let paragraph = try #require(ChatMarkdown.blocks(from: "Body").first.map { $0.withBlankLineBefore(true) })
        let nextLine = try #require(ChatMarkdown.blocks(from: "Next").first)

        #expect(
            ChatMarkdownNativeTypography.gap(
                before: paragraph, previous: nil, factor: 1,
                nextLineGap: 4, blankLineGap: 16, aboveHeadingGap: 24, belowHeadingGap: 12) == 0)
        #expect(
            ChatMarkdownNativeTypography.gap(
                before: paragraph, previous: heading, factor: 1,
                nextLineGap: 4, blankLineGap: 16, aboveHeadingGap: 24, belowHeadingGap: 12) == 12)
        #expect(
            abs(ChatMarkdownNativeTypography.gap(
                before: heading.withBlankLineBefore(true), previous: paragraph, factor: 0.55,
                nextLineGap: 4, blankLineGap: 16, aboveHeadingGap: 24, belowHeadingGap: 12) - 13.2) < 0.001)
        #expect(
            ChatMarkdownNativeTypography.gap(
                before: nextLine, previous: paragraph, factor: 1,
                nextLineGap: 4, blankLineGap: 16, aboveHeadingGap: 24, belowHeadingGap: 12) == 4)
    }

    // MARK: - GitHubBody characterization

    @Test func gitHubBodyLayoutHandlesCommentsMediaTablesAndLargeSections() throws {
        let media1 = GitHubMedia(
            kind: .image,
            url: try #require(URL(string: "https://example.com/pic1.png")),
            keys: ["url:https://example.com/pic1.png"],
            width: 320,
            height: 200)
        let media2 = GitHubMedia(
            kind: .image,
            url: try #require(URL(string: "https://example.com/pic2.png")),
            keys: ["url:https://example.com/pic2.png"],
            width: 160,
            height: 100)
        let markdown = "Intro<!-- hidden -->\r\n\r\n![Alt](https://example.com/pic1.png)\r\n\r\nLine1<br>Line2\r\n\r\n| H | M |\r\n| - | - |\r\n| T | ![Cell](https://example.com/pic2.png) |"
        let layout = GitHubBody.layout(markdown: markdown, media: [media1, media2])

        #expect(layout.elements.contains { element in
            if case .media(let group, _) = element { return group.items.count == 1 }
            return false
        })
        #expect(layout.elements.contains { element in
            if case .table(let table, _) = element { return table.rows.count == 2 && !table.rows[1][1].items.isEmpty }
            return false
        })
        #expect(!layout.elements.contains { element in
            if case .block(let block) = element { return block.text.contains("hidden") }
            return false
        })

        // Sections never split inside a fenced block.
        let fenced = "Header\n\n```text\n" + String(repeating: "line\n\n", count: 80) + "```\n\nFooter"
        let parts = GitHubBody.sections(of: fenced, limit: 200)
        #expect(parts.count >= 2)
        #expect(parts.joined(separator: "\n") == fenced)
    }

    // MARK: - ChatSwarmCollectionLayout LRU

    @Test func swarmCollectionLayoutUsesBoundedLRUForMeasurements() {
        let layout = ChatSwarmCollectionLayout<Int>(maximumMeasuredEntries: 2)
        let m1 = ChatMeasuredHeight(height: 40, width: 320, contentSizeCategory: "L", revision: 1)
        let m2 = ChatMeasuredHeight(height: 50, width: 320, contentSizeCategory: "L", revision: 1)
        let m3 = ChatMeasuredHeight(height: 60, width: 320, contentSizeCategory: "L", revision: 1)
        layout.seedMeasurements([1: m1, 2: m2])
        #expect(layout.measuredCount == 2)
        layout.seedMeasurements([3: m3])
        #expect(layout.measuredCount == 2)
        layout.forgetMeasurements(keeping: [3])
        #expect(layout.measuredCount == 1)
        #expect(layout.hasMeasuredHeight(for: 3))
    }

    // MARK: - TerminalAttachLifecycle via AgentAttachStore & ShellTerminalStore

    @Test func agentAndShellStoresShareLifecycleWhilePreservingDivergentRules() async {
        var onStage = true
        let agent = AgentAttachStore(
            target: "pane-1",
            paneTitle: "Agent",
            transportGeneration: 1,
            isOnStage: { onStage },
            runTerminal: { _, _ in },
            closePane: {})
        onStage = false
        agent.viewDidResize(cols: 80, rows: 24)
        #expect(!agent.canAcceptResize)
        await agent.leave().value
        #expect(agent.hasLeft)

        let shellIdentity = ShellTerminalIdentity(
            paneID: "pane-shell",
            tabID: "tab-1",
            terminalID: "term-1")
        onStage = true
        let shell = ShellTerminalStore(
            identity: shellIdentity,
            transportGeneration: 1,
            takeover: false,
            isOnStage: { onStage },
            runTerminal: { _, _ in })
        #expect(shell.terminalStatus == .waitingForSize || shell.terminalStatus == .connecting)
        shell.takeOverTerminal()
        await shell.leave().value
    }
}
