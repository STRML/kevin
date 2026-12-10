import SwiftUI

/// The Swarms tab's first screen: the Host's rooms in the same plain, high-density
/// row language as the Agents and Terminals tabs, newest activity first.
/// Tapping a row opens the room; archived rooms are toggled from the toolbar.
struct SwarmRoomPickerView: View {
    @Bindable var store: SwarmRoomPickerStore
    var hostName: String? = nil
    let open: (SwarmRoomSource) -> Void

    private static let refreshEvery: Duration = .seconds(15)

    var body: some View {
        List {
            if let error = store.error {
                Text(verbatim: error)
                    .font(.footnote)
                    .foregroundStyle(.errorInk)
                    .listRowSeparator(.hidden)
                    .accessibilityIdentifier("swarms.picker.error")
            }
            liveSection
            if store.showsArchived { archivedSection }
        }
        .listStyle(.plain)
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
            if rooms.isEmpty {
                ContentUnavailableView(
                    "No Swarm Rooms",
                    systemImage: "hexagon",
                    description: Text("Start a swarm room on your Mac to see it here."))
                    .listRowSeparator(.hidden)
            } else {
                ForEach(rooms) { room in
                    Button { open(.live(room: room.id)) } label: {
                        SwarmRoomRow(room: room, hostName: hostName)
                    }
                    .buttonStyle(.plain)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                    .accessibilityIdentifier("swarms.room.\(room.id)")
                }
            }
        } else if store.error == nil {
            ProgressView()
                .frame(maxWidth: .infinity, minHeight: SwarmRoomRow.minimumHeight)
                .listRowSeparator(.hidden)
        }
    }

    @ViewBuilder
    private var archivedSection: some View {
        Section {
            if let archivedError = store.archivedError {
                Text(verbatim: archivedError)
                    .font(.footnote)
                    .foregroundStyle(.errorInk)
                    .listRowSeparator(.hidden)
                    .accessibilityIdentifier("swarms.picker.archivedError")
            } else if let archived = store.archived {
                if archived.isEmpty {
                    Text("No archived rooms")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(minHeight: SwarmRoomRow.minimumHeight)
                        .listRowSeparator(.hidden)
                } else {
                    ForEach(archived) { room in
                        Button { open(.archived(id: room.id)) } label: {
                            SwarmArchivedRoomRow(room: room, hostName: hostName)
                        }
                        .buttonStyle(.plain)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                        .accessibilityIdentifier("swarms.archived.\(room.id)")
                    }
                }
            } else if store.error == nil {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: SwarmRoomRow.minimumHeight)
                    .listRowSeparator(.hidden)
            }
        } header: {
            Text("Archived")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(nil)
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

/// Multi-host Swarms room list organized by collapsible Host sections in the
/// same layout as the Agents tab, showing all connected Swarm machines by default.
struct SwarmMultiHostRoomPickerView: View {
    let hosts: [SwarmTabStore.Connection]
    let store: SwarmTabStore
    let open: (UUID, SwarmRoomSource) -> Void

    @State private var collapsedHostIDs: Set<UUID> = []
    private static let refreshEvery: Duration = .seconds(15)

    private var activePickers: [(host: SwarmTabStore.Connection, picker: SwarmRoomPickerStore)] {
        hosts.compactMap { host in
            guard let picker = store.picker(for: host.hostID) else { return nil }
            return (host, picker)
        }
    }

    private var allLoadedAndEmpty: Bool {
        let pairs = activePickers
        guard !pairs.isEmpty else { return false }
        return pairs.allSatisfy { _, picker in
            picker.error == nil
                && picker.rooms?.isEmpty == true
                && (!store.showsArchived || picker.archived?.isEmpty == true)
        }
    }

    private var refreshIdentity: String {
        hosts.map { "\($0.hostID.uuidString):\($0.generation ?? 0)" }.joined(separator: ",")
            + "|arch:\(store.showsArchived)"
    }

    var body: some View {
        List {
            if allLoadedAndEmpty {
                ContentUnavailableView(
                    "No Swarm Rooms",
                    systemImage: "hexagon",
                    description: Text("Start a swarm room on your Mac to see it here."))
                    .listRowSeparator(.hidden)
            } else {
                ForEach(activePickers, id: \.host.hostID) { pair in
                    SwarmHostRoomsSection(
                        host: pair.host,
                        picker: pair.picker,
                        showsHeader: hosts.count > 1,
                        showsArchived: store.showsArchived,
                        isCollapsed: collapsedHostIDs.contains(pair.host.hostID),
                        onToggle: { toggleHost(pair.host.hostID) },
                        open: { open(pair.host.hostID, $0) })
                }
            }
        }
        .listStyle(.plain)
        .accessibilityIdentifier("swarms.picker")
        .refreshable { await refreshAll() }
        .task(id: refreshIdentity) { await keepAllFresh() }
    }

    private func toggleHost(_ hostID: UUID) {
        if collapsedHostIDs.contains(hostID) {
            collapsedHostIDs.remove(hostID)
        } else {
            collapsedHostIDs.insert(hostID)
        }
    }

    private func refreshAll() async {
        let pickers = activePickers.map(\.picker)
        await withTaskGroup(of: Void.self) { group in
            for picker in pickers {
                group.addTask { await picker.refresh() }
            }
        }
    }

    private func keepAllFresh() async {
        while !Task.isCancelled {
            await refreshAll()
            try? await Task.sleep(for: Self.refreshEvery)
        }
    }
}

private struct SwarmHostRoomsSection: View {
    let host: SwarmTabStore.Connection
    @Bindable var picker: SwarmRoomPickerStore
    let showsHeader: Bool
    let showsArchived: Bool
    let isCollapsed: Bool
    let onToggle: () -> Void
    let open: (SwarmRoomSource) -> Void

    private var totalWorking: Int {
        (picker.rooms ?? []).reduce(0) { $0 + $1.working }
    }

    private var totalBlocked: Int {
        (picker.rooms ?? []).reduce(0) { $0 + $1.blocked }
    }

    private var liveCount: Int {
        picker.rooms?.count ?? 0
    }

    var body: some View {
        Section {
            if !isCollapsed {
                if let error = picker.error {
                    Text(verbatim: error)
                        .font(.footnote)
                        .foregroundStyle(.errorInk)
                        .listRowSeparator(.hidden)
                        .accessibilityIdentifier("swarms.picker.error")
                }
                if let rooms = picker.rooms {
                    if rooms.isEmpty {
                        if !showsArchived {
                            Text("No active rooms")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .listRowSeparator(.hidden)
                                .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                        }
                    } else {
                        ForEach(rooms) { room in
                            Button { open(.live(room: room.id)) } label: {
                                SwarmRoomRow(room: room, hostName: host.name)
                            }
                            .buttonStyle(.plain)
                            .listRowSeparator(.hidden)
                            .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                            .accessibilityIdentifier("swarms.room.\(room.id)")
                        }
                    }
                } else if picker.error == nil {
                    ProgressView()
                        .frame(maxWidth: .infinity, minHeight: SwarmRoomRow.minimumHeight)
                        .listRowSeparator(.hidden)
                }

                if showsArchived {
                    archivedRows
                }
            }
        } header: {
            if showsHeader {
                Button(action: onToggle) {
                    HStack(spacing: 8) {
                        HostStatusGlyph(tone: .connected)
                        Text(host.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        if isCollapsed, liveCount > 0 {
                            HStack(spacing: 4) {
                                SwarmCountPill(count: totalBlocked, label: "blocked", tint: .red, hidesZero: true)
                                SwarmCountPill(count: totalWorking, label: "working", tint: .green, hidesZero: true)
                                if totalBlocked == 0 && totalWorking == 0 {
                                    SwarmCountPill(count: liveCount, label: liveCount == 1 ? "room" : "rooms", tint: .blue)
                                }
                            }
                        }
                        Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Color.secondary)
                            .frame(width: 12, alignment: .center)
                            .accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                    .padding(.vertical, 4)
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .textCase(nil)
            }
        }
    }

    @ViewBuilder
    private var archivedRows: some View {
        if let archivedError = picker.archivedError {
            Text(verbatim: archivedError)
                .font(.footnote)
                .foregroundStyle(.errorInk)
                .listRowSeparator(.hidden)
                .accessibilityIdentifier("swarms.picker.archivedError")
        } else if let archived = picker.archived {
            if archived.isEmpty {
                Text("No archived rooms")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
            } else {
                ForEach(archived) { room in
                    Button { open(.archived(id: room.id)) } label: {
                        SwarmArchivedRoomRow(room: room, hostName: host.name)
                    }
                    .buttonStyle(.plain)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                    .accessibilityIdentifier("swarms.archived.\(room.id)")
                }
            }
        } else if picker.error == nil {
            ProgressView()
                .frame(maxWidth: .infinity, minHeight: SwarmRoomRow.minimumHeight)
                .listRowSeparator(.hidden)
        }
    }
}

private struct SwarmRoomRow: View {
    static let minimumHeight: CGFloat = 52
    private static let avatarDiameter: CGFloat = 30
    let room: SwarmRoom
    var hostName: String? = nil

    private var ringColor: Color {
        if room.blocked > 0 { return .red }
        if room.stalled { return .orange }
        if room.working > 0 { return .green }
        if room.present > 0 { return .blue }
        return .secondary.opacity(0.45)
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            SwarmRoomStatusAvatar(ringColor: ringColor, systemImage: "hexagon.fill", diameter: Self.avatarDiameter)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .center, spacing: 6) {
                    Text(verbatim: room.displayName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    if let activity = room.lastActivity {
                        Text(activity, format: .relative(presentation: .numeric, unitsStyle: .abbreviated))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .fixedSize()
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                HStack(alignment: .center, spacing: 6) {
                    metadataCluster
                    Spacer(minLength: 4)
                    HStack(spacing: 4) {
                        SwarmCountPill(count: room.present, label: "online", tint: .blue)
                        SwarmCountPill(count: room.working, label: "working", tint: .green, hidesZero: true)
                        SwarmCountPill(count: room.blocked, label: "blocked", tint: .red, hidesZero: true)
                        if room.stalled {
                            HStack(spacing: 3) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                Text("Stalled").fontWeight(.semibold)
                            }
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.18), in: Capsule())
                            .foregroundStyle(.orange)
                        }
                    }
                    .fixedSize()
                }
            }
        }
        .padding(.vertical, 4)
        .frame(minHeight: Self.minimumHeight, alignment: .leading)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var metadataCluster: some View {
        let slug = room.title.isEmpty ? nil : room.id
        let host = hostName?.isEmpty == false ? hostName : nil
        let joined = [slug, host].compactMap { $0 }.joined(separator: " · ")
        if !joined.isEmpty {
            Text(verbatim: joined)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }
}

private struct SwarmArchivedRoomRow: View {
    private static let avatarDiameter: CGFloat = 30
    let room: SwarmArchivedRoom
    var hostName: String? = nil

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            SwarmRoomStatusAvatar(
                ringColor: .secondary.opacity(0.35),
                systemImage: "archivebox",
                diameter: Self.avatarDiameter)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .center, spacing: 6) {
                    Text(verbatim: room.displayName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    if let archivedAt = room.archivedAt {
                        Text(archivedAt, format: .relative(presentation: .numeric, unitsStyle: .abbreviated))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .fixedSize()
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                let hostSuffix = hostName.map { " · \($0)" } ?? ""
                Text("\(room.id) · \(room.messages) messages\(hostSuffix)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 4)
        .frame(minHeight: SwarmRoomRow.minimumHeight, alignment: .leading)
        .contentShape(Rectangle())
    }
}

private struct SwarmRoomStatusAvatar: View {
    let ringColor: Color
    let systemImage: String
    let diameter: CGFloat

    var body: some View {
        ZStack {
            Circle()
                .fill(ringColor.opacity(0.14))
            Image(systemName: systemImage)
                .font(.system(size: diameter * 0.42, weight: .semibold))
                .foregroundStyle(ringColor)
            Circle()
                .strokeBorder(ringColor.opacity(0.8), lineWidth: 1.75)
        }
        .frame(width: diameter, height: diameter)
        .accessibilityHidden(true)
    }
}

struct SwarmCountPill: View {
    let count: Int
    let label: LocalizedStringKey
    let tint: Color
    var hidesZero = false

    var body: some View {
        if !(hidesZero && count == 0) {
            HStack(spacing: 3) {
                Text(count, format: .number).fontWeight(.semibold)
                Text(label)
            }
            .font(.caption2)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.16), in: Capsule())
            .foregroundStyle(tint)
        }
    }
}
