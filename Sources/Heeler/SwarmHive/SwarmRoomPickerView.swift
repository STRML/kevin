import SwiftUI

/// The Swarms tab's first screen: the Host's rooms as large rows, newest activity first, with the
/// archived ones behind a toggle. Tapping a row opens the room.
struct SwarmRoomPickerView: View {
    @Bindable var store: SwarmRoomPickerStore
    let open: (SwarmRoomSource) -> Void

    private static let refreshEvery: Duration = .seconds(15)

    var body: some View {
        List {
            if let error = store.error {
                Text(verbatim: error)
                    .foregroundStyle(.errorInk)
                    .accessibilityIdentifier("swarms.picker.error")
            }
            liveSection
            Section {
                Toggle("Archived rooms", isOn: $store.showsArchived)
                    .frame(minHeight: SwarmRoomRow.minimumHeight)
                    .accessibilityIdentifier("swarms.picker.archivedToggle")
            }
            if store.showsArchived { archivedSection }
        }
        .listStyle(.insetGrouped)
        .accessibilityIdentifier("swarms.picker")
        .refreshable { await store.refresh() }
        .task { await keepFresh() }
        .onChange(of: store.showsArchived) {
            if store.showsArchived { Task { await store.refresh() } }
        }
    }

    @ViewBuilder
    private var liveSection: some View {
        if let rooms = store.rooms {
            Section {
                if rooms.isEmpty {
                    ContentUnavailableView("No Swarm Rooms", systemImage: "hexagon")
                }
                ForEach(rooms) { room in
                    Button { open(.live(room: room.id)) } label: { SwarmRoomRow(room: room) }
                        .accessibilityIdentifier("swarms.room.\(room.id)")
                }
            }
        } else if store.error == nil {
            Section { ProgressView().frame(maxWidth: .infinity, minHeight: SwarmRoomRow.minimumHeight) }
        }
    }

    @ViewBuilder
    private var archivedSection: some View {
        if let archivedError = store.archivedError {
            Section("Archived") {
                Text(verbatim: archivedError)
                    .foregroundStyle(.errorInk)
                    .accessibilityIdentifier("swarms.picker.archivedError")
            }
        } else if let archived = store.archived {
            Section("Archived") {
                if archived.isEmpty {
                    Text("No archived rooms").foregroundStyle(.secondary)
                        .frame(minHeight: SwarmRoomRow.minimumHeight)
                }
                ForEach(archived) { room in
                    Button { open(.archived(id: room.id)) } label: { SwarmArchivedRoomRow(room: room) }
                        .accessibilityIdentifier("swarms.archived.\(room.id)")
                }
            }
        } else if store.error == nil {
            Section("Archived") { ProgressView().frame(maxWidth: .infinity, minHeight: SwarmRoomRow.minimumHeight) }
        }
    }

    /// Lists now and then again while the picker is shown, so a room that went quiet or woke up
    /// is seen without a pull.
    private func keepFresh() async {
        while !Task.isCancelled {
            await store.refresh()
            try? await Task.sleep(for: Self.refreshEvery)
        }
    }
}

private struct SwarmRoomRow: View {
    static let minimumHeight: CGFloat = 56
    let room: SwarmRoom

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: room.displayName)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Spacer(minLength: 8)
                if let activity = room.lastActivity {
                    Text(activity, format: .relative(presentation: .numeric, unitsStyle: .abbreviated))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            if !room.title.isEmpty {
                Text(verbatim: room.id).font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                SwarmCountPill(count: room.present, label: "online", tint: .blue)
                SwarmCountPill(count: room.working, label: "working", tint: .green, hidesZero: true)
                SwarmCountPill(count: room.blocked, label: "blocked", tint: .red, hidesZero: true)
                if room.stalled {
                    Label("Stalled", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.orange.opacity(0.2), in: Capsule())
                        .foregroundStyle(.orange)
                }
            }
        }
        .frame(minHeight: Self.minimumHeight, alignment: .leading)
        .contentShape(Rectangle())
    }
}

private struct SwarmArchivedRoomRow: View {
    let room: SwarmArchivedRoom

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: room.displayName).font(.headline).foregroundStyle(.primary).lineLimit(2)
                Spacer(minLength: 8)
                if let archivedAt = room.archivedAt {
                    Text(archivedAt, format: .relative(presentation: .numeric, unitsStyle: .abbreviated))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            Text("\(room.id) · \(room.messages) messages")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(minHeight: 56, alignment: .leading)
        .contentShape(Rectangle())
    }
}

struct SwarmCountPill: View {
    let count: Int
    let label: LocalizedStringKey
    let tint: Color
    var hidesZero = false

    var body: some View {
        if !(hidesZero && count == 0) {
            HStack(spacing: 4) {
                Text(count, format: .number).fontWeight(.semibold)
                Text(label)
            }
            .font(.caption)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(0.18), in: Capsule())
            .foregroundStyle(tint)
        }
    }
}
