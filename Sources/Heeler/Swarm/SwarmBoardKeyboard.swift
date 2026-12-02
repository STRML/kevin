import Observation
import SwiftUI

/// The Swarms tab's keyboard: the system keyboard or the full Keys dock, the one-line row's keys,
/// and the terminal they write to. Its modes switch as the shell terminal's do: the dock takes over
/// the keyboard's footprint, and returning to Text hands the system keyboard back in place.
@MainActor
@Observable
final class SwarmBoardKeyboard {
    let control = TerminalKeyboardControl()
    let inset: TerminalKeyboardInset
    private(set) var mode: TerminalKeyboardMode = .text

    init(inset: TerminalKeyboardInset = TerminalKeyboardInset()) {
        self.inset = inset
    }

    var isExpanded: Bool { mode == .controls }

    func setMode(_ mode: TerminalKeyboardMode) {
        guard mode != self.mode else { return }
        if self.mode == .controls { inset.skipKeyboardRideLeavingToolsDock() }
        ShellTerminalView.prepareKeyboardMode(mode, inset: inset)
        withoutAnimation { self.mode = mode }
        control.setKeyboardMode(mode)
        guard TerminalKeyboardMode.controlsReleaseFirstResponder else { return }
        switch mode {
        case .controls:
            control.dismissKeyboard()
        case .text:
            if !control.isFirstResponder { control.requestKeyboard() }
        }
    }

    /// The row's expansion button: the full keyboard, or back to the system one.
    func toggleExpansion() { setMode(isExpanded ? .text : .controls) }

    /// The row's keyboard key.
    func toggleKeyboard() {
        if isExpanded {
            setMode(.text)
        } else {
            control.toggleKeyboard()
        }
    }

    func showSystemKeyboard() {
        setMode(.text)
        control.requestKeyboard()
    }

    func hide() {
        if isExpanded {
            withoutAnimation { mode = .text }
            inset.resumeHeightCapture()
            control.setKeyboardMode(.text)
        }
        control.dismissKeyboard()
    }

    /// The row's keys go through the terminal's local-input gate, as the shell terminal's do.
    func send(_ key: AgentQuickKey) { control.sendTerminalKey(key) }

    private func withoutAnimation(_ change: () -> Void) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction, change)
    }
}
