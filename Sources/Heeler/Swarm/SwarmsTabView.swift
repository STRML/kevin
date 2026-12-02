import SwiftUI

/// The Swarms tab: the chosen Host's rooms to pick from, and the room that was opened in the swarm
/// CLI's hive, cards or board in a terminal. The room keeps running while another tab is shown
/// (`SwarmTabStore` owns it), a header names the Host and offers the others, and a board that
/// ended offers Restart, once.
struct SwarmsTabView: View {
    let console: ConsoleStore
    let terminal: TerminalSettings
    let isSelected: Bool
    /// The Console's menu of every tab: the board has no tab bar of its own to return by.
    var tabMenu: AnyView? = nil
    /// An iPad's sidebar navigation has no tab bar to show.
    var hidesTabBar = false
    @Environment(\.themeAppearance) private var themeAppearance
    @Environment(\.movesConsoleTabsForTyping) private var movesConsoleTabsForTyping
    @State private var keyboardControl = TerminalKeyboardControl()
    @State private var keyboardInset = TerminalKeyboardInset()
    @State private var keyboardMode: TerminalKeyboardMode = .text

    private var store: SwarmTabStore { console.swarmTab }

    var body: some View {
        VStack(spacing: 0) {
            header
            if let hostID = store.selectedHostID, let source = store.openRoom(for: hostID) {
                SwarmRoomBar(
                    source: source, mode: store.mode, nativeHive: nativeHive(for: hostID),
                    back: { store.closeRoom(on: hostID) },
                    setMode: { store.setMode($0, on: hostID) },
                    setNativeHive: { store.setPrefersNativeHive($0, on: hostID) })
                if store.showsNativeHive(for: hostID), case .live(let room) = source,
                    let client = store.roomsClient(for: hostID)
                {
                    SwarmNativeHiveView(
                        room: room, client: client,
                        showTerminalHive: { store.setPrefersNativeHive(false, on: hostID) })
                        .id(room)
                } else if let session = store.session(for: hostID) {
                    SwarmBoardScreen(
                        session: session, terminal: terminal, themeAppearance: themeAppearance,
                        keyboardControl: keyboardControl, keyboardInset: keyboardInset, keyboardMode: keyboardMode)
                        .id(session.surfaceID)
                } else {
                    Color.clear.overlay { ProgressView() }
                }
            } else if let hostID = store.selectedHostID, let picker = store.picker(for: hostID) {
                SwarmRoomPickerView(store: picker) { store.open($0, on: hostID) }
                    .id(hostID)
            } else {
                Color.clear.overlay { ProgressView() }
            }
        }
        .toolbarVisibility(movesConsoleTabsForTyping || hidesTabBar ? .hidden : .automatic, for: .tabBar)
        // An open room's board runs from then on, and starts again on a Host's new connection.
        .task(id: store.selectedHostID) {
            if let hostID = store.selectedHostID { store.resumeSession(for: hostID) }
        }
        .onChange(of: store.hosts) {
            if let hostID = store.selectedHostID { store.resumeSession(for: hostID) }
        }
        .onChange(of: isSelected, initial: true) { clearBellsWhileShown() }
        .onChange(of: store.unseenBells) { clearBellsWhileShown() }
    }

    /// Whether the room is shown as the app's own hive (true), the CLI's (false), or neither.
    private func nativeHive(for hostID: UUID) -> Bool? {
        guard store.mode == .hive, case .live? = store.openRoom(for: hostID) else { return nil }
        return store.prefersNativeHive
    }

    private func clearBellsWhileShown() {
        guard isSelected else { return }
        store.clearAllBells()
    }

    private var header: some View {
        HStack(spacing: 8) {
            if let tabMenu { tabMenu }
            Menu {
                ForEach(store.hosts, id: \.hostID) { host in
                    Button {
                        store.select(host.hostID)
                    } label: {
                        if host.hostID == store.selectedHostID {
                            Label(host.name, systemImage: "checkmark")
                        } else {
                            Text(verbatim: host.name)
                        }
                    }
                }
            } label: {
                Label {
                    Text(verbatim: selectedName)
                } icon: {
                    Image(systemName: "person.3")
                }
            }
            .disabled(store.hosts.count < 2)
            .accessibilityIdentifier("swarms.host")
            Spacer(minLength: 0)
            keyboardMenu
            if let hostID = store.selectedHostID, let session = store.session(for: hostID), session.hasEnded {
                Button("Restart", systemImage: "arrow.clockwise") { session.restart() }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("swarms.restart")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    /// The soft keyboard, or the Keys dock with the keys a board needs and a phone keyboard has not
    /// (Esc, Tab, arrows, Ctrl). A hardware keyboard needs neither.
    private var keyboardMenu: some View {
        Menu {
            Button("Keyboard", systemImage: "keyboard") {
                setKeyboardMode(.text)
                keyboardControl.requestKeyboard()
            }
            Button("Keys", systemImage: "command") { setKeyboardMode(.controls) }
            Button("Hide Keyboard", systemImage: "keyboard.chevron.compact.down") { hideKeyboard() }
        } label: {
            Image(systemName: keyboardMode == .controls ? "command" : "keyboard")
        }
        .accessibilityLabel("Keyboard")
        .accessibilityIdentifier("swarms.keyboard")
    }

    /// As the shell terminal switches modes: the dock takes over the keyboard's footprint, and
    /// returning to Text hands the system keyboard back in place.
    private func setKeyboardMode(_ mode: TerminalKeyboardMode) {
        guard mode != keyboardMode else { return }
        if keyboardMode == .controls { keyboardInset.skipKeyboardRideLeavingToolsDock() }
        ShellTerminalView.prepareKeyboardMode(mode, inset: keyboardInset)
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { keyboardMode = mode }
        keyboardControl.setKeyboardMode(mode)
        guard TerminalKeyboardMode.controlsReleaseFirstResponder else { return }
        switch mode {
        case .controls:
            keyboardControl.dismissKeyboard()
        case .text:
            if !keyboardControl.isFirstResponder { keyboardControl.requestKeyboard() }
        }
    }

    private func hideKeyboard() {
        if keyboardMode == .controls {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { keyboardMode = .text }
            keyboardInset.resumeHeightCapture()
            keyboardControl.setKeyboardMode(.text)
        }
        keyboardControl.dismissKeyboard()
    }

    private var selectedName: String {
        store.hosts.first { $0.hostID == store.selectedHostID }?.name ?? String(localized: "Swarms")
    }
}

/// One board's terminal. Its own view so that a session's state is read where it is shown.
private struct SwarmBoardScreen: View {
    let session: SwarmTerminalStore
    let terminal: TerminalSettings
    let themeAppearance: ColorScheme
    let keyboardControl: TerminalKeyboardControl
    let keyboardInset: TerminalKeyboardInset
    let keyboardMode: TerminalKeyboardMode
    @AppStorage(TerminalKeyConfiguration.defaultsKey) private var keySettings = TerminalKeyConfiguration()

    private var presentation: AgentComposerKeyboardPresentation {
        ShellTerminalView.keyboardPresentation(
            mode: keyboardMode, insetHeight: keyboardInset.height, keyboardIsUp: keyboardControl.isKeyboardUp)
    }

    private var layout: AgentComposerKeyboardLayout {
        ShellTerminalView.keyboardLayout(
            inset: keyboardInset, presentation: presentation, height: keySettings.keyboardHeight)
    }

    var body: some View {
        ZStack {
            screen
            if case .ended(let message) = session.status {
                notice(message)
            }
        }
        .padding(.bottom, layout.contentInset)
        // The dock sits at the system keyboard's last complete height, as the shell terminal's does.
        .overlay(alignment: .bottom) {
            if presentation != .hidden {
                ShellTerminalKeysDock(settings: terminal, height: layout.availableToolsHeight, control: keyboardControl)
                    .opacity(keyboardMode == .controls ? 1 : 0)
                    .disabled(keyboardMode != .controls)
                    .allowsHitTesting(keyboardMode == .controls)
                    .accessibilityHidden(keyboardMode != .controls)
                    .customKeyboardForTabNavigation(keyboardMode == .controls)
            }
        }
        // `TerminalKeyboardInset` owns keyboard avoidance; UIKit's would resize the terminal twice.
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .background {
            WindowReader(
                onWindow: { window in keyboardInset.attach(to: window) },
                onView: { window, view in keyboardInset.attach(to: window, contentAnchor: view) },
                onLayout: keyboardInset.contentEdgeDidChange)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private var screen: TerminalScreenView {
        var screen = TerminalScreenView(feed: session.feed)
        screen.inputController = session.input
        screen.onSizeChanged = { cols, rows in session.viewDidResize(cols: cols, rows: rows) }
        screen.onSend = { session.send($0) }
        screen.onScroll = { sequence, rows in session.input.scroll(sequence, rows: rows) }
        screen.onScrollDragBegan = { session.input.beginScrollDrag() }
        screen.onPaste = { text, bracketed in _ = session.input.requestPaste(text, bracketedPaste: bracketed) }
        screen.keyboardControl = keyboardControl
        screen.retention = session.retention
        screen.isLocalInputEnabled = true
        screen.isRemoteScrollEnabled = session.status == .live
        screen.theme = terminal.themes.terminalTheme(for: themeAppearance)
        screen.displayColors = terminal.themes.colors(for: themeAppearance)
        screen.fontSize = terminal.zoom.fontSize
        screen.fontFamily = terminal.fonts.familyName
        screen.onFontSizeChanged = { terminal.zoom.setFontSize($0) }
        return screen
    }

    private func notice(_ message: String) -> some View {
        VStack(spacing: 8) {
            Text(verbatim: message)
                .font(.callout)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(maxWidth: .infinity)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .padding(24)
        .frame(maxHeight: .infinity, alignment: .top)
        .accessibilityIdentifier("swarms.ended")
    }
}
