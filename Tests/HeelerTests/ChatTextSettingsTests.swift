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

    @MainActor @Test func changingChatPercentRewrapsTheSameTimelineAtTheSameWidth() {
        let layout = ChatTimelineLayout()
        let collection = UICollectionView(frame: CGRect(x: 0, y: 0, width: 390, height: 460),
                                          collectionViewLayout: layout)
        layout.itemIDs = { [.liveTurn] }
        layout.rowInfo = { _ in (.assistant, ChatRowExtent(textBytes: 2_000, blocks: 2), 0) }
        collection.traitOverrides.preferredContentSizeCategory = .large
        collection.traitOverrides[ChatPercentTrait.self] = 70
        layout.prepare()
        let small = layout.geometry.height(at: 0)
        collection.traitOverrides[ChatPercentTrait.self] = 160
        layout.prepare()
        #expect(layout.geometry.height(at: 0) > small)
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
