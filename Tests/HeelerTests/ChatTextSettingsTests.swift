import SwiftUI
import Testing
import UIKit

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

    @Test func activeToolButtonsOccupySeparateTouchTargets() {
        for density in AgentDisplayDensity.allCases {
            #expect(density.toolRowHeight(hasAction: true) >= 44)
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
        let store = AgentComposerStore(target: "layout-test") { _ in throw CancellationError() }
        let actions = AgentComposerActions(
            canBegin: true, attachLinkCount: 0, addImage: {}, addFile: nil, showAttachLinks: {},
            openTerminal: nil, isOpeningTerminal: false, showChanges: nil, startAgent: nil,
            manageSnippets: {}, showSkills: nil, showWorktreeDetails: nil,
            renameAgent: nil, renameWorkspace: nil, closeAgent: nil, backToConsole: {})
        let composer = AgentComposerView(
            store: store, status: .idle, hostTelemetry: nil, chromeColorScheme: .light,
            switcher: TerminalAgentSwitcher(items: [], selectedID: nil, onSelect: { _ in }, onTogglePin: { _ in }),
            keyboardHandoff: TerminalKeyboardHandoff(), keyboardHeight: 300, actions: actions,
            attachLinksPopover: AttachLinksPopover(origin: .composerChip, presentedOrigin: .constant(nil),
                links: [], open: { _ in }, copy: { _ in }), skills: nil, keyboardPresentation: .constant(.tools),
            prepareKeyboardPresentation: { _ in }, collapsesWithoutKeyboard: true)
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

    @MainActor private func makeWindow(hosting controller: UIViewController) throws -> UIWindow {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = controller
        window.isHidden = false
        return window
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
}
