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

    var body: some View {
        Form {
            enableSection
            if settings.isEnabled {
                destinationSection
                consentSection
                modelsSection
                voiceAudioSection
                memoryAndSkillsSection
                safetySection
            }
        }
        .navigationTitle("Coordinator")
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
            .disabled(controller.isRefreshingModels || !controller.hasActiveConsent)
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
            if settings.sttMode == .studioASR || !settings.sttModelID.isEmpty {
                modelField(title: String(localized: "STT Model"), binding: $settings.sttModelID, placeholder: "Qwen3-ASR-1.7B-8bit")
            }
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

    private var voiceAudioSection: some View {
        Section {
            Picker("Speech-to-Text", selection: $settings.sttMode) {
                Text("On Device Preferred").tag(CoordinatorSTTMode.onDevicePreferred)
                Text("Remote STT").tag(CoordinatorSTTMode.studioASR)
            }
            Picker("Voice Replies", selection: $settings.ttsMode) {
                Text("On-Device Kokoro (CoreML)").tag(CoordinatorTTSMode.onDeviceKokoro)
                Text("Remote TTS Preferred").tag(CoordinatorTTSMode.studioTTSPreferred)
                Text("On-Device System Speech").tag(CoordinatorTTSMode.onDeviceSpeech)
            }
            if settings.ttsMode == .onDeviceKokoro {
                kokoroModelRows
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Speech Speed")
                    Spacer()
                    Text(String(format: "%.2fx", settings.ttsSpeed))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Slider(value: $settings.ttsSpeed, in: 0.75...1.5, step: 0.05)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Pause Before Sending")
                    Spacer()
                    Text(String(format: "%.1fs", settings.vadSilenceSeconds))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Slider(value: $settings.vadSilenceSeconds, in: 0.5...2.5, step: 0.1)
            }
            Toggle("Car Bluetooth Hands-Free (HFP)", isOn: $settings.useCarHandsFreeHFP)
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
        } header: {
            Text("Memory & Skills")
        } footer: {
            Text(
                "Ask Coordinator to remember preferences, host/project nicknames, or reusable skills. Memories and skills stay local on this device."
            )
        }
    }

    private var safetySection: some View {
        Section {
            Picker("Confirmation Policy", selection: $settings.confirmationPolicy) {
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
