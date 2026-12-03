import SwiftUI

/// The open room's header: a way back to the picker, the room's name, and the three ways to see it.
struct SwarmRoomBar: View {
    let source: SwarmRoomSource
    let mode: SwarmViewMode
    /// Whether the hive is the app's own; nil when the room is not shown as a hive the app can draw.
    let nativeHive: Bool?
    /// What Back says: the picker's name, or the app's Board when the terminal board was opened from it.
    var backTitle: LocalizedStringKey = "Rooms"
    let back: () -> Void
    let setMode: (SwarmViewMode) -> Void
    let setNativeHive: (Bool) -> Void

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Button(action: back) {
                    Label(backTitle, systemImage: "chevron.backward")
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("swarms.room.back")
                Text(verbatim: name)
                    .font(.headline)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                if let nativeHive {
                    Button {
                        setNativeHive(!nativeHive)
                    } label: {
                        Image(systemName: nativeHive ? "terminal" : "hexagon")
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(nativeHive ? Text("Show the terminal hive") : Text("Show the app hive"))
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
        .padding(.horizontal, 12)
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
