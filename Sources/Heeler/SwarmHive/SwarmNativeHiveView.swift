import SwiftUI

/// A room's hive drawn natively: the coordinator as queen above one cluster of hexagons for each
/// track or role. Each hexagon is at least a fingertip wide and tall; tapping one opens the member.
struct SwarmNativeHiveView: View {
    @State private var store: SwarmHiveStore
    let showTerminalHive: () -> Void
    @State private var selected: SwarmHiveBee?

    private static let refreshEvery: Duration = .seconds(4)

    init(room: String, client: @escaping @Sendable () async throws -> SwarmRoomsClient?, showTerminalHive: @escaping () -> Void) {
        _store = State(initialValue: SwarmHiveStore(room: room, client: client))
        self.showTerminalHive = showTerminalHive
    }

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    content(width: proxy.size.width - 32)
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .refreshable { await store.refresh() }
        }
        .accessibilityIdentifier("swarms.hive")
        .task { await keepFresh() }
        .sheet(item: $selected) { bee in
            NavigationStack {
                SwarmBeeDetailView(store: store, bee: bee)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { selected = nil }
                        }
                    }
            }
            .presentationDetents([.medium, .large])
        }
    }

    @ViewBuilder
    private func content(width: CGFloat) -> some View {
        if let hive = store.hive {
            if hive.isEmpty {
                ContentUnavailableView("No Members", systemImage: "hexagon")
            }
            let grid = SwarmHexGrid(width: width)
            if let queen = hive.queen {
                HexCluster(title: nil, bees: [queen], grid: SwarmHexGrid(width: width, radius: grid.radius * 1.25), select: { selected = $0 })
            }
            ForEach(hive.groups) { group in
                HexCluster(title: group.title, bees: group.bees, grid: grid, select: { selected = $0 })
            }
        } else if let error = store.error {
            VStack(alignment: .leading, spacing: 12) {
                Text(verbatim: error).foregroundStyle(.errorInk)
                Button("Show the terminal hive", action: showTerminalHive)
                    .buttonStyle(.bordered)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("swarms.hive.terminal")
            }
        } else {
            ProgressView().frame(maxWidth: .infinity, minHeight: 120)
        }
    }

    private func keepFresh() async {
        while !Task.isCancelled {
            await store.refresh()
            try? await Task.sleep(for: Self.refreshEvery)
        }
    }
}

private struct HexCluster: View {
    let title: String?
    let bees: [SwarmHiveBee]
    let grid: SwarmHexGrid
    let select: (SwarmHiveBee) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                Text(verbatim: title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            }
            let size = grid.size(for: bees.count)
            ZStack(alignment: .topLeading) {
                ForEach(Array(bees.enumerated()), id: \.element.id) { index, bee in
                    let center = grid.center(of: index)
                    HexButton(bee: bee, grid: grid) { select(bee) }
                        .position(x: center.x, y: center.y)
                }
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
        }
    }
}

private struct HexButton: View {
    let bee: SwarmHiveBee
    let grid: SwarmHexGrid
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                HexagonShape().fill(bee.status.tint.opacity(bee.status.isDim ? 0.12 : 0.28))
                HexagonShape().stroke(bee.status.tint, lineWidth: bee.isQueen ? 3 : 1.5)
                VStack(spacing: 1) {
                    if bee.isQueen { Image(systemName: "crown.fill").font(.caption2).foregroundStyle(.yellow) }
                    Text(verbatim: bee.member.id)
                        .font(.caption2.weight(.semibold))
                        .lineLimit(2)
                        .minimumScaleFactor(0.6)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(bee.status.isDim ? .secondary : .primary)
                }
                .padding(.horizontal, grid.hexWidth * 0.14)
            }
            .frame(width: grid.hexWidth * 0.94, height: grid.hexHeight * 0.94)
            .frame(width: grid.hexWidth, height: grid.hexHeight)
            // Hexagons tile exactly, so the whole cell is the target and no two share a point.
            .contentShape(HexagonShape())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: bee.member.id))
        .accessibilityValue(bee.status.title)
        .accessibilityIdentifier("swarms.hive.bee.\(bee.member.id)")
    }
}

/// A pointy-top regular hexagon filling its frame's height.
struct HexagonShape: Shape {
    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.height / 2, rect.width / 3.0.squareRoot())
        var path = Path()
        for corner in 0..<6 {
            let angle = (CGFloat(corner) * 60 - 90) * .pi / 180
            let point = CGPoint(x: center.x + radius * cos(angle), y: center.y + radius * sin(angle))
            corner == 0 ? path.move(to: point) : path.addLine(to: point)
        }
        path.closeSubpath()
        return path
    }
}

extension SwarmHiveStatus {
    var tint: Color {
        switch self {
        case .working: .green
        case .blocked: .red
        case .waiting: .blue
        case .gone, .retired: .gray
        }
    }

    var isDim: Bool { self == .gone || self == .retired }

    var title: LocalizedStringKey {
        switch self {
        case .working: "Working"
        case .blocked: "Blocked"
        case .waiting: "Waiting"
        case .gone: "Offline"
        case .retired: "Retired"
        }
    }
}

private struct SwarmBeeDetailView: View {
    let store: SwarmHiveStore
    let bee: SwarmHiveBee
    @State private var posts: [SwarmRoomMessage]?
    @State private var error: String?

    var body: some View {
        List {
            Section {
                row("State") { Text(bee.status.title).foregroundStyle(bee.status.tint) }
                if let doing = bee.member.doing, !doing.isEmpty { row("Doing") { Text(verbatim: doing) } }
                if let role = bee.member.role { row("Role") { Text(verbatim: role) } }
                if let track = bee.member.track { row("Track") { Text(verbatim: track) } }
                if let model = bee.member.model { row("Model") { Text(verbatim: model) } }
                if let harness = bee.member.harness { row("Seat") { Text(verbatim: harness) } }
            }
            Section("Recent posts") {
                if let error {
                    Text(verbatim: error).foregroundStyle(.errorInk)
                } else if let posts {
                    if posts.isEmpty { Text("No recent posts").foregroundStyle(.secondary) }
                    ForEach(posts.suffix(30).reversed()) { post in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: "\(post.sender) → \(post.recipients)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(post.plainBody)
                        }
                    }
                } else {
                    ProgressView()
                }
            }
        }
        .navigationTitle(Text(verbatim: bee.member.id))
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
    }

    private func row(_ title: LocalizedStringKey, @ViewBuilder value: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 12)
            value().multilineTextAlignment(.trailing)
        }
    }

    private func load() async {
        do {
            let result = try await store.posts(of: bee.member.id)
            guard !Task.isCancelled else { return }
            posts = result
            error = nil
        } catch {
            guard !Task.isCancelled else { return }
            self.error = (error as? SwarmRoomsError)?.errorDescription ?? String(localized: "Could not load posts.")
        }
    }
}
