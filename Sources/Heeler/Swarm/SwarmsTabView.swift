import SwiftUI

/// The Swarms tab: the swarm CLI's board in a terminal on the chosen Host. The board keeps
/// running while another tab is shown (`SwarmTabStore` owns it), a header names the Host and
/// offers the others, and a board that ended offers Restart, once.
struct SwarmsTabView: View {
    let console: ConsoleStore
    let terminal: TerminalSettings
    let isSelected: Bool
    @Environment(\.themeAppearance) private var themeAppearance
    @State private var keyboardControl = TerminalKeyboardControl()

    private var store: SwarmTabStore { console.swarmTab }

    var body: some View {
        VStack(spacing: 0) {
            header
            if let hostID = store.selectedHostID, let session = store.session(for: hostID) {
                SwarmBoardScreen(
                    session: session, terminal: terminal, themeAppearance: themeAppearance,
                    keyboardControl: keyboardControl)
                    .id(session.surfaceID)
            } else {
                Color.clear.overlay { ProgressView() }
            }
        }
        // The board starts the first time the tab is shown and runs from then on.
        .task(id: store.selectedHostID) {
            if let hostID = store.selectedHostID { store.startSession(for: hostID) }
        }
        .onChange(of: store.hosts) {
            if let hostID = store.selectedHostID { store.startSession(for: hostID) }
        }
        .onChange(of: isSelected, initial: true) { clearBellsWhileShown() }
        .onChange(of: store.unseenBells) { clearBellsWhileShown() }
    }

    private func clearBellsWhileShown() {
        guard isSelected else { return }
        for host in store.hosts { store.session(for: host.hostID)?.clearBells() }
    }

    private var header: some View {
        HStack(spacing: 8) {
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
                    Image(systemName: ConsoleTab.swarmsSymbol)
                }
            }
            .disabled(store.hosts.count < 2)
            .accessibilityIdentifier("swarms.host")
            Spacer(minLength: 0)
            if let hostID = store.selectedHostID, let session = store.session(for: hostID), session.hasEnded {
                Button("Restart", systemImage: "arrow.clockwise") { session.restart() }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("swarms.restart")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private var selectedName: String {
        store.hosts.first { $0.hostID == store.selectedHostID }?.name ?? ConsoleTab.swarms.title
    }
}

/// One board's terminal. Its own view so that a session's state is read where it is shown.
private struct SwarmBoardScreen: View {
    let session: SwarmTerminalStore
    let terminal: TerminalSettings
    let themeAppearance: ColorScheme
    let keyboardControl: TerminalKeyboardControl

    var body: some View {
        ZStack {
            screen
            if case .ended(let message) = session.status {
                notice(message)
            }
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
