import SwiftUI

/// A room's hive drawn natively: the coordinator as queen above one cluster of hexagons for each
/// track or role. Each hexagon is at least a fingertip wide and tall; tapping one opens the member.
struct SwarmNativeHiveView: View {
    let store: SwarmHiveStore
    let showTerminalHive: () -> Void
    var showTerminalBoard: (() -> Void)? = nil
    var isActive = true
    @State private var selected: SwarmHiveBee?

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
        .task(id: isActive) {
            guard isActive else { return }
            await keepFresh()
        }
        .sheet(item: $selected) { bee in
            NavigationStack {
                SwarmBeeDetailView(
                    store: store,
                    bee: bee,
                    openBoard: showTerminalBoard.map { open in
                        {
                            selected = nil
                            open()
                        }
                    }
                )
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { selected = nil }
                        }
                    }
            }
            .presentationDetents([.large, .medium])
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
        var interval = SwarmHiveStore.rosterMinInterval
        while !Task.isCancelled {
            let changed = await store.refreshRoster()
            guard !Task.isCancelled else { return }
            interval = SwarmHiveStore.nextRosterInterval(after: interval, changed: changed)
            try? await Task.sleep(for: interval)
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

struct SwarmBeeDetailView: View {
    let store: SwarmHiveStore
    let bee: SwarmHiveBee
    var openBoard: (() -> Void)? = nil
    @State private var posts: [SwarmRoomMessage]?
    @State private var stats: SwarmSeatStats?
    @State private var workerLog: String?
    @State private var showFullLog = false
    @State private var draft = ""
    @State private var isSending = false
    @State private var sendNotice: String?
    @State private var sendError: String?
    @State private var error: String?

    private var currentMember: SwarmRoomMember {
        store.hive?.bees.first(where: { $0.id == bee.id })?.member ?? bee.member
    }

    private var currentStatus: SwarmHiveStatus {
        store.hive?.bees.first(where: { $0.id == bee.id })?.status ?? bee.status
    }

    var body: some View {
        List {
            summarySection
            if let stats {
                metricsSection(stats)
            }
            messageComposerSection
            if let workerLog {
                workerLogSection(workerLog)
            }
            postsSection
        }
        .listStyle(.insetGrouped)
        .navigationTitle(Text(verbatim: currentMember.id))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let openBoard {
                ToolbarItem(placement: .primaryAction) {
                    Button("Board", systemImage: "terminal", action: openBoard)
                        .accessibilityIdentifier("swarms.bee.openBoard")
                }
            }
        }
        .task { await load() }
        .refreshable { await load() }
    }

    private var summarySection: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    if bee.isQueen {
                        Image(systemName: "crown.fill")
                            .font(.caption)
                            .foregroundStyle(.yellow)
                    }
                    Text(currentStatus.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(currentStatus.tint)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(currentStatus.tint.opacity(0.16), in: Capsule())
                    if currentMember.verified {
                        Label("Verified", systemImage: "checkmark.seal.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.green)
                    }
                    Spacer(minLength: 8)
                    if let updated = currentMember.stateUpdatedDate {
                        Text(updated, style: .relative)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if let doing = currentMember.doing, !doing.isEmpty {
                    Text(verbatim: doing)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !metadataChips.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(metadataChips, id: \.self) { chip in
                                Text(verbatim: chip)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                                    .lineLimit(1)
                            }
                        }
                    }
                }
            }
            .padding(.vertical, 4)

            if let workspace = currentMember.workspace, !workspace.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Workspace")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(verbatim: workspace)
                        .font(.caption.monospaced())
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                }
            }

            if !currentMember.groups.isEmpty {
                row("Groups") {
                    Text(verbatim: currentMember.groups.joined(separator: ", "))
                        .font(.caption.monospaced())
                }
            }

            if let joined = currentMember.joinedDate {
                row("Joined") {
                    Text(joined, format: .relative(presentation: .named))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var metadataChips: [String] {
        var chips: [String] = []
        if let model = currentMember.model, !model.isEmpty { chips.append(model) }
        if let harness = currentMember.harness, !harness.isEmpty { chips.append(harness) }
        if let role = currentMember.role, !role.isEmpty { chips.append(role) }
        if let track = currentMember.track, !track.isEmpty { chips.append("track:\(track)") }
        return chips
    }

    private func metricsSection(_ stats: SwarmSeatStats) -> some View {
        Section("Activity (24h)") {
            HStack(spacing: 8) {
                statPill(label: "Posts", value: "\(stats.posts)")
                statPill(label: "Held", value: "\(stats.held)")
                statPill(label: "Wakes", value: "\(stats.wakes)")
                statPill(label: "Acks", value: "\(stats.acks)")
            }
            .padding(.vertical, 2)
        }
    }

    private func statPill(label: LocalizedStringKey, value: String) -> some View {
        VStack(spacing: 2) {
            Text(verbatim: value)
                .font(.headline.monospacedDigit())
                .foregroundStyle(.primary)
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }

    private var messageComposerSection: some View {
        Section("Message @\(currentMember.id)") {
            HStack(alignment: .bottom, spacing: 8) {
                TextField("Send direction or question…", text: $draft, axis: .vertical)
                    .lineLimit(1...4)
                    .disabled(isSending)
                Button {
                    Task { await send() }
                } label: {
                    if isSending {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.title2)
                    }
                }
                .disabled(isSending || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityLabel("Send message")
            }
            if let sendError {
                Text(verbatim: sendError)
                    .font(.caption)
                    .foregroundStyle(.errorInk)
            } else if let sendNotice {
                Text(verbatim: sendNotice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func workerLogSection(_ log: String) -> some View {
        Section("Worker Log") {
            let lines = log.split(separator: "\n", omittingEmptySubsequences: false)
            let preview = showFullLog ? log : lines.suffix(12).joined(separator: "\n")
            ScrollView(.horizontal, showsIndicators: false) {
                Text(verbatim: preview)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
            }
            if lines.count > 12 {
                Button(showFullLog ? "Show fewer lines" : "Show all \(lines.count) lines") {
                    showFullLog.toggle()
                }
                .font(.caption)
            }
        }
    }

    private var postsSection: some View {
        Section("Direct Messages") {
            if let error {
                Text(verbatim: error).foregroundStyle(.errorInk)
            } else if let posts {
                if posts.isEmpty {
                    Text("No direct posts yet").foregroundStyle(.secondary)
                }
                ForEach(posts.suffix(40).reversed()) { post in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            let isOutgoing = post.sender == currentMember.id
                            Text(isOutgoing ? "Sent" : "In")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(isOutgoing ? .blue : .green)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background((isOutgoing ? Color.blue : Color.green).opacity(0.14), in: Capsule())
                            Text(verbatim: "\(post.sender) → \(post.recipients)")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            if let sentAt = post.sentAt {
                                Text(sentAt, style: .relative)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        if post.kind != nil || post.topic != nil {
                            HStack(spacing: 6) {
                                if let kind = post.kind {
                                    Text(verbatim: kind)
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                                }
                                if let topic = post.topic {
                                    Text(verbatim: topic)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                        Text(post.plainBody)
                            .font(.subheadline)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 2)
                }
            } else {
                ProgressView()
            }
        }
    }

    private func row(_ title: LocalizedStringKey, @ViewBuilder value: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 12)
            value().multilineTextAlignment(.trailing)
        }
    }

    private func load() async {
        async let fetchedStats = store.seatStats(for: bee.member.id)
        async let fetchedLog = store.workerLogs(for: bee.member.id)
        async let refreshRoster: Void = store.refresh()
        do {
            let result = try await store.posts(of: bee.member.id)
            let (s, l, _) = await (fetchedStats, fetchedLog, refreshRoster)
            guard !Task.isCancelled else { return }
            posts = result
            stats = s
            workerLog = l
            error = nil
        } catch {
            let (s, l, _) = await (fetchedStats, fetchedLog, refreshRoster)
            guard !Task.isCancelled else { return }
            stats = s
            workerLog = l
            self.error = (error as? SwarmRoomsError)?.errorDescription ?? String(localized: "Could not load posts.")
        }
    }

    private func send() async {
        let body = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isSending, !body.isEmpty else { return }
        isSending = true
        sendError = nil
        sendNotice = nil
        defer { isSending = false }
        do {
            try await store.sendMessage(to: currentMember.id, body: body)
            draft = ""
            sendNotice = String(localized: "Sent to @\(currentMember.id)")
            await load()
        } catch {
            sendError = (error as? SwarmRoomsError)?.errorDescription ?? String(localized: "Could not send message.")
        }
    }
}
