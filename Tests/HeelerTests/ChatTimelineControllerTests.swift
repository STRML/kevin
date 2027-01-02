import CoreGraphics
import Foundation
import Observation
import SwiftUI
import Testing
import UIKit
import os

@testable import Heeler

/// Entries the timeline suites share.
enum ChatTimelineFixture {
    /// A conversation of user prompts, tool calls and answers of varied
    /// length; the same index always makes the same entry.
    static func entries(_ range: Range<Int>) -> [ChatEntry] {
        range.map { index in
            let content: ChatEntry.Content
            switch index % 4 {
            case 0:
                content = .user(ChatUserMessage(text: "Question \(index): what changed in this part?"))
            case 1:
                let output = (1...12).map { "line \($0) of output from step \(index)" }.joined(separator: "\n")
                content = .tool(
                    ChatToolActivity(
                        kind: .command, name: "Bash", title: "ls -la src/\(index)", status: .succeeded,
                        preview: ChatToolPreview(text: output, isTruncated: false)))
            default:
                content = .assistant(
                    ChatAssistantMessage(
                        text: "Answer \(index). "
                            + String(repeating: "This sentence adds a little length. ", count: 1 + index % 9)))
            }
            return ChatEntry(id: ChatEntryID("e\(index)"), sourceOffset: UInt64(index) * 100, content: content)
        }
    }
}

@MainActor
@Suite("Chat timeline model")
struct ChatTimelineModelTests {
    @Test func publishesTheNewestRequestAndNumbersConversations() async {
        let model = ChatTimelineModel()
        let entries = ChatTimelineFixture.entries(0..<5)
        model.update(conversation: 7, input: ChatTimelineInput(entries: Array(entries.prefix(2))), isReady: false)
        model.update(conversation: 7, input: ChatTimelineInput(entries: entries), isReady: true)
        await model.settled()
        #expect(model.state.rows.map(\.id) == entries.map { .entry($0.id) })
        #expect(model.state.isReady)
        let generation = model.state.generation
        let revision = model.state.revision

        model.update(conversation: 7, input: ChatTimelineInput(entries: entries), isReady: false)
        await model.settled()
        #expect(model.state.generation == generation)
        #expect(model.state.revision > revision)
        #expect(model.state.isReady, "readiness holds within one conversation")

        model.update(conversation: 8, input: ChatTimelineInput(), isReady: false)
        await model.settled()
        #expect(model.state.generation == generation + 1)
        #expect(model.state.rows.isEmpty)
        #expect(!model.state.isReady)
    }

    @Test func aStreamedTokenInvalidatesReadersOfTheRowsButNotOfReadiness() async {
        let model = ChatTimelineModel()
        var entries = ChatTimelineFixture.entries(0..<3)
        model.update(conversation: 1, input: ChatTimelineInput(entries: entries), isReady: true)
        await model.settled()
        #expect(model.isReady && model.hasRows)

        let chrome = OSAllocatedUnfairLock(initialState: 0)
        let rows = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = (model.isReady, model.hasRows, model.latest.revision)
        } onChange: {
            chrome.withLock { $0 += 1 }
        }
        withObservationTracking { _ = model.state } onChange: { rows.withLock { $0 += 1 } }

        entries[2].content = .assistant(ChatAssistantMessage(text: "Answer 2, a token longer."))
        model.update(conversation: 1, input: ChatTimelineInput(entries: entries), isReady: true)
        await model.settled()
        #expect(rows.withLock { $0 } == 1)
        #expect(chrome.withLock { $0 } == 0)

        model.reset()
        #expect(!model.isReady && !model.hasRows)
        #expect(chrome.withLock { $0 } == 1)
    }

    @Test func updateIfNeededSkipsIdenticalRequestAndUpdatesSignalsSynchronously() async {
        let model = ChatTimelineModel()
        let entries = ChatTimelineFixture.entries(0..<3)
        let input = ChatTimelineInput(entries: entries)
        let cachedSignals = ChatTurnSignals(activity: .idle, foldsFinishedTurns: true, isLive: false)
        model.updateIfNeeded(conversation: 1, input: input, signals: cachedSignals, isReady: true)
        await model.settled()

        let revisionAfterBuild = model.state.revision
        let generation = model.state.generation
        let rowID = ChatRowID.entry(entries[0].id)
        let measured = ChatMeasuredHeight(height: 84, width: 390, contentSizeCategory: "L|system", revision: 1)
        model.recordMeasuredHeight(measured, for: rowID, generation: generation)
        #expect(model.measuredHeights[rowID] == measured)

        // Identical feed on surface re-mount is a no-op.
        model.updateIfNeeded(conversation: 1, input: input, signals: cachedSignals, isReady: true)
        #expect(model.state.revision == revisionAfterBuild)

        // Signal-only change (e.g. cache confirmed live) updates synchronously on MainActor
        // without waiting on the async row builder.
        let liveSignals = ChatTurnSignals(activity: .idle, foldsFinishedTurns: true, isLive: true)
        model.updateIfNeeded(conversation: 1, input: input, signals: liveSignals, isReady: true)
        #expect(model.state.revision == revisionAfterBuild + 1)
        #expect(model.state.signals == liveSignals)
        #expect(model.measuredHeights[rowID] == measured)

        model.reset()
        #expect(model.state.rows.isEmpty)
        #expect(model.measuredHeights.isEmpty)
    }
}

@Suite("Chat row builder")
struct ChatRowBuilderTests {
    @Test func unchangedEntriesKeepTheirRevisionAndChangedOnesMove() async {
        let builder = ChatRowBuilder()
        var entries = ChatTimelineFixture.entries(0..<4)
        let first = await builder.rows(for: ChatTimelineInput(entries: entries))
        if case .assistant(var message) = entries[2].content {
            message.text += " Edited."
            entries[2].content = .assistant(message)
        }
        let second = await builder.rows(for: ChatTimelineInput(entries: entries))
        #expect(first.map(\.id) == second.map(\.id))
        #expect(first[0].revision == second[0].revision)
        #expect(first[1].revision == second[1].revision)
        #expect(first[2].revision != second[2].revision)
        #expect(first[3].revision == second[3].revision)
        guard case .assistant(let source, let blocks) = second[2].content else {
            Issue.record("expected an assistant row")
            return
        }
        #expect(source.hasSuffix("Edited."))
        #expect(!blocks.isEmpty)
    }

    /// A streamed token changes one block: the others keep the identity the
    /// view draws and measures them under, even where the parser cannot settle
    /// them yet, and only the changed one comes with a payload to draw.
    @Test(arguments: ["- item one\n- item `two`\n- item thr", "First.\n\nSecond `code`.\n\n```swift\nlet a = 1"])
    func aStreamedTokenKeepsEveryBlockItLeftAloneAndPreparesTheOneItChanged(_ text: String) async throws {
        let builder = ChatRowBuilder()
        func row(_ text: String, _ revision: Int) async throws -> ChatRow {
            let entry = ChatEntry(
                id: ChatEntryID("a"), sourceOffset: 0, content: .assistant(ChatAssistantMessage(text: text)))
            let rows = await builder.rows(for: ChatTimelineInput(entries: [entry], entriesRevision: revision))
            return try #require(rows.first)
        }
        func blocks(_ row: ChatRow) throws -> [ChatMarkdownBlock] {
            guard case .assistant(_, let blocks) = row.content else { throw CancellationError() }
            return blocks
        }
        let first = try await row(text, 1)
        let before = try blocks(first)
        #expect(Set(first.precomputedMarkdown.keys) == Set(before.map(\.renderID)))

        let second = try await row(text + "4", 2)
        let after = try blocks(second)
        #expect(after == ChatMarkdown.blocks(from: text + "4"))
        #expect(after.dropLast().map(\.renderID) == before.dropLast().map(\.renderID))
        let changed = try #require(after.last)
        #expect(changed.renderID != before.last?.renderID)
        #expect(Array(second.precomputedMarkdown.keys) == [changed.renderID])
    }

    /// A plan and an answer with a page card are hosted, and prepare their own blocks.
    @Test func aFullBuildPreparesOnlyTheNativeRowsTheListOpensOn() async {
        var entries = (0..<40).map { index in
            ChatEntry(
                id: ChatEntryID("a\(index)"), sourceOffset: UInt64(index),
                content: .assistant(ChatAssistantMessage(text: "Answer `\(index)`.")))
        }
        entries[38].content = .plan(ChatPlan(text: "Step `one`.", status: .succeeded))
        entries[39].content = .assistant(ChatAssistantMessage(text: "See [page](/var/empty/page.html)."))
        let rows = await ChatRowBuilder().rows(for: ChatTimelineInput(entries: entries))
        let prepared = rows.indices.filter { !rows[$0].precomputedMarkdown.isEmpty }
        #expect(prepared == Array(32..<38))
        #expect(rows[39].precomputedHTMLPaths == ["/var/empty/page.html"])
    }

    /// The blocks an answer keeps were not prepared while a page card had it hosted.
    @Test func anAnswerThatLosesItsPageCardPreparesEveryBlock() async throws {
        let builder = ChatRowBuilder()
        func row(_ text: String, _ revision: Int) async throws -> ChatRow {
            let entry = ChatEntry(
                id: ChatEntryID("a"), sourceOffset: 0, content: .assistant(ChatAssistantMessage(text: text)))
            let rows = await builder.rows(for: ChatTimelineInput(entries: [entry], entriesRevision: revision))
            return try #require(rows.first)
        }
        let hosted = try await row("Kept `code`.\n\n[page](/var/empty/page.html)", 1)
        #expect(!hosted.drawsNativeMarkdown)
        #expect(hosted.precomputedMarkdown.isEmpty)

        let native = try await row("Kept `code`.\n\nNo page.", 2)
        guard case .assistant(_, let before) = hosted.content, case .assistant(_, let after) = native.content else {
            Issue.record("expected assistant rows")
            return
        }
        #expect(after.first?.renderID == before.first?.renderID)
        #expect(native.drawsNativeMarkdown)
        #expect(Set(native.precomputedMarkdown.keys) == Set(after.map(\.renderID)))
    }

    @Test func aRowWhoseSpacingChangesIsANewRevision() async {
        let builder = ChatRowBuilder()
        let entries = ChatTimelineFixture.entries(0..<4)
        let first = await builder.rows(for: ChatTimelineInput(entries: Array(entries.dropFirst())))
        let second = await builder.rows(for: ChatTimelineInput(entries: entries))
        // The tool row led the list; now a prompt sits above it.
        #expect(first[0].topSpacing != second[1].topSpacing)
        #expect(first[0].revision != second[1].revision)
        #expect(first[1].revision == second[2].revision)
    }

    @Test func olderHistoryLeadsAndPendingEchoesTrail() async {
        let builder = ChatRowBuilder()
        let echo = ChatPendingEcho(id: UUID(), text: "Ship it", state: .sending)
        let entries = ChatTimelineFixture.entries(0..<2)
        let rows = await builder.rows(
            for: ChatTimelineInput(entries: entries, pending: [echo], older: .available))
        #expect(rows.map(\.id) == [.olderHistory] + entries.map { .entry($0.id) } + [.pending(echo.id)])
        #expect(rows[0].topSpacing == 8)
        #expect(rows[1].topSpacing == 24)

        let atStart = await builder.rows(for: ChatTimelineInput(entries: entries, older: .reachedStart))
        #expect(atStart.first?.id == .entry(entries[0].id))
    }

    @Test func stepsOfOneTurnSitCloserThanTurns() {
        let tool = ChatRow.Content.tool(ChatToolActivity(kind: .command, name: "Bash", title: "ls", status: .succeeded))
        let user = ChatRow.Content.user(ChatUserMessage(text: "Hi"))
        #expect(ChatRowBuilder.spacing(before: tool, after: tool) < ChatRowBuilder.spacing(before: tool, after: user))
        #expect(ChatRowBuilder.spacing(before: user, after: tool) > ChatRowBuilder.spacing(before: tool, after: user))
        #expect(ChatRowBuilder.spacing(before: user, after: nil) == 8)
    }
}

@MainActor
@Suite("Chat row view")
struct ChatRowViewTests {
    /// A notice that shows a readable form of its text copies the text as
    /// recorded.
    @Test func aNoticeCopiesItsRawDetail() async throws {
        let notice = ChatNotice(
            kind: .error, title: "Turn failed", detail: "Not supported.", rawDetail: #"{"message":"Not supported."}"#)
        let plain = ChatNotice(kind: .error, title: "Turn failed", detail: "Disconnected")
        let entries = [notice, plain].enumerated().map { index, notice in
            ChatEntry(id: ChatEntryID("n\(index)"), sourceOffset: UInt64(index), content: .notice(notice))
        }
        let rows = await ChatRowBuilder().rows(for: ChatTimelineInput(entries: entries))
        let copied = entries.map { entry in rows.first { $0.id == .entry(entry.id) }?.copyText }
        #expect(copied == ["Turn failed\n{\"message\":\"Not supported.\"}", "Turn failed\nDisconnected"])
    }

    @Test func rowBuilderPrecomputesUserLinksImagesAndInlineDiffs() async {
        let user = ChatEntry(
            id: ChatEntryID("u1"),
            sourceOffset: 0,
            content: .user(ChatUserMessage(text: "See [Image #1]", imageCount: 1, imagePaths: ["/tmp/shot.png"])))
        let hunk = ChatDiffHunk(oldStart: 1, oldLines: 1, newStart: 1, newLines: 1, lines: ["-old", "+new"])
        let change = ChatFileChange(path: "/tmp/a.swift", kind: .updated, added: 1, removed: 1, lineCount: 2, hunks: [hunk])
        let tool = ChatEntry(
            id: ChatEntryID("t1"),
            sourceOffset: 10,
            content: .tool(
                ChatToolActivity(
                    kind: .fileEdit, name: "Edit", title: "a.swift", status: .succeeded,
                    fileChanges: ChatFileChanges(files: [change]))))
        let rows = await ChatRowBuilder().rows(for: ChatTimelineInput(entries: [user, tool], entriesRevision: 1))
        #expect(rows[0].precomputedMarkedText != nil)
        #expect(rows[0].precomputedMessageImages?.map(\.path) == ["/tmp/shot.png"])
        #expect(rows[1].precomputedInlineDiffs["/tmp/a.swift"] != nil)

        let sameRevA = ChatTimelineInput(entries: [user], entriesRevision: 7)
        let sameRevB = ChatTimelineInput(entries: [user], entriesRevision: 7)
        #expect(sameRevA == sameRevB)
    }
}

/// An answer drawn in UIKit takes the place of the same row in SwiftUI, so it has to measure and read the same.
@MainActor
@Suite("Chat Markdown row without SwiftUI", .serialized)
struct ChatMarkdownRowTests {
    private static let source = """
        # Title

        A paragraph with `code`, **strong** text and [a link](https://example.com) that wraps over a few lines.

        - [ ] Open task
        - [x] Done task with [docs](https://example.org/docs)
          1. Nested

        > Quoted text

        ```swift
        let value = 1
        ```

        | Name | Value |
        | --- | --- |
        | Route | exec |
        """

    private static func row(isNested: Bool = false, isMuted: Bool = false, text: String = source) -> ChatRow {
        ChatRow(
            id: .entry(ChatEntryID("a")), content: .assistant(source: text, blocks: ChatMarkdown.blocks(from: text)),
            revision: 1, topSpacing: 12, isNested: isNested, isMuted: isMuted)
    }

    private static func actions(copy: @escaping @MainActor (String) -> Void = { _ in }) -> ChatRowActions {
        ChatRowActions(
            toggle: { _ in }, loadOlder: {}, copy: copy, selectText: { _ in }, missingOutputText: "",
            previewFile: { _, _ in })
    }

    /// The timeline's cell holding `content`, on a window whose sides are partly unsafe, under `traits`.
    private func mounted(
        _ content: any UIContentConfiguration, width: CGFloat, traits: (UIViewController) -> Void
    ) throws -> (ChatHostingCell, UIWindow) {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIViewController()
        window.rootViewController = host
        window.isHidden = false
        host.additionalSafeAreaInsets = UIEdgeInsets(top: 0, left: 24, bottom: 0, right: 24)
        traits(host)
        let cell = ChatHostingCell(frame: CGRect(x: 0, y: 200, width: width, height: 100))
        cell.contentConfiguration = content
        host.view.addSubview(cell)
        window.updateTraitsIfNeeded()
        window.layoutIfNeeded()
        return (cell, window)
    }

    private func height(of cell: ChatHostingCell) -> CGFloat {
        let attributes = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: 0, section: 0))
        attributes.frame = cell.frame
        return cell.preferredLayoutAttributesFitting(attributes).size.height
    }

    struct Shape: Sendable {
        let width: CGFloat
        let isNested: Bool
        let size: DynamicTypeSize
    }

    @Test(arguments: [
        Shape(width: 390, isNested: false, size: .large), Shape(width: 390, isNested: true, size: .accessibility2),
        Shape(width: 744, isNested: true, size: .large), Shape(width: 1_180, isNested: false, size: .xxxLarge),
    ])
    func theUIKitRowIsAsTallAsTheSwiftUIOne(_ shape: Shape) throws {
        for reading in [ChatReadingStyle.inherited, .proportional] {
            let row = Self.row(isNested: shape.isNested, isMuted: shape.isNested)
            let set: (UIViewController) -> Void = { host in
                host.traitOverrides.preferredContentSizeCategory = UIContentSizeCategory(shape.size)
                host.traitOverrides[ChatReadingTrait.self] = reading
                host.traitOverrides[ChatPercentTrait.self] = 110
            }
            let (native, nativeWindow) = try mounted(
                ChatMarkdownRowConfiguration(row: row, actions: Self.actions()), width: shape.width, traits: set)
            defer { nativeWindow.isHidden = true }
            let hosted = UIHostingConfiguration {
                ChatRowView(row: row, isExpanded: false, actions: Self.actions()).modifier(ChatFontDesign())
            }
            .margins(.all, 0)
            .minSize(width: 0, height: 0)
            let (swiftUI, swiftUIWindow) = try mounted(hosted, width: shape.width, traits: set)
            defer { swiftUIWindow.isHidden = true }

            let expected = height(of: swiftUI)
            let drawn = height(of: native)
            #expect(expected > 200)
            #expect(
                abs(drawn - expected) <= 1,
                "\(drawn) against \(expected), \(reading) in \(shape), sides \(native.safeAreaInsets)")
        }
    }

    @Test func aTextSizeChangeReachesARowAlreadyDrawn() throws {
        let (cell, window) = try mounted(
            ChatMarkdownRowConfiguration(row: Self.row(), actions: Self.actions()), width: 390,
            traits: { $0.traitOverrides.preferredContentSizeCategory = .large })
        defer { window.isHidden = true }
        let before = height(of: cell)
        window.rootViewController?.traitOverrides.preferredContentSizeCategory = .accessibilityLarge
        window.updateTraitsIfNeeded()
        #expect(height(of: cell) > before * 1.3)
    }

    /// Inline code and tables take their colors from the theme; the system's draws code in the color of a link.
    @Test func aRowDrawsInChatsThemeAndFollowsAChangeOfAppearance() throws {
        func document(in view: UIView) -> ChatMarkdownDocumentUIView? {
            (view as? ChatMarkdownDocumentUIView) ?? view.subviews.lazy.compactMap { document(in: $0) }.first
        }
        let row = Self.row()
        guard case .assistant(_, let blocks) = row.content else { throw CancellationError() }
        let paragraph = try #require(blocks.first { $0.hasAnyInlineIntent })
        let (cell, window) = try mounted(
            ChatMarkdownRowConfiguration(row: row, actions: Self.actions()), width: 390,
            traits: { $0.traitOverrides[ChatReadingTrait.self] = .proportional })
        defer { window.isHidden = true }
        for (style, scheme) in [(UIUserInterfaceStyle.light, ColorScheme.light), (.dark, .dark), (.light, .light)] {
            window.rootViewController?.traitOverrides.userInterfaceStyle = style
            window.updateTraitsIfNeeded()
            _ = height(of: cell)
            let typography = try #require(document(in: cell)?.currentTypography)
            #expect(typography.themeColors == ChatVisualStyle.themeColors(for: scheme))

            let drawn = try #require(ChatMarkdownRenderCache.shared.cachedNativePreparedBlock(
                for: .init(blockID: paragraph.renderID, styleKey: typography.styleKey, isQuoted: false)))
            guard case .text(let text, _, _) = drawn else { throw CancellationError() }
            let code = (text.string as NSString).range(of: "code")
            let ink = try #require(text.attribute(.foregroundColor, at: code.location, effectiveRange: nil) as? UIColor)
            let traits = UITraitCollection(userInterfaceStyle: style)
            #expect(Self.rgb(ink, traits) == Self.rgb(ChatVisualStyle.inlineCodeInkUIColor, traits))
        }
    }

    private static func rgb(_ color: UIColor, _ traits: UITraitCollection) -> [Int] {
        var (red, green, blue, alpha) = (CGFloat(0), CGFloat(0), CGFloat(0), CGFloat(0))
        color.resolvedColor(with: traits).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return [red, green, blue, alpha].map { Int(($0 * 255).rounded()) }
    }

    @Test func voiceOverReadsTheRowAsOneElementWithItsActions() throws {
        var copied: [String] = []
        let row = Self.row()
        let view = ChatMarkdownRowConfiguration(row: row, actions: Self.actions { copied.append($0) }).makeContentView()
        #expect(view.isAccessibilityElement)
        #expect(view.accessibilityIdentifier == "chat.message.a")
        let label = try #require(view.accessibilityLabel)
        for spoken in ["Title", "Unchecked, Open task", "Checked, Done task with docs", "swift, let value = 1", "Name, Route, Value, exec"] {
            #expect(label.contains(spoken), "\(label) leaves out \(spoken)")
        }
        let actions = try #require(view.accessibilityCustomActions)
        #expect(actions.map(\.name) == ["Copy", "Select Text", "a link", "docs", "Copy code"])
        #expect(actions.first?.actionHandler?(actions[0]) == true)
        #expect(copied == [Self.source])
    }

    /// What a streamed answer's tail looks like between tokens never enters the shared cache, where it would push
    /// out the settled blocks the reader scrolls back to.
    @Test func aStreamedAnswerLeavesTheSharedBlocksAlone() throws {
        let cache = ChatMarkdownRenderCache.shared
        cache.removeAll()
        let document = ChatMarkdownDocumentUIView(frame: CGRect(x: 0, y: 0, width: 360, height: 400))
        let typography = ChatMarkdownNativeTypography(
            traits: .current, isMuted: false, canOpenImages: true, canOpenFiles: true)
        let settled = ChatMarkdown.blocks(from: "Settled one.\n\nSettled two.")
        document.apply(blocks: settled, typography: typography)
        #expect(cache.nativeBlockCount == 2)
        for tick in 0..<500 {
            document.apply(blocks: settled + ChatMarkdown.blocks(from: "Tail \(tick)"), typography: typography)
        }
        for tick in 0..<500 {
            document.apply(blocks: ChatMarkdown.blocks(from: "Only \(tick)"), typography: typography, isRevision: true)
        }
        #expect(cache.nativeBlockCount == 2)
        for block in settled {
            #expect(cache.hasNativePreparedBlock(
                for: .init(blockID: block.renderID, styleKey: typography.styleKey, isQuoted: false)))
        }
    }
}

@MainActor
@Suite("Chat timeline inside SwiftUI", .serialized)
struct ChatTimelineViewTests {
    /// A row that self-sizing resizes inside SwiftUI's update keeps drawing its old content: a pending message's status
    /// line stayed blank under its bubble until something else laid the row out. Rows are applied outside that update.
    @Test(arguments: [true, false])
    func aPendingMessagesNewStatusLineIsDrawn(fromModel: Bool) async throws {
        let entries = ChatTimelineFixture.entries(0..<6)
        var echo = ChatPendingEcho(id: UUID(), text: "say KIWI", state: .sent)
        let model = ChatTimelineModel()
        let builder = ChatRowBuilder()
        func timeline(revision: Int) async -> ChatTimelineView {
            let input = ChatTimelineInput(entries: entries, pending: [echo])
            if fromModel {
                model.update(conversation: 1, input: input, isReady: true)
                await model.settled()
                return ChatTimelineView(timelineModel: model, followRequest: 0, actions: ChatTimelineActions())
            }
            let state = ChatTimelineState(
                generation: 1, revision: revision, rows: await builder.rows(for: input), isReady: true)
            return ChatTimelineView(state: state, followRequest: 0, actions: ChatTimelineActions())
        }

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true }
        let host = UIHostingController(rootView: await timeline(revision: 1))
        window.rootViewController = host
        window.isHidden = false
        window.layoutIfNeeded()
        func newestCell() throws -> UICollectionViewCell {
            let list = try #require(Self.list(in: host.view))
            return try #require(list.visibleCells.filter { !$0.isHidden }.max { $0.frame.maxY < $1.frame.maxY })
        }
        let before = try newestCell().bounds.height

        echo.state = .unconfirmed
        host.rootView = await timeline(revision: 2)
        let deadline = ContinuousClock.now + .seconds(2)
        while try newestCell().bounds.height <= before, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try await Task.sleep(for: .milliseconds(100))
        let cell = try newestCell()
        #expect(cell.bounds.height > before)
        #expect(Self.drawsAnything(in: cell.contentView, bottom: 12))
    }

    private static func list(in view: UIView) -> ChatCollectionView? {
        (view as? ChatCollectionView) ?? view.subviews.lazy.compactMap { list(in: $0) }.first
    }

    /// Whether `view`'s layers hold anything in its bottom `band` points. Rendering a layer lays nothing out.
    private static func drawsAnything(in view: UIView, bottom band: CGFloat) -> Bool {
        let width = Int(view.bounds.width.rounded(.up))
        let height = Int(band)
        guard width > 0, let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return false }
        context.translateBy(x: 0, y: band)
        context.scaleBy(x: 1, y: -1)
        context.translateBy(x: 0, y: band - view.bounds.height)
        view.layer.render(in: context)
        guard let data = context.data else { return false }
        let bytes = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
        return (0..<(width * height)).contains { bytes[$0 * 4 + 3] > 0 }
    }
}

@Suite("Chat timeline initial preposition and banner plans")
struct ChatTimelineControllerPlanTests {
    @Test func initialEndPrepositionDefersZeroBoundsAndTargetsBottomBandWithoutTopRows() async throws {
        let entries = ChatTimelineFixture.entries(0..<80)
        let rows = await ChatRowBuilder().rows(for: ChatTimelineInput(entries: entries))
        let viewport = CGSize(width: 393, height: 852)
        let topInset: CGFloat = 8
        let baseBottomInset: CGFloat = 12
        let bottomObstruction: CGFloat = 96
        let jumpClearance: CGFloat = 44
        let textWidth = viewport.width - 2 * ChatTimelineMetrics.horizontalPadding
        let heights = rows.map { row in
            ChatHeightEstimate(
                cached: nil,
                seed: row.seed,
                extent: row.extent,
                textWidth: textWidth,
                metrics: .standard,
                width: viewport.width,
                contentSizeCategory: "L|system",
                revision: row.revision
            ).height
        }
        let geometry = ChatTimelineGeometry(
            heights: heights,
            visibleHeight: viewport.height - topInset - (baseBottomInset + bottomObstruction + jumpClearance))

        // 1. Zero-bounds-first mount (`makeUIViewController` on `Terminal -> Show Chat`)
        // defers until real bounds arrive rather than laying out at 0x0 or cancelling.
        #expect(
            ChatInitialEndPrepositionPlan.decide(
                needsPreposition: true,
                isFollowing: true,
                isJumpAnimating: false,
                bounds: .zero,
                itemCount: rows.count,
                estimatedContentHeight: geometry.totalHeight,
                minOffsetY: -topInset,
                baseBottomInset: baseBottomInset,
                bottomObstruction: bottomObstruction,
                collapseControlReserve: 0,
                jumpControlClearance: jumpClearance,
                currentJumpControlReserve: 0) == .deferUntilSized)

        // 2. Empty `.locating` snapshot keeps preposition armed until rows arrive.
        #expect(
            ChatInitialEndPrepositionPlan.decide(
                needsPreposition: true,
                isFollowing: true,
                isJumpAnimating: false,
                bounds: viewport,
                itemCount: 0,
                estimatedContentHeight: 0,
                minOffsetY: -topInset,
                baseBottomInset: baseBottomInset,
                bottomObstruction: bottomObstruction,
                collapseControlReserve: 0,
                jumpControlClearance: jumpClearance,
                currentJumpControlReserve: 0) == .deferUntilSized)

        // 3. Once sized and populated, pre-reserves `jumpControlClearance` and lands
        // directly on the bottom viewport band so row 0 is never materialized.
        let decision = ChatInitialEndPrepositionPlan.decide(
            needsPreposition: true,
            isFollowing: true,
            isJumpAnimating: false,
            bounds: viewport,
            itemCount: rows.count,
            estimatedContentHeight: geometry.totalHeight,
            minOffsetY: -topInset,
            baseBottomInset: baseBottomInset,
            bottomObstruction: bottomObstruction,
            collapseControlReserve: 0,
            jumpControlClearance: jumpClearance,
            currentJumpControlReserve: 0)
        guard case .apply(let reservedJump, let bottomInset, let targetOffsetY) = decision else {
            Issue.record("expected initial end preposition plan to apply")
            return
        }
        #expect(reservedJump == jumpClearance)
        #expect(bottomInset == baseBottomInset + bottomObstruction + jumpClearance)
        let visibleIndices = geometry.indices(from: targetOffsetY, to: targetOffsetY + viewport.height)
        #expect(visibleIndices.contains(rows.count - 1))
        #expect(!visibleIndices.contains(0))
        #expect(visibleIndices.count < 25)

        // 4. Short non-overflowing conversations do not reserve jump clearance and stay at `minOffsetY`.
        let shortHeight = viewport.height - topInset - baseBottomInset - bottomObstruction
        #expect(
            ChatInitialEndPrepositionPlan.decide(
                needsPreposition: true,
                isFollowing: true,
                isJumpAnimating: false,
                bounds: viewport,
                itemCount: 2,
                estimatedContentHeight: shortHeight,
                minOffsetY: -topInset,
                baseBottomInset: baseBottomInset,
                bottomObstruction: bottomObstruction,
                collapseControlReserve: 0,
                jumpControlClearance: jumpClearance,
                currentJumpControlReserve: 0)
                == .apply(
                    jumpControlReserve: nil,
                    bottomInset: baseBottomInset + bottomObstruction,
                    targetOffsetY: -topInset))

        // 5. Unfollowed timelines cancel initial end preposition immediately.
        #expect(
            ChatInitialEndPrepositionPlan.decide(
                needsPreposition: true,
                isFollowing: false,
                isJumpAnimating: false,
                bounds: viewport,
                itemCount: rows.count,
                estimatedContentHeight: geometry.totalHeight,
                minOffsetY: -topInset,
                baseBottomInset: baseBottomInset,
                bottomObstruction: bottomObstruction,
                collapseControlReserve: 0,
                jumpControlClearance: jumpClearance,
                currentJumpControlReserve: 0) == .cancel)
    }

    @Test func topObstructionAnimatesOnlyWhenIdleAtTopInWindowWithoutReduceMotion() {
        // Mid-history (`wasAtTop == false`): updates top inset without pinning or animating (`0pt` jump).
        let midHistory = ChatTopObstructionTransition.decide(
            currentTopInset: 52,
            baseTopInset: 8,
            obstructionHeight: 102,
            contentOffsetY: 320,
            minOffsetY: -52,
            isFollowing: false,
            isUserScrolling: false,
            isTracking: false,
            isDecelerating: false,
            hasWindow: true,
            reduceMotion: false)
        #expect(
            midHistory
                == ChatTopObstructionTransition(
                    topInset: 110,
                    indicatorTopInset: 102,
                    pinsToNewMinOffset: false,
                    animates: false))

        // Resting unfollowed at top in a window: pins to new `minOffsetY` and animates over 0.2s.
        let atTopAnimated = ChatTopObstructionTransition.decide(
            currentTopInset: 52,
            baseTopInset: 8,
            obstructionHeight: 109.67,
            contentOffsetY: -52,
            minOffsetY: -52,
            isFollowing: false,
            isUserScrolling: false,
            isTracking: false,
            isDecelerating: false,
            hasWindow: true,
            reduceMotion: false)
        #expect(
            atTopAnimated
                == ChatTopObstructionTransition(
                    topInset: 117.67,
                    indicatorTopInset: 109.67,
                    pinsToNewMinOffset: true,
                    animates: true))
        #expect(ChatTopObstructionTransition.animationDuration == 0.2)

        // Before window mount (`hasWindow == false`) or with Reduce Motion enabled: pins synchronously without animation.
        let offscreen = ChatTopObstructionTransition.decide(
            currentTopInset: 8,
            baseTopInset: 8,
            obstructionHeight: 58,
            contentOffsetY: -8,
            minOffsetY: -8,
            isFollowing: false,
            isUserScrolling: false,
            isTracking: false,
            isDecelerating: false,
            hasWindow: false,
            reduceMotion: false)
        #expect(offscreen?.pinsToNewMinOffset == true)
        #expect(offscreen?.animates == false)

        let reducedMotion = ChatTopObstructionTransition.decide(
            currentTopInset: 52,
            baseTopInset: 8,
            obstructionHeight: 110,
            contentOffsetY: -52,
            minOffsetY: -52,
            isFollowing: false,
            isUserScrolling: false,
            isTracking: false,
            isDecelerating: false,
            hasWindow: true,
            reduceMotion: true)
        #expect(reducedMotion?.pinsToNewMinOffset == true)
        #expect(reducedMotion?.animates == false)
    }

    @MainActor @Test func collectionViewPinBreakerStopsOscillatingLayoutPasses() async {
        let layout = UICollectionViewFlowLayout()
        let view = ChatCollectionView(frame: CGRect(x: 0, y: 0, width: 390, height: 600), collectionViewLayout: layout)
        view.contentSize = CGSize(width: 390, height: 1_200)
        view.shouldPin = { true }

        // Simulate a pathological loop where every layout pass shifts contentSize.
        var offsetWrites = 0
        for step in 1...12 {
            let before = view.contentOffset.y
            view.contentSize = CGSize(width: 390, height: 1_200 + CGFloat(step * 40))
            view.layoutSubviews()
            if abs(view.contentOffset.y - before) > 0.25 {
                offsetWrites += 1
            }
        }
        #expect(offsetWrites == ChatCollectionView.maxPinPassesPerTurn)

        // Next runloop turn resets the guard and settles cleanly at the final end.
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(20))
        #expect(abs(view.contentOffset.y - view.maxOffsetY) <= 0.25)
    }

    @MainActor @Test func entriesMemoRemountNeverCollidesWithPersistedTimelineModelRevision() async {
        let model = ChatTimelineModel()
        let firstVisitEntries = [
            ChatEntry(id: ChatEntryID("e-1"), sourceOffset: 10, content: .assistant(ChatAssistantMessage(text: "PR #930 merged"))),
            ChatEntry(id: ChatEntryID("e-2"), sourceOffset: 20, content: .assistant(ChatAssistantMessage(text: "Draft PR #923"))),
        ]
        let secondVisitEntries = [
            ChatEntry(id: ChatEntryID("e-2"), sourceOffset: 20, content: .assistant(ChatAssistantMessage(text: "Draft PR #923"))),
            ChatEntry(id: ChatEntryID("e-3"), sourceOffset: 30, content: .assistant(ChatAssistantMessage(text: "Accounting channel brief"))),
        ]

        // Visit 1: mount Chat surface memo and populate persisted ChatTimelineModel.
        let memo1 = ChatTimelineEntriesMemo()
        let resolved1 = memo1.resolve(
            generation: 1, revision: 1, history: BlockedHistory(), outputs: ChatToolOutputs(),
            rawEntries: firstVisitEntries)
        model.updateIfNeeded(
            conversation: 1,
            input: ChatTimelineInput(
                entries: resolved1.entries, pending: [], older: .available, entriesRevision: resolved1.entriesRevision),
            isReady: true)
        await model.settled()
        #expect(model.state.rows.last?.id == .entry(ChatEntryID("e-2")))

        // Visit 2: brand-new memo (simulating Chat -> Terminal -> Chat remount) with same entry count (2)
        // but newer tail entry must produce a distinct monotonic entriesRevision and update the model.
        let memo2 = ChatTimelineEntriesMemo()
        let resolved2 = memo2.resolve(
            generation: 1, revision: 2, history: BlockedHistory(), outputs: ChatToolOutputs(),
            rawEntries: secondVisitEntries)
        #expect(resolved2.entriesRevision != resolved1.entriesRevision)

        model.updateIfNeeded(
            conversation: 1,
            input: ChatTimelineInput(
                entries: resolved2.entries, pending: [], older: .available, entriesRevision: resolved2.entriesRevision),
            isReady: true)
        await model.settled()
        #expect(model.state.rows.last?.id == .entry(ChatEntryID("e-3")))

        // Even if two inputs accidentally shared an entriesRevision with matching count,
        // ChatTimelineInput equality still catches a changed tail entry ID.
        let collidedA = ChatTimelineInput(entries: firstVisitEntries, entriesRevision: 99)
        let collidedB = ChatTimelineInput(entries: secondVisitEntries, entriesRevision: 99)
        #expect(collidedA != collidedB)
    }

    /// With no row to lay out, no layout pass follows to report that the conversation is ready.
    @MainActor @Test func aConversationThatOnlyBecomesReadyIsReportedWithoutALayoutPass() async throws {
        var reports = 0
        let controller = ChatTimelineController(
            actions: ChatTimelineActions(firstPositionedLayout: { reports += 1 }))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }

        let rows = await ChatRowBuilder().rows(for: ChatTimelineInput(entries: ChatTimelineFixture.entries(0..<6)))
        controller.apply(ChatTimelineState(generation: 1, revision: 1, rows: rows, isReady: false))
        window.layoutIfNeeded()
        await Task.yield()
        #expect(reports == 0)

        controller.apply(ChatTimelineState(generation: 1, revision: 2, rows: rows, isReady: true))
        await Task.yield()
        #expect(reports == 1)
    }

    /// An apply put off to a later turn never takes the list back, but a model that starts over is shown.
    @MainActor @Test func aDeferredStateOlderThanTheOneShownIsDropped() async throws {
        let controller = ChatTimelineController(actions: ChatTimelineActions())
        controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let rows = await ChatRowBuilder().rows(for: ChatTimelineInput(entries: ChatTimelineFixture.entries(0..<6)))
        func state(_ revision: Int, _ count: Int, generation: Int = 1) -> ChatTimelineState {
            ChatTimelineState(
                generation: generation, revision: revision, rows: Array(rows.prefix(count)), isReady: true)
        }
        func shown() -> Int { controller.collectionView(controller.timeline, numberOfItemsInSection: 0) }
        controller.apply(state(5, 6))
        let all = shown()
        #expect(all > 1)
        controller.applyUnlessOutdated(state(4, 1))
        #expect(shown() == all)
        controller.applyUnlessOutdated(state(1, 1, generation: 2))
        #expect(shown() == 1)
        controller.apply(state(0, 6, generation: 2))
        #expect(shown() > 1)
    }

    /// An answer that grows while the list is still moving to a message puts the list on that message.
    @MainActor @Test func aJumpCutShortByAGrowingAnswerLandsOnItsMessage() async throws {
        let controller = ChatTimelineController(actions: ChatTimelineActions())
        let model = ChatTimelineModel()
        controller.timelineModel = model
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        defer { window.isHidden = true }

        let paragraph = "Detailed assistant response paragraph with plenty of lines. "
        let answer = String(repeating: paragraph, count: 60)
        func show(lastAnswer: String, revision: Int) async {
            let entries = [
                ChatEntry(id: ChatEntryID("u0"), sourceOffset: 0, content: .user(ChatUserMessage(text: "Opening"))),
                ChatEntry(id: ChatEntryID("a0"), sourceOffset: 100, content: .assistant(ChatAssistantMessage(text: answer))),
                ChatEntry(id: ChatEntryID("u1"), sourceOffset: 200, content: .user(ChatUserMessage(text: "First prompt"))),
                ChatEntry(
                    id: ChatEntryID("a1"), sourceOffset: 300,
                    content: .assistant(ChatAssistantMessage(text: lastAnswer))),
            ]
            model.updateIfNeeded(
                conversation: 1,
                input: ChatTimelineInput(entries: entries, entriesRevision: revision),
                isReady: true)
            await model.settled()
            controller.apply(model.state)
        }
        await show(lastAnswer: answer, revision: 1)
        window.layoutIfNeeded()

        let timeline = controller.timeline
        let target = ChatRowID.entry(ChatEntryID("u1"))
        controller.scrollToRow(target)
        #expect(!controller.isFollowing)
        let inFlight = timeline.contentOffset.y

        await show(lastAnswer: answer + String(repeating: paragraph, count: 20), revision: 2)
        window.layoutIfNeeded()
        let landed = timeline.contentOffset.y

        controller.scrollToRow(target)
        controller.scrollViewDidEndScrollingAnimation(timeline)
        window.layoutIfNeeded()
        let destination = timeline.contentOffset.y
        #expect(abs(inFlight - destination) > 1, "the jump was over before the answer grew")
        #expect(abs(landed - destination) <= 0.5)
        #expect(destination > timeline.minOffsetY + 1)
    }

    @MainActor @Test func backgroundRoundTripPreservesScrolledUpPositionAcrossKeyboardDropAndMemoryWarning() async throws {
        let controller = ChatTimelineController(actions: ChatTimelineActions())
        let model = ChatTimelineModel()
        controller.timelineModel = model
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        defer { window.isHidden = true }

        let entries = ChatTimelineFixture.entries(0..<60)
        model.updateIfNeeded(
            conversation: 1,
            input: ChatTimelineInput(entries: entries, entriesRevision: 1),
            isReady: true)
        await model.settled()
        controller.apply(model.state)
        // Simulate keyboard up (~340pt + 110pt chrome -> bottomEdge at 394 in 844pt window).
        controller.setBottomEdge(394, keyboardLift: 340, keyboardIsFalling: false)
        window.layoutIfNeeded()

        let timeline = controller.timeline
        let rowLayout = try #require(timeline.collectionViewLayout as? ChatTimelineLayout)

        // Scroll up to row 30 (non-following) where the user taps a link.
        let anchorRowID = ChatRowID.entry(ChatEntryID("e30"))
        let anchorIndex = try #require(rowLayout.itemIDs().firstIndex(of: anchorRowID))
        let anchorAttrs = try #require(timeline.layoutAttributesForItem(at: IndexPath(item: anchorIndex, section: 0)))
        let scrollTarget = max(
            timeline.minOffsetY,
            min(anchorAttrs.frame.minY - 120, timeline.maxOffsetY - 80))
        controller.scrollViewWillBeginDragging(timeline)
        timeline.setContentOffset(CGPoint(x: 0, y: scrollTarget), animated: false)
        controller.scrollViewDidEndDragging(timeline, willDecelerate: false)
        window.layoutIfNeeded()
        #expect(!controller.isFollowing)

        let measuredBefore = rowLayout.measuredCount
        let screenTopBefore =
            try #require(timeline.layoutAttributesForItem(at: IndexPath(item: anchorIndex, section: 0))).frame.minY
            - timeline.contentOffset.y

        // Simulate tapping a link -> Safari opens -> keyboard dismisses + memory warning fires.
        NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        controller.setBottomEdge(734, keyboardLift: 0, keyboardIsFalling: true)
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        window.layoutIfNeeded()

        // Mounted controller keeps its measured row heights across a background memory warning.
        #expect(rowLayout.measuredCount >= measuredBefore)

        // Switch back to Kevin -> keyboard restores + layout settles.
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        controller.setBottomEdge(394, keyboardLift: 340, keyboardIsFalling: false)
        window.layoutIfNeeded()

        #expect(!controller.isFollowing, "background keyboard drop must not flip isFollowing to true")
        let screenTopAfter =
            try #require(timeline.layoutAttributesForItem(at: IndexPath(item: anchorIndex, section: 0))).frame.minY
            - timeline.contentOffset.y
        #expect(abs(screenTopAfter - screenTopBefore) < 2, "row shifted by \(screenTopAfter - screenTopBefore) pt")
    }

    @MainActor @Test func backgroundRoundTripKeepsFollowingPinnedToEnd() async throws {
        let controller = ChatTimelineController(actions: ChatTimelineActions())
        let model = ChatTimelineModel()
        controller.timelineModel = model
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        defer { window.isHidden = true }

        let entries = ChatTimelineFixture.entries(0..<50)
        model.updateIfNeeded(
            conversation: 1,
            input: ChatTimelineInput(entries: entries, entriesRevision: 1),
            isReady: true)
        await model.settled()
        controller.apply(model.state)
        controller.setBottomEdge(394, keyboardLift: 340, keyboardIsFalling: false)
        window.layoutIfNeeded()
        #expect(controller.isFollowing)

        NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
        controller.setBottomEdge(734, keyboardLift: 0, keyboardIsFalling: true)
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        window.layoutIfNeeded()

        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        controller.setBottomEdge(394, keyboardLift: 340, keyboardIsFalling: false)
        window.layoutIfNeeded()

        let timeline = controller.timeline
        #expect(controller.isFollowing)
        #expect(abs(timeline.contentOffset.y - timeline.maxOffsetY) <= 1.0)
    }

    @Test func stickyUserMessageResolverTracksActiveTurnWithoutOverlappingBubbles() {
        // Row 0: U1 [0..80] (topSpacing 16 -> bubble 16..80)
        // Row 1: A1 [80..680]
        // Row 2: U2 [680..760] (topSpacing 16 -> bubble 696..760)
        // Row 3: A2 [760..1560]
        // Row 4: U3 [1560..1800] (tall 240pt bubble, topSpacing 16 -> bubble 1576..1800)
        // Row 5: A3 [1800..2600]
        let geometry = ChatTimelineGeometry(heights: [80, 600, 80, 800, 240, 800], visibleHeight: 600)
        let userIndices = [0, 2, 4]
        let topSpacing: (Int) -> CGFloat = { _ in 16 }

        // At top: U1 is visible -> nil.
        #expect(
            ChatStickyUserMessageResolver.activeUserRowIndex(
                userRowIndices: userIndices, geometry: geometry, visibleTop: 0, topSpacing: topSpacing) == nil)
        // Partially scrolled through U1 (bubble ends at 80) -> still nil.
        #expect(
            ChatStickyUserMessageResolver.activeUserRowIndex(
                userRowIndices: userIndices, geometry: geometry, visibleTop: 50, topSpacing: topSpacing) == nil)
        // Inside A1 well past U1 -> U1 sticks.
        #expect(
            ChatStickyUserMessageResolver.activeUserRowIndex(
                userRowIndices: userIndices, geometry: geometry, visibleTop: 200, topSpacing: topSpacing) == 0)
        // Approaching U2 (U2 bubble starts at 696; within 52pt clearance at visibleTop = 660) -> yields to nil.
        #expect(
            ChatStickyUserMessageResolver.activeUserRowIndex(
                userRowIndices: userIndices, geometry: geometry, visibleTop: 660, topSpacing: topSpacing) == nil)
        // Scrolling through U2 itself (696..760) -> stays nil.
        #expect(
            ChatStickyUserMessageResolver.activeUserRowIndex(
                userRowIndices: userIndices, geometry: geometry, visibleTop: 720, topSpacing: topSpacing) == nil)
        // Past U2 into A2 -> U2 sticks.
        #expect(
            ChatStickyUserMessageResolver.activeUserRowIndex(
                userRowIndices: userIndices, geometry: geometry, visibleTop: 900, topSpacing: topSpacing) == 2)
        // Mid-way through tall U3 (1576..1800) -> hidden while reading U3's remaining lines.
        #expect(
            ChatStickyUserMessageResolver.activeUserRowIndex(
                userRowIndices: userIndices, geometry: geometry, visibleTop: 1650, topSpacing: topSpacing) == nil)
        // Past tall U3 into A3 -> U3 sticks.
        #expect(
            ChatStickyUserMessageResolver.activeUserRowIndex(
                userRowIndices: userIndices, geometry: geometry, visibleTop: 1850, topSpacing: topSpacing) == 4)
    }

    @Test func stickyUserMessageFormattingHandlesCommandsWhitespaceAndAttachments() {
        let multiLineRow = ChatRow(
            id: .entry(ChatEntryID("u1")),
            content: .user(ChatUserMessage(text: "\n  First line\n\nSecond   line  \n", imageCount: 2)),
            revision: 1,
            topSpacing: 12)
        let stickyMulti = ChatStickyUserMessage(row: multiLineRow)
        #expect(stickyMulti?.commandName == nil)
        #expect(stickyMulti?.text == "First line Second line")
        #expect(stickyMulti?.attachmentSummary == "2 images")

        let commandRow = ChatRow(
            id: .entry(ChatEntryID("u2")),
            content: .user(ChatUserMessage(
                text: "/compact keep summary",
                command: ChatCommandInvocation(name: "compact", arguments: "keep summary"))),
            revision: 1,
            topSpacing: 12)
        let stickyCommand = ChatStickyUserMessage(row: commandRow)
        #expect(stickyCommand?.commandName == "/compact")
        #expect(stickyCommand?.text == "keep summary")
        #expect(stickyCommand?.attachmentSummary == nil)

        let assistantRow = ChatRow(
            id: .entry(ChatEntryID("a1")),
            content: .assistant(source: "Hello", blocks: []),
            revision: 1,
            topSpacing: 8)
        #expect(ChatStickyUserMessage(row: assistantRow) == nil)
    }

    @MainActor @Test func stickyUserMessageTracksScrollingAndClearsOnTapJumpAndConversationSwitch() async throws {
        var reported: [ChatStickyUserMessage?] = []
        let controller = ChatTimelineController(actions: ChatTimelineActions(
            stickyUserMessageChanged: { reported.append($0) }))
        let model = ChatTimelineModel()
        controller.timelineModel = model
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        defer { window.isHidden = true }

        // Build two long turns so each assistant reply exceeds the 600pt viewport.
        let longBody = String(repeating: "Detailed assistant response paragraph with plenty of lines. ", count: 60)
        let entries: [ChatEntry] = [
            ChatEntry(id: ChatEntryID("u1"), sourceOffset: 0, content: .user(ChatUserMessage(text: "First prompt from user"))),
            ChatEntry(id: ChatEntryID("a1"), sourceOffset: 100, content: .assistant(ChatAssistantMessage(text: longBody))),
            ChatEntry(id: ChatEntryID("u2"), sourceOffset: 200, content: .user(ChatUserMessage(text: "Second prompt from user"))),
            ChatEntry(id: ChatEntryID("a2"), sourceOffset: 300, content: .assistant(ChatAssistantMessage(text: longBody))),
        ]
        model.updateIfNeeded(
            conversation: 1,
            input: ChatTimelineInput(entries: entries, entriesRevision: 1),
            isReady: true)
        await model.settled()
        controller.apply(model.state)
        window.layoutIfNeeded()
        await Task.yield()

        // At the bottom of Turn 2, U2 has scrolled off the top and sticks.
        #expect(controller.stickyUserMessage?.id == .entry(ChatEntryID("u2")))
        #expect(controller.stickyUserMessage?.text == "Second prompt from user")
        #expect(reported.last == controller.stickyUserMessage)

        // Scroll up into Turn 1's response: U1 sticks.
        let timeline = controller.timeline
        let u1Index = try #require((timeline.collectionViewLayout as? ChatTimelineLayout)?.index(of: .entry(ChatEntryID("u1"))))
        let u1MaxY = controller.geometry.maxY(at: u1Index)
        controller.scrollViewWillBeginDragging(timeline)
        timeline.setContentOffset(CGPoint(x: 0, y: u1MaxY + 120 - timeline.adjustedContentInset.top), animated: false)
        controller.scrollViewDidEndDragging(timeline, willDecelerate: false)
        window.layoutIfNeeded()
        await Task.yield()

        #expect(controller.stickyUserMessage?.id == .entry(ChatEntryID("u1")))
        #expect(controller.stickyUserMessage?.text == "First prompt from user")

        // Tapping the sticky bar jumps back to U1 and clears the sticky header.
        controller.scrollToRow(.entry(ChatEntryID("u1")))
        controller.scrollViewDidEndScrollingAnimation(timeline)
        window.layoutIfNeeded()
        await Task.yield()

        #expect(controller.stickyUserMessage == nil)

        // Scroll back down so U2 sticks, then switch conversations and confirm sticky resets.
        timeline.setContentOffset(CGPoint(x: 0, y: timeline.maxOffsetY), animated: false)
        window.layoutIfNeeded()
        #expect(controller.stickyUserMessage?.id == .entry(ChatEntryID("u2")))

        controller.apply(ChatTimelineState(generation: 2, revision: 1, rows: [], isReady: false))
        await Task.yield()
        #expect(controller.stickyUserMessage == nil)
    }

    @Test func stickyHeaderPlacementNestlesBesideCameraOnDuoAndFallsBackCleanly() {
        let duoCoverBounds = CGRect(x: 0, y: 0, width: 466, height: 678)
        let coverBar = CGRect(x: 16, y: 12, width: 294, height: 44)

        // Duo cover portrait with UIKit camera-side frame -> nestles inside that exact frame.
        let nestled = ChatStickyHeaderPlacement.resolve(
            windowBounds: duoCoverBounds,
            statusBarInset: 82,
            topInset: 82,
            headerObstruction: 0,
            bannerHeight: 0,
            cameraSideFrame: coverBar,
            isDuoInnerPortrait: false,
            isDuoOuterDisplay: true)
        #expect(nestled == .nestledBesideCamera(frame: coverBar))
        #expect(nestled.nestledVisualBottom == 56)

        // Narrow cover bar (e.g. crowded by a Live Activity) -> falls back to standard below topInset
        // even on Duo outer display rather than overlapping the narrowed system bar.
        let narrowBar = CGRect(x: 16, y: 12, width: 120, height: 44)
        let narrowFallback = ChatStickyHeaderPlacement.resolve(
            windowBounds: duoCoverBounds,
            statusBarInset: 82,
            topInset: 82,
            headerObstruction: 0,
            bannerHeight: 0,
            cameraSideFrame: narrowBar,
            isDuoInnerPortrait: false,
            isDuoOuterDisplay: true)
        #expect(narrowFallback == .standard(topPadding: 86))

        // Duo unfolded inner portrait without a UIKit bar frame -> uses trailing-corner camera clearance.
        let innerBounds = CGRect(x: 0, y: 0, width: 669, height: 951)
        let innerFallback = ChatStickyHeaderPlacement.resolve(
            windowBounds: innerBounds,
            statusBarInset: 82,
            topInset: 82,
            headerObstruction: 0,
            bannerHeight: 0,
            cameraSideFrame: nil,
            isDuoInnerPortrait: true,
            isDuoOuterDisplay: false)
        guard case .nestledBesideCamera(let innerFrame) = innerFallback else {
            Issue.record("expected nestled placement on Duo inner portrait, got \(innerFallback)")
            return
        }
        #expect(innerFrame.minX == ChatTimelineMetrics.horizontalPadding)
        #expect(innerFrame.maxX == innerBounds.width - AgentStatusBarScrimStyle.duoCornerWidth - 8)
        #expect(innerFrame.maxY <= 82)

        // Regular Dynamic Island iPhone -> stays full-width standard below status bar + banners.
        let regularPhone = ChatStickyHeaderPlacement.resolve(
            windowBounds: CGRect(x: 0, y: 0, width: 393, height: 852),
            statusBarInset: 59,
            topInset: 59,
            headerObstruction: 0,
            bannerHeight: 40,
            cameraSideFrame: nil,
            isDuoInnerPortrait: false,
            isDuoOuterDisplay: false)
        #expect(regularPhone == .standard(topPadding: 103))

        // Accessibility Dynamic Type falls back to full-width standard for readability.
        let accessible = ChatStickyHeaderPlacement.resolve(
            windowBounds: duoCoverBounds,
            statusBarInset: 82,
            topInset: 82,
            headerObstruction: 0,
            bannerHeight: 0,
            cameraSideFrame: coverBar,
            isDuoInnerPortrait: false,
            isDuoOuterDisplay: true,
            isAccessibilityTextSize: true)
        #expect(accessible == .standard(topPadding: 86))
    }

    @MainActor @Test func stickyTopReferenceYDelaysStickingUntilBubbleClearsNestledBand() async throws {
        let controller = ChatTimelineController(actions: ChatTimelineActions())
        let model = ChatTimelineModel()
        controller.timelineModel = model
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 466, height: 678)
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        defer { window.isHidden = true }

        let longBody = String(repeating: "Detailed assistant reply content for nestled test. ", count: 60)
        let entries: [ChatEntry] = [
            ChatEntry(id: ChatEntryID("u1"), sourceOffset: 0, content: .user(ChatUserMessage(text: "Nestled prompt"))),
            ChatEntry(id: ChatEntryID("a1"), sourceOffset: 100, content: .assistant(ChatAssistantMessage(text: longBody))),
        ]
        model.updateIfNeeded(
            conversation: 1,
            input: ChatTimelineInput(entries: entries, entriesRevision: 1),
            isReady: true)
        await model.settled()
        controller.setTopObstruction(82)
        controller.setStickyTopReferenceY(56)
        controller.apply(model.state)
        window.layoutIfNeeded()

        let timeline = controller.timeline
        let u1Index = try #require((timeline.collectionViewLayout as? ChatTimelineLayout)?.index(of: .entry(ChatEntryID("u1"))))
        let u1MaxY = controller.geometry.maxY(at: u1Index)

        // Put u1's bottom at screenY = 74 (above topObstruction=82, but STILL visible below nestledVisualBottom=56).
        controller.scrollViewWillBeginDragging(timeline)
        timeline.setContentOffset(CGPoint(x: 0, y: u1MaxY - 74), animated: false)
        controller.scrollViewDidEndDragging(timeline, willDecelerate: false)
        window.layoutIfNeeded()
        #expect(controller.stickyUserMessage == nil, "bubble is still visible below the nestled camera pill")

        // Scroll 24pt further so u1's bottom slides behind the nestled pill (screenY = 50 <= 56).
        controller.scrollViewWillBeginDragging(timeline)
        timeline.setContentOffset(CGPoint(x: 0, y: u1MaxY - 50), animated: false)
        controller.scrollViewDidEndDragging(timeline, willDecelerate: false)
        window.layoutIfNeeded()
        #expect(controller.stickyUserMessage?.id == .entry(ChatEntryID("u1")))
    }
}

