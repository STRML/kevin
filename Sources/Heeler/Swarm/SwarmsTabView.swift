import SwiftUI

/// The Swarms tab: the chosen Host's rooms to pick from, and the room that was opened in the swarm
/// CLI's hive, cards or board in a terminal. The room keeps running while another tab is shown
/// (`SwarmTabStore` owns it), a header names the Host and offers the others, and a board that
/// ended offers Restart, once.
struct SwarmsTabView<TabMenu: View>: View {
    let console: ConsoleStore
    let terminal: TerminalSettings
    let isSelected: Bool
    /// An iPad's sidebar navigation has no tab bar to show.
    var hidesTabBar = false
    /// Closes Swarms when presented as a sheet from the Agents list toolbar.
    var onDone: (@MainActor () -> Void)? = nil
    private let showsTabMenu: Bool
    /// The Console's menu of every tab: the board has no tab bar of its own to return by.
    @ViewBuilder private let tabMenu: () -> TabMenu
    @Environment(\.themeAppearance) private var themeAppearance
    @Environment(\.movesConsoleTabsForTyping) private var movesConsoleTabsForTyping
    @State private var keyboard = SwarmBoardKeyboard()
    @State private var boardNavigationPath: [SwarmPostID] = []
    @State private var detailBoardModel = SwarmBoardListModel()

    init(
        console: ConsoleStore,
        terminal: TerminalSettings,
        isSelected: Bool,
        hidesTabBar: Bool = false,
        onDone: (@MainActor () -> Void)? = nil,
        @ViewBuilder tabMenu: @escaping () -> TabMenu
    ) {
        self.init(
            console: console,
            terminal: terminal,
            isSelected: isSelected,
            hidesTabBar: hidesTabBar,
            onDone: onDone,
            showsTabMenu: true,
            tabMenu: tabMenu)
    }

    private init(
        console: ConsoleStore,
        terminal: TerminalSettings,
        isSelected: Bool,
        hidesTabBar: Bool,
        onDone: (@MainActor () -> Void)?,
        showsTabMenu: Bool,
        @ViewBuilder tabMenu: @escaping () -> TabMenu
    ) {
        self.console = console
        self.terminal = terminal
        self.isSelected = isSelected
        self.hidesTabBar = hidesTabBar
        self.onDone = onDone
        self.showsTabMenu = showsTabMenu
        self.tabMenu = tabMenu
    }

    private var store: SwarmTabStore { console.swarmTab }

    var body: some View {
        VStack(spacing: 0) {
            if let hostID = store.selectedHostID, let source = store.openRoom(for: hostID) {
                NavigationStack(path: $boardNavigationPath) {
                    VStack(spacing: 0) {
                        SwarmRoomBar(
                            source: source, mode: store.effectiveMode(for: hostID), nativeHive: nativeHive(for: hostID),
                            back: {
                                boardNavigationPath.removeAll()
                                if store.isTerminalBoardOpenedFromBoard(for: hostID) {
                                    store.closeTerminalBoard(on: hostID)
                                } else {
                                    store.closeRoom(on: hostID)
                                }
                            },
                            setMode: {
                                boardNavigationPath.removeAll()
                                store.setMode($0, on: hostID)
                            },
                            setNativeHive: { store.setPrefersNativeHive($0, on: hostID) },
                            openTerminal: store.canOpenTerminalBoard(for: hostID)
                                ? {
                                    boardNavigationPath.removeAll()
                                    store.openTerminalBoardFromAnyMode(on: hostID)
                                } : nil,
                            hasHostChoice: store.hosts.count > 1,
                            menuItems: { hostMenu })
                        // Only a room that runs in a terminal has a keyboard to control, and a board that ended offers Restart.
                        if let session = store.session(for: hostID) { terminalControls(session) }
                        if store.showsNativeHive(for: hostID), case .live(let room) = source,
                            let hive = store.hiveStore(for: hostID, room: room)
                        {
                            // One store for each Host and room, so a room of the same name on another Host
                            // starts with its own members and an unselected sheet.
                            SwarmNativeHiveView(
                                store: hive,
                                showTerminalHive: { store.setPrefersNativeHive(false, on: hostID) },
                                showTerminalBoard: { store.openTerminalBoardFromAnyMode(on: hostID) },
                                isActive: isSelected)
                                .id(ObjectIdentifier(hive))
                        } else if store.showsNativeCards(for: hostID), case .live(let room) = source,
                            let hive = store.hiveStore(for: hostID, room: room)
                        {
                            SwarmNativeCardsView(
                                store: hive,
                                showTerminalBoard: { store.openTerminalBoardFromAnyMode(on: hostID) },
                                isActive: isSelected)
                                .id(ObjectIdentifier(hive))
                        } else if store.showsNativeBoard(for: hostID),
                            let hive = store.hiveStore(for: hostID, source: source)
                        {
                            SwarmNativeBoardView(
                                store: hive,
                                isActive: isSelected,
                                onOpenPost: { postID in
                                    boardNavigationPath.append(postID)
                                },
                                onOpenTerminal: {
                                    store.openTerminalBoardFromAnyMode(on: hostID)
                                })
                                .id(ObjectIdentifier(hive))
                        } else if let session = store.session(for: hostID) {
                            SwarmBoardScreen(
                                session: session, terminal: terminal, themeAppearance: themeAppearance, keyboard: keyboard)
                                .id(session.surfaceID)
                        } else {
                            Color.clear.overlay { ProgressView() }
                        }
                    }
                    .background(Color(uiColor: .systemGroupedBackground))
                    .toolbar(.hidden, for: .navigationBar)
                    .navigationDestination(for: SwarmPostID.self) { postID in
                        if let hive = store.hiveStore(for: hostID, source: source) {
                            let scopeID: String = {
                                switch source {
                                case .live(let room): "live:\(room)"
                                case .archived(let id): "archived:\(id)"
                                }
                            }()
                            SwarmPostDetailReader(
                                scopeID: scopeID,
                                posts: hive.board.posts,
                                allKnownIDs: hive.board.knownIDs,
                                boardModel: detailBoardModel,
                                initialID: postID,
                                defaultChannel: nil,
                                accessibilityPrefix: "swarms.board.post.detail")
                        }
                    }
                }
            } else if !store.visibleHosts.isEmpty {
                NavigationStack {
                    SwarmMultiHostRoomPickerView(hosts: store.visibleHosts, store: store) { hostID, source in
                        store.select(hostID)
                        store.open(source, on: hostID)
                    }
                    .navigationTitle("Swarms")
                    .toolbar {
                        if let onDone {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Done", action: onDone)
                            }
                        } else if showsTabMenu {
                            ToolbarItem(placement: .topBarLeading) { tabMenu() }
                        }
                        ToolbarItemGroup(placement: .topBarTrailing) {
                            Button {
                                store.showsArchived.toggle()
                            } label: {
                                Image(systemName: store.showsArchived ? "archivebox.fill" : "archivebox")
                            }
                            .accessibilityLabel(store.showsArchived ? "Hide archived rooms" : "Show archived rooms")
                            .accessibilityIdentifier("swarms.picker.archivedToggle")

                            if store.hosts.count > 1 {
                                Menu {
                                    hostFilterChoices
                                } label: {
                                    Label(filterLabel, systemImage: "desktopcomputer")
                                }
                                .accessibilityIdentifier("swarms.host")
                            }
                        }
                    }
                }
            } else {
                NavigationStack {
                    Color.clear.overlay { ProgressView() }
                        .navigationTitle("Swarms")
                        .toolbar {
                            if let onDone {
                                ToolbarItem(placement: .cancellationAction) {
                                    Button("Done", action: onDone)
                                }
                            } else if showsTabMenu {
                                ToolbarItem(placement: .topBarLeading) { tabMenu() }
                            }
                            ToolbarItem(placement: .topBarTrailing) {
                                Menu {
                                    hostChoices
                                } label: {
                                    Label(selectedName, systemImage: "desktopcomputer")
                                }
                                .disabled(store.hosts.count < 2)
                                .accessibilityIdentifier("swarms.host")
                            }
                        }
                }
            }
        }
        // The board's `TerminalKeyboardInset` owns keyboard avoidance, as on every other terminal. On the Duo outer
        // screen in landscape (466 pt tall) the keyboard shifted this tab 20 pt up, and Back sat at the screen's edge.
        .ignoresSafeArea(.keyboard, edges: .bottom)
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

    /// The Host choice inside an open room's ··· menu.
    private var hostMenu: some View {
        Menu {
            hostChoices
        } label: {
            Label(selectedName, systemImage: "person.3")
        }
        .accessibilityIdentifier("swarms.host")
    }

    @ViewBuilder
    private var hostFilterChoices: some View {
        Button {
            store.selectHostFilter(nil)
        } label: {
            if store.activeHostFilter == nil {
                Label("All Machines", systemImage: "checkmark")
            } else {
                Text("All Machines")
            }
        }
        Divider()
        ForEach(store.hosts, id: \.hostID) { host in
            Button {
                store.selectHostFilter(host.hostID)
            } label: {
                if host.hostID == store.activeHostFilter {
                    Label(host.name, systemImage: "checkmark")
                } else {
                    Text(verbatim: host.name)
                }
            }
        }
    }

    @ViewBuilder
    private var hostChoices: some View {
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
    }

    private func terminalControls(_ session: SwarmTerminalStore) -> some View {
        HStack(spacing: 8) {
            keyboardMenu
            Spacer(minLength: 0)
            if session.hasEnded {
                Button("Restart", systemImage: "arrow.clockwise") { session.restart() }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("swarms.restart")
            }
        }
        .padding(.horizontal, 16)
    }

    /// The soft keyboard, or the Keys dock with the keys a board needs and a phone keyboard has not
    /// (Esc, Tab, arrows, Ctrl). A hardware keyboard needs neither.
    private var keyboardMenu: some View {
        Menu {
            Button("Keyboard", systemImage: "keyboard") { keyboard.showSystemKeyboard() }
            Button("Keys", systemImage: TerminalQuickRowButton.symbolName) { keyboard.setMode(.controls) }
            Button("Hide Keyboard", systemImage: "keyboard.chevron.compact.down") { keyboard.hide() }
        } label: {
            Image(systemName: keyboard.isExpanded ? TerminalQuickRowButton.symbolName : "keyboard")
        }
        .accessibilityLabel("Keyboard")
        .accessibilityIdentifier("swarms.keyboard")
    }

    private var selectedName: String {
        store.hosts.first { $0.hostID == store.selectedHostID }?.name ?? String(localized: "Swarms")
    }

    private var filterLabel: String {
        if let filter = store.activeHostFilter,
           let host = store.hosts.first(where: { $0.hostID == filter })
        {
            return host.name
        }
        return String(localized: "All Machines")
    }
}

extension SwarmsTabView where TabMenu == EmptyView {
    init(
        console: ConsoleStore,
        terminal: TerminalSettings,
        isSelected: Bool,
        hidesTabBar: Bool = false,
        onDone: (@MainActor () -> Void)? = nil
    ) {
        self.init(
            console: console,
            terminal: terminal,
            isSelected: isSelected,
            hidesTabBar: hidesTabBar,
            onDone: onDone,
            showsTabMenu: false
        ) { EmptyView() }
    }
}

/// One board's terminal. Its own view so that a session's state is read where it is shown.
struct SwarmBoardScreen: View {
    let session: SwarmTerminalStore
    let terminal: TerminalSettings
    let themeAppearance: ColorScheme
    let keyboard: SwarmBoardKeyboard
    @AppStorage(TerminalKeyConfiguration.defaultsKey) private var keySettings = TerminalKeyConfiguration()

    private var presentation: AgentComposerKeyboardPresentation {
        ShellTerminalView.keyboardPresentation(
            mode: keyboard.mode, insetHeight: keyboard.inset.height, keyboardIsUp: keyboard.control.isKeyboardUp)
    }

    private var layout: AgentComposerKeyboardLayout {
        ShellTerminalView.keyboardLayout(
            inset: keyboard.inset, presentation: presentation, height: keySettings.keyboardHeight)
    }

    var body: some View {
        ZStack {
            screen
            if case .ended(let message) = session.status {
                notice(message)
            }
        }
        // Always present under the board, the keyboard up or down, and riding the keyboard as the
        // shell terminal's rows do; the Keys dock is not a keyboard that moves.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            keyRow
                .ridesKeyboard(keyboard.inset, layoutInset: layout.contentInset, isEnabled: !keyboard.isExpanded)
        }
        .padding(.bottom, layout.contentInset)
        // The dock sits at the system keyboard's last complete height.
        .overlay(alignment: .bottom) {
            if presentation != .hidden {
                SwarmBoardToolsDock(settings: terminal, height: layout.availableToolsHeight, control: keyboard.control)
                    .opacity(keyboard.isExpanded ? 1 : 0)
                    .disabled(!keyboard.isExpanded)
                    .allowsHitTesting(keyboard.isExpanded)
                    .accessibilityHidden(!keyboard.isExpanded)
                    .customKeyboardForTabNavigation(keyboard.isExpanded)
            }
        }
        // `TerminalKeyboardInset` owns keyboard avoidance; UIKit's would resize the terminal twice.
        .ignoresSafeArea(.keyboard, edges: .bottom)
        // The next terminal starts on the system keyboard, not on a Keys dock left open here.
        .onDisappear { keyboard.hide() }
        .background {
            WindowReader(
                onWindow: { window in keyboard.inset.attach(to: window) },
                onView: { window, view in keyboard.inset.attach(to: window, contentAnchor: view) },
                onLayout: keyboard.inset.contentEdgeDidChange)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    /// The shared one-line row of the Agent terminal, with the board's own keys and, in its last
    /// slot, the button that opens the full keyboard.
    private var keyRow: some View {
        AgentTerminalKeyStrip(
            surface: .directInput, percent: terminal.zoom.percent, keyboardControl: keyboard.control,
            sendKey: keyboard.send, paste: keyboard.control.paste,
            customKeyboard: keyboard.isExpanded, fixedKeys: SwarmBoardKeys.items
        ) {
            Button { keyboard.toggleExpansion() } label: {
                Image(systemName: keyboard.isExpanded ? "keyboard.chevron.compact.down" : "keyboard.badge.ellipsis")
            }
            .accessibilityLabel(keyboard.isExpanded ? Text("Hide full keyboard") : Text("Show full keyboard"))
            .accessibilityIdentifier("swarms.keys.expand")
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
        screen.keyboardControl = keyboard.control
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

/// Controls and appearance dock for the Swarm board terminal.
private struct SwarmBoardToolsDock: View {
    let settings: TerminalSettings
    let height: CGFloat
    let control: TerminalKeyboardControl
    @State private var selectedTab: TerminalKeysTab = .controls

    private static let tabs: [TerminalKeysTab] = [.controls, .appearance]

    var body: some View {
        VStack(spacing: 0) {
            Group {
                switch selectedTab {
                case .controls:
                    AgentControlKeyboard(
                        isEnabled: true,
                        keyboardControl: control,
                        send: control.sendTerminalKey)
                case .appearance:
                    TerminalAppearancePane(
                        themes: settings.themes,
                        zoom: settings.zoom,
                        fonts: settings.fonts)
                case .skills, .snippets:
                    EmptyView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
            ToolsKeyboardTabBar(tabs: Self.tabs, selection: $selectedTab)
        }
        .frame(height: height)
        .clipped()
        .background(Color(uiColor: .systemBackground).ignoresSafeArea(edges: .bottom))
    }
}
