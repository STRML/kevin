import Foundation
import QuartzCore

/// The stages between tapping a notification and a current Chat, each timed
/// from the tap.
struct ChatOpenTimeline: Equatable {
    enum Stage: String, CaseIterable, Sendable {
        case sceneActive
        case routed
        case hostUsable
        case shown
        case restored
        case agentRefreshed
        case read
        case firstLayout
        case current
    }

    private(set) var agent: ConsoleAgent.ID?
    private var tapAt: CFTimeInterval = 0
    private var ended = false
    private(set) var stages: [Stage] = []

    mutating func tap(_ agent: ConsoleAgent.ID, at time: CFTimeInterval) {
        self = ChatOpenTimeline()
        self.agent = agent
        tapAt = time
    }

    /// Milliseconds since the tap, the first time a stage is marked for the
    /// tapped Agent; nil for anything else.
    mutating func mark(_ stage: Stage, agent: ConsoleAgent.ID, at time: CFTimeInterval) -> Double? {
        guard self.agent == agent, !ended, !stages.contains(stage) else { return nil }
        stages.append(stage)
        if stage == .current { ended = true }
        return ((time - tapAt) * 100_000).rounded() / 100
    }
}

/// Writes `ChatOpenTimeline` marks to the perf trace as `open.<stage>`
/// events, with the milliseconds since the tap.
@MainActor
enum ChatOpenTrace {
    private static var timeline = ChatOpenTimeline()

    static func tap(_ agent: ConsoleAgent.ID, at time: CFTimeInterval = CACurrentMediaTime()) {
        guard PerfTrace.isEnabled else { return }
        timeline.tap(agent, at: time)
        PerfTrace.event("open.tap", "pane=\(agent.paneID)")
    }

    static func mark(_ stage: ChatOpenTimeline.Stage, _ agent: ConsoleAgent.ID) {
        guard PerfTrace.isEnabled,
            let ms = timeline.mark(stage, agent: agent, at: CACurrentMediaTime())
        else { return }
        PerfTrace.event("open.stage", "stage=\(stage.rawValue) ms=\(ms) pane=\(agent.paneID)")
    }

    static func mark(_ stage: ChatOpenTimeline.Stage, host: Host.ID) {
        guard PerfTrace.isEnabled, let agent = timeline.agent, agent.hostID == host else { return }
        mark(stage, agent)
    }
}
