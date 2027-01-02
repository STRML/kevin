import SwiftUI

/// Pushed destinations under Settings › About.
///
/// Each case is the route identity *and* the concrete view type the
/// `NavigationLink` constructs. Tests bind the identity to
/// `destinationTypeName` so a decoy `LabeledContent` (or any other view) cannot
/// keep the route green while unlinking `AcknowledgementsView` (#161 / #135).
enum SettingsAboutDestination: String, Equatable, CaseIterable, Sendable {
    case acknowledgements = "settings.about.acknowledgements"

    /// Metatype of the view this route constructs. The only allowed
    /// destination for `.acknowledgements` is `AcknowledgementsView`.
    var destinationTypeName: String {
        switch self {
        case .acknowledgements:
            String(reflecting: AcknowledgementsView.self)
        }
    }

    @ViewBuilder
    var destinationView: some View {
        switch self {
        case .acknowledgements:
            AcknowledgementsView()
        }
    }
}

/// Uses the same identity/metatype/destination convention as About routes.
enum SettingsAgentListDestination: String, Sendable {
    case fields = "settings.agentList.fields"

    var destinationTypeName: String { String(reflecting: AgentListFieldsSettingsView.self) }

    @MainActor
    func destinationView(console: ConsoleStore, hosts: [Host]) -> AgentListFieldsSettingsView {
        AgentListFieldsSettingsView(console: console, hosts: hosts)
    }
}

/// Settings › Overlay Networks, under the same identity/metatype/destination
/// convention as the other routes.
enum SettingsOverlayNetworksDestination: String, Sendable {
    case networks = "settings.overlayNetworks"

    var destinationTypeName: String { String(reflecting: OverlayNetworksSettingsView.self) }

    @MainActor
    func destinationView(
        store: OverlayNetworkStore, onHostAdded: @escaping (Host.ID) -> Void
    ) -> OverlayNetworksSettingsView {
        OverlayNetworksSettingsView(store: store, onHostAdded: onHostAdded)
    }
}

/// The Settings tab's root, on iPad a sheet's: a Hosts row, then a shallow
/// menu into Agent fields,
/// notifications and appearance (theme, terminal and Chat).
/// Keeping it a menu means the per-Host notification rows can grow without
/// pushing the appearance controls out of reach, and vice versa.
struct SettingsView: View {
    let terminal: TerminalSettings
    let appearance: AppAppearanceSettings
    let pushRegistration: PushRegistrationStore
    let notificationPreferences: NotificationPreferencesStore
    let liveActivities: HostLiveActivityCoordinator
    let console: ConsoleStore
    /// The Hosts Agents & Accounts reads (`HostStore.integratedHosts`).
    let hosts: [Host]
    /// The Hosts Agent List Fields lays out (`HostStore.rowLayoutHosts`).
    let rowLayoutHosts: [Host]
    let onHostAdded: (Host.ID) -> Void
    /// Opens a core Host's page in Hosts with its Host Helper sheet up.
    var openHostHelper: (@MainActor (Host.ID) -> Void)? = nil
    /// Opens Hosts, which sit under Settings; nil leaves the row out.
    var openHosts: (@MainActor () -> Void)? = nil
    /// Opens Usage, which sits under Settings when enabled; nil leaves the row out.
    var openUsage: (@MainActor () -> Void)? = nil
    /// Opens GitHub, which sits under Settings when enabled; nil leaves the row out.
    var openGitHub: (@MainActor () -> Void)? = nil
    /// What waits under Hosts, as Host updates do.
    var hostsBadge: Text? = nil
    /// Closes Settings where it is presented as a sheet, as on iPad; nil
    /// where it is a tab.
    @Environment(\.movesConsoleTabsForTyping) private var movesTabsForTyping
    @Environment(\.consoleTabs) private var consoleTabs
    var onDone: (@MainActor () -> Void)? = nil
    /// Injected app-wide by `ContentView`; absent in previews, where the
    /// Overlay Networks row is left out.
    @Environment(OverlayNetworkStore.self) private var overlayNetworks: OverlayNetworkStore?
    /// Injected app-wide by `ContentView`; absent in previews.
    @Environment(VoiceInputSession.self) private var voiceInput: VoiceInputSession?
    /// Injected app-wide by `ContentView`; absent in previews.
    @Environment(CoordinatorController.self) private var coordinator: CoordinatorController?
    /// Injected app-wide by `ContentView`; absent in previews.
    @Environment(BackgroundConnectionKeepAliveController.self) private var backgroundKeepAlive: BackgroundConnectionKeepAliveController?
    /// Counts Clear Chat Cache taps, which empty Downloaded Files too.
    @State private var chatCacheClears = 0
    @AppStorage(AgentListMessagePreference.key) private var showsLastMessage = AgentListMessagePreference.defaultValue
    @AppStorage(AgentListSwimlanePreference.key) private var showsSwimlanes = AgentListSwimlanePreference.defaultValue
    @AppStorage(BlockedPostAnswerBehavior.defaultsKey) private var postAnswerBehaviorRaw = BlockedPostAnswerBehavior.stay.rawValue
    @AppStorage("spotlight.agents.enabled") private var spotlightEnabled = false

    static let agentListDestination = SettingsAgentListDestination.fields
    static let overlayNetworksDestination = SettingsOverlayNetworksDestination.networks

    static let repositoryURL = AppIdentity.repositoryURL.flatMap { URL(string: $0) }
    static let documentationURL = AppIdentity.documentationURL.flatMap { URL(string: $0) }

    /// Semantic identity of the About → Acknowledgements route.
    ///
    /// Equals `SettingsAboutDestination.acknowledgements.rawValue`. Tests assert
    /// the id, the destination mapping, and the source wiring together so a
    /// decoy row cannot stand in for the real screen (#161, same lesson as #135).
    static let acknowledgementsRouteID = SettingsAboutDestination.acknowledgements.rawValue

    /// Rows in the About section, in display order. The body iterates this
    /// list; the Acknowledgements entry is a navigation destination, not a
    /// static label, and its id is `acknowledgementsRouteID`.
    static let gitHubFooter =
        String(localized: "Shows the pull requests and issues that the gh command on your Hosts reads. Turn off to hide the GitHub tab and remove the lists saved on this device.")

    static var aboutRows: [AboutRow] {
        var rows: [AboutRow] = [.version]
        if documentationURL != nil {
            rows.append(.documentation)
        }
        if repositoryURL != nil {
            rows.append(.starOnGitHub)
        }
        rows.append(.acknowledgements)
        if NotificationPrivacyCopy.privacyPolicyURL != nil {
            rows.append(.privacyPolicy)
        }
        return rows
    }

    /// One About-section row. Enum cases are identity: a decoy string label is
    /// not `.acknowledgements`.
    enum AboutRow: Equatable, Identifiable {
        case version
        case documentation
        case starOnGitHub
        case acknowledgements
        case privacyPolicy

        var id: String {
            switch self {
            case .version: "settings.about.version"
            case .acknowledgements: SettingsView.acknowledgementsRouteID
            case .documentation: "settings.about.documentation"
            case .starOnGitHub: "settings.about.starOnGitHub"
            case .privacyPolicy: "settings.about.privacyPolicy"
            }
        }
    }

    /// Maps an About row to a pushed destination, or `nil` for rows that do
    /// not navigate (version, external links). The Acknowledgements
    /// `NavigationLink` is built only through this mapping.
    static func aboutDestination(for row: AboutRow) -> SettingsAboutDestination? {
        switch row {
        case .acknowledgements:
            .acknowledgements
        case .version, .documentation, .starOnGitHub, .privacyPolicy:
            nil
        }
    }

    var body: some View {
        NavigationStack { form }
            // Covers every pushed page too.
            .readableColumn()
    }

    private var form: some View {
        Form {
            if openHosts != nil || (openUsage != nil && console.isUsageEnabled) || (openGitHub != nil && console.isGitHubEnabled) {
                Section {
                    if let openHosts {
                        Button(action: openHosts) {
                            HStack {
                                Label(ConsoleTab.hosts.title, systemImage: ConsoleTab.hosts.symbol)
                                Spacer(minLength: 0)
                                if let hostsBadge {
                                    hostsBadge
                                        .font(.caption2.weight(.semibold).monospacedDigit())
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 5)
                                        .frame(minWidth: 16, minHeight: 16)
                                        .background(.red, in: Capsule())
                                }
                                Image(systemName: "chevron.right")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                                    .accessibilityHidden(true)
                            }
                            .contentShape(.rect)
                        }
                        .foregroundStyle(.primary)
                        .accessibilityIdentifier("settings.hosts")
                    }
                    if let openUsage, console.isUsageEnabled {
                        Button(action: openUsage) {
                            HStack {
                                Label(ConsoleTab.usage.title, systemImage: ConsoleTab.usage.symbol)
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.right")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                                    .accessibilityHidden(true)
                            }
                            .contentShape(.rect)
                        }
                        .foregroundStyle(.primary)
                        .accessibilityIdentifier("settings.openUsage")
                    }
                    if let openGitHub, console.isGitHubEnabled {
                        Button(action: openGitHub) {
                            HStack {
                                Label(ConsoleTab.github.title, systemImage: ConsoleTab.gitHubSymbol)
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.right")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                                    .accessibilityHidden(true)
                            }
                            .contentShape(.rect)
                        }
                        .foregroundStyle(.primary)
                        .accessibilityIdentifier("settings.openGitHub")
                    }
                }
            }

            if coordinator != nil || voiceInput != nil {
                Section("Kev & Voice") {
                    if let coordinator {
                        NavigationLink {
                            CoordinatorSettingsView(settings: coordinator.settings, controller: coordinator)
                        } label: {
                            LabeledContent {
                                Text(coordinator.settings.isEnabled ? String(localized: "On") : String(localized: "Off"))
                            } label: {
                                Label("Kev", systemImage: "waveform.circle")
                            }
                        }
                        .accessibilityIdentifier("settings.coordinator")
                    }
                    if let voiceInput {
                        NavigationLink {
                            VoiceInputSettingsView(settings: voiceInput.settings)
                        } label: {
                            LabeledContent {
                                Text(voiceInput.settings.service?.displayName ?? String(localized: "Off"))
                            } label: {
                                Label("Voice Input", systemImage: "mic")
                            }
                        }
                        .accessibilityIdentifier("settings.voiceInput")
                    }
                }
            }

            Section("Agents List") {
                NavigationLink {
                    Self.agentListDestination.destinationView(console: console, hosts: rowLayoutHosts)
                } label: {
                    Label("Agent List Fields", systemImage: "list.bullet.rectangle")
                }
                .accessibilityIdentifier(Self.agentListDestination.rawValue)
                Toggle("Show last message", isOn: $showsLastMessage)
                Toggle("Show subagent swimlanes", isOn: $showsSwimlanes)
                    .accessibilityIdentifier("settings.agents.swimlanes")
                Toggle(
                    "Jump to next blocked agent after answering",
                    isOn: Binding(
                        get: { postAnswerBehaviorRaw == BlockedPostAnswerBehavior.jumpToNextBlocked.rawValue },
                        set: { jump in
                            postAnswerBehaviorRaw = (jump ? BlockedPostAnswerBehavior.jumpToNextBlocked : .stay).rawValue
                        })
                )
                .accessibilityIdentifier("settings.agents.jumpToNextBlocked")
                Toggle(
                    "Index agents in Spotlight",
                    isOn: Binding(
                        get: { spotlightEnabled },
                        set: { enabled in
                            spotlightEnabled = enabled
                            Task {
                                await console.spotlightIndexer.setEnabled(enabled)
                                if enabled {
                                    await console.spotlightIndexer.update(console.agents)
                                }
                            }
                        })
                )
                .accessibilityIdentifier("settings.agents.spotlight")
                Picker("Agent switcher order", selection: Binding(
                    get: { console.switcherOrder }, set: { console.setSwitcherOrder($0) }
                )) {
                    ForEach(AgentSwitcherOrder.allCases) { order in
                        Text(order.title).tag(order)
                    }
                }
            }

            Section {
                NavigationLink {
                    AgentsAndAccountsSettingsView(console: console, hosts: hosts)
                } label: {
                    Label("Agents & Accounts", systemImage: "person.crop.rectangle.stack")
                }
                .accessibilityIdentifier("settings.agentsAndAccounts")
                NavigationLink {
                    AgentUsageSettingsView(console: console)
                } label: {
                    LabeledContent {
                        Text(console.isUsageEnabled ? String(localized: "On") : String(localized: "Off"))
                    } label: {
                        Label(ConsoleTab.usage.title, systemImage: "chart.bar.xaxis")
                    }
                }
                .accessibilityIdentifier("settings.usage")
                Toggle(isOn: Binding(
                    get: { console.isGitHubEnabled },
                    set: { console.setGitHubEnabled($0) }
                )) {
                    Label(ConsoleTab.github.title, systemImage: ConsoleTab.gitHubSymbol)
                }
                .accessibilityIdentifier("settings.github")
            } header: {
                Text("Agents & Tabs")
            } footer: {
                Text(Self.gitHubFooter)
            }

            Section("Interface") {
                NavigationLink {
                    AppearanceSettingsView(terminal: terminal, appearance: appearance)
                } label: {
                    Label("Appearance", systemImage: "paintpalette")
                }
                NavigationLink {
                    TerminalKeysSettingsView()
                } label: {
                    Label("Terminal Keys", systemImage: "keyboard")
                }
                .accessibilityIdentifier("settings.terminal.keys")
                NavigationLink {
                    NotificationSettingsView(
                        pushRegistration: pushRegistration,
                        notificationPreferences: notificationPreferences,
                        liveActivities: liveActivities,
                        pluginStatuses: console.pluginStatuses,
                        refreshPluginStatuses: { [console] in
                            await console.refreshPluginStatuses(for: $0)
                        },
                        openHostHelper: openHostHelper)
                } label: {
                    Label("Notifications", systemImage: "bell.badge")
                }
                // iOS keeps an app's language in the app's own Settings page.
                if let appSettings = URL(string: UIApplication.openSettingsURLString) {
                    ExternalLinkRow(
                        "Language", systemImage: "globe", destination: appSettings,
                        value: Self.languageName)
                        .accessibilityIdentifier("settings.language")
                }
            }

            if overlayNetworks != nil || backgroundKeepAlive != nil {
                Section {
                    if let overlayNetworks {
                        NavigationLink {
                            Self.overlayNetworksDestination.destinationView(
                                store: overlayNetworks, onHostAdded: onHostAdded)
                        } label: {
                            Label("Overlay Networks", systemImage: "point.3.connected.trianglepath.dotted")
                        }
                        .accessibilityIdentifier(Self.overlayNetworksDestination.rawValue)
                    }
                    if let backgroundKeepAlive {
                        NavigationLink {
                            BackgroundConnectionSettingsView(controller: backgroundKeepAlive)
                        } label: {
                            LabeledContent {
                                Text(backgroundKeepAlive.settings.mode.title)
                            } label: {
                                Label("Background Connection", systemImage: "bolt.horizontal.circle")
                            }
                        }
                        .accessibilityIdentifier("settings.backgroundConnection")
                    }
                } header: {
                    Text("Connections")
                }
            }

            ChatCacheSettingsSection(
                cache: console.chatCache, alsoClearing: [console.hostFileCache],
                didClear: { chatCacheClears += 1 })
            HostFileCacheSettingsSection(cache: console.hostFileCache, remeasuring: chatCacheClears)

            Section {
                NavigationLink {
                    DiagnosticsSettingsView(
                        store: .shared,
                        hosts: rowLayoutHosts.isEmpty ? hosts : rowLayoutHosts,
                        connectedHostIDs: Set(console.hostStatuses.compactMap { $0.value == .connected ? $0.key : nil }),
                        streamer: console.remoteLogStreamer)
                } label: {
                    Label("Diagnostics", systemImage: "waveform.path.ecg")
                }
                .accessibilityIdentifier("settings.diagnostics")
            }

            Section {
                ForEach(Self.aboutRows) { @Sendable row in
                    MainActorContent { aboutRow(row) }
                }
            } header: {
                Text("About")
            } footer: {
                if Self.repositoryURL != nil {
                    Text("Kevin is free and open source. If it helps you, a star on GitHub means a lot.")
                }
            }
        }
        .readableColumnPage()
        .navigationTitle("Settings")
        .toolbar {
            if movesTabsForTyping, onDone == nil, let consoleTabs {
                ToolbarItem(placement: .topBarLeading) { ConsoleTabsMenu(control: consoleTabs) }
            }
            if let onDone {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done", action: onDone)
                }
            }
        }
    }

    @ViewBuilder
    private func aboutRow(_ row: AboutRow) -> some View {
        switch row {
        case .version:
            LabeledContent {
                Text(Self.versionString)
            } label: {
                Label("Version", systemImage: "info.circle")
            }
        case .documentation:
            if let documentationURL = Self.documentationURL {
                ExternalLinkRow("Documentation", systemImage: "text.book.closed", destination: documentationURL)
            }
        case .starOnGitHub:
            if let repositoryURL = Self.repositoryURL {
                ExternalLinkRow(
                    "GitHub",
                    systemImage: "star",
                    destination: repositoryURL,
                    value: AppIdentity.repositorySlug)
            }
        case .acknowledgements:
            // Destination comes only from `aboutDestination(for:)` so the
            // route identity and `AcknowledgementsView` cannot drift apart.
            if let destination = Self.aboutDestination(for: row) {
                NavigationLink {
                    destination.destinationView
                } label: {
                    Label("Acknowledgements", systemImage: "doc.text")
                }
                .accessibilityIdentifier(destination.rawValue)
            }
        case .privacyPolicy:
            if let privacyURL = NotificationPrivacyCopy.privacyPolicyURL {
                ExternalLinkRow("Privacy Policy", systemImage: "hand.raised", destination: privacyURL)
            }
        }
    }

    /// "0.1.0 (1)": marketing version plus build number, the pair App Store
    /// Connect and TestFlight feedback identify a build by.
    private static var versionString: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "unknown"
        let build = info?["CFBundleVersion"] as? String
        return build.map { "\(version) (\($0))" } ?? version
    }

    /// The language Heeler shows, named in that language: the localization
    /// iOS chose from the user's preferences and the app's catalog.
    static var languageName: String {
        let identifier = Bundle.main.preferredLocalizations.first ?? "en"
        return Locale(identifier: identifier).localizedString(forIdentifier: identifier) ?? identifier
    }
}

/// A Settings row that leaves the app. The title stays primary like its
/// navigation siblings; a default `Link` would tint the whole row as a button.
/// The trailing arrow says the row opens outside Heeler; a `value` before it
/// says what the setting there is now.
struct ExternalLinkRow: View {
    let title: LocalizedStringKey
    let systemImage: String
    let destination: URL
    let value: String?

    init(_ title: LocalizedStringKey, systemImage: String, destination: URL, value: String? = nil) {
        self.title = title
        self.systemImage = systemImage
        self.destination = destination
        self.value = value
    }

    var body: some View {
        Link(destination: destination) {
            LabeledContent {
                HStack(spacing: 6) {
                    if let value {
                        Text(value).foregroundStyle(Color.secondary)
                    }
                    Image(systemName: "arrow.up.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Color(uiColor: .tertiaryLabel))
                        .accessibilityHidden(true)
                }
            } label: {
                Label {
                    Text(title).foregroundStyle(Color.primary)
                } icon: {
                    Image(systemName: systemImage)
                }
            }
        }
        .accessibilityAddTraits(.isLink)
    }
}

struct TerminalKeysSettingsView: View {
    @AppStorage(TerminalKeyConfiguration.defaultsKey) private var keys = TerminalKeyConfiguration()

    var body: some View {
        List {
            Section("Quick row") {
                Picker("Quick keys", selection: $keys.placement) {
                    ForEach(QuickKeyPlacement.allCases, id: \.self) { @Sendable placement in
                        Text(verbatim: placement.title).tag(placement)
                    }
                }
                .accessibilityIdentifier("settings.keys.placement")
                Toggle("Show key row with native keyboard", isOn: $keys.showsNativeRow)
                    .accessibilityIdentifier("settings.keys.native-row")
                Toggle("Show key row with custom keyboard", isOn: $keys.showsCustomRow)
                Toggle("Hide the console tab bar while typing", isOn: $keys.navigationAtTopWhileTyping)
                    .accessibilityIdentifier("settings.keys.top-navigation")
            }
            Section("Custom keyboard") {
                Picker("Height", selection: $keys.keyboardHeight) {
                    ForEach(CustomKeyboardHeight.allCases, id: \.self) { @Sendable height in
                        Text(verbatim: height.title).tag(height)
                    }
                }
            }
            keyboardRows(.agent, title: "Keyboard controls rows")
            Section("On the quick row") {
                ForEach(keys.items, id: \.self) { @Sendable item in
                    MainActorContent { keyLabel(item) }
                }
                .onMove { offsets, destination in
                    keys.move(from: offsets, to: destination)
                }
                .onDelete { offsets in
                    var edited = keys
                    for index in offsets { edited.remove(keys.items[index]) }
                    keys = edited
                }
            }
            Section("Available keys") {
                ForEach(TerminalKeyConfiguration.available.filter { !keys.items.contains($0) }, id: \.self) { @Sendable item in
                    MainActorContent {
                        Button { keys.add(item) } label: {
                            HStack {
                                keyLabel(item)
                                Spacer()
                                Image(systemName: "plus.circle").accessibilityHidden(true)
                            }
                        }
                        .accessibilityLabel(Text("Add \(item.name)"))
                    }
                }
            }
            Section {
                Button("Reset to Default") { keys = TerminalKeyConfiguration() }
                    .disabled(keys == TerminalKeyConfiguration())
            }
        }
        .environment(\.editMode, .constant(.active))
        .navigationTitle("Keys")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func keyboardRows(_ page: CustomKeyboardPage, title: LocalizedStringKey) -> some View {
        Section(title) {
            ForEach(CustomKeyboardRow.allCases.filter { $0.page == page }, id: \.self) { @Sendable row in
                MainActorContent {
                    Picker(row.title, selection: Binding(
                        get: { keys.visibility(of: row) },
                        set: { keys.setVisibility($0, of: row) }
                    )) {
                        ForEach(KeyboardRowVisibility.allCases, id: \.self) { @Sendable mode in
                            Text(verbatim: mode.title).tag(mode)
                        }
                    }
                }
            }
        }
    }

    private func keyLabel(_ item: InputShortcutStripItem) -> some View {
        Label { Text(verbatim: item.name) } icon: {
            item.legend.font(.body.weight(.medium)).accessibilityHidden(true)
        }
    }
}

struct BackgroundConnectionSettingsView: View {
    let controller: BackgroundConnectionKeepAliveController
    @Environment(\.openURL) private var openURL

    var body: some View {
        let settings = controller.settings
        Form {
            Section {
                Picker(
                    "Keep Connected",
                    selection: Binding(
                        get: { settings.mode },
                        set: { settings.mode = $0 })
                ) {
                    ForEach(BackgroundKeepAliveMode.availableCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .accessibilityIdentifier("settings.backgroundConnection.mode")

                let durations = BackgroundKeepAliveDuration.availableCases(for: settings.mode)
                if !durations.isEmpty {
                    Picker(
                        "Auto-Disconnect",
                        selection: Binding(
                            get: { settings.duration },
                            set: { settings.duration = $0 })
                    ) {
                        ForEach(durations) { duration in
                            Text(duration.title).tag(duration)
                        }
                    }
                    .accessibilityIdentifier("settings.backgroundConnection.duration")
                }
            } footer: {
                Text(modeFooter(for: settings.mode))
            }

            #if KEVIN_LOCATION_KEEPALIVE
            if settings.mode == .location {
                Section("Location Access") {
                    switch controller.locationAuthorization {
                    case .authorizedAlways:
                        HStack {
                            Text("Always allowed (3 km coarse)")
                            Spacer()
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                                .accessibilityHidden(true)
                        }
                    case .authorizedWhenInUse:
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Currently “While Using”. Choose “Always” in iOS Settings so Kevin can hold connections in the background.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            HStack(spacing: 12) {
                                Button("Request Always Access") {
                                    controller.requestLocationPermission()
                                }
                                if let url = URL(string: UIApplication.openSettingsURLString) {
                                    Button("Open Settings") { openURL(url) }
                                }
                            }
                        }
                    case .notDetermined:
                        Button("Allow Background Location") {
                            controller.requestLocationPermission()
                        }
                    case .denied, .restricted:
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Location access is turned off for Kevin.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                Button("Open Kevin Settings") { openURL(url) }
                            }
                        }
                    @unknown default:
                        Button("Allow Background Location") {
                            controller.requestLocationPermission()
                        }
                    }
                }
            }
            #endif

            if let note = controller.lastStatusNote, !note.isEmpty {
                Section("Last Status") {
                    Text(verbatim: note)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .readableColumnPage()
        .navigationTitle("Background Connection")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func modeFooter(for mode: BackgroundKeepAliveMode) -> String {
        switch mode {
        case .liveActivity:
            String(
                localized: "Shows a Live Activity with active agents and remaining time while keeping Host connections open in the background. Stopping or dismissing the Live Activity disconnects immediately to save battery.")
        #if KEVIN_LOCATION_KEEPALIVE
        case .location:
            String(
                localized: "Uses coarse 3 km cell/Wi-Fi location (no GPS) to keep Host connections open silently in the background with no Live Activity or blue status pill (with Always access). Coordinates are never stored or sent.")
        #endif
        case .off:
            String(
                localized: "Connections stay open for about 25 seconds after leaving Kevin, then disconnect cleanly to save battery.")
        }
    }
}

#if KEVIN_LOCATION_KEEPALIVE
/// One-time prompt shown on the first launch after Build 89 explaining why iOS
/// drops background SSH connections and why Kevin offers Live Activity and
/// coarse 3 km Location as clean alternatives to silent-audio hacks.
struct BackgroundKeepAliveOnboardingSheet: View {
    let controller: BackgroundConnectionKeepAliveController
    @Environment(\.dismiss) private var dismiss
    @State private var selectedMode: BackgroundKeepAliveMode

    init(controller: BackgroundConnectionKeepAliveController) {
        self.controller = controller
        _selectedMode = State(initialValue: controller.settings.mode)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            Image(systemName: "bolt.horizontal.circle.fill")
                                .font(.title2)
                                .foregroundStyle(.tint)
                            Text("Keep Connections Alive")
                                .font(.title3.weight(.bold))
                        }
                        Text("iOS suspends apps ~25 seconds after you switch away, which tears down live SSH sessions. Silent-audio keepalive hacks drain battery and interfere with media playback, so Kevin uses two cleaner iOS mechanisms instead:")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    VStack(spacing: 10) {
                        ForEach(BackgroundKeepAliveMode.availableCases) { mode in
                            optionCard(for: mode)
                        }
                    }

                    Text("You can switch modes or adjust the auto-disconnect timer anytime in Settings › Connections › Background Connection.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(20)
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 8) {
                    Button(action: applySelection) {
                        Text(confirmButtonTitle)
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("keepAliveIntro.confirm")
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .background(.bar)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Skip") {
                        controller.settings.markPost89IntroShown()
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private var confirmButtonTitle: String {
        switch selectedMode {
        case .liveActivity:
            String(localized: "Use Live Activity")
        case .location:
            controller.hasUsableLocationPermission
                ? String(localized: "Use Coarse Location")
                : String(localized: "Allow Location & Enable")
        case .off:
            String(localized: "Keep Off")
        }
    }

    private func applySelection() {
        controller.settings.mode = selectedMode
        controller.settings.markPost89IntroShown()
        if selectedMode == .location, !controller.hasUsableLocationPermission {
            controller.requestLocationPermission()
        }
        dismiss()
    }

    @ViewBuilder
    private func optionCard(for mode: BackgroundKeepAliveMode) -> some View {
        let isSelected = selectedMode == mode
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        Button {
            selectedMode = mode
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: iconName(for: mode))
                    .font(.title3)
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .frame(width: 28, alignment: .center)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(mode.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        if mode == .location {
                            Text("Recommended")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tint)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.14), in: Capsule())
                        }
                    }
                    Text(optionDescription(for: mode))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? Color.accentColor : Color(uiColor: .tertiaryLabel))
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isSelected ? Color.accentColor.opacity(0.08) : Color(uiColor: .secondarySystemGroupedBackground),
                in: shape)
            .overlay(
                shape.strokeBorder(
                    isSelected ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.08),
                    lineWidth: isSelected ? 1.5 : 0.5))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("keepAliveIntro.option.\(mode.rawValue)")
    }

    private func iconName(for mode: BackgroundKeepAliveMode) -> String {
        switch mode {
        case .liveActivity: "platter.filled.top.and.arrow.up.iphone"
        case .location: "location.circle"
        case .off: "moon.zzz"
        }
    }

    private func optionDescription(for mode: BackgroundKeepAliveMode) -> String {
        switch mode {
        case .liveActivity:
            String(localized: "Uses iOS 26 continued background processing to show live Agent status and a countdown on your Lock Screen and Dynamic Island. Tapping Stop or dismissing it closes sockets immediately to save battery.")
        case .location:
            String(localized: "Silent background keepalive using coarse 3 km cell-tower and Wi-Fi region updates (no GPS, no Live Activity, and no blue status indicator once Always access is granted). Coordinates are discarded immediately.")
        case .off:
            String(localized: "Standard iOS behavior: sockets close cleanly ~25 seconds after switching apps and reconnect when you return.")
        }
    }
}
#endif
