import SwiftUI

/// Lightweight, equatable snapshot of an Agent's subagents, workflows, or
/// swarm workers for the on-demand swimlane sheet.
struct AgentSwimlaneSnapshot: Equatable, Sendable {
    enum LaneState: String, Equatable, Sendable, CaseIterable {
        case running
        case waiting
        case completed
        case failed
        case stopped

        var displayLabel: String {
            switch self {
            case .running: String(localized: "Running")
            case .waiting: String(localized: "Waiting")
            case .completed: String(localized: "Completed")
            case .failed: String(localized: "Failed")
            case .stopped: String(localized: "Stopped")
            }
        }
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

    /// Nice, human-readable timeline scale whose ticks land on regular
    /// intervals (`15s`, `1m`, `5m`, `15m`, `1h`, `2h`, ...) rather than
    /// arbitrary fractions of elapsed time.
    struct TimeScale: Equatable, Sendable {
        let step: TimeInterval
        let tickCount: Int

        var span: TimeInterval { step * Double(max(1, tickCount - 1)) }

        var ticks: [TimeInterval] {
            (0..<tickCount).map { step * Double($0) }
        }

        private static let niceSteps: [TimeInterval] = [
            5, 10, 15, 30,
            60, 120, 300, 600, 900, 1_800,
            3_600, 7_200, 10_800, 14_400, 21_600, 28_800, 43_200,
            86_400, 172_800, 259_200, 604_800,
        ]

        static func forElapsed(_ elapsed: TimeInterval) -> TimeScale {
            let safeElapsed = max(0, elapsed)
            let target = max(15, safeElapsed * 1.05)
            for step in niceSteps {
                let intervals = max(3, Int(ceil(target / step)))
                if intervals <= 5 {
                    return TimeScale(step: step, tickCount: intervals + 1)
                }
            }
            let day: TimeInterval = 86_400
            let rawStepDays = max(1, Int(ceil(target / (4 * day))))
            let step = Double(rawStepDays) * day
            let intervals = max(3, Int(ceil(target / step)))
            return TimeScale(step: step, tickCount: intervals + 1)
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
        let role: String?
        let model: String?
        let taskSummary: String?
        let latestUpdate: String?
        let failureDetail: String?
        let steps: Int?
        let posts: Int?
        let toolUses: Int?
        let tokens: Int?
        let reportedDuration: TimeInterval?

        init(
            id: String,
            title: String,
            label: String,
            symbol: String,
            palette: Palette,
            state: LaneState,
            startedAt: Date?,
            endedAt: Date?,
            parentLaneID: String?,
            role: String? = nil,
            model: String? = nil,
            taskSummary: String? = nil,
            latestUpdate: String? = nil,
            failureDetail: String? = nil,
            steps: Int? = nil,
            posts: Int? = nil,
            toolUses: Int? = nil,
            tokens: Int? = nil,
            reportedDuration: TimeInterval? = nil
        ) {
            self.id = id
            self.title = title
            self.label = label
            self.symbol = symbol
            self.palette = palette
            self.state = state
            self.startedAt = startedAt
            self.endedAt = endedAt
            self.parentLaneID = parentLaneID
            self.role = role
            self.model = model
            self.taskSummary = taskSummary
            self.latestUpdate = latestUpdate
            self.failureDetail = failureDetail
            self.steps = steps
            self.posts = posts
            self.toolUses = toolUses
            self.tokens = tokens
            self.reportedDuration = reportedDuration
        }

        /// Best single summary of what this worker is doing or did.
        var activitySummary: String? {
            if let failureDetail, !failureDetail.isEmpty { return failureDetail }
            if let latestUpdate, !latestUpdate.isEmpty { return latestUpdate }
            if let taskSummary, !taskSummary.isEmpty { return taskSummary }
            return nil
        }

        func duration(at now: Date, fallbackStart: Date) -> TimeInterval? {
            if let reportedDuration, reportedDuration > 0 { return reportedDuration }
            guard let start = startedAt else { return nil }
            let end: Date
            if let endedAt {
                end = endedAt
            } else if state == .running {
                end = now
            } else {
                return nil
            }
            return max(0, end.timeIntervalSince(start))
        }
    }

    let lanes: [Lane]
    let timelineStart: Date
    let isSwarm: Bool
    let title: String?

    init(
        lanes: [Lane],
        timelineStart: Date,
        isSwarm: Bool,
        title: String? = nil
    ) {
        self.lanes = lanes
        self.timelineStart = timelineStart
        self.isSwarm = isSwarm
        self.title = title
    }

    var totalCount: Int { lanes.count }
    var runningCount: Int { lanes.count { $0.state == .running } }
    var waitingCount: Int { lanes.count { $0.state == .waiting } }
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
            ?? lanes.first(where: { $0.state == .failed })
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
        var resolvedTitle: String?

        // 1. Native swarm members (thebees / AgySwarm)
        if let swarm {
            let trimmedSwarmTitle = swarm.title.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
            let trimmedHeadline = swarm.overview?.headline.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
            resolvedTitle = trimmedSwarmTitle ?? trimmedHeadline

            let members = swarm.members.filter { !$0.isRoleWorker }
            if !members.isEmpty {
                let coordinatorID = members.first(where: \.isCoordinator)?.id
                let allBoardDates = swarm.messages.compactMap(\.timestamp).sorted()
                let earliestBoardDate = allBoardDates.first
                let messagesByAgent = Dictionary(grouping: swarm.messages, by: \.agent)
                let workstreamsByOwner: [String: AgySwarmSnapshot.NarratorOverview.Workstream] = {
                    guard let workstreams = swarm.overview?.workstreams else { return [:] }
                    var map: [String: AgySwarmSnapshot.NarratorOverview.Workstream] = [:]
                    for ws in workstreams {
                        for owner in ws.owners {
                            map[owner.lowercased()] = ws
                        }
                    }
                    return map
                }()

                for (index, member) in members.enumerated() {
                    let state: LaneState =
                        switch member.status {
                        case .working: .running
                        case .waiting: .waiting
                        case .error: .failed
                        case .killed: .completed
                        }
                    let authored = messagesByAgent[member.name] ?? []
                    let authoredNonControl = authored.filter { !$0.isControl }
                    let authoredDates = authored.compactMap(\.timestamp).sorted()
                    let briefPost = swarm.assignmentPost(for: member.name)
                    let briefDate = briefPost?.timestamp

                    let startedAt: Date? =
                        if member.isCoordinator {
                            [earliestBoardDate, authoredDates.first].compactMap { $0 }.min()
                        } else {
                            [briefDate, authoredDates.first].compactMap { $0 }.min()
                        }
                    let latestTimestamp = [authoredDates.last, briefDate].compactMap { $0 }.max()
                    let endedAt: Date? =
                        switch state {
                        case .completed, .failed, .stopped, .waiting:
                            latestTimestamp
                        case .running:
                            nil
                        }

                    let briefText = briefPost.map { Self.cleanPreview($0.singleLinePreview) }?.nonEmptyOrNil
                    let latestPostText = authoredNonControl
                        .last(where: { !$0.isBrief })
                        .map { Self.cleanPreview($0.singleLinePreview) }?
                        .nonEmptyOrNil
                    let liveActivity = member.activity?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
                    let wsNote = workstreamsByOwner[member.name.lowercased()].flatMap { ws -> String? in
                        let title = ws.title.trimmingCharacters(in: .whitespacesAndNewlines)
                        let note = ws.note.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !title.isEmpty && !note.isEmpty { return "\(title) — \(note)" }
                        return title.nonEmptyOrNil ?? note.nonEmptyOrNil
                    }
                    let latestUpdate = liveActivity ?? latestPostText ?? wsNote
                    let taskSummary = briefText ?? (member.isCoordinator ? trimmedHeadline : wsNote)
                    let failureDetail = member.failure?.detail.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
                    let symbol = member.isCoordinator ? "hexagon.fill" : "square.grid.2x2.fill"

                    lanes.append(
                        Lane(
                            id: "swarm:\(member.id)",
                            title: member.name,
                            label: member.name,
                            symbol: symbol,
                            palette: allPalettes[index % allPalettes.count],
                            state: state,
                            startedAt: startedAt,
                            endedAt: endedAt,
                            parentLaneID: member.isCoordinator ? nil : coordinatorID.map { "swarm:\($0)" },
                            role: member.role.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil,
                            model: member.displayModel,
                            taskSummary: taskSummary,
                            latestUpdate: latestUpdate,
                            failureDetail: failureDetail,
                            steps: member.steps > 0 ? member.steps : nil,
                            posts: member.posts > 0 ? member.posts : nil))
                }
            }
        }

        // 2. Background subagents, teammates, workflows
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
            let cleanTitle = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanSubtitle = item.subtitle?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
            let reported = item.reportedOutput.map { Self.cleanPreview($0) }?.nonEmptyOrNil
            let reportedDuration = item.usage?.durationMilliseconds.map { Double($0) / 1_000.0 }
            let endedAt = item.endedAt ?? (
                state != .running
                    ? item.launchedAt.flatMap { start in
                        reportedDuration.map { start.addingTimeInterval($0) }
                    } ?? item.lastActivityAt
                    : nil
            )

            let displayName: String
            let role: String?
            let taskSummary: String?
            switch item.kind {
            case .teammate:
                displayName = cleanSubtitle ?? cleanTitle
                role = String(localized: "teammate")
                taskSummary = cleanTitle == displayName ? nil : cleanTitle
            case .workflow:
                displayName = cleanTitle
                role = String(localized: "workflow")
                taskSummary = cleanSubtitle
            case .subagent, .command, .timer:
                let isGenericTitle = cleanTitle.isEmpty || cleanTitle.caseInsensitiveCompare("Subagent") == .orderedSame
                displayName = isGenericTitle ? (cleanSubtitle ?? cleanTitle) : cleanTitle
                role = cleanSubtitle
                taskSummary = (cleanTitle != displayName && !cleanTitle.isEmpty) ? cleanTitle : nil
            }

            let id = "bg:\(item.id)"
            lanes.append(
                Lane(
                    id: id,
                    title: displayName,
                    label: displayName,
                    symbol: symbol,
                    palette: allPalettes[(baseIndex + offset) % allPalettes.count],
                    state: state,
                    startedAt: item.launchedAt,
                    endedAt: endedAt,
                    parentLaneID: nil,
                    role: role,
                    model: nil,
                    taskSummary: taskSummary ?? (displayName != cleanTitle ? cleanTitle : nil),
                    latestUpdate: reported,
                    failureDetail: state == .failed ? reported : nil,
                    toolUses: item.usage?.toolUses,
                    tokens: item.usage?.tokens,
                    reportedDuration: reportedDuration))
        }

        guard !lanes.isEmpty else { return nil }
        let start = lanes.compactMap(\.startedAt).min() ?? fallbackNow
        return AgentSwimlaneSnapshot(
            lanes: lanes,
            timelineStart: start,
            isSwarm: swarm != nil && !(swarm?.members.filter { !$0.isRoleWorker }.isEmpty ?? true),
            title: resolvedTitle)
    }

    private static func cleanPreview(_ text: String) -> String {
        let singleLine = AgySwarmSnapshot.BoardMessage.singleLine(text, limit: 280)
        var words = singleLine.split(separator: " ")[...]
        while let first = words.first, first.hasPrefix("@"), first.count > 1 {
            words.removeFirst()
        }
        let cleaned = words.joined(separator: " ")
        return cleaned.isEmpty ? singleLine : cleaned
    }

    func runtimeDuration(at now: Date) -> TimeInterval {
        let end = runningCount > 0 ? now : (lanes.compactMap(\.endedAt).max() ?? now)
        return max(0, end.timeIntervalSince(timelineStart))
    }

    static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        if total < 60 { return "\(total)s" }
        let minutes = total / 60
        let secs = total % 60
        if minutes < 60 {
            return secs == 0 ? "\(minutes)m" : String(format: "%d:%02d", minutes, secs)
        }
        let hours = minutes / 60
        let remMin = minutes % 60
        if hours < 24 {
            return remMin == 0 ? "\(hours)h" : String(format: "%dh %02dm", hours, remMin)
        }
        let days = hours / 24
        let remHours = hours % 24
        return remHours == 0 ? "\(days)d" : "\(days)d \(remHours)h"
    }

    static func formatTick(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        if total == 0 { return "0" }
        if total < 60 { return "\(total)s" }
        if total < 3_600 {
            let mins = total / 60
            let secs = total % 60
            return secs == 0 ? "\(mins)m" : "\(mins)m\(secs)s"
        }
        if total < 86_400 {
            let hours = total / 3_600
            let mins = (total % 3_600) / 60
            return mins == 0 ? "\(hours)h" : "\(hours)h\(mins)m"
        }
        let days = total / 86_400
        let hours = (total % 86_400) / 3_600
        return hours == 0 ? "\(days)d" : "\(days)d\(hours)h"
    }

    static func formatTokens(_ count: Int) -> String {
        if count >= 1_000_000 { return String(format: "%.1fM tok", Double(count) / 1_000_000) }
        if count >= 1_000 { return String(format: "%.1fk tok", Double(count) / 1_000) }
        return "\(count) tok"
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

/// Sheet presenting a full, scrollable swimlane timeline and per-worker activity
/// breakdown for an Agent's subagents or swarm.
struct AgentSwimlaneSheetView: View {
    let request: AgentSwimlaneSheetRequest
    let console: ConsoleStore
    let onOpenAgent: (ConsoleAgent.ID) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var latestSnapshot: AgentSwimlaneSnapshot
    @State private var selectedDetent: PresentationDetent

    init(
        request: AgentSwimlaneSheetRequest,
        console: ConsoleStore,
        onOpenAgent: @escaping (ConsoleAgent.ID) -> Void
    ) {
        self.request = request
        self.console = console
        self.onOpenAgent = onOpenAgent
        _latestSnapshot = State(initialValue: request.fallbackSnapshot)
        _selectedDetent = State(initialValue: request.fallbackSnapshot.totalCount > 4 ? .large : .medium)
    }

    private var liveSnapshot: AgentSwimlaneSnapshot? {
        console.swimlane(for: request.agent.id)
    }

    private var displayedSnapshot: AgentSwimlaneSnapshot {
        liveSnapshot ?? latestSnapshot
    }

    private var sheetTitle: String {
        let agentTitle = request.agent.agent.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !agentTitle.isEmpty,
           agentTitle.caseInsensitiveCompare(request.agent.agent.kind) != .orderedSame
        {
            return agentTitle
        }
        if let workspace = request.agent.workspaceLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
           !workspace.isEmpty
        {
            return "\(workspace) · \(request.agent.agent.displayName)"
        }
        return request.agent.agent.displayName
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    AgentSwimlaneCardView(
                        snapshot: displayedSnapshot,
                        startsExpanded: true,
                        allowsCollapse: false,
                        showsAllWorkers: true)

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
            .navigationTitle(sheetTitle)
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
        .presentationDetents([.medium, .large], selection: $selectedDetent)
        .presentationDragIndicator(.visible)
    }
}

/// Swimlane timeline card showing a clean snapped-interval Gantt chart,
/// status filters, selected worker inspector, and a complete per-worker
/// activity breakdown so every worker and its task are visible at a glance.
struct AgentSwimlaneCardView: View {
    private enum LaneFilter: String, CaseIterable, Identifiable {
        case all
        case active
        case completed
        case failed

        var id: String { rawValue }
    }

    let snapshot: AgentSwimlaneSnapshot
    let allowsCollapse: Bool
    let showsAllWorkers: Bool
    @State private var isExpanded: Bool
    @State private var selectedLaneID: String?
    @State private var activeFilter: LaneFilter = .all
    @State private var expandedDetailLaneIDs: Set<String> = []
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    init(
        snapshot: AgentSwimlaneSnapshot,
        startsExpanded: Bool = false,
        allowsCollapse: Bool = true,
        showsAllWorkers: Bool = false
    ) {
        self.snapshot = snapshot
        self.allowsCollapse = allowsCollapse
        self.showsAllWorkers = showsAllWorkers
        _isExpanded = State(initialValue: startsExpanded)
        _selectedLaneID = State(initialValue: snapshot.activeLane?.id)
    }

    var body: some View {
        Group {
            if snapshot.runningCount > 0 && scenePhase == .active {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    contentBody(now: context.date)
                }
            } else {
                contentBody(now: Date())
            }
        }
        .onChange(of: snapshot.lanes) { _, lanes in
            if let selectedLaneID, !lanes.contains(where: { $0.id == selectedLaneID }) {
                self.selectedLaneID = snapshot.activeLane?.id
            } else if selectedLaneID == nil {
                selectedLaneID = snapshot.activeLane?.id
            }
        }
    }

    private func contentBody(now: Date) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 10) {
                if allowsCollapse {
                    Button {
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.28, extraBounce: 0.04)) {
                            isExpanded.toggle()
                        }
                    } label: {
                        collapsedHeader(now: now)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                } else {
                    collapsedHeader(now: now)
                }

                if isExpanded || !allowsCollapse {
                    timelineContent(now: now)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 12)
            .background(cardBackground, in: .rect(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(cardBorder, lineWidth: 1)
            }

            if (isExpanded || !allowsCollapse), showsAllWorkers {
                workerListSection(now: now)
            }
        }
    }

    private var cardBackground: Color {
        colorScheme == .dark ? Color.white.opacity(0.045) : Color.black.opacity(0.03)
    }

    private var cardBorder: Color {
        colorScheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.08)
    }

    private var filteredLanes: [AgentSwimlaneSnapshot.Lane] {
        switch activeFilter {
        case .all:
            snapshot.lanes
        case .active:
            snapshot.lanes.filter { $0.state == .running || $0.state == .waiting }
        case .completed:
            snapshot.lanes.filter { $0.state == .completed || $0.state == .stopped }
        case .failed:
            snapshot.lanes.filter { $0.state == .failed }
        }
    }

    private var availableFilters: [(filter: LaneFilter, label: String, count: Int)] {
        let activeCount = snapshot.runningCount + snapshot.waitingCount
        let doneCount = snapshot.lanes.count { $0.state == .completed || $0.state == .stopped }
        var items: [(LaneFilter, String, Int)] = [(.all, String(localized: "All"), snapshot.totalCount)]
        if activeCount > 0 { items.append((.active, String(localized: "Active"), activeCount)) }
        if doneCount > 0 { items.append((.completed, String(localized: "Done"), doneCount)) }
        if snapshot.failedCount > 0 { items.append((.failed, String(localized: "Failed"), snapshot.failedCount)) }
        return items
    }

    private func collapsedHeader(now: Date) -> some View {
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

            if let title = snapshot.title, !title.isEmpty {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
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
                    Text(AgentSwimlaneSnapshot.formatDuration(snapshot.runtimeDuration(at: now)))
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

    private func timelineContent(now: Date) -> some View {
        let lanesToShow = showsAllWorkers ? filteredLanes : Array(filteredLanes.prefix(6))
        let laneHeight: CGFloat = 28
        let laneSpacing: CGFloat = 6
        let labelColumnWidth: CGFloat = 104
        let elapsed = max(1, snapshot.runtimeDuration(at: now))
        let scale = AgentSwimlaneSnapshot.TimeScale.forElapsed(elapsed)
        let span = scale.span
        let ticks = scale.ticks
        let gridHeight = CGFloat(lanesToShow.count) * laneHeight
            + CGFloat(max(0, lanesToShow.count - 1)) * laneSpacing
        let selectedLane = lanesToShow.first(where: { $0.id == selectedLaneID })
            ?? lanesToShow.first
            ?? snapshot.lanes.first(where: { $0.id == selectedLaneID })

        return VStack(alignment: .leading, spacing: 10) {
            Divider().opacity(0.5)

            // Status filter pills when multiple categories exist
            if showsAllWorkers, availableFilters.count > 2 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(availableFilters, id: \.filter) { item in
                            let isSelected = activeFilter == item.filter
                            Button {
                                activeFilter = item.filter
                            } label: {
                                HStack(spacing: 4) {
                                    Text(item.label)
                                    Text("\(item.count)")
                                        .monospacedDigit()
                                        .foregroundStyle(isSelected ? .primary : .secondary)
                                }
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(
                                    isSelected
                                        ? Color.accentColor.opacity(colorScheme == .dark ? 0.26 : 0.16)
                                        : (colorScheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.05)),
                                    in: .capsule)
                                .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            // Gantt timeline (left name rail + right aligned snapped-tick canvas)
            HStack(alignment: .top, spacing: 8) {
                // Left worker name rail
                VStack(alignment: .leading, spacing: laneSpacing) {
                    ForEach(lanesToShow) { lane in
                        let isSelected = selectedLaneID == lane.id
                        Button {
                            selectedLaneID = lane.id
                        } label: {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(stateColor(for: lane))
                                    .frame(width: 6, height: 6)
                                Text(lane.title)
                                    .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                                    .foregroundStyle(isSelected ? .primary : .secondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 6)
                            .frame(width: labelColumnWidth, height: laneHeight)
                            .background(
                                isSelected
                                    ? lane.palette.color.opacity(colorScheme == .dark ? 0.20 : 0.14)
                                    : Color.clear,
                                in: .rect(cornerRadius: 7, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.top, 18)

                // Right snapped time axis + Gantt bars
                VStack(alignment: .leading, spacing: 4) {
                    // Exact pixel-aligned axis ticks matching grid lines
                    GeometryReader { proxy in
                        let width = max(1, proxy.size.width)
                        ZStack(alignment: .topLeading) {
                            ForEach(Array(ticks.enumerated()), id: \.offset) { index, tick in
                                let fraction = span > 0 ? CGFloat(tick / span) : 0
                                let label = AgentSwimlaneSnapshot.formatTick(tick)
                                let isFirst = index == 0
                                let isLast = index == ticks.count - 1
                                if isFirst {
                                    Text(label)
                                        .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                } else if isLast {
                                    Text(label)
                                        .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                        .frame(maxWidth: .infinity, alignment: .trailing)
                                } else {
                                    Text(label)
                                        .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                        .fixedSize()
                                        .position(x: width * fraction, y: 7)
                                }
                            }
                        }
                    }
                    .frame(height: 14)

                    GeometryReader { proxy in
                        let width = max(1, proxy.size.width)
                        let nowX = min(width, max(2, width * CGFloat(elapsed / span)))
                        let positions: [String: (startX: CGFloat, endX: CGFloat, midY: CGFloat, duration: TimeInterval?)] =
                            Dictionary(uniqueKeysWithValues: lanesToShow.enumerated().map { idx, lane in
                                let rawStart = (lane.startedAt ?? snapshot.timelineStart)
                                    .timeIntervalSince(snapshot.timelineStart)
                                let clampedStart = max(0, min(span * 0.94, rawStart))
                                let laneDuration = lane.duration(at: now, fallbackStart: snapshot.timelineStart)
                                let rawEnd: TimeInterval
                                if lane.state == .running {
                                    rawEnd = max(clampedStart, elapsed)
                                } else if let ended = lane.endedAt {
                                    rawEnd = max(clampedStart, ended.timeIntervalSince(snapshot.timelineStart))
                                } else if let laneDuration {
                                    rawEnd = clampedStart + laneDuration
                                } else {
                                    rawEnd = min(span, clampedStart + max(2, span * 0.06))
                                }
                                let startX = width * CGFloat(clampedStart / span)
                                let minBar: CGFloat = min(width - startX, 18)
                                let endX = max(startX + minBar, min(width, width * CGFloat(rawEnd / span)))
                                let midY = CGFloat(idx) * (laneHeight + laneSpacing) + laneHeight / 2
                                return (lane.id, (startX, endX, midY, laneDuration))
                            })

                        ZStack(alignment: .topLeading) {
                            // Vertical snapped grid lines + subtle parent-to-child connectors behind bars
                            Canvas { context, size in
                                let gridColor = colorScheme == .dark
                                    ? Color.white.opacity(0.07)
                                    : Color.black.opacity(0.07)
                                for tick in ticks {
                                    let x = size.width * CGFloat(tick / span)
                                    var path = Path()
                                    path.move(to: CGPoint(x: x, y: 0))
                                    path.addLine(to: CGPoint(x: x, y: size.height))
                                    context.stroke(path, with: .color(gridColor), lineWidth: 1)
                                }

                                // Subtle handoff connectors behind bars
                                let connectorColor = Color(red: 0.22, green: 0.56, blue: 0.98).opacity(0.26)
                                for lane in lanesToShow {
                                    guard let parentID = lane.parentLaneID,
                                          let from = positions[parentID],
                                          let to = positions[lane.id]
                                    else { continue }
                                    let anchorX = min(from.endX - 4, max(from.startX + 6, to.startX))
                                    let startPt = CGPoint(x: anchorX, y: from.midY + (laneHeight - 6) / 2)
                                    let endPt = CGPoint(x: max(2, to.startX), y: to.midY)
                                    var curve = Path()
                                    curve.move(to: startPt)
                                    let controlY = endPt.y
                                    curve.addCurve(
                                        to: endPt,
                                        control1: CGPoint(x: startPt.x, y: controlY),
                                        control2: CGPoint(x: startPt.x, y: controlY))
                                    context.stroke(curve, with: .color(connectorColor), lineWidth: 1)
                                }
                            }

                            // Capsule bars per lane
                            ForEach(lanesToShow) { lane in
                                if let pos = positions[lane.id] {
                                    let barWidth = max(14, pos.endX - pos.startX)
                                    let isSelected = selectedLaneID == lane.id
                                    let durationLabel: String? =
                                        if lane.state == .running {
                                            pos.duration.map(AgentSwimlaneSnapshot.formatDuration) ?? String(localized: "live")
                                        } else {
                                            pos.duration.flatMap { $0 >= 1 ? AgentSwimlaneSnapshot.formatDuration($0) : nil }
                                        }

                                    Button {
                                        selectedLaneID = lane.id
                                    } label: {
                                        ZStack(alignment: .leading) {
                                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                .fill(lane.palette.color.opacity(
                                                    colorScheme == .dark
                                                        ? (isSelected ? 0.34 : 0.22)
                                                        : (isSelected ? 0.24 : 0.15)))
                                            if let durationLabel, barWidth >= 42 {
                                                Text(durationLabel)
                                                    .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                                                    .foregroundStyle(lane.palette.color)
                                                    .lineLimit(1)
                                                    .padding(.horizontal, 6)
                                            }
                                        }
                                        .frame(width: barWidth, height: laneHeight - 6)
                                        .overlay {
                                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                .strokeBorder(
                                                    lane.palette.color.opacity(isSelected ? 0.9 : 0.4),
                                                    lineWidth: isSelected ? 1.5 : 1)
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
                                    .frame(width: 1.5, height: gridHeight + 4)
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
                    .frame(height: max(laneHeight, gridHeight))
                }
            }

            if !showsAllWorkers, filteredLanes.count > lanesToShow.count {
                Text("+\(filteredLanes.count - lanesToShow.count) more")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.leading, labelColumnWidth + 8)
            }

            // Selected lane inspector (shows full details of what this worker is doing / did)
            if let lane = selectedLane {
                selectedLaneInspector(lane, now: now)
            }

            // Compact 2×2 metadata footer
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    metaRow(
                        label: String(localized: "Runtime"),
                        systemImage: "clock",
                        tint: .accentColor,
                        value: AgentSwimlaneSnapshot.formatDuration(elapsed))
                    metaRow(
                        label: String(localized: "Workers"),
                        systemImage: "person.2",
                        tint: .secondary,
                        value: "\(snapshot.finishedCount)/\(snapshot.totalCount)")
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(alignment: .leading, spacing: 6) {
                    metaRow(
                        label: String(localized: "Handoffs"),
                        systemImage: "arrow.left.arrow.right",
                        tint: .secondary,
                        value: snapshot.handoffCount == 0
                            ? "0"
                            : "\(snapshot.completedHandoffCount)/\(snapshot.handoffCount)")
                    metaRow(
                        label: String(localized: "Status"),
                        systemImage: snapshot.failedCount > 0
                            ? "exclamationmark.circle"
                            : (snapshot.runningCount > 0 ? "bolt.fill" : "checkmark.circle.fill"),
                        tint: snapshot.failedCount > 0
                            ? .red
                            : (snapshot.runningCount > 0 ? .orange : .green),
                        value: snapshot.failedCount > 0
                            ? "\(snapshot.failedCount) failed"
                            : (snapshot.runningCount > 0
                                ? "\(snapshot.runningCount) running"
                                : String(localized: "Done")))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.top, 2)
        }
    }

    private func selectedLaneInspector(_ lane: AgentSwimlaneSnapshot.Lane, now: Date) -> some View {
        let startOffset = lane.startedAt.map { max(0, $0.timeIntervalSince(snapshot.timelineStart)) }
        let duration = lane.duration(at: now, fallbackStart: snapshot.timelineStart)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: lane.symbol)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(lane.palette.color)
                Text(lane.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                statePill(for: lane)
                Spacer(minLength: 4)
                if let duration {
                    Text(AgentSwimlaneSnapshot.formatDuration(duration))
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            // Secondary metadata chips (model, role, start offset, steps/posts/tools/tokens)
            let chips = metadataChips(for: lane, startOffset: startOffset)
            if !chips.isEmpty {
                Text(chips.joined(separator: " · "))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .lineLimit(2)
            }

            if let failure = lane.failureDetail, !failure.isEmpty {
                Text(failure)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .lineLimit(4)
            } else if let latest = lane.latestUpdate, !latest.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text(lane.state == .running ? String(localized: "NOW") : String(localized: "LATEST"))
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.tertiary)
                    Text(latest)
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .lineLimit(4)
                }
            }

            if let task = lane.taskSummary, !task.isEmpty, task != lane.latestUpdate {
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(localized: "TASK"))
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.tertiary)
                    Text(task)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .lineLimit(4)
                }
            }

            if lane.activitySummary == nil {
                Text(String(localized: "No status update recorded yet."))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            lane.palette.color.opacity(colorScheme == .dark ? 0.11 : 0.08),
            in: .rect(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(lane.palette.color.opacity(0.28), lineWidth: 1)
        }
    }

    private func workerListSection(now: Date) -> some View {
        let lanes = filteredLanes
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(String(localized: "Workers"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(lanes.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 4)

            VStack(spacing: 8) {
                ForEach(lanes) { lane in
                    workerRow(lane, now: now)
                }
            }
        }
    }

    private func workerRow(_ lane: AgentSwimlaneSnapshot.Lane, now: Date) -> some View {
        let isSelected = selectedLaneID == lane.id
        let isDetailExpanded = expandedDetailLaneIDs.contains(lane.id)
        let duration = lane.duration(at: now, fallbackStart: snapshot.timelineStart)
        let startOffset = lane.startedAt.map { max(0, $0.timeIntervalSince(snapshot.timelineStart)) }
        let chips = metadataChips(for: lane, startOffset: startOffset)

        return Button {
            selectedLaneID = lane.id
            if isDetailExpanded {
                expandedDetailLaneIDs.remove(lane.id)
            } else {
                expandedDetailLaneIDs.insert(lane.id)
            }
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 7) {
                    Circle()
                        .fill(lane.palette.color)
                        .frame(width: 8, height: 8)
                    Text(lane.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    statePill(for: lane)
                    Spacer(minLength: 4)
                    if let duration {
                        Text(AgentSwimlaneSnapshot.formatDuration(duration))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Image(systemName: isDetailExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }

                if !chips.isEmpty {
                    Text(chips.joined(separator: " · "))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }

                if let summary = lane.activitySummary {
                    Text(summary)
                        .font(.caption)
                        .foregroundStyle(lane.failureDetail != nil ? .red : .secondary)
                        .lineLimit(isDetailExpanded ? 8 : 2)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(String(localized: "No status update recorded yet"))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }

                if isDetailExpanded,
                   let task = lane.taskSummary, !task.isEmpty,
                   task != lane.activitySummary
                {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(localized: "TASK"))
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.tertiary)
                        Text(task)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, 2)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(cardBackground, in: .rect(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        isSelected ? lane.palette.color.opacity(0.6) : cardBorder,
                        lineWidth: isSelected ? 1.5 : 1)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    private func metadataChips(
        for lane: AgentSwimlaneSnapshot.Lane,
        startOffset: TimeInterval?
    ) -> [String] {
        var parts: [String] = []
        if let role = lane.role,
           role.caseInsensitiveCompare(lane.title) != .orderedSame,
           role.caseInsensitiveCompare("worker") != .orderedSame
        {
            parts.append(role)
        }
        if let model = lane.model { parts.append(model) }
        if let startOffset, startOffset >= 1 {
            parts.append("+\(AgentSwimlaneSnapshot.formatDuration(startOffset))")
        }
        if let steps = lane.steps { parts.append("\(steps) steps") }
        if let posts = lane.posts { parts.append("\(posts) posts") }
        if let tools = lane.toolUses, tools > 0 { parts.append("\(tools) tools") }
        if let tokens = lane.tokens, tokens > 0 { parts.append(AgentSwimlaneSnapshot.formatTokens(tokens)) }
        return parts
    }

    private func stateColor(for lane: AgentSwimlaneSnapshot.Lane) -> Color {
        switch lane.state {
        case .running: Color(red: 0.22, green: 0.56, blue: 0.98)
        case .waiting: .orange
        case .completed: Color(red: 0.16, green: 0.76, blue: 0.49)
        case .failed: .red
        case .stopped: .secondary
        }
    }

    private func statePill(for lane: AgentSwimlaneSnapshot.Lane) -> some View {
        let tint = stateColor(for: lane)
        return Text(lane.state.displayLabel)
            .font(.system(size: 9.5, weight: .semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.16), in: .capsule)
            .foregroundStyle(tint)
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
