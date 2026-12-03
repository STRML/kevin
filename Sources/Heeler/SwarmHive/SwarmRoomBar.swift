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
    /// What the ··· menu holds besides the hive toggle: the tab's Host choice.
    @ViewBuilder let menuItems: () -> MenuItems

    var body: some View {
        VStack(spacing: 6) {
            SwarmHeader(title: name, leading: .back, onLeading: back, leadingIdentifier: "swarms.room.back") {
                menuItems()
                if let nativeHive {
                    Button(
                        nativeHive ? "Show the terminal hive" : "Show the app hive",
                        systemImage: nativeHive ? "terminal" : "hexagon"
                    ) { setNativeHive(!nativeHive) }
                    .accessibilityIdentifier("swarms.room.nativeToggle")
                }
            }
            .accessibilityIdentifier("swarms.room.header")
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
    }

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
