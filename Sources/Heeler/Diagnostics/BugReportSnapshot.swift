import Foundation
import UIKit

/// Captures the app's base window before presenting the Report Bug sheet so
/// neither the `+` context menu overlay nor the report sheet enters the shot.
@MainActor
enum BugReportScreenshot {
    static func captureKeyWindowPNG(maxScale: CGFloat = 2.0, afterScreenUpdates: Bool = false) -> Data? {
        guard let window = activeNormalWindow() else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = min(window.screen.scale, maxScale)
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(bounds: window.bounds, format: format)
        let image = renderer.image { ctx in
            if !window.drawHierarchy(in: window.bounds, afterScreenUpdates: afterScreenUpdates) {
                window.layer.render(in: ctx.cgContext)
            }
        }
        return image.pngData()
    }

    /// Waits for SwiftUI/UIKit's `+` context menu to finish dismissing before
    /// capturing the key window so the menu overlay never occludes the bug
    /// report screenshot.
    static func captureKeyWindowAfterMenuDismissalPNG(
        maxScale: CGFloat = 2.0,
        maxWait: Duration = .milliseconds(550)
    ) async -> Data? {
        // Give UIKit a beat to begin the menu dismissal animation.
        try? await Task.sleep(for: .milliseconds(140))
        let deadline = ContinuousClock.now + maxWait
        while ContinuousClock.now < deadline, let window = activeNormalWindow(), hasVisibleMenuOverlay(in: window) {
            try? await Task.sleep(for: .milliseconds(30))
        }
        // Let the final fade-out frame commit before snapshotting.
        try? await Task.sleep(for: .milliseconds(50))
        return captureKeyWindowPNG(maxScale: maxScale, afterScreenUpdates: true)
    }

    private static func activeNormalWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first(where: { $0.activationState == .foregroundActive })
            ?? scenes.first(where: { $0.activationState == .foregroundInactive })
            ?? scenes.first
        guard let scene = activeScene else { return nil }
        let normalWindows = scene.windows.filter {
            $0.windowLevel == .normal && !$0.isHidden && $0.alpha > 0.01 && !$0.bounds.isEmpty
        }
        return normalWindows.first(where: \.isKeyWindow) ?? normalWindows.last
    }

    private static func hasVisibleMenuOverlay(in view: UIView) -> Bool {
        guard !view.isHidden, view.alpha > 0.01 else { return false }
        let className = NSStringFromClass(type(of: view))
        if className.contains("ContextMenu") || className.contains("MenuPlatter") {
            return true
        }
        for subview in view.subviews {
            if hasVisibleMenuOverlay(in: subview) { return true }
        }
        return false
    }
}

/// Sanitized, complete snapshot of Kevin's live in-memory state at the moment the
/// user invokes Report Bug. Never carries SSH private keys, passwords,
/// passphrases, notification keys, or raw Host environment variable values.
struct BugReportAppState: Codable, Sendable, Equatable {
    struct AppInfo: Codable, Sendable, Equatable {
        let version: String
        let build: String
        let bundleID: String
        let sourceRevision: String
        let osVersion: String
        let deviceModel: String
        let systemName: String
        let thermalState: String
        let lowPowerMode: Bool
        let activeScreen: String
        let activeSurface: String
        let windowWidth: Int?
        let windowHeight: Int?
        let interfaceStyle: String?
    }

    struct MemoryInfo: Codable, Sendable, Equatable {
        let footprintMB: Double
        let availableMB: Double
        let share: Double?
    }

    struct SpanInfo: Codable, Sendable, Equatable {
        let name: String
        let ms: Double?
        let at: Double
    }

    struct ChatBreadcrumbInfo: Codable, Sendable, Equatable {
        let owner: String
        let program: String
        let entries: Int
        let bytesRead: UInt64
    }

    struct ChatEntryPreview: Codable, Sendable, Equatable {
        let id: String
        let kind: String
        let summary: String
    }

    struct ActiveChatInfo: Codable, Sendable, Equatable {
        let program: String
        let phase: String
        let transcriptPath: String?
        let isVisible: Bool
        let isReadingSavedCopy: Bool
        let isFromCache: Bool
        let conversationGeneration: Int
        let followGeneration: Int
        let entryCount: Int
        let readOffset: UInt64
        let olderState: String
        let readFailure: String?
        let sessionConcern: String?
        let blockedContent: String
        let blockedDelivery: String?
        let hasHeadsUp: Bool
        let screenExcerpt: String?
        let recentEntries: [ChatEntryPreview]
    }

    struct ActiveComposerInfo: Codable, Sendable, Equatable {
        let draftPreview: String
        let draftLength: Int
        let imageAttachmentCount: Int
        let isConnectionAvailable: Bool
        let pendingMessageCount: Int
        let latestFailure: String?
        let notice: String?
        let isStopping: Bool
    }

    struct ActiveContextInfo: Codable, Sendable, Equatable {
        let hostID: String
        let hostName: String
        let backend: String?
        let serverKind: String?
        let paneID: String
        let workspaceID: String
        let workspaceLabel: String?
        let tabID: String
        let tabLabel: String?
        let agentName: String
        let agentKind: String
        let agentStatus: String
        let cwd: String
        let repoName: String?
        let checkoutPath: String?
        let isSavedChat: Bool
        let coreID: String?
        let chat: ActiveChatInfo?
        let composer: ActiveComposerInfo?
    }

    struct HostInfo: Codable, Sendable, Equatable {
        let id: String
        let name: String
        let serverKind: String
        let serverLabel: String?
        let sessionName: String
        let authMethod: String
        let routeCount: Int
        let activeRouteID: String?
        let status: String
        let latencyMs: Double?
        let connectionGeneration: UInt64
        let platform: String?
        let kernel: String?
        let coreID: String?
        let awaitingSnapshot: Bool
        let awaitingFreshSnapshot: Bool
        let syncError: String?
        let standingFailure: String?
        let capabilities: [String]
        let workspaceCount: Int
        let agentCount: Int
        let terminalCount: Int
    }

    struct HostIssueInfo: Codable, Sendable, Equatable {
        let id: String
        let hostName: String
        let summary: String
    }

    struct WorkspaceInfo: Codable, Sendable, Equatable {
        let hostID: String
        let id: String
        let label: String
        let checkoutPath: String?
        let launchDirectory: String?
    }

    struct AgentInfo: Codable, Sendable, Equatable {
        let hostID: String
        let hostName: String
        let paneID: String
        let workspaceID: String
        let workspaceLabel: String?
        let name: String
        let kind: String
        let status: String
        let cwd: String
        let repoName: String?
        let backend: String?
        let isSavedChat: Bool
        let isPinned: Bool
        let hasAttention: Bool
    }

    struct TerminalInfo: Codable, Sendable, Equatable {
        let hostID: String
        let paneID: String
        let workspaceID: String
        let title: String
        let cwd: String
        let program: String
    }

    struct DiagnosticsInfo: Codable, Sendable, Equatable {
        let crashReportCount: Int
        let crashReportSummaries: [String]
        let remoteLogStreamEnabled: Bool
        let remoteLogStreamStatus: String
        let remoteLogStreamTargetHostID: String?
    }

    struct SettingsInfo: Codable, Sendable, Equatable {
        let displayDensity: String
        let remoteLogIncludeOSLog: Bool
        let bugReportMatchQuery: String
        let bugReportDefaultKind: String
    }

    let capturedAt: String
    let app: AppInfo
    let memory: MemoryInfo
    let chatBreadcrumb: ChatBreadcrumbInfo?
    let recentSpans: [SpanInfo]
    let activeContext: ActiveContextInfo?
    let hosts: [HostInfo]
    let hostIssues: [HostIssueInfo]
    let workspaces: [WorkspaceInfo]
    let agents: [AgentInfo]
    let terminals: [TerminalInfo]
    let actionQueueCount: Int
    let diagnostics: DiagnosticsInfo
    let settings: SettingsInfo
}

/// Complete, self-contained bug report bundle ready to upload to a Host.
struct BugReportBundle: Sendable, Equatable {
    struct CrashAttachment: Sendable, Equatable {
        let fileName: String
        let data: Data
    }

    struct PhotoAttachment: Sendable, Equatable {
        let fileName: String
        let data: Data
    }

    let id: String
    let capturedAt: Date
    let userNote: String
    let appState: BugReportAppState
    let appStateJSON: Data
    let recentLogsJSONL: Data
    let screenshotPNG: Data?
    let extraPhotos: [PhotoAttachment]
    let crashReports: [CrashAttachment]

    init(
        id: String,
        capturedAt: Date,
        userNote: String,
        appState: BugReportAppState,
        appStateJSON: Data,
        recentLogsJSONL: Data,
        screenshotPNG: Data?,
        extraPhotos: [PhotoAttachment] = [],
        crashReports: [CrashAttachment]
    ) {
        self.id = id
        self.capturedAt = capturedAt
        self.userNote = userNote
        self.appState = appState
        self.appStateJSON = appStateJSON
        self.recentLogsJSONL = recentLogsJSONL
        self.screenshotPNG = screenshotPNG
        self.extraPhotos = extraPhotos
        self.crashReports = crashReports
    }

    /// Renders `report.md` with exact absolute Host paths once the remote folder
    /// is known.
    func renderMarkdown(remoteFolder: String) -> String {
        var lines: [String] = []
        lines.append("# Kevin iOS Bug Report (`\(id)`)")
        lines.append("")
        lines.append("- **Captured:** \(appState.capturedAt)")
        lines.append("- **App:** Kevin \(appState.app.version) (\(appState.app.build)) · \(appState.app.osVersion) · \(appState.app.deviceModel)")
        if !appState.app.sourceRevision.isEmpty {
            lines.append("- **Revision:** `\(appState.app.sourceRevision)`")
        }
        if let ctx = appState.activeContext {
            let location = [ctx.hostName, ctx.workspaceLabel, ctx.agentName]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: " / ")
            lines.append("- **Active Agent:** \(location) (`\(ctx.agentKind)`, status=`\(ctx.agentStatus)`, backend=`\(ctx.backend ?? "unknown")`)")
            if !ctx.cwd.isEmpty {
                lines.append("- **Active CWD:** `\(ctx.cwd)`")
            }
            if let chat = ctx.chat {
                lines.append("- **Active Chat:** program=`\(chat.program)`, phase=`\(chat.phase)`, entries=\(chat.entryCount), blocked=`\(chat.blockedContent)`")
                if let failure = chat.readFailure {
                    lines.append("- **Chat Read Failure:** \(failure)")
                }
            }
        }
        lines.append("- **Surface / Screen:** `\(appState.app.activeSurface)` / `\(appState.app.activeScreen)`")
        lines.append(String(format: "- **Memory:** %.1f MB used / %.1f MB available", appState.memory.footprintMB, appState.memory.availableMB))
        lines.append("")
        lines.append("## User Note")
        lines.append("")
        let trimmedNote = userNote.trimmingCharacters(in: .whitespacesAndNewlines)
        lines.append(trimmedNote.isEmpty ? "_(No note provided)_" : trimmedNote)
        lines.append("")
        lines.append("## Attached Artifacts")
        lines.append("")
        if screenshotPNG != nil {
            lines.append("- **Screenshot:** `\(remoteFolder)/screenshot.png`")
        }
        for (index, photo) in extraPhotos.enumerated() {
            lines.append("- **Attached Photo \(index + 1):** `\(remoteFolder)/\(photo.fileName)`")
        }
        lines.append("- **Full App State JSON:** `\(remoteFolder)/app-state.json`")
        if !recentLogsJSONL.isEmpty {
            lines.append("- **Recent App & OS Logs (NDJSON):** `\(remoteFolder)/recent-logs.jsonl` (\(recentLogsJSONL.count) bytes)")
        }
        if !crashReports.isEmpty {
            lines.append("- **Crash/Hang Reports:** `\(remoteFolder)/crashes/` (\(crashReports.count) files)")
            for crash in crashReports {
                lines.append("  - `\(remoteFolder)/crashes/\(crash.fileName)`")
            }
        }
        if let screenExcerpt = appState.activeContext?.chat?.screenExcerpt, !screenExcerpt.isEmpty {
            lines.append("")
            lines.append("## Active Terminal Screen Excerpt")
            lines.append("")
            lines.append("```text")
            lines.append(screenExcerpt)
            lines.append("```")
        }
        if !appState.hostIssues.isEmpty {
            lines.append("")
            lines.append("## Host Issues")
            lines.append("")
            for issue in appState.hostIssues {
                lines.append("- **\(issue.hostName):** \(issue.summary)")
            }
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }

    /// Concise, actionable prompt sent to the coding Agent investigating the bug.
    /// Deliberately non-localized because a coding agent consumes it (ADR 0041).
    func renderAgentPrompt(remoteFolder: String) -> String {
        let trimmedNote = userNote.trimmingCharacters(in: .whitespacesAndNewlines)
        var lines: [String] = []
        lines.append("Bug report captured from Kevin iOS (\(appState.app.version) build \(appState.app.build)):")
        if !trimmedNote.isEmpty {
            lines.append("")
            lines.append("> \(trimmedNote.replacingOccurrences(of: "\n", with: "\n> "))")
        }
        lines.append("")
        lines.append("Files saved on this machine:")
        if screenshotPNG != nil {
            lines.append("- Screenshot: \(remoteFolder)/screenshot.png")
        }
        for (index, photo) in extraPhotos.enumerated() {
            lines.append("- Attached photo \(index + 1): \(remoteFolder)/\(photo.fileName)")
        }
        lines.append("- Report summary: \(remoteFolder)/report.md")
        lines.append("- Full app state: \(remoteFolder)/app-state.json")
        if !recentLogsJSONL.isEmpty {
            lines.append("- Recent logs: \(remoteFolder)/recent-logs.jsonl")
        }
        if !crashReports.isEmpty {
            lines.append("- Crash reports: \(remoteFolder)/crashes/")
        }
        lines.append("")
        lines.append("Please inspect the screenshot, report summary, app state, and logs to diagnose the issue in this codebase and propose or implement a fix.")
        return lines.joined(separator: "\n")
    }
}

/// Captures `BugReportAppState` and assembles a `BugReportBundle` from live app stores.
@MainActor
enum BugReportBuilder {
    static func makeReportID(date: Date = Date(), suffix: String? = nil) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let stamp = String(
            format: "%04d%02d%02d-%02d%02d%02d",
            c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
        let shortID = suffix ?? String(UUID().uuidString.lowercased().prefix(6))
        return "\(stamp)-\(shortID)"
    }

    static func captureState(
        activeAgent: ConsoleAgent?,
        console: ConsoleStore,
        hosts: [Host],
        session: AgentComposerSession? = nil,
        diagnostics: DiagnosticsStore = .shared,
        bugSettings: BugReportSettings = .shared,
        now: Date = Date(),
        screenExcerpt: String? = nil
    ) -> BugReportAppState {
        let bundle = Bundle.main
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        let sourceRevision = bundle.object(forInfoDictionaryKey: "HeelerSourceRevision") as? String ?? ""
        let device = UIDevice.current
        let processInfo = ProcessInfo.processInfo

        let keyWindow = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })?
            .windows.first(where: { $0.windowLevel == .normal && !$0.isHidden })
        let styleLabel: String? = keyWindow.map {
            switch $0.traitCollection.userInterfaceStyle {
            case .dark: "dark"
            case .light: "light"
            default: "unspecified"
            }
        }

        let appInfo = BugReportAppState.AppInfo(
            version: version,
            build: build,
            bundleID: bundle.bundleIdentifier ?? AppIdentity.bundleID,
            sourceRevision: sourceRevision,
            osVersion: processInfo.operatingSystemVersionString,
            deviceModel: device.model,
            systemName: device.systemName,
            thermalState: thermalStateLabel(processInfo.thermalState),
            lowPowerMode: processInfo.isLowPowerModeEnabled,
            activeScreen: HangContext.get(),
            activeSurface: DiagnosticsBreadcrumbs.surface,
            windowWidth: keyWindow.map { Int($0.bounds.width.rounded()) },
            windowHeight: keyWindow.map { Int($0.bounds.height.rounded()) },
            interfaceStyle: styleLabel)

        let mem = MemoryReading.read()
        let memoryInfo = BugReportAppState.MemoryInfo(
            footprintMB: (mem.footprintMB * 10).rounded() / 10,
            availableMB: (mem.availableMB * 10).rounded() / 10,
            share: mem.share.map { ($0 * 1000).rounded() / 1000 })

        let chatBreadcrumb = DiagnosticsBreadcrumbs.chat.map {
            BugReportAppState.ChatBreadcrumbInfo(
                owner: $0.owner, program: $0.program, entries: $0.entries, bytesRead: $0.bytesRead)
        }
        let spans = RecentSpans.entries.map {
            BugReportAppState.SpanInfo(name: $0.name, ms: $0.milliseconds, at: $0.at)
        }

        let activeContext = activeAgent.map { agent in
            captureActiveContext(
                agent: agent,
                console: console,
                hosts: hosts,
                session: session,
                screenExcerpt: screenExcerpt)
        }

        let hostInfos: [BugReportAppState.HostInfo] = hosts.map { host in
            let status = console.hostStatuses[host.id]
            let latencyMs: Double? = console.hostLatencies[host.id].map { duration in
                let comps = duration.components
                return (Double(comps.seconds) * 1000.0 + Double(comps.attoseconds) / 1e15).rounded()
            }
            let caps = console.capabilities(for: host.id)
            return BugReportAppState.HostInfo(
                id: host.id.uuidString,
                name: host.hostName,
                serverKind: host.serverKind.rawValue,
                serverLabel: host.serverLabel,
                sessionName: host.sessionName,
                authMethod: host.authMethod.rawValue,
                routeCount: host.routes.count,
                activeRouteID: console.hostRouteIDs[host.id]?.uuidString,
                status: status.map(String.init(describing:)) ?? "unknown",
                latencyMs: latencyMs,
                connectionGeneration: console.hostConnectionGenerations[host.id] ?? 0,
                platform: console.hostPlatforms[host.id].map(String.init(describing:)),
                kernel: console.hostCoreKernels[host.id],
                coreID: console.hostCores[host.id],
                awaitingSnapshot: console.hostsAwaitingSnapshot.contains(host.id),
                awaitingFreshSnapshot: console.hostsAwaitingFreshSnapshot.contains(host.id),
                syncError: console.hostSyncErrors[host.id],
                standingFailure: console.hostStandingFailures[host.id].map { $0.presentation.message },
                capabilities: capabilityFlags(caps),
                workspaceCount: console.workspaces(for: host.id).count,
                agentCount: console.agents.filter { $0.hostID == host.id }.count,
                terminalCount: console.terminals.filter { $0.hostID == host.id }.count)
        }

        let hostIssues: [BugReportAppState.HostIssueInfo] = console.hostIssues.map { issue in
            BugReportAppState.HostIssueInfo(
                id: issue.id.uuidString,
                hostName: issue.hostName,
                summary: issue.message)
        }

        let workspaces: [BugReportAppState.WorkspaceInfo] = console.workspacesByHost
            .sorted { $0.key.uuidString < $1.key.uuidString }
            .flatMap { hostID, list in
                list.map { ws in
                    BugReportAppState.WorkspaceInfo(
                        hostID: hostID.uuidString,
                        id: ws.id,
                        label: ws.label,
                        checkoutPath: ws.checkoutPath,
                        launchDirectory: ws.launchDirectory)
                }
            }

        let agents: [BugReportAppState.AgentInfo] = console.agents.map { item in
            BugReportAppState.AgentInfo(
                hostID: item.hostID.uuidString,
                hostName: item.hostName,
                paneID: item.agent.paneID,
                workspaceID: item.agent.workspaceID,
                workspaceLabel: item.workspaceLabel,
                name: item.agent.displayName,
                kind: item.agent.kind,
                status: item.agent.status.rawValue,
                cwd: item.agent.cwd,
                repoName: item.repoName,
                backend: item.backend?.rawValue,
                isSavedChat: console.isSavedChat(item.id),
                isPinned: console.pins.isPinned(hostID: item.hostID, paneID: item.agent.paneID),
                hasAttention: console.attentionAgentIDs.contains(item.id))
        }

        let terminals: [BugReportAppState.TerminalInfo] = console.terminals.map { item in
            BugReportAppState.TerminalInfo(
                hostID: item.hostID.uuidString,
                paneID: item.paneID,
                workspaceID: item.workspaceID,
                title: item.displayTitle,
                cwd: item.cwd,
                program: item.agentKind ?? item.pane.displayAgent ?? "")
        }

        let streamer = console.remoteLogStreamer
        let diagnosticsInfo = BugReportAppState.DiagnosticsInfo(
            crashReportCount: diagnostics.reports.count,
            crashReportSummaries: diagnostics.reports.prefix(10).map { "\($0.kind.rawValue): \($0.headline)" },
            remoteLogStreamEnabled: streamer.settings.isEnabled,
            remoteLogStreamStatus: String(describing: streamer.status),
            remoteLogStreamTargetHostID: streamer.settings.targetHostID?.uuidString)

        let densityRaw = UserDefaults.standard.string(forKey: AgentDisplayDensity.key) ?? AgentDisplayDensity.defaultValue.rawValue
        let settingsInfo = BugReportAppState.SettingsInfo(
            displayDensity: densityRaw,
            remoteLogIncludeOSLog: streamer.settings.includeOSLog,
            bugReportMatchQuery: bugSettings.sessionMatchQuery,
            bugReportDefaultKind: bugSettings.defaultAgentKind.rawValue)

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        return BugReportAppState(
            capturedAt: formatter.string(from: now),
            app: appInfo,
            memory: memoryInfo,
            chatBreadcrumb: chatBreadcrumb,
            recentSpans: spans,
            activeContext: activeContext,
            hosts: hostInfos,
            hostIssues: hostIssues,
            workspaces: workspaces,
            agents: agents,
            terminals: terminals,
            actionQueueCount: console.actionQueueBadgeCount,
            diagnostics: diagnosticsInfo,
            settings: settingsInfo)
    }

    static func buildBundle(
        userNote: String,
        appState: BugReportAppState,
        screenshotPNG: Data?,
        extraPhotos: [BugReportBundle.PhotoAttachment] = [],
        spool: AppLogSpool = .shared,
        diagnostics: DiagnosticsStore = .shared,
        includeOSLog: Bool = true,
        now: Date = Date(),
        idSuffix: String? = nil
    ) async -> BugReportBundle {
        if includeOSLog {
            let harvester = AppOSLogHarvester()
            await harvester.harvest(into: spool)
        }
        await spool.flushToDisk()
        let logsData = await spool.recentTailData(maxBytes: 256 * 1024)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let stateJSON = (try? encoder.encode(appState)) ?? Data("{}".utf8)

        let crashAttachments = diagnostics.reports.prefix(5).map {
            BugReportBundle.CrashAttachment(fileName: $0.hostFileName, data: $0.file)
        }

        return BugReportBundle(
            id: makeReportID(date: now, suffix: idSuffix),
            capturedAt: now,
            userNote: userNote,
            appState: appState,
            appStateJSON: stateJSON,
            recentLogsJSONL: logsData,
            screenshotPNG: screenshotPNG,
            extraPhotos: extraPhotos,
            crashReports: crashAttachments)
    }

    // MARK: - Private helpers

    private static func captureActiveContext(
        agent: ConsoleAgent,
        console: ConsoleStore,
        hosts: [Host],
        session: AgentComposerSession?,
        screenExcerpt: String?
    ) -> BugReportAppState.ActiveContextInfo {
        let host = hosts.first(where: { $0.id == agent.hostID })
        let chatInfo: BugReportAppState.ActiveChatInfo?
        if let program = console.chatProgram(for: agent),
            let chat = console.chatStore(for: agent, program: program)
        {
            let conv = chat.conversation
            let (phaseLabel, transcriptPath): (String, String?) = switch conv.phase {
            case .locating: ("locating", nil)
            case .following(let path): ("following", path)
            case .unavailable(let reason): ("unavailable(\(reason.title))", nil)
            }
            let blockedLabel: String = switch chat.blocked.content {
            case .none: "none"
            case .card(let card): "card(\(String(describing: card.dialog)))"
            case .generic(let generic): "generic(\(generic.rows.count) rows)"
            case .unreadable: "unreadable"
            }
            let recentEntries = conv.transcript.entries.suffix(12).map(summarizeEntry)
            chatInfo = BugReportAppState.ActiveChatInfo(
                program: program.rawValue,
                phase: phaseLabel,
                transcriptPath: transcriptPath,
                isVisible: chat.isVisible,
                isReadingSavedCopy: chat.isReadingSavedCopy,
                isFromCache: conv.isFromCache,
                conversationGeneration: chat.conversationGeneration,
                followGeneration: chat.followGeneration,
                entryCount: conv.transcript.entries.count,
                readOffset: conv.readOffset,
                olderState: String(describing: conv.older),
                readFailure: conv.readFailure.map { $0.presentation.message },
                sessionConcern: chat.sessionConcern.map(String.init(describing:)),
                blockedContent: blockedLabel,
                blockedDelivery: chat.blocked.delivery.map { String(describing: $0.phase) },
                hasHeadsUp: chat.blocked.headsUp != nil,
                screenExcerpt: screenExcerpt,
                recentEntries: recentEntries)
        } else {
            chatInfo = nil
        }

        let composerInfo: BugReportAppState.ActiveComposerInfo?
        if let composer = session?.composer {
            let draft = composer.draft
            let latestFailure = composer.messages.last(where: {
                if case .failed = $0.state { return true }
                return false
            }).flatMap { msg -> String? in
                if case .failed(let detail) = msg.state { return detail }
                return nil
            }
            composerInfo = BugReportAppState.ActiveComposerInfo(
                draftPreview: String(draft.prefix(2000)),
                draftLength: draft.count,
                imageAttachmentCount: composer.imageAttachments.count,
                isConnectionAvailable: composer.isConnectionAvailable,
                pendingMessageCount: composer.messages.count,
                latestFailure: latestFailure,
                notice: composer.notice.map { $0.refusal.message },
                isStopping: composer.stop.isStopping)
        } else {
            composerInfo = nil
        }

        return BugReportAppState.ActiveContextInfo(
            hostID: agent.hostID.uuidString,
            hostName: agent.hostName,
            backend: agent.backend?.rawValue,
            serverKind: host?.serverKind.rawValue,
            paneID: agent.agent.paneID,
            workspaceID: agent.agent.workspaceID,
            workspaceLabel: agent.workspaceLabel,
            tabID: agent.agent.tabID,
            tabLabel: agent.tabLabel,
            agentName: agent.agent.displayName,
            agentKind: agent.agent.kind,
            agentStatus: agent.agent.status.rawValue,
            cwd: agent.agent.cwd,
            repoName: agent.repoName,
            checkoutPath: agent.checkoutPath,
            isSavedChat: console.isSavedChat(agent.id),
            coreID: console.hostCores[agent.hostID],
            chat: chatInfo,
            composer: composerInfo)
    }

    private static func summarizeEntry(_ entry: ChatEntry) -> BugReportAppState.ChatEntryPreview {
        let clip: (String) -> String = { text in
            let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return clean.count > 400 ? String(clean.prefix(400)) + "…" : clean
        }
        switch entry.content {
        case .user(let msg):
            return .init(id: entry.id.rawValue, kind: "user", summary: clip(msg.text))
        case .assistant(let msg):
            return .init(id: entry.id.rawValue, kind: "assistant", summary: clip(msg.text))
        case .reasoning(let r):
            return .init(id: entry.id.rawValue, kind: "reasoning", summary: clip(r.text))
        case .tool(let t):
            return .init(id: entry.id.rawValue, kind: "tool", summary: "\(t.name) (\(t.status.rawValue))")
        case .plan(let p):
            return .init(id: entry.id.rawValue, kind: "plan", summary: clip(p.filePath ?? p.text))
        case .questions(let q):
            return .init(id: entry.id.rawValue, kind: "questions", summary: "\(q.questions.count) question(s)")
        case .notice(let n):
            let detail = n.detail.map { " - \($0)" } ?? ""
            return .init(id: entry.id.rawValue, kind: "notice", summary: clip("\(n.title)\(detail)"))
        case .divider(let d):
            return .init(id: entry.id.rawValue, kind: "divider", summary: clip(d.detail ?? d.kind.rawValue))
        }
    }

    private static func capabilityFlags(_ caps: HostCapabilities) -> [String] {
        var flags: [String] = []
        if caps.startsAgents { flags.append("startsAgents") }
        if caps.uploads { flags.append("uploads") }
        if caps.worktrees { flags.append("worktrees") }
        if caps.movesPanes { flags.append("movesPanes") }
        if caps.copiesPaneID { flags.append("copiesPaneID") }
        if caps.isNativeWindowsCore { flags.append("windowsCore") }
        if caps.isNativeWindowsTUI { flags.append("windowsTUI") }
        return flags
    }

    private static func thermalStateLabel(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }
}
