import Foundation
import Testing

@testable import Heeler

@Suite("Input shortcut strip presentation")
struct InputShortcutStripPresentationTests {
    @Test func agentTerminalHasOneScrollableRowOfRoundKeys() {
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
