import SwiftUI

/// The open room's header: the shared capsule with a way back, the room's name and a ··· menu, and under it the three
/// ways to see the room.
struct SwarmRoomBar<MenuItems: View>: View {
    let source: SwarmRoomSource
    let mode: SwarmViewMode
    /// Whether the hive is the app's own; nil when the room is not shown as a hive the app can draw.
    let nativeHive: Bool?
    let back: () -> Void
    let setMode: (SwarmViewMode) -> Void
    let setNativeHive: (Bool) -> Void
    /// Open in terminal: the CLI's board for this room. Nil where the terminal board is already the screen, or the
    /// room is an archive, which only the terminal board reads.
    let openTerminal: (() -> Void)?
    /// Whether the tab has another Host to choose, which `menuItems` then draws.
    let hasHostChoice: Bool
    /// The tab's Host choice, drawn only when there is one.
    @ViewBuilder let menuItems: () -> MenuItems

    var body: some View {
        VStack(spacing: 6) {
            SwarmHeader(
                title: name, leading: .back, onLeading: back, leadingIdentifier: "swarms.room.back", showsMenu: hasMenu
            ) {
                if hasHostChoice { menuItems() }
                if let openTerminal {
                    Button("Open in terminal", systemImage: "terminal", action: openTerminal)
                        .accessibilityIdentifier("swarms.board.openTerminal")
                }
                if let nativeHive {
                    Button(
                        nativeHive ? "Show the terminal hive" : "Show the app hive",
                        systemImage: nativeHive ? "terminal" : "hexagon"
                    ) { setNativeHive(!nativeHive) }
                    .accessibilityIdentifier("swarms.room.nativeToggle")
                }
            }
            if offersChoice {
                Picker("View", selection: Binding(get: { mode }, set: setMode)) {
                    ForEach(SwarmViewMode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .controlSize(.large)
                .accessibilityIdentifier("swarms.room.mode")
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 6)
        .frame(maxWidth: ChatTimelineMetrics.maximumContentWidth)
        .frame(maxWidth: .infinity)
    }

    private var hasMenu: Bool { hasHostChoice || openTerminal != nil || nativeHive != nil }

    /// An archived room is only the CLI's board, so there is nothing to choose.
    private var offersChoice: Bool {
        if case .archived = source { return false }
        return true
    }

    private var name: String {
        switch source {
        case .live(let room): room
        case .archived(let id): id
        }
    }
}

extension SwarmViewMode {
    var title: LocalizedStringKey {
        switch self {
        case .hive: "Hive"
        case .cards: "Cards"
        case .board: "Board"
        }
    }
}
