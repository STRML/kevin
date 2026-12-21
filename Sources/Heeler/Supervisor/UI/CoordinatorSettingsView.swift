import SwiftUI

/// Settings › Coordinator: opt-in voice supervisor configuration, destination
/// routing (Studio SSH Tunnel vs Direct HTTPS), per-destination consent, live
/// `/v1/models` selection, audio routing (default A2DP + opt-in Car HFP), and
/// confirmation safety policy.
struct CoordinatorSettingsView: View {
    @Bindable var settings: CoordinatorSettings
    let controller: CoordinatorController
    var isSheet = false

    @Environment(\.dismiss) private var dismiss
    @State private var directURLDraft = ""
    @State private var apiKeyDraft = ""
    @State private var keyErrorMessage: String?
    @State private var isShowingConsentSheet = false
    @State private var remoteHostDraft = ""
    @State private var portDraft = ""
    @State private var onDeviceSTTStatus: VoiceInputModelStatus = .notInstalled
    @State private var isDownloadingOnDeviceSTT = false
    @State private var onDeviceSTTDownloadProgress: Double = 0
    @State private var onDeviceSTTError: String?

    var body: some View {
        Form {
            enableSection
            if settings.isEnabled {
                personaSection
                backendModeSection
                if settings.backendMode == .hostSession {
                    hostSessionSection
                }
                if needsRemoteEndpointSection {
                    destinationSection
                    consentSection
                    modelsSection
                }
                voiceAudioSection
                if settings.backendMode == .directModel {
                    memoryAndSkillsSection
                    safetySection
                }
            }
        }
        .navigationTitle(settings.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if isSheet {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onAppear {
            directURLDraft = settings.directBaseURL
            remoteHostDraft = settings.tunnelRemoteHost
            portDraft = "\(settings.tunnelRemotePort)"
        }
        .task {
            await controller.refreshKokoroStatus()
            await refreshOnDeviceSTTStatus()
            if settings.backendMode == .hostSession, settings.hostSessionHostID != nil {
                await controller.refreshHostSessionDiscovery()
            }
        }
        .task(id: settings.hostSessionHostID) {
            if settings.backendMode == .hostSession, settings.hostSessionHostID != nil {
                await controller.refreshHostSessionDiscovery()
            }
        }
        .sheet(isPresented: $isShowingConsentSheet) {
            CoordinatorConsentSheet(
                destinationLabel: consentDestinationLabel,
                isStudioTunnel: settings.endpointMode == .studioTunnel,
                onAgree: {
                    if let destination = settings.destinationID {
                        settings.recordConsent(for: destination)
                    }
                    isShowingConsentSheet = false
                },
                onCancel: {
                    isShowingConsentSheet = false
                })
        }
    }

    private var enableSection: some View {
        Section {
            Toggle(
                isOn: Binding(
                    get: { settings.isEnabled },
                    set: { enabled in Task { await controller.setEnabled(enabled) } }
                )
            ) {
                Label("Enable Coordinator", systemImage: "waveform.circle")
            }
            .accessibilityIdentifier("settings.coordinator.enabled")
        } footer: {
            Text(
                "Control sessions across your connected Hosts by voice or text, including fullscreen Drive Mode. Coordinator stays off until you turn it on and approve its destination."
            )
        }
    }

    private var personaSection: some View {
        Section {
            HStack(spacing: 14) {
                KevAvatarView(
                    style: settings.avatarStyle,
                    color: settings.avatarColor,
                    customSymbol: settings.avatarCustomSymbol,
                    voiceState: controller.store.voiceState,
                    size: 52)
                VStack(alignment: .leading, spacing: 4) {
                    TextField("Kev", text: $settings.assistantName)
                        .font(.headline)
                        .accessibilityIdentifier("settings.coordinator.assistantName")
                    Text("Ask \(settings.displayName) to change its name, avatar, voice, or personality anytime.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)

            Picker("Avatar Style", selection: $settings.avatarStyle) {
                ForEach(CoordinatorAvatarStyle.allCases) { style in
                    Text(style.displayName).tag(style)
                }
            }
            .accessibilityIdentifier("settings.coordinator.avatarStyle")

            if settings.avatarStyle == .emoji {
                LabeledContent("Emoji") {
                    TextField("⚡️", text: $settings.avatarCustomSymbol)
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 80)
                        .accessibilityIdentifier("settings.coordinator.avatarEmoji")
                }
            }

            HStack {
                Text("Avatar Color")
                Spacer()
                HStack(spacing: 10) {
                    ForEach(CoordinatorAvatarColor.allCases) { option in
                        Button {
                            settings.avatarColor = option
                        } label: {
                            Circle()
                                .fill(option.swatchColor)
                                .frame(width: 22, height: 22)
                                .overlay(
                                    Circle()
                                        .strokeBorder(
                                            settings.avatarColor == option ? Color.primary : Color.clear,
                                            lineWidth: 2)
                                        .padding(-3))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(option.displayName)
                    }
                }
            }

            NavigationLink {
                CoordinatorPersonaEditorView(settings: settings)
            } label: {
                Label("Personality & Instructions", systemImage: "sparkles")
            }
            .accessibilityIdentifier("settings.coordinator.personaEditor")
        } header: {
            Text("Persona & Avatar")
        }
    }

    /// True when the remote Studio/HTTPS destination has been approved by the user.
    private var hasRemoteDestinationConsent: Bool {
        guard let destination = settings.destinationID else { return false }
        return settings.hasConsent(for: destination)
    }

    /// True when the user needs the Studio SSH Tunnel / Direct HTTPS endpoint
    /// (either for In-App Model or for remote Studio STT/TTS).
    private var needsRemoteEndpointSection: Bool {
        settings.backendMode == .directModel
            || settings.sttMode == .studioASR
            || settings.ttsMode == .studioTTSPreferred
    }

    private var backendModeSection: some View {
        Section {
            Picker("Runtime", selection: $settings.backendMode) {
                Text("Host Session").tag(CoordinatorBackendMode.hostSession)
                Text("In-App Model").tag(CoordinatorBackendMode.directModel)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("settings.coordinator.backendMode")
        } header: {
            Text("Coordinator Runtime")
        } footer: {
            if settings.backendMode == .hostSession {
                Text(
                    "Runs \(settings.displayName) inside a real live Agent session (e.g. a cmux omp, claude, codex, or agy pane) on your chosen Host. Visible on desktop and automatically indexed by search-sessions."
                )
            } else {
                Text(
                    "Runs \(settings.displayName) directly inside Kevin using a Studio SSH tunnel or HTTPS OpenAI-compatible model endpoint."
                )
            }
        }
    }

    private var hostSessionSection: some View {
        let candidates = controller.hostSessionCandidateHosts
        let discoveredKinds = controller.hostSessionDiscovery?.kinds ?? []
        let harnessOptions: [SupportedAgentKind] = discoveredKinds.isEmpty
            ? [.omp, .claude, .codex, .antigravity, .pi, .gemini, .opencode, .droid]
            : discoveredKinds
        let aliases = controller.hostSessionAccountAliases
        return Section {
            if candidates.isEmpty {
                Text("No Hosts that can start Agents are configured yet.")
                    .foregroundStyle(.secondary)
            } else {
                Picker("Host", selection: $settings.hostSessionHostID) {
                    Text("Choose a Host").tag(Host.ID?.none)
                    ForEach(candidates) { host in
                        let isConnected = controller.connectedHostSessionHostIDs.contains(host.id)
                        Text(isConnected ? host.displayName : String(localized: "\(host.displayName) (Offline)"))
                            .tag(Host.ID?.some(host.id))
                    }
                }
                .accessibilityIdentifier("settings.coordinator.hostSessionHost")
            }

            if settings.hostSessionHostID != nil {
                Picker("Workspace", selection: $settings.hostSessionWorkspaceID) {
                    Text("Dedicated \(CoordinatorHostSessionLaunchConfig(hostID: settings.hostSessionHostID ?? UUID(), workspaceID: nil, harness: settings.hostSessionHarness, accountAlias: "", model: "", disableAdvisor: true, extraArgs: "", displayName: settings.displayName).sessionTitle)")
                        .tag(String?.none)
                    ForEach(controller.hostSessionWorkspaces) { ws in
                        Text(ws.label).tag(String?.some(ws.id))
                    }
                }
                .accessibilityIdentifier("settings.coordinator.hostSessionWorkspace")

                Picker("Harness", selection: $settings.hostSessionHarness) {
                    ForEach(harnessOptions) { kind in
                        Text(kind.displayName).tag(kind)
                    }
                }
                .accessibilityIdentifier("settings.coordinator.hostSessionHarness")
                .onChange(of: settings.hostSessionHarness) { _, _ in
                    settings.hostSessionAccountAlias = ""
                }

                if !aliases.isEmpty {
                    Picker("Account", selection: $settings.hostSessionAccountAlias) {
                        Text("Default").tag("")
                        ForEach(aliases) { alias in
                            Text(alias.name).tag(alias.name)
                        }
                    }
                    .accessibilityIdentifier("settings.coordinator.hostSessionAccountAlias")
                }

                LabeledContent("Account Alias") {
                    TextField("Default (e.g. claude-rush)", text: $settings.hostSessionAccountAlias)
                        .multilineTextAlignment(.trailing)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.footnote.monospaced())
                }
                .accessibilityIdentifier("settings.coordinator.hostSessionAccountAliasField")

                LabeledContent("Model") {
                    TextField("Harness default", text: $settings.hostSessionModel)
                        .multilineTextAlignment(.trailing)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.footnote.monospaced())
                }
                .accessibilityIdentifier("settings.coordinator.hostSessionModel")

                if settings.hostSessionHarness == .omp {
                    Toggle("Disable OMP Advisor", isOn: $settings.hostSessionDisableAdvisor)
                        .accessibilityIdentifier("settings.coordinator.hostSessionDisableAdvisor")
                }

                AgentArgumentsField(
                    text: $settings.hostSessionExtraArgs,
                    placeholder: String(localized: "Extra launch flags (optional)"))
                    .accessibilityIdentifier("settings.coordinator.hostSessionExtraArgs")

                Button {
                    Task { await controller.refreshHostSessionDiscovery() }
                } label: {
                    HStack {
                        Label("Detect Harnesses & Accounts", systemImage: "arrow.clockwise")
                        Spacer()
                        if controller.isRefreshingHostSessionDiscovery {
                            ProgressView()
                        }
                    }
                }
                .disabled(controller.isRefreshingHostSessionDiscovery)

                if let error = controller.hostSessionDiscoveryError {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }

                if let linked = controller.linkedHostSession {
                    HStack {
                        Label(
                            linked.agent.title.isEmpty
                                ? (linked.workspaceLabel ?? String(localized: "Coordinator Session"))
                                : linked.agent.title,
                            systemImage: "bolt.circle.fill"
                        )
                        .foregroundStyle(.green)
                        .lineLimit(1)
                        Spacer()
                        Button("Open") {
                            if isSheet { dismiss() }
                            controller.openHostSession()
                        }
                    }
                }

                Button {
                    Task { await controller.startFreshHostSession() }
                } label: {
                    HStack {
                        Label(
                            controller.linkedHostSession == nil
                                ? String(localized: "Launch Coordinator Session")
                                : String(localized: "Start Fresh Coordinator Session"),
                            systemImage: "play.circle")
                        Spacer()
                        if controller.isLaunchingHostSession {
                            ProgressView()
                        }
                    }
                }
                .disabled(controller.isLaunchingHostSession)

                if let launchError = controller.hostSessionLaunchError {
                    Text(launchError)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
        } header: {
            Text("Host Session")
        } footer: {
            if settings.hostSessionHarness == .omp {
                Text(
                    "Uses the same launcher and account aliases as New Agent. With Disable OMP Advisor on, Kevin writes ~/.cache/kevin/omp-coordinator-no-advisor.yml (advisor.enabled: false) and passes --config so OMP stays fast and concise."
                )
            } else {
                Text(
                    "Uses the same launcher and account aliases (such as claude-rush, claude-sigint, agy-sigint) as New Agent. Voice capture and Kokoro TTS still run on-device."
                )
            }
        }
    }

    private var destinationSection: some View {
        Section {
            Picker(
                "Connection",
                selection: Binding(
                    get: { settings.endpointMode },
                    set: { mode in Task { await controller.setEndpointMode(mode) } }
                )
            ) {
                Text("SSH Tunnel").tag(CoordinatorEndpointMode.studioTunnel)
                Text("Direct HTTPS").tag(CoordinatorEndpointMode.directHTTPS)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("settings.coordinator.endpointMode")

            if settings.endpointMode == .studioTunnel {
                tunnelDestinationFields
            } else {
                directHTTPSDestinationFields
            }
        } header: {
            Text("Destination")
        } footer: {
            if settings.endpointMode == .studioTunnel {
                Text(
                    "Forwards requests through your chosen Host's SSH tunnel to the Target Host and Port (default localhost). Leave Target Host as localhost to reach a service on the tunnel Host itself, or enter another hostname/IP reachable from it (such as studio1.local)."
                )
            } else {
                Text(
                    "Uses an HTTPS OpenAI-compatible endpoint directly. HTTP redirects are refused and the API key stays in this device's Keychain."
                )
            }
        }
    }

    @ViewBuilder
    private var tunnelDestinationFields: some View {
        let candidates = controller.tunnelCandidateHosts
        if candidates.isEmpty {
            Text("No Hosts with SSH port forwarding are configured yet.")
                .foregroundStyle(.secondary)
        } else {
            Picker(
                "Tunnel Host",
                selection: Binding(
                    get: { settings.tunnelHostID },
                    set: { hostID in Task { await controller.setTunnelHostID(hostID) } }
                )
            ) {
                Text("Choose a Host").tag(Host.ID?.none)
                ForEach(candidates) { host in
                    let isConnected = controller.connectedTunnelHostIDs.contains(host.id)
                    Text(isConnected ? host.displayName : String(localized: "\(host.displayName) (Offline)"))
                        .tag(Host.ID?.some(host.id))
                }
            }
            .accessibilityIdentifier("settings.coordinator.tunnelHost")
        }

        HStack {
            Text("Target Host")
            Spacer()
            TextField("localhost", text: $remoteHostDraft)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .multilineTextAlignment(.trailing)
                .frame(maxWidth: 190)
                .onChange(of: remoteHostDraft) { _, value in
                    Task { await controller.setTunnelRemoteHost(value) }
                }
                .onSubmit {
                    let trimmed = remoteHostDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty {
                        remoteHostDraft = "localhost"
                        Task { await controller.setTunnelRemoteHost("localhost") }
                    } else if let normalized = AuthenticatedLoopbackRelay.normalizeRemoteHost(trimmed) {
                        remoteHostDraft = normalized
                        Task { await controller.setTunnelRemoteHost(normalized) }
                    }
                }
        }
        .accessibilityIdentifier("settings.coordinator.tunnelRemoteHost")

        if !remoteHostDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            settings.normalizedTunnelRemoteHost == nil
        {
            Text("Enter a hostname or IP address without a scheme, path, or port.")
                .font(.footnote)
                .foregroundStyle(.red)
        }

        HStack {
            Text("Remote Port")
            Spacer()
            TextField("11234", text: $portDraft)
                .keyboardType(.numberPad)
                .multilineTextAlignment(.trailing)
                .frame(maxWidth: 110)
                .onChange(of: portDraft) { _, value in
                    if let parsed = Int(value), parsed >= 1024, parsed <= 65535 {
                        Task { await controller.setTunnelRemotePort(UInt16(parsed)) }
                    }
                }
                .onSubmit {
                    if let parsed = Int(portDraft) {
                        let clamped = CoordinatorSettings.clampPort(parsed)
                        portDraft = "\(clamped)"
                        Task { await controller.setTunnelRemotePort(clamped) }
                    } else {
                        portDraft = "\(settings.tunnelRemotePort)"
                    }
                }
        }
        .accessibilityIdentifier("settings.coordinator.tunnelPort")
    }

    @ViewBuilder
    private var directHTTPSDestinationFields: some View {
        TextField("https://api.example.com/v1", text: $directURLDraft)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(.URL)
            .onChange(of: directURLDraft) { _, value in
                Task { await controller.setDirectBaseURL(value) }
            }
            .accessibilityIdentifier("settings.coordinator.directURL")

        if !directURLDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            settings.normalizedDirectBaseURL == nil
        {
            Text("Enter a valid HTTPS URL with no username, query, or fragment.")
                .font(.footnote)
                .foregroundStyle(.red)
        }

        if let destination = settings.destinationID(for: .directHTTPS) {
            let hasKey = settings.hasKey(for: destination)
            HStack {
                SecureField(hasKey ? "Replace API Key" : "API Key", text: $apiKeyDraft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Save") {
                    saveAPIKey(for: destination)
                }
                .disabled(apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if hasKey {
                Button("Remove Saved Key", role: .destructive) {
                    Task {
                        do {
                            try await controller.removeAPIKey(for: destination)
                            keyErrorMessage = nil
                        } catch let error as CoordinatorSettings.SettingsError {
                            keyErrorMessage = error.message
                        } catch {
                            keyErrorMessage = CoordinatorSettings.SettingsError.keychain.message
                        }
                    }
                }
            }
            if let keyErrorMessage {
                Text(keyErrorMessage)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
    }

    private var consentSection: some View {
        Section {
            if let destination = settings.destinationID {
                let consented = settings.hasConsent(for: destination)
                HStack {
                    Label(
                        consented ? "Destination Approved" : "Approval Required",
                        systemImage: consented ? "checkmark.shield.fill" : "exclamationmark.shield"
                    )
                    .foregroundStyle(consented ? .green : .orange)
                    Spacer()
                    if consented {
                        Button("Revoke", role: .destructive) {
                            Task { await controller.revokeConsent(for: destination) }
                        }
                    } else {
                        Button("Review & Approve") {
                            isShowingConsentSheet = true
                        }
                    }
                }
                .accessibilityIdentifier("settings.coordinator.consent")
            } else {
                Text("Select a tunnel Host or valid HTTPS URL to review privacy consent.")
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Data Sharing Consent")
        }
    }

    private var modelsSection: some View {
        Section {
            Button {
                Task { await controller.refreshModels() }
            } label: {
                HStack {
                    Label("Refresh Models (/v1/models)", systemImage: "arrow.clockwise")
                    Spacer()
                    if controller.isRefreshingModels {
                        ProgressView()
                    }
                }
            }
            .disabled(controller.isRefreshingModels || !hasRemoteDestinationConsent)
            .accessibilityIdentifier("settings.coordinator.refreshModels")

            if let message = controller.lastConnectionCheckMessage {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let error = controller.modelsError {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }

            modelField(title: String(localized: "Chat Model"), binding: $settings.chatModelID, placeholder: "DeepSeek-V4.1-Flash")
            modelField(
                title: settings.sttMode == .studioASR
                    ? String(localized: "STT Model")
                    : String(localized: "Fallback STT Model"),
                binding: $settings.sttModelID,
                placeholder: "Qwen3-ASR-1.7B-8bit")
            if settings.ttsMode == .studioTTSPreferred {
                modelField(title: String(localized: "TTS Model"), binding: $settings.ttsModelID, placeholder: "kokoro-82m")
                LabeledContent("TTS Voice") {
                    TextField("af_heart", text: $settings.ttsVoice)
                        .multilineTextAlignment(.trailing)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
            }

            Toggle("Fast Voice Replies (Skip Reasoning)", isOn: $settings.disableReasoningForVoice)
        } header: {
            Text("Models")
        }
    }

    @ViewBuilder
    private func modelField(title: String, binding: Binding<String>, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                Spacer()
                if !controller.availableModels.isEmpty {
                    Menu("Pick") {
                        ForEach(controller.availableModels) { model in
                            Button(model.id) {
                                binding.wrappedValue = model.id
                            }
                        }
                    }
                    .font(.footnote)
                }
            }
            TextField(placeholder, text: binding)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.footnote.monospaced())
        }
    }

    @ViewBuilder
    private var onDeviceSTTModelRows: some View {
        switch onDeviceSTTStatus {
        case .installed:
            HStack {
                Label("On-Device Speech Model", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Spacer()
                Text("Ready")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .notInstalled:
            if isDownloadingOnDeviceSTT {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Downloading Speech Model…")
                        Spacer()
                        Text("\(Int((onDeviceSTTDownloadProgress * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    ProgressView(value: onDeviceSTTDownloadProgress)
                }
            } else {
                Button {
                    Task { await downloadOnDeviceSTTModel() }
                } label: {
                    Label("Download On-Device Speech Model", systemImage: "arrow.down.circle")
                }
                .accessibilityIdentifier("settings.coordinator.downloadSTT")
            }
        case .unsupported:
            Text("On-device speech model is unavailable for this locale; pick a Remote STT model above.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        if let onDeviceSTTError {
            Text(onDeviceSTTError)
                .font(.caption)
                .foregroundStyle(.red)
        }
    }

    private func refreshOnDeviceSTTStatus() async {
        if #available(iOS 26.0, *) {
            onDeviceSTTStatus = await DeviceVoiceTranscriber.modelStatus(for: Locale.current.identifier)
        } else {
            onDeviceSTTStatus = .unsupported
        }
    }

    private func downloadOnDeviceSTTModel() async {
        guard #available(iOS 26.0, *) else {
            onDeviceSTTStatus = .unsupported
            return
        }
        isDownloadingOnDeviceSTT = true
        onDeviceSTTDownloadProgress = 0
        onDeviceSTTError = nil
        defer { isDownloadingOnDeviceSTT = false }
        do {
            try await DeviceVoiceTranscriber.downloadModel(for: Locale.current.identifier) { progress in
                onDeviceSTTDownloadProgress = progress
            }
            await refreshOnDeviceSTTStatus()
        } catch {
            onDeviceSTTError = String(localized: "Could not download the on-device speech model.")
        }
    }

    private var voiceAudioSection: some View {
        Section {
            Picker("Speech-to-Text", selection: $settings.sttMode) {
                Text("On Device Preferred").tag(CoordinatorSTTMode.onDevicePreferred)
                Text("Remote STT").tag(CoordinatorSTTMode.studioASR)
            }
            if settings.sttMode == .onDevicePreferred {
                onDeviceSTTModelRows
            }
            Picker("Voice Replies", selection: $settings.ttsMode) {
                Text("On-Device Kokoro (CoreML)").tag(CoordinatorTTSMode.onDeviceKokoro)
                Text("On-Device PocketTTS (ANE)").tag(CoordinatorTTSMode.onDevicePocketTTS)
                Text("Remote TTS Preferred").tag(CoordinatorTTSMode.studioTTSPreferred)
                Text("On-Device System Speech").tag(CoordinatorTTSMode.onDeviceSpeech)
            }
            .onChange(of: settings.ttsMode) { _, _ in
                controller.store.prewarmTTS()
            }
            if settings.ttsMode == .onDeviceKokoro {
                kokoroModelRows
            } else if settings.ttsMode == .onDevicePocketTTS {
                Picker("Voice", selection: $settings.ttsVoice) {
                    ForEach(PocketTTSCoreMLProvider.curatedVoices) { voice in
                        Text(voice.label).tag(voice.id)
                    }
                }
                .onChange(of: settings.ttsVoice) { _, newVoice in
                    controller.store.prewarmTTS(voice: newVoice)
                }
                if controller.store.isPreparingVoice {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Loading PocketTTS model…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                switch controller.pocketTTSState {
                case .notDownloaded:
                    Button("Download PocketTTS Model") {
                        controller.downloadPocketTTSModel()
                    }
                case .downloading:
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Downloading PocketTTS…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Cancel", role: .cancel) {
                            controller.cancelPocketTTSDownload()
                        }
                        .font(.footnote)
                    }
                case .ready(let byteCount):
                    HStack {
                        Text("Ready (\(ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file)))")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Remove", role: .destructive) {
                            Task { await controller.removePocketTTSModel() }
                        }
                        .font(.footnote)
                    }
                case .failed(let message):
                    VStack(alignment: .leading, spacing: 4) {
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(.red)
                        Button("Retry Download") {
                            controller.downloadPocketTTSModel()
                        }
                        .font(.footnote)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Speech Speed")
                    Spacer()
                    Text(String(format: "%.2fx", settings.ttsSpeed))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Slider(value: $settings.ttsSpeed, in: 0.5...2.0, step: 0.05)
                    .accessibilityIdentifier("settings.coordinator.ttsSpeed")
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Pause Before Sending")
                    Spacer()
                    Text(String(format: "%.2fs", settings.vadSilenceSeconds))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Slider(value: $settings.vadSilenceSeconds, in: 0.25...5.0, step: 0.05)
                    .accessibilityIdentifier("settings.coordinator.vadSilence")
                    .onChange(of: settings.vadSilenceSeconds) { _, newSeconds in
                        controller.store.updateVADSilenceDuration(newSeconds)
                    }
            }
            Toggle("Use Connected Bluetooth Device", isOn: $settings.useCarHandsFreeHFP)
        } header: {
            Text("Voice & Audio")
        } footer: {
            if settings.ttsMode == .onDeviceKokoro {
                Text(
                    "Kokoro-82M runs locally on Apple CoreML and downloads separately on demand (never bundled in the app). Until downloaded, Kevin falls back to system speech. By default Coordinator uses high-quality Bluetooth audio (A2DP) and your iPhone or AirPods microphone."
                )
            } else {
                Text(
                    "By default Coordinator uses high-quality Bluetooth audio (A2DP) and your iPhone or AirPods microphone. Turn on Car Bluetooth Hands-Free only if you want to speak through a car head unit microphone."
                )
            }
        }
    }

    @ViewBuilder
    private var kokoroModelRows: some View {
        Picker("Kokoro Voice", selection: $settings.ttsVoice) {
            ForEach(KokoroCoreMLTTSProvider.curatedVoices) { voice in
                Text(voice.label).tag(voice.id)
            }
            if !KokoroCoreMLTTSProvider.curatedVoices.contains(where: { $0.id == settings.ttsVoice }),
                !settings.ttsVoice.isEmpty
            {
                Text(settings.ttsVoice).tag(settings.ttsVoice)
            }
        }
        .accessibilityIdentifier("settings.coordinator.kokoroVoice")
        .onChange(of: settings.ttsVoice) { _, newVoice in
            controller.store.prewarmTTS(voice: newVoice)
        }

        if controller.store.isPreparingVoice {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Loading voice model…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }

        switch controller.kokoroState {
        case .notDownloaded:
            HStack {
                Label("Kokoro Model", systemImage: "arrow.down.circle")
                Spacer()
                Button("Download") {
                    controller.downloadKokoroModel()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .accessibilityIdentifier("settings.coordinator.kokoroDownload")
        case .downloading:
            HStack {
                ProgressView()
                Text("Downloading & preparing CoreML model…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") {
                    controller.cancelKokoroDownload()
                }
                .font(.footnote)
            }
            .accessibilityIdentifier("settings.coordinator.kokoroDownloading")
        case .ready(let byteCount):
            HStack {
                Label(
                    "Kokoro Ready (\(ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file)))",
                    systemImage: "checkmark.circle.fill"
                )
                .foregroundStyle(.green)
                Spacer()
                if controller.isPreviewingKokoro {
                    ProgressView()
                } else {
                    Button("Preview") {
                        Task { await controller.previewKokoroVoice() }
                    }
                    .controlSize(.small)
                }
            }
            .accessibilityIdentifier("settings.coordinator.kokoroReady")
            Button("Remove Downloaded Model", role: .destructive) {
                Task { await controller.removeKokoroModel() }
            }
            .accessibilityIdentifier("settings.coordinator.kokoroRemove")
        case .failed(let message):
            VStack(alignment: .leading, spacing: 6) {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.red)
                Button("Retry Download") {
                    controller.downloadKokoroModel()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .accessibilityIdentifier("settings.coordinator.kokoroFailed")
        }
    }

    private var memoryAndSkillsSection: some View {
        Section {
            NavigationLink {
                CoordinatorMemorySkillsView(memoryStore: controller.memoryStore)
            } label: {
                HStack {
                    Label("Memories & Skills", systemImage: "brain")
                    Spacer()
                    Text("\(controller.memoryStore.memories.count) · \(controller.memoryStore.skills.count)")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityIdentifier("settings.coordinator.memorySkills")

            Toggle("Auto-Dream After Voice Sessions", isOn: Bindable(controller).isAutoDreamEnabled)
                .accessibilityIdentifier("settings.coordinator.autoDreamEnabled")

            NavigationLink {
                CoordinatorDreamLogView(controller: controller)
            } label: {
                HStack {
                    Label("Dream Log & Inbox", systemImage: "sparkles")
                    Spacer()
                    let inboxCount = controller.memoryStore.dreamProposals.count
                    let logCount = controller.memoryStore.dreamLog.count
                    if inboxCount > 0 {
                        Text("\(inboxCount) to review")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(.orange.opacity(0.2), in: Capsule())
                            .foregroundStyle(.orange)
                    } else {
                        Text("\(logCount)")
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .accessibilityIdentifier("settings.coordinator.dreamLog")

            Button {
                Task { _ = await controller.runAutoDream(force: true) }
            } label: {
                HStack {
                    Label("Dream Now", systemImage: "moon.stars")
                    Spacer()
                    if controller.isAutoDreamRunning {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
            }
            .disabled(controller.isAutoDreamRunning || !settings.isEnabled)
            .accessibilityIdentifier("settings.coordinator.dreamNow")
        } header: {
            Text("Memory & Skills")
        } footer: {
            Text(
                "After voice sessions, Auto-Dream quietly reflects on the redacted transcript to save clear memories, skills, and deduped bug reports automatically. Only genuinely ambiguous suggestions land in the Dream Inbox."
            )
        }
    }

    private var safetySection: some View {
        Section {
            Picker("Confirmation Policy", selection: $settings.confirmationPolicy) {
                Text("Approvals & Ambiguous Targets Only")
                    .tag(CoordinatorConfirmationPolicy.confirmApprovalsOnly)
                Text("Approvals & After Reading Output")
                    .tag(CoordinatorConfirmationPolicy.confirmApprovalsAndTaintedWrites)
                Text("Confirm Every Write")
                    .tag(CoordinatorConfirmationPolicy.confirmAllWrites)
            }
            Toggle("Proactive Alerts in Drive Mode", isOn: $settings.proactiveAlertsInDriveMode)
        } header: {
            Text("Safety & Drive Mode")
        } footer: {
            Text(
                "Blocked permission prompts always require explicit confirmation with a spoken two-digit code or foreground tap. Persistent approval rules can only be answered directly in the Agent view."
            )
        }
    }

    private var consentDestinationLabel: String {
        switch settings.endpointMode {
        case .studioTunnel:
            if let hostID = settings.tunnelHostID {
                let targetHost = settings.normalizedTunnelRemoteHost ?? "localhost"
                if targetHost == "localhost" {
                    return "\(controller.hostName(for: hostID)) (localhost:\(settings.tunnelRemotePort))"
                }
                return "\(controller.hostName(for: hostID)) → \(targetHost):\(settings.tunnelRemotePort)"
            }
            return String(localized: "SSH Tunnel")
        case .directHTTPS:
            return settings.normalizedDirectBaseURL?.absoluteString ?? settings.directBaseURL
        }
    }

    private func saveAPIKey(for destination: String) {
        do {
            try settings.setAPIKey(apiKeyDraft, for: destination)
            apiKeyDraft = ""
            keyErrorMessage = nil
        } catch let error as CoordinatorSettings.SettingsError {
            keyErrorMessage = error.message
        } catch {
            keyErrorMessage = CoordinatorSettings.SettingsError.keychain.message
        }
    }
}

private struct CoordinatorConsentSheet: View {
    let destinationLabel: String
    let isStudioTunnel: Bool
    let onAgree: () -> Void
    let onCancel: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("Approve Coordinator Destination", systemImage: "hand.raised.circle.fill")
                            .font(.headline)
                        Text(destinationLabel)
                            .font(.subheadline.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }
                Section("What Coordinator sends to this destination") {
                    Label(
                        "Your spoken or typed Coordinator prompts and compact session handles/status.",
                        systemImage: "text.bubble")
                    Label(
                        "Redacted excerpts of an Agent's chat or screen only when you ask to inspect it.",
                        systemImage: "eye")
                    Label(
                        isStudioTunnel
                            ? "Voice audio stays in memory and travels over your encrypted SSH tunnel if Remote STT is used."
                            : "Voice audio stays in memory and uploads over HTTPS without redirects if Remote STT is used.",
                        systemImage: "waveform")
                }
                Section {
                    Button("Approve Destination", action: onAgree)
                        .frame(maxWidth: .infinity)
                        .fontWeight(.semibold)
                }
            }
            .navigationTitle("Privacy Consent")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                }
            }
        }
    }
}

private struct CoordinatorMemorySkillsView: View {
    let memoryStore: CoordinatorMemoryStore

    var body: some View {
        List {
            Section("Memories") {
                if memoryStore.memories.isEmpty {
                    Text("No saved memories yet. Tell Coordinator \"remember that ...\" in chat.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(memoryStore.memories) { memory in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(memory.key)
                                .font(.subheadline.weight(.semibold))
                            Text(memory.content)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                    .onDelete { offsets in
                        for index in offsets {
                            memoryStore.deleteMemory(id: memoryStore.memories[index].id)
                        }
                    }
                    Button("Clear All Memories", role: .destructive) {
                        memoryStore.clearMemories()
                    }
                }
            }

            Section("Skills") {
                if memoryStore.skills.isEmpty {
                    Text("No saved skills yet. Ask Coordinator to save a reusable workflow or check.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(memoryStore.skills) { skill in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(skill.name)
                                .font(.subheadline.weight(.semibold))
                            Text(skill.description)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            Text(skill.instructions)
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .lineLimit(3)
                        }
                        .padding(.vertical, 2)
                    }
                    .onDelete { offsets in
                        for index in offsets {
                            memoryStore.deleteSkill(id: memoryStore.skills[index].id)
                        }
                    }
                    Button("Clear All Skills", role: .destructive) {
                        memoryStore.clearSkills()
                    }
                }
            }
        }
        .navigationTitle("Memories & Skills")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct CoordinatorPersonaEditorView: View {
    @Bindable var settings: CoordinatorSettings

    var body: some View {
        Form {
            Section {
                TextEditor(text: $settings.personality)
                    .frame(minHeight: 110)
                    .font(.body)
            } header: {
                Text("Personality")
            } footer: {
                Text("Shapes tone, humor, and conversational style. You can also ask \(settings.displayName) to adjust this in chat.")
            }

            Section {
                TextEditor(text: $settings.baseInstructions)
                    .frame(minHeight: 140)
                    .font(.body)
            } header: {
                Text("Base Instructions")
            } footer: {
                Text("Standing rules injected into every turn alongside your saved memories and skills.")
            }

            Section {
                Button("Reset Persona & Instructions to Defaults", role: .destructive) {
                    settings.resetPersonaToDefaults()
                }
            }
        }
        .navigationTitle("Personality & Instructions")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct CoordinatorDreamLogView: View {
    let controller: CoordinatorController

    private var memoryStore: CoordinatorMemoryStore {
        controller.memoryStore
    }

    var body: some View {
        List {
            if !memoryStore.dreamProposals.isEmpty {
                Section("Needs Review") {
                    ForEach(memoryStore.dreamProposals, id: \.id) { proposal in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(proposal.title)
                                    .font(.subheadline.weight(.semibold))
                                Spacer()
                                Text(proposal.kind.rawValue)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Text(proposal.summary)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            HStack(spacing: 12) {
                                if proposal.kind == .memory || proposal.kind == .skill {
                                    Button("Apply") {
                                        _ = memoryStore.approveDreamProposal(id: proposal.id)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                }
                                Button("Dismiss", role: .destructive) {
                                    _ = memoryStore.dismissDreamProposal(id: proposal.id)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            .padding(.top, 2)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            Section("Activity Log") {
                if memoryStore.dreamLog.isEmpty {
                    Text("No Auto-Dream entries yet. End a voice session or tap Dream Now in Coordinator Settings.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(memoryStore.dreamLog, id: \.id) { entry in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(entry.title)
                                    .font(.subheadline.weight(.semibold))
                                Spacer()
                                Text(entry.status.rawValue.capitalized)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(
                                        entry.status == .reverted || entry.status == .dismissed
                                            ? Color.secondary
                                            : Color.green
                                    )
                            }
                            Text(entry.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                            if entry.status == .applied && (entry.kind == .memory || entry.kind == .skill) {
                                Button("Undo") {
                                    _ = memoryStore.revertDreamLogEntry(id: entry.id)
                                }
                                .font(.caption.weight(.semibold))
                                .padding(.top, 2)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    Button("Clear Dream History", role: .destructive) {
                        memoryStore.clearDreamHistory()
                    }
                }
            }
        }
        .navigationTitle("Dream Log")
        .navigationBarTitleDisplayMode(.inline)
    }
}
