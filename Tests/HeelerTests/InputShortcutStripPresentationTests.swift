import SwiftUI
import UIKit
import Testing

@testable import Heeler

@Suite("Input shortcut strip presentation")
struct InputShortcutStripPresentationTests {
    @MainActor @Test func selectedKeysRoundTripInOrderAndReset() throws {
        let suite = "quick-keys-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let storage = AppStorage<TerminalKeyConfiguration>(
            wrappedValue: TerminalKeyConfiguration(), TerminalKeyConfiguration.defaultsKey, store: defaults)
        let initial = storage.wrappedValue
        var edited = initial
        edited.remove(.key(.tab))
        edited.add(.key(.function(.f5)))
        edited.add(.key(.function(.f5)))
        edited.move(from: IndexSet(integer: edited.items.count - 1), to: 0)
        storage.wrappedValue = edited
        let restored = AppStorage<TerminalKeyConfiguration>(
            wrappedValue: TerminalKeyConfiguration(), TerminalKeyConfiguration.defaultsKey, store: defaults)
        #expect(restored.wrappedValue.items == [.key(.function(.f5))] + initial.items.filter { $0 != .key(.tab) })
        storage.wrappedValue = TerminalKeyConfiguration()
        let reset = AppStorage<TerminalKeyConfiguration>(
            wrappedValue: TerminalKeyConfiguration(rawValue: ""), TerminalKeyConfiguration.defaultsKey, store: defaults)
        #expect(reset.wrappedValue == initial)
    }

    @Test func unsupportedAndDuplicateIDsAreIgnoredAndAnEmptySelectionIsKept() {
        let loaded = TerminalKeyConfiguration(rawValue: "unknown,tab,option,tab,keyboard,more")
        #expect(loaded.items == [.key(.tab), .modifier(.option)])
        #expect(TerminalKeyConfiguration(rawValue: "").items.isEmpty)
        #expect(InputShortcutStripPresentation(surface: .directInput, keys: loaded).items
            == [.keyboard, .key(.tab), .modifier(.option), .more])
    }

    @MainActor @Test func everyAgentKeyUsesTheSameSquareTouchFrame() {
        let control = TerminalKeyboardControl()
        for percent in [50, 100, 400] {
            let metrics = TerminalKeyMetrics(percent: percent)
            let row = AgentTerminalKeyStrip(
                surface: .directInput, percent: percent, keyboardControl: control,
                toggleKeyboard: {}, sendKey: { _ in }, paste: { _ in }) { Image(systemName: "ellipsis") }
            for item in [.keyboard, .more, .edit] + TerminalKeyConfiguration.available {
                let host = UIHostingController(rootView: row.keyControl(item).fixedSize())
                let size = host.sizeThatFits(in: CGSize(width: 200, height: 200))
                #expect(size == CGSize(width: metrics.target, height: metrics.target))
            }
            for (armed, locked) in [(false, false), (true, false), (true, true)] {
                let host = UIHostingController(rootView: row.face(armed: armed, locked: locked).fixedSize())
                #expect(host.sizeThatFits(in: CGSize(width: 200, height: 200)) == CGSize(width: metrics.face, height: metrics.face))
            }
            #expect(metrics.target >= 44 && metrics.face <= metrics.target)
            if percent == 100 { #expect(metrics.face == 40) }
            for width in [320.0, 390.0, 669.0] {
                let slots = metrics.pageCapacity(width: width)
                #expect(slots > 0)
                let usedWidth = CGFloat(slots) * metrics.target + CGFloat(slots - 1) * metrics.pageSpacing(width: width)
                #expect(abs(usedWidth - width) < 0.001)
            }
        }
    }

    @Test func agentTerminalHasOneScrollableRowOfKeys() {
        let items = InputShortcutStripPresentation(surface: .agentComposer).items
        #expect(Array(items.prefix(8)) == [
            .keyboard, .modifier(.control), .modifier(.option), .modifier(.command),
            .modifier(.shift), .paste, .key(.tab), .key(.escape)
        ])
        #expect(Set(items).count == items.count)
        #expect(items.contains(.key(.enter)))
    }

    @Test func directInputScrollsItsMenuAlongWithTheKeys() {
        let strip = InputShortcutStripPresentation()
        let composer = InputShortcutStripPresentation(surface: .agentComposer)
        #expect(strip.leadingItems == composer.leadingItems + [.more])
        #expect(strip.trailingItems.isEmpty)
        #expect(composer.trailingItems.isEmpty)
    }

    @Test func theShellTerminalStripDropsPasteAndMoreAndPinsEnter() {
        let presentation = InputShortcutStripPresentation(surface: .shellTerminal)
        #expect(presentation.leadingItems == [
            .key(.escape), .key(.tab), .key(.shiftTab),
            .key(.up), .key(.down), .key(.left), .key(.right),
            .key(.backspace), .key(.shiftEnter),
        ])
        #expect(presentation.trailingItems == [.key(.enter)])
        #expect(!presentation.items.contains(.paste))
        #expect(!presentation.items.contains(.more))
    }
}
