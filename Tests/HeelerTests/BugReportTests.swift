import Foundation
import Testing

@testable import Heeler

@MainActor
@Suite("In-app Bug Report capture, target resolution, upload, and delivery")
struct BugReportTests {
    private func makeTempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "kevin-bugreport-\(UUID().uuidString)", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "com.samuelreed.kevin.bugreport.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (defaults, suite)
    }

    private func makeHost(name: String, serverKind: ServerKind = .cmux) -> Host {
        Host(
            id: UUID(),
            name: name,
            address: "127.0.0.1",
            port: 22,
            username: "dev",
            authMethod: .deviceKey,
            serverKind: serverKind)
    }

    private func makeAgent(
        host: Host,
        paneID: String,
        name: String,
        kind: String = "claude",
        status: AgentStatus = .idle,
        workspaceID: String = "ws-1",
        workspaceLabel: String? = nil,
        cwd: String = "/tmp",
        repoName: String? = nil,
        checkoutPath: String? = nil,
        snapshotOrder: Int = 0
    ) -> ConsoleAgent {
        let agent = Agent(
            terminalID: "term-\(paneID)",
            kind: kind,
            title: name,
            status: status,
            workspaceID: workspaceID,
            tabID: "tab-1",
            paneID: paneID,
            cwd: cwd,
            revision: 1,
            name: name)
        let checkout = repoName.map {
            RepositoryCheckout(
                repoKey: "repo-\($0)",
                repoName: $0,
                repoRoot: checkoutPath ?? cwd,
                checkoutPath: checkoutPath ?? cwd,
                isLinkedWorktree: false)
        }
        return ConsoleAgent(
            hostID: host.id,
            hostName: host.hostName,
            agent: agent,
            workspaceLabel: workspaceLabel,
            repositoryCheckout: checkout,
            backend: .cmux,
            snapshotOrder: snapshotOrder)
    }

    private func makeMinimalAppState() -> BugReportAppState {
        BugReportAppState(
            capturedAt: "2026-12-17T14:00:00.000Z",
            app: .init(
                version: "0.5.37",
                build: "90",
                bundleID: "com.samuelreed.kevin",
                sourceRevision: "abc1234",
                osVersion: "Version 26.0",
                deviceModel: "iPhone",
                systemName: "iOS",
                thermalState: "nominal",
                lowPowerMode: false,
                activeScreen: "Chat",
                activeSurface: "Chat",
                windowWidth: 393,
                windowHeight: 852,
                interfaceStyle: "dark"),
            memory: .init(footprintMB: 120.5, availableMB: 2048.0, share: 0.055),
            chatBreadcrumb: nil,
            recentSpans: [],
            activeContext: nil,
            hosts: [],
            hostIssues: [],
            workspaces: [],
            agents: [],
            terminals: [],
            actionQueueCount: 0,
            diagnostics: .init(
                crashReportCount: 0,
                crashReportSummaries: [],
                remoteLogStreamEnabled: false,
                remoteLogStreamStatus: "disabled",
                remoteLogStreamTargetHostID: nil),
            settings: .init(
                displayDensity: "regular",
                remoteLogIncludeOSLog: true,
                bugReportMatchQuery: "kevin",
                bugReportDefaultKind: "claude"))
    }

    @Test func appLogSpoolRecentTailAlignsOnNewlinesAndCapsBytes() async throws {
        let temp = makeTempDir()
        defer { try? FileManager.default.removeItem(at: temp) }

        let spool = AppLogSpool(directory: temp, sessionID: "tailtest")
        let base = Date(timeIntervalSince1970: 1_796_200_000)
        for i in 0..<25 {
            spool.record(
                level: .info,
                category: .app,
                message: "entry-\(i)-\(String(repeating: "x", count: 40))",
                timestamp: base.addingTimeInterval(Double(i)))
        }
        await spool.flushToDisk()

        let tail = await spool.recentTailData(maxBytes: 600)
        #expect(!tail.isEmpty)
        #expect(tail.count <= 600)
        let lines = String(decoding: tail, as: UTF8.self).split(separator: "\n").map(String.init)
        #expect(!lines.isEmpty)
        for line in lines {
            let decoded = try JSONDecoder().decode(AppLog.Entry.self, from: Data(line.utf8))
            #expect(decoded.session == "tailtest")
        }
        let last = try JSONDecoder().decode(AppLog.Entry.self, from: Data(lines.last!.utf8))
        #expect(last.msg.hasPrefix("entry-24-"))
    }

    @Test func resolverPrefersPinnedHostThenLogHostThenHostWithKevinSession() {
        let linux = makeHost(name: "Linux Box", serverKind: .tmux)
        let mac = makeHost(name: "Dev Mac", serverKind: .cmux)
        let studio = makeHost(name: "Studio", serverKind: .tmux)
        let kevinAgent = makeAgent(
            host: mac,
            paneID: "p-kevin",
            name: "claude",
            status: .working,
            workspaceLabel: "kevin",
            cwd: "/var/src/kevin",
            repoName: "kevin")

        // 1. Remembered preferred host wins when connected.
        let pick1 = BugReportTargetResolver.resolveDefaultHost(
            hosts: [linux, mac, studio],
            connectedHostIDs: [linux.id, mac.id, studio.id],
            agents: [kevinAgent],
            workspacesByHost: [:],
            preferredHostID: studio.id,
            remoteLogHostID: linux.id)
        #expect(pick1 == studio.id)

        // 2. Offline preferred host falls back to connected Remote Log Stream host.
        let pick2 = BugReportTargetResolver.resolveDefaultHost(
            hosts: [linux, mac, studio],
            connectedHostIDs: [linux.id, mac.id],
            agents: [kevinAgent],
            workspacesByHost: [:],
            preferredHostID: studio.id,
            remoteLogHostID: linux.id)
        #expect(pick2 == linux.id)

        // 3. With no preferred/log host, picks the connected host with a kevin session.
        let pick3 = BugReportTargetResolver.resolveDefaultHost(
            hosts: [linux, mac, studio],
            connectedHostIDs: [linux.id, mac.id],
            agents: [kevinAgent],
            workspacesByHost: [:],
            preferredHostID: nil,
            remoteLogHostID: nil)
        #expect(pick3 == mac.id)

        // 4. Default delivery mode targets existing kevin agent even while working.
        let mode = BugReportTargetResolver.defaultDeliveryMode(
            on: mac.id,
            agents: [kevinAgent],
            savedAgentIDs: [],
            canStartAgents: true)
        #expect(mode == .existingAgent(kevinAgent.id))

        // 5. When no kevin agent exists on host, defaults to createSession if host starts agents.
        let createMode = BugReportTargetResolver.defaultDeliveryMode(
            on: linux.id,
            agents: [kevinAgent],
            savedAgentIDs: [],
            canStartAgents: true)
        #expect(createMode == .createSession)

        let saveOnlyMode = BugReportTargetResolver.defaultDeliveryMode(
            on: linux.id,
            agents: [kevinAgent],
            savedAgentIDs: [],
            canStartAgents: false)
        #expect(saveOnlyMode == .saveFilesOnly)
    }

    @Test func resolverMatchesHeelerAliasAndRanksRepoMatchAbovePartialName() {
        let mac = makeHost(name: "Dev Mac")
        let partial = makeAgent(
            host: mac, paneID: "p-partial", name: "kevin-helper-notes",
            workspaceLabel: "misc", cwd: "/tmp/misc", snapshotOrder: 0)
        let exactHeeler = makeAgent(
            host: mac, paneID: "p-heeler", name: "claude",
            workspaceLabel: "Heeler", cwd: "/srv/Heeler", repoName: "Heeler", snapshotOrder: 1)
        let exactKevin = makeAgent(
            host: mac, paneID: "p-kevin", name: "agy",
            workspaceLabel: "kevin", cwd: "/srv/kevin", repoName: "kevin", snapshotOrder: 2)

        let matches = BugReportTargetResolver.matchingAgents(
            on: mac.id,
            agents: [partial, exactHeeler, exactKevin],
            query: "kevin")
        #expect(matches.map(\.agent.paneID) == ["p-kevin", "p-heeler", "p-partial"])
    }

    @Test func uploaderWritesAllBundleArtifactsAndResolvesCreateDirectory() async throws {
        let host = InMemoryHostFiles(home: "/srv/dev")
        try await host.createHostFolder(path: "/srv/dev/git/oss/kevin")

        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let crash = DiagnosticReport.watchdog(
            date: Date(timeIntervalSince1970: 1_796_200_000), stalledSeconds: 2.5, context: "Chat")
        let bundle = BugReportBundle(
            id: "20261217-140000-abc123",
            capturedAt: Date(timeIntervalSince1970: 1_796_200_000),
            userNote: "Chat jumped to top after keyboard closed",
            appState: makeMinimalAppState(),
            appStateJSON: Data("{\"ok\":true}".utf8),
            recentLogsJSONL: Data("{\"msg\":\"hi\"}\n".utf8),
            screenshotPNG: png,
            crashReports: [.init(fileName: crash.hostFileName, data: crash.file)])

        let uploaded = try await BugReportUploader.upload(bundle, using: host)
        #expect(uploaded.folderPath == "/srv/dev/.kevin/bug-reports/20261217-140000-abc123")
        #expect(uploaded.screenshotPath == "\(uploaded.folderPath)/screenshot.png")
        #expect(await host.files["\(uploaded.folderPath)/screenshot.png"] == png)
        #expect(await host.files["\(uploaded.folderPath)/app-state.json"] == Data("{\"ok\":true}".utf8))
        #expect(await host.files["\(uploaded.folderPath)/recent-logs.jsonl"] == Data("{\"msg\":\"hi\"}\n".utf8))
        #expect(await host.files["\(uploaded.folderPath)/crashes/\(crash.hostFileName)"] == crash.file)

        let reportMD = try #require(await host.files[uploaded.reportPath])
        let markdown = String(decoding: reportMD, as: UTF8.self)
        #expect(markdown.contains("Chat jumped to top after keyboard closed"))
        #expect(markdown.contains("\(uploaded.folderPath)/screenshot.png"))
        #expect(markdown.contains("\(uploaded.folderPath)/app-state.json"))

        // Auto-probing finds ~/git/oss/kevin when configured directory is empty.
        let probed = try await BugReportUploader.resolveNewSessionDirectory(configuredDirectory: "", using: host)
        #expect(probed == "/srv/dev/git/oss/kevin")

        // Configured ~/ path expands cleanly against host home.
        let expanded = try await BugReportUploader.resolveNewSessionDirectory(
            configuredDirectory: "~/custom/kevin", using: host)
        #expect(expanded == "/srv/dev/custom/kevin")
    }

    @Test func storeSendsToExistingWorkingKevinAgentAndPersistsPreferences() async throws {
        let temp = makeTempDir()
        defer { try? FileManager.default.removeItem(at: temp) }
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let mac = makeHost(name: "Dev Mac")
        let kevinAgent = makeAgent(
            host: mac, paneID: "p-kevin", name: "claude", status: .working,
            workspaceLabel: "kevin", cwd: "/srv/dev/git/oss/kevin", repoName: "kevin")
        let hostFiles = InMemoryHostFiles(home: "/srv/dev")
        let settings = BugReportSettings(defaults: defaults)
        let spool = AppLogSpool(directory: temp.appending(path: "spool"), sessionID: "br1")
        let diag = DiagnosticsStore(folder: DiagnosticsFolder(directory: temp.appending(path: "diag")))

        var deliveredPrompts: [(String, ConsoleAgent.ID)] = []
        let request = BugReportRequest(
            activeAgent: kevinAgent,
            screenshotPNG: Data([0x89, 0x50, 0x4E, 0x47]),
            appState: makeMinimalAppState())

        let store = BugReportStore(
            request: request,
            hosts: [mac],
            connectedHostIDs: [mac.id],
            agents: [kevinAgent],
            savedAgentIDs: [],
            workspacesByHost: [:],
            remoteLogHostID: nil,
            canStartAgentsForHost: { _ in true },
            uploadBundle: { _, bundle in try await BugReportUploader.upload(bundle, using: hostFiles) },
            resolveCreateDirectory: { _, configured in
                try await BugReportUploader.resolveNewSessionDirectory(configuredDirectory: configured, using: hostFiles)
            },
            launchSession: { _, _, _, _ in Issue.record("Should not launch new session"); throw TransportError.cancelled },
            deliverPrompt: { prompt, id in
                deliveredPrompts.append((prompt, id))
                return .sent(id)
            },
            settings: settings,
            spool: spool,
            diagnostics: diag,
            includeOSLog: false)

        #expect(store.selectedHostID == mac.id)
        #expect(store.deliveryMode == .existingAgent(kevinAgent.id))

        store.note = "Composer loses focus after rotating"
        await store.submit()

        guard case .completed(let result) = store.phase else {
            Issue.record("Expected completed phase, got \(store.phase)")
            return
        }
        #expect(result.delivery == .sent(kevinAgent.id))
        #expect(deliveredPrompts.count == 1)
        #expect(deliveredPrompts[0].1 == kevinAgent.id)
        #expect(deliveredPrompts[0].0.contains("Composer loses focus after rotating"))
        #expect(deliveredPrompts[0].0.contains("screenshot.png"))
        #expect(deliveredPrompts[0].0.contains("app-state.json"))
        #expect(settings.preferredHostID == mac.id)
    }

    @Test func storeCreatesNewKevinSessionWhenNoneExistsAndFallsBackToComposerOnRefusal() async throws {
        let temp = makeTempDir()
        defer { try? FileManager.default.removeItem(at: temp) }
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let mac = makeHost(name: "Dev Mac")
        let hostFiles = InMemoryHostFiles(home: "/srv/dev")
        try await hostFiles.createHostFolder(path: "/srv/dev/git/oss/kevin")
        let settings = BugReportSettings(defaults: defaults)
        let spool = AppLogSpool(directory: temp.appending(path: "spool"), sessionID: "br2")
        let diag = DiagnosticsStore(folder: DiagnosticsFolder(directory: temp.appending(path: "diag")))

        var launched: (Host.ID, ConsoleWorkspace?, String, SupportedAgentKind)?
        let newAgentID = ConsoleAgent.ID(hostID: mac.id, paneID: "p-new-kevin")

        let request = BugReportRequest(
            activeAgent: nil,
            screenshotPNG: nil,
            appState: makeMinimalAppState())

        let store = BugReportStore(
            request: request,
            hosts: [mac],
            connectedHostIDs: [mac.id],
            agents: [],
            savedAgentIDs: [],
            workspacesByHost: [:],
            remoteLogHostID: nil,
            canStartAgentsForHost: { _ in true },
            uploadBundle: { _, bundle in try await BugReportUploader.upload(bundle, using: hostFiles) },
            resolveCreateDirectory: { _, configured in
                try await BugReportUploader.resolveNewSessionDirectory(configuredDirectory: configured, using: hostFiles)
            },
            launchSession: { hostID, workspace, directory, kind in
                launched = (hostID, workspace, directory, kind)
                return newAgentID
            },
            deliverPrompt: { _, id in
                .stagedInComposer(id, reason: "Input box not confirmed")
            },
            settings: settings,
            spool: spool,
            diagnostics: diag,
            includeOSLog: false)

        #expect(store.deliveryMode == .createSession)
        store.newSessionKind = .antigravity
        store.note = "Sidebar badge stays stale"
        await store.submit()

        #expect(launched?.0 == mac.id)
        #expect(launched?.1 == nil)
        #expect(launched?.2 == "/srv/dev/git/oss/kevin")
        #expect(launched?.3 == .antigravity)
        #expect(settings.defaultAgentKind == .antigravity)

        guard case .completed(let result) = store.phase else {
            Issue.record("Expected completed phase, got \(store.phase)")
            return
        }
        #expect(result.delivery == .stagedInComposer(newAgentID, reason: "Input box not confirmed"))
    }

    @Test func storeUploadsMultipleAttachedPhotosAndListsThemInReportAndPrompt() async throws {
        let temp = makeTempDir()
        defer { try? FileManager.default.removeItem(at: temp) }
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let mac = makeHost(name: "Dev Mac")
        let kevinAgent = makeAgent(host: mac, paneID: "p-kevin", name: "kevin", cwd: "/srv/dev/git/oss/kevin", repoName: "kevin")
        let hostFiles = InMemoryHostFiles(home: "/srv/dev")
        let settings = BugReportSettings(defaults: defaults)
        let spool = AppLogSpool(directory: temp.appending(path: "spool"), sessionID: "br3")
        let diag = DiagnosticsStore(folder: DiagnosticsFolder(directory: temp.appending(path: "diag")))

        var deliveredPrompts: [String] = []
        let request = BugReportRequest(
            activeAgent: kevinAgent,
            screenshotPNG: Data([0x89, 0x50, 0x4E, 0x47]),
            appState: makeMinimalAppState())

        let store = BugReportStore(
            request: request,
            hosts: [mac],
            connectedHostIDs: [mac.id],
            agents: [kevinAgent],
            savedAgentIDs: [],
            workspacesByHost: [:],
            remoteLogHostID: nil,
            canStartAgentsForHost: { _ in true },
            uploadBundle: { _, bundle in try await BugReportUploader.upload(bundle, using: hostFiles) },
            resolveCreateDirectory: { _, _ in "/srv/dev/git/oss/kevin" },
            launchSession: { _, _, _, _ in kevinAgent.id },
            deliverPrompt: { prompt, id in
                deliveredPrompts.append(prompt)
                return .sent(id)
            },
            settings: settings,
            spool: spool,
            diagnostics: diag,
            includeOSLog: false)

        let p1 = BugReportPhotoAttachment(data: Data("jpeg-bytes-1".utf8), fileExtension: "jpg")
        let p2 = BugReportPhotoAttachment(data: Data("png-bytes-2".utf8), fileExtension: "png")
        let p3 = BugReportPhotoAttachment(data: Data("removed".utf8), fileExtension: "jpg")
        store.appendPhoto(p1)
        store.appendPhoto(p2)
        store.appendPhoto(p3)
        store.removePhoto(id: p3.id)
        #expect(store.extraPhotos.count == 2)

        store.note = "Two extra screenshots attached"
        await store.submit()

        guard case .completed(let result) = store.phase else {
            Issue.record("Expected completed phase, got \(store.phase)")
            return
        }
        #expect(result.uploaded.extraPhotoPaths.count == 2)
        #expect(result.uploaded.extraPhotoPaths[0].hasSuffix("/photo-1.jpg"))
        #expect(result.uploaded.extraPhotoPaths[1].hasSuffix("/photo-2.png"))
        let saved1 = await hostFiles.files[result.uploaded.extraPhotoPaths[0]]
        let saved2 = await hostFiles.files[result.uploaded.extraPhotoPaths[1]]
        #expect(saved1 == Data("jpeg-bytes-1".utf8))
        #expect(saved2 == Data("png-bytes-2".utf8))

        let reportData = try #require(await hostFiles.files[result.uploaded.reportPath])
        let reportMD = String(decoding: reportData, as: UTF8.self)
        #expect(reportMD.contains("photo-1.jpg"))
        #expect(reportMD.contains("photo-2.png"))
        #expect(deliveredPrompts.count == 1)
        #expect(deliveredPrompts[0].contains("Attached photo 1:"))
        #expect(deliveredPrompts[0].contains("photo-1.jpg"))
        #expect(deliveredPrompts[0].contains("Attached photo 2:"))
        #expect(deliveredPrompts[0].contains("photo-2.png"))
    }
}
