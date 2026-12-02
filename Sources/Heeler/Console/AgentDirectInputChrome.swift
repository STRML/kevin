import SwiftUI
import UIKit

/// Cohesive seam between Agent detail and Direct Input chrome. Groups the
/// live presentation gates from the interaction handlers so call sites pass
/// one typed model instead of a flat fourteen-argument surface.
@MainActor
struct AgentDirectInputChromeContext {
    struct Presentation {
        let status: AgentStatus
        let hostTelemetry: HostTelemetryPresentation?
        let changes: AgentDetailChanges?
        let chromeColorScheme: ColorScheme
        /// Ghostty first-responder / tools intent for the switcher toggle glyph.
        let isKeyboardUp: Bool
        let isToolsKeyboardPresented: Bool
    }

    struct Interactions {
        /// Switcher `onSelect` is `AgentTerminalView.switchToAgent`, the sole
        /// production owner of Direct Input keyboard-claim arming.
        let switcher: TerminalAgentSwitcher
        let actions: AgentComposerActions
        let toggleKeyboard: () -> Void
        let switchKeyboard: (() -> Void)?
        let keyboardControl: TerminalKeyboardControl
        let sendQuickKey: (AgentQuickKey) -> Void
        let paste: (String) -> Void
        let showComposer: () -> Void
        /// Routes More / Add actions that own the draft: restore Composer first.
        let restoreComposerThen: (@escaping () -> Void) -> Void
    }

    let presentation: Presentation
    let interactions: Interactions
}

/// Compact Agent-detail chrome for Direct Input: status, a persistent shortcut
/// row, and the Agent switcher.
/// Bottom-up order: system keyboard, switcher, shortcut row, status. The
/// shortcut row sits immediately above the persistent Agent strip. App content
/// rather than a keyboard accessory, so UIKit's candidate-row teardown cannot
/// tear it down or leave a hollow gap.
struct AgentDirectInputChrome: View {
    let context: AgentDirectInputChromeContext
    @AppStorage(AgentDisplayDensity.key) private var density = AgentDisplayDensity.defaultValue
    @Environment(\.themeColors) private var themeColors
    @State private var revealsStatus = false

    private var presentation: AgentDirectInputChromeContext.Presentation {
        context.presentation
    }

    private var interactions: AgentDirectInputChromeContext.Interactions {
        context.interactions
    }

    var body: some View {
        VStack(spacing: 0) {
            if density.showsStatus(typing: presentation.isKeyboardUp, revealed: revealsStatus) {
                AgentDetailStatusChrome(
                    status: presentation.status, hostTelemetry: presentation.hostTelemetry,
                    changes: presentation.changes, chromeColorScheme: presentation.chromeColorScheme)
            }
            AgentTerminalKeyStrip(
                surface: .directInput, keyboardControl: interactions.keyboardControl,
                toggleKeyboard: interactions.toggleKeyboard, sendKey: interactions.sendQuickKey,
                paste: interactions.paste) { moreMenu }
                .modifier(AgentCompactStatusGesture(density: density, revealed: $revealsStatus))
            TerminalAgentSwitcherRow(
                switcher: interactions.switcher, isKeyboardUp: presentation.isKeyboardUp,
                toggleKeyboard: interactions.toggleKeyboard,
                isToolsKeyboardPresented: presentation.isToolsKeyboardPresented,
                switchKeyboard: interactions.switchKeyboard, modeControl: modeControl,
                minimumHeight: AgentDisplayDensity.controlHeight)
        }
        .background(themeColors.background.ignoresSafeArea(edges: .bottom))
    }

    private var modeControl: TerminalAgentSwitcherModeControl {
        .button(
            systemImage: "square.and.pencil",
            accessibilityLabel: AgentDirectInputPresentation.showComposerAccessibilityLabel,
            accessibilityHint: AgentDirectInputPresentation.showComposerAccessibilityHint,
            action: interactions.showComposer)
    }

    private var moreMenu: some View {
        Menu {
            AgentActionMenuContent(
                actions: interactions.actions,
                sections: AgentActionMenuPolicy.directInputMoreSections,
                restoreComposerThen: interactions.restoreComposerThen)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .semibold))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(.rect)
        .buttonStyle(AgentTerminalKeyButtonStyle())
        .accessibilityLabel("More")
        .accessibilityHint("Opens Agent actions")
        .agentCloseConfirmation(interactions.actions.closeConfirmation)
    }
}

/// Both Agent terminal input modes use the same keys and one-shot modifiers.
struct AgentTerminalKeyStrip<More: View>: View {
    let surface: InputShortcutStripPresentation.Surface
    let keyboardControl: TerminalKeyboardControl
    let toggleKeyboard: () -> Void
    let sendKey: (AgentQuickKey) -> Void
    let paste: (String) -> Void
    @ViewBuilder let more: () -> More
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        InputShortcutStripRow(
            strip: InputShortcutStripPresentation(surface: surface),
            keyAccessibilityHint: String(localized: "Sends this key directly to the Agent"), sendKey: sendKey
        ) { item in
            switch item {
            case .keyboard:
                Button(action: toggleKeyboard) { Image(systemName: "keyboard") }
                    .buttonStyle(AgentTerminalKeyButtonStyle())
                    .accessibilityLabel("Toggle Keyboard")
            case .modifier(let modifier):
                let armed = keyboardControl.isModifierArmed(modifier)
                Button { keyboardControl.toggleModifier(modifier) } label: { Text(modifier.legend) }
                    .buttonStyle(AgentTerminalKeyButtonStyle(armed: armed))
                    .accessibilityLabel(modifier.spokenName)
                    .accessibilityAddTraits(armed ? .isSelected : [])
                    .accessibilityHint("Applies to the next terminal key")
            case .paste:
                PinnedPasteControl(backgroundColor: PinnedPasteControl.keyCapFill, paste: paste)
                    .id(colorScheme)
                    .frame(width: 44, height: 44)
                    .accessibilityHint(surface == .agentComposer
                        ? String(localized: "Pastes the clipboard into the draft")
                        : String(localized: "Pastes the clipboard into the Agent"))
            case .more:
                more()
            case .key:
                EmptyView()
            }
        }
    }
}

struct AgentTerminalKeyButtonStyle: ButtonStyle {
    var armed = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.caption.weight(.semibold))
            .foregroundStyle(armed ? Color.white : .primary)
            .frame(minWidth: 32, minHeight: 32)
            .background(armed ? Color.accentColor : Color(uiColor: .secondarySystemFill), in: Capsule())
            .frame(width: 44, height: 44)
            .contentShape(.rect)
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

private extension TerminalKeyModifiers {
    var legend: String {
        switch self {
        case .control: "⌃"
        case .option: "⌥"
        case .command: "⌘"
        default: "⇧"
        }
    }

    var spokenName: String {
        switch self {
        case .control: String(localized: "Control")
        case .option: String(localized: "Option")
        case .command: String(localized: "Command")
        default: String(localized: "Shift")
        }
    }
}

/// Sends or drops the choice a tap is holding. It floats above the key row
/// without taking layout space: a bar that shrank the terminal would resize the
/// program and redraw the menu it asks about.
struct TerminalClickConfirmationBar: View {
    let confirmation: TerminalClickConfirmation

    var body: some View {
        if let held = confirmation.held {
            HStack(spacing: 12) {
                Button { confirmation.send() } label: {
                    Text("Send \u{201C}\(held.label)\u{201D}")
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("terminal.confirm.send")
                Button("Cancel", role: .cancel) { confirmation.cancel() }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("terminal.confirm.cancel")
            }
            .padding(8)
            .frame(maxWidth: .infinity)
            .background(.regularMaterial)
        }
    }
}
