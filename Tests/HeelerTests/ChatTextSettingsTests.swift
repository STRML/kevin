import SwiftUI
import Testing
import UIKit
import XCTest

@testable import Heeler

@Suite("Chat text settings")
struct ChatTextSettingsTests {
    @Test func storedPercentAndLegacyOffsetsUseTheSameSizeSetting() {
        #expect(ChatTextSettings.percent(stored: 100) == 100)
        #expect(ChatTextSettings.percent(stored: 180) == 160)
        #expect(ChatTextSettings.percent(stored: 50) == 70)
        #expect(ChatTextSettings.percent(stored: 0) == 100)
        #expect(ChatTextSettings.percent(stored: -2) == 88)
    }

    @Test func chatScaleMultipliesThePreferredFontEvenAtAccessibilitySizes() {
        for category in [DynamicTypeSize.xSmall, .large, .accessibility5] {
            let base = ChatTextSettings.bodyPointSize(at: category)
            #expect(ChatTextSettings.points(for: .body, size: category, percent: 70) == base * 0.7)
            #expect(ChatTextSettings.points(for: .body, size: category, percent: 160) == base * 1.6)
        }
    }

    @Test func compactIsTheSharedDefaultForRowsBubblesAndCode() {
        let density = AgentDisplayDensity.defaultValue
        #expect(density == .compact)
        #expect(density.timelineGap(4) == 6)
        #expect(density.timelineGap(24, startsTurn: true) == 10)
        #expect(density.timelineGap(0) == 0)
        #expect(density.toolHeight == 28)
        #expect(density.bubbleHorizontal == 12 && density.bubbleVertical == 8)
        #expect(density.codeInset == 8)
        #expect(AgentDisplayDensity.comfortable.timelineGap(24, startsTurn: true) == 24)
    }

    @Test func comfortableToolButtonsAreTouchTargetsAndCompactDrawsThemAtTheirContent() {
        #expect(AgentDisplayDensity.comfortable.toolRowHeight(hasAction: true) >= 44)
        #expect(AgentDisplayDensity.compact.toolRowHeight(hasAction: true) == 0)
        for density in AgentDisplayDensity.allCases {
            #expect(density.toolRowHeight(hasAction: false) == density.toolHeight)
        }
    }

    @Test func compactStatusNeedsAnExplicitReveal() {
        for typing in [false, true] {
            #expect(!AgentDisplayDensity.compact.showsStatus(typing: typing, revealed: false))
            #expect(AgentDisplayDensity.compact.showsStatus(typing: typing, revealed: true))
            #expect(AgentDisplayDensity.comfortable.showsStatus(typing: typing, revealed: false) == !typing)
        }
    }

    @Test func keyboardDownComposerRestsAtTheExistingHomeIndicatorSafeArea() {
        for density in AgentDisplayDensity.allCases {
            #expect(density.cardBottomInset(keyboardVisible: false) == 0)
            #expect(density.cardBottomInset(keyboardVisible: true) == density.outerInset)
        }
    }

    @Test func phoneComposerAndSwitcherFitAboveA460PointKeyboardFreeArea() {
        for density in AgentDisplayDensity.allCases {
            let height = density.composerHeight(editor: 36, switcher: 44)
            #expect(height <= 460 * 0.22)
            #expect(height >= 88)
            #expect(density.inputBottomInset >= 6)
            #expect(density.editorVerticalInset >= 8)
        }
        #expect(AgentDisplayDensity.compact.composerHeight(editor: 36, switcher: 44)
            < AgentDisplayDensity.comfortable.composerHeight(editor: 36, switcher: 44))
        #expect(AgentDisplayDensity.compact.composerHeight(editor: 76, switcher: 44)
            - AgentDisplayDensity.compact.composerHeight(editor: 44, switcher: 44) == 32)
    }

    @MainActor @Test func theHostedPhoneComposerFitsWithTheKeyboardUp() throws {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        let name = "chat-composer-layout-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let composer = layoutComposer(keyboard: .tools)
        for density in AgentDisplayDensity.allCases {
            defaults.set(density.rawValue, forKey: AgentDisplayDensity.key)
            let view = composer.defaultAppStorage(defaults).dynamicTypeSize(.large)
                .fixedSize(horizontal: false, vertical: true)
            let host = UIHostingController(rootView: view)
            let size = host.sizeThatFits(in: CGSize(width: 390, height: 460))
            let expected = density.composerHeight(editor: 36, switcher: 44)
            #expect(abs(size.height - expected) <= 1)
        }
    }

    @MainActor private func layoutComposer(
        keyboard: AgentComposerKeyboardPresentation,
        store: AgentComposerStore = AgentComposerStore(target: "layout-test") { _ in throw CancellationError() }
    ) -> AgentComposerView<EmptyView> {
        let actions = AgentComposerActions(
            canBegin: true, attachLinkCount: 0, addImage: {}, addFile: nil, showAttachLinks: {},
            openTerminal: nil, isOpeningTerminal: false, showChanges: nil, startAgent: nil,
            manageSnippets: {}, showSkills: nil, showWorktreeDetails: nil,
            renameAgent: nil, renameWorkspace: nil, closeAgent: nil, backToConsole: {})
        return AgentComposerView(
            store: store, status: .idle, hostTelemetry: nil, chromeColorScheme: .light,
            switcher: TerminalAgentSwitcher(items: [], selectedID: nil, onSelect: { _ in }, onTogglePin: { _ in }),
            keyboardHandoff: TerminalKeyboardHandoff(), keyboardHeight: 300, actions: actions,
            attachLinksPopover: AttachLinksPopover(origin: .composerChip, presentedOrigin: .constant(nil),
                links: [], open: { _ in }, copy: { _ in }), skills: nil, keyboardPresentation: .constant(keyboard),
            prepareKeyboardPresentation: { _ in }, collapsesWithoutKeyboard: true)
    }

    @MainActor @Test(arguments: [390, 466, 678])
    func typingPastFiveLinesKeepsTheCaretInTheHostedComposer(width: Int) async throws {
        let name = "composer-caret-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let composer = layoutComposer(keyboard: .system)
            .dynamicTypeSize(.large).defaultAppStorage(defaults)
            .fixedSize(horizontal: false, vertical: true)
        let host = UIHostingController(rootView: composer.frame(maxHeight: .infinity, alignment: .top))
        host.safeAreaRegions = []
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        window.frame = CGRect(x: 0, y: 0, width: CGFloat(width), height: width == 678 ? 466 : 678)
        defer {
            window.isHidden = true
            previous?.makeKeyAndVisible()
        }
        window.layoutIfNeeded()
        func findEditor(in view: UIView) -> AgentComposerUITextView? {
            if let editor = view as? AgentComposerUITextView { return editor }
            for child in view.subviews {
                if let editor = findEditor(in: child) { return editor }
            }
            return nil
        }
        let editor = try #require(findEditor(in: host.view))
        try #require(editor.becomeFirstResponder())
        let initialHeight = editor.bounds.height
        func settle(_ ready: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            repeat {
                window.layoutIfNeeded()
                if ready() { return }
                try await Task.sleep(for: .milliseconds(10))
            } while ContinuousClock.now < deadline
        }
        var expected = "one\ntwo\nthree"
        editor.insertText(expected)
        try await settle { editor.bounds.height > initialHeight + 1 }
        let middleHeight = editor.bounds.height
        #expect(middleHeight > initialHeight + 1)
        let cap = 5 * editor.draftLineHeight + editor.textContainerInset.top + editor.textContainerInset.bottom
        for line in 4...10 {
            let addition = "\nline \(line)"
            expected += addition
            editor.insertText(addition)
        }
        try await settle { abs(editor.bounds.height - cap) <= 1 && editor.isScrollEnabled }
        #expect(middleHeight < cap && abs(editor.bounds.height - cap) <= 1)
        try #require(editor.isFirstResponder && editor.isScrollEnabled)
        for (step, addition) in [("line-11", "\nnext line"), ("rewrap", String(repeating: " wrap", count: 35)),
                                 ("line-12", "\nlast line")] {
            expected += addition
            editor.insertText(addition)
            if step == "rewrap" {
                window.frame.size.width -= 64
            }
            let end = NSRange(location: (expected as NSString).length, length: 0)
            func caretIsVisible() -> Bool {
                guard let selection = editor.selectedTextRange else { return false }
                let caret = editor.caretRect(for: selection.end)
                let visible = editor.bounds.inset(by: editor.adjustedContentInset).insetBy(dx: -1, dy: -1)
                return !caret.isEmpty && visible.contains(caret)
            }
            try await settle {
                editor.text == expected && editor.selectedRange == end && caretIsVisible()
                    && editor.isScrollEnabled && editor.contentOffset.y > 0 && abs(editor.bounds.height - cap) <= 1
            }
            let caret = editor.selectedTextRange.map { editor.caretRect(for: $0.end) }
            let evidence = "step \(step), width \(width), UTF16 \((editor.text as NSString).length)/\(end.location), "
                + "selection \(editor.selectedRange), caret \(String(describing: caret)), bounds \(editor.bounds), "
                + "content \(editor.contentSize), cap \(cap), scroll \(editor.isScrollEnabled), focus \(editor.isFirstResponder)"
            print("COMPOSER_CARET \(evidence)")
            if !caretIsVisible() {
                let container = editor.textContainer
                let viewport = editor.textLayoutManager?.textViewportLayoutController
                print("COMPOSER_LAYOUT \(step) width \(width), container \(container.size), maxLines \(container.maximumNumberOfLines), "
                    + "heightTracksView \(container.heightTracksTextView), viewport \(String(describing: viewport?.viewportBounds)), "
                    + "viewportRange \(String(describing: viewport?.viewportRange))")
            }
            #expect(editor.text == expected && editor.selectedRange == end, "\(evidence)")
            #expect(caretIsVisible(), "\(evidence)")
            #expect(editor.isScrollEnabled && abs(editor.bounds.height - cap) <= 1 && editor.contentOffset.y > 0, "\(evidence)")
        }
        let lastCaret = editor.caretRect(for: editor.endOfDocument)
        let evidence = "width \(width), end caret \(lastCaret), editor \(editor.bounds), content \(editor.contentSize)"
        print("COMPOSER_CARET \(evidence)")
        #expect(lastCaret.maxY <= editor.contentSize.height + 1, "\(evidence)")
        editor.selectedRange = NSRange(location: 0, length: (editor.text as NSString).length)
        editor.insertText("short")
        try await settle { editor.bounds.height <= middleHeight && !editor.isScrollEnabled }
        #expect(editor.text == "short")
        #expect(editor.bounds.height <= middleHeight && !editor.isScrollEnabled)
        #expect(abs(editor.contentOffset.y + editor.adjustedContentInset.top) <= 1)
    }

    @MainActor @Test func resigningComposerFocusDuringARacingUpdateDoesNotRepopKeyboard() async throws {
        @MainActor final class HostState: ObservableObject {
            @Published var hasSoftwareKeyboard = true
            @Published var keyboardIsLeaving = false
            @Published var focusRequest = 0
        }
        struct HostView: View {
            @ObservedObject var state: HostState
            let store: AgentComposerStore
            @State private var presentation: AgentComposerKeyboardPresentation = .system
            var body: some View {
                let actions = AgentComposerActions(
                    canBegin: true, attachLinkCount: 0, addImage: {}, addFile: nil, showAttachLinks: {},
                    openTerminal: nil, isOpeningTerminal: false, showChanges: nil, startAgent: nil,
                    manageSnippets: {}, showSkills: nil, showWorktreeDetails: nil,
                    renameAgent: nil, renameWorkspace: nil, closeAgent: nil, backToConsole: {})
                AgentComposerView(
                    store: store, status: .idle, hostTelemetry: nil, chromeColorScheme: .light,
                    switcher: TerminalAgentSwitcher(items: [], selectedID: nil, onSelect: { _ in }, onTogglePin: { _ in }),
                    keyboardHandoff: TerminalKeyboardHandoff(), keyboardHeight: state.hasSoftwareKeyboard ? 300 : 0,
                    hasSoftwareKeyboard: state.hasSoftwareKeyboard, actions: actions,
                    attachLinksPopover: AttachLinksPopover(origin: .composerChip, presentedOrigin: .constant(nil),
                        links: [], open: { _ in }, copy: { _ in }),
                    skills: nil, keyboardPresentation: $presentation,
                    prepareKeyboardPresentation: { _ in },
                    focusRequest: state.focusRequest,
                    collapsesWithoutKeyboard: true,
                    keyboardIsLeaving: state.keyboardIsLeaving)
                .frame(maxHeight: .infinity, alignment: .top)
            }
        }
        let state = HostState()
        let store = AgentComposerStore(target: "repop-test") { _ in throw CancellationError() }
        let host = UIHostingController(rootView: HostView(state: state, store: store))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 678)
        defer {
            window.isHidden = true
            previous?.makeKeyAndVisible()
        }
        window.layoutIfNeeded()
        func findEditor(in view: UIView) -> AgentComposerUITextView? {
            if let editor = view as? AgentComposerUITextView { return editor }
            for child in view.subviews {
                if let editor = findEditor(in: child) { return editor }
            }
            return nil
        }
        let editor = try #require(findEditor(in: host.view))
        try #require(editor.becomeFirstResponder())
        for _ in 0..<20 {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(editor.isFirstResponder)

        // Simulate UIKit `.onDrag` resigning first responder while a simultaneous SwiftUI
        // update (from scroll/keyboardWillHide) re-evaluates `AgentComposerTextEditor` with
        // the still-stale `isFocused == true`.
        state.keyboardIsLeaving = true
        state.hasSoftwareKeyboard = false
        _ = editor.resignFirstResponder()
        window.layoutIfNeeded()

        for _ in 0..<20 {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(!editor.isFirstResponder, "Stale updateUIView after scroll dismissal must not repop the keyboard")

        // A genuine subsequent focus request from SwiftUI must still focus the editor.
        state.hasSoftwareKeyboard = true
        state.keyboardIsLeaving = false
        state.focusRequest += 1
        let deadline = ContinuousClock.now + .seconds(2)
        while !editor.isFirstResponder, ContinuousClock.now < deadline {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(editor.isFirstResponder)
    }

    @MainActor @Test func sameHeightTypingSkipsIntrinsicContentSizeInvalidation() async throws {
        let name = "composer-intrinsic-gate-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = AgentComposerStore(target: "layout-test") { _ in throw CancellationError() }
        let composer = layoutComposer(keyboard: .system, store: store)
            .dynamicTypeSize(.large).defaultAppStorage(defaults)
            .fixedSize(horizontal: false, vertical: true)
        let host = UIHostingController(rootView: composer.frame(maxHeight: .infinity, alignment: .top))
        host.safeAreaRegions = []
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 678)
        defer {
            window.isHidden = true
            previous?.makeKeyAndVisible()
        }
        window.layoutIfNeeded()
        func findEditor(in view: UIView) -> AgentComposerUITextView? {
            if let editor = view as? AgentComposerUITextView { return editor }
            for child in view.subviews {
                if let editor = findEditor(in: child) { return editor }
            }
            return nil
        }
        let editor = try #require(findEditor(in: host.view))
        try #require(editor.becomeFirstResponder())
        func settle() async throws {
            for _ in 0..<10 {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        try await settle()

        // Single-line edits that keep height unchanged must not invalidate intrinsic content size.
        let beforeSingleLine = editor.intrinsicInvalidationCount
        for ch in "hello world" {
            editor.insertText(String(ch))
            editor.layoutIfNeeded()
            window.layoutIfNeeded()
        }
        #expect(editor.intrinsicInvalidationCount == beforeSingleLine)
        let singleLineHeight = editor.bounds.height

        // Growing to a second line must invalidate so SwiftUI expands the composer.
        editor.insertText("\nline 2")
        editor.layoutIfNeeded()
        window.layoutIfNeeded()
        #expect(editor.intrinsicInvalidationCount > beforeSingleLine)
        try await settle()
        let twoLineHeight = editor.bounds.height
        #expect(twoLineHeight > singleLineHeight)

        // Growing past the 5-line cap stabilizes height again; further lines must skip invalidation.
        editor.insertText("\n3\n4\n5\n6\n7")
        try await settle()
        #expect(editor.bounds.height > twoLineHeight)
        let atCapCount = editor.intrinsicInvalidationCount
        editor.insertText("\n8")
        editor.layoutIfNeeded()
        window.layoutIfNeeded()
        editor.insertText(" more")
        editor.layoutIfNeeded()
        window.layoutIfNeeded()
        #expect(editor.intrinsicInvalidationCount == atCapCount)

        // A programmatic clear must still shrink the composer, so a latched
        // pending invalidation cannot pin it at the capped height.
        store.clearDraft()
        try await settle()
        #expect(editor.text.isEmpty)
        #expect(abs(editor.bounds.height - singleLineHeight) <= 0.5)
    }

    @MainActor private func makeWindow(hosting controller: UIViewController) throws -> UIWindow {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = controller
        window.isHidden = false
        return window
    }

    @MainActor @Test func aFreshTimelineInstallsItsReadingTraitBeforeInspectingIt() throws {
        let controller = ChatTimelineController(actions: ChatTimelineActions())
        #expect(!controller.traitOverrides.contains(ChatReadingTrait.self))
        controller.setTypography(size: .large, font: .rounded, reading: .proportional)
        let window = try makeWindow(hosting: controller)
        defer { window.isHidden = true }
        window.updateTraitsIfNeeded()
        #expect(controller.timeline.traitCollection[ChatReadingTrait.self] == .proportional)
        let terminal = ChatReadingStyle.terminal(.menlo, points: 12)
        controller.setTypography(size: .large, font: .rounded, reading: terminal)
        window.updateTraitsIfNeeded()
        #expect(controller.timeline.traitCollection[ChatReadingTrait.self] == terminal)
        #expect(controller.timeline.traitCollection.chatFont == .rounded)
    }

    @MainActor @Test func changingChatPercentResizesAnUnmeasuredRowEstimate() throws {
        let owner = UIViewController()
        let window = try makeWindow(hosting: owner)
        defer { window.isHidden = true }
        let layout = ChatTimelineLayout()
        let collection = UICollectionView(frame: CGRect(x: 0, y: 0, width: 390, height: 460),
                                          collectionViewLayout: layout)
        // Inherit live traits without creating a cell that would replace the estimate.
        collection.isHidden = true
        owner.view.addSubview(collection)
        layout.itemIDs = { [.liveTurn] }
        layout.rowInfo = { _ in (.assistant, ChatRowExtent(textBytes: 2_000, blocks: 2), 0) }
        owner.traitOverrides.preferredContentSizeCategory = .large

        func estimate(at percent: Int) -> CGFloat {
            owner.traitOverrides[ChatPercentTrait.self] = percent
            window.updateTraitsIfNeeded()
            #expect(collection.traitCollection[ChatPercentTrait.self] == percent)
            layout.prepare()
            return layout.geometry.height(at: 0)
        }
        let small = estimate(at: 70)
        let large = estimate(at: 160)
        #expect(large > small)
    }

    @MainActor @Test func changingChatPercentRewrapsTheSameTimelineAtTheSameWidth() async throws {
        let controller = ChatTimelineController(actions: ChatTimelineActions())
        let window = try makeWindow(hosting: controller)
        defer { window.isHidden = true }

        let text = String(repeating: "This message wraps across several lines. ", count: 12)
        let row = ChatRow(id: .entry(ChatEntryID("scale")), content: .user(ChatUserMessage(text: text)),
                          revision: 1, topSpacing: 0)
        controller.setTypography(size: .large, font: .system, percent: 70)
        window.updateTraitsIfNeeded()
        window.layoutIfNeeded()
        #expect(controller.timeline.traitCollection[ChatPercentTrait.self] == 70)
        controller.apply(ChatTimelineState(generation: 1, revision: 1, rows: [row], isReady: true))
        let small = try #require(controller.cellFrame(of: row.id))
        #expect(small.height > 0)

        controller.setTypography(size: .large, font: .system, percent: 160)
        window.updateTraitsIfNeeded()
        #expect(controller.timeline.traitCollection[ChatPercentTrait.self] == 160)
        // UIHostingConfiguration can report its changed intrinsic height on a later layout pass.
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            window.layoutIfNeeded()
            if let frame = controller.cellFrame(of: row.id), frame.height > small.height { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let large = try #require(controller.cellFrame(of: row.id))
        #expect(large.width == small.width)
        #expect(large.height > small.height)
    }

    @Test func theOffsetStepsFromTheSystemSize() {
        #expect(ChatTextSettings.size(system: .large, offset: 0) == .large)
        #expect(ChatTextSettings.size(system: .large, offset: ChatTextSettings.defaultSizeOffset) < .large)
        #expect(ChatTextSettings.size(system: .large, offset: 2) == .xxLarge)
        #expect(ChatTextSettings.size(system: .accessibility1, offset: -1) == .xxxLarge)
    }

    @Test func theSizeStaysWithinDynamicType() {
        #expect(ChatTextSettings.size(system: .xSmall, offset: -3) == .xSmall)
        #expect(ChatTextSettings.size(system: .accessibility5, offset: 3) == .accessibility5)
        // An offset stored past the range counts as its end.
        #expect(ChatTextSettings.size(system: .large, offset: -10) == .xSmall)
        #expect(ChatTextSettings.size(system: .large, offset: 10) == .xxxLarge)
    }

    @Test func theBodySizeReadsAsPoints() {
        #expect(ChatTextSettings.bodyPointSize(at: .large) == 17)
        #expect(ChatTextSettings.bodyPointSize(at: .small) == 15)
    }

    // MARK: Compact row spacing

    /// One line of the Chat font at 100 %, as the timeline measures it.
    private static let line = ChatTextMetrics.standard.lineHeight

    @Test func compactGapsFollowTheChatTextPercentAndComfortableOnesDoNot() {
        let compact = AgentDisplayDensity.compact
        #expect(compact.timelineGap(4, percent: 100) == 6)
        #expect(compact.timelineGap(24, startsTurn: true, percent: 100) == 10)
        #expect(compact.timelineGap(4, percent: 160) == 9.6)
        #expect(compact.timelineGap(24, startsTurn: true, percent: 70) == 7)
        #expect(compact.timelineGap(0, percent: 160) == 0)
        for percent in [70, 100, 160] {
            #expect(AgentDisplayDensity.comfortable.timelineGap(24, startsTurn: true, percent: percent) == 24)
            #expect(AgentDisplayDensity.comfortable.timelineGap(4, percent: percent, slack: 11) == 4)
        }
    }

    @Test func aGapNextToAToolRowTakesOffTheBlankRoomItsHeightLeavesAroundTheLine() {
        let compact = AgentDisplayDensity.compact
        // A row that opens is drawn at its content, so it has none; a plain 28 pt
        // row around a 22 pt line has 3.
        #expect(compact.toolRowSlack(.actionable, percent: 100) == 0)
        #expect(compact.toolRowSlack(.passive, percent: 100) == 3)
        #expect(compact.toolRowSlack(nil, percent: 100) == 0)
        #expect(compact.timelineGap(10, percent: 100, slack: 11) == 0)
        #expect(compact.timelineGap(24, startsTurn: true, percent: 100, slack: 3) == 7)
        // A larger text fills the plain row, so nothing is taken off.
        #expect(compact.toolRowSlack(.passive, percent: 160) == 0)
        #expect(AgentDisplayDensity.comfortable.toolRowSlack(.actionable, percent: 100) == 0)
        #expect(AgentDisplayDensity.comfortable.toolRowSlack(.passive, percent: 100) == 0)
    }

    @Test func onlyTheRowsThatDrawAFortyFourPointTargetCountAsActionable() {
        let group = ChatToolGroup(
            summary: "Ran 3 commands", kind: .command, added: nil, removed: nil, failed: 0, isRunning: false,
            calls: 3, isOpen: false)
        #expect(ChatRow.Content.toolGroup(group).toolRowKind == .actionable)
        #expect(ChatRow.Content.tool(Self.ranTool).toolRowKind == .actionable)
        #expect(ChatRow.Content.tool(Self.declinedTool).toolRowKind == .passive)
        #expect(ChatRow.Content.assistant(source: "Hi", blocks: []).toolRowKind == nil)
        #expect(ChatRow.Content.user(ChatUserMessage(text: "ok")).toolRowKind == nil)
    }

    @Test(arguments: [70, 100, 160])
    func inCompactNoGapBetweenRowsIsOverHalfALineAtAnyChatTextSize(percent: Int) {
        let rows = Self.sequence()
        let half = Self.line * CGFloat(percent) / 100 / 2
        for (previous, next) in zip(rows, rows.dropFirst()) {
            let gap = next.topSpacing(in: .compact, percent: percent)
            #expect(gap <= half + 0.001, "\(previous.id) to \(next.id) at \(percent) %: \(gap) > \(half)")
        }
    }

    @Test func comfortableRowGapsAreTheBuildersOwnAtAnyChatTextSize() {
        for percent in [70, 100, 160] {
            for row in Self.sequence() {
                #expect(row.topSpacing(in: .comfortable, percent: percent) == row.topSpacing)
            }
        }
    }

    @Test func aRowThatOpensKeepsTheOrdinaryGapAndBesideAPlainOneTheGapLosesItsRoom() {
        // assistant, tool summary, user, tool, image tool, assistant: plain compact gaps.
        #expect(Self.sequence().map { $0.topSpacing(in: .compact, percent: 100) } == [6, 6, 10, 6, 6, 6])

        var rows = Self.rows([
            .tool(Self.declinedTool), .user(ChatUserMessage(text: "ok")), .tool(Self.ranTool),
            .user(ChatUserMessage(text: "again")),
        ])
        ChatTimelineProjection.applyAdjacency(to: &rows)
        // A plain 28 pt row's 3 pt of room comes off the gap beside it, on either side.
        #expect(rows.map { $0.topSpacing(in: .compact, percent: 100) } == [3, 7, 6, 10])
    }

    @MainActor @Test func aTouchInTheGapBetweenRowsGoesToTheNearerRowThatOpens() async throws {
        let controller = ChatTimelineController(actions: ChatTimelineActions())
        let window = try makeWindow(hosting: controller)
        defer { window.isHidden = true }
        controller.setTypography(size: .large, font: .system, percent: 100, density: .compact)
        window.updateTraitsIfNeeded()
        window.layoutIfNeeded()

        let group = ChatToolGroup(
            summary: "Ran 3 commands", kind: .command, added: nil, removed: nil, failed: 0, isRunning: false,
            calls: 3, isOpen: false)
        func row(_ name: String, _ content: ChatRow.Content, _ revision: Int) -> ChatRow {
            ChatRow(id: .entry(ChatEntryID(name)), content: content, revision: revision, topSpacing: 0)
        }
        let assistant = row("a", .assistant(source: "Done.", blocks: []), 1)
        let first = ChatRow(id: .group(ChatEntryID("g1")), content: .toolGroup(group), revision: 2, topSpacing: 0)
        let second = ChatRow(id: .group(ChatEntryID("g2")), content: .toolGroup(group), revision: 3, topSpacing: 0)
        let user = row("u", .user(ChatUserMessage(text: "ok")), 4)
        controller.apply(
            ChatTimelineState(generation: 1, revision: 1, rows: [assistant, first, second, user], isReady: true))
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline, controller.cellFrame(of: user.id) == nil {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        let firstFrame = try #require(controller.cellFrame(of: first.id))
        let secondFrame = try #require(controller.cellFrame(of: second.id))
        let userFrame = try #require(controller.cellFrame(of: user.id))
        let x = firstFrame.midX

        // Text above a row that opens: its whole gap is the row's.
        #expect(controller.gapTapTarget(at: CGPoint(x: x, y: firstFrame.minY + 1)) == first.id)
        #expect(controller.gapTapTarget(at: CGPoint(x: x, y: firstFrame.minY + 5)) == first.id)
        // Between two rows that open, the gap splits at its midpoint (6 pt gap, 3 pt each).
        #expect(controller.gapTapTarget(at: CGPoint(x: x, y: secondFrame.minY + 1)) == first.id)
        #expect(controller.gapTapTarget(at: CGPoint(x: x, y: secondFrame.minY + 2.9)) == first.id)
        #expect(controller.gapTapTarget(at: CGPoint(x: x, y: secondFrame.minY + 3.1)) == second.id)
        #expect(controller.gapTapTarget(at: CGPoint(x: x, y: secondFrame.minY + 5)) == second.id)
        // Under a row that opens, before a bubble: the whole gap below it is the row's.
        #expect(controller.gapTapTarget(at: CGPoint(x: x, y: userFrame.minY + 1)) == second.id)
        #expect(controller.gapTapTarget(at: CGPoint(x: x, y: userFrame.minY + 9)) == second.id)
        // The rows' own content, and the bubble's, take their own touches.
        #expect(controller.gapTapTarget(at: CGPoint(x: x, y: secondFrame.midY + 4)) == nil)
        #expect(controller.gapTapTarget(at: CGPoint(x: x, y: userFrame.maxY - 4)) == nil)

        // Comfortable draws its own 44 pt targets and has no gap routing.
        controller.setTypography(size: .large, font: .system, percent: 100, density: .comfortable)
        window.updateTraitsIfNeeded()
        window.layoutIfNeeded()
        #expect(controller.gapTapTarget(at: CGPoint(x: x, y: secondFrame.minY + 1)) == nil)
    }

    @MainActor @Test func aTapInAGapOpensTheRowItPressedOrNothing() async throws {
        let controller = ChatTimelineController(actions: ChatTimelineActions())
        let window = try makeWindow(hosting: controller)
        defer { window.isHidden = true }
        controller.setTypography(size: .large, font: .system, percent: 100, density: .compact)
        window.updateTraitsIfNeeded()
        window.layoutIfNeeded()

        let group = ChatToolGroup(
            summary: "Ran 3 commands", kind: .command, added: nil, removed: nil, failed: 0, isRunning: false,
            calls: 3, isOpen: false)
        let assistant = ChatRow(
            id: .entry(ChatEntryID("a")), content: .assistant(source: "Done.", blocks: []), revision: 1, topSpacing: 0)
        let first = ChatRow(id: .group(ChatEntryID("g1")), content: .toolGroup(group), revision: 2, topSpacing: 0)
        let second = ChatRow(id: .group(ChatEntryID("g2")), content: .toolGroup(group), revision: 3, topSpacing: 0)
        controller.apply(
            ChatTimelineState(generation: 1, revision: 1, rows: [assistant, first, second], isReady: true))
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline, controller.cellFrame(of: second.id) == nil {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        let firstFrame = try #require(controller.cellFrame(of: first.id))
        let point = CGPoint(x: firstFrame.midX, y: firstFrame.minY + 1)

        // The row it pressed moved down a place while the finger was down, and the gap under the
        // finger is now another row's. Rows of one height swap, so nothing above the gap moves.
        #expect(controller.beginGapTap(at: point))
        controller.apply(
            ChatTimelineState(generation: 1, revision: 2, rows: [assistant, second, first], isReady: true))
        let swapDeadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < swapDeadline, controller.visibleRowIDs != [assistant.id, second.id, first.id] {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        window.layoutIfNeeded()
        let swapped = try #require(controller.cellFrame(of: second.id))
        #expect(swapped.minY == firstFrame.minY)
        #expect(controller.gapTapTarget(at: point) == second.id)
        #expect(controller.endGapTap(at: point) == nil)

        // A lift with no press that began in a gap opens nothing.
        #expect(controller.endGapTap(at: point) == nil)

        // Nothing changed between the touch going down and lifting: it opens the row it pressed.
        #expect(controller.beginGapTap(at: point))
        #expect(controller.endGapTap(at: point) == second.id)
    }

    private static var ranTool: ChatToolActivity {
        ChatToolActivity(kind: .command, name: "Bash", title: "ls", status: .succeeded)
    }

    private static var declinedTool: ChatToolActivity {
        ChatToolActivity(kind: .command, name: "Bash", title: "ls", status: .declined)
    }

    private static func rows(_ contents: [ChatRow.Content]) -> [ChatRow] {
        contents.enumerated().map { index, content in
            ChatRow(id: .entry(ChatEntryID("r\(index)")), content: content, revision: index, topSpacing: 0)
        }
    }

    /// A conversation of text, a tool summary, a user's message, a tool, a tool
    /// that reads an image, and text again, spaced as the timeline spaces it.
    private static func sequence() -> [ChatRow] {
        let group = ChatToolGroup(
            summary: "Ran 3 commands", kind: .command, added: nil, removed: nil, failed: 2, isRunning: false,
            calls: 3, isOpen: false)
        var image = ChatToolActivity(kind: .fileRead, name: "Read", title: "a.png", status: .succeeded)
        image.imagePath = "/tmp/a.png"
        var rows = Self.rows([
            .assistant(source: "Done.", blocks: []), .toolGroup(group), .user(ChatUserMessage(text: "ok")),
            .tool(Self.ranTool), .tool(image), .assistant(source: "Here.", blocks: []),
        ])
        ChatTimelineProjection.applyAdjacency(to: &rows)
        return rows
    }

    @MainActor @Test func aHostedTimelineSpacesARowByWhatIsReallyAboveItAndFollowsAFold() async throws {
        let controller = ChatTimelineController(actions: ChatTimelineActions())
        let window = try makeWindow(hosting: controller)
        defer { window.isHidden = true }
        var generation = 0
        var revision = 0

        /// A new generation reloads the timeline like a new conversation; the same one with a
        /// bumped revision is an update, where only rows whose revision or placement changed are
        /// configured again.
        func height(
            of id: ChatRowID, in density: AgentDisplayDensity, percent: Int, rows: [ChatRow],
            sameGeneration: Bool = false
        ) async throws -> CGFloat {
            controller.setTypography(size: .large, font: .system, percent: percent, density: density)
            window.updateTraitsIfNeeded()
            window.layoutIfNeeded()
            if !sameGeneration { generation += 1 }
            revision += 1
            controller.apply(ChatTimelineState(generation: generation, revision: revision, rows: rows, isReady: true))
            var last: CGFloat = 0
            let deadline = ContinuousClock.now + .seconds(2)
            while ContinuousClock.now < deadline {
                window.layoutIfNeeded()
                let now = controller.cellFrame(of: id)?.height ?? 0
                if now > 0, now == last { break }
                last = now
                try await Task.sleep(for: .milliseconds(20))
            }
            return try #require(controller.cellFrame(of: id)).height
        }

        let group = ChatToolGroup(
            summary: "Ran 3 commands", kind: .command, added: nil, removed: nil, failed: 0, isRunning: false,
            calls: 3, isOpen: false)
        func row(_ name: String, _ content: ChatRow.Content, _ revision: Int) -> ChatRow {
            ChatRow(id: .entry(ChatEntryID(name)), content: content, revision: revision, topSpacing: 0)
        }
        let assistant = row("a", .assistant(source: "Done.", blocks: []), 1)
        let tool = ChatRow(id: .group(ChatEntryID("g")), content: .toolGroup(group), revision: 2, topSpacing: 0)
        let plain = row("p", .tool(Self.declinedTool), 3)
        let user = row("u", .user(ChatUserMessage(text: "ok")), 4)

        // The same user row, first in the timeline and after each kind of row. The
        // projection spaces it: 24 after anything, 8 as the first row.
        let first = try await height(of: user.id, in: .compact, percent: 100, rows: [user])
        let afterTool = try await height(of: user.id, in: .compact, percent: 100, rows: [tool, user])
        let afterText = try await height(of: user.id, in: .compact, percent: 100, rows: [assistant, user])
        let afterPlain = try await height(of: user.id, in: .compact, percent: 100, rows: [plain, user])
        // A row that opens is drawn at its content, so the gap after it is the ordinary 10 pt.
        #expect(abs(afterText - afterTool) <= 0.5)
        // After a plain 28 pt row, 3 pt of its room comes off.
        #expect(abs(afterText - afterPlain - 3) <= 0.5)
        // First, the builder's 8 pt is 6 in compact.
        #expect(abs(afterText - first - 4) <= 0.5)
        // A fold takes the plain row away in the same generation and the user row keeps its own
        // revision: only its placement differs, and its cell is configured again with the gap of
        // the row it now follows.
        let before = try await height(of: user.id, in: .compact, percent: 100, rows: [assistant, plain, user])
        #expect(abs(before - afterPlain) <= 0.5)
        let folded = try await height(
            of: user.id, in: .compact, percent: 100, rows: [assistant, user], sameGeneration: true)
        #expect(abs(folded - afterText) <= 0.5)
        #expect(folded - before >= 2.5)
        // And back: the row returns, and the gap loses its 3 pt again.
        let unfolded = try await height(
            of: user.id, in: .compact, percent: 100, rows: [assistant, plain, user], sameGeneration: true)
        #expect(abs(unfolded - before) <= 0.5)
        // The gap grows with the Chat text size.
        let afterTextLarge = try await height(of: user.id, in: .compact, percent: 160, rows: [assistant, user])
        let afterToolLarge = try await height(of: user.id, in: .compact, percent: 160, rows: [tool, user])
        #expect(abs(afterTextLarge - afterToolLarge) <= 0.5)
        #expect(afterTextLarge - afterText >= 5.5)
        // Comfortable keeps the builder's 24 whatever the row follows.
        let comfortableText = try await height(of: user.id, in: .comfortable, percent: 100, rows: [assistant, user])
        let comfortableTool = try await height(of: user.id, in: .comfortable, percent: 100, rows: [tool, user])
        #expect(abs(comfortableText - comfortableTool) <= 0.5)
    }
}

@MainActor
final class ChatReadingCaptureTests: XCTestCase {
    private struct Line: Equatable {
        var start: Int
        var end: Int
        var y: CGFloat
        var width: CGFloat
    }

    /// The lines TextKit breaks a paragraph into at `width`, as the document draws them.
    private func lines(of block: ChatMarkdownBlock, width: CGFloat, reading: ChatReadingStyle) -> [Line] {
        let traits = UITraitCollection { traits in
            traits.preferredContentSizeCategory = .large
            traits[ChatReadingTrait.self] = reading
        }
        let typography = ChatMarkdownNativeTypography(traits: traits, isMuted: false, canOpenImages: false, canOpenFiles: false)
        let prepared = ChatMarkdownNativePreparedBlock.build(
            from: block, payload: nil, fonts: ChatMarkdownNativeFontPack(typography: typography))
        guard case .text(let text, _, _) = prepared else { return [] }
        let storage = NSTextStorage(attributedString: text)
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        var lines: [Line] = []
        layout.enumerateLineFragments(forGlyphRange: layout.glyphRange(for: container)) { rect, used, _, glyphs, _ in
            let characters = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            lines.append(Line(
                start: characters.location, end: characters.location + characters.length, y: rect.minY, width: used.width))
        }
        return lines
    }

    private func document(in view: UIView) -> ChatMarkdownDocumentUIView? {
        (view as? ChatMarkdownDocumentUIView) ?? view.subviews.lazy.compactMap { self.document(in: $0) }.first
    }

    private func mount(_ markdown: String, size: CGSize, reading: ChatReadingStyle, includeSession: Bool = false) throws
        -> (window: UIWindow, host: UIView, lines: [[Line]]) {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let blocks = ChatMarkdown.blocks(from: markdown)
        let padding = ChatTimelineMetrics.horizontalPadding
        let body = ChatMarkdownView(blocks: blocks)
            .padding(.horizontal, padding)
            .padding(.trailing, 18)
            .environment(\.chatReadingStyle, reading)
            .environment(\.dynamicTypeSize, .large)
            .fixedSize(horizontal: false, vertical: true)
        let session = ConsoleAgent(hostID: UUID(), hostName: "MacBook", agent: Agent(
            terminalID: "sample", kind: "claude", title: "Canvas Physics Engine Troubleshooting", status: .working,
            workspaceID: "w", tabID: "t", paneID: "p", cwd: "/work", revision: 1),
            workspaceLabel: nil, repositoryCheckout: nil)
        let material = VStack(alignment: .leading, spacing: 0) {
            if includeSession {
                AgentDetailHeader(palette: .system, isExpanded: .constant(true), onBack: {},
                                  title: AgentDetailHeaderTitle(session), catchUp: .updating)
                    .frame(height: 62)
            }
            body
        }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(Color(uiColor: .systemBackground))
            .environment(\.colorScheme, .dark)
            .ignoresSafeArea()
        let host = UIHostingController(rootView: material)
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = host
        window.isHidden = false
        host.view.frame = CGRect(origin: .zero, size: size)
        window.layoutIfNeeded()
        let drawn = try XCTUnwrap(document(in: host.view), "Mounted Markdown drew no document")
        let lines = blocks.map { self.lines(of: $0, width: drawn.bounds.width, reading: reading) }
        XCTAssertFalse(lines.joined().isEmpty)
        if blocks.count == 1, let last = lines[0].last, lines[0].count > 1 {
            let pitch = last.y - lines[0][lines[0].count - 2].y
            XCTAssertEqual(last.y + pitch, drawn.bounds.height, accuracy: pitch / 2, "The lines read are not the lines drawn")
        }
        return (window, host.view, lines)
    }

    func testCompareMountedChatReadingAtThreeViewports() throws {
        let supplied = ProcessInfo.processInfo.environment["KEVIN_READABILITY_MARKDOWN_B64"]
            .flatMap { Data(base64Encoded: $0) }.flatMap { String(data: $0, encoding: .utf8) }
        let fixture = supplied ?? """
        **Implementation notes**

        - The settings file now contains the three paths used by the sample app. Review the paths before running the next check.
        - Capture each change in the log. Keep \u{60}L1/L2/L3/L4/Middle/Range\u{60}, \u{60}current_max = 75A\u{60}, and \u{60}3x USR-TCP232-T2\u{60} verbatim.
        """
        let paragraph = String(repeating: "The settings file contains the paths used by the sample app. Review each change before running the next check. ", count: 5)
        for size in [CGSize(width: 466, height: 678), CGSize(width: 390, height: 844), CGSize(width: 669, height: 951)] {
            for (name, style) in [("legacy", ChatReadingStyle.inherited), ("chat", .proportional),
                                  ("terminal-font", .terminal(.jetBrainsMono, points: 8))] {
                let (window, host, _) = try mount(fixture, size: size, reading: style, includeSession: true)
                let format = UIGraphicsImageRendererFormat()
                format.scale = 3
                let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                    XCTAssertTrue(host.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true))
                }
                let capture = XCTAttachment(image: image)
                capture.name = "chat-readability-\(Int(size.width))-\(name)"
                capture.lifetime = .keepAlways
                add(capture)
                window.isHidden = true
                let (proseWindow, _, blocks) = try mount(paragraph, size: size, reading: style)
                defer { proseWindow.isHidden = true }
                let lines = try XCTUnwrap(blocks.max { $0.count < $1.count })
                guard lines.count > 2 else { XCTFail("Missing multi-line geometry for \(name) at \(size)"); continue }
                let counts = lines.dropLast().map { $0.end - $0.start }.sorted()
                let median = counts[counts.count / 2]
                let pitch = abs(lines[1].y - lines[0].y)
                XCTAssertGreaterThan(pitch, 0)
                print("CHAT_READING mode=\(name) viewport=\(size) contentWidth=\(size.width - 50) size=Large percent=100 proseMedianCPL=\(median) lines=\(lines.count) baselinePt=\(pitch) linesPerTextViewport=\(Int(size.height / max(1, pitch)))")
            }
        }
    }

    func testShortInlineCodeMovesIntactAndLongPathsBreakAtSeparators() throws {
        for token in ["L1/L2/L3/L4/Middle/Range", "current_max = 75A", "3x USR-TCP232-T2", "long_path/with-extra.parts/at_the-end"] {
            let prefix = "Ready for the next test "
            let text = prefix + "\u{60}" + token + "\u{60}"
            let shown = ChatMarkdownView.wrappingInlineCode(token)
            for width in [265, 300, 330] {
                let (window, _, blocks) = try mount(text, size: CGSize(width: width, height: 180), reading: .proportional)
                defer { window.isHidden = true }
                let lines = try XCTUnwrap(blocks.max { $0.count < $1.count })
                for line in lines.dropFirst() {
                    let offset = line.start - prefix.count
                    guard offset > 0 && offset < shown.count else { continue }
                    let before = shown.prefix(offset).filter { $0 != "\u{2060}" && $0 != "\u{200B}" }
                    XCTAssertTrue(token.count >= 24 && before.last.map { "/_.-".contains($0) } == true,
                                  "\(token) broke after \(before), width \(width)")
                }
            }
        }
    }
}
