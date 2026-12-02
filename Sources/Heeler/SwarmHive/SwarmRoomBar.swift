import SwiftUI

/// The open room's header: a way back to the picker, the room's name, and the three ways to see it.
struct SwarmRoomBar: View {
    let source: SwarmRoomSource
    let mode: SwarmViewMode
    let back: () -> Void
    let setMode: (SwarmViewMode) -> Void

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Button(action: back) {
                    Label("Rooms", systemImage: "chevron.backward")
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("swarms.room.back")
                Text(verbatim: name)
                    .font(.headline)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            Picker("View", selection: Binding(get: { mode }, set: setMode)) {
                ForEach(SwarmViewMode.allCases, id: \.self) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .controlSize(.large)
            .accessibilityIdentifier("swarms.room.mode")
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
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
