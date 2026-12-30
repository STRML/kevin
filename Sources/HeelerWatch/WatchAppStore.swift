import Foundation
import Observation
import SwiftUI
import WidgetKit

enum WatchRootTab: Hashable, Sendable {
    case needsYou
    case agents
    case usage
}

struct WatchStatusBanner: Identifiable, Equatable, Sendable {
    enum Tone: Equatable, Sendable {
        case info
        case warning
        case error
        case success
    }

    let id = UUID()
    let tone: Tone
    let message: String
}

/// Watch app state backed by the App Group snapshot cache and live
/// `WatchConnectivity` updates.
@MainActor
@Observable
final class WatchAppStore {
    /// Confirmed-at staleness threshold shown in the Watch UI.
    static let staleThreshold: TimeInterval = 300
    /// Period after which a quiet connected session reloads all complications
    /// so they stay ahead of their 30-minute staleness deadline.
    static let complicationRefreshInterval: TimeInterval = 900

    private static let allWidgetKinds = [
        WatchWidgetKinds.needsYou,
        WatchWidgetKinds.agents,
        WatchWidgetKinds.usage,
        WatchWidgetKinds.usageLimits,
    ]

    private(set) var snapshot: WatchSnapshot?
    private(set) var isPhoneReachable = false
    private(set) var isSceneActive = false
    private(set) var isSyncing = false
    private(set) var inFlightAgentIDs: Set<WatchAgentID> = []
    private(set) var retryTracker = WatchCommandRetryTracker()
    private(set) var statusBanner: WatchStatusBanner?

    var uncertainAgentIDs: Set<WatchAgentID> {
        retryTracker.uncertainAgentIDs
    }

    private let sessionClient: WatchSessionClient
    private let snapshotStore: WatchSnapshotStore
    private var lastReloadedSignature: WatchComplicationSignature?
    private var lastFullTimelineReloadAt: Date?
    private var inFlightEnrichAgentIDs: Set<WatchAgentID> = []
    private var bannerDismissTask: Task<Void, Never>?

    init(
        sessionClient: WatchSessionClient = WatchSessionClient(),
        snapshotStore: WatchSnapshotStore = WatchSnapshotStore()
    ) {
        self.sessionClient = sessionClient
        self.snapshotStore = snapshotStore

        let cached = snapshotStore.read()
        self.snapshot = cached
        self.lastReloadedSignature = cached.map { WatchComplicationSignature.from($0, now: .now) }
        self.lastFullTimelineReloadAt = cached?.confirmedAt
        self.isPhoneReachable = sessionClient.isReachable

        sessionClient.setHandlers(
            onReachabilityChange: { [weak self] reachable in
                Task { @MainActor [weak self] in
                    self?.handleReachabilityChange(reachable)
                }
            },
            onSnapshotData: { [weak self] data in
                await self?.handleSnapshotData(data)
            },
            onPushMessageData: { [weak self] data in
                await self?.handlePushMessageData(data)
            })
        sessionClient.activate()
    }

    var preferredInitialTab: WatchRootTab {
        (snapshot?.attentionCount ?? 0) > 0 ? .needsYou : .agents
    }

    var actionItems: [WatchActionItem] {
        snapshot?.actionItems ?? []
    }

    var sortedAgents: [WatchAgentSummary] {
        guard let agents = snapshot?.agents else { return [] }
        return agents.enumerated()
            .sorted { lhs, rhs in
                let leftKey = (lhs.element.status.attentionRank, lhs.element.isPinned ? 0 : 1, lhs.offset)
                let rightKey = (rhs.element.status.attentionRank, rhs.element.isPinned ? 0 : 1, rhs.offset)
                return leftKey < rightKey
            }
            .map(\.element)
    }

    func actionItem(for id: WatchAgentID) -> WatchActionItem? {
        snapshot?.actionItems.first { $0.id == id }
    }

    func agent(for id: WatchAgentID) -> WatchAgentSummary? {
        snapshot?.agents.first { $0.id == id }
    }

    func isStale(at now: Date = .now) -> Bool {
        guard let confirmedAt = snapshot?.confirmedAt else { return false }
        return now.timeIntervalSince(confirmedAt) > Self.staleThreshold
    }

    func isMutating(_ agentID: WatchAgentID) -> Bool {
        inFlightAgentIDs.contains(agentID)
    }

    func isUncertain(_ agentID: WatchAgentID) -> Bool {
        retryTracker.isUncertain(agentID)
    }

    func setSceneActive(_ active: Bool) {
        isSceneActive = active
        if active, isPhoneReachable {
            Task { await refresh(enrichAgentID: nil) }
        }
    }

    func dismissBanner() {
        bannerDismissTask?.cancel()
        bannerDismissTask = nil
        statusBanner = nil
    }

    func drainWatchConnectivityBackgroundTask() async {
        await sessionClient.drainPendingContent(timeout: WatchSessionClient.drainTimeout)
    }

    // MARK: Incoming Sync

    private func handleReachabilityChange(_ reachable: Bool) {
        let becameReachable = reachable && !isPhoneReachable
        isPhoneReachable = reachable
        if becameReachable && isSceneActive {
            Task { await refresh(enrichAgentID: nil) }
        }
    }

    private func handleSnapshotData(_ data: Data) {
        guard let incoming = try? WatchSnapshotCodec.decodeSnapshot(data) else { return }
        _ = applyIncomingSnapshot(incoming)
    }

    private func handlePushMessageData(_ data: Data) {
        guard let push = try? WatchSnapshotCodec.decodePushMessage(data) else { return }
        _ = applyIncomingSnapshot(push.snapshot)
    }

    @discardableResult
    func applyIncomingSnapshot(_ incoming: WatchSnapshot, now: Date = .now) -> Bool {
        guard incoming.shouldReplace(snapshot) else { return false }

        let previousConfirmedAt = snapshot?.confirmedAt
        let previousSignature = lastReloadedSignature ?? snapshot.map {
            WatchComplicationSignature.from($0, now: now)
        }
        snapshot = incoming
        snapshotStore.write(incoming)

        if !incoming.isComplicationProjection {
            retryTracker.didReceiveFullSnapshot(confirmedAt: incoming.confirmedAt, now: now)
        }

        let newSignature = WatchComplicationSignature.from(incoming, now: now)
        let wasStale = previousConfirmedAt.map { now.timeIntervalSince($0) >= 30 * 60 } ?? true
        reloadWidgetsIfNeeded(
            previousSignature: previousSignature,
            newSignature: newSignature,
            confirmedAt: incoming.confirmedAt,
            forceAll: wasStale)
        return true
    }

    private func reloadWidgetsIfNeeded(
        previousSignature: WatchComplicationSignature?,
        newSignature: WatchComplicationSignature,
        confirmedAt: Date,
        forceAll: Bool
    ) {
        let intervalElapsed = lastFullTimelineReloadAt.map {
            confirmedAt.timeIntervalSince($0) >= Self.complicationRefreshInterval
        } ?? false
        if forceAll || intervalElapsed {
            for kind in Self.allWidgetKinds {
                WidgetCenter.shared.reloadTimelines(ofKind: kind)
            }
            lastReloadedSignature = newSignature
            lastFullTimelineReloadAt = confirmedAt
            return
        }

        let changedKinds = newSignature.changedKinds(since: previousSignature)
        if !changedKinds.isEmpty {
            for kind in changedKinds {
                WidgetCenter.shared.reloadTimelines(ofKind: kind)
            }
            lastReloadedSignature = newSignature
        }
        if lastFullTimelineReloadAt == nil {
            lastFullTimelineReloadAt = confirmedAt
        }
    }

    // MARK: Commands

    func refresh(enrichAgentID: WatchAgentID? = nil) async {
        if let enrichAgentID {
            guard !inFlightEnrichAgentIDs.contains(enrichAgentID) else { return }
            inFlightEnrichAgentIDs.insert(enrichAgentID)
        } else if isSyncing {
            return
        }

        isSyncing = true
        defer {
            if let enrichAgentID {
                inFlightEnrichAgentIDs.remove(enrichAgentID)
            }
            isSyncing = !inFlightEnrichAgentIDs.isEmpty
        }

        let requestID = UUID()
        let request = WatchCommandRequest(
            requestID: requestID,
            command: .refresh(enrichAgentID: enrichAgentID))
        let result = await sessionClient.sendCommand(request)
        handleCommandResult(result, requestID: requestID, command: request.command, targetAgentID: nil)
    }

    @discardableResult
    func performChoice(
        _ choice: WatchActionChoice,
        for item: WatchActionItem,
        fingerprint: WatchDialogFingerprint
    ) async -> WatchCommandOutcome? {
        let command = WatchCommand.performChoice(
            agentID: item.id,
            sessionToken: item.sessionToken,
            choiceID: choice.id,
            fingerprint: fingerprint)
        return await runAgentCommand(command, agentID: item.id)
    }

    @discardableResult
    func sendPrompt(_ text: String, to agentID: WatchAgentID, sessionToken: String?) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let command = WatchCommand.sendPrompt(
            agentID: agentID,
            sessionToken: sessionToken,
            text: text)
        return await runAgentCommand(command, agentID: agentID) == .ok
    }

    func stopAgent(_ agent: WatchAgentSummary) async {
        let command = WatchCommand.stopAgent(agentID: agent.id, sessionToken: agent.sessionToken)
        _ = await runAgentCommand(command, agentID: agent.id)
    }

    @discardableResult
    func dismissActionItem(_ item: WatchActionItem) async -> Bool {
        let command = WatchCommand.dismissActionItem(
            agentID: item.id, sessionToken: item.sessionToken, kind: item.kind)
        return await runAgentCommand(command, agentID: item.id) == .ok
    }

    private func runAgentCommand(_ command: WatchCommand, agentID: WatchAgentID) async -> WatchCommandOutcome? {
        guard isPhoneReachable else {
            showBanner(.warning, String(localized: "iPhone unreachable"))
            return nil
        }
        guard !inFlightAgentIDs.contains(agentID) else { return nil }
        guard !retryTracker.isUncertain(agentID) else {
            showBanner(.warning, String(localized: "Outcome unknown - check on iPhone"))
            return nil
        }

        let requestID = retryTracker.requestID(for: command, agentID: agentID, now: .now)

        inFlightAgentIDs.insert(agentID)
        defer { inFlightAgentIDs.remove(agentID) }

        let request = WatchCommandRequest(requestID: requestID, command: command)
        let result = await sessionClient.sendCommand(request)
        return handleCommandResult(result, requestID: requestID, command: command, targetAgentID: agentID)
    }

    @discardableResult
    private func handleCommandResult(
        _ result: WatchCommandSendResult,
        requestID: UUID,
        command: WatchCommand,
        targetAgentID: WatchAgentID?
    ) -> WatchCommandOutcome? {
        let timestamp = Date.now
        switch result {
        case .response(let response):
            if let snapshot = response.snapshot {
                _ = applyIncomingSnapshot(snapshot)
            }
            if let targetAgentID {
                retryTracker.recordOutcome(
                    agentID: targetAgentID, requestID: requestID, command: command,
                    outcome: response.outcome, at: timestamp)
            }
            applyOutcomeBanner(response.outcome, message: response.message)
            return response.outcome
        case .unreachable:
            isPhoneReachable = sessionClient.isReachable
            showBanner(.warning, String(localized: "iPhone unreachable"))
            return nil
        case .transportUncertain(let uncertainRequestID):
            isPhoneReachable = sessionClient.isReachable
            if let targetAgentID {
                retryTracker.recordTransportUncertain(
                    agentID: targetAgentID, requestID: uncertainRequestID, command: command, at: timestamp)
            }
            showBanner(.warning, String(localized: "Outcome unknown - check on iPhone"))
            return nil
        case .encodingFailed(let reason):
            showBanner(.error, reason)
            return nil
        }
    }

    private func applyOutcomeBanner(
        _ outcome: WatchCommandOutcome,
        message: String?
    ) {
        switch outcome {
        case .ok:
            if let message, !message.isEmpty {
                showBanner(.success, message)
            } else {
                dismissBanner()
            }
        case .sentUncertain:
            showBanner(.warning, message ?? String(localized: "Outcome unknown - check on iPhone"))
        case .stagedInComposer:
            showBanner(.info, message ?? String(localized: "Staged on iPhone"))
        case .promptChanged:
            showBanner(.warning, String(localized: "Prompt updated"))
        case .deviceLocked:
            showBanner(.warning, message ?? String(localized: "Unlock iPhone"))
        case .hostUnreachable:
            showBanner(.warning, message ?? String(localized: "Host unreachable"))
        case .failed:
            showBanner(.error, message ?? String(localized: "Action failed"))
        }
    }

    private func showBanner(_ tone: WatchStatusBanner.Tone, _ message: String) {
        bannerDismissTask?.cancel()
        let banner = WatchStatusBanner(tone: tone, message: message)
        statusBanner = banner
        if tone == .info || tone == .success {
            bannerDismissTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(5))
                guard self?.statusBanner?.id == banner.id else { return }
                self?.statusBanner = nil
            }
        }
    }
}

struct WatchConnectionStatusPill: View {
    let store: WatchAppStore

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            if !store.isPhoneReachable {
                pill(
                    icon: "iphone.slash",
                    color: WatchAgentStatus.working.mochaInk,
                    text: Text("iPhone unreachable"))
            } else if let confirmedAt = store.snapshot?.confirmedAt, store.isStale(at: context.date) {
                pill(
                    icon: "clock.badge.exclamationmark",
                    color: WatchAgentStatus.working.mochaInk,
                    text: Text("Updated \(confirmedAt, style: .relative) ago"))
            } else if store.isSyncing {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("Syncing...")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
                .accessibilityLabel("Syncing")
            }
        }
    }

    private func pill(icon: String, color: Color, text: Text) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.caption2)
            text
                .font(.caption2)
                .lineLimit(1)
        }
        .foregroundStyle(color)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct WatchBannerView: View {
    let banner: WatchStatusBanner
    let onDismiss: () -> Void

    private var tint: Color {
        switch banner.tone {
        case .info: .blue
        case .warning: WatchAgentStatus.working.mochaInk
        case .error: WatchAgentStatus.blocked.mochaInk
        case .success: WatchAgentStatus.done.mochaInk
        }
    }

    private var icon: String {
        switch banner.tone {
        case .info: "info.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.octagon.fill"
        case .success: "checkmark.circle.fill"
        }
    }

    var body: some View {
        Button(action: onDismiss) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: icon)
                    .font(.caption2)
                    .foregroundStyle(tint)
                Text(banner.message)
                    .font(.caption2)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(tint.opacity(0.18), in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(banner.message)
        .accessibilityHint("Tap to dismiss")
    }
}
