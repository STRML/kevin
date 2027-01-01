@preconcurrency import AVFoundation
import Foundation

enum CoordinatorAudioEngineError: Error, Equatable, Sendable {
    case bufferFormatMismatch
}

/// Live engine seam notification source, so configuration-change observers are
/// scoped to the engine the pipeline owns.
@MainActor
protocol CoordinatorEngineNotificationSource: AnyObject {
    var configurationChangeObject: AnyObject? { get }
}

/// Live `AVAudioEngine` implementation of the Coordinator audio engine seam:
/// one engine owns the microphone tap and the speech player node.
@MainActor
final class CoordinatorSystemAudioEngine: CoordinatorAudioEngineProtocol, CoordinatorEngineNotificationSource {
    private let engine: AVAudioEngine
    private let player: AVAudioPlayerNode
    private var format: AVAudioFormat?
    private var tapInstalled = false

    init() {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        let mixerFormat = engine.mainMixerNode.outputFormat(forBus: 0)
        let sampleRate = mixerFormat.sampleRate > 0 ? mixerFormat.sampleRate : 48_000
        let channels: AVAudioChannelCount = mixerFormat.channelCount > 0 ? min(mixerFormat.channelCount, 2) : 2
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        self.engine = engine
        self.player = player
        self.format = format
    }

    var isRunning: Bool { engine.isRunning }
    var outputFormat: AVAudioFormat? { format }
    var configurationChangeObject: AnyObject? { engine }

    func startInputTap(onPCM: @escaping @Sendable (Data, Double) -> Void) throws {
        stopInputTap()
        guard let pcmFormat = VoicePCM.format else { throw VoiceRecorderError.microphoneUnavailable }
        let input = engine.inputNode
        if !input.isVoiceProcessingEnabled {
            let wasRunning = engine.isRunning
            if wasRunning {
                player.stop()
                engine.stop()
            }
            try? input.setVoiceProcessingEnabled(true)
            let mixerFormat = engine.mainMixerNode.outputFormat(forBus: 0)
            let sampleRate = mixerFormat.sampleRate > 0 ? mixerFormat.sampleRate : 48_000
            let channels: AVAudioChannelCount = mixerFormat.channelCount > 0 ? min(mixerFormat.channelCount, 2) : 2
            if let refreshed = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels) {
                engine.disconnectNodeOutput(player)
                engine.connect(player, to: engine.mainMixerNode, format: refreshed)
                self.format = refreshed
            }
        }
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw VoiceRecorderError.microphoneUnavailable
        }
        let tap = CoordinatorInputTap(format: pcmFormat, onPCM: onPCM)
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { @Sendable buffer, _ in
            tap.receive(buffer)
        }
        engine.prepare()
        do {
            if !engine.isRunning {
                try engine.start()
            }
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        tapInstalled = true
    }

    func stopInputTap() {
        guard tapInstalled else { return }
        engine.inputNode.removeTap(onBus: 0)
        tapInstalled = false
    }

    func scheduleBuffer(_ buffer: AVAudioPCMBuffer, completion: @escaping @Sendable () -> Void) throws {
        guard let format, buffer.format == format else {
            throw CoordinatorAudioEngineError.bufferFormatMismatch
        }
        if !engine.isRunning {
            try engine.start()
        }
        if !player.isPlaying {
            player.play()
        }
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in
            completion()
        }
    }

    func setPlaybackVolume(_ volume: Float) {
        player.volume = max(0, min(1, volume))
    }

    func stopPlayback() {
        player.stop()
    }

    func shutdown() {
        stopInputTap()
        player.stop()
        engine.stop()
    }
}

private final class CoordinatorInputTap: Sendable {
    private let converter: VoicePCMConverter
    private let onPCM: @Sendable (Data, Double) -> Void

    init(format: AVAudioFormat, onPCM: @escaping @Sendable (Data, Double) -> Void) {
        self.converter = VoicePCMConverter(to: format)
        self.onPCM = onPCM
    }

    func receive(_ buffer: AVAudioPCMBuffer) {
        guard let converted = converter.convert(buffer), let data = VoicePCM.data(of: converted), !data.isEmpty else { return }
        onPCM(data, 0)
    }
}

/// Drives Coordinator voice input and spoken output through the shared audio
/// session lease and a hardware-free testable engine seam.
@MainActor
final class CoordinatorAudioPipeline: CoordinatorAudioIO {
    enum STTMode: Equatable, Sendable {
        case onDevice
        case studioWAV
    }

    static let failClosedMessage = String(
        localized: "Download the on-device speech model or set an STT model in Settings")
    static let maxUtterancePCMBytes = 8 * 1024 * 1024
    static let maxRecognizerPendingPCMBytes = 4 * 1024 * 1024

    var onEvent: (@MainActor (CoordinatorAudioEvent) -> Void)?
    private(set) var isListening = false
    private(set) var isSpeaking = false

    private let audioSession: AppAudioSessionCoordinator
    private let engineFactory: @MainActor () -> any CoordinatorAudioEngineProtocol
    private let remoteCommands: CoordinatorRemoteCommands
    private let clock: @MainActor () -> TimeInterval
    private let modelStatus: @MainActor (String) async -> VoiceInputModelStatus
    private let makeTranscriber: @MainActor () -> (any VoiceStreamRecognizer)?
    private let requestPermissionProvider: @MainActor () async -> Bool
    private let speechQueue: CoordinatorSpeechQueue
    private let neuralVAD: CoordinatorNeuralVAD

    private var engine: (any CoordinatorAudioEngineProtocol)?
    private var settings: CoordinatorSettingsSnapshot = .default
    private var vad = CoordinatorVAD()
    private var neuralVADLoadTask: Task<Void, Never>?
    private var sttMode: STTMode = .studioWAV
    private var isTapInstalled = false
    private var holdsLease = false
    private var isInterrupted = false
    private var voiceBargeInEnabled = false
    private var endpointingContext: CoordinatorEndpointingContext = .normal
    private var isCancellingForVoiceBargeIn = false
    private var pendingBargeInVerification = false
    private var fastCloseTriggered = false
    private var activeUtteranceStartedAt: TimeInterval?
    private var duckTask: Task<Void, Never>?
    private var isPlaybackDucked = false
    private var listenGeneration = 0
    private var sentenceIndex = 0
    private var activeEarcons = 0
    private var earconGeneration = 0
    private var interruptionObserver: CoordinatorNotificationToken?
    private var configurationObserver: CoordinatorNotificationToken?

    @MainActor
    private final class RecognizerCallbackRouter {
        var handler: ((VoiceHeard) -> Void)?

        func deliver(_ heard: VoiceHeard) {
            handler?(heard)
        }

        func invalidate() {
            handler = nil
        }
    }

    private var recognizerGeneration = 0
    private var activeRecognizer: (any VoiceStreamRecognizer)?
    private var activeRecognizerRouter: RecognizerCallbackRouter?
    private var activeSink: VoiceAudioSink?
    private var recognizerPendingPCM: [Data] = []
    private var recognizerPendingPCMBytes = 0
    private var latestRecognizerText = ""
    private var latestRecognizerHasRevising = false
    private var utteranceEnded = false
    private var recognizerFinishStarted = false
    private var recognizerStartTask: Task<Void, Never>?
    private var recognizerFinishTask: Task<Void, Never>?
    private var prewarmGeneration = 0
    private var prewarmTask: Task<Void, Never>?
    private var prewarmedRecognizer: (any VoiceStreamRecognizer)?
    private var prewarmedRouter: RecognizerCallbackRouter?
    private var prewarmedSink: VoiceAudioSink?
    private var utterancePCM = Data()

    var utterancePCMByteCount: Int { utterancePCM.count }
    var recognizerPendingPCMByteCount: Int { recognizerPendingPCMBytes }

    init(
        audioSession: AppAudioSessionCoordinator = .shared,
        engineFactory: @escaping @MainActor () -> any CoordinatorAudioEngineProtocol = { CoordinatorSystemAudioEngine() },
        synthesizer: (any CoordinatorSpeechSynthesizerProtocol)? = nil,
        remoteCommands: CoordinatorRemoteCommands? = nil,
        clock: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        modelStatus: @escaping @MainActor (String) async -> VoiceInputModelStatus = CoordinatorAudioPipeline.defaultModelStatus,
        makeTranscriber: @escaping @MainActor () -> (any VoiceStreamRecognizer)? = CoordinatorAudioPipeline.defaultTranscriber,
        requestPermission: @escaping @MainActor () async -> Bool = CoordinatorAudioPipeline.defaultRecordPermission,
        neuralVAD: CoordinatorNeuralVAD = CoordinatorNeuralVAD()
    ) {
        self.audioSession = audioSession
        self.engineFactory = engineFactory
        self.remoteCommands = remoteCommands ?? CoordinatorRemoteCommands()
        self.clock = clock
        self.modelStatus = modelStatus
        self.makeTranscriber = makeTranscriber
        self.requestPermissionProvider = requestPermission
        self.neuralVAD = neuralVAD
        let resolvedSynthesizer: any CoordinatorSpeechSynthesizerProtocol = synthesizer ?? CoordinatorSystemSpeechSynthesizer()
        let queue = CoordinatorSpeechQueue(synthesizer: resolvedSynthesizer)
        self.speechQueue = queue
        queue.onSpeechStarted = { [weak self] in
            self?.speechDidStart()
        }
        queue.onSentenceStarted = { [weak self] index, duration in
            self?.onEvent?(.speechSentenceStarted(index: index, duration: duration))
        }
        queue.onSpeechFinished = { [weak self] in
            self?.speechDidFinish()
        }
        queue.onPlaybackLevel = { [weak self] level in
            self?.onEvent?(.playbackLevelChanged(level))
        }
        queue.onError = { [weak self] message in
            self?.onEvent?(.failed(message))
        }
        installInterruptionObserver()
    }

    // MARK: - CoordinatorAudioIO

    func requestPermission() async -> Bool {
        await requestPermissionProvider()
    }

    func startListening(settings: CoordinatorSettingsSnapshot) async throws {
        listenGeneration += 1
        let generation = listenGeneration
        cancelActiveUtterance()
        stopTapAndVAD()
        releaseLeaseIfIdle()
        self.settings = settings

        let resolved = await resolveSTTMode(settings: settings)
        guard generation == listenGeneration else { return }
        guard let mode = resolved else {
            onEvent?(.failed(Self.failClosedMessage))
            return
        }
        sttMode = mode

        do {
            try acquireLease(capture: true)
        } catch {
            if isSpeaking {
                try? acquireLease(capture: false)
            }
            throw error
        }
        let engine = ensureEngine()
        do {
            try installInputTap(on: engine)
        } catch {
            if isSpeaking {
                try? acquireLease(capture: false)
            } else {
                releaseLeaseIfIdle()
            }
            throw error
        }

        vad.configuration.silenceDuration = settings.vadSilenceSeconds > 0 ? settings.vadSilenceSeconds : 0.65
        vad.configuration.allowsVoiceBargeIn = voiceBargeInEnabled
        vad.beginListening()
        neuralVAD.reset()
        if neuralVADLoadTask == nil, !neuralVAD.isReady {
            let detector = neuralVAD
            neuralVADLoadTask = Task.detached(priority: .utility) { [weak self] in
                _ = await detector.loadIfInstalled()
                await MainActor.run { [weak self] in
                    self?.neuralVADLoadTask = nil
                }
            }
        }
        utterancePCM.removeAll()
        pendingBargeInVerification = false
        isInterrupted = false
        isListening = true
        if sttMode == .onDevice && voiceBargeInEnabled {
            prewarmNextRecognizerIfNeeded()
        }
    }

    func setVoiceBargeInEnabled(_ enabled: Bool) {
        voiceBargeInEnabled = enabled
        vad.configuration.allowsVoiceBargeIn = enabled
    }

    func setVADSilenceDuration(_ seconds: TimeInterval) {
        guard seconds.isFinite, seconds > 0 else { return }
        vad.configuration.silenceDuration = min(max(seconds, 0.1), 10.0)
    }

    func setEndpointingContext(_ context: CoordinatorEndpointingContext) {
        endpointingContext = context
    }

    func stopListening() async {
        listenGeneration += 1
        isInterrupted = false
        pendingBargeInVerification = false
        cancelPrewarmedRecognizer()
        guard isListening || activeRecognizer != nil else { return }
        stopTapAndVAD()
        if sttMode == .onDevice, activeRecognizer != nil {
            endUtterance(completePCM: nil)
        } else if sttMode == .studioWAV, !utterancePCM.isEmpty {
            let pcm = utterancePCM
            utterancePCM.removeAll()
            onEvent?(.utteranceFinished(settledText: nil, wavData: VoicePCM.wav(pcm)))
        } else {
            cancelActiveUtterance()
        }
        releaseLeaseIfIdle()
    }

    func enqueueSpeechSentence(_ text: String, wavData: Data?) async {
        if !speechQueue.isSpeaking {
            sentenceIndex = 0
        }
        if !holdsLease {
            do {
                try acquireLease(capture: false)
            } catch {
                onEvent?(.failed(VoiceRecorderError.microphoneUnavailable.message))
                return
            }
        }
        _ = ensureEngine()
        let index = sentenceIndex
        sentenceIndex += 1
        speechQueue.enqueue(index: index, text: text, wavData: wavData)
    }

    func finishSpeechQueue() async {
        speechQueue.finish()
    }

    func playEarcon(_ kind: CoordinatorEarconKind) {
        if !holdsLease {
            try? acquireLease(capture: false)
        }
        guard holdsLease else { return }
        _ = ensureEngine()
        let generation = earconGeneration
        activeEarcons += 1
        speechQueue.playEarcon(kind) { [weak self] in
            Task { @MainActor in
                self?.earconFinished(generation: generation)
            }
        }
    }

    func stopSpeakingOnly() async {
        invalidateEarcons()
        if isSpeaking {
            isCancellingForVoiceBargeIn = true
            speechQueue.cancelAll()
            isCancellingForVoiceBargeIn = false
            vad.endSpeaking(at: clock())
        } else {
            speechQueue.cancelAll()
        }
        restorePlaybackVolume()
        releaseLeaseIfIdle()
    }

    func cancelAllAudio() async {
        listenGeneration += 1
        isInterrupted = false
        pendingBargeInVerification = false
        fastCloseTriggered = false
        cancelPrewarmedRecognizer()
        let hadAudio = isListening || isSpeaking || activeRecognizer != nil
        cancelActiveUtterance()
        stopTapAndVAD()
        invalidateEarcons()
        speechQueue.cancelAll()
        restorePlaybackVolume()
        if hadAudio {
            onEvent?(.bargeInTriggered)
        }
        releaseLeaseIfIdle()
    }

    func teardownForBackground() async {
        listenGeneration += 1
        neuralVADLoadTask?.cancel()
        neuralVADLoadTask = nil
        pendingBargeInVerification = false
        fastCloseTriggered = false
        cancelPrewarmedRecognizer()
        cancelActiveUtterance()
        stopTapAndVAD()
        invalidateEarcons()
        speechQueue.cancelAll()
        restorePlaybackVolume()
        remoteCommands.endHoldingNowPlaying()
        configurationObserver = nil
        engine?.shutdown()
        engine = nil
        speechQueue.replaceEngine(nil)
        isSpeaking = false
        isInterrupted = false
        sentenceIndex = 0
        vad.reset()
        await neuralVAD.unloadFromMemory()
        releaseLease()
    }

    // MARK: - Audio session lease

    nonisolated static func categoryOptions(useCarHandsFreeHFP: Bool) -> AVAudioSession.CategoryOptions {
        if useCarHandsFreeHFP {
            return [.allowBluetoothHFP, .defaultToSpeaker]
        }
        var options: AVAudioSession.CategoryOptions = [.allowBluetoothA2DP, .defaultToSpeaker]
        if #available(iOS 26.0, *) {
            options.insert(.bluetoothHighQualityRecording)
        }
        return options
    }

    private func acquireLease(capture: Bool) throws {
        let configuration = AppAudioLeaseConfiguration(
            category: .playAndRecord,
            mode: voiceBargeInEnabled ? .voiceChat : .default,
            options: Self.categoryOptions(useCarHandsFreeHFP: settings.useCarHandsFreeHFP),
            preferBuiltInMicrophone: false,
            allowHapticsDuringRecording: true,
            wantsExclusiveCapture: capture)
        do {
            try audioSession.acquire(owner: .coordinatorVoice, configuration: configuration) { [weak self] in
                self?.capturePreempted()
            }
            holdsLease = true
        } catch {
            holdsLease = audioSession.activeOwners.contains(.coordinatorVoice)
            throw error
        }
    }

    private func invalidateEarcons() {
        earconGeneration += 1
        activeEarcons = 0
    }

    private func earconFinished(generation: Int) {
        guard generation == earconGeneration else { return }
        activeEarcons = max(0, activeEarcons - 1)
        releaseLeaseIfIdle()
    }

    private func releaseLeaseIfIdle() {
        guard holdsLease, !isListening, !isSpeaking, activeEarcons == 0 else { return }
        releaseLease()
    }

    private func releaseLease() {
        audioSession.release(owner: .coordinatorVoice)
        holdsLease = false
    }

    private func capturePreempted() {
        guard isListening || isTapInstalled else { return }
        isInterrupted = false
        cancelActiveUtterance()
        stopTapAndVAD()
        releaseLeaseIfIdle()
        onEvent?(.failed(VoiceRecorderError.microphoneUnavailable.message))
    }

    // MARK: - Engine lifecycle

    @discardableResult
    private func ensureEngine() -> any CoordinatorAudioEngineProtocol {
        if let engine { return engine }
        let newEngine = engineFactory()
        engine = newEngine
        speechQueue.replaceEngine(newEngine)
        observeConfigurationChanges(for: newEngine)
        return newEngine
    }

    private func installInputTap(on engine: any CoordinatorAudioEngineProtocol) throws {
        try engine.startInputTap { [weak self] data, _ in
            guard let self else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self.receivePCM(data)
                }
            } else {
                Task { @MainActor in
                    self.receivePCM(data)
                }
            }
        }
        isTapInstalled = true
    }

    private func stopTapAndVAD() {
        if isTapInstalled {
            engine?.stopInputTap()
            isTapInstalled = false
        }
        isListening = false
        vad.stopListening()
        neuralVAD.reset()
    }

    private func installInterruptionObserver() {
        interruptionObserver = CoordinatorNotificationToken(
            name: AVAudioSession.interruptionNotification,
            typeKey: AVAudioSessionInterruptionTypeKey,
            optionsKey: AVAudioSessionInterruptionOptionKey
        ) { [weak self] typeRaw, optionsRaw in
            self?.sessionInterrupted(rawValue: typeRaw, optionsRaw: optionsRaw)
        }
    }

    private func observeConfigurationChanges(for engine: any CoordinatorAudioEngineProtocol) {
        let object = (engine as? CoordinatorEngineNotificationSource)?.configurationChangeObject
        configurationObserver = CoordinatorNotificationToken(
            name: .AVAudioEngineConfigurationChange,
            object: object
        ) { [weak self] in
            self?.engineConfigurationChanged()
        }
    }

    private func engineConfigurationChanged() {
        guard engine != nil, !isInterrupted, isListening || isSpeaking else { return }
        AppLog.event(.info, .app, "voice interrupt", fields: [
            "kind": "configChange",
            "listening": "\(isListening)",
            "speaking": "\(isSpeaking)",
        ])
        rebuildEngine(reactivateSession: false)
    }

    private func sessionInterrupted(rawValue: UInt?, optionsRaw: UInt?) {
        guard let raw = rawValue, let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            guard isListening || isSpeaking else { return }
            AppLog.event(.info, .app, "voice interrupt", fields: [
                "kind": "sessionBegan",
                "listening": "\(isListening)",
                "speaking": "\(isSpeaking)",
                "phase": "\(vad.phase)",
            ])
            isInterrupted = true
            if isTapInstalled {
                engine?.stopInputTap()
                isTapInstalled = false
            }
            cancelActiveUtterance()
            vad.stopListening()
            onEvent?(.failed(String(localized: "Audio was interrupted.")))
        case .ended:
            guard isInterrupted || isListening || isSpeaking else { return }
            isInterrupted = false
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw ?? 0)
            AppLog.event(.info, .app, "voice interrupt", fields: [
                "kind": "sessionEnded",
                "shouldResume": "\(options.contains(.shouldResume))",
                "listening": "\(isListening)",
                "speaking": "\(isSpeaking)",
            ])
            guard options.contains(.shouldResume) else {
                stopInterruptedAudio()
                return
            }
            guard engine != nil else { return }
            rebuildEngine(reactivateSession: true)
        @unknown default:
            break
        }
    }

    private func rebuildEngine(reactivateSession: Bool) {
        let shouldListen = isListening
        if reactivateSession {
            do {
                try audioSession.reactivateIfNeeded()
            } catch {
                stopInterruptedAudio()
                onEvent?(.failed(String(localized: "Audio could not resume after interruption.")))
                return
            }
        }
        invalidateEarcons()
        restorePlaybackVolume()
        engine?.shutdown()
        isTapInstalled = false
        let replacement = engineFactory()
        engine = replacement
        speechQueue.replaceEngine(replacement)
        observeConfigurationChanges(for: replacement)
        replacement.setPlaybackVolume(1.0)
        if shouldListen {
            do {
                try installInputTap(on: replacement)
            } catch {
                cancelActiveUtterance()
                stopTapAndVAD()
                releaseLeaseIfIdle()
                onEvent?(.failed(VoiceRecorderError.microphoneUnavailable.message))
                return
            }
            if vad.phase == .idle {
                vad.beginListening()
            }
        }
        onEvent?(.routeOrInterruptionRecovered)
    }

    private func stopInterruptedAudio() {
        cancelActiveUtterance()
        stopTapAndVAD()
        invalidateEarcons()
        speechQueue.cancelAll()
        remoteCommands.endHoldingNowPlaying()
        configurationObserver = nil
        engine?.shutdown()
        engine = nil
        speechQueue.replaceEngine(nil)
        isSpeaking = false
        isInterrupted = false
        releaseLease()
    }

    // MARK: - Speech playback

    private func speechDidStart() {
        isSpeaking = true
        restorePlaybackVolume()
        cancelActiveUtterance()
        if isListening, vad.phase == .idle {
            vad.beginListening()
        }
        vad.beginSpeaking(at: clock())
        remoteCommands.beginHoldingNowPlaying { [weak self] command in
            self?.handleRemoteCommand(command)
        }
        onEvent?(.speechPlaybackStarted)
    }

    private func speechDidFinish() {
        guard isSpeaking else { return }
        isSpeaking = false
        restorePlaybackVolume()
        if !isCancellingForVoiceBargeIn, vad.phase != .speech {
            vad.endSpeaking(at: clock())
        }
        remoteCommands.endHoldingNowPlaying()
        if !isCancellingForVoiceBargeIn {
            onEvent?(.speechPlaybackFinished)
        }
        releaseLeaseIfIdle()
    }

    private func duckPlaybackVolume() {
        duckTask?.cancel()
        isPlaybackDucked = true
        let steps: [Float] = [0.84, 0.68, 0.52, 0.36, 0.20]
        engine?.setPlaybackVolume(steps[0])
        duckTask = Task { @MainActor [weak self] in
            for level in steps.dropFirst() {
                try? await Task.sleep(for: .milliseconds(15))
                guard !Task.isCancelled, let self, self.isPlaybackDucked else { return }
                self.engine?.setPlaybackVolume(level)
            }
            self?.duckTask = nil
        }
    }

    private func restorePlaybackVolume() {
        duckTask?.cancel()
        duckTask = nil
        isPlaybackDucked = false
        engine?.setPlaybackVolume(1.0)
    }

    private func handleRemoteCommand(_ command: CoordinatorRemoteCommand) {
        switch command {
        case .pause, .togglePlayPause:
            if isSpeaking {
                speechQueue.cancelAll()
            }
        case .play:
            break
        }
    }

    // MARK: - Speech recognition

    private func resolveSTTMode(settings: CoordinatorSettingsSnapshot) async -> STTMode? {
        switch settings.sttMode {
        case .studioASR:
            return studioSTTConfigured(settings) ? .studioWAV : nil
        case .onDevicePreferred:
            let status = await modelStatus(Locale.current.identifier)
            if status == .installed {
                return .onDevice
            }
            return studioSTTConfigured(settings) ? .studioWAV : nil
        }
    }

    private func studioSTTConfigured(_ settings: CoordinatorSettingsSnapshot) -> Bool {
        guard !settings.sttModelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        switch settings.endpointMode {
        case .studioTunnel:
            return settings.tunnelHostID != nil
                && AuthenticatedLoopbackRelay.normalizeRemoteHost(settings.tunnelRemoteHost) != nil
                && settings.tunnelRemotePort >= 1024
        case .directHTTPS:
            if case .success = VoiceInputCustomURL.normalize(settings.directBaseURL) { return true }
            return false
        }
    }

    private func receivePCM(_ data: Data) {
        guard isListening, !isInterrupted else { return }
        let silenceAdjustment = sttMode == .onDevice
            ? CoordinatorVAD.silenceAdjustment(
                for: latestRecognizerText,
                baseSilence: vad.configuration.silenceDuration,
                context: endpointingContext)
            : 0
        let neuralReading = neuralVAD.ingestAndLatestReading(data)
        let speechProbability = neuralReading?.probability
        let output = vad.process(
            pcm: data,
            at: clock(),
            trailingSilenceExtension: silenceAdjustment,
            speechProbability: speechProbability,
            speechProbabilitySequence: neuralReading?.sequence,
            isNeuralVADActive: neuralVAD.isReady)
        guard !output.isGated else { return }
        onEvent?(.levelChanged(output.level))
        let now = clock()
        let baseSilence = vad.configuration.silenceDuration
        let effectiveSilence = max(0.20, baseSilence + silenceAdjustment)
        if output.bargeInTriggered {
            activeUtteranceStartedAt = now
            AppLog.event(.info, .app, "voice barge-in", fields: [
                "mode": (sttMode == .onDevice && isSpeaking) ? "verify" : "hardCut",
                "rms": String(format: "%.4f", vad.lastRMS),
                "floor": String(format: "%.4f", vad.noiseFloorRMS),
                "prob": speechProbability.map { String(format: "%.2f", $0) } ?? "nil",
                "speaking": "\(isSpeaking)",
                "sttMode": "\(sttMode)",
                "context": "\(endpointingContext)",
            ])
            if sttMode == .onDevice && isSpeaking {
                // Speech-confirmed barge-in: duck Kev while our pre-warmed
                // recognizer checks for real words; road bumps & backchannels never cut off speech.
                pendingBargeInVerification = true
                duckPlaybackVolume()
                guard beginUtterance(prefix: output.utterancePCM ?? Data()) else {
                    pendingBargeInVerification = false
                    restorePlaybackVolume()
                    return
                }
            } else {
                pendingBargeInVerification = false
                if isSpeaking {
                    isCancellingForVoiceBargeIn = true
                    speechQueue.cancelAll()
                    isCancellingForVoiceBargeIn = false
                }
                restorePlaybackVolume()
                onEvent?(.voiceBargeInStarted)
                guard beginUtterance(prefix: output.utterancePCM ?? Data()) else { return }
            }
        } else if output.speechStarted {
            activeUtteranceStartedAt = now
            AppLog.event(.info, .app, "voice speech start", fields: [
                "rms": String(format: "%.4f", vad.lastRMS),
                "floor": String(format: "%.4f", vad.noiseFloorRMS),
                "prob": speechProbability.map { String(format: "%.2f", $0) } ?? "nil",
                "baseSilenceMs": "\(Int(baseSilence * 1000))",
                "silenceAdjMs": "\(Int(silenceAdjustment * 1000))",
                "effectiveSilenceMs": "\(Int(effectiveSilence * 1000))",
                "context": "\(endpointingContext)",
                "speaking": "\(isSpeaking)",
            ])
            // Never kill an in-flight thinking/tool turn on raw unverified mic energy:
            // let STT transcribe first so car noise cannot cancel tool calls.
            guard beginUtterance(prefix: output.utterancePCM ?? Data()) else { return }
        } else if let chunk = output.utterancePCM {
            appendUtterance(chunk)
        }
        if output.speechEnded {
            let utteranceMs = activeUtteranceStartedAt.map { Int((now - $0) * 1000) } ?? -1
            activeUtteranceStartedAt = nil
            fastCloseTriggered = silenceAdjustment < 0
            let wordCount = latestRecognizerText.split(whereSeparator: { $0.isWhitespace }).count
            AppLog.event(.info, .app, "voice speech end", fields: [
                "reason": output.timedOut ? "timeout" : "silence",
                "utteranceMs": "\(utteranceMs)",
                "trailingSilenceMs": "\(Int(vad.lastTrailingSilence * 1000))",
                "listenedMs": "\(Int(vad.lastListenedDuration * 1000))",
                "baseSilenceMs": "\(Int(baseSilence * 1000))",
                "silenceAdjMs": "\(Int(silenceAdjustment * 1000))",
                "effectiveSilenceMs": "\(Int(effectiveSilence * 1000))",
                "fastClose": "\(fastCloseTriggered)",
                "rms": String(format: "%.4f", vad.lastRMS),
                "floor": String(format: "%.4f", vad.noiseFloorRMS),
                "prob": speechProbability.map { String(format: "%.2f", $0) } ?? "nil",
                "liveChars": "\(latestRecognizerText.count)",
                "liveWords": "\(wordCount)",
                "pendingBargeIn": "\(pendingBargeInVerification)",
                "context": "\(endpointingContext)",
            ])
            if !pendingBargeInVerification {
                onEvent?(.speechEndpointDetected)
            }
            endUtterance(completePCM: output.utterance)
            if voiceBargeInEnabled {
                // Keep the mic tap warm in full-duplex hands-free mode so
                // speaking again mid-think or mid-reply immediately barges in.
                // Restore `.listening` if a speech-cap timeout moved VAD to `.idle`.
                if vad.phase == .idle {
                    vad.beginListening()
                }
                utterancePCM.removeAll()
            } else {
                stopTapAndVAD()
                releaseLeaseIfIdle()
            }
        } else if output.timedOut {
            let utteranceMs = activeUtteranceStartedAt.map { Int((now - $0) * 1000) } ?? -1
            activeUtteranceStartedAt = nil
            AppLog.event(.info, .app, "voice speech end", fields: [
                "reason": "listenTimeout",
                "utteranceMs": "\(utteranceMs)",
                "listenedMs": "\(Int(vad.lastListenedDuration * 1000))",
                "pendingBargeIn": "\(pendingBargeInVerification)",
                "speaking": "\(isSpeaking)",
            ])
            let wasUnconfirmedBargeIn = pendingBargeInVerification
            pendingBargeInVerification = false
            fastCloseTriggered = false
            cancelActiveUtterance()
            if wasUnconfirmedBargeIn {
                restorePlaybackVolume()
                if isSpeaking {
                    vad.resumeSpeakingMute(at: clock())
                    utterancePCM.removeAll()
                    return
                }
            }
            if voiceBargeInEnabled {
                vad.beginListening()
                utterancePCM.removeAll()
            } else {
                stopTapAndVAD()
                releaseLeaseIfIdle()
                onEvent?(.utteranceFinished(settledText: nil, wavData: nil))
            }
        }
    }

    private func confirmPendingVoiceBargeIn() {
        guard pendingBargeInVerification else { return }
        pendingBargeInVerification = false
        if isSpeaking {
            isCancellingForVoiceBargeIn = true
            speechQueue.cancelAll()
            isCancellingForVoiceBargeIn = false
        }
        restorePlaybackVolume()
        onEvent?(.voiceBargeInStarted)
    }

    @discardableResult
    private func beginUtterance(prefix: Data) -> Bool {
        switch sttMode {
        case .onDevice:
            recognizerGeneration += 1
            let generation = recognizerGeneration
            recognizerStartTask?.cancel()
            recognizerStartTask = nil
            activeRecognizerRouter?.invalidate()
            activeRecognizerRouter = nil
            latestRecognizerText = ""
            latestRecognizerHasRevising = false
            utteranceEnded = false
            recognizerFinishStarted = false

            // Fast path 1: adopt an already-ready pre-warmed SpeechAnalyzer (0ms startup lag).
            if let warmRecognizer = prewarmedRecognizer, let warmSink = prewarmedSink {
                let router = prewarmedRouter
                prewarmedRecognizer = nil
                prewarmedRouter = nil
                prewarmedSink = nil
                prewarmTask = nil
                activeRecognizer = warmRecognizer
                activeRecognizerRouter = router
                activeSink = warmSink
                clearRecognizerPendingPCM()
                router?.handler = { [weak self] heard in
                    self?.handleRecognizerText(heard, generation: generation)
                }
                if !prefix.isEmpty, let buffer = Self.pcmBuffer(from: prefix) {
                    warmSink(buffer)
                }
                return true
            }

            // Fast path 2: adopt an in-flight pre-warm without cancelling or duplicating SpeechAnalyzer.
            if let inFlightRecognizer = prewarmedRecognizer, prewarmTask != nil {
                let router = prewarmedRouter
                prewarmedRecognizer = nil
                prewarmedRouter = nil
                prewarmTask = nil
                prewarmGeneration += 1
                activeRecognizer = inFlightRecognizer
                activeRecognizerRouter = router
                activeSink = nil
                setRecognizerPendingPCM(prefix)
                router?.handler = { [weak self] heard in
                    self?.handleRecognizerText(heard, generation: generation)
                }
                return true
            }

            guard let recognizer = makeTranscriber() else {
                stopTapAndVAD()
                releaseLeaseIfIdle()
                onEvent?(.failed(Self.failClosedMessage))
                return false
            }
            let router = RecognizerCallbackRouter()
            router.handler = { [weak self] heard in
                self?.handleRecognizerText(heard, generation: generation)
            }
            activeRecognizer = recognizer
            activeRecognizerRouter = router
            activeSink = nil
            setRecognizerPendingPCM(prefix)
            recognizerStartTask = Task { @MainActor [weak self] in
                await self?.startRecognizer(recognizer, router: router, generation: generation)
            }
            return true
        case .studioWAV:
            setUtterancePCM(prefix)
            return true
        }
    }

    private func handleRecognizerText(_ heard: VoiceHeard, generation: Int) {
        guard recognizerGeneration == generation else { return }
        let combined = heard.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !combined.isEmpty {
            latestRecognizerText = combined
        }
        latestRecognizerHasRevising = !heard.revising.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if pendingBargeInVerification {
            if !combined.isEmpty,
                CoordinatorVAD.classifyBargeInTranscript(combined, context: endpointingContext) == .overrideOrSpeech
            {
                confirmPendingVoiceBargeIn()
            }
            return
        }
        onEvent?(.transcriptUpdated(settled: heard.settled, revising: heard.revising))
    }

    private func prewarmNextRecognizerIfNeeded() {
        guard sttMode == .onDevice,
            voiceBargeInEnabled,
            isListening,
            prewarmedRecognizer == nil,
            prewarmTask == nil,
            let recognizer = makeTranscriber()
        else { return }
        prewarmGeneration += 1
        let gen = prewarmGeneration
        let router = RecognizerCallbackRouter()
        prewarmedRecognizer = recognizer
        prewarmedRouter = router
        prewarmTask = Task { @MainActor [weak self] in
            do {
                let sink = try await recognizer.start { heard in
                    router.deliver(heard)
                }
                guard let self else {
                    router.invalidate()
                    recognizer.cancel()
                    return
                }
                // Case A: utterance adopted this recognizer while start() was in flight.
                if self.activeRecognizer === recognizer {
                    self.activeSink = sink
                    let pending = self.recognizerPendingPCM
                    self.clearRecognizerPendingPCM()
                    for chunk in pending {
                        if let buffer = Self.pcmBuffer(from: chunk) {
                            sink(buffer)
                        }
                    }
                    if self.utteranceEnded, !self.recognizerFinishStarted {
                        self.recognizerFinishStarted = true
                        await self.finishRecognizer(recognizer, generation: self.recognizerGeneration)
                    }
                    return
                }
                guard self.prewarmGeneration == gen, self.isListening else {
                    router.invalidate()
                    recognizer.cancel()
                    return
                }
                self.prewarmedSink = sink
                self.prewarmTask = nil
            } catch {
                guard let self else { return }
                if self.activeRecognizer === recognizer {
                    self.clearRecognizer()
                    self.stopTapAndVAD()
                    self.releaseLeaseIfIdle()
                    self.onEvent?(.failed(Self.failClosedMessage))
                    return
                }
                guard self.prewarmGeneration == gen else { return }
                router.invalidate()
                self.prewarmedRouter = nil
                self.prewarmedRecognizer = nil
                self.prewarmTask = nil
            }
        }
    }

    private func cancelPrewarmedRecognizer() {
        prewarmGeneration += 1
        prewarmTask?.cancel()
        prewarmTask = nil
        prewarmedRouter?.invalidate()
        prewarmedRouter = nil
        prewarmedSink = nil
        prewarmedRecognizer?.cancel()
        prewarmedRecognizer = nil
    }

    private func appendUtterance(_ chunk: Data) {
        switch sttMode {
        case .onDevice:
            if let sink = activeSink {
                if let buffer = Self.pcmBuffer(from: chunk) {
                    sink(buffer)
                }
            } else {
                appendRecognizerPendingPCM(chunk)
            }
        case .studioWAV:
            appendUtterancePCM(chunk)
        }
    }

    private static func alignedPCMByteLimit(_ limit: Int) -> Int {
        limit & ~(MemoryLayout<Int16>.size - 1)
    }

    private func setUtterancePCM(_ prefix: Data) {
        let limit = Self.alignedPCMByteLimit(Self.maxUtterancePCMBytes)
        if prefix.count > limit {
            utterancePCM = Data(prefix.suffix(limit))
        } else {
            utterancePCM = prefix
        }
    }

    private func appendUtterancePCM(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        let limit = Self.alignedPCMByteLimit(Self.maxUtterancePCMBytes)
        if chunk.count >= limit {
            utterancePCM = Data(chunk.suffix(limit))
            return
        }
        let overflow = utterancePCM.count + chunk.count - limit
        if overflow > 0 {
            let alignedKeep = Self.alignedPCMByteLimit(max(0, limit - chunk.count))
            var bounded = Data(capacity: alignedKeep + chunk.count)
            if alignedKeep > 0 {
                bounded.append(utterancePCM.suffix(alignedKeep))
            }
            bounded.append(chunk)
            utterancePCM = bounded
        } else {
            utterancePCM.append(chunk)
        }
    }

    private func setRecognizerPendingPCM(_ prefix: Data) {
        clearRecognizerPendingPCM()
        appendRecognizerPendingPCM(prefix)
    }

    private func appendRecognizerPendingPCM(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        let limit = Self.alignedPCMByteLimit(Self.maxRecognizerPendingPCMBytes)
        if chunk.count >= limit {
            recognizerPendingPCM = [Data(chunk.suffix(limit))]
            recognizerPendingPCMBytes = limit
            return
        }
        recognizerPendingPCM.append(chunk)
        recognizerPendingPCMBytes += chunk.count
        if recognizerPendingPCMBytes <= limit { return }
        var excess = recognizerPendingPCMBytes - limit
        var dropCount = 0
        while dropCount < recognizerPendingPCM.count, excess >= recognizerPendingPCM[dropCount].count {
            excess -= recognizerPendingPCM[dropCount].count
            recognizerPendingPCMBytes -= recognizerPendingPCM[dropCount].count
            dropCount += 1
        }
        if dropCount > 0 {
            recognizerPendingPCM = Array(recognizerPendingPCM.dropFirst(dropCount))
        }
        if excess > 0, let first = recognizerPendingPCM.first {
            let alignedExcess = min(
                first.count,
                excess + (excess % MemoryLayout<Int16>.size))
            let kept = Data(first.dropFirst(alignedExcess))
            recognizerPendingPCMBytes -= alignedExcess
            if kept.isEmpty {
                recognizerPendingPCM.removeFirst()
            } else {
                recognizerPendingPCM[0] = kept
            }
        }
    }

    private func clearRecognizerPendingPCM() {
        recognizerPendingPCM.removeAll(keepingCapacity: false)
        recognizerPendingPCMBytes = 0
    }

    private func endUtterance(completePCM: Data?) {
        switch sttMode {
        case .onDevice:
            guard !utteranceEnded else { return }
            utteranceEnded = true
            guard activeSink != nil, let recognizer = activeRecognizer, !recognizerFinishStarted else { return }
            recognizerFinishStarted = true
            let generation = recognizerGeneration
            recognizerFinishTask?.cancel()
            recognizerFinishTask = Task { @MainActor [weak self] in
                await self?.finishRecognizer(recognizer, generation: generation)
            }
        case .studioWAV:
            let pcm = completePCM ?? utterancePCM
            utterancePCM.removeAll()
            guard !pcm.isEmpty else { return }
            onEvent?(.utteranceFinished(settledText: nil, wavData: VoicePCM.wav(pcm)))
        }
    }

    private func startRecognizer(
        _ recognizer: any VoiceStreamRecognizer,
        router: RecognizerCallbackRouter,
        generation: Int
    ) async {
        do {
            let sink = try await recognizer.start { heard in
                router.deliver(heard)
            }
            guard recognizerGeneration == generation else {
                router.invalidate()
                recognizer.cancel()
                return
            }
            activeSink = sink
            let pending = recognizerPendingPCM
            clearRecognizerPendingPCM()
            for chunk in pending {
                if let buffer = Self.pcmBuffer(from: chunk) {
                    sink(buffer)
                }
            }
            if utteranceEnded, !recognizerFinishStarted {
                recognizerFinishStarted = true
                await finishRecognizer(recognizer, generation: generation)
            }
        } catch {
            guard recognizerGeneration == generation else { return }
            clearRecognizer()
            stopTapAndVAD()
            releaseLeaseIfIdle()
            onEvent?(.failed(Self.failClosedMessage))
        }
    }

    static func finishGraceMilliseconds(
        baseSilence: TimeInterval,
        useFastClose: Bool,
        hasRevisingText: Bool
    ) -> Int {
        if useFastClose {
            return 250
        }
        if baseSilence >= 2.0 {
            return hasRevisingText ? 2_500 : 1_800
        }
        return hasRevisingText ? 1_500 : 1_000
    }

    private func finishRecognizer(_ recognizer: any VoiceStreamRecognizer, generation: Int) async {
        guard !Task.isCancelled, recognizerGeneration == generation else { return }
        let liveFallback = latestRecognizerText
        let useFastClose = fastCloseTriggered
        let graceMs = Self.finishGraceMilliseconds(
            baseSilence: vad.configuration.silenceDuration,
            useFastClose: useFastClose,
            hasRevisingText: latestRecognizerHasRevising)
        let flushStartedAt = clock()
        fastCloseTriggered = false
        do {
            let text: String
            if liveFallback.isEmpty {
                text = try await recognizer.finish()
            } else {
                // Bound finalization wait when live text is already available so a slow
                // Apple SpeechAnalyzer flush cannot hang indefinitely, while giving
                // trailing revising words and long-silence configurations ample room.
                text = try await Self.finishWithGrace(
                    recognizer: recognizer,
                    fallback: { [weak self] in
                        guard let self, self.recognizerGeneration == generation, !self.latestRecognizerText.isEmpty else {
                            return liveFallback
                        }
                        return self.latestRecognizerText
                    },
                    grace: .milliseconds(graceMs))
            }
            let flushMs = Int((clock() - flushStartedAt) * 1000)
            guard !Task.isCancelled, recognizerGeneration == generation else { return }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let wasUnconfirmedBargeIn = pendingBargeInVerification
            pendingBargeInVerification = false
            clearRecognizer()
            if voiceBargeInEnabled && isListening {
                prewarmNextRecognizerIfNeeded()
            }
            if wasUnconfirmedBargeIn {
                if trimmed.isEmpty
                    || CoordinatorVAD.classifyBargeInTranscript(trimmed, context: endpointingContext) == .pureBackchannel
                {
                    AppLog.event(.info, .app, "voice stt finish", fields: [
                        "outcome": "backchannelDiscard",
                        "flushMs": "\(flushMs)",
                        "graceMs": "\(graceMs)",
                        "useFastClose": "\(useFastClose)",
                        "fallbackChars": "\(liveFallback.count)",
                        "resultChars": "\(trimmed.count)",
                    ])
                    // Confirmed false alarm or passive continuer: restore volume and keep playback untouched.
                    restorePlaybackVolume()
                    if isSpeaking {
                        vad.resumeSpeakingMute(at: clock())
                    }
                    return
                }
                if isSpeaking {
                    isCancellingForVoiceBargeIn = true
                    speechQueue.cancelAll()
                    isCancellingForVoiceBargeIn = false
                }
                restorePlaybackVolume()
                onEvent?(.voiceBargeInStarted)
                onEvent?(.speechEndpointDetected)
            } else {
                restorePlaybackVolume()
            }
            AppLog.event(.info, .app, "voice stt finish", fields: [
                "outcome": trimmed.isEmpty ? "empty" : "settled",
                "flushMs": "\(flushMs)",
                "graceMs": "\(graceMs)",
                "useFastClose": "\(useFastClose)",
                "fallbackChars": "\(liveFallback.count)",
                "resultChars": "\(trimmed.count)",
                "pendingBargeIn": "\(wasUnconfirmedBargeIn)",
            ])
            onEvent?(.utteranceFinished(settledText: text, wavData: nil))
        } catch {
            guard !Task.isCancelled, recognizerGeneration == generation else { return }
            let wasUnconfirmedBargeIn = pendingBargeInVerification
            pendingBargeInVerification = false
            restorePlaybackVolume()
            clearRecognizer()
            if voiceBargeInEnabled && isListening {
                prewarmNextRecognizerIfNeeded()
            }
            if wasUnconfirmedBargeIn {
                if isSpeaking {
                    vad.resumeSpeakingMute(at: clock())
                }
                return
            }
            onEvent?(.failed(String(localized: "On-device speech recognition failed.")))
        }
    }

    private static func finishWithGrace(
        recognizer: any VoiceStreamRecognizer,
        fallback: @escaping @MainActor () -> String,
        grace: Duration
    ) async throws -> String {
        @MainActor
        final class GraceRace {
            private let recognizer: any VoiceStreamRecognizer
            private let fallback: @MainActor () -> String
            private let grace: Duration
            private var continuation: CheckedContinuation<String, Error>?
            private var isResolved = false
            private var pendingResult: Result<String, Error>?
            private var finishTask: Task<Void, Never>?
            private var timeoutTask: Task<Void, Never>?

            init(
                recognizer: any VoiceStreamRecognizer,
                fallback: @escaping @MainActor () -> String,
                grace: Duration
            ) {
                self.recognizer = recognizer
                self.fallback = fallback
                self.grace = grace
            }

            func start(continuation: CheckedContinuation<String, Error>) {
                if let pendingResult {
                    self.pendingResult = nil
                    continuation.resume(with: pendingResult)
                    return
                }
                self.continuation = continuation
                if Task.isCancelled {
                    cancelExternal()
                    return
                }
                finishTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    do {
                        let text = try await self.recognizer.finish()
                        self.resolve(.success(text))
                    } catch {
                        self.resolve(.failure(error))
                    }
                }
                let grace = self.grace
                timeoutTask = Task { @MainActor [weak self] in
                    do {
                        try await Task.sleep(for: grace)
                    } catch {
                        return
                    }
                    guard let self else { return }
                    self.recognizer.cancel()
                    self.resolve(.success(self.fallback()))
                }
            }

            func cancelExternal() {
                recognizer.cancel()
                resolve(.failure(CancellationError()))
            }

            private func resolve(_ result: Result<String, Error>) {
                guard !isResolved else { return }
                isResolved = true
                let cont = continuation
                continuation = nil
                finishTask?.cancel()
                timeoutTask?.cancel()
                if let cont {
                    cont.resume(with: result)
                } else {
                    pendingResult = result
                }
            }
        }

        let race = GraceRace(recognizer: recognizer, fallback: fallback, grace: grace)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                race.start(continuation: continuation)
            }
        } onCancel: {
            Task { @MainActor in
                race.cancelExternal()
            }
        }
    }

    private func cancelActiveUtterance() {
        recognizerGeneration += 1
        recognizerStartTask?.cancel()
        recognizerStartTask = nil
        recognizerFinishTask?.cancel()
        recognizerFinishTask = nil
        activeRecognizer?.cancel()
        clearRecognizer()
        utterancePCM.removeAll()
    }

    private func clearRecognizer() {
        activeRecognizerRouter?.invalidate()
        activeRecognizerRouter = nil
        activeRecognizer = nil
        activeSink = nil
        latestRecognizerText = ""
        latestRecognizerHasRevising = false
        clearRecognizerPendingPCM()
        utteranceEnded = false
        recognizerFinishStarted = false
        recognizerFinishTask = nil
    }

    private static func pcmBuffer(from data: Data) -> AVAudioPCMBuffer? {
        let frames = data.count / MemoryLayout<Int16>.size
        guard frames > 0, let format = VoicePCM.format,
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
            let channel = buffer.int16ChannelData?[0]
        else { return nil }
        buffer.frameLength = AVAudioFrameCount(frames)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            memcpy(channel, base, frames * MemoryLayout<Int16>.size)
        }
        return buffer
    }

    // MARK: - Defaults

    private static func defaultModelStatus(for identifier: String) async -> VoiceInputModelStatus {
        if #available(iOS 26.0, *) {
            return await DeviceVoiceTranscriber.modelStatus(for: identifier)
        }
        return .unsupported
    }

    private static func defaultTranscriber() -> (any VoiceStreamRecognizer)? {
        if #available(iOS 26.0, *) {
            return DeviceVoiceTranscriber(
                language: Locale.current.identifier,
                keywords: [
                    "Kev", "Kevin", "OMP", "cmux", "tmux", "herdr", "agy",
                    "Codex", "Claude", "Aeron", "BitMEX", "TestFlight", "GitHub", "bug report",
                ])
        }
        return nil
    }

    private static func defaultRecordPermission() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            return true
        case .denied:
            return false
        case .undetermined:
            return await AVAudioApplication.requestRecordPermission()
        @unknown default:
            return false
        }
    }
}

private final class CoordinatorNotificationToken {
    private let center: NotificationCenter
    private let token: any NSObjectProtocol

    init(
        center: NotificationCenter = .default,
        name: Notification.Name,
        object: AnyObject? = nil,
        onReceive: @escaping @MainActor @Sendable () -> Void
    ) {
        self.center = center
        token = center.addObserver(forName: name, object: object, queue: .main) { _ in
            MainActor.assumeIsolated {
                onReceive()
            }
        }
    }

    init(
        center: NotificationCenter = .default,
        name: Notification.Name,
        typeKey: String,
        optionsKey: String,
        onReceive: @escaping @MainActor @Sendable (UInt?, UInt?) -> Void
    ) {
        self.center = center
        token = center.addObserver(forName: name, object: nil, queue: .main) { notification in
            let typeRaw = notification.userInfo?[typeKey] as? UInt
            let optionsRaw = notification.userInfo?[optionsKey] as? UInt
            MainActor.assumeIsolated {
                onReceive(typeRaw, optionsRaw)
            }
        }
    }

    deinit {
        center.removeObserver(token)
    }
}
