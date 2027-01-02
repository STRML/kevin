import UIKit
import Testing

@testable import Heeler

// SPDX-License-Identifier: Apache-2.0
//
// The open Composer grows to five lines and scrolls past them. Chinese
// lays out taller than the body font's own line height, so a cap counted
// in body lines cut the last line off, and the caret's line stopped short
// of the bottom inset, under the edge fade.

// On a hardware keyboard Return sends the draft and Shift-Return starts a new
// line (#512). The input method keeps Return while it is composing, and ⌘↩
// stays with the scene's Send Composer Draft command.

@MainActor
@Suite("Composer hardware Return")
struct ComposerHardwareReturnTests {
    struct Press: Sendable, CustomTestStringConvertible {
        let keyCode: UIKeyboardHIDUsage
        let modifiers: UIKeyModifierFlags
        let hasMarkedText: Bool
        let sends: Bool
        let testDescription: String
    }

    nonisolated static let presses: [Press] = [
        Press(keyCode: .keyboardReturnOrEnter, modifiers: [], hasMarkedText: false,
              sends: true, testDescription: "Return"),
        Press(keyCode: .keypadEnter, modifiers: [.numericPad], hasMarkedText: false,
              sends: true, testDescription: "keypad Enter"),
        Press(keyCode: .keyboardReturnOrEnter, modifiers: [.alphaShift], hasMarkedText: false,
              sends: true, testDescription: "Return with Caps Lock"),
        Press(keyCode: .keyboardReturnOrEnter, modifiers: [.shift], hasMarkedText: false,
              sends: false, testDescription: "Shift-Return"),
        Press(keyCode: .keyboardReturnOrEnter, modifiers: [.alternate], hasMarkedText: false,
              sends: false, testDescription: "Option-Return"),
        Press(keyCode: .keyboardReturnOrEnter, modifiers: [.control], hasMarkedText: false,
              sends: false, testDescription: "Control-Return"),
        Press(keyCode: .keyboardReturnOrEnter, modifiers: [.command], hasMarkedText: false,
              sends: false, testDescription: "Command-Return"),
        Press(keyCode: .keyboardReturnOrEnter, modifiers: [], hasMarkedText: true,
              sends: false, testDescription: "Return while composing"),
        Press(keyCode: .keyboardA, modifiers: [], hasMarkedText: false,
              sends: false, testDescription: "a letter"),
    ]

    @Test(arguments: presses)
    func onlyAPlainReturnSends(press: Press) {
        #expect(ComposerHardwareReturn.sends(
            keyCode: press.keyCode,
            modifierFlags: press.modifiers,
            hasMarkedText: press.hasMarkedText) == press.sends)
    }

    @Test func midDraftAndSelectedRangeImageItemProviderPastesStageDirectlyWithoutMutatingDraft() {
        let view = AgentComposerUITextView()
        view.text = "Hello world from Kevin"
        var clipboardFallbackCount = 0
        var directMediaCounts: [Int] = []
        view.onPasteImage = { clipboardFallbackCount += 1 }
        view.onPasteMedia = { attachments in directMediaCounts.append(attachments.count) }

        let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { ctx in
            UIColor.systemGreen.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        let imageProvider = NSItemProvider(object: image)

        for selection in [NSRange(location: 0, length: 0), NSRange(location: 6, length: 0), NSRange(location: 6, length: 5), NSRange(location: 22, length: 0)] {
            view.selectedRange = selection
            #expect(view.canPaste([imageProvider]))
            view.paste(itemProviders: [imageProvider])
            #expect(view.text == "Hello world from Kevin")
            #expect(view.selectedRange == selection)
        }
        #expect(directMediaCounts == [1, 1, 1, 1])
        #expect(clipboardFallbackCount == 0)
    }

    @Test func textItemProviderDoesNotTriggerImagePasteHandler() {
        let view = AgentComposerUITextView()
        view.text = "Hello world"
        view.selectedRange = NSRange(location: 5, length: 0)
        var pasteCount = 0
        var directMediaCount = 0
        view.onPasteImage = { pasteCount += 1 }
        view.onPasteMedia = { _ in directMediaCount += 1 }

        let textProvider = NSItemProvider(object: " extra" as NSString)
        #expect(view.canPaste([textProvider]))
        view.paste(itemProviders: [textProvider])
        #expect(pasteCount == 0)
        #expect(directMediaCount == 0)
    }
}
