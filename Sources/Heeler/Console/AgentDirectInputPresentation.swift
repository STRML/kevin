import CoreGraphics
import Foundation
import Observation

/// Focused Direct Input chrome policy: software-keyboard coverage, keyboard
/// layout, and the Hide/Show accessibility copy the switcher control speaks.
/// Separates Ghostty first-responder intent from the software keyboard
/// footprint so a hardware keyboard cannot leave a stale gap.
///
/// ``layout`` is the single production seam for the Agent detail bottom inset
/// and tools dock height — `AgentTerminalView` consumes it directly.
struct AgentDirectInputPresentation: Equatable, Sendable {
    var keyboardPresentation: AgentComposerKeyboardPresentation
    /// Production bottom inset / tools height. Do not rebuild this beside the view.
    var layout: AgentComposerKeyboardLayout

    /// Software keyboard coverage, with an explicit Tools→iOS pre-show hold so
    /// the 60 ms inset coalesce cannot drop the terminal through `.hidden`.
    /// `expectsSystemKeyboard` is only valid until measured height becomes
    /// positive; after that, height alone drives `.system`. First responder
    /// alone never counts — that is hardware-keyboard territory.
    static func keyboardPresentation(
        usesToolsKeyboard: Bool,
        softwareKeyboardHeight: CGFloat,
        expectsSystemKeyboard: Bool
    ) -> AgentComposerKeyboardPresentation {
        if usesToolsKeyboard { return .tools }
        if softwareKeyboardHeight > 0 || expectsSystemKeyboard { return .system }
        return .hidden
    }

    static func resolve(
        usesToolsKeyboard: Bool,
        expectsSystemKeyboard: Bool,
        currentHeight: CGFloat,
        lastPresentedHeight: CGFloat,
        keyboardHeight: CustomKeyboardHeight = .standard, windowHeight: CGFloat? = nil
    ) -> AgentDirectInputPresentation {
        let presentation = keyboardPresentation(
            usesToolsKeyboard: usesToolsKeyboard,
            softwareKeyboardHeight: currentHeight,
            expectsSystemKeyboard: expectsSystemKeyboard)
        let layout = AgentComposerKeyboardLayout(
            currentHeight: currentHeight,
            lastPresentedHeight: lastPresentedHeight,
            presentation: presentation, keyboardHeight: keyboardHeight, windowHeight: windowHeight)
        return AgentDirectInputPresentation(
            keyboardPresentation: presentation,
            layout: layout)
    }

    /// The input-mode toggle shows the state the terminal is in: the cursor while typing goes straight to
    /// the terminal, the textbox while the message box is up. A tap switches to the other.
    static let typingIntoTerminalSymbol = "text.cursor"
    static let typingIntoTerminalLabel = String(localized: "Type into terminal")
    static let typingIntoTerminalHint = String(localized: "Opens the message box. The draft is unchanged.")
    static let messageBoxSymbol = "character.textbox"
    static let messageBoxLabel = String(localized: "Message box")
    static let messageBoxHint = String(localized: "Types straight into the terminal with the iOS keyboard.")

    /// Single production predicate for arming Direct Input keyboard handoff
    /// across terminal replacement/reactivation and Agent-switch paths. Intent,
    /// Ghostty first responder, tools keyboard, or measured software height.
    static func shouldClaimKeyboard(
        wantsKeyboard: Bool,
        isKeyboardUp: Bool,
        usesToolsKeyboard: Bool,
        softwareKeyboardHeight: CGFloat
    ) -> Bool {
        wantsKeyboard || isKeyboardUp || usesToolsKeyboard || softwareKeyboardHeight > 0
    }
}

/// Survives same-screen terminal pipeline replacement so Direct Input can
/// reclaim a keyboard that was up without raising one that was down. Distinct
/// from ``TerminalKeyboardHandoff``, which carries intent across Agent switches
/// that tear the whole view down.
@MainActor
@Observable
final class DirectInputKeyboardIntent {
    private(set) var wantsKeyboard = false

    func setWantsKeyboard(_ wantsKeyboard: Bool) {
        self.wantsKeyboard = wantsKeyboard
    }
}
