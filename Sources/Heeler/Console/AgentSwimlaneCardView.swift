import SwiftUI

/// Lightweight, equatable snapshot of an Agent's subagents, workflows, or
/// swarm workers for the on-demand swimlane sheet.
struct AgentSwimlaneSnapshot: Equatable, Sendable {
    enum LaneState: String, Equatable, Sendable {
        case running
        case waiting
        case completed
        case failed
        case stopped
    }

    enum Palette: Int, CaseIterable, Equatable, Sendable {
        case blue
        case indigo
        case teal
        case purple
        case amber
        case emerald

        var color: Color {
            switch self {
            case .blue: Color(red: 0.22, green: 0.56, blue: 0.98)
            case .indigo: Color(red: 0.44, green: 0.39, blue: 0.96)
            case .teal: Color(red: 0.14, green: 0.72, blue: 0.65)
            case .purple: Color(red: 0.68, green: 0.41, blue: 0.96)
            case .amber: Color(red: 0.95, green: 0.60, blue: 0.16)
            case .emerald: Color(red: 0.16, green: 0.76, blue: 0.49)
            }
        }
    }

    struct Lane: Identifiable, Equatable, Sendable {
        let id: String
        let title: String
        let label: String
        let symbol: String
        let palette: Palette
        let state: LaneState
        let startedAt: Date?
        let endedAt: Date?
        let parentLaneID: String?
    }

    let lanes: [Lane]
    let timelineStart: Date
    let isSwarm: Bool

    var totalCount: Int { lanes.count }
    var runningCount: Int { lanes.count { $0.state == .running } }
    var completedCount: Int { lanes.count { $0.state == .completed } }
    var failedCount: Int { lanes.count { $0.state == .failed } }
    var finishedCount: Int { lanes.count { $0.state == .completed || $0.state == .failed || $0.state == .stopped } }
    var handoffCount: Int { lanes.count { $0.parentLaneID != nil } }
    var completedHandoffCount: Int {
        lanes.count { $0.parentLaneID != nil && ($0.state == .completed || $0.state == .running) }
    }

    var progress: Double {
        guard !lanes.isEmpty else { return 0 }
        let weighted = lanes.reduce(0.0) { total, lane in
            switch lane.state {
            case .completed, .stopped, .failed: total + 1.0
            case .running: total + 0.5
            case .waiting: total + 0.2
            }
        }
        return min(1.0, max(0.0, weighted / Double(lanes.count)))
    }

    var activeLane: Lane? {
        lanes.first(where: { $0.state == .running })
            ?? lanes.first(where: { $0.state == .waiting })
            ?? lanes.last
    }

    static func build(
        backgroundWork: [ChatBackgroundWorkItem],
        swarm: AgySwarmSnapshot?,
        fallbackNow: Date = Date()
    ) -> AgentSwimlaneSnapshot? {
        var lanes: [Lane] = []
        let allPalettes = Palette.allCases

        // 1. Native swarm members (thebees / AgySwarm)
        if let swarm {
            let members = swarm.members.filter { !$0.isRoleWorker }
            if !members.isEmpty {
                let coordinatorID = members.first(where: \.isCoordinator)?.id
                let boardTimes = Dictionary(grouping: swarm.messages, by: \.agent)
                    .compactMapValues { msgs -> (first: Date?, last: Date?) in
                        let dates = msgs.compactMap(\.timestamp).sorted()
                        return (dates.first, dates.last)
                    }
                for (index, member) in members.enumerated() {
                    let state: LaneState =
                        switch member.status {
                        case .working: .running
                        case .waiting: .waiting
                        case .error: .failed
                        case .killed: .completed
                        }
                    let times = boardTimes[member.name]
                    let label = member.activity?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
                        ?? (member.role.isEmpty ? member.name : member.role)
                    let symbol = member.isCoordinator ? "hexagon.fill" : "square.grid.2x2.fill"
                    lanes.append(
                        Lane(
                            id: "swarm:\(member.id)",
                            title: member.name,
                            label: label,
                            symbol: symbol,
                            palette: allPalettes[index % allPalettes.count],
                            state: state,
                            startedAt: times?.first,
                            endedAt: state == .completed || state == .failed ? times?.last : nil,
                            parentLaneID: member.isCoordinator ? nil : coordinatorID.map { "swarm:\($0)" }))
                }
            }
        }

        // 2. Background subagents, teammates, workflows (and commands when subagents are present)
        let agentWork = backgroundWork.filter { item in
            switch item.kind {
            case .subagent, .teammate, .workflow: true
            case .command, .timer: false
            }
        }
        let sortedWork = agentWork.sorted {
            ($0.launchedAt ?? .distantPast, $0.launchOffset) < ($1.launchedAt ?? .distantPast, $1.launchOffset)
        }
        let baseIndex = lanes.count
        var previousID: String?
        for (offset, item) in sortedWork.enumerated() {
            let state: LaneState =
                switch item.state {
                case .running: .running
                case .completed: .completed
                case .failed: .failed
                case .stopped: .stopped
                }
            let symbol: String =
                switch item.kind {
                case .subagent: "circle.grid.2x2.fill"
                case .teammate: "person.fill"
                case .workflow: "point.3.connected.trianglepath.dotted"
                case .command: "terminal.fill"
                case .timer: "clock.fill"
                }
            let title = item.subtitle?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil ?? item.title
            let id = "bg:\(item.id)"
            lanes.append(
                Lane(
                    id: id,
                    title: title,
                    label: item.title,
                    symbol: symbol,
                    palette: allPalettes[(baseIndex + offset) % allPalettes.count],
                    state: state,
                    startedAt: item.launchedAt,
                    endedAt: item.endedAt,
                    parentLaneID: offset == 0 ? nil : previousID))
            previousID = id
        }

        guard !lanes.isEmpty else { return nil }
        let start = lanes.compactMap(\.startedAt).min() ?? fallbackNow
        return AgentSwimlaneSnapshot(
            lanes: lanes,
            timelineStart: start,
            isSwarm: swarm != nil && !(swarm?.members.filter { !$0.isRoleWorker }.isEmpty ?? true))
    }

    func runtimeDuration(at now: Date) -> TimeInterval {
        let end = runningCount > 0 ? now : (lanes.compactMap(\.endedAt).max() ?? now)
        return max(0, end.timeIntervalSince(timelineStart))
    }

    static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        if total < 60 { return "\(total) s" }
        let minutes = total / 60
        let secs = total % 60
        if minutes < 60 { return String(format: "%d:%02d", minutes, secs) }
        return String(format: "%dh %02dm", minutes / 60, minutes % 60)
    }

    static func formatTick(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

private extension String {
    var nonEmptyOrNil: String? { isEmpty ? nil : self }
}

/// Tiny row-level summary for the compact Swimlane badge pill on an Agent row.
/// Keeps row keys stable while subagents update per-second activity text so
/// rows never jump vertically or churn `AgentCardView.body`.
struct AgentSwimlaneBadgeSummary: Equatable, Sendable {
    let isSwarm: Bool
    let runningCount: Int
    let totalCount: Int
    let failedCount: Int

    init(snapshot: AgentSwimlaneSnapshot) {
        isSwarm = snapshot.isSwarm
        runningCount = snapshot.runningCount
        totalCount = snapshot.totalCount
        failedCount = snapshot.failedCount
    }

    init(isSwarm: Bool, runningCount: Int, totalCount: Int, failedCount: Int = 0) {
        self.isSwarm = isSwarm
        self.runningCount = runningCount
        self.totalCount = totalCount
        self.failedCount = failedCount
    }

    var symbol: String {
        isSwarm ? "square.stack.3d.up.fill" : "arrow.triangle.branch"
    }

    var badgeText: String {
        runningCount > 0 && runningCount < totalCount
            ? "\(runningCount)/\(totalCount)"
            : "\(totalCount)"
    }
}

/// Identifies an explicit user request to present an Agent's swimlane sheet.
struct AgentSwimlaneSheetRequest: Identifiable, Sendable {
    let agent: ConsoleAgent
    let fallbackSnapshot: AgentSwimlaneSnapshot

    var id: ConsoleAgent.ID { agent.id }
}

/// Compact capsule badge matching `AgentStatusBadge`'s height (0 pt row growth).
/// Tapping opens the full swimlane sheet explicitly without navigating into the Agent.
struct AgentSwimlaneBadge: View {
    let summary: AgentSwimlaneBadgeSummary
    var isCompact = false
    var onOpen: (() -> Void)? = nil

    private var tint: Color {
        if summary.runningCount > 0 {
            return Color(red: 0.22, green: 0.56, blue: 0.98)
        }
        if summary.failedCount > 0 {
            return .red
        }
        return .secondary
    }

    private var pillLabel: some View {
        HStack(spacing: isCompact ? 3 : 4) {
            Image(systemName: summary.symbol)
                .font(.system(size: isCompact ? 9 : 10, weight: .semibold))
            Text(summary.badgeText)
                .font(.caption2.weight(.semibold).monospacedDigit())
                .lineLimit(1)
        }
        .padding(.horizontal, isCompact ? 5 : 6)
        .padding(.vertical, isCompact ? 1 : 2)
        .background(tint.opacity(0.16), in: Capsule())
        .foregroundStyle(tint)
        .fixedSize()
    }

    private var accessibilityText: String {
        let kind = summary.isSwarm ? String(localized: "Swarm") : String(localized: "Subagents")
        if summary.runningCount > 0 {
            return "\(kind), \(summary.runningCount) of \(summary.totalCount) running"
        }
        return "\(kind), \(summary.totalCount)"
    }

    var body: some View {
        if let onOpen {
            Button(action: onOpen) {
                pillLabel
                    .contentShape(Capsule())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(accessibilityText)
            .accessibilityHint(String(localized: "Opens swimlane timeline"))
            .accessibilityIdentifier("agents.row.swimlane.badge")
        } else {
            pillLabel
                .accessibilityLabel(accessibilityText)
        }
    }
}

/// Sheet presenting a live, already-expanded swimlane timeline for an Agent.
struct AgentSwimlaneSheetView: View {
    let request: AgentSwimlaneSheetRequest
    let console: ConsoleStore
    let onOpenAgent: (ConsoleAgent.ID) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var latestSnapshot: AgentSwimlaneSnapshot

    init(
        request: AgentSwimlaneSheetRequest,
        console: ConsoleStore,
        onOpenAgent: @escaping (ConsoleAgent.ID) -> Void
    ) {
        self.request = request
        self.console = console
        self.onOpenAgent = onOpenAgent
        _latestSnapshot = State(initialValue: request.fallbackSnapshot)
    }

    private var liveSnapshot: AgentSwimlaneSnapshot? {
        console.swimlane(for: request.agent.id)
    }

    private var displayedSnapshot: AgentSwimlaneSnapshot {
        liveSnapshot ?? latestSnapshot
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    AgentSwimlaneCardView(
                        snapshot: displayedSnapshot,
                        startsExpanded: true,
                        allowsCollapse: false)

                    if liveSnapshot == nil {
                        Label(
                            String(localized: "All workers finished"),
                            systemImage: "checkmark.circle"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .navigationTitle(request.agent.agent.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        let id = request.agent.id
                        dismiss()
                        onOpenAgent(id)
                    } label: {
                        Label(String(localized: "Open Agent"), systemImage: "arrow.up.right.square")
                    }
                    .accessibilityIdentifier("swimlane.sheet.openAgent")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Done")) {
                        dismiss()
                    }
                    .accessibilityIdentifier("swimlane.sheet.done")
                }
            }
            .onChange(of: liveSnapshot) { _, updated in
                if let updated { latestSnapshot = updated }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

/// Swimlane timeline card inspired by Flo Höller's agent/subagent timeline:
/// collapsed shows a sleek gradient progress bar, active worker, elapsed time,
/// and stacked worker avatars; expanded reveals the horizontal Gantt swimlane
/// with curved handoff connectors and a compact 2×2 metadata footer.
struct AgentSwimlaneCardView: View {
    let snapshot: AgentSwimlaneSnapshot
    let allowsCollapse: Bool
    @State private var isExpanded: Bool
    @State private var selectedLaneID: String?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    init(
        snapshot: AgentSwimlaneSnapshot,
        startsExpanded: Bool = false,
        allowsCollapse: Bool = true
    ) {
        self.snapshot = snapshot
        self.allowsCollapse = allowsCollapse
        _isExpanded = State(initialValue: startsExpanded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if allowsCollapse {
                Button {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.28, extraBounce: 0.04)) {
                        isExpanded.toggle()
                    }
                } label: {
                    collapsedHeader
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
            } else {
                collapsedHeader
            }

            if isExpanded || !allowsCollapse {
                if snapshot.runningCount > 0 && scenePhase == .active {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        expandedBody(now: context.date)
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
                } else {
                    expandedBody(now: Date())
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(cardBackground, in: .rect(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(cardBorder, lineWidth: 1)
        }
    }

    private var cardBackground: Color {
        colorScheme == .dark ? Color.white.opacity(0.045) : Color.black.opacity(0.03)
    }

    private var cardBorder: Color {
        colorScheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.08)
    }

    private var collapsedHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Label(
                    snapshot.isSwarm
                        ? String(localized: "Swarm")
                        : String(localized: "Subagents"),
                    systemImage: snapshot.isSwarm ? "square.stack.3d.up.fill" : "arrow.triangle.branch"
                )
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)

                Spacer(minLength: 4)

                progressBar
                    .frame(width: 78, height: 6)

                Text("\(Int((snapshot.progress * 100).rounded()))%")
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 32, alignment: .trailing)

                if allowsCollapse {
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }

            HStack(spacing: 8) {
                if let active = snapshot.activeLane {
                    HStack(spacing: 5) {
                        Image(systemName: active.symbol)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(active.palette.color)
                        Text(active.title)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                HStack(spacing: 4) {
                    Image(systemName: "clock")
                        .font(.system(size: 10))
                        .foregroundStyle(Color.accentColor)
                    Text(AgentSwimlaneSnapshot.formatDuration(snapshot.runtimeDuration(at: Date())))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                avatarStack
            }
        }
    }

    private var progressBar: some View {
        GeometryReader { proxy in
            let width = max(0, proxy.size.width)
            let fillWidth = max(snapshot.progress > 0 ? 6 : 0, width * snapshot.progress)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(colorScheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.09))
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.94, green: 0.36, blue: 0.20),
                                Color(red: 0.96, green: 0.62, blue: 0.14),
                                snapshot.progress >= 0.99
                                    ? Color(red: 0.16, green: 0.76, blue: 0.49)
                                    : Color(red: 0.98, green: 0.78, blue: 0.22),
                            ],
                            startPoint: .leading,
                            endPoint: .trailing))
                    .frame(width: fillWidth)
            }
        }
    }

    private var avatarStack: some View {
        let shown = Array(snapshot.lanes.prefix(4))
        let overflow = snapshot.lanes.count - shown.count
        return HStack(spacing: -6) {
            ForEach(shown) { lane in
                ZStack {
                    Circle()
                        .fill(colorScheme == .dark ? Color(white: 0.14) : Color.white)
                    Circle()
                        .fill(lane.palette.color.opacity(0.16))
                    Image(systemName: lane.symbol)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(lane.palette.color)
                }
                .frame(width: 22, height: 22)
                .overlay {
                    Circle()
                        .strokeBorder(colorScheme == .dark ? Color(white: 0.20) : Color.black.opacity(0.10), lineWidth: 1)
                }
            }
            if overflow > 0 {
                Text("+\(overflow)")
                    .font(.system(size: 9, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .background(colorScheme == .dark ? Color(white: 0.18) : Color(white: 0.93), in: .circle)
                    .overlay {
                        Circle()
                            .strokeBorder(colorScheme == .dark ? Color(white: 0.24) : Color.black.opacity(0.10), lineWidth: 1)
                    }
            }
        }
    }

    private func expandedBody(now: Date) -> some View {
        let visibleLanes = Array(snapshot.lanes.prefix(6))
        let laneHeight: CGFloat = 30
        let laneSpacing: CGFloat = 8
        let glyphColumnWidth: CGFloat = 28
        let elapsed = max(15, snapshot.runtimeDuration(at: now))
        let span = max(elapsed * 1.18, 20)
        let tickCount = 4
        let gridHeight = CGFloat(visibleLanes.count) * laneHeight
            + CGFloat(max(0, visibleLanes.count - 1)) * laneSpacing

        return VStack(alignment: .leading, spacing: 10) {
            Divider().opacity(0.5)

            // Selected lane tooltip
            if let selectedID = selectedLaneID,
               let lane = visibleLanes.first(where: { $0.id == selectedID })
            {
                HStack(spacing: 6) {
                    Image(systemName: lane.symbol)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(lane.palette.color)
                    Text(lane.title)
                        .font(.caption.weight(.semibold))
                    Text("·")
                        .foregroundStyle(.tertiary)
                    Text(lane.state.rawValue.capitalized)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Text(lane.label)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(lane.palette.color.opacity(0.10), in: .capsule)
            }

            // Time ticks + swimlane Gantt chart
            HStack(alignment: .top, spacing: 8) {
                // Left glyph rail
                VStack(spacing: laneSpacing) {
                    ForEach(visibleLanes) { lane in
                        Button {
                            selectedLaneID = selectedLaneID == lane.id ? nil : lane.id
                        } label: {
                            ZStack {
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(lane.palette.color.opacity(selectedLaneID == lane.id ? 0.24 : 0.12))
                                Image(systemName: lane.symbol)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(lane.palette.color)
                            }
                            .frame(width: glyphColumnWidth, height: laneHeight)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.top, 18)

                // Timeline canvas + capsule bars
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 0) {
                        ForEach(0..<tickCount, id: \.self) { index in
                            let fraction = Double(index) / Double(tickCount - 1)
                            Text(AgentSwimlaneSnapshot.formatTick(span * fraction))
                                .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                                .foregroundStyle(.tertiary)
                                .frame(maxWidth: .infinity, alignment: index == tickCount - 1 ? .trailing : .leading)
                        }
                    }
                    .frame(height: 14)

                    GeometryReader { proxy in
                        let width = max(1, proxy.size.width)
                        let nowX = min(width, max(6, width * (elapsed / span)))
                        let positions: [String: (startX: CGFloat, endX: CGFloat, midY: CGFloat)] =
                            Dictionary(uniqueKeysWithValues: visibleLanes.enumerated().map { idx, lane in
                                let rawStart = (lane.startedAt ?? snapshot.timelineStart).timeIntervalSince(snapshot.timelineStart)
                                let clampedStart = max(0, min(span * 0.88, rawStart))
                                let defaultEnd = lane.state == .running ? elapsed : min(span, clampedStart + max(4, span * 0.22))
                                let rawEnd = lane.endedAt.map { $0.timeIntervalSince(snapshot.timelineStart) } ?? defaultEnd
                                let startX = width * (clampedStart / span)
                                let minBar = min(width - startX, 56)
                                let endX = max(startX + minBar, min(width, width * (rawEnd / span)))
                                let midY = CGFloat(idx) * (laneHeight + laneSpacing) + laneHeight / 2
                                return (lane.id, (startX, endX, midY))
                            })

                        ZStack(alignment: .topLeading) {
                            // Vertical grid lines
                            Canvas { context, size in
                                let gridColor = colorScheme == .dark
                                    ? Color.white.opacity(0.06)
                                    : Color.black.opacity(0.06)
                                for index in 0..<tickCount {
                                    let x = size.width * (CGFloat(index) / CGFloat(tickCount - 1))
                                    var path = Path()
                                    path.move(to: CGPoint(x: x, y: 0))
                                    path.addLine(to: CGPoint(x: x, y: size.height))
                                    context.stroke(path, with: .color(gridColor), lineWidth: 1)
                                }

                                // Curved handoff connectors between lanes
                                let connectorColor = Color(red: 0.22, green: 0.56, blue: 0.98).opacity(0.65)
                                for lane in visibleLanes {
                                    guard let parentID = lane.parentLaneID,
                                          let from = positions[parentID],
                                          let to = positions[lane.id]
                                    else { continue }
                                    let startPt = CGPoint(x: from.startX + min(26, (from.endX - from.startX) * 0.5), y: from.midY + laneHeight / 2)
                                    let endPt = CGPoint(x: max(2, to.startX), y: to.midY)
                                    var curve = Path()
                                    curve.move(to: startPt)
                                    let midX = startPt.x + (endPt.x - startPt.x) * 0.35
                                    curve.addCurve(
                                        to: endPt,
                                        control1: CGPoint(x: midX, y: endPt.y),
                                        control2: CGPoint(x: midX, y: endPt.y))
                                    context.stroke(curve, with: .color(connectorColor), lineWidth: 1.5)
                                    let dotRect = CGRect(x: startPt.x - 2.5, y: startPt.y - 2.5, width: 5, height: 5)
                                    context.fill(Path(ellipseIn: dotRect), with: .color(connectorColor))
                                }
                            }

                            // Capsule bars per lane
                            ForEach(visibleLanes) { lane in
                                if let pos = positions[lane.id] {
                                    let barWidth = max(24, pos.endX - pos.startX)
                                    let filledWidth = lane.state == .running
                                        ? max(6, min(barWidth, nowX - pos.startX))
                                        : barWidth
                                    Button {
                                        selectedLaneID = selectedLaneID == lane.id ? nil : lane.id
                                    } label: {
                                        ZStack(alignment: .leading) {
                                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                .fill(colorScheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.05))
                                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                .fill(lane.palette.color.opacity(colorScheme == .dark ? 0.24 : 0.16))
                                                .frame(width: filledWidth)
                                            HStack(spacing: 4) {
                                                Image(systemName: lane.symbol)
                                                    .font(.system(size: 9, weight: .semibold))
                                                    .foregroundStyle(lane.palette.color)
                                                Text(lane.label)
                                                    .font(.system(size: 10.5, weight: .medium))
                                                    .foregroundStyle(lane.palette.color)
                                                    .lineLimit(1)
                                            }
                                            .padding(.horizontal, 7)
                                        }
                                        .frame(width: barWidth, height: laneHeight - 4)
                                        .overlay {
                                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                .strokeBorder(
                                                    lane.palette.color.opacity(selectedLaneID == lane.id ? 0.8 : 0.35),
                                                    lineWidth: selectedLaneID == lane.id ? 1.5 : 1)
                                        }
                                    }
                                    .buttonStyle(.plain)
                                    .position(x: pos.startX + barWidth / 2, y: pos.midY)
                                }
                            }

                            // Vertical "now" playhead line
                            if snapshot.runningCount > 0 {
                                Rectangle()
                                    .fill(Color(red: 0.22, green: 0.56, blue: 0.98).opacity(0.85))
                                    .frame(width: 1.5, height: gridHeight + 6)
                                    .overlay(alignment: .top) {
                                        Circle()
                                            .fill(Color(red: 0.22, green: 0.56, blue: 0.98))
                                            .frame(width: 6, height: 6)
                                            .offset(y: -3)
                                    }
                                    .offset(x: nowX, y: -2)
                                    .allowsHitTesting(false)
                            }
                        }
                    }
                    .frame(height: gridHeight)
                }
            }

            if snapshot.lanes.count > visibleLanes.count {
                Text("+\(snapshot.lanes.count - visibleLanes.count) more")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.leading, glyphColumnWidth + 8)
            }

            // Compact 2×2 metadata footer
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    metaRow(label: String(localized: "Runtime"), systemImage: "clock", tint: .accentColor, value: AgentSwimlaneSnapshot.formatDuration(elapsed))
                    metaRow(label: String(localized: "Workers"), systemImage: "person.2", tint: .secondary, value: "\(snapshot.finishedCount)/\(snapshot.totalCount)")
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(alignment: .leading, spacing: 6) {
                    metaRow(
                        label: String(localized: "Handoffs"),
                        systemImage: "arrow.left.arrow.right",
                        tint: .secondary,
                        value: snapshot.handoffCount == 0 ? "0" : "\(snapshot.completedHandoffCount)/\(snapshot.handoffCount)")
                    metaRow(
                        label: String(localized: "Status"),
                        systemImage: snapshot.failedCount > 0 ? "exclamationmark.circle" : (snapshot.runningCount > 0 ? "bolt.fill" : "checkmark.circle.fill"),
                        tint: snapshot.failedCount > 0 ? .red : (snapshot.runningCount > 0 ? .orange : .green),
                        value: snapshot.failedCount > 0
                            ? "\(snapshot.failedCount) failed"
                            : (snapshot.runningCount > 0 ? "\(snapshot.runningCount) running" : String(localized: "Done")))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.top, 2)
        }
    }

    private func metaRow(label: String, systemImage: String, tint: Color, value: String) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 58, alignment: .leading)
            Image(systemName: systemImage)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(tint)
            Text(value)
                .font(.caption.weight(.medium).monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
    }
}
