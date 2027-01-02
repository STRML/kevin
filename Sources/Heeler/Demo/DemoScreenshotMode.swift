import Foundation
import Observation
import SwiftUI
import UserNotifications

/// App-wide toggle for interactive Demo Mode, so new users and App Store reviewers
/// can explore Kevin's Console, Chat, Action Queue, Changes, Files, Swarms, and
/// Terminal using local sample fixtures without configuring an SSH host first.
@MainActor
@Observable
final class InteractiveDemoSession {
    private(set) var isActive = false

    func enter() {
        isActive = true
    }

    func exit() {
        isActive = false
    }
}

/// Entry point for deterministic product screenshots and interactive Demo Mode.
enum DemoScreenshotMode {
        static let launchArgument = "--demo-screenshots"
        /// Opens Agent details on Chat instead of the terminal.
        static let chatArgument = "--demo-chat"
        /// Uses Pi and Oh My Pi JSONL samples through the production adapters.
        static let piChatArgument = "--demo-pi-chat"

        #if DEBUG
        /// Adds Hosts that reconnect, cannot connect, or cannot sync, so the
        /// Host problem surfaces can be seen without a failing server.
        static let hostProblemsArgument = "--demo-host-problems"
        /// Adds one Host per Heeler plugin state, with notifications already
        /// on, so Host details and Settings show every plugin state.
        static let pluginStatesArgument = "--demo-plugin-states"

        static let layoutRun = ProcessInfo.processInfo.environment["KEVIN_LAYOUT_RUN"].flatMap(UUID.init(uuidString:))
        static let layoutScene = layoutRun == nil ? nil : ProcessInfo.processInfo.environment["KEVIN_LAYOUT_SCENE"]
        static let layoutPane = layoutRun == nil ? nil : ProcessInfo.processInfo.environment["KEVIN_LAYOUT_PANE"]
        static let layoutScreen: String? = {
            guard layoutRun != nil, let encoded = ProcessInfo.processInfo.environment["KEVIN_LAYOUT_ANSI"],
                  let data = Data(base64Encoded: encoded) else { return nil }
            return String(data: data, encoding: .utf8)
        }()

        static var showsHostProblems: Bool {
            ProcessInfo.processInfo.arguments.contains(hostProblemsArgument)
        }

        static var showsPluginStates: Bool {
            ProcessInfo.processInfo.arguments.contains(pluginStatesArgument)
        }
        #else
        // Release strips non-interactive screenshot scenes and problem/plugin fixtures
        // while keeping compile-time stubs for callers such as DemoChatSample.
        static let layoutRun: UUID? = nil
        static let layoutScene: String? = nil
        static let layoutPane: String? = nil
        static let layoutScreen: String? = nil
        static let showsHostProblems = false
        static let showsPluginStates = false
        #endif

        static var showsPiChat: Bool {
            ProcessInfo.processInfo.arguments.contains(piChatArgument)
        }

        static var opensChat: Bool {
            ProcessInfo.processInfo.arguments.contains(chatArgument) || showsPiChat
        }

        static var isEnabled: Bool {
            isEnabled(arguments: ProcessInfo.processInfo.arguments)
        }

        static func isEnabled(arguments: [String]) -> Bool {
            arguments.contains(launchArgument)
        }
    }

    /// A safe composition root for screenshot runs. It reuses the production
    /// Console, EventsSession, Transport, and terminal surfaces while keeping
    /// Hosts, secrets, settings, notifications, and SSH fully process-local.
    @MainActor
    struct DemoScreenshotRootView: View {
        @State private var layoutDefaults = DemoScreenshotFixture.makeDefaults()
        @State private var hosts: HostStore
        @State private var console: ConsoleStore
        @State private var terminalThemes: TerminalThemeSettings
        @State private var terminalZoom: TerminalZoomSettings
        @State private var terminalFonts: TerminalFontSettings
        @State private var snippets: SnippetStore
        @State private var appearance: AppAppearanceSettings
        @State private var inputMode: AgentInputModeSettings
        @State private var detailSurface: AgentDetailSurfaceSettings
        @State private var pushRegistration: PushRegistrationStore
        @State private var notificationPreferences: NotificationPreferencesStore
        @State private var notificationRouter: AgentNotificationRouter
        @State private var didOpenLayoutPane = false
        @State private var bannerStore: AgentNotificationBannerStore
        @State private var liveActivities: HostLiveActivityCoordinator
        @State private var activity: AppActivityCoordinator
        @State private var hostRemoval: HostRemovalDependencies
        @State private var hostUpdates: HostUpdatesStore
        @State private var coordinator: CoordinatorController
        @State private var diffLayout = DiffLayoutSettings(defaults: DemoScreenshotFixture.makeDefaults(), offersSideBySide: UIDevice.current.userInterfaceIdiom == .pad)
        /// Off, with process-local settings: the mic shows as in the app, and
        /// nothing reaches the Keychain or a speech service.
        @State private var voiceInput = VoiceInputSession(
            settings: VoiceInputSettings(
                defaults: DemoScreenshotFixture.makeDefaults(), secrets: VolatileSecretStore()))
        private let onExitDemo: (@MainActor () -> Void)?

        init(isInteractive: Bool = false, onExitDemo: (@MainActor () -> Void)? = nil) {
            self.onExitDemo = onExitDemo
            let composition = DemoScreenshotComposition.make(opensChatByDefault: isInteractive)
            _hosts = State(initialValue: composition.hosts)
            _console = State(initialValue: composition.console)
            _terminalThemes = State(initialValue: composition.terminalThemes)
            _terminalZoom = State(initialValue: composition.terminalZoom)
            _terminalFonts = State(initialValue: composition.terminalFonts)
            _snippets = State(initialValue: composition.snippets)
            _appearance = State(initialValue: composition.appearance)
            _inputMode = State(initialValue: composition.inputMode)
            _detailSurface = State(initialValue: composition.detailSurface)
            _pushRegistration = State(initialValue: composition.pushRegistration)
            _notificationPreferences = State(initialValue: composition.notificationPreferences)
            _notificationRouter = State(initialValue: composition.notificationRouter)
            _bannerStore = State(initialValue: composition.bannerStore)
            _liveActivities = State(initialValue: composition.liveActivities)
            _activity = State(initialValue: composition.activity)
            _hostRemoval = State(initialValue: composition.hostRemoval)
            _hostUpdates = State(initialValue: composition.hostUpdates)
            let coordinatorDefaults = DemoScreenshotFixture.makeDefaults()
            let demoCoordinator = CoordinatorController(
                console: composition.console,
                hostStore: composition.hosts,
                audioCoordinator: AppAudioSessionCoordinator(),
                appearance: composition.appearance,
                defaults: coordinatorDefaults,
                secrets: VolatileSecretStore())
            demoCoordinator.settings.isEnabled = true
            _coordinator = State(initialValue: demoCoordinator)
        }

        private var terminal: TerminalSettings {
            TerminalSettings(
                themes: terminalThemes, zoom: terminalZoom, fonts: terminalFonts,
                snippets: snippets)
        }

        // Pane names are unique in this local fixture. Wait for its published inventory.
        private var layoutAgent: ConsoleAgent.ID? {
            guard let pane = DemoScreenshotMode.layoutPane else { return nil }
            return console.agents.first { $0.id.paneID == pane }?.id
        }

        private var reachableHosts: Set<Host.ID> {
            Set(hosts.hosts.map(\.id).filter(console.canReachNotificationFiles))
        }

        var body: some View {
            ConsoleView(
                hosts: hosts,
                console: console,
                terminal: terminal,
                inputMode: inputMode,
                detailSurface: detailSurface,
                appearance: appearance,
                pushRegistration: pushRegistration,
                notificationPreferences: notificationPreferences,
                notificationRouter: notificationRouter,
                bannerStore: bannerStore,
                liveActivities: liveActivities,
                activity: activity
            )
            .defaultAppStorage(DemoScreenshotMode.layoutRun == nil && onExitDemo == nil ? .standard : layoutDefaults)
            .safeAreaInset(edge: .top, spacing: 0) {
                if let onExitDemo {
                    HStack(spacing: 10) {
                        Image(systemName: "sparkles")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tint)
                        Text("Demo Mode · Sample hosts & agents")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Button("Exit Demo") {
                            onExitDemo()
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .accessibilityIdentifier("demo.exit")
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(.bar)
                    .overlay(alignment: .bottom) {
                        Divider()
                    }
                }
            }
            #if DEBUG && targetEnvironment(simulator)
            .task {
                if ProcessInfo.processInfo.environment["KEVIN_LAYOUT_LANDSCAPE"] == "1" {
                    for scene in UIApplication.shared.connectedScenes {
                        if let windowScene = scene as? UIWindowScene {
                            windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight))
                        }
                    }
                }
                if let run = DemoScreenshotMode.layoutRun {
                    await DemoLayoutProbe.serve(run) { wait in
                        let boards = console.swarmTab
                        switch wait {
                        case .paneSelected: return layoutAgent != nil && notificationRouter.path.last == layoutAgent
                        case .swarmListed: return boards.isTabShown
                        case .boardLive:
                            guard let host = boards.selectedHostID, let session = boards.session(for: host) else { return false }
                            return session.launch.source == .live(room: DemoSwarmFixture.room)
                                && session.launch.mode == .board && session.status == .live
                        }
                    }
                }
            }
            .onChange(of: layoutAgent, initial: true) { _, agent in
                if let agent, !didOpenLayoutPane {
                    didOpenLayoutPane = true
                    notificationRouter.path = [agent]
                }
            }
            .task(id: notificationRouter.path.last) {
                guard DemoScreenshotMode.layoutScene == "chat-heads-up",
                      let id = notificationRouter.path.last,
                      let agent = console.agents.first(where: { $0.id == id }),
                      let chat = console.chatStore(for: agent, program: .claude),
                      let screen = DemoScreenshotMode.layoutScreen,
                      let offer = ClaudeHeadsUp.read(ANSIScreenDecoder.decode(screen)) else { return }
                let deadline = ContinuousClock.now + .seconds(8)
                while !chat.isVisible && ContinuousClock.now < deadline {
                    do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                }
                if chat.isVisible { chat.blocked.showDemoNotice(offer) }
            }
            #endif
            .appAppearance(appearance, themes: terminalThemes)
            .environment(\.diffLayoutSettings, diffLayout)
            .environment(\.hostOnboardingDependencies, DemoScreenshotFixture.onboardingDependencies)
            .environment(\.hostRemovalDependencies, hostRemoval)
            .environment(hostUpdates)
            .environment(voiceInput)
            .environment(coordinator)
            // The app reads a Host's plugin as its connection comes up.
            .task(id: reachableHosts) { await hostUpdates.hostsDidConnect(Array(reachableHosts)) }
            .task {
                console.setHosts(hosts.hosts)
                notificationPreferences.setHosts(hosts.hosts)
                await console.resume()
                #if DEBUG
                if DemoScreenshotMode.showsPluginStates {
                    await notificationPreferences.refresh()
                    for host in DemoScreenshotFixture.pluginStateHosts {
                        await notificationPreferences.setNotificationsEnabled(true, for: host)
                    }
                }
                #endif
            }
        }
    }

    @MainActor
    struct DemoScreenshotComposition {
        let hosts: HostStore
        let console: ConsoleStore
        let terminalThemes: TerminalThemeSettings
        let terminalZoom: TerminalZoomSettings
        let terminalFonts: TerminalFontSettings
        let snippets: SnippetStore
        let appearance: AppAppearanceSettings
        let inputMode: AgentInputModeSettings
        let detailSurface: AgentDetailSurfaceSettings
        let pushRegistration: PushRegistrationStore
        let notificationPreferences: NotificationPreferencesStore
        let notificationRouter: AgentNotificationRouter
        let bannerStore: AgentNotificationBannerStore
        let liveActivities: HostLiveActivityCoordinator
        let activity: AppActivityCoordinator
        /// The app's removal over the demo stores: its Notification Keys are
        /// volatile, so removing a demo Host never touches the Keychain.
        let hostRemoval: HostRemovalDependencies
        /// The app's updates over the demo Hosts, where nothing is ever run:
        /// an update ends as the Host was. The prompt is left out, since every
        /// launch starts from fresh settings and would raise it.
        let hostUpdates: HostUpdatesStore

        static func make(opensChatByDefault: Bool = false) -> DemoScreenshotComposition {
            let defaults = DemoScreenshotFixture.makeDefaults()
            let console = DemoScreenshotFixture.makeConsoleStore(includesSwarm: opensChatByDefault)
            let showsPluginStates = DemoScreenshotMode.showsPluginStates
            let pushRegistration = PushRegistrationStore(
                client: DemoPushRegistrationClient(isAuthorized: showsPluginStates))
            // Plugin states need registered Hosts: an invented push token and
            // Notification Keys that never leave this process.
            if showsPluginStates {
                pushRegistration.deviceTokenDidArrive(Data(repeating: 0x5A, count: 32))
            }
            let notificationRouter = AgentNotificationRouter()
            let notificationPreferences = NotificationPreferencesStore(
                transports: console,
                deviceToken: { showsPluginStates ? pushRegistration.deviceToken : nil },
                ceremony: NotificationRegistrationCeremony(
                    keys: NotificationKeyStore(secrets: VolatileSecretStore(), mirror: nil)))
            let liveActivityPreferences = LiveActivityPreferences(defaults: defaults)
            #if DEBUG
            for id in DemoScreenshotFixture.pluginStateLiveActivityHostIDs {
                liveActivityPreferences.setEnabled(true, for: id)
            }
            #endif
            let hosts = HostStore(volatileHosts: DemoScreenshotFixture.hosts)
            let liveActivities = HostLiveActivityCoordinator(
                controller: ActivityKitLiveActivityController(),
                preferences: liveActivityPreferences,
                transports: console,
                deviceToken: { nil },
                // The live catalog, so a demo removal leaves it before
                // forgetHost runs, as in the app.
                knownHostIDs: { [weak hosts] in Set(hosts?.hosts.map(\.id) ?? []) },
                hostDisplayName: { [weak hosts] id in
                    hosts?.hosts.first(where: { $0.id == id })?.displayName ?? ""
                },
                isAwaitingSnapshot: { _ in false },
                connectionStatus: { _ in .connected })
            let detailSurface = AgentDetailSurfaceSettings(defaults: defaults)
            if DemoScreenshotMode.opensChat || opensChatByDefault { detailSurface.select(.chat) }
            return DemoScreenshotComposition(
                hosts: hosts,
                console: console,
                terminalThemes: TerminalThemeSettings(defaults: defaults),
                terminalZoom: TerminalZoomSettings(defaults: defaults),
                terminalFonts: TerminalFontSettings(defaults: defaults),
                snippets: SnippetStore(defaults: defaults),
                appearance: AppAppearanceSettings(defaults: defaults),
                inputMode: AgentInputModeSettings(defaults: defaults),
                detailSurface: detailSurface,
                pushRegistration: pushRegistration,
                notificationPreferences: notificationPreferences,
                notificationRouter: notificationRouter,
                bannerStore: AgentNotificationBannerStore(
                    presentedAgent: { notificationRouter.path.last },
                    triggers: { _ in nil },
                    playSound: {}),
                liveActivities: liveActivities,
                activity: AppActivityCoordinator(),
                hostRemoval: HostRemovalDependencies.app(
                    console: console, notificationPreferences: notificationPreferences,
                    liveActivities: liveActivities,
                    knownHosts: DemoScreenshotFixture.onboardingDependencies.knownHosts),
                hostUpdates: HostUpdatesStore(
                    hosts: { [weak hosts] in hosts?.hosts ?? [] },
                    isReachable: { [weak console] in console?.canReachNotificationFiles($0) == true },
                    work: .app(console: console, dialing: DemoScreenshotFixture.onboardingDependencies),
                    defaults: defaults))
        }
    }

    enum DemoScreenshotFixture {
        static let studioHostID = UUID(
            uuid: (
                0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x41, 0x11,
                0x81, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11
            ))
        static let buildHostID = UUID(
            uuid: (
                0x22, 0x22, 0x22, 0x22, 0x22, 0x22, 0x42, 0x22,
                0x82, 0x22, 0x22, 0x22, 0x22, 0x22, 0x22, 0x22
            ))

        static let hosts: [Host] = {
            let base = [
                Host(
                    id: studioHostID,
                    name: "Studio Mac",
                    address: "studio.demo.invalid",
                    username: "developer"),
                Host(
                    id: buildHostID,
                    name: "Build Server",
                    address: "build.demo.invalid",
                    username: "builder"),
            ]
            #if DEBUG
            return base
                + (DemoScreenshotMode.showsHostProblems ? problemHosts : [])
                + (DemoScreenshotMode.showsPluginStates ? pluginStateHosts : [])
            #else
            return base
            #endif
        }()

        /// Where demo Hosts report the plugin; nothing is ever run there.
        static let pluginRoot = "/demo/herdr/plugins/heeler"

        #if DEBUG
        static let stagingHostID = UUID(
            uuid: (
                0x33, 0x33, 0x33, 0x33, 0x33, 0x33, 0x43, 0x33,
                0x83, 0x33, 0x33, 0x33, 0x33, 0x33, 0x33, 0x33
            ))
        static let piHostID = UUID(
            uuid: (
                0x44, 0x44, 0x44, 0x44, 0x44, 0x44, 0x44, 0x44,
                0x84, 0x44, 0x44, 0x44, 0x44, 0x44, 0x44, 0x44
            ))
        static let miniHostID = UUID(
            uuid: (
                0x55, 0x55, 0x55, 0x55, 0x55, 0x55, 0x45, 0x55,
                0x85, 0x55, 0x55, 0x55, 0x55, 0x55, 0x55, 0x55
            ))

        /// One Host per plugin state, named for it. Only with
        /// `DemoScreenshotMode.pluginStatesArgument`.
        static let pluginStates: [(name: String, plugin: Result<HeelerPluginInstallation?, TransportError>)] = [
            ("Plugin current (0.10.1)", .success(HeelerPluginInstallation(version: "0.10.1"))),
            ("Plugin newer than app (0.11.0)",
             .success(HeelerPluginInstallation(pluginRoot: pluginRoot, version: "0.11.0"))),
            ("Plugin outdated (0.5.0)", .success(HeelerPluginInstallation(version: "0.5.0"))),
            ("Plugin outdated (0.4.0)", .success(HeelerPluginInstallation(version: "0.4.0"))),
            ("Plugin outdated (0.3.0)", .success(HeelerPluginInstallation(version: "0.3.0"))),
            ("Plugin not installed", .success(nil)),
            ("Plugin disabled (0.10.1)", .success(HeelerPluginInstallation(version: "0.10.1", isEnabled: false))),
            ("Plugin disabled + outdated (0.5.0)",
             .success(HeelerPluginInstallation(version: "0.5.0", isEnabled: false))),
            ("Plugin under legacy name (0.3.0)",
             .success(HeelerPluginInstallation(pluginID: "herdr-mobile.pairing", version: "0.3.0"))),
            ("Plugin with legacy leftover (0.10.1)",
             .success(HeelerPluginInstallation(version: "0.10.1", leftoverLegacyIDs: ["herdr-mobile.pairing"]))),
            ("Plugin linked locally (0.5.0)", .success(HeelerPluginInstallation(version: "0.5.0", source: .local))),
            ("Plugin linked locally (0.10.1)", .success(HeelerPluginInstallation(version: "0.10.1", source: .local))),
            ("Plugin manifest unreadable",
             .success(HeelerPluginInstallation(version: "0.10.1", hasManifestWarning: true))),
            ("Plugin on Windows", .failure(.hostFeatureUnavailable(feature: "The Heeler plugin"))),
            ("Plugin read failed", .failure(.timedOut)),
            // Reads Usage without Claude Code Accounts.
            ("Plugin before Accounts (0.7.1)",
             .success(HeelerPluginInstallation(pluginRoot: pluginRoot, version: "0.7.1"))),
        ]

        static let pluginStateHosts: [Host] = pluginStates.enumerated().map { index, state in
            Host(
                id: pluginStateHostID(index),
                name: state.name,
                address: "plugin-\(index + 1).demo.invalid",
                username: "developer")
        }

        /// The 0.3.0 and 0.4.0 Hosts keep Live Activity on, so its notes show.
        static let pluginStateLiveActivityHostIDs: [Host.ID] =
            DemoScreenshotMode.showsPluginStates ? [pluginStateHostID(3), pluginStateHostID(4)] : []

        private static func pluginStateHostID(_ index: Int) -> Host.ID {
            let byte = UInt8(index + 1)
            return UUID(
                uuid: (
                    0x66, 0x66, 0x66, 0x66, 0x66, 0x66, 0x46, 0x66,
                    0x86, 0x66, 0x66, 0x66, 0x66, 0x66, 0x66, byte
                ))
        }

        private static let pluginStateProfiles: [Host.ID: DemoHostProfile] = Dictionary(
            uniqueKeysWithValues: pluginStates.enumerated().map { index, state in
                (
                    pluginStateHostID(index),
                    DemoHostProfile(
                        snapshot: snapshot(agents: [], workspaces: []),
                        terminalOutputs: [:],
                        plugin: state.plugin)
                )
            })
        #endif

        /// Host detail preflights reach the same invented Hosts as the
        /// Console, with credentials that never touch the Keychain.
        static let onboardingDependencies = HostOnboardingDependencies(
            connector: DemoPreflightConnector(),
            knownHosts: InMemoryKnownHostsStore(),
            credentials: HostCredentialsProvider(
                deviceKeys: DeviceKeyStore(secrets: VolatileSecretStore()),
                rsaKeys: RSAKeyStore(secrets: VolatileSecretStore()),
                secrets: VolatileSecretStore()))

        static func transport(for host: Host, includesSwarm: Bool = false) throws -> any Transport {
            #if DEBUG
            if let failure = connectFailures[host.id] { throw failure }
            #endif
            guard let profile = profiles[host.id] else {
                throw TransportError.sshUnreachable(detail: "No demo profile for Host.")
            }
            return DemoScreenshotTransport(
                profile: profile, hostID: host.id, routeID: host.routes.last?.id,
                includesSwarm: includesSwarm)
        }

        #if DEBUG
        /// Only with `DemoScreenshotMode.hostProblemsArgument`.
        static let problemHosts = [
            Host(
                id: stagingHostID,
                name: "Staging VPS",
                username: "deploy",
                routes: stagingRoutes),
            Host(
                id: piHostID,
                name: "Raspberry Pi",
                address: "pi.demo.invalid",
                username: "pi"),
            Host(
                id: miniHostID,
                name: "Mac mini",
                username: "developer",
                routes: [
                    HostRoute(address: "192.168.1.30"),
                    HostRoute(
                        address: "127.0.0.1", port: 2222, jumpAddress: "mini.demo.invalid"),
                ]),
        ]

        /// Staging's routes, each failing in its own way.
        private static let stagingRoutes = [
            HostRoute(address: "10.0.0.8"),
            HostRoute(address: "staging.demo.invalid", port: 2222),
        ]

        /// How each problem Host fails to connect: Staging keeps retrying,
        /// the Pi stops until the user acts.
        static let connectFailures: [Host.ID: TransportError] = [
            stagingHostID: .noRouteReached([
                RouteFailure(
                    route: "10.0.0.8", mayNameAnotherMachine: true, error: .timedOut,
                    routeID: stagingRoutes[0].id),
                RouteFailure(
                    route: "staging.demo.invalid:2222", mayNameAnotherMachine: false,
                    error: .sshUnreachable(detail: "Connection refused."),
                    routeID: stagingRoutes[1].id),
            ]),
            piHostID: .authenticationFailed,
        ]

        static let profiles = baseProfiles.merging(pluginStateProfiles) { base, _ in base }
            .merging([
                miniHostID: DemoHostProfile(
                    snapshot: snapshot(agents: [], workspaces: []),
                    terminalOutputs: [:],
                    snapshotFailure: .apiRejected(
                        code: "internal_error", message: "session snapshot unavailable"))
            ]) { base, _ in base }
        #else
        static let profiles = baseProfiles
        #endif

        private static let baseProfiles: [Host.ID: DemoHostProfile] = [
            studioHostID: DemoHostProfile(
                snapshot: snapshot(
                    agents: [
                        agent(
                            paneID: "mobile:p1", status: .working,
                            workspaceID: "mobile", kind: "codex",
                            name: "ios-polish", title: "Polish the Attach experience",
                            cwd: "/workspace/heeler/Sources/Attach"),
                        agent(
                            paneID: "docs:p2", status: .idle,
                            workspaceID: "docs", kind: "claude",
                            name: "docs-review", title: "Refresh the setup guide",
                            cwd: "/workspace/docs-site/guides"),
                        agent(
                            paneID: "mobile:p4", status: .done,
                            workspaceID: "mobile", kind: "gemini",
                            name: "accessibility", title: "Audit VoiceOver labels",
                            cwd: "/workspace/heeler/Sources/VoiceOver"),
                    ],
                    workspaces: [
                        workspace(
                            id: "mobile", label: "iOS App", repo: "heeler",
                            isLinkedWorktree: true),
                        workspace(id: "docs", label: "Product Docs", repo: "docs-site"),
                    ],
                    shells: [
                        shell(
                            paneID: "mobile:p5", workspaceID: "mobile", tab: 2,
                            label: "landing", title: "npm run dev",
                            cwd: "/Users/developer/workspace/heeler/landing"),
                        shell(
                            paneID: "mobile:p6", workspaceID: "mobile", tab: 3,
                            title: "zsh", cwd: "/Users/developer/workspace/heeler"),
                    ]),
                terminalOutputs: [
                    "mobile:p1": DemoPiChatSample.terminalOutput(forPane: "mobile:p1") ?? terminalOutput,
                    "docs:p2": DemoPiChatSample.terminalOutput(forPane: "docs:p2") ?? terminalOutput,
                    "mobile:p4": terminalOutput,
                    "terminal:mobile:p5": devServerOutput,
                    "terminal:mobile:p6": shellPromptOutput,
                ]),
            buildHostID: DemoHostProfile(
                snapshot: snapshot(
                    agents: [
                        agent(
                            paneID: "checkout:p3", status: .blocked,
                            workspaceID: "checkout", kind: "claude",
                            name: "reviewer", title: "Checkout review",
                            cwd: "/workspace/storefront/checkout"),
                        agent(
                            paneID: "api:p7", status: .working,
                            workspaceID: "api", kind: "opencode",
                            name: "api-tests", title: "Harden webhook retries",
                            cwd: "/workspace/payments-api/webhooks"),
                    ],
                    workspaces: [
                        workspace(id: "checkout", label: "Checkout", repo: "storefront"),
                        workspace(id: "api", label: "Payments API", repo: "payments-api"),
                    ],
                    shells: [
                        shell(
                            paneID: "api:p8", workspaceID: "api", tab: 2,
                            label: "logs", title: "tail -f webhooks.log",
                            cwd: "/var/log/payments"),
                        shell(
                            paneID: "api:p9", workspaceID: "api", tab: 3,
                            title: "htop", cwd: "/home/builder"),
                    ]),
                terminalOutputs: [
                    "checkout:p3": terminalOutput,
                    "api:p7": terminalOutput,
                    "terminal:api:p8": shellPromptOutput,
                    "terminal:api:p9": shellPromptOutput,
                ]),
        ]

        static let terminalOutput = renderedTerminalOutput(cols: 54, rows: 36)

        /// Renders a realistic full-width, full-height Claude Code terminal screen
        /// tailored to the attached PTY's live `(cols, rows)` so Demo Mode and store
        /// captures fill iPhone, iPhone Duo, and iPad screens cleanly.
        static func renderedTerminalOutput(cols rawCols: Int, rows rawRows: Int) -> String {
            let cols = max(36, min(rawCols, 180))
            let rows = max(18, min(rawRows, 100))

            func clip(_ text: String, maxWidth: Int) -> String {
                guard maxWidth > 0, text.count > maxWidth else { return text }
                if maxWidth <= 1 { return String(text.prefix(maxWidth)) }
                return String(text.prefix(maxWidth - 1)) + "…"
            }

            func diffRow(_ prefix: String, _ code: String, bg: String, fg: String) -> String {
                let raw = clip("\(prefix)\(code)", maxWidth: cols)
                let pad = String(repeating: " ", count: max(0, cols - raw.count))
                return "\(bg)\(fg)\(raw)\(pad)\u{001B}[0m"
            }

            func wrap(_ text: String, indent: String = "  ") -> [String] {
                let limit = max(16, min(cols - indent.count, 86))
                var out: [String] = []
                var current = ""
                for word in text.split(separator: " ") {
                    let piece = String(word)
                    if current.isEmpty {
                        current = piece
                    } else if current.count + 1 + piece.count <= limit {
                        current += " " + piece
                    } else {
                        out.append(indent + current)
                        current = piece
                    }
                }
                if !current.isEmpty {
                    out.append(indent + current)
                }
                return out
            }

            var body: [String] = []

            if rows >= 38 {
                body.append("\u{001B}[32m●\u{001B}[0m \u{001B}[1mRead\u{001B}[0m(Sources/Checkout/CheckoutView.swift)")
                body.append("  \u{001B}[2m└ Read 142 lines\u{001B}[0m")
                body.append("\u{001B}[32m●\u{001B}[0m \u{001B}[1mRead\u{001B}[0m(Sources/Checkout/PaymentCoordinator.swift)")
                body.append("  \u{001B}[2m└ Read 98 lines\u{001B}[0m")
                body.append("")
                body.append("\u{001B}[32m●\u{001B}[0m \u{001B}[1mUpdate\u{001B}[0m(Sources/Checkout/CheckoutView.swift)")
                body.append("  \u{001B}[2m└ Added 2 lines, removed 1 line\u{001B}[0m")
                body.append("  \u{001B}[2m 41\u{001B}[0m   func sheetDidClose() {")
                body.append(diffRow("  42 - ", "  retryBanner = previousBanner", bg: "\u{001B}[48;5;52m", fg: "\u{001B}[38;5;217m"))
                body.append(diffRow("  42 + ", "  retryBanner = nil", bg: "\u{001B}[48;5;22m", fg: "\u{001B}[38;5;157m"))
                body.append(diffRow("  43 + ", "  coordinator.resetTransientErrors()", bg: "\u{001B}[48;5;22m", fg: "\u{001B}[38;5;157m"))
                body.append("  \u{001B}[2m 44\u{001B}[0m   }")
                body.append("")
            }

            if rows >= 46 {
                body.append("\u{001B}[32m●\u{001B}[0m \u{001B}[1mUpdate\u{001B}[0m(Sources/Checkout/IdempotencyKey.swift)")
                body.append("  \u{001B}[2m└ Added 3 lines, removed 1 line\u{001B}[0m")
                body.append("  \u{001B}[2m 12\u{001B}[0m   struct IdempotencyKey: Hashable, Sendable {")
                body.append(diffRow("  13 - ", "  let rawValue: String", bg: "\u{001B}[48;5;52m", fg: "\u{001B}[38;5;217m"))
                body.append(diffRow("  13 + ", "  let cartID: UUID", bg: "\u{001B}[48;5;22m", fg: "\u{001B}[38;5;157m"))
                body.append(diffRow("  14 + ", "  let attempt: Int", bg: "\u{001B}[48;5;22m", fg: "\u{001B}[38;5;157m"))
                body.append(diffRow("  15 + ", "  var headerValue: String { \"\\(cartID)-\\(attempt)\" }", bg: "\u{001B}[48;5;22m", fg: "\u{001B}[38;5;157m"))
                body.append("  \u{001B}[2m 16\u{001B}[0m   }")
                body.append("")
            }

            if rows >= 56 {
                body.append("\u{001B}[32m●\u{001B}[0m \u{001B}[1mUpdate\u{001B}[0m(Sources/Checkout/PaymentSheetStore.swift)")
                body.append("  \u{001B}[2m└ Added 3 lines, removed 1 line\u{001B}[0m")
                body.append("  \u{001B}[2m 87\u{001B}[0m   func handleDeclinedCard(_ error: PaymentError) {")
                body.append(diffRow("  88 - ", "  cart.removeAll()", bg: "\u{001B}[48;5;52m", fg: "\u{001B}[38;5;217m"))
                body.append(diffRow("  88 + ", "  attemptCount += 1", bg: "\u{001B}[48;5;22m", fg: "\u{001B}[38;5;157m"))
                body.append(diffRow("  89 + ", "  retryBanner = .declined(error.localizedDescription)", bg: "\u{001B}[48;5;22m", fg: "\u{001B}[38;5;157m"))
                body.append(diffRow("  90 + ", "  cart.preserveSelectionForRetry()", bg: "\u{001B}[48;5;22m", fg: "\u{001B}[38;5;157m"))
                body.append("  \u{001B}[2m 91\u{001B}[0m   }")
                body.append("")
            }

            body.append("\u{001B}[32m●\u{001B}[0m \u{001B}[1mUpdate\u{001B}[0m(Sources/Checkout/PaymentRetry.swift)")
            body.append("  \u{001B}[2m└ Added 2 lines, removed 1 line\u{001B}[0m")
            body.append("  \u{001B}[2m 32\u{001B}[0m   func retryPayment(_ cart: Cart) async throws {")
            body.append(diffRow("  33 - ", "  return try await submit(cart, keepingItems: false)", bg: "\u{001B}[48;5;52m", fg: "\u{001B}[38;5;217m"))
            body.append(diffRow("  33 + ", "  let key = IdempotencyKey(cartID: cart.id, attempt: n)", bg: "\u{001B}[48;5;22m", fg: "\u{001B}[38;5;157m"))
            body.append(diffRow("  34 + ", "  return try await submit(cart, keepingItems: true)", bg: "\u{001B}[48;5;22m", fg: "\u{001B}[38;5;157m"))
            body.append("  \u{001B}[2m 35\u{001B}[0m   }")
            body.append("")

            body.append("\u{001B}[32m●\u{001B}[0m \u{001B}[1mUpdate\u{001B}[0m(Tests/CheckoutFlowTests.swift)")
            body.append("  \u{001B}[2m└ Added 2 lines, removed 1 line\u{001B}[0m")
            body.append("  \u{001B}[2m 58\u{001B}[0m   @Test func declinedCardKeepsCartForRetry() async {")
            body.append(diffRow("  59 - ", "  #expect(checkout.cart.items.isEmpty)", bg: "\u{001B}[48;5;52m", fg: "\u{001B}[38;5;217m"))
            body.append(diffRow("  59 + ", "  #expect(checkout.cart.items == initialItems)", bg: "\u{001B}[48;5;22m", fg: "\u{001B}[38;5;157m"))
            body.append(diffRow("  60 + ", "  #expect(checkout.retryBanner != nil)", bg: "\u{001B}[48;5;22m", fg: "\u{001B}[38;5;157m"))
            body.append("  \u{001B}[2m 61\u{001B}[0m   }")
            body.append("")

            body.append("\u{001B}[32m●\u{001B}[0m \u{001B}[1mBash\u{001B}[0m(swift test --filter CheckoutFlowTests)")
            body.append("  \u{001B}[32m└ ✓ 18 tests passed in 4.2s\u{001B}[0m")
            if rows >= 44 {
                body.append("  \u{001B}[2m  • testDeclinedCardPreservesCartItems (0.14s)\u{001B}[0m")
                body.append("  \u{001B}[2m  • testRetryReusesIdempotencyKeyAcrossAttempts (0.21s)\u{001B}[0m")
                body.append("  \u{001B}[2m  • testDismissingSheetClearsRetryBanner (0.09s)\u{001B}[0m")
            }
            if rows >= 54 {
                body.append("")
                body.append("\u{001B}[32m●\u{001B}[0m \u{001B}[1mBash\u{001B}[0m(git diff --stat)")
                body.append("  \u{001B}[2m  Sources/Checkout/CheckoutView.swift   | 3 ++-\u{001B}[0m")
                body.append("  \u{001B}[2m  Sources/Checkout/IdempotencyKey.swift | 4 +++-\u{001B}[0m")
                body.append("  \u{001B}[2m  Sources/Checkout/PaymentRetry.swift   | 3 ++-\u{001B}[0m")
                body.append("  \u{001B}[2m  Tests/CheckoutFlowTests.swift         | 3 ++-\u{001B}[0m")
            }
            body.append("")

            let summaryLines = wrap(
                "Retry keeps every item in the cart and attaches a stable IdempotencyKey across attempts. All 18 unit tests pass; ready to run the declined-card UI test.",
                indent: "  ")
            if let first = summaryLines.first {
                body.append("\u{001B}[32m●\u{001B}[0m " + String(first.dropFirst(2)))
                body.append(contentsOf: summaryLines.dropFirst())
            }
            body.append("")
            let editedSummary = rows >= 50 ? "4 files edited (+9 -4)" : (rows >= 40 ? "3 files edited (+6 -3)" : "2 files edited (+4 -2)")
            body.append("\u{001B}[2m✽ Worked for 36s · \(editedSummary)\u{001B}[0m")

            let rule = "\u{001B}[2;38;5;240m" + String(repeating: "─", count: cols) + "\u{001B}[0m"
            let promptLine = "\u{001B}[1;36m›\u{001B}[0m " + clip("Run the UI test before commit?", maxWidth: max(12, cols - 4)) + "\u{001B}[7m \u{001B}[0m"
            let statusBar: String
            if cols >= 72 {
                statusBar = "  \u{001B}[38;5;215m[Claude Opus]\u{001B}[0m \u{001B}[2m│\u{001B}[0m storefront \u{001B}[36mgit:(checkout*)\u{001B}[0m \u{001B}[2m│\u{001B}[0m Context \u{001B}[32m████\u{001B}[2m░░\u{001B}[0m 18% \u{001B}[2m│\u{001B}[0m 5h 12% · 7d 34%"
            } else {
                statusBar = "  \u{001B}[38;5;215m[Opus]\u{001B}[0m \u{001B}[2m│\u{001B}[0m storefront \u{001B}[36m(checkout*)\u{001B}[0m \u{001B}[2m│\u{001B}[0m 18%"
            }
            let modeHint = "  \u{001B}[38;5;141m▸▸ accept edits on\u{001B}[0m \u{001B}[2m(shift+tab to cycle)\u{001B}[0m"
            let footer = [rule, promptLine, rule, statusBar, modeHint]

            let maxBodyRows = max(4, rows - footer.count - 1)
            if body.count > maxBodyRows {
                body = Array(body.suffix(maxBodyRows))
            }
            let fillerCount = max(1, rows - body.count - footer.count)
            let allLines = body + Array(repeating: "", count: fillerCount) + footer
            // Hide the hardware cursor (\e[?25l) so only the prompt cursor block renders.
            return "\u{001B}[?25l\u{001B}[2J\u{001B}[H" + allLines.joined(separator: "\r\n")
        }

        static let devServerOutput = """
            \u{001B}[2J\u{001B}[Hdeveloper@studio ~/workspace/heeler/landing % npm run dev\r
            \r
            \u{001B}[2m> heeler-landing@0.0.0 dev\u{001B}[0m\r
            \u{001B}[2m> astro dev\u{001B}[0m\r
            \r
            \u{001B}[32m astro  v5.14.1 ready in 412 ms\u{001B}[0m\r
            \r
            ┃ Local    http://localhost:4321/\r
            ┃ Network  use --host to expose\r
            \r
            \u{001B}[2m14:02:11 watching for file changes...\u{001B}[0m\r
            \u{001B}[2m14:02:38 [200] / 18ms\u{001B}[0m
            """

        static let shellPromptOutput = """
            \u{001B}[2J\u{001B}[H\u{001B}[32m➜\u{001B}[0m  \u{001B}[36m~\u{001B}[0m\u{0020}
            """

        static func makeDefaults() -> UserDefaults {
            let suiteName = AppIdentity.qualified("demo-screenshots.\(UUID().uuidString)")
            return UserDefaults(suiteName: suiteName) ?? UserDefaults()
        }

        static let sidebarLayoutData = Data(
            #"{"v":1,"agent_panel_sort":"priority","sidebar":{"agents":{"rows":[[{"token":"terminal_title_stripped"}],[{"token":"workspace"}]]}}}"#.utf8)

        @MainActor
        static func makeConsoleStore(includesSwarm: Bool = false) -> ConsoleStore {
            let defaults = makeDefaults()
            // The demo's Hosts have no SSH for gh to run over, so the GitHub
            // tab starts off and the tab bar keeps its screenshot layout.
            defaults.set(false, forKey: GitHubSettings.enabledKey)
            return ConsoleStore(
                snapshotRetryDelay: .seconds(30),
                pins: PinnedAgentsStore(defaults: defaults),
                rowLayouts: AgentRowLayoutStore(defaults: defaults),
                dismissedLaunchNotices: ChatLaunchNoticeDismissalStore(defaults: defaults),
                usageSettings: AgentUsageSettings(defaults: defaults),
                gitHubSettings: GitHubSettings(defaults: defaults),
                makeSession: { host, subscriptions in
                    EventsSession(
                        subscriptions: subscriptions,
                        connect: { try transport(for: host, includesSwarm: includesSwarm) },
                        reconnectPolicy: ReconnectPolicy(
                            initialDelay: .seconds(30), multiplier: 1, maxDelay: .seconds(30)),
                        keepalive: nil)
                },
                // The demo's Hosts have no SSH for a preview to dial.
                connectPortPreview: nil)
        }

        private static func snapshot(
            agents: [AgentInfo], workspaces: [WorkspaceInfo],
            shells: [(pane: PaneInfo, tab: TabInfo)] = []
        ) -> SessionSnapshot {
            SessionSnapshot(
                agents: agents,
                layouts: [],
                panes: shells.map(\.pane),
                protocolVersion: 17,
                tabs: shells.map(\.tab),
                version: "0.7.5-demo",
                workspaces: workspaces)
        }

        private static func agent(
            paneID: String,
            status: AgentStatus,
            workspaceID: String,
            kind: String,
            name: String,
            title: String,
            cwd: String
        ) -> AgentInfo {
            let sample = DemoScreenshotMode.showsPiChat ? DemoPiChatSample.identity(forPane: paneID) : nil
            return AgentInfo(
                agentStatus: status,
                focused: false,
                paneID: paneID,
                revision: 1,
                tabID: "\(workspaceID):t1",
                terminalID: "terminal:\(paneID)",
                workspaceID: workspaceID,
                agent: sample?.kind ?? kind,
                agentSession: DemoChatSample.session(forPane: paneID),
                cwd: cwd,
                name: sample?.name ?? name,
                terminalTitleStripped: sample?.title ?? title)
        }

        /// A plain shell pane alone in its own tab, as `tab.create` leaves it.
        private static func shell(
            paneID: String,
            workspaceID: String,
            tab: Int,
            label: String? = nil,
            title: String,
            cwd: String
        ) -> (pane: PaneInfo, tab: TabInfo) {
            let tabID = "\(workspaceID):t\(tab)"
            return (
                PaneInfo(
                    agentStatus: .unknown,
                    focused: false,
                    paneID: paneID,
                    revision: 1,
                    tabID: tabID,
                    terminalID: "terminal:\(paneID)",
                    workspaceID: workspaceID,
                    cwd: cwd,
                    foregroundCwd: cwd,
                    terminalTitleStripped: title),
                TabInfo(
                    agentStatus: .unknown,
                    focused: false,
                    label: label ?? String(tab),
                    number: tab,
                    paneCount: 1,
                    tabID: tabID,
                    workspaceID: workspaceID)
            )
        }

        private static func workspace(
            id: String,
            label: String,
            repo: String,
            isLinkedWorktree: Bool = false
        ) -> WorkspaceInfo {
            let repoRoot = isLinkedWorktree ? "/source/\(repo)" : "/workspace/\(repo)"
            return WorkspaceInfo(
                activeTabID: "\(id):t1",
                agentStatus: .unknown,
                focused: false,
                label: label,
                number: 1,
                paneCount: 1,
                tabCount: 1,
                workspaceID: id,
                worktree: WorkspaceWorktreeInfo(
                    checkoutPath: "/workspace/\(repo)",
                    isLinkedWorktree: isLinkedWorktree,
                    repoKey: "\(repoRoot)/.git",
                    repoName: repo,
                    repoRoot: repoRoot))
        }
    }

    struct DemoHostProfile: Sendable {
        let snapshot: SessionSnapshot
        let terminalOutputs: [String: String]
        /// Connects, then fails every snapshot: a Host out of sync.
        var snapshotFailure: TransportError?
        /// What `plugin.list` reports for the Heeler plugin.
        var plugin: Result<HeelerPluginInstallation?, TransportError> = .success(
            HeelerPluginInstallation(
                pluginRoot: DemoScreenshotFixture.pluginRoot,
                version: HeelerPluginCompatibility.bundled.description))
    }

    /// Preflight for screenshot Hosts: the Host detail's own connection,
    /// served like the Console's.
    private struct DemoPreflightConnector: TransportConnector {
        func connect(settings: SSHTransportSettings) async throws -> any Transport {
            guard
                let host = DemoScreenshotFixture.hosts.first(where: {
                    $0.answers(toAddress: settings.host)
                })
            else {
                throw TransportError.sshUnreachable(detail: "No demo Host at this address.")
            }
            return try DemoScreenshotFixture.transport(for: host)
        }
    }

    /// Each demo Host's plugin config files, shared by every connection to
    /// it and gone when the process ends.
    private actor DemoPluginFiles {
        static let shared = DemoPluginFiles()
        private var files: [String: Data] = [:]

        func read(_ name: String, hostID: Host.ID) -> Data? {
            files["\(hostID.uuidString)/\(name)"]
        }

        func write(_ data: Data, to name: String, hostID: Host.ID) {
            files["\(hostID.uuidString)/\(name)"] = data
        }
    }

    /// Invented Changes for screenshot mode, one Checkout per demo Agent
    /// directory. Each patch is git-diff text parsed by `GitProbe`. Counts
    /// and header totals are counted from those parsed lines, so the list
    /// and the diff stay in step.
    enum DemoChangesSample {
        private static let missingFileMessage = "No sample diff for this file."
        private static let missingDirectoryMessage = "No sample listing for this directory."
        private static let longReceiptLine =
            "let receiptFooter = \"A declined payment keeps the cart, the chosen "
            + "shipping method, and any applied store credit so the customer can "
            + "retry without starting over.\""

        private static let checkouts: [String: SampleCheckout] = {
            var samples: [String: SampleCheckout] = [:]
            for sample in [storefront(), paymentsAPI(), linkedWorktree(), productDocs()] {
                samples[sample.topLevel] = sample
            }
            return samples
        }()

        static func read(_ request: ChangesReadRequest) throws -> CheckoutChangesRead {
            guard let checkout = checkouts[request.directory] else {
                throw ChangesReadError.notAGitWorkingTree
            }
            return makeRead(checkout)
        }

        static func patch(_ request: FilePatchRequest) throws -> FilePatch {
            guard let checkout = checkout(topLevel: request.topLevel),
                let file = sampleFile(in: checkout, path: request.path)
            else {
                throw ChangesReadError.gitFailed(missingFileMessage)
            }
            return parsedPatch(for: file)
        }

        static func listUntrackedDirectory(
            _ request: UntrackedDirectoryRequest
        ) throws -> UntrackedDirectoryListing {
            guard let checkout = checkout(topLevel: request.topLevel),
                let directory = checkout.directories.first(where: {
                    Data($0.path.utf8) == request.directory
                })
            else {
                throw ChangesReadError.gitFailed(missingDirectoryMessage)
            }
            let entries = directory.children.map { child in
                ChangedFile(
                    path: Data(child.path.utf8), originalPath: nil, kind: .untracked, staging: nil)
            }.sorted { $0.path.lexicographicallyPrecedes($1.path) }
            return UntrackedDirectoryListing(
                directory: request.directory,
                entries: entries,
                total: entries.count,
                isTruncated: false,
                isSeparateRepository: false,
                limitNotice: nil)
        }

        /// The blocked reviewer Agent. One modified file carries the
        /// side-by-side screenshot shape.
        private static func storefront() -> SampleCheckout {
            SampleCheckout(
                topLevel: "/workspace/storefront",
                branch: "checkout-retry",
                commit: "4f1a9c2e8b7d6a5031e4f8c9b2a7d6e5f0c1b3a4",
                upstream: "origin/checkout-retry",
                ahead: 2,
                behind: 0,
                subject: "Keep the cart when a payment retry fails",
                committedAgo: 40 * 60,
                files: [
                    SampleFile(
                        path: "Resources/checkout-hero.png",
                        kind: .modified,
                        staging: .unstaged,
                        body: .binary),
                    SampleFile(
                        path: "Sources/Checkout/CartStore.swift",
                        kind: .modified,
                        staging: .unstaged,
                        body: .hunks([
                            hunk(9, 9, "func applyRetry()",
                                context("guard let saved = savedCart else { return }"),
                                removed("saved.clear()"),
                                added("items = saved.items"),
                                context("shipping = saved.shipping")),
                        ])),
                    SampleFile(
                        path: "Sources/Checkout/CheckoutView.swift",
                        kind: .modified,
                        staging: .both,
                        body: .hunks([
                            hunk(18, 18, "struct CheckoutView",
                                context("var cart: Cart"),
                                removed("Text(cart.totalText)"),
                                added("CartTotal(cart)"),
                                context("RetryBanner(cart: cart)")),
                        ])),
                    SampleFile(
                        path: "Sources/Checkout/PaymentCoordinator.swift",
                        kind: .modified,
                        staging: .unstaged,
                        body: .hunks([
                            hunk(12, 12, "func retryPayment()",
                                context("let cart = loadSavedCart()"),
                                removed("discardCart()"),
                                removed("clearShippingMethod()"),
                                removed("resetStoreCredit()"),
                                added("keepCartForRetry()"),
                                context("return cart")),
                            hunk(40, 38, "func showRetryBanner()",
                                added("showBanner(beside: cart.total)"),
                                added("rememberShippingMethod()"),
                                added(longReceiptLine, missingNewline: true)),
                        ])),
                    SampleFile(
                        path: "Sources/Checkout/PaymentSheet.swift",
                        originalPath: "Sources/Checkout/LegacyPaymentSheet.swift",
                        kind: .renamed,
                        staging: .staged,
                        body: .hunks([
                            hunk(8, 8, "struct PaymentSheet",
                                context("let title: String"),
                                removed("var showsLegacyTotal: Bool"),
                                added("var showsCartTotal: Bool"),
                                context("let currencyCode: String")),
                        ])),
                    SampleFile(
                        path: "Sources/Checkout/RetryBanner.swift",
                        kind: .added,
                        staging: .staged,
                        body: .hunks([
                            hunk(0, 1, "struct RetryBanner",
                                added("struct RetryBanner {"),
                                added("    let message: String"),
                                added("    var canRetry: Bool { !message.isEmpty }"),
                                added("}")),
                        ])),
                    SampleFile(
                        path: "Tests/CheckoutTests/CheckoutFlowTests.swift",
                        kind: .modified,
                        staging: .unstaged,
                        body: .hunks([
                            hunk(14, 14, "func testRetryKeepsItems()",
                                context("let cart = CartStore()"),
                                removed("cart.apply(.decline)"),
                                added("cart.apply(.retry)"),
                                context("check(cart.items.count == 2)")),
                        ])),
                    SampleFile(
                        path: "Tests/CheckoutTests/PaymentRetryTests.swift",
                        kind: .untracked,
                        body: .hunks([
                            hunk(0, 1, "func testDeclinedPaymentKeepsTheCart()",
                                added("func testDeclinedPaymentKeepsTheCart() {"),
                                added("    let cart = CartStore()"),
                                added("    cart.apply(.retry)"),
                                added("    check(cart.items.isEmpty == false)"),
                                added("}")),
                        ])),
                ],
                directories: [
                    SampleDirectory(
                        path: "Fixtures/receipts/",
                        children: [
                            SampleFile(
                                path: "Fixtures/receipts/sample-approved.txt",
                                kind: .untracked,
                                body: .hunks([
                                    hunk(0, 1, "approved receipt",
                                        added("status: approved"),
                                        added("cart: kept"),
                                        added("retry: allowed")),
                                ])),
                            SampleFile(
                                path: "Fixtures/receipts/sample-declined.txt",
                                kind: .untracked,
                                body: .hunks([
                                    hunk(0, 1, "declined receipt",
                                        added("status: declined"),
                                        added("cart: kept"),
                                        added("retry: offered")),
                                ])),
                        ]),
                ])
        }

        private static func paymentsAPI() -> SampleCheckout {
            SampleCheckout(
                topLevel: "/workspace/payments-api",
                branch: "webhook-retries",
                commit: "91ab34cd78ef12a0b6c5d4e3f2019abc8def7654",
                upstream: "origin/webhook-retries",
                ahead: 1,
                behind: 0,
                subject: "Retry a declined webhook without dropping the event",
                committedAgo: 2 * 60 * 60,
                files: [
                    SampleFile(
                        path: "Sources/Webhooks/EventLedger.swift",
                        kind: .added,
                        staging: .staged,
                        body: .hunks([
                            hunk(0, 1, "struct EventLedger",
                                added("struct EventLedger {"),
                                added("    var pending: [String] = []"),
                                added("    mutating func keep(_ event: String) { pending.append(event) }"),
                                added("}")),
                        ])),
                    SampleFile(
                        path: "Sources/Webhooks/RetryPolicy.swift",
                        kind: .modified,
                        staging: .unstaged,
                        body: .hunks([
                            hunk(6, 6, "func nextDelay(after attempt: Int)",
                                context("if attempt > 4 { return nil }"),
                                removed("return 1"),
                                added("return min(30, attempt * 2)"),
                                context("return nil")),
                        ])),
                    SampleFile(
                        path: "Tests/WebhookTests/RetryPolicyTests.swift",
                        kind: .untracked,
                        body: .hunks([
                            hunk(0, 1, "func testSecondAttemptWaitsLonger()",
                                added("func testSecondAttemptWaitsLonger() {"),
                                added("    check(RetryPolicy().nextDelay(after: 2) == 4)"),
                                added("}")),
                        ])),
                ])
        }

        /// Linked Worktree. The path is the one the demo fixture already uses.
        private static func linkedWorktree() -> SampleCheckout {
            SampleCheckout(
                topLevel: "/workspace/heeler",
                isLinkedWorktree: true,
                branch: "attach-polish",
                commit: "0a1b2c3d4e5f60718293a4b5c6d7e8f901234567",
                upstream: "origin/attach-polish",
                ahead: 3,
                behind: 1,
                subject: "Name the attach controls for spoken review",
                committedAgo: 3 * 60 * 60,
                files: [
                    SampleFile(
                        path: "Sources/Attach/AttachChrome.swift",
                        kind: .modified,
                        staging: .unstaged,
                        body: .hunks([
                            hunk(4, 4, "struct AttachChrome",
                                context("var title: String"),
                                removed("var subtitle: String"),
                                added("var spokenTitle: String"),
                                context("var isLive: Bool")),
                        ])),
                    SampleFile(
                        path: "Sources/Attach/SpokenLabels.swift",
                        kind: .modified,
                        staging: .unstaged,
                        body: .hunks([
                            hunk(2, 2, "func label(for control: AttachControl)",
                                context("switch control {"),
                                removed("case .send: return \"Send\""),
                                added("case .send: return \"Send message\""),
                                context("}")),
                        ])),
                ])
        }

        private static func productDocs() -> SampleCheckout {
            SampleCheckout(
                topLevel: "/workspace/product-docs",
                branch: "setup-guide",
                commit: "aabbccddeeff00112233445566778899abcdef01",
                upstream: "origin/setup-guide",
                ahead: 1,
                behind: 2,
                subject: "Rewrite the first-run setup steps",
                committedAgo: 26 * 60 * 60,
                files: [
                    SampleFile(
                        path: "guide/first-run.md",
                        kind: .modified,
                        staging: .unstaged,
                        body: .hunks([
                            hunk(3, 3, "First run",
                                context("Open the app and add a machine."),
                                removed("Paste a key into the terminal."),
                                added("Create a key on the device, then confirm the fingerprint."),
                                context("The machine stays reachable after the app closes.")),
                        ])),
                    SampleFile(
                        path: "guide/troubleshooting.md",
                        kind: .untracked,
                        body: .hunks([
                            hunk(0, 1, "When a connection stops",
                                added("# When a connection stops"),
                                added("Check the address, then try again."),
                                added("A refused connection leaves the previous notes on screen.")),
                        ])),
                ])
        }

        private static func makeRead(_ checkout: SampleCheckout) -> CheckoutChangesRead {
            let files = sortedForList(
                checkout.files.map(changedFile)
                    + checkout.directories.map { directory in
                        ChangedFile(
                            path: Data(directory.path.utf8), originalPath: nil,
                            kind: .untracked, staging: nil)
                    })
            return CheckoutChangesRead(
                changes: CheckoutChanges(
                    checkout: CheckoutLocation(
                        topLevel: Data(checkout.topLevel.utf8),
                        isLinkedWorktree: checkout.isLinkedWorktree,
                        displayPath: checkout.topLevel),
                    head: CheckoutHead(
                        branch: .named(checkout.branch),
                        commit: checkout.commit,
                        latestCommit: LatestCommit(
                            subject: checkout.subject,
                            committedAt: Date().addingTimeInterval(-checkout.committedAgo)),
                        upstream: CheckoutUpstream(
                            name: checkout.upstream,
                            state: .tracking(ahead: checkout.ahead, behind: checkout.behind))),
                    files: files,
                    totals: totals(for: files)),
                directoryPrefix: Data())
        }

        private static func changedFile(_ file: SampleFile) -> ChangedFile {
            ChangedFile(
                path: Data(file.path.utf8),
                originalPath: file.originalPath.map { Data($0.utf8) },
                kind: file.kind,
                staging: file.staging,
                lineCounts: lineCounts(kind: file.kind, patch: parsedPatch(for: file)))
        }

        private static func lineCounts(kind: ChangedFile.Kind, patch: FilePatch) -> LineCounts? {
            guard kind != .untracked else { return nil }
            if patch.files.contains(where: \.isBinary) { return .binary }
            var added = 0
            var removed = 0
            for diff in patch.files {
                for hunk in diff.hunks {
                    for line in hunk.lines {
                        switch line.kind {
                        case .added: added += 1
                        case .removed: removed += 1
                        case .context: break
                        }
                    }
                }
            }
            return .lines(added: added, removed: removed)
        }

        private static func totals(for files: [ChangedFile]) -> ChangesTotals {
            var totals = ChangesTotals()
            for file in files {
                if file.kind == .untracked {
                    totals.untrackedItems += 1
                } else {
                    totals.trackedFiles += 1
                }
                if case .lines(let added, let removed) = file.lineCounts {
                    totals.added += added
                    totals.removed += removed
                }
            }
            return totals
        }

        private static func sortedForList(_ files: [ChangedFile]) -> [ChangedFile] {
            files.sorted { lhs, rhs in
                let lhsConflicted = lhs.kind == .conflicted
                let rhsConflicted = rhs.kind == .conflicted
                if lhsConflicted != rhsConflicted { return lhsConflicted }
                return lhs.path.lexicographicallyPrecedes(rhs.path)
            }
        }

        private static func parsedPatch(for file: SampleFile) -> FilePatch {
            let text = patchLines(for: file).joined(separator: "\n") + "\n"
            return FilePatch(
                files: GitProbe.parsePatchFiles(Data(text.utf8), isTruncated: false),
                isTruncated: false)
        }

        private static func patchLines(for file: SampleFile) -> [String] {
            let oldHeader = file.originalPath ?? file.path
            var lines = ["diff --git a/\(oldHeader) b/\(file.path)"]
            switch file.body {
            case .binary:
                lines.append("index a1b2c3d..e4f5a6b 100644")
                lines.append("Binary files a/\(file.path) and b/\(file.path) differ")
            case .hunks(let hunks):
                if file.kind == .renamed, let original = file.originalPath {
                    lines.append("similarity index 86%")
                    lines.append("rename from \(original)")
                    lines.append("rename to \(file.path)")
                }
                if file.kind == .added || file.kind == .untracked {
                    lines.append("new file mode 100644")
                }
                lines.append("index a1b2c3d..e4f5a6b 100644")
                let oldBody: String? =
                    (file.kind == .added || file.kind == .untracked)
                    ? nil : (file.originalPath ?? file.path)
                let newBody: String? = file.kind == .deleted ? nil : file.path
                lines.append("--- \(prefixed(oldBody, prefix: "a"))")
                lines.append("+++ \(prefixed(newBody, prefix: "b"))")
                for hunk in hunks {
                    lines.append(contentsOf: hunkLines(hunk))
                }
            }
            return lines
        }

        private static func prefixed(_ path: String?, prefix: String) -> String {
            guard let path else { return "/dev/null" }
            return "\(prefix)/\(path)"
        }

        private static func hunkLines(_ hunk: SampleHunk) -> [String] {
            let oldCount = hunk.lines.filter { $0.kind != .added }.count
            let newCount = hunk.lines.filter { $0.kind != .removed }.count
            var lines = [
                "@@ -\(hunk.oldStart),\(oldCount) +\(hunk.newStart),\(newCount) @@ \(hunk.section)"
            ]
            for line in hunk.lines {
                let prefix =
                    switch line.kind {
                    case .context: " "
                    case .added: "+"
                    case .removed: "-"
                    }
                lines.append(prefix + line.text)
                if line.missingNewline {
                    lines.append("\\ No newline at end of file")
                }
            }
            return lines
        }

        private static func hunk(
            _ oldStart: Int, _ newStart: Int, _ section: String, _ lines: SampleLine...
        ) -> SampleHunk {
            SampleHunk(oldStart: oldStart, newStart: newStart, section: section, lines: lines)
        }

        private static func context(_ text: String) -> SampleLine {
            SampleLine(kind: .context, text: text)
        }

        private static func added(_ text: String, missingNewline: Bool = false) -> SampleLine {
            SampleLine(kind: .added, text: text, missingNewline: missingNewline)
        }

        private static func removed(_ text: String) -> SampleLine {
            SampleLine(kind: .removed, text: text)
        }

        private static func checkout(topLevel: Data) -> SampleCheckout? {
            checkouts.values.first { Data($0.topLevel.utf8) == topLevel }
        }

        private static func sampleFile(in checkout: SampleCheckout, path: Data) -> SampleFile? {
            if let file = checkout.files.first(where: { Data($0.path.utf8) == path }) {
                return file
            }
            for directory in checkout.directories {
                if let child = directory.children.first(where: { Data($0.path.utf8) == path }) {
                    return child
                }
            }
            return nil
        }

        private struct SampleCheckout: Sendable {
            var topLevel: String
            var isLinkedWorktree = false
            var branch: String
            var commit: String
            var upstream: String
            var ahead: Int
            var behind: Int
            var subject: String
            var committedAgo: TimeInterval
            var files: [SampleFile]
            var directories: [SampleDirectory] = []
        }

        private struct SampleDirectory: Sendable {
            var path: String
            var children: [SampleFile]
        }

        private struct SampleFile: Sendable {
            var path: String
            var originalPath: String? = nil
            var kind: ChangedFile.Kind
            var staging: ChangedFile.Staging? = nil
            var body: SampleBody
        }

        private enum SampleBody: Sendable {
            case hunks([SampleHunk])
            case binary
        }

        private struct SampleHunk: Sendable {
            var oldStart: Int
            var newStart: Int
            var section: String
            var lines: [SampleLine]
        }

        private struct SampleLine: Sendable {
            enum Kind: Equatable, Sendable {
                case context
                case added
                case removed
            }

            var kind: Kind
            var text: String
            var missingNewline = false
        }
    }

    /// Invented Usage for screenshot Hosts: both programs over 30 days that
    /// end today in the requested time zone, with Usage Limits that reset
    /// in the future so no demo window reads as expired. The build Host
    /// reports its own figures, so All Hosts visibly adds two Hosts up.
    ///
    /// Claude Code Accounts follow the demo Host's Account file, which the
    /// Accounts sheet edits in memory. The studio Host starts with the
    /// Default Account, `claude-2` and a `work` Account on an unmounted
    /// volume, and suggests two more; the build Host keeps one Account.
    enum DemoUsageSample {
        private struct Profile {
            let claudeDays: [Int]
            let codexDays: [Int]
            let agyDays: [Int]
            let claudeModels: [String]
            let codexModels: [String]
            let agyModels: [String]
            let claudeDirectories: [String]
            let codexDirectories: [String]
            let agyDirectories: [String]
            let claudePercents: (Double, Double)
            let codexPercents: (Double, Double)
            let agyPercents: (Double, Double)
            let home: String
        }

        /// A Claude Code directory the demo Host holds, besides the
        /// Default Account's: its days and its own limits.
        private struct AccountProfile {
            let days: [Int]
            let percents: (Double, Double)
        }

        private static let studio = Profile(
            claudeDays: [
                41, 0, 0, 63, 72, 58, 80, 35, 0, 66, 91, 77, 84, 52, 12, 0, 70, 88, 95, 61,
                74, 30, 0, 82, 99, 76, 90, 68, 85, 47,
            ],
            codexDays: [
                12, 0, 0, 18, 25, 9, 31, 14, 0, 22, 27, 35, 19, 16, 4, 0, 26, 30, 21, 33,
                24, 8, 0, 29, 38, 27, 34, 22, 31, 17,
            ],
            agyDays: [
                8, 0, 0, 11, 15, 7, 19, 10, 0, 14, 18, 21, 13, 9, 3, 0, 16, 20, 14, 22,
                15, 6, 0, 18, 24, 17, 21, 14, 19, 12,
            ],
            claudeModels: ["claude-opus-4-5", "claude-sonnet-4-5"],
            codexModels: ["gpt-5.3-codex"],
            agyModels: ["gemini-4-carbon-high", "gemini-4-hydrogen-medium"],
            claudeDirectories: ["/Users/demo/src/storefront", "/Users/demo/src/payments-api"],
            codexDirectories: ["/Users/demo/src/payments-api", "/Users/demo/src/product-docs"],
            agyDirectories: ["/Users/demo/src/storefront", "/Users/demo/src/product-docs"],
            claudePercents: (34, 61), codexPercents: (22, 47), agyPercents: (18, 36),
            home: DemoChatSample.home)

        private static let build = Profile(
            claudeDays: [
                18, 22, 9, 25, 30, 14, 11, 20, 27, 52, 64, 38, 17, 9, 21, 26, 19, 23, 12, 8,
                24, 31, 46, 58, 33, 20, 15, 28, 22, 26,
            ],
            codexDays: [
                30, 41, 58, 47, 26, 19, 22, 35, 29, 24, 31, 27, 18, 33, 61, 72, 49, 30, 21, 25,
                28, 34, 26, 19, 23, 38, 55, 63, 42, 36,
            ],
            agyDays: [
                9, 12, 16, 14, 8, 6, 7, 11, 9, 8, 10, 9, 6, 11, 18, 22, 15, 9, 7, 8,
                9, 11, 8, 6, 7, 12, 17, 19, 13, 11,
            ],
            claudeModels: ["claude-sonnet-4-5", "claude-haiku-4-5"],
            codexModels: ["gpt-5.3-codex", "gpt-5.2"],
            agyModels: ["gemini-4-carbon-high", "gemini-4-hydrogen-medium"],
            claudeDirectories: ["/home/builder/ci/infra", "/srv/builds/mobile"],
            codexDirectories: ["/home/builder/ci/api-gateway", "/srv/builds/mobile"],
            agyDirectories: ["/home/builder/ci/infra", "/srv/builds/mobile"],
            claudePercents: (48, 39), codexPercents: (26, 48), agyPercents: (31, 44),
            home: "/home/builder")

        /// The studio Host's other Claude Code directories. `claude-2` runs
        /// closer to its limits than the Default Account.
        private static let studioAccounts: [String: AccountProfile] = [
            "\(DemoChatSample.home)/.claude-2": AccountProfile(
                days: [
                    22, 0, 0, 31, 40, 18, 52, 26, 0, 35, 48, 41, 57, 29, 8, 0, 44, 61, 70, 38,
                    49, 17, 0, 55, 72, 50, 63, 41, 58, 33,
                ],
                percents: (84, 52)),
            "\(DemoChatSample.home)/.claude-team": AccountProfile(
                days: [
                    0, 0, 0, 0, 0, 0, 0, 10, 12, 9, 0, 0, 14, 18, 11, 0, 0, 16, 20, 13,
                    0, 0, 9, 15, 17, 12, 0, 0, 19, 14,
                ],
                percents: (21, 38)),
            "\(DemoChatSample.home)/.claude-work": AccountProfile(
                days: [
                    5, 0, 0, 6, 8, 4, 7, 3, 0, 6, 9, 5, 7, 4, 2, 0, 6, 8, 9, 5,
                    7, 3, 0, 8, 9, 6, 8, 5, 7, 4,
                ],
                percents: (9, 17)),
        ]

        /// What the studio Host's plugin suggests while the directories are
        /// neither added nor ignored.
        private static let studioSuggestions: [(directory: String, name: String, source: String)] = [
            ("\(DemoChatSample.home)/.claude-team", "claude-team", "agent"),
            ("\(DemoChatSample.home)/.claude-work", "claude-work", "home"),
        ]

        /// The studio Host's Account file before the user changes it; other
        /// demo Hosts start without one.
        static func initialAccountFile(for hostID: Host.ID) -> Data? {
            guard hostID == DemoScreenshotFixture.studioHostID else { return nil }
            let file: [String: Any] = [
                "version": 1,
                "claude": [
                    "defaultName": NSNull(),
                    "accounts": [
                        ["id": "c2d7a1f0", "directory": "\(DemoChatSample.home)/.claude-2", "name": "claude-2"],
                        ["id": "9be41c07", "directory": "/Volumes/T7/.claude", "name": "work"],
                    ],
                    "ignored": [String](),
                ],
            ]
            return try? JSONSerialization.data(withJSONObject: file)
        }

        /// The demo home's symbolic link, to the directory it resolves to.
        private static let homeLinks = [
            "\(DemoChatSample.home)/claude-shared": "\(DemoChatSample.home)/.claude-team",
        ]

        /// Plain folders the demo home holds beside Claude Code's.
        private static let homeFolders = ["Documents", "Projects"].map { "\(DemoChatSample.home)/\($0)" }

        /// `path` with a demo link in it replaced by its target, as a
        /// following stat sees it.
        private static func resolvingLinks(_ path: String) -> String {
            for (link, target) in homeLinks {
                if path == link { return target }
                if path.hasPrefix(link + "/") { return target + path.dropFirst(link.count) }
            }
            return path
        }

        /// The demo Host paths that hold Claude Code's files, for the check
        /// a chosen directory must pass, and the home folders the directory
        /// browser lists. A stat follows the home's link.
        static func accountFileStatus(atPath path: String) -> RemoteFileStatus? {
            let path = resolvingLinks(path)
            if homeFolders.contains(path) { return RemoteFileStatus(kind: .directory, size: nil) }
            for directory in studioAccounts.keys {
                if path == directory { return RemoteFileStatus(kind: .directory, size: nil) }
                if path == directory + "/projects" { return RemoteFileStatus(kind: .directory, size: nil) }
                if path == directory + "/.claude.json" { return RemoteFileStatus(kind: .regular, size: 2_048) }
            }
            return nil
        }

        /// The folders the Accounts directory browser finds in the demo
        /// home and in each Claude Code directory, added to what Chat's
        /// samples list there; nil leaves `chat` alone.
        static func accountListing(
            _ request: RemoteFileListingRequest, adding chat: RemoteFileListing?
        ) -> RemoteFileListing? {
            let directory = resolvingLinks(request.directory)
            var added: [RemoteFileEntry] = []
            if directory == DemoChatSample.home {
                let folders = studioAccounts.keys.map { ($0 as NSString).lastPathComponent }
                    + homeFolders.map { ($0 as NSString).lastPathComponent }
                added = folders.map { RemoteFileEntry(name: $0, status: RemoteFileStatus(kind: .directory, size: nil)) }
                    + homeLinks.keys.map {
                        RemoteFileEntry(
                            name: ($0 as NSString).lastPathComponent, status: RemoteFileStatus(kind: .symlink, size: nil))
                    }
            } else if studioAccounts[directory] != nil {
                added = [RemoteFileEntry(name: "projects", status: RemoteFileStatus(kind: .directory, size: nil))]
            } else if homeFolders.contains(directory) {
                return chat ?? RemoteFileListing(entries: [])
            }
            added = added.filter { request.kinds.isEmpty || request.kinds.contains($0.status.kind ?? .other) }
            guard !added.isEmpty else { return chat }
            let entries = ((chat?.entries ?? []) + added).sorted { $0.name < $1.name }
            return RemoteFileListing(entries: entries)
        }

        /// `accounts` nil reports as a plugin before Accounts would.
        static func report(
            timeZone identifier: String, claudeLimits: Bool, codexLimits: Bool = true,
            agyLimits: Bool = true, includesAgy: Bool = true, hostID: Host.ID? = nil,
            accounts: UsageAccountFile? = UsageAccountFile(), now: Date = Date()
        ) throws -> AgentUsageReport {
            let profile = hostID == DemoScreenshotFixture.buildHostID ? build : studio
            let isStudio = hostID == DemoScreenshotFixture.studioHostID
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: identifier) ?? .gmt
            let timestamp = ISO8601DateFormatter()
            func day(_ index: Int) -> String {
                let date = calendar.date(byAdding: .day, value: index - 29, to: now) ?? now
                let parts = calendar.dateComponents([.year, .month, .day], from: date)
                return String(
                    format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
            }
            let limits: (String, [[String: Any]]) -> [String: Any] = { source, windows in
                [
                    "state": "ok", "source": source, "plan": "max",
                    "observedAt": timestamp.string(from: now.addingTimeInterval(-90)),
                    "windows": windows,
                ]
            }
            let window: (String, Int, Double, TimeInterval) -> [String: Any] = {
                id, minutes, percent, reset in
                [
                    "id": id, "durationMinutes": minutes, "usedPercent": percent,
                    "resetsAt": timestamp.string(from: now.addingTimeInterval(reset)),
                    "expired": false,
                ]
            }
            let claudeLimitsOf: ((Double, Double)) -> [String: Any] = { percents in
                claudeLimits
                    ? limits("service", [
                        window("fiveHour", 300, percents.0, 2 * 3_600),
                        window("sevenDay", 10_080, percents.1, 3 * 86_400),
                    ])
                    : ["state": "disabled"]
            }
            let claudeUnit = 9_500
            let claudeCost = 0.000_001_1
            let claudeUsage: ([Int]) -> [String: Any] = { totals in
                tokenUsage(
                    totals: totals, costPerToken: claudeCost, day: day, models: profile.claudeModels,
                    directories: profile.claudeDirectories)
            }
            let defaultTotals = profile.claudeDays.map { $0 * claudeUnit }
            var counted = [defaultTotals]
            var claude: [String: Any] = ["program": "claude", "usageLimits": claudeLimitsOf(profile.claudePercents)]
            if let accounts {
                let defaultDirectory = profile.home + "/.claude"
                var entries: [[String: Any]] = [[
                    "id": UsageAccountFile.defaultAccountID, "isDefault": true,
                    "name": accounts.defaultName.map { $0 as Any } ?? NSNull(),
                    "directory": defaultDirectory, "state": "ok",
                    "tokenUsage": claudeUsage(defaultTotals),
                    "usageLimits": claudeLimitsOf(profile.claudePercents),
                ]]
                var seen: Set<String> = [defaultDirectory]
                for account in accounts.accounts {
                    var entry: [String: Any] = [
                        "id": account.id, "isDefault": false, "name": account.name, "directory": account.directory,
                    ]
                    // The plugin compares real paths: the home's link is
                    // the directory it points to.
                    let resolved = resolvingLinks(account.directory)
                    let accountProfile = isStudio ? studioAccounts[resolved] : nil
                    if let accountProfile, !seen.contains(resolved) {
                        seen.insert(resolved)
                        let totals = accountProfile.days.map { $0 * claudeUnit }
                        counted.append(totals)
                        entry["state"] = "ok"
                        entry["tokenUsage"] = claudeUsage(totals)
                        entry["usageLimits"] = claudeLimitsOf(accountProfile.percents)
                    } else {
                        entry["state"] = accountProfile == nil ? "missing" : "duplicate"
                    }
                    entries.append(entry)
                }
                claude["accounts"] = entries
                claude["accountSuggestions"] = (isStudio ? studioSuggestions : []).filter { suggestion in
                    !seen.contains(suggestion.directory)
                        && !accounts.accounts.contains { $0.directory == suggestion.directory }
                        && !accounts.ignored.contains(suggestion.directory)
                }.map { ["directory": $0.directory, "name": $0.name, "source": $0.source] }
            }
            // The program's own Token Usage adds up its counted Accounts.
            claude["tokenUsage"] = claudeUsage(defaultTotals.indices.map { index in
                counted.reduce(0) { $0 + $1[index] }
            })
            let codex: [String: Any] = [
                "program": "codex",
                "usageLimits": limits("service", [
                    window("primary", 300, profile.codexPercents.0, 3 * 3_600),
                    window("secondary", 10_080, profile.codexPercents.1, 4 * 86_400),
                ]),
                "tokenUsage": tokenUsage(
                    totals: profile.codexDays.map { $0 * 7_000 }, costPerToken: 0.000_000_9, day: day,
                    models: profile.codexModels, directories: profile.codexDirectories),
            ]
            var programs: [[String: Any]] = [claude, codex]
            if includesAgy {
                let agyTokenUsage = tokenUsage(
                    totals: profile.agyDays.map { $0 * 6_000 }, costPerToken: 0.000_000_7, day: day,
                    models: profile.agyModels, directories: profile.agyDirectories)
                let agyUsageLimits: [String: Any] = agyLimits
                    ? [
                        "state": "ok", "source": "service",
                        "observedAt": timestamp.string(from: now.addingTimeInterval(-90)),
                        "windows": [
                            [
                                "id": "gemini_5h", "label": "Gemini · 5-hour", "durationMinutes": 300,
                                "usedPercent": profile.agyPercents.0,
                                "resetsAt": timestamp.string(from: now.addingTimeInterval(2.5 * 3_600)),
                                "expired": false,
                            ],
                            [
                                "id": "claude_weekly", "label": "Claude & GPT · Weekly",
                                "durationMinutes": 10_080,
                                "usedPercent": profile.agyPercents.1,
                                "resetsAt": timestamp.string(from: now.addingTimeInterval(5 * 86_400)),
                                "expired": false,
                            ],
                        ],
                    ]
                    : ["state": "disabled"]
                var agy: [String: Any] = [
                    "program": "agy",
                    "usageLimits": agyUsageLimits,
                    "tokenUsage": agyTokenUsage,
                ]
                if accounts != nil {
                    agy["accounts"] = [[
                        "id": UsageAccountFile.defaultAccountID, "isDefault": true,
                        "name": NSNull(), "directory": profile.home + "/.gemini/antigravity-cli",
                        "state": "ok", "tokenUsage": agyTokenUsage, "usageLimits": agyUsageLimits,
                    ]]
                    agy["accountSuggestions"] = [[String: Any]]()
                }
                programs.append(agy)
            }
            let object: [String: Any] = [
                "version": 1, "runtime": "recorded",
                "generatedAt": timestamp.string(from: now),
                "timeZone": calendar.timeZone.identifier, "refreshing": false,
                "pricingVersion": day(29),
                "scan": [
                    "state": "complete", "coveredFrom": day(0),
                    "coveredThrough": timestamp.string(from: now.addingTimeInterval(-60)),
                    "skippedArchives": 0, "unreadableFiles": 0,
                ],
                "programs": programs,
            ]
            let decoded = try AgentUsageReport.decode(JSONSerialization.data(withJSONObject: object))
            return codexLimits ? decoded : decoded.hidingCodexLimits()
        }

        private static func tokenUsage(
            totals: [Int], costPerToken: Double, day: (Int) -> String, models: [String],
            directories: [String]
        ) -> [String: Any] {
            func tokens(_ total: Int) -> [String: Any] {
                let input = total / 20
                let output = total / 25
                let cacheRead = total * 4 / 5
                return [
                    "input": input, "cacheRead": cacheRead,
                    "cacheWrite": total - input - output - cacheRead, "output": output,
                    "reasoning": 0, "total": total,
                ]
            }
            func summary(_ total: Int) -> [String: Any] {
                [
                    "tokens": tokens(total), "estimatedCostUSD": Double(total) * costPerToken,
                    "unpricedTokens": 0,
                ]
            }
            let last30 = totals.reduce(0, +)
            func split(_ shares: [String], key: String) -> [[String: Any]] {
                shares.enumerated().map { index, value in
                    let total = index == 0 ? last30 * 7 / 10 : last30 * 3 / 10
                    var entry = summary(total)
                    entry[key] = value
                    if key == "model" { entry["priced"] = true }
                    return entry
                }
            }
            return [
                "state": "ok",
                "totals": [
                    "today": summary(totals[29]),
                    "last7Days": summary(totals.suffix(7).reduce(0, +)),
                    "last30Days": summary(last30),
                ],
                "daily": totals.enumerated().map { index, total in
                    var entry = summary(total)
                    entry["date"] = day(index)
                    return entry
                },
                "models": split(models, key: "model"),
                "directories": split(directories, key: "path"),
            ]
        }
    }

    private actor DemoScreenshotTransport: Transport {
        private let profile: DemoHostProfile
        private let hostID: Host.ID
        /// The demo always reaches a Host over its last route, so a Host
        /// with several shows a route other than the primary in use.
        nonisolated let routeID: UUID?
        private var isClosed = false
        private var eventContinuation: AsyncThrowingStream<HerdrEvent, any Error>.Continuation?
        /// Like the SSH transport, each target admits one live channel.
        private var terminalContinuations: [
            TerminalAttachTarget: AsyncThrowingStream<Data, any Error>.Continuation
        ] = [:]

        private let includesSwarm: Bool

        init(profile: DemoHostProfile, hostID: Host.ID, routeID: UUID?, includesSwarm: Bool = false) {
            self.profile = profile
            self.hostID = hostID
            self.routeID = routeID
            self.includesSwarm = includesSwarm
        }

        nonisolated func swarmRoomsClient() -> SwarmRoomsClient? {
            guard (DemoScreenshotMode.layoutRun != nil || includesSwarm),
                  hostID == DemoScreenshotFixture.studioHostID else { return nil }
            return SwarmRoomsClient(execute: { command, _, _ in
                if let reply = DemoSwarmFixture.execute(command: command) { return reply }
                guard command == SwarmRoomsCommand.installed() else { throw SwarmRoomsError.commandFailed }
                return .init(stdout: Data(), stderr: Data(), exitStatus: 0, reachedEOF: true)
            }, openWatch: { _ in throw SwarmRoomsError.commandFailed })
        }

        func attachSwarmBoard(_ request: TerminalAttachRequest) async throws -> TerminalAttachSession {
            try await attachTerminal(request)
        }

        func ping() async throws -> ServerInfo {
            ServerInfo(version: profile.snapshot.version, protocolVersion: 17)
        }

        func listAgents() async throws -> [Agent] {
            profile.snapshot.agents.map(Agent.init)
        }

        func availableAgentKinds() async throws -> [SupportedAgentKind] {
            [.claude, .codex, .gemini, .opencode]
        }

        func readSidebarLayout() async throws -> Data? {
            DemoScreenshotFixture.sidebarLayoutData
        }

        func readHeelerPlugin() async throws -> HeelerPluginInstallation? {
            try profile.plugin.get()
        }

        func readAgentUsage(
            timeZone: String, claudeLimits: Bool, codexLimits: Bool = true,
            agyLimits: Bool = true, pluginRoot: String
        ) async throws -> AgentUsageReport {
            let version = try profile.plugin.get()?.parsedVersion
            var accounts: UsageAccountFile?
            if version.map(HeelerPluginFeature.claudeAccounts.isSupported) ?? true {
                let data = await usageAccountFileData()
                accounts = (try? UsageAccountFile.decode(data)) ?? UsageAccountFile()
            }
            let includesAgy = version.map(HeelerPluginFeature.antigravityUsage.isSupported) ?? true
            return try DemoUsageSample.report(
                timeZone: timeZone, claudeLimits: claudeLimits, codexLimits: codexLimits,
                agyLimits: agyLimits, includesAgy: includesAgy, hostID: hostID, accounts: accounts)
        }

        private func usageAccountFileData() async -> Data? {
            await DemoPluginFiles.shared.read(UsageAccountFile.fileName, hostID: hostID)
                ?? DemoUsageSample.initialAccountFile(for: hostID)
        }

        func readUsageAccountFile() async throws -> Data? {
            try requireEnabledPlugin()
            return await usageAccountFileData()
        }

        func replaceUsageAccountFile(_ contents: Data) async throws {
            try requireEnabledPlugin()
            await DemoPluginFiles.shared.write(contents, to: UsageAccountFile.fileName, hostID: hostID)
        }

        /// Plugin config files exist only where an enabled plugin would
        /// serve them, as the real registration probe requires.
        private func requireEnabledPlugin() throws {
            guard try profile.plugin.get()?.isEnabled == true else {
                throw NotificationRegistrationError.pluginNotInstalled
            }
        }

        func readNotificationRegistration() async throws -> Data? {
            try requireEnabledPlugin()
            return await DemoPluginFiles.shared.read("notifications.json", hostID: hostID)
        }

        func replaceNotificationRegistration(_ contents: Data) async throws {
            try requireEnabledPlugin()
            await DemoPluginFiles.shared.write(contents, to: "notifications.json", hostID: hostID)
        }

        func sessionSnapshot() async throws -> SessionSnapshot {
            if let failure = profile.snapshotFailure { throw failure }
            return profile.snapshot
        }

        func readPane(_ params: PaneReadParams) async throws -> PaneReadResult {
            let agent = profile.snapshot.agents.first(where: { $0.paneID == params.paneID })
            return PaneReadResult(
                format: .text,
                paneID: params.paneID,
                revision: 1,
                source: params.source,
                tabID: agent?.tabID ?? "demo:t1",
                text: "Ready.",
                truncated: false,
                workspaceID: agent?.workspaceID ?? "demo")
        }

        func readAgent(_ params: AgentReadParams) async throws -> PaneReadResult {
            let agent = profile.snapshot.agents.first(where: { $0.paneID == params.target })
            return PaneReadResult(
                format: params.format ?? .text,
                paneID: params.target,
                revision: 1,
                source: params.source,
                tabID: agent?.tabID ?? "demo:t1",
                text: (params.format == .ansi ? DemoChatSample.screen(forPane: params.target) : nil)
                    ?? profile.terminalOutputs[params.target]
                    ?? DemoScreenshotFixture.terminalOutput,
                truncated: false,
                workspaceID: agent?.workspaceID ?? "demo")
        }

        func promptAgent(_ params: AgentPromptParams) async throws -> Agent {
            guard let agent = profile.snapshot.agents.first(where: { $0.paneID == params.target })
            else {
                throw TransportError.malformedResponse("Demo profile has no matching Agent.")
            }
            return Agent(agent)
        }

        func sendAgentKeys(_ params: AgentSendKeysParams) async throws {}

        func startAgent(_ request: AgentLaunchRequest) async throws -> Agent {
            guard let first = profile.snapshot.agents.first else {
                throw TransportError.malformedResponse("Demo profile has no Agents.")
            }
            return Agent(first)
        }

        func startAgentInNewWorktree(
            _ request: AgentLaunchRequest, worktree: WorktreeSpec
        ) async throws -> Agent {
            try await startAgent(request)
        }

        func startAgentInNewWorkspace(
            _ request: AgentLaunchRequest, workspace: NewWorkspaceSpec
        ) async throws -> Agent {
            try await startAgent(request)
        }

        func closePane(_ params: PaneTarget) async throws {}
        func closeTab(_ params: TabTarget) async throws {}
        func focusAgent(_ target: AgentTarget) async throws {}
        func renameAgent(_ params: AgentRenameParams) async throws {}
        func renameWorkspace(_ params: WorkspaceRenameParams) async throws {}

        /// Screenshot Changes. Served in-process: no Host and no SSH.
        func readChanges(_ request: ChangesReadRequest) async throws -> CheckoutChangesRead {
            try DemoChangesSample.read(request)
        }

        func readFilePatch(_ request: FilePatchRequest) async throws -> FilePatch {
            try DemoChangesSample.patch(request)
        }

        func listUntrackedDirectory(
            _ request: UntrackedDirectoryRequest
        ) async throws -> UntrackedDirectoryListing {
            try DemoChangesSample.listUntrackedDirectory(request)
        }

        /// Screenshot Chat transcripts, served in-process like Changes.
        func hostHomeDirectory() async throws -> String {
            DemoChatSample.home
        }

        func fileStatus(atPath path: String) async throws -> RemoteFileStatus? {
            guard holdsAccountDirectories else {
                // Chat's sample transcripts sit in a `.claude` this Host's
                // report does not count either. Chat reads only the files
                // under its `projects/`, so the markers can be refused.
                let chatClaude = DemoChatSample.home + "/.claude"
                guard path != chatClaude + "/projects", path != chatClaude + "/.claude.json" else { return nil }
                return DemoChatSample.status(atPath: path)
            }
            return DemoUsageSample.accountFileStatus(atPath: path) ?? DemoChatSample.status(atPath: path)
        }

        func listFiles(_ request: RemoteFileListingRequest) async throws -> RemoteFileListing? {
            let chat = DemoChatSample.list(request)
            return holdsAccountDirectories ? DemoUsageSample.accountListing(request, adding: chat) : chat
        }

        /// The demo's other Claude Code directories are the studio Host's,
        /// the only one whose report counts them.
        private var holdsAccountDirectories: Bool { hostID == DemoScreenshotFixture.studioHostID }

        func readHostFileRange(_ range: RemoteFileRange) async throws -> RemoteFileSlice {
            DemoChatSample.read(range)
        }

        func queryOpenCode(_ query: OpenCodeQuery) async throws -> OpenCodeQueryResponse {
            DemoOpenCodeChatSample.response(query)
        }

        func agentInfo(_ target: AgentTarget) async throws -> Agent {
            guard let agent = profile.snapshot.agents.first(where: { $0.paneID == target.target })
            else {
                throw TransportError.malformedResponse("Demo profile has no matching Agent.")
            }
            return Agent(agent)
        }

        func subscribeToEvents(
            _ subscriptions: [EventSubscription]
        ) async throws -> HerdrEventStream {
            guard eventContinuation == nil else {
                throw TransportError.eventsChannelAlreadyOpen
            }
            let (events, continuation) = AsyncThrowingStream<HerdrEvent, any Error>.makeStream()
            eventContinuation = continuation
            return HerdrEventStream(events: events) { await self.endEvents() }
        }

        func attachTerminal(
            _ request: TerminalAttachRequest
        ) async throws -> TerminalAttachSession {
            let target = request.target
            guard terminalContinuations[target] == nil else {
                throw TransportError.terminalChannelAlreadyOpen
            }
            let (output, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
            let input = TerminalAttachInputQueue()
            terminalContinuations[target] = continuation
            let text: String
            let usesResponsiveAgentScreen: Bool
            if case .swarmBoard(let launch) = target {
                let room: String
                switch launch.source {
                case .live(let name), .archived(let name): room = name
                }
                text = "\u{1b}[2J\u{1b}[H\u{1b}[1mSWARM BOARD  \(room)\u{1b}[0m\r\n\r\n"
                    + "Member        Status\r\ncoordinator   working\r\nverifier      waiting\r\n"
                usesResponsiveAgentScreen = false
            } else if let custom = profile.terminalOutputs[target.identifier],
                      custom != DemoScreenshotFixture.terminalOutput {
                text = custom
                usesResponsiveAgentScreen = false
            } else {
                text = DemoScreenshotFixture.renderedTerminalOutput(cols: request.cols, rows: request.rows)
                usesResponsiveAgentScreen = true
            }
            continuation.yield(Data(text.utf8))
            let pumpTask: Task<Void, Never>?
            if usesResponsiveAgentScreen {
                pumpTask = Task {
                    var lastCols = request.cols
                    var lastRows = request.rows
                    while let event = await input.next() {
                        if case .resize(let cols, let rows) = event,
                           (cols != lastCols || rows != lastRows) {
                            lastCols = cols
                            lastRows = rows
                            let redrawn = DemoScreenshotFixture.renderedTerminalOutput(cols: cols, rows: rows)
                            continuation.yield(Data(redrawn.utf8))
                        }
                    }
                }
            } else {
                pumpTask = nil
            }
            return TerminalAttachSession(output: { output }, input: input) {
                pumpTask?.cancel()
                await self.endTerminal(target)
            }
        }

        var isConnected: Bool { !isClosed }

        func close() async throws {
            isClosed = true
            endEvents()
            for continuation in terminalContinuations.values {
                continuation.finish()
            }
            terminalContinuations.removeAll()
        }

        private func endEvents() {
            eventContinuation?.finish()
            eventContinuation = nil
        }

        private func endTerminal(_ target: TerminalAttachTarget) {
            terminalContinuations.removeValue(forKey: target)?.finish()
        }
    }

    private struct DemoPushRegistrationClient: PushRegistrationClient {
        let isAuthorized: Bool

        func authorizationStatus() async -> UNAuthorizationStatus {
            isAuthorized ? .authorized : .denied
        }

        func requestAuthorization() async throws -> Bool { isAuthorized }
        @MainActor func registerForRemoteNotifications() {}
    }
