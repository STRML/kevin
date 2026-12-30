import SwiftUI
import UIKit

/// Cohesive seam between Agent detail and Direct Input chrome. Groups the
/// live presentation gates from the interaction handlers so call sites pass
/// one typed model instead of a flat fourteen-argument surface.
@MainActor
struct AgentDirectInputChromeContext {
    struct Presentation {
        let textPercent: Int
        let status: AgentStatus
        let hostTelemetry: HostTelemetryPresentation?
        let changes: AgentDetailChanges?
        let chromeColorScheme: ColorScheme
        /// Ghostty first-responder / tools intent for the switcher toggle glyph.
        let isKeyboardUp: Bool
        let isToolsKeyboardPresented: Bool
        var bottomBar: AgentBottomControlBarModel? = nil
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
        var pasteImage: ((ClipboardImageSelection) -> Void)? = nil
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
    @AppStorage(TerminalKeyConfiguration.defaultsKey) private var keys = TerminalKeyConfiguration()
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
                    changes: presentation.changes, title: presentation.bottomBar?.title,
                    onOpenFiles: presentation.bottomBar?.onOpenFiles,
                    chromeColorScheme: presentation.chromeColorScheme)
            }
            AgentTerminalKeyStrip(
                surface: .directInput, percent: presentation.textPercent, keyboardControl: interactions.keyboardControl,
                sendKey: interactions.sendQuickKey,
                paste: interactions.paste, pasteImage: interactions.pasteImage,
                customKeyboard: presentation.isToolsKeyboardPresented,
                restoresInParent: true) { moreMenu }
                .modifier(AgentCompactStatusGesture(density: density, revealed: $revealsStatus))
            HStack(spacing: 0) {
                TerminalQuickRowButton(custom: presentation.isToolsKeyboardPresented)
                TerminalAgentSwitcherRow(
                    switcher: interactions.switcher, isKeyboardUp: presentation.isKeyboardUp,
                    toggleKeyboard: interactions.toggleKeyboard,
                    isToolsKeyboardPresented: presentation.isToolsKeyboardPresented,
                    switchKeyboard: interactions.switchKeyboard, modeControl: modeControl,
                    bottomBar: presentation.bottomBar,
                    minimumHeight: AgentDisplayDensity.controlHeight)
            }
        }
        .background(themeColors.background.ignoresSafeArea(edges: .bottom))
    }

    private var modeControl: TerminalAgentSwitcherModeControl {
        .button(
            systemImage: AgentDirectInputPresentation.typingIntoTerminalSymbol,
            accessibilityLabel: AgentDirectInputPresentation.typingIntoTerminalLabel,
            accessibilityHint: AgentDirectInputPresentation.typingIntoTerminalHint,
            action: interactions.showComposer)
    }

    private var moreMenu: some View {
        AgentDirectInputMoreMenu(
            actions: interactions.actions, restoreComposerThen: interactions.restoreComposerThen)
    }
}

/// The ellipsis of the Direct Input key row, wherever the keys sit.
struct AgentDirectInputMoreMenu: View {
    let actions: AgentComposerActions
    let restoreComposerThen: (@escaping () -> Void) -> Void

    var body: some View {
        Menu {
            AgentActionMenuContent(
                actions: actions,
                sections: AgentActionMenuPolicy.directInputMoreSections,
                restoreComposerThen: restoreComposerThen)
        } label: {
            Image(systemName: "ellipsis")
        }
        .menuOrder(.fixed)
        .accessibilityLabel("More")
        .accessibilityHint("Opens Agent actions")
        .agentCloseConfirmation(actions.closeConfirmation)
    }
}

/// The keyboard toggle stays at the leading edge of the bottom row. The other shortcuts scroll with
/// the finger, one for one, with no paging or snapping. At the right edge the same keys stand in one
/// column and scroll vertically in the same way.
struct AgentTerminalKeyStrip<More: View>: View {
    let surface: InputShortcutStripPresentation.Surface
    let percent: Int
    let keyboardControl: TerminalKeyboardControl
    let sendKey: (AgentQuickKey) -> Void
    let paste: (String) -> Void
    var pasteImage: ((ClipboardImageSelection) -> Void)? = nil
    var customKeyboard = false
    var restoresInParent = false
    var placement = QuickKeyPlacement.bottom
    /// Replaces the configured keys with a list the surface owns (the Swarms board's). `more`
    /// then sits pinned beside the hide button, where a configured row ends with Edit Keys.
    var fixedKeys: [InputShortcutStripItem]?
    @ViewBuilder let more: () -> More
    @AppStorage(TerminalKeyConfiguration.defaultsKey) private var keys = TerminalKeyConfiguration()
    @AppStorage(AgentDisplayDensity.key) private var density = AgentDisplayDensity.defaultValue
    @Environment(\.colorScheme) private var colorScheme
    @State private var editsKeys = false

    private var metrics: TerminalKeyMetrics { TerminalKeyMetrics(percent: percent) }

    /// A surface that owns its keys (the Swarms board) has no right-edge column, so its row stays at the bottom.
    private var showsRow: Bool {
        fixedKeys == nil ? keys.showsBottomRow(custom: customKeyboard) : keys.showsKeyRow(custom: customKeyboard)
    }

    private var shownItems: [InputShortcutStripItem] {
        fixedKeys ?? (InputShortcutStripPresentation(surface: surface, keys: keys).leadingItems)
    }

    var body: some View {
        Group {
            switch placement {
            case .bottom:
                VStack(spacing: 0) {
                    TerminalQuickRowSlot(shown: showsRow) { keyRow }
                    if !restoresInParent, !keys.showsKeyRow(custom: customKeyboard) {
                        TerminalQuickRowButton(custom: customKeyboard)
                    }
                }
            case .rightEdge:
                if keys.showsEdgeColumn(custom: customKeyboard) { keyColumn }
            }
        }
        .sheet(isPresented: $editsKeys) {
            NavigationStack {
                TerminalKeysSettingsView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { editsKeys = false }
                        }
                    }
            }
        }
        .onChange(of: keys) { previous, current in
            for case .modifier(let modifier) in previous.items
            where !current.showsKeyRow(custom: customKeyboard) || !current.items.contains(.modifier(modifier)) {
                keyboardControl.setModifierArmed(modifier, armed: false)
            }
        }
    }

    private var keyRow: some View {
        HStack(spacing: TerminalKeyMetrics.gap) {
            GeometryReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: TerminalKeyMetrics.gap) {
                        ForEach(shownItems, id: \.self) { @Sendable item in
                            MainActorContent { keyControl(item) }
                        }
                        if fixedKeys == nil {
                            Spacer(minLength: 0)
                            MainActorContent { keyControl(.edit) }
                        }
                    }
                    .frame(minWidth: proxy.size.width, alignment: .leading)
                    .frame(height: metrics.target)
                }
                .scrollIndicators(.hidden)
            }
            if fixedKeys != nil { keyControl(.more) }
        }
        .padding(.horizontal, density.horizontalInset)
        .frame(height: metrics.target)
        .background(Color(uiColor: .secondarySystemBackground))
        .simultaneousGesture(DragGesture(minimumDistance: 12).onEnded { value in
            keys.hideKeyRow(after: value.translation, custom: customKeyboard)
        })
    }

    private var keyColumn: some View {
        VStack(spacing: TerminalKeyMetrics.gap) {
            GeometryReader { proxy in
                ScrollView(.vertical) {
                    VStack(spacing: TerminalKeyMetrics.gap) {
                        ForEach(shownItems, id: \.self) { @Sendable item in
                            MainActorContent { keyControl(item) }
                        }
                        if fixedKeys == nil {
                            Spacer(minLength: 0)
                            MainActorContent { keyControl(.edit) }
                        }
                    }
                    .frame(minHeight: proxy.size.height, alignment: .top)
                    .frame(width: metrics.target)
                }
                .scrollIndicators(.hidden)
            }
            if fixedKeys != nil { keyControl(.more) }
        }
        .padding(.vertical, TerminalKeyMetrics.gap)
        .frame(width: metrics.target)
        .background(Color(uiColor: .secondarySystemBackground))
        .simultaneousGesture(DragGesture(minimumDistance: 22).onEnded { value in
            keys.hideKeyColumn(after: value.translation, custom: customKeyboard)
        })
    }

    func keyControl(_ item: InputShortcutStripItem) -> some View {
        let modifier: TerminalKeyModifiers = if case .modifier(let value) = item { value } else { [] }
        let armed = !modifier.isEmpty && keyboardControl.isModifierArmed(modifier)
        let locked = !modifier.isEmpty && keyboardControl.lockedModifiers.contains(modifier)
        return ZStack {
            face(armed: armed, locked: locked)
                .accessibilityHidden(true)
            control(item)
                .font(.system(size: metrics.symbol, weight: .medium))
                .foregroundStyle(armed ? Color.white : .primary)
                .buttonStyle(TerminalKeyHitStyle(side: metrics.target))
                .frame(width: metrics.target, height: metrics.target)
        }
        .frame(width: metrics.target, height: metrics.target)
    }

    func face(armed: Bool, locked: Bool) -> some View {
        RoundedRectangle(cornerRadius: metrics.radius)
            .fill(armed ? Color.accentColor : Color(uiColor: PinnedPasteControl.keyCapFill))
            .frame(width: metrics.face, height: metrics.face)
            .overlay(alignment: .bottom) {
                if locked {
                    Capsule().fill(.white).frame(width: metrics.face / 3, height: 2)
                        .padding(.bottom, 3)
                }
            }
    }

    @ViewBuilder private func control(_ item: InputShortcutStripItem) -> some View {
        switch item {
        case .modifier(let modifier):
            let locked = keyboardControl.lockedModifiers.contains(modifier)
            let lockTitle = locked ? String(localized: "Unlock modifier") : String(localized: "Lock modifier")
            Button { keyboardControl.toggleModifier(modifier) } label: { item.legend }
                .accessibilityLabel(item.name)
                .accessibilityValue(locked ? String(localized: "Locked") :
                    (keyboardControl.isModifierArmed(modifier) ? String(localized: "Armed") : ""))
                .contextMenu { Button(lockTitle) { keyboardControl.toggleModifierLock(modifier) } }
                .accessibilityAction(named: Text(lockTitle)) { keyboardControl.toggleModifierLock(modifier) }
        case .paste:
            PinnedPasteControl(
                backgroundColor: PinnedPasteControl.keyCapFill, keyMetrics: metrics,
                paste: paste, pasteImage: pasteImage)
                .id(colorScheme)
                .accessibilityHint(surface == .agentComposer
                    ? String(localized: "Pastes the clipboard into the draft")
                    : String(localized: "Pastes the clipboard into the Agent"))
        case .key(.backspace):
            TerminalBackspaceButton(usesSymbol: true, isToolbar: true, keySymbolSize: metrics.symbol) {
                send(.backspace)
            }
        case .key(let key):
            Button { send(key) } label: { item.legend }
                .accessibilityLabel(item.name)
                .accessibilityHint("Sends this key directly to the Agent")
        case .more:
            more()
        case .edit:
            Button { editsKeys = true } label: { item.legend }.accessibilityLabel(item.name)
        }
    }

    private func send(_ key: AgentQuickKey) {
        UIDevice.current.playInputClick()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        sendKey(key)
    }
}

private struct TerminalKeyHitStyle: ButtonStyle {
    let side: CGFloat
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .lineLimit(1)
            .frame(width: side, height: side)
            .contentShape(.rect)
            .opacity(configuration.isPressed ? 0.65 : 1)
    }
}


struct TerminalQuickRowSlot<Keys: View>: View {
    let shown: Bool
    @ViewBuilder let keys: () -> Keys
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        VStack(spacing: 0) {
            if shown { keys().transition(.opacity) }
        }
        .animation(reduceMotion ? nil : .spring(KeyboardRideMotion.spring), value: shown)
    }
}

/// The quick keys toggle: `squares.below.rectangle`, filled while the keys are shown. Both the
/// Composer and Direct Input keep it in the bottom bar so the row can always be shown or dismissed
/// cleanly; the Swarms board shows it while its own row is hidden.
struct TerminalQuickRowButton: View {
    static let symbolName = "squares.below.rectangle"

    let custom: Bool
    @AppStorage(TerminalKeyConfiguration.defaultsKey) private var keys = TerminalKeyConfiguration()

    private var isShown: Bool { keys.showsKeyRow(custom: custom) }

    var body: some View {
        Button {
            keys.setKeyRow(!isShown, custom: custom)
        } label: {
            Image(systemName: Self.symbolName)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(isShown ? Color.white : .primary)
                .frame(width: 36, height: 36)
                .background {
                    RoundedRectangle(cornerRadius: 8).fill(isShown ? Color.accentColor : .clear)
                }
                .frame(width: 44, height: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isShown ? String(localized: "Hide quick key row") : String(localized: "Show quick key row"))
        .accessibilityAddTraits(isShown ? .isSelected : [])
        .keyboardShortcut("k", modifiers: [.control, .shift, .command])
    }
}

/// Sends or drops the choice a tap is holding, then says what became of it: sending until the screen shows
/// the dialog closed or changed, and not delivered, with Retry, when the same dialog is still there. It
/// floats above the key row without taking layout space: a bar that shrank the terminal would resize the
/// program and redraw the menu it asks about.
struct TerminalClickConfirmationBar: View {
    let confirmation: TerminalClickConfirmation

    var body: some View {
        if let held = confirmation.held {
            bar {
                Button { confirmation.send() } label: {
                    Text("Send \u{201C}\(held.label)\u{201D}")
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("terminal.confirm.send")
            }
        } else if let attempt = confirmation.attempt {
            bar {
                if attempt.failed {
                    Button { confirmation.retry() } label: {
                        Group {
                            if attempt.failure == .unconfirmed {
                                Text("Not confirmed. Check the terminal, then retry \u{201C}\(attempt.held.label)\u{201D}")
                            } else {
                                Text("Not delivered. Retry \u{201C}\(attempt.held.label)\u{201D}")
                            }
                        }
                        .lineLimit(2)
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("terminal.confirm.retry")
                } else {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Sending \u{201C}\(attempt.held.label)\u{201D}")
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("terminal.confirm.sending")
                }
            }
        }
    }

    private func bar<Content: View>(@ViewBuilder _ primary: () -> Content) -> some View {
        HStack(spacing: 12) {
            primary()
            Button("Cancel", role: .cancel) { confirmation.cancel() }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("terminal.confirm.cancel")
        }
        .padding(8)
        .frame(maxWidth: .infinity)
        .background(.regularMaterial)
    }
}
