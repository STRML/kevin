import Foundation
import Observation

/// Uploaded bug report locations on the destination Host.
struct UploadedBugReport: Equatable, Sendable {
    let folderPath: String
    let reportPath: String
    let screenshotPath: String?
    let extraPhotoPaths: [String]
    let appStatePath: String
    let logsPath: String?

    init(
        folderPath: String,
        reportPath: String,
        screenshotPath: String?,
        extraPhotoPaths: [String] = [],
        appStatePath: String,
        logsPath: String?
    ) {
        self.folderPath = folderPath
        self.reportPath = reportPath
        self.screenshotPath = screenshotPath
        self.extraPhotoPaths = extraPhotoPaths
        self.appStatePath = appStatePath
        self.logsPath = logsPath
    }
}

/// An extra photo attached by the user in the Report Bug sheet.
struct BugReportPhotoAttachment: Identifiable, Equatable, Sendable {
    let id: UUID
    let data: Data
    let fileExtension: String

    init(id: UUID = UUID(), data: Data, fileExtension: String = "jpg") {
        self.id = id
        self.data = data
        self.fileExtension = fileExtension
    }
}

/// How the bug report should be delivered after the bundle is written to the
/// chosen Host.
enum BugReportDeliveryMode: Hashable, Sendable {
    /// Send directly to an existing live Agent on the target Host.
    case existingAgent(ConsoleAgent.ID)
    /// Start a new Agent in the matching `kevin` workspace (or create a new
    /// workspace for `kevin` if none exists) and send the report there.
    case createSession
    /// Upload the bundle files to `~/.kevin/bug-reports/<id>/` without
    /// messaging an Agent.
    case saveFilesOnly
}

/// Outcome of sending the bug report prompt to the chosen (or newly created) Agent.
enum BugReportAgentDeliveryOutcome: Equatable, Sendable {
    /// Prompt was submitted directly to the Agent.
    case sent(ConsoleAgent.ID)
    /// Prompt left the device but the Host did not confirm receipt; not re-sent.
    case sentUncertain(ConsoleAgent.ID)
    /// Direct send was refused (e.g. input box busy or blocked), so the prompt
    /// was staged in the Agent's Composer draft instead.
    case stagedInComposer(ConsoleAgent.ID, reason: String)
    /// Bundle was saved to disk on the Host without messaging an Agent.
    case savedFilesOnly
}

/// Result shown when a Bug Report finishes uploading and delivering.
struct BugReportResult: Equatable, Sendable {
    let hostID: Host.ID
    let hostName: String
    let uploaded: UploadedBugReport
    let delivery: BugReportAgentDeliveryOutcome
}

/// Pure, testable target-host and `kevin` session matcher.
enum BugReportTargetResolver {
    /// Candidate directories probed when creating a new `kevin` workspace on a
    /// Host with no open `kevin` workspace and no saved custom directory.
    static let defaultCandidateRelativePaths = [
        "git/oss/kevin",
        "git/kevin",
        "src/kevin",
        "code/kevin",
        "projects/kevin",
        "Developer/kevin",
        "kevin",
    ]

    /// Selects the best default Host:
    /// 1. Remembered `preferredHostID` if connected
    /// 2. Remote Log Stream target host if connected
    /// 3. Any connected Host that already has a live Agent or Workspace matching `query`
    /// 4. Any connected cmux (macOS desktop) Host
    /// 5. First connected Host, else `preferredHostID`, else first catalog Host
    static func resolveDefaultHost(
        hosts: [Host],
        connectedHostIDs: Set<Host.ID>,
        agents: [ConsoleAgent],
        workspacesByHost: [Host.ID: [ConsoleWorkspace]],
        preferredHostID: Host.ID?,
        remoteLogHostID: Host.ID?,
        query: String = BugReportSettings.defaultSessionMatchQuery
    ) -> Host.ID? {
        if let preferredHostID,
            connectedHostIDs.contains(preferredHostID),
            hosts.contains(where: { $0.id == preferredHostID })
        {
            return preferredHostID
        }
        if let remoteLogHostID,
            connectedHostIDs.contains(remoteLogHostID),
            hosts.contains(where: { $0.id == remoteLogHostID })
        {
            return remoteLogHostID
        }
        let connected = hosts.filter { connectedHostIDs.contains($0.id) }
        if let hostWithSession = connected.first(where: { host in
            !matchingAgents(on: host.id, agents: agents, query: query).isEmpty
                || matchingWorkspace(on: host.id, workspaces: workspacesByHost[host.id] ?? [], query: query) != nil
        }) {
            return hostWithSession.id
        }
        if let macHost = connected.first(where: { $0.serverKind == .cmux }) {
            return macHost.id
        }
        if let firstConnected = connected.first {
            return firstConnected.id
        }
        if let preferredHostID, hosts.contains(where: { $0.id == preferredHostID }) {
            return preferredHostID
        }
        return hosts.first?.id
    }

    /// Live Agents on `hostID` matching `query` (e.g. `"kevin"`, plus `"heeler"`
    /// alias when searching for `"kevin"`), ranked with exact workspace/repo
    /// matches first.
    static func matchingAgents(
        on hostID: Host.ID,
        agents: [ConsoleAgent],
        query: String = BugReportSettings.defaultSessionMatchQuery,
        savedAgentIDs: Set<ConsoleAgent.ID> = []
    ) -> [ConsoleAgent] {
        let tokens = matchTokens(for: query)
        guard !tokens.isEmpty else { return [] }
        let scored: [(agent: ConsoleAgent, score: Int)] = agents.compactMap { agent in
            guard agent.hostID == hostID, !savedAgentIDs.contains(agent.id) else { return nil }
            let score = matchScore(for: agent, tokens: tokens)
            guard score > 0 else { return nil }
            return (agent, score)
        }
        return scored
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return (lhs.agent.snapshotOrder ?? Int.max) < (rhs.agent.snapshotOrder ?? Int.max)
            }
            .map(\.agent)
    }

    /// Matching Workspace on `hostID` for `query`.
    static func matchingWorkspace(
        on hostID: Host.ID,
        workspaces: [ConsoleWorkspace],
        query: String = BugReportSettings.defaultSessionMatchQuery
    ) -> ConsoleWorkspace? {
        let tokens = matchTokens(for: query)
        guard !tokens.isEmpty else { return nil }
        return workspaces
            .compactMap { ws -> (ConsoleWorkspace, Int)? in
                let score = workspaceScore(ws, tokens: tokens)
                return score > 0 ? (ws, score) : nil
            }
            .sorted { lhs, rhs in
                if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
                return lhs.0.order < rhs.0.order
            }
            .first?.0
    }

    /// Default delivery mode on `hostID`:
    /// - If a matching live `kevin` Agent exists, target it directly (even if
    ///   currently Working, per user preference).
    /// - Else if the Host can start Agents, default to `.createSession`.
    /// - Else `.saveFilesOnly`.
    static func defaultDeliveryMode(
        on hostID: Host.ID,
        agents: [ConsoleAgent],
        savedAgentIDs: Set<ConsoleAgent.ID>,
        canStartAgents: Bool,
        query: String = BugReportSettings.defaultSessionMatchQuery
    ) -> BugReportDeliveryMode {
        let matches = matchingAgents(on: hostID, agents: agents, query: query, savedAgentIDs: savedAgentIDs)
        if let best = matches.first {
            return .existingAgent(best.id)
        }
        return canStartAgents ? .createSession : .saveFilesOnly
    }

    // MARK: - Scoring helpers

    private static func matchTokens(for query: String) -> [String] {
        let cleaned = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleaned.isEmpty else { return [] }
        if cleaned == "kevin" {
            return ["kevin", "heeler"]
        }
        return [cleaned]
    }

    private static func pathBasename(_ path: String?) -> String {
        guard let path, !path.isEmpty else { return "" }
        return (path as NSString).lastPathComponent.lowercased()
    }

    private static func matchScore(for agent: ConsoleAgent, tokens: [String]) -> Int {
        let repo = agent.repoName?.lowercased() ?? ""
        let checkoutBase = pathBasename(agent.checkoutPath)
        let cwdBase = pathBasename(agent.agent.cwd)
        let wsLabel = agent.workspaceLabel?.lowercased() ?? ""
        let name = agent.agent.displayName.lowercased()

        for (index, token) in tokens.enumerated() {
            let primaryBonus = index == 0 ? 10 : 0
            if repo == token || checkoutBase == token { return 100 + primaryBonus }
            if wsLabel == token || cwdBase == token { return 90 + primaryBonus }
            if wsLabel.contains(token) || name.contains(token) { return 60 + primaryBonus }
            if agent.agent.cwd.lowercased().contains("/\(token)") { return 50 + primaryBonus }
        }
        return 0
    }

    private static func workspaceScore(_ workspace: ConsoleWorkspace, tokens: [String]) -> Int {
        let label = workspace.label.lowercased()
        let checkoutBase = pathBasename(workspace.checkoutPath)
        let launchBase = pathBasename(workspace.launchDirectory)
        for (index, token) in tokens.enumerated() {
            let primaryBonus = index == 0 ? 10 : 0
            if checkoutBase == token || launchBase == token { return 100 + primaryBonus }
            if label == token { return 90 + primaryBonus }
            if label.contains(token) { return 60 + primaryBonus }
        }
        return 0
    }
}

/// Uploads a `BugReportBundle` to `~/.kevin/bug-reports/<id>/` over `HostServices`.
enum BugReportUploader {
    static let baseFolderComponents = [".kevin", "bug-reports"]

    static func upload(
        _ bundle: BugReportBundle,
        using services: any HostServices
    ) async throws -> UploadedBugReport {
        let home = try await services.hostHomeDirectory()
        var current = home
        for component in baseFolderComponents {
            current += "/\(component)"
            try await services.createHostFolder(path: current)
        }
        let reportFolder = "\(current)/\(bundle.id)"
        try await services.createHostFolder(path: reportFolder)

        var screenshotPath: String?
        if let png = bundle.screenshotPNG, !png.isEmpty {
            let path = "\(reportFolder)/screenshot.png"
            try await services.replaceHostTextFile(path: path, expected: nil, contents: png)
            screenshotPath = path
        }

        var extraPhotoPaths: [String] = []
        for photo in bundle.extraPhotos where !photo.data.isEmpty {
            let path = "\(reportFolder)/\(photo.fileName)"
            try await services.replaceHostTextFile(path: path, expected: nil, contents: photo.data)
            extraPhotoPaths.append(path)
        }

        let appStatePath = "\(reportFolder)/app-state.json"
        try await services.replaceHostTextFile(path: appStatePath, expected: nil, contents: bundle.appStateJSON)

        var logsPath: String?
        if !bundle.recentLogsJSONL.isEmpty {
            let path = "\(reportFolder)/recent-logs.jsonl"
            try await services.replaceHostTextFile(path: path, expected: nil, contents: bundle.recentLogsJSONL)
            logsPath = path
        }

        if !bundle.crashReports.isEmpty {
            let crashFolder = "\(reportFolder)/crashes"
            try await services.createHostFolder(path: crashFolder)
            for crash in bundle.crashReports {
                let path = "\(crashFolder)/\(crash.fileName)"
                try await services.replaceHostTextFile(path: path, expected: nil, contents: crash.data)
            }
        }

        let reportPath = "\(reportFolder)/report.md"
        let markdown = bundle.renderMarkdown(remoteFolder: reportFolder)
        try await services.replaceHostTextFile(path: reportPath, expected: nil, contents: Data(markdown.utf8))

        return UploadedBugReport(
            folderPath: reportFolder,
            reportPath: reportPath,
            screenshotPath: screenshotPath,
            extraPhotoPaths: extraPhotoPaths,
            appStatePath: appStatePath,
            logsPath: logsPath)
    }

    /// Resolves the directory to open a new `kevin` workspace in when no
    /// matching workspace is currently listed on the Host.
    static func resolveNewSessionDirectory(
        configuredDirectory: String,
        using services: any HostServices
    ) async throws -> String {
        let home = try await services.hostHomeDirectory()
        let trimmed = configuredDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            if trimmed == "~" { return home }
            if trimmed.hasPrefix("~/") {
                return home + String(trimmed.dropFirst())
            }
            return trimmed
        }
        for relative in BugReportTargetResolver.defaultCandidateRelativePaths {
            let candidate = "\(home)/\(relative)"
            if let status = try? await services.fileStatus(atPath: candidate), status.kind == .directory {
                return candidate
            }
        }
        return home
    }
}

/// Request carrying the pre-captured screenshot and app state into the Report Bug sheet.
struct BugReportRequest: Identifiable, Sendable {
    let id = UUID()
    let activeAgent: ConsoleAgent?
    let screenshotPNG: Data?
    let appState: BugReportAppState
}

/// Drives the Report Bug sheet: host & delivery target selection, bundle
/// building, upload, optional Kevin session creation, and auto-send.
@MainActor
@Observable
final class BugReportStore {
    enum Phase: Equatable {
        case composing
        case sending(String)
        case completed(BugReportResult)
        case failed(String)
    }

    static let maxExtraPhotos = 10

    let request: BugReportRequest
    var note: String = ""
    var includeScreenshot: Bool
    var extraPhotos: [BugReportPhotoAttachment] = []
    var selectedHostID: Host.ID?
    var deliveryMode: BugReportDeliveryMode = .saveFilesOnly
    var newSessionKind: SupportedAgentKind
    var newSessionDirectory: String
    private(set) var phase: Phase = .composing

    @ObservationIgnored let settings: BugReportSettings
    @ObservationIgnored private let spool: AppLogSpool
    @ObservationIgnored private let diagnostics: DiagnosticsStore
    @ObservationIgnored private let hosts: [Host]
    @ObservationIgnored private let connectedHostIDs: Set<Host.ID>
    @ObservationIgnored private let agents: [ConsoleAgent]
    @ObservationIgnored private let savedAgentIDs: Set<ConsoleAgent.ID>
    @ObservationIgnored private let workspacesByHost: [Host.ID: [ConsoleWorkspace]]
    @ObservationIgnored private let canStartAgentsForHost: (Host.ID) -> Bool
    @ObservationIgnored private let uploadBundle: (Host.ID, BugReportBundle) async throws -> UploadedBugReport
    @ObservationIgnored private let resolveCreateDirectory: (Host.ID, String) async throws -> String
    @ObservationIgnored private let launchSession: (Host.ID, ConsoleWorkspace?, String, SupportedAgentKind) async throws -> ConsoleAgent.ID
    @ObservationIgnored private let deliverPrompt: (String, ConsoleAgent.ID) async -> BugReportAgentDeliveryOutcome
    @ObservationIgnored private let includeOSLog: Bool
    @ObservationIgnored private var sendTask: Task<Void, Never>?

    init(
        request: BugReportRequest,
        hosts: [Host],
        connectedHostIDs: Set<Host.ID>,
        agents: [ConsoleAgent],
        savedAgentIDs: Set<ConsoleAgent.ID>,
        workspacesByHost: [Host.ID: [ConsoleWorkspace]],
        remoteLogHostID: Host.ID?,
        canStartAgentsForHost: @escaping (Host.ID) -> Bool,
        uploadBundle: @escaping (Host.ID, BugReportBundle) async throws -> UploadedBugReport,
        resolveCreateDirectory: @escaping (Host.ID, String) async throws -> String,
        launchSession: @escaping (Host.ID, ConsoleWorkspace?, String, SupportedAgentKind) async throws -> ConsoleAgent.ID,
        deliverPrompt: @escaping (String, ConsoleAgent.ID) async -> BugReportAgentDeliveryOutcome,
        settings: BugReportSettings = .shared,
        spool: AppLogSpool = .shared,
        diagnostics: DiagnosticsStore = .shared,
        includeOSLog: Bool = true
    ) {
        self.request = request
        self.hosts = hosts
        self.connectedHostIDs = connectedHostIDs
        self.agents = agents
        self.savedAgentIDs = savedAgentIDs
        self.workspacesByHost = workspacesByHost
        self.canStartAgentsForHost = canStartAgentsForHost
        self.uploadBundle = uploadBundle
        self.resolveCreateDirectory = resolveCreateDirectory
        self.launchSession = launchSession
        self.deliverPrompt = deliverPrompt
        self.settings = settings
        self.spool = spool
        self.diagnostics = diagnostics
        self.includeOSLog = includeOSLog
        self.includeScreenshot = settings.includeScreenshot && request.screenshotPNG != nil
        self.newSessionKind = settings.defaultAgentKind
        self.newSessionDirectory = settings.createDirectory

        let initialHost = BugReportTargetResolver.resolveDefaultHost(
            hosts: hosts,
            connectedHostIDs: connectedHostIDs,
            agents: agents,
            workspacesByHost: workspacesByHost,
            preferredHostID: settings.preferredHostID,
            remoteLogHostID: remoteLogHostID,
            query: settings.sessionMatchQuery)
        self.selectedHostID = initialHost
        refreshDeliveryModeForSelectedHost()
    }

    var isSending: Bool {
        if case .sending = phase { return true }
        return false
    }

    var isSelectedHostConnected: Bool {
        guard let selectedHostID else { return false }
        return connectedHostIDs.contains(selectedHostID)
    }

    var selectedHost: Host? {
        guard let selectedHostID else { return nil }
        return hosts.first(where: { $0.id == selectedHostID })
    }

    var selectedHostCanStartAgents: Bool {
        guard let selectedHostID else { return false }
        return canStartAgentsForHost(selectedHostID)
    }

    var matchingKevinAgents: [ConsoleAgent] {
        guard let selectedHostID else { return [] }
        return BugReportTargetResolver.matchingAgents(
            on: selectedHostID,
            agents: agents,
            query: settings.sessionMatchQuery,
            savedAgentIDs: savedAgentIDs)
    }

    var otherLiveAgentsOnSelectedHost: [ConsoleAgent] {
        guard let selectedHostID else { return [] }
        let matchedIDs = Set(matchingKevinAgents.map(\.id))
        return agents.filter {
            $0.hostID == selectedHostID && !savedAgentIDs.contains($0.id) && !matchedIDs.contains($0.id)
        }
    }

    var matchingKevinWorkspace: ConsoleWorkspace? {
        guard let selectedHostID else { return nil }
        return BugReportTargetResolver.matchingWorkspace(
            on: selectedHostID,
            workspaces: workspacesByHost[selectedHostID] ?? [],
            query: settings.sessionMatchQuery)
    }

    var canSubmit: Bool {
        !isSending && selectedHostID != nil && isSelectedHostConnected
    }

    var remainingPhotoSlots: Int {
        max(0, Self.maxExtraPhotos - extraPhotos.count)
    }

    func appendPhoto(_ photo: BugReportPhotoAttachment) {
        guard extraPhotos.count < Self.maxExtraPhotos, !photo.data.isEmpty else { return }
        extraPhotos.append(photo)
    }

    func removePhoto(id: UUID) {
        extraPhotos.removeAll { $0.id == id }
    }

    func selectHost(_ hostID: Host.ID?) {
        guard selectedHostID != hostID else { return }
        selectedHostID = hostID
        refreshDeliveryModeForSelectedHost()
    }

    func refreshDeliveryModeForSelectedHost() {
        guard let selectedHostID else {
            deliveryMode = .saveFilesOnly
            return
        }
        deliveryMode = BugReportTargetResolver.defaultDeliveryMode(
            on: selectedHostID,
            agents: agents,
            savedAgentIDs: savedAgentIDs,
            canStartAgents: canStartAgentsForHost(selectedHostID),
            query: settings.sessionMatchQuery)
    }

    func cancel() {
        sendTask?.cancel()
        sendTask = nil
    }

    func submit() async {
        guard let hostID = selectedHostID, let host = selectedHost else {
            phase = .failed(String(localized: "Choose a connected Host first."))
            return
        }
        guard connectedHostIDs.contains(hostID) else {
            phase = .failed(String(localized: "\(host.hostName) is not connected."))
            return
        }
        guard !isSending else { return }

        // Persist preferences so the next report auto-targets this Host & setup.
        settings.preferredHostID = hostID
        settings.defaultAgentKind = newSessionKind
        settings.createDirectory = newSessionDirectory
        if request.screenshotPNG != nil {
            settings.includeScreenshot = includeScreenshot
        }

        let task = Task { @MainActor [self] in
            do {
                phase = .sending(String(localized: "Collecting logs and app state…"))
                let photoAttachments = extraPhotos.enumerated().map { index, item in
                    BugReportBundle.PhotoAttachment(
                        fileName: "photo-\(index + 1).\(item.fileExtension)",
                        data: item.data)
                }
                let bundle = await BugReportBuilder.buildBundle(
                    userNote: note,
                    appState: request.appState,
                    screenshotPNG: includeScreenshot ? request.screenshotPNG : nil,
                    extraPhotos: photoAttachments,
                    spool: spool,
                    diagnostics: diagnostics,
                    includeOSLog: includeOSLog)
                try Task.checkCancellation()

                phase = .sending(String(localized: "Uploading report to \(host.hostName)…"))
                let uploaded = try await uploadBundle(hostID, bundle)
                try Task.checkCancellation()

                let prompt = bundle.renderAgentPrompt(remoteFolder: uploaded.folderPath)
                let outcome: BugReportAgentDeliveryOutcome
                switch deliveryMode {
                case .saveFilesOnly:
                    outcome = .savedFilesOnly
                case .existingAgent(let agentID):
                    phase = .sending(String(localized: "Sending report to Agent…"))
                    outcome = await deliverPrompt(prompt, agentID)
                case .createSession:
                    let existingWorkspace = matchingKevinWorkspace
                    let directory: String
                    if let wsDir = existingWorkspace?.launchDirectory ?? existingWorkspace?.checkoutPath, !wsDir.isEmpty {
                        directory = wsDir
                    } else {
                        phase = .sending(String(localized: "Locating kevin directory on \(host.hostName)…"))
                        directory = try await resolveCreateDirectory(hostID, newSessionDirectory)
                    }
                    try Task.checkCancellation()

                    phase = .sending(String(localized: "Starting \(newSessionKind.displayName) session…"))
                    let newAgentID = try await launchSession(hostID, existingWorkspace, directory, newSessionKind)
                    try Task.checkCancellation()

                    phase = .sending(String(localized: "Sending report to new session…"))
                    outcome = await deliverPrompt(prompt, newAgentID)
                }

                AppLog.event(
                    .info, .app, "Bug report delivered",
                    fields: [
                        "reportId": bundle.id,
                        "host": host.hostName,
                        "folder": uploaded.folderPath,
                        "outcome": String(describing: outcome),
                    ])
                phase = .completed(BugReportResult(
                    hostID: hostID,
                    hostName: host.hostName,
                    uploaded: uploaded,
                    delivery: outcome))
            } catch is CancellationError {
                phase = .composing
            } catch {
                AppLog.event(
                    .error, .app, "Bug report failed",
                    fields: ["host": host.hostName, "error": AppLog.describeError(error)])
                phase = .failed(Self.describeError(error))
            }
        }
        sendTask = task
        await task.value
        sendTask = nil
    }

    private static func describeError(_ error: any Error) -> String {
        if let transport = error as? TransportError {
            return transport.presentation.message
        }
        if let localized = error as? LocalizedError, let text = localized.errorDescription {
            return text
        }
        return String(describing: error)
    }
}
