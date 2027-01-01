import SwiftUI

/// Shared keyboard-bar, paste-review, status-overlay, and edge-key-column
/// chrome used by both `AgentTerminalView` and `ShellTerminalView`.
@MainActor
enum TerminalKeyboardChrome {
    static func prepareComposerKeyboardPresentation(
        current: AgentComposerKeyboardPresentation,
        next: AgentComposerKeyboardPresentation,
        inset: TerminalKeyboardInset
    ) {
        switch next {
        case .tools:
            inset.pauseHeightCapture()
        case .hidden:
            inset.resumeHeightCapture()
            inset.reconcileDismissedIfNeeded()
        case .system:
            inset.resumeHeightCapture()
            inset.expectSoftwareKeyboard()
        }
        if current == .tools, next != .tools {
            inset.skipKeyboardRideLeavingToolsDock()
        }
    }

    static func composerModeControl(
        selectDirect: @escaping () -> Void
    ) -> TerminalAgentSwitcherModeControl {
        .button(
            systemImage: AgentDirectInputPresentation.messageBoxSymbol,
            accessibilityLabel: AgentDirectInputPresentation.messageBoxLabel,
            accessibilityHint: AgentDirectInputPresentation.messageBoxHint,
            action: selectDirect)
    }
}

struct TerminalToolsKeyboardDock: View {
    let isShown: Bool
    let insertText: (String) -> Void
    let context: TerminalKeysContext
    let keyboardControl: TerminalKeyboardControl
    let inputMode: AgentInputMode
    let height: CGFloat
    let quickKeysEnabled: Bool
    let sendQuickKey: (AgentQuickKey) -> Void

    var body: some View {
        AgentToolsKeyboard(
            insertText: insertText,
            context: context,
            keyboardControl: keyboardControl,
            inputMode: inputMode,
            height: height,
            quickKeysEnabled: quickKeysEnabled,
            sendQuickKey: sendQuickKey)
        .customKeyboardForTabNavigation(isShown)
        .opacity(isShown ? 1 : 0)
        .disabled(!isShown)
        .allowsHitTesting(isShown)
        .accessibilityElement(children: isShown ? .contain : .ignore)
        .accessibilityHidden(!isShown)
    }
}

struct TerminalEdgeKeyColumn<DirectMenu: View>: View {
    let isDirectInput: Bool
    let percent: Int
    let keyboardControl: TerminalKeyboardControl
    let sendKey: (AgentQuickKey) -> Void
    let directPaste: (String) -> Void
    let directPasteImage: ((ClipboardImageSelection) -> Void)?
    let composerPaste: (String) -> Void
    var composerPasteImage: ((ClipboardImageSelection) -> Void)? = nil
    let isDirectToolsKeyboard: Bool
    let isComposerToolsKeyboard: Bool
    @ViewBuilder let directMenu: () -> DirectMenu

    var body: some View {
        if isDirectInput {
            AgentTerminalKeyStrip(
                surface: .directInput,
                percent: percent,
                keyboardControl: keyboardControl,
                sendKey: sendKey,
                paste: directPaste,
                pasteImage: directPasteImage,
                customKeyboard: isDirectToolsKeyboard,
                restoresInParent: true,
                placement: .rightEdge,
                more: directMenu)
        } else {
            AgentTerminalKeyStrip(
                surface: .agentComposer,
                percent: percent,
                keyboardControl: keyboardControl,
                sendKey: sendKey,
                paste: composerPaste,
                pasteImage: composerPasteImage,
                customKeyboard: isComposerToolsKeyboard,
                restoresInParent: true,
                placement: .rightEdge) { EmptyView() }
        }
    }
}

struct TerminalPasteReviewSheet: View {
    let review: TerminalInputController.PasteReview
    let canConfirm: Bool
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text("\(review.lineCount) lines, \(review.characterCount) characters")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                ScrollView {
                    Text(review.preview)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(12)
                .background(.quaternary, in: .rect(cornerRadius: 10))
            }
            .padding()
            .navigationTitle("Review Paste")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel, action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Paste", action: onConfirm)
                        .disabled(!canConfirm)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

extension View {
    func terminalPasteBlockedAlert(
        message: String?,
        clear: @escaping () -> Void
    ) -> some View {
        alert(
            "Paste Blocked",
            isPresented: Binding(
                get: { message != nil },
                set: { if !$0 { clear() } })
        ) {
            Button("OK", role: .cancel, action: clear)
        } message: {
            Text(message ?? "")
        }
    }
}

struct TerminalStatusDialogOverlay<ExtraEnded: View>: View {
    let presentation: TerminalStatusPresentation
    let hostName: String?
    let theme: TerminalThemeOption
    let appearance: ColorScheme
    let palette: TerminalThemePalette
    let finishedTitle: String
    let finishedMessage: String?
    let onReattach: () -> Void
    @ViewBuilder let extraEnded: () -> ExtraEnded

    init(
        presentation: TerminalStatusPresentation,
        hostName: String?,
        theme: TerminalThemeOption,
        appearance: ColorScheme,
        palette: TerminalThemePalette,
        finishedTitle: String? = nil,
        finishedMessage: String? = nil,
        onReattach: @escaping () -> Void,
        @ViewBuilder extraEnded: @escaping () -> ExtraEnded = { EmptyView() }
    ) {
        self.presentation = presentation
        self.hostName = hostName
        self.theme = theme
        self.appearance = appearance
        self.palette = palette
        self.finishedTitle = finishedTitle ?? presentation.title
        self.finishedMessage = finishedMessage ?? presentation.message
        self.onReattach = onReattach
        self.extraEnded = extraEnded
    }

    var body: some View {
        switch presentation.kind {
        case .connecting:
            HostLinkStatus(
                link: presentation.hostLink,
                hostName: hostName,
                title: presentation.title,
                detail: presentation.message,
                theme: theme,
                appearance: appearance,
                backdrop: true)
        case .ended:
            TerminalStatusDialog(
                systemImage: "cable.connector.slash",
                title: presentation.title,
                message: presentation.message,
                palette: palette,
                dimsBackground: presentation.dimsBackground
            ) {
                Button("Reattach", action: onReattach)
                    .buttonStyle(.terminalStatusPrimary)
                extraEnded()
            }
        case .finished:
            TerminalStatusDialog(
                systemImage: "stop.circle",
                title: finishedTitle,
                message: finishedMessage,
                palette: palette,
                dimsBackground: presentation.dimsBackground)
        }
    }
}
