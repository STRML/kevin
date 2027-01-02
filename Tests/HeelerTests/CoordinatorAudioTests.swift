@preconcurrency import AVFoundation
import Foundation
import os
import Testing

@testable import Heeler

@MainActor
@Suite("Coordinator audio pipeline")
struct CoordinatorAudioTests {
    // MARK: - Fakes

    private final class FakeAudioBackend: AppAudioSessionBackend {
        var appliedConfigs: [AppAudioLeaseConfiguration] = []
        var activeCalls: [(active: Bool, notifyOthers: Bool)] = []
        var failNextApply = false

        func applyConfiguration(_ config: AppAudioLeaseConfiguration) throws {
            if failNextApply {
                failNextApply = false
                throw VoiceRecorderError.microphoneUnavailable
            }
            appliedConfigs.append(config)
        }

        func setActive(_ active: Bool, notifyOthers: Bool) throws {
            activeCalls.append((active, notifyOthers))
        }
    }

    private final class FakeEngine: CoordinatorAudioEngineProtocol, CoordinatorEngineNotificationSource {
        let notificationObject = NSObject()
        var isRunning = false
        var outputFormat: AVAudioFormat?
        var tapHandler: (@Sendable (Data, Double) -> Void)?
        var tapInstalled = false
        var scheduledBuffers: [AVAudioPCMBuffer] = []
        var pendingCompletions: [@Sendable () -> Void] = []
        var autoComplete: Bool
        var stopPlaybackCalls = 0
        var shutdownCalls = 0
        var currentVolume: Float = 1.0
        var volumeHistory: [Float] = []
        var startTapError: Error?
        var scheduleError: Error?

        var configurationChangeObject: AnyObject? { notificationObject }

        init(outputFormat: AVAudioFormat?, autoComplete: Bool = true) {
            self.outputFormat = outputFormat
            self.autoComplete = autoComplete
        }

        func startInputTap(onPCM: @escaping @Sendable (Data, Double) -> Void) throws {
            if let startTapError { throw startTapError }
            tapHandler = onPCM
            tapInstalled = true
            isRunning = true
        }

        func stopInputTap() {
            tapInstalled = false
            tapHandler = nil
        }

        func scheduleBuffer(_ buffer: AVAudioPCMBuffer, completion: @escaping @Sendable () -> Void) throws {
            if let scheduleError { throw scheduleError }
            scheduledBuffers.append(buffer)
            if autoComplete {
                completion()
            } else {
                pendingCompletions.append(completion)
            }
        }

        func setPlaybackVolume(_ volume: Float) {
            currentVolume = volume
            volumeHistory.append(volume)
        }

        func stopPlayback() {
            stopPlaybackCalls += 1
            completePending()
        }

        func completePending() {
            let completions = pendingCompletions
            pendingCompletions.removeAll()
            for completion in completions {
                completion()
            }
        }

        func completeFirstPending() {
            guard !pendingCompletions.isEmpty else { return }
            let completion = pendingCompletions.removeFirst()
            completion()
        }

        func shutdown() {
            shutdownCalls += 1
            stopInputTap()
            stopPlayback()
            isRunning = false
        }

        func emit(_ pcm: Data, level: Double = 0.5) {
            tapHandler?(pcm, level)
        }
    }

    @MainActor
    private final class EngineFactory {
        let format: AVAudioFormat?
        let autoComplete: Bool
        var engines: [FakeEngine] = []
        var configure: ((FakeEngine) -> Void)?

        init(format: AVAudioFormat?, autoComplete: Bool = true) {
            self.format = format
            self.autoComplete = autoComplete
        }

        func make() -> FakeEngine {
            let engine = FakeEngine(outputFormat: format, autoComplete: autoComplete)
            configure?(engine)
            engines.append(engine)
            return engine
        }
    }

    @MainActor
    private final class EventBox {
        var events: [CoordinatorAudioEvent] = []
    }

    @MainActor
    private final class ClockBox {
        var now: TimeInterval
        init(now: TimeInterval) {
            self.now = now
        }
    }

    @MainActor
    private final class HeldModelStatus {
        var started = false
        private var continuation: CheckedContinuation<VoiceInputModelStatus, Never>?

        func status(_ identifier: String) async -> VoiceInputModelStatus {
            started = true
            return await withCheckedContinuation { continuation in
                self.continuation = continuation
            }
        }

        func resume(_ status: VoiceInputModelStatus) {
            continuation?.resume(returning: status)
            continuation = nil
        }
    }

    private final class FakeSynthesizer: CoordinatorSpeechSynthesizerProtocol {
        var calls: [String] = []
        var buffers: [AVAudioPCMBuffer] = []
        var error: Error?
        var cancelCalls = 0

        func synthesizeBuffers(for text: String) async throws -> [AVAudioPCMBuffer] {
            calls.append(text)
            if let error { throw error }
            return buffers
        }

        func cancel() {
            cancelCalls += 1
        }
    }

    private final class FakeRemoteBackend: CoordinatorRemoteCommandBackend {
        var nowPlayingInfo: [String: Any]?
        var nowPlayingSetCount = 0
        var handlers: [CoordinatorRemoteCommand: @MainActor (CoordinatorRemoteCommand) -> Void] = [:]

        var registeredCommands: Set<CoordinatorRemoteCommand> {
            Set(handlers.keys)
        }

        func setNowPlayingInfo(_ info: [String: Any]?) {
            nowPlayingInfo = info
            nowPlayingSetCount += 1
        }

        func setHandler(
            for command: CoordinatorRemoteCommand,
            handler: (@MainActor (CoordinatorRemoteCommand) -> Void)?
        ) {
            if let handler {
                handlers[command] = handler
            } else {
                handlers.removeValue(forKey: command)
            }
        }
    }

    private final class FrameRecorder: Sendable {
        private let counts = OSAllocatedUnfairLock(initialState: [Int]())

        func append(_ count: Int) {
            counts.withLock { $0.append(count) }
        }

        func snapshot() -> [Int] {
            counts.withLock { $0 }
        }
    }

    @MainActor
    private final class FakeTranscriber: VoiceStreamRecognizer {
        let recorder = FrameRecorder()
        var started = false
        var finished = false
        var cancelled = false
        var finishCallCount = 0
        var holdFinish = false
        var finishReturned = false
        var onText: (@MainActor (VoiceHeard) -> Void)?
        var finishText = "hello world"
        private var finishWaiters: [CheckedContinuation<Void, Never>] = []

        func start(onText: @escaping @MainActor (VoiceHeard) -> Void) async throws -> VoiceAudioSink {
            started = true
            self.onText = onText
            let recorder = recorder
            return { @Sendable buffer in
                recorder.append(Int(buffer.frameLength))
            }
        }

        func finish() async throws -> String {
            finishCallCount += 1
            finished = true
            if holdFinish {
                await withCheckedContinuation { continuation in
                    finishWaiters.append(continuation)
                }
            }
            finishReturned = true
            return finishText
        }

        func cancel() {
            cancelled = true
        }

        func emit(_ heard: VoiceHeard) {
            onText?(heard)
        }

        func releaseFinish() {
            let waiters = finishWaiters
            finishWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
        }
    }

    // MARK: - Helpers

    private func pcm(samples: Int, value: Int16) -> Data {
        guard value != 0 else {
            return Data(count: samples * MemoryLayout<Int16>.size)
        }
        let targetRMS = min(1.0, abs(Double(value)) / 32_768.0)
        return sinePCM(samples: samples, frequency: 1_000, amplitude: min(1.0, targetRMS * 2.0.squareRoot()))
    }

    private func sinePCM(
        samples: Int,
        frequency: Double,
        amplitude: Double,
        sampleRate: Double = 16_000
    ) -> Data {
        var data = Data(capacity: samples * MemoryLayout<Int16>.size)
        for index in 0..<samples {
            let phase = 2.0 * .pi * frequency * Double(index) / sampleRate
            let scaled = max(-1.0, min(1.0, sin(phase) * amplitude))
            var sample = Int16(scaled * 32_767).littleEndian
            withUnsafeBytes(of: &sample) { data.append(contentsOf: $0) }
        }
        return data
    }

    private func wav(sampleRate: Int, channels: Int, frames: Int) -> Data {
        let dataSize = frames * channels * 2
        var data = Data()
        func appendASCII(_ text: String) {
            data.append(contentsOf: Array(text.utf8))
        }
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        appendASCII("RIFF")
        appendLE(UInt32(36 + dataSize))
        appendASCII("WAVE")
        appendASCII("fmt ")
        appendLE(UInt32(16))
        appendLE(UInt16(1))
        appendLE(UInt16(channels))
        appendLE(UInt32(sampleRate))
        appendLE(UInt32(sampleRate * channels * 2))
        appendLE(UInt16(channels * 2))
        appendLE(UInt16(16))
        appendASCII("data")
        appendLE(UInt32(dataSize))
        for frame in 0..<frames {
            for _ in 0..<channels {
                appendLE(Int16(1_000 + (frame % 64)))
            }
        }
        return data
    }

    private func wavContainer(
        formatTag: Int,
        channels: Int,
        sampleRate: Int,
        bitsPerSample: Int,
        payload: Data
    ) -> Data {
        var data = Data()
        func appendASCII(_ text: String) {
            data.append(contentsOf: Array(text.utf8))
        }
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        let frameBytes = channels * bitsPerSample / 8
        appendASCII("RIFF")
        appendLE(UInt32(36 + payload.count))
        appendASCII("WAVE")
        appendASCII("fmt ")
        appendLE(UInt32(16))
        appendLE(UInt16(formatTag))
        appendLE(UInt16(channels))
        appendLE(UInt32(sampleRate))
        appendLE(UInt32(sampleRate * frameBytes))
        appendLE(UInt16(frameBytes))
        appendLE(UInt16(bitsPerSample))
        appendASCII("data")
        appendLE(UInt32(payload.count))
        data.append(payload)
        return data
    }

    private func settings(
        sttMode: CoordinatorSTTMode = .studioASR,
        tunnelHostID: UUID? = nil,
        directBaseURL: String = "",
        sttModelID: String = "",
        useCarHandsFreeHFP: Bool = false,
        vadSilenceSeconds: Double = 1.0
    ) -> CoordinatorSettingsSnapshot {
        var snapshot = CoordinatorSettingsSnapshot.default
        snapshot.sttMode = sttMode
        snapshot.tunnelHostID = tunnelHostID
        snapshot.directBaseURL = directBaseURL
        snapshot.sttModelID = sttModelID
        snapshot.useCarHandsFreeHFP = useCarHandsFreeHFP
        snapshot.vadSilenceSeconds = vadSilenceSeconds
        return snapshot
    }

    private func studioSettings(
        useCarHandsFreeHFP: Bool = false,
        vadSilenceSeconds: Double = 1.0
    ) -> CoordinatorSettingsSnapshot {
        settings(
            sttMode: .studioASR,
            tunnelHostID: UUID(),
            sttModelID: "whisper",
            useCarHandsFreeHFP: useCarHandsFreeHFP,
            vadSilenceSeconds: vadSilenceSeconds)
    }

    private func makePipeline(
        format: AVAudioFormat? = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
        autoComplete: Bool = true,
        modelStatus: @escaping @MainActor (String) async -> VoiceInputModelStatus = { _ in .unsupported },
        makeTranscriber: @escaping @MainActor () -> (any VoiceStreamRecognizer)? = { nil },
        synthesizer: CoordinatorSpeechSynthesizerProtocol? = nil,
        clock: @escaping @MainActor () -> TimeInterval = { 100 },
        configureEngine: ((FakeEngine) -> Void)? = nil
    ) -> (
        pipeline: CoordinatorAudioPipeline,
        session: AppAudioSessionCoordinator,
        backend: FakeAudioBackend,
        factory: EngineFactory,
        remoteBackend: FakeRemoteBackend,
        events: EventBox
    ) {
        let backend = FakeAudioBackend()
        let session = AppAudioSessionCoordinator(backend: backend)
        let factory = EngineFactory(format: format, autoComplete: autoComplete)
        factory.configure = configureEngine
        let remoteBackend = FakeRemoteBackend()
        let events = EventBox()
        let pipeline = CoordinatorAudioPipeline(
            audioSession: session,
            engineFactory: { factory.make() },
            synthesizer: synthesizer ?? FakeSynthesizer(),
            remoteCommands: CoordinatorRemoteCommands(backend: remoteBackend),
            clock: clock,
            modelStatus: modelStatus,
            makeTranscriber: makeTranscriber,
            requestPermission: { true })
        pipeline.onEvent = { events.events.append($0) }
        return (pipeline, session, backend, factory, remoteBackend, events)
    }

    private func waitUntil(
        timeout: Duration = .seconds(2),
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return condition()
    }

    private func settle() async {
        for _ in 0..<20 {
            await Task.yield()
        }
    }

    // MARK: - VAD

    @Test func vadDetectsOnsetPreservesPreSpeechAndEndsOnTrailingSilence() throws {
        var vad = CoordinatorVAD(configuration: .init(silenceDuration: 0.2, preSpeechDuration: 0.5))
        vad.beginListening()
        let silence = pcm(samples: 1_600, value: 0)
        let speech = pcm(samples: 1_600, value: 12_000)
        var now = 0.0

        for _ in 0..<3 {
            let output = vad.process(pcm: silence, at: now)
            #expect(!output.speechStarted)
            #expect(!output.speechEnded)
            now += 0.1
        }
        #expect(vad.phase == .listening)

        let onset = vad.process(pcm: speech, at: now)
        now += 0.1
        #expect(onset.speechStarted)
        #expect(vad.phase == .speech)
        let onsetPCM = try #require(onset.utterancePCM)
        #expect(onsetPCM.count == 4 * 1_600 * 2, "three pre-speech chunks plus the onset chunk")

        let firstSilence = vad.process(pcm: silence, at: now)
        now += 0.1
        #expect(!firstSilence.speechEnded)
        #expect(firstSilence.utterancePCM == silence)

        let secondSilence = vad.process(pcm: silence, at: now)
        #expect(secondSilence.speechEnded)
        let utterance = try #require(secondSilence.utterance)
        #expect(utterance.count == 6 * 1_600 * 2)
        #expect(utterance.prefix(onsetPCM.count) == onsetPCM)
    }

    @Test func vadRingBufferKeepsOnlyHalfSecondOfPreSpeech() throws {
        var vad = CoordinatorVAD(configuration: .init(silenceDuration: 0.2, preSpeechDuration: 0.5))
        vad.beginListening()
        let silence = pcm(samples: 1_600, value: 0)
        let speech = pcm(samples: 1_600, value: 12_000)
        var now = 0.0
        for _ in 0..<8 {
            _ = vad.process(pcm: silence, at: now)
            now += 0.1
        }
        let onset = vad.process(pcm: speech, at: now)
        #expect(onset.speechStarted)
        let prefix = try #require(onset.utterancePCM)
        #expect(prefix.count == Int(0.5 * 16_000) * 2)
    }

    @Test func vadTimesOutAtThirtySeconds() {
        var activeVAD = CoordinatorVAD(configuration: .init(silenceDuration: 1.0, maxListenDuration: 30.0))
        activeVAD.beginListening()
        let speech = pcm(samples: 1_600, value: 12_000)
        for index in 0..<400 {
            let output = activeVAD.process(pcm: speech, at: Double(index) * 0.1)
            #expect(!output.timedOut, "continuous speech must survive past 30s idle timeout")
            #expect(!output.speechEnded)
        }
        #expect(activeVAD.phase == .speech)

        var cappedVAD = CoordinatorVAD(configuration: .init(
            silenceDuration: 1.0,
            maxListenDuration: 30.0,
            maxSpeechDuration: 5.0))
        cappedVAD.beginListening()
        var timeout: CoordinatorVAD.Output?
        for index in 0..<80 {
            let output = cappedVAD.process(pcm: speech, at: Double(index) * 0.1)
            if output.timedOut {
                timeout = output
                break
            }
        }
        let timedOut = timeout
        #expect(timedOut != nil)
        #expect(timedOut?.speechEnded == true)
        #expect(timedOut?.utterance != nil)
        #expect(cappedVAD.phase == .idle)

        var silentVAD = CoordinatorVAD(configuration: .init(silenceDuration: 1.0, maxListenDuration: 30.0))
        silentVAD.beginListening()
        let silence = pcm(samples: 1_600, value: 0)
        var silentTimeout: CoordinatorVAD.Output?
        for index in 0..<320 {
            let output = silentVAD.process(pcm: silence, at: Double(index) * 0.1)
            if output.timedOut {
                silentTimeout = output
                break
            }
        }
        #expect(silentTimeout?.timedOut == true)
        #expect(silentTimeout?.speechStarted == false)
        #expect(silentTimeout?.speechEnded == false)
    }

    @Test func vadDiscardsPostTTSEchoTailForAtLeastThreeHundredMilliseconds() {
        var vad = CoordinatorVAD(configuration: .init(echoTailDuration: 0.1, speechThreshold: 0.02))
        vad.beginListening()
        vad.beginSpeaking(at: 10.0)
        #expect(vad.isMuted)
        #expect(vad.isInputGated(at: 10.1))
        vad.endSpeaking(at: 20.0)
        #expect(!vad.isMuted)
        #expect(vad.isInputGated(at: 20.29))
        #expect(!vad.isInputGated(at: 20.31))

        let speech = pcm(samples: 1_600, value: 12_000)
        let gated = vad.process(pcm: speech, at: 20.2)
        #expect(gated.isGated)
        #expect(!gated.speechStarted)
        #expect(vad.phase == .listening)

        let afterTail = vad.process(pcm: speech, at: 20.31)
        #expect(!afterTail.isGated)
        #expect(afterTail.speechStarted)
    }

    // MARK: - Speech queue

    @Test func speechQueuePlaysOutOfOrderWAVsInStrictSentenceOrder() async throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let engine = FakeEngine(outputFormat: format)
        let synthesizer = FakeSynthesizer()
        let queue = CoordinatorSpeechQueue(engine: engine, synthesizer: synthesizer)
        var finished = false
        queue.onSpeechFinished = { finished = true }

        queue.enqueue(index: 1, text: "second", wavData: wav(sampleRate: 16_000, channels: 1, frames: 320))
        await settle()
        #expect(engine.scheduledBuffers.isEmpty, "sentence 2 waits for sentence 1")

        queue.enqueue(index: 0, text: "first", wavData: wav(sampleRate: 16_000, channels: 1, frames: 160))
        #expect(await waitUntil { engine.scheduledBuffers.count == 2 })
        #expect(engine.scheduledBuffers.map(\.frameLength) == [160, 320])
        #expect(synthesizer.calls.isEmpty)
        await settle()
        #expect(!finished, "speech does not finish before finish() is requested")
        #expect(queue.isSpeaking)

        queue.finish()
        #expect(await waitUntil { finished })
        #expect(!queue.isSpeaking)
    }

    @Test func speechQueuePlaysEnqueueAfterFinishInOrder() async throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let engine = FakeEngine(outputFormat: format)
        let synthesizer = FakeSynthesizer()
        let queue = CoordinatorSpeechQueue(engine: engine, synthesizer: synthesizer)
        var finished = false
        queue.onSpeechFinished = { finished = true }

        queue.enqueue(index: 1, text: "second", wavData: wav(sampleRate: 16_000, channels: 1, frames: 320))
        queue.finish()
        queue.enqueue(index: 0, text: "first", wavData: wav(sampleRate: 16_000, channels: 1, frames: 160))
        #expect(await waitUntil { engine.scheduledBuffers.count == 2 && finished })
        #expect(engine.scheduledBuffers.map(\.frameLength) == [160, 320])
        #expect(!queue.isSpeaking)
    }

    @Test func speechQueuePlaysLateLowerIndexAfterFinishAndFinishes() async throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let engine = FakeEngine(outputFormat: format, autoComplete: false)
        let synthesizer = FakeSynthesizer()
        let queue = CoordinatorSpeechQueue(engine: engine, synthesizer: synthesizer)
        var finished = false
        queue.onSpeechFinished = { finished = true }

        queue.enqueue(index: 1, text: "second", wavData: wav(sampleRate: 16_000, channels: 1, frames: 160))
        await settle()
        queue.finish()
        #expect(await waitUntil { engine.scheduledBuffers.count == 1 })
        queue.enqueue(index: 0, text: "first", wavData: wav(sampleRate: 16_000, channels: 1, frames: 320))
        engine.completePending()
        #expect(await waitUntil { engine.scheduledBuffers.count == 2 })
        engine.completePending()
        #expect(await waitUntil { finished })
        #expect(engine.scheduledBuffers.map(\.frameLength) == [160, 320])
        #expect(!queue.isSpeaking)
    }

    @Test func wavParserReadsHeadersAndResamplesToOutputFormat() async throws {
        let data = wav(sampleRate: 24_000, channels: 1, frames: 480)
        let header = try #require(CoordinatorWAVDecoder.parse(data))
        #expect(header.sampleRate == 24_000)
        #expect(header.channels == 1)
        #expect(header.bitsPerSample == 16)
        #expect(header.formatTag == 1)
        #expect(header.dataLength == 480 * 2)

        let outputFormat = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let buffers = try #require(CoordinatorWAVDecoder.buffers(from: data, outputFormat: outputFormat))
        #expect(buffers.count == 1)
        let converted = buffers[0]
        #expect(converted.format.sampleRate == 48_000)
        #expect(converted.format.channelCount == 2)
        #expect(converted.frameLength == 960)
    }

    @Test func wavResamplerDrainsTrailingFramesForLongMonoInput() throws {
        let outputFormat = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        var rampPayload = Data(capacity: 5_000 * 2)
        for frame in 0..<5_000 {
            var sample = Int16(frame).littleEndian
            withUnsafeBytes(of: &sample) { rampPayload.append(contentsOf: $0) }
        }
        let mono24k = wavContainer(
            formatTag: 1, channels: 1, sampleRate: 24_000, bitsPerSample: 16, payload: rampPayload)
        let output24k = try #require(CoordinatorWAVDecoder.buffers(from: mono24k, outputFormat: outputFormat))
        #expect(output24k.count == 1)
        #expect(output24k[0].frameLength == 10_000)
        let channel = try #require(output24k[0].floatChannelData?[0])
        #expect(channel[0] < 0.01)
        #expect(channel[9_998] > 0.12, "later converter slices must advance through the source")

        let mono16k = wavContainer(
            formatTag: 1, channels: 1, sampleRate: 16_000, bitsPerSample: 16, payload: Data(count: 16_000 * 2))
        let output16k = try #require(CoordinatorWAVDecoder.buffers(from: mono16k, outputFormat: outputFormat))
        #expect(output16k.count == 1)
        #expect(output16k[0].frameLength == 48_000)
    }

    @Test func speechQueueConcatenatesSynthesizerBuffersBeforeResamplingAndScheduling() async throws {
        let synthFormat = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let outputFormat = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let engine = FakeEngine(outputFormat: outputFormat)
        let synthesizer = FakeSynthesizer()
        var buffers: [AVAudioPCMBuffer] = []
        for _ in 0..<3 {
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: synthFormat, frameCapacity: 480))
            buffer.frameLength = 480
            let channel = try #require(buffer.floatChannelData?[0])
            for index in 0..<480 {
                channel[index] = 0.5
            }
            buffers.append(buffer)
        }
        synthesizer.buffers = buffers
        let queue = CoordinatorSpeechQueue(engine: engine, synthesizer: synthesizer)
        queue.enqueue(index: 0, text: "hello", wavData: nil)
        queue.finish()
        #expect(await waitUntil { engine.scheduledBuffers.count == 1 && !queue.isSpeaking })
        let scheduled = engine.scheduledBuffers[0]
        #expect(scheduled.frameLength == 4320)
        let channel = try #require(scheduled.floatChannelData?[0])
        #expect(abs(channel[2_000] - 0.5) < 0.05)
    }

    @Test func speechQueueJoinsMixedFormatSynthesizerBuffers() async throws {
        let outputFormat = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let engine = FakeEngine(outputFormat: outputFormat)
        let synthesizer = FakeSynthesizer()
        var buffers: [AVAudioPCMBuffer] = []
        for (rate, value) in [(16_000.0, Float(0.25)), (24_000.0, Float(0.5))] {
            let format = try #require(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
            buffer.frameLength = 480
            let channel = try #require(buffer.floatChannelData?[0])
            for index in 0..<480 {
                channel[index] = value
            }
            buffers.append(buffer)
        }
        synthesizer.buffers = buffers
        let queue = CoordinatorSpeechQueue(engine: engine, synthesizer: synthesizer)
        queue.enqueue(index: 0, text: "hello", wavData: nil)
        queue.finish()
        #expect(await waitUntil { engine.scheduledBuffers.count == 1 && !queue.isSpeaking })
        let scheduled = engine.scheduledBuffers[0]
        #expect(scheduled.frameLength == 2_400)
        let channel = try #require(scheduled.floatChannelData?[0])
        #expect(abs(channel[700] - 0.25) < 0.05)
        #expect(abs(channel[1_800] - 0.5) < 0.05)
    }

    @Test func speechQueueFallsBackToSynthesizerForMissingOrInvalidWAV() async throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let engine = FakeEngine(outputFormat: format)
        let synthBuffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 80))
        synthBuffer.frameLength = 80
        let synthesizer = FakeSynthesizer()
        synthesizer.buffers = [synthBuffer]
        let queue = CoordinatorSpeechQueue(engine: engine, synthesizer: synthesizer)

        queue.enqueue(index: 0, text: "missing", wavData: nil)
        queue.enqueue(index: 1, text: "broken", wavData: Data([0x00, 0x01, 0x02]))
        queue.finish()
        #expect(
            await waitUntil {
                engine.scheduledBuffers.count == 2 && synthesizer.calls == ["missing", "broken"]
            })
        #expect(engine.scheduledBuffers[0] === synthBuffer)
        #expect(engine.scheduledBuffers[1] === synthBuffer)
    }

    @Test func speechQueueCancelAllStopsPlaybackAndDropsPendingSentences() async throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let engine = FakeEngine(outputFormat: format, autoComplete: false)
        let synthesizer = FakeSynthesizer()
        let queue = CoordinatorSpeechQueue(engine: engine, synthesizer: synthesizer)
        var finishedCount = 0
        queue.onSpeechFinished = { finishedCount += 1 }

        queue.enqueue(index: 0, text: "one", wavData: wav(sampleRate: 16_000, channels: 1, frames: 160))
        queue.enqueue(index: 1, text: "two", wavData: wav(sampleRate: 16_000, channels: 1, frames: 160))
        #expect(await waitUntil { engine.scheduledBuffers.count == 1 })
        #expect(queue.isSpeaking)

        queue.cancelAll()
        #expect(!queue.isSpeaking)
        #expect(finishedCount == 1)
        #expect(engine.stopPlaybackCalls == 1)
        #expect(synthesizer.cancelCalls == 1)
        await settle()
        #expect(engine.scheduledBuffers.count == 1, "the queued second sentence never starts")
    }

    // MARK: - Remote commands

    @Test func remoteCommandsHoldNowPlayingOnlyWhileActiveAndClearOnlyOwnEntry() {
        let backend = FakeRemoteBackend()
        backend.nowPlayingInfo = ["foreign": "other app"]
        let commands = CoordinatorRemoteCommands(backend: backend)

        commands.endHoldingNowPlaying()
        #expect(backend.nowPlayingInfo != nil, "releasing without holding never touches now playing")

        var received: [CoordinatorRemoteCommand] = []
        commands.beginHoldingNowPlaying { command in
            received.append(command)
        }
        #expect(commands.isHoldingNowPlaying)
        #expect(backend.registeredCommands == Set([.togglePlayPause, .play, .pause]))
        #expect(backend.nowPlayingInfo != nil)
        backend.handlers[.pause]?(.pause)
        #expect(received == [.pause])

        commands.endHoldingNowPlaying()
        #expect(!commands.isHoldingNowPlaying)
        #expect(backend.registeredCommands.isEmpty)
        #expect(backend.nowPlayingInfo == nil)
    }

    // MARK: - Pipeline

    @Test func studioASRCapturesSixteenKilohertzWAVOnTrailingSilence() async throws {
        let backend = FakeAudioBackend()
        let session = AppAudioSessionCoordinator(backend: backend)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let factory = EngineFactory(format: format)
        let pipeline = CoordinatorAudioPipeline(
            audioSession: session,
            engineFactory: { factory.make() },
            synthesizer: FakeSynthesizer(),
            remoteCommands: CoordinatorRemoteCommands(backend: FakeRemoteBackend()),
            clock: { 100 },
            modelStatus: { _ in .unsupported },
            makeTranscriber: { nil },
            requestPermission: { true })
        var events: [CoordinatorAudioEvent] = []
        pipeline.onEvent = { events.append($0) }

        try await pipeline.startListening(settings: studioSettings(vadSilenceSeconds: 0.2))
        #expect(pipeline.isListening)
        #expect(session.activeCaptureOwner == .coordinatorVoice)
        let engine = try #require(factory.engines.first)
        #expect(engine.tapInstalled)

        let silence = pcm(samples: 1_600, value: 0)
        let speech = pcm(samples: 1_600, value: 12_000)
        engine.emit(silence, level: 0)
        engine.emit(speech, level: 0.8)
        engine.emit(silence, level: 0)
        engine.emit(silence, level: 0)

        let finished = events.compactMap { event -> Data? in
            if case .utteranceFinished(_, let data) = event { return data }
            return nil
        }
        let wavData = try #require(finished.first)
        let header = try #require(CoordinatorWAVDecoder.parse(wavData))
        #expect(header.sampleRate == 16_000)
        #expect(header.channels == 1)
        #expect(header.bitsPerSample == 16)
        #expect(header.dataLength >= speech.count)
        #expect(!pipeline.isListening)
        #expect(!engine.tapInstalled)
        #expect(!session.isSessionActive)
    }

    @Test func failClosedWhenOnDeviceModelNotInstalledWithoutStudioEndpoint() async throws {
        let backend = FakeAudioBackend()
        let session = AppAudioSessionCoordinator(backend: backend)
        let factory = EngineFactory(format: nil)
        let pipeline = CoordinatorAudioPipeline(
            audioSession: session,
            engineFactory: { factory.make() },
            synthesizer: FakeSynthesizer(),
            remoteCommands: CoordinatorRemoteCommands(backend: FakeRemoteBackend()),
            clock: { 100 },
            modelStatus: { _ in .notInstalled },
            makeTranscriber: { nil },
            requestPermission: { true })
        var events: [CoordinatorAudioEvent] = []
        pipeline.onEvent = { events.append($0) }

        try await pipeline.startListening(settings: settings(sttMode: .onDevicePreferred))
        #expect(!pipeline.isListening)
        #expect(factory.engines.isEmpty)
        #expect(!session.isSessionActive)
        #expect(events.contains(.failed(CoordinatorAudioPipeline.failClosedMessage)))
    }

    @Test func onDeviceTranscriptionUsesPreSpeechRingAndFinishesOnSilence() async throws {
        let backend = FakeAudioBackend()
        let session = AppAudioSessionCoordinator(backend: backend)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let factory = EngineFactory(format: format)
        let transcriber = FakeTranscriber()
        let pipeline = CoordinatorAudioPipeline(
            audioSession: session,
            engineFactory: { factory.make() },
            synthesizer: FakeSynthesizer(),
            remoteCommands: CoordinatorRemoteCommands(backend: FakeRemoteBackend()),
            clock: { 100 },
            modelStatus: { _ in .installed },
            makeTranscriber: { transcriber },
            requestPermission: { true })
        var events: [CoordinatorAudioEvent] = []
        pipeline.onEvent = { events.append($0) }

        try await pipeline.startListening(
            settings: settings(sttMode: .onDevicePreferred, vadSilenceSeconds: 0.2))
        let engine = try #require(factory.engines.first)
        let silence = pcm(samples: 1_600, value: 0)
        let speech = pcm(samples: 1_600, value: 12_000)

        engine.emit(silence, level: 0)
        engine.emit(speech, level: 0.8)
        #expect(await waitUntil { transcriber.started })

        var heard = VoiceHeard()
        heard.settled = "hello"
        heard.revising = "wor"
        transcriber.emit(heard)

        engine.emit(speech, level: 0.8)
        engine.emit(silence, level: 0)
        engine.emit(silence, level: 0)

        #expect(await waitUntil { transcriber.finished })
        #expect(
            await waitUntil {
                events.contains(.utteranceFinished(settledText: "hello world", wavData: nil))
            })
        #expect(events.contains(.transcriptUpdated(settled: "hello", revising: "wor")))
        let counts = transcriber.recorder.snapshot()
        #expect(counts.reduce(0, +) >= 4 * 1_600, "pre-speech audio is fed before live chunks")
        #expect(!pipeline.isListening)
        #expect(!transcriber.cancelled)
    }

    @Test func bargeInCancelsSpeechPlaybackAndActiveTranscriber() async throws {
        let backend = FakeAudioBackend()
        let session = AppAudioSessionCoordinator(backend: backend)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let factory = EngineFactory(format: format, autoComplete: false)
        let remoteBackend = FakeRemoteBackend()
        let transcriber = FakeTranscriber()
        let synthesizer = FakeSynthesizer()
        let pipeline = CoordinatorAudioPipeline(
            audioSession: session,
            engineFactory: { factory.make() },
            synthesizer: synthesizer,
            remoteCommands: CoordinatorRemoteCommands(backend: remoteBackend),
            clock: { 100 },
            modelStatus: { _ in .installed },
            makeTranscriber: { transcriber },
            requestPermission: { true })
        var events: [CoordinatorAudioEvent] = []
        pipeline.onEvent = { events.append($0) }

        try await pipeline.startListening(
            settings: settings(sttMode: .onDevicePreferred, vadSilenceSeconds: 0.2))
        let engine = try #require(factory.engines.first)
        let speech = pcm(samples: 1_600, value: 12_000)
        engine.emit(speech, level: 0.8)
        #expect(await waitUntil { transcriber.started })

        await pipeline.enqueueSpeechSentence(
            "first", wavData: wav(sampleRate: 16_000, channels: 1, frames: 160))
        await pipeline.enqueueSpeechSentence(
            "second", wavData: wav(sampleRate: 16_000, channels: 1, frames: 160))
        #expect(await waitUntil { engine.scheduledBuffers.count == 1 })
        #expect(pipeline.isSpeaking)
        #expect(remoteBackend.registeredCommands == Set([.togglePlayPause, .play, .pause]))
        #expect(remoteBackend.nowPlayingInfo != nil)

        await pipeline.cancelAllAudio()
        #expect(!pipeline.isSpeaking)
        #expect(!pipeline.isListening)
        #expect(transcriber.cancelled)
        #expect(engine.stopPlaybackCalls >= 1)
        #expect(remoteBackend.registeredCommands.isEmpty)
        #expect(remoteBackend.nowPlayingInfo == nil)
        #expect(events.contains(.bargeInTriggered))
        #expect(events.contains(.speechPlaybackFinished))
        await settle()
        #expect(engine.scheduledBuffers.count == 1)
        #expect(!session.isSessionActive)
    }

    @Test func configurationChangeAndInterruptionRebuildEngineAndReinstallTap() async throws {
        let backend = FakeAudioBackend()
        let session = AppAudioSessionCoordinator(backend: backend)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let factory = EngineFactory(format: format)
        let pipeline = CoordinatorAudioPipeline(
            audioSession: session,
            engineFactory: { factory.make() },
            synthesizer: FakeSynthesizer(),
            remoteCommands: CoordinatorRemoteCommands(backend: FakeRemoteBackend()),
            clock: { 100 },
            modelStatus: { _ in .unsupported },
            makeTranscriber: { nil },
            requestPermission: { true })
        var events: [CoordinatorAudioEvent] = []
        pipeline.onEvent = { events.append($0) }

        try await pipeline.startListening(settings: studioSettings())
        #expect(factory.engines.count == 1)
        #expect(factory.engines[0].tapInstalled)

        NotificationCenter.default.post(
            name: .AVAudioEngineConfigurationChange, object: factory.engines[0].notificationObject)
        #expect(
            await waitUntil {
                factory.engines.count == 2 && factory.engines[1].tapInstalled
            })
        #expect(factory.engines[0].shutdownCalls == 1)
        #expect(factory.engines[1].shutdownCalls == 0)
        #expect(pipeline.isListening)
        #expect(events.contains(.routeOrInterruptionRecovered))

        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: UInt(AVAudioSession.InterruptionType.began.rawValue)])
        #expect(await waitUntil { !factory.engines[1].tapInstalled })
        #expect(factory.engines.count == 2)
        #expect(events.contains(.failed("Audio was interrupted.")))

        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: UInt(AVAudioSession.InterruptionType.ended.rawValue),
                AVAudioSessionInterruptionOptionKey: UInt(AVAudioSession.InterruptionOptions.shouldResume.rawValue),
            ])
        #expect(
            await waitUntil {
                factory.engines.count == 3 && factory.engines[2].tapInstalled
            })
        #expect(pipeline.isListening)
        #expect(factory.engines[1].shutdownCalls == 1)
        #expect(events.filter { $0 == .routeOrInterruptionRecovered }.count == 2)
    }

    @Test func teardownForBackgroundReleasesLeaseClearsNowPlayingAndShutsDownEngine() async throws {
        let backend = FakeAudioBackend()
        let session = AppAudioSessionCoordinator(backend: backend)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let factory = EngineFactory(format: format, autoComplete: false)
        let remoteBackend = FakeRemoteBackend()
        let pipeline = CoordinatorAudioPipeline(
            audioSession: session,
            engineFactory: { factory.make() },
            synthesizer: FakeSynthesizer(),
            remoteCommands: CoordinatorRemoteCommands(backend: remoteBackend),
            clock: { 100 },
            modelStatus: { _ in .unsupported },
            makeTranscriber: { nil },
            requestPermission: { true })

        try await pipeline.startListening(settings: studioSettings())
        let engine = try #require(factory.engines.first)
        await pipeline.enqueueSpeechSentence(
            "playing", wavData: wav(sampleRate: 16_000, channels: 1, frames: 160))
        #expect(await waitUntil { engine.scheduledBuffers.count == 1 })
        #expect(session.isSessionActive)
        #expect(remoteBackend.nowPlayingInfo != nil)

        await pipeline.teardownForBackground()
        #expect(!pipeline.isListening)
        #expect(!pipeline.isSpeaking)
        #expect(engine.shutdownCalls == 1)
        #expect(!engine.tapInstalled)
        #expect(!session.isSessionActive)
        #expect(session.activeOwners.isEmpty)
        #expect(backend.activeCalls.last?.active == false)
        #expect(backend.activeCalls.last?.notifyOthers == true)
        #expect(remoteBackend.registeredCommands.isEmpty)
        #expect(remoteBackend.nowPlayingInfo == nil)
    }

    @Test func teardownWithoutHoldingNowPlayingNeverClearsNowPlaying() async throws {
        let backend = FakeAudioBackend()
        let session = AppAudioSessionCoordinator(backend: backend)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let factory = EngineFactory(format: format)
        let remoteBackend = FakeRemoteBackend()
        let pipeline = CoordinatorAudioPipeline(
            audioSession: session,
            engineFactory: { factory.make() },
            synthesizer: FakeSynthesizer(),
            remoteCommands: CoordinatorRemoteCommands(backend: remoteBackend),
            clock: { 100 },
            modelStatus: { _ in .unsupported },
            makeTranscriber: { nil },
            requestPermission: { true })

        try await pipeline.startListening(settings: studioSettings())
        await pipeline.teardownForBackground()
        #expect(remoteBackend.nowPlayingSetCount == 0)
        #expect(!session.isSessionActive)
    }

    @Test func hfpSelectionReplacesA2DPOptionsAndRestoresDefaultOnNextSession() async throws {
        let backend = FakeAudioBackend()
        let session = AppAudioSessionCoordinator(backend: backend)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let factory = EngineFactory(format: format)
        let pipeline = CoordinatorAudioPipeline(
            audioSession: session,
            engineFactory: { factory.make() },
            synthesizer: FakeSynthesizer(),
            remoteCommands: CoordinatorRemoteCommands(backend: FakeRemoteBackend()),
            clock: { 100 },
            modelStatus: { _ in .unsupported },
            makeTranscriber: { nil },
            requestPermission: { true })

        try await pipeline.startListening(settings: studioSettings(useCarHandsFreeHFP: false))
        let defaultConfig = try #require(backend.appliedConfigs.last)
        #expect(defaultConfig.category == .playAndRecord)
        #expect(defaultConfig.mode == .default)
        #expect(defaultConfig.wantsExclusiveCapture)
        #expect(defaultConfig.options.contains(.allowBluetoothA2DP))
        #expect(defaultConfig.options.contains(.defaultToSpeaker))
        #expect(!defaultConfig.options.contains(.allowBluetoothHFP))
        if #available(iOS 26.0, *) {
            #expect(defaultConfig.options.contains(.bluetoothHighQualityRecording))
        }
        await pipeline.teardownForBackground()

        try await pipeline.startListening(settings: studioSettings(useCarHandsFreeHFP: true))
        let hfpConfig = try #require(backend.appliedConfigs.last)
        #expect(hfpConfig.options.contains(.allowBluetoothHFP))
        #expect(!hfpConfig.options.contains(.allowBluetoothA2DP))
        if #available(iOS 26.0, *) {
            #expect(!hfpConfig.options.contains(.bluetoothHighQualityRecording))
        }
        await pipeline.teardownForBackground()

        try await pipeline.startListening(settings: studioSettings(useCarHandsFreeHFP: false))
        let restoredConfig = try #require(backend.appliedConfigs.last)
        #expect(restoredConfig.options.contains(.allowBluetoothA2DP))
        #expect(!restoredConfig.options.contains(.allowBluetoothHFP))
        await pipeline.teardownForBackground()
    }

    @Test func earconsScheduleToneBuffersOnTheEngine() async throws {
        let backend = FakeAudioBackend()
        let session = AppAudioSessionCoordinator(backend: backend)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let factory = EngineFactory(format: format)
        let pipeline = CoordinatorAudioPipeline(
            audioSession: session,
            engineFactory: { factory.make() },
            synthesizer: FakeSynthesizer(),
            remoteCommands: CoordinatorRemoteCommands(backend: FakeRemoteBackend()),
            clock: { 100 },
            modelStatus: { _ in .unsupported },
            makeTranscriber: { nil },
            requestPermission: { true })

        pipeline.playEarcon(.listeningStart)
        let engine = try #require(factory.engines.first)
        #expect(engine.scheduledBuffers.count == 1)
        let buffer = try #require(engine.scheduledBuffers.first)
        #expect(buffer.format.sampleRate == 16_000)
        #expect(buffer.frameLength > 0)
        #expect(await waitUntil { !session.isSessionActive })
    }

    @Test func earconScheduleFailureReleasesLease() async throws {
        let harness = makePipeline(configureEngine: { engine in
            engine.scheduleError = CoordinatorAudioEngineError.bufferFormatMismatch
        })
        harness.pipeline.playEarcon(.thinkingTick)
        #expect(await waitUntil { !harness.session.isSessionActive })
        #expect(harness.factory.engines.first?.scheduledBuffers.isEmpty == true)
        #expect(await waitUntil {
            harness.events.events.contains(.failed(CoordinatorSpeechQueue.playbackFailureMessage))
        })
    }

    @Test func vadBeginSpeakingClearsBufferedSpeech() throws {
        var vad = CoordinatorVAD(configuration: .init(silenceDuration: 0.2, preSpeechDuration: 0.5))
        vad.beginListening()
        let silence = pcm(samples: 1_600, value: 0)
        let speech = pcm(samples: 1_600, value: 12_000)
        _ = vad.process(pcm: silence, at: 0)
        let onset = vad.process(pcm: speech, at: 0.1)
        #expect(onset.speechStarted)
        #expect(vad.phase == .speech)

        vad.beginSpeaking(at: 1.0)
        #expect(vad.phase == .listening)
        vad.endSpeaking(at: 1.0)
        #expect(vad.isInputGated(at: 1.29))
        let afterTail = vad.process(pcm: speech, at: 1.31)
        #expect(afterTail.speechStarted)
        let prefix = try #require(afterTail.utterancePCM)
        #expect(prefix == speech, "old pre-TTS ring audio is discarded")
    }

    @Test func wavDecoderRejectsOverlongAudioAndMalformedFmtSize() throws {
        let overlongPayload = Data(repeating: 128, count: 8_000 * 121)
        let overlong = wavContainer(
            formatTag: 1, channels: 1, sampleRate: 8_000, bitsPerSample: 8, payload: overlongPayload)
        #expect(CoordinatorWAVDecoder.parse(overlong) != nil)
        let outputFormat = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        #expect(CoordinatorWAVDecoder.buffers(from: overlong, outputFormat: outputFormat) == nil)
        #expect(CoordinatorWAVDecoder.parse(Data(count: CoordinatorWAVDecoder.maximumInputBytes + 1)) == nil)

        var malformed = wav(sampleRate: 16_000, channels: 1, frames: 16)
        malformed[16] = 15
        malformed[17] = 0
        malformed[18] = 0
        malformed[19] = 0
        #expect(CoordinatorWAVDecoder.parse(malformed) == nil)

        let truncatedExtensible = wavContainer(
            formatTag: 0xFFFE, channels: 1, sampleRate: 16_000, bitsPerSample: 16,
            payload: Data([0x01, 0x00, 0, 0, 0, 0, 0, 0]))
        #expect(CoordinatorWAVDecoder.parse(truncatedExtensible) == nil)
    }

    @Test func wavDecoderSanitizesFloatSamples() throws {
        var payload = Data()
        func appendLE(_ value: UInt32) {
            withUnsafeBytes(of: value.littleEndian) { payload.append(contentsOf: $0) }
        }
        appendLE(0x7FC0_0000)
        appendLE(0x7F80_0000)
        appendLE(0x7F7F_FFFF)
        appendLE(0xFF80_0000)
        let data = wavContainer(
            formatTag: 3, channels: 1, sampleRate: 16_000, bitsPerSample: 32, payload: payload)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffers = try #require(CoordinatorWAVDecoder.buffers(from: data, outputFormat: format))
        let channel = try #require(buffers[0].floatChannelData?[0])
        #expect(channel[0] == 0)
        #expect(channel[1] == 0)
        #expect(channel[2] == 1)
        #expect(channel[3] == 0)
    }

    @Test func synthFallbackBuffersAreConvertedToEngineOutputFormat() async throws {
        let synthFormat = try #require(AVAudioFormat(standardFormatWithSampleRate: 22_050, channels: 1))
        let synthBuffer = try #require(AVAudioPCMBuffer(pcmFormat: synthFormat, frameCapacity: 441))
        synthBuffer.frameLength = 441
        let synthesizer = FakeSynthesizer()
        synthesizer.buffers = [synthBuffer]
        let outputFormat = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let harness = makePipeline(format: outputFormat, synthesizer: synthesizer)

        await harness.pipeline.enqueueSpeechSentence("hello", wavData: nil)
        await harness.pipeline.finishSpeechQueue()
        #expect(await waitUntil { harness.factory.engines.first?.scheduledBuffers.count == 1 })
        let engine = try #require(harness.factory.engines.first)
        let scheduled = try #require(engine.scheduledBuffers.first)
        #expect(scheduled.format == outputFormat)
        #expect(scheduled.format.sampleRate == 48_000)
        #expect(scheduled.format.channelCount == 2)
        #expect(abs(Int(scheduled.frameLength) - 960) <= 2)
    }

    @Test func emptySpeechTextSkipsSynthesizerWrite() async throws {
        let synthesizer = CoordinatorSystemSpeechSynthesizer()
        let buffers = try await synthesizer.synthesizeBuffers(for: " \n\t ")
        #expect(buffers.isEmpty)
    }

    @Test func speechStartCancelsPreTTSUtterance() async throws {
        let transcriber = FakeTranscriber()
        let harness = makePipeline(
            autoComplete: false,
            modelStatus: { _ in .installed },
            makeTranscriber: { transcriber })
        try await harness.pipeline.startListening(
            settings: settings(sttMode: .onDevicePreferred, vadSilenceSeconds: 0.2))
        let engine = try #require(harness.factory.engines.first)
        engine.emit(pcm(samples: 1_600, value: 12_000), level: 0.8)
        #expect(await waitUntil { transcriber.started })
        #expect(!transcriber.cancelled)

        await harness.pipeline.enqueueSpeechSentence(
            "confirm", wavData: wav(sampleRate: 16_000, channels: 1, frames: 160))
        #expect(await waitUntil { engine.scheduledBuffers.count == 1 })
        #expect(transcriber.cancelled)
        await harness.pipeline.cancelAllAudio()
        #expect(
            !harness.events.events.contains {
                if case .utteranceFinished(let text, _) = $0 { return text != nil }
                return false
            })
    }

    @Test func failClosedForUnsafeStudioEndpoints() async throws {
        let invalidDirect = [
            "http://evil.example/v1",
            "https://user:pass@host/v1",
            "https://host/v1?x=1",
            "invalid",
            "",
        ]
        for url in invalidDirect {
            var settings = settings(
                sttMode: .onDevicePreferred, directBaseURL: url, sttModelID: "whisper")
            settings.endpointMode = .directHTTPS
            let harness = makePipeline(modelStatus: { _ in .notInstalled })
            try await harness.pipeline.startListening(settings: settings)
            #expect(!harness.pipeline.isListening)
            #expect(harness.factory.engines.isEmpty)
            #expect(harness.events.events.contains(.failed(CoordinatorAudioPipeline.failClosedMessage)))
        }

        var tunnelSettings = studioSettings()
        tunnelSettings.tunnelRemotePort = 22
        let harness = makePipeline(modelStatus: { _ in .notInstalled })
        try await harness.pipeline.startListening(settings: tunnelSettings)
        #expect(!harness.pipeline.isListening)
        #expect(harness.factory.engines.isEmpty)
        #expect(harness.events.events.contains(.failed(CoordinatorAudioPipeline.failClosedMessage)))
    }

    @Test func interruptionWithoutShouldResumeDoesNotResumeMicrophone() async throws {
        let harness = makePipeline()
        try await harness.pipeline.startListening(settings: studioSettings())
        let engine = try #require(harness.factory.engines.first)
        #expect(engine.tapInstalled)

        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: UInt(AVAudioSession.InterruptionType.began.rawValue)])
        #expect(await waitUntil { !engine.tapInstalled })
        #expect(harness.events.events.contains(.failed("Audio was interrupted.")))

        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: UInt(AVAudioSession.InterruptionType.ended.rawValue)])
        #expect(await waitUntil { !harness.pipeline.isListening })
        #expect(harness.factory.engines.count == 1)
        #expect(engine.shutdownCalls == 1)
        #expect(!harness.session.isSessionActive)
        #expect(!harness.events.events.contains(.routeOrInterruptionRecovered))
    }

    @Test func interruptionReactivationFailureFailsClosed() async throws {
        let harness = makePipeline()
        try await harness.pipeline.startListening(settings: studioSettings())
        let engine = try #require(harness.factory.engines.first)

        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: UInt(AVAudioSession.InterruptionType.began.rawValue)])
        #expect(await waitUntil { !engine.tapInstalled })

        harness.backend.failNextApply = true
        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: UInt(AVAudioSession.InterruptionType.ended.rawValue),
                AVAudioSessionInterruptionOptionKey: UInt(AVAudioSession.InterruptionOptions.shouldResume.rawValue),
            ])
        #expect(await waitUntil { !harness.pipeline.isListening })
        #expect(harness.factory.engines.count == 1)
        #expect(engine.shutdownCalls == 1)
        #expect(!harness.session.isSessionActive)
        #expect(harness.events.events.contains(.failed("Audio could not resume after interruption.")))
    }

    @Test func configurationChangeFromAnotherEngineIsIgnored() async throws {
        let harness = makePipeline()
        try await harness.pipeline.startListening(settings: studioSettings())
        let engine = try #require(harness.factory.engines.first)

        NotificationCenter.default.post(
            name: .AVAudioEngineConfigurationChange, object: NSObject())
        await settle()
        #expect(harness.factory.engines.count == 1)
        #expect(engine.tapInstalled)
        #expect(!harness.events.events.contains(.routeOrInterruptionRecovered))

        NotificationCenter.default.post(
            name: .AVAudioEngineConfigurationChange, object: engine.notificationObject)
        #expect(await waitUntil { harness.factory.engines.count == 2 })
        #expect(harness.factory.engines[1].tapInstalled)
    }

    @Test func remotePauseAndToggleCancelSpeechAndClearNowPlaying() async throws {
        for command in [CoordinatorRemoteCommand.pause, .togglePlayPause] {
            let harness = makePipeline(autoComplete: false)
            await harness.pipeline.enqueueSpeechSentence(
                "hello", wavData: wav(sampleRate: 16_000, channels: 1, frames: 160))
            let engine = try #require(harness.factory.engines.first)
            #expect(await waitUntil { engine.scheduledBuffers.count == 1 && harness.pipeline.isSpeaking })
            #expect(harness.remoteBackend.registeredCommands == Set([.togglePlayPause, .play, .pause]))
            let handler = try #require(harness.remoteBackend.handlers[command])
            handler(command)
            #expect(!harness.pipeline.isSpeaking)
            #expect(engine.stopPlaybackCalls >= 1)
            #expect(harness.remoteBackend.registeredCommands.isEmpty)
            #expect(harness.remoteBackend.nowPlayingInfo == nil)
            #expect(harness.events.events.contains(.speechPlaybackFinished))
            #expect(await waitUntil { !harness.session.isSessionActive })
        }
    }

    @Test func startListeningTapFailureKeepsPlaybackLeaseActive() async throws {
        let harness = makePipeline(autoComplete: false)
        await harness.pipeline.enqueueSpeechSentence(
            "hello", wavData: wav(sampleRate: 16_000, channels: 1, frames: 160))
        let engine = try #require(harness.factory.engines.first)
        #expect(await waitUntil { engine.scheduledBuffers.count == 1 && harness.pipeline.isSpeaking })
        #expect(harness.session.isSessionActive)

        engine.startTapError = VoiceRecorderError.microphoneUnavailable
        await #expect(throws: VoiceRecorderError.self) {
            try await harness.pipeline.startListening(settings: studioSettings())
        }
        #expect(harness.pipeline.isSpeaking)
        #expect(harness.session.isSessionActive)
        #expect(harness.session.activeOwners.contains(.coordinatorVoice))
        #expect(harness.session.activeCaptureOwner == nil)
    }

    @Test func startListeningAcquireFailureReacquiresPlaybackLease() async throws {
        let harness = makePipeline(autoComplete: false)
        await harness.pipeline.enqueueSpeechSentence(
            "hello", wavData: wav(sampleRate: 16_000, channels: 1, frames: 160))
        let engine = try #require(harness.factory.engines.first)
        #expect(await waitUntil { engine.scheduledBuffers.count == 1 && harness.pipeline.isSpeaking })
        #expect(harness.session.isSessionActive)

        harness.backend.failNextApply = true
        await #expect(throws: VoiceRecorderError.self) {
            try await harness.pipeline.startListening(settings: studioSettings())
        }
        #expect(harness.pipeline.isSpeaking)
        #expect(harness.session.isSessionActive)
        #expect(harness.session.activeOwners.contains(.coordinatorVoice))
        #expect(harness.session.activeCaptureOwner == nil)
    }

    @Test func onDeviceStopListeningDoesNotDoubleFinishRecognizer() async throws {
        let transcriber = FakeTranscriber()
        transcriber.holdFinish = true
        let harness = makePipeline(
            autoComplete: false,
            modelStatus: { _ in .installed },
            makeTranscriber: { transcriber })
        try await harness.pipeline.startListening(
            settings: settings(sttMode: .onDevicePreferred, vadSilenceSeconds: 0.2))
        let engine = try #require(harness.factory.engines.first)
        let silence = pcm(samples: 1_600, value: 0)
        let speech = pcm(samples: 1_600, value: 12_000)
        engine.emit(silence, level: 0)
        engine.emit(speech, level: 0.8)
        #expect(await waitUntil { transcriber.started })
        engine.emit(silence, level: 0)
        engine.emit(silence, level: 0)
        #expect(await waitUntil { transcriber.finishCallCount == 1 })

        await harness.pipeline.stopListening()
        #expect(transcriber.finishCallCount == 1)
        #expect(!harness.pipeline.isListening)

        transcriber.releaseFinish()
        #expect(await waitUntil {
            harness.events.events.contains {
                if case .utteranceFinished = $0 { return true }
                return false
            }
        })
        await settle()
        let finishedCount = harness.events.events.filter {
            if case .utteranceFinished = $0 { return true }
            return false
        }.count
        #expect(finishedCount == 1)
        #expect(!harness.events.events.contains {
            if case .failed = $0 { return true }
            return false
        })
    }

    @Test func speechSynthesisFailureEmitsFailureEvent() async throws {
        let synthesizer = FakeSynthesizer()
        synthesizer.error = VoiceRecorderError.recordingFailed
        let harness = makePipeline(synthesizer: synthesizer)
        await harness.pipeline.enqueueSpeechSentence("hello", wavData: nil)
        await harness.pipeline.finishSpeechQueue()
        #expect(await waitUntil {
            harness.events.events.contains(.failed(CoordinatorSpeechQueue.synthesisFailureMessage))
        })
    }

    @Test func speechScheduleFailureEmitsFailureEvent() async throws {
        let harness = makePipeline(configureEngine: { engine in
            engine.scheduleError = CoordinatorAudioEngineError.bufferFormatMismatch
        })
        await harness.pipeline.enqueueSpeechSentence(
            "hello", wavData: wav(sampleRate: 16_000, channels: 1, frames: 160))
        await harness.pipeline.finishSpeechQueue()
        #expect(await waitUntil {
            harness.events.events.contains(.failed(CoordinatorSpeechQueue.playbackFailureMessage))
        })
    }

    @Test func pipelineEchoGateIgnoresInputUntilPostTTSTailExpires() async throws {
        let clock = ClockBox(now: 100)
        let harness = makePipeline(clock: { clock.now })
        try await harness.pipeline.startListening(
            settings: studioSettings(vadSilenceSeconds: 0.2))
        let engine = try #require(harness.factory.engines.first)
        await harness.pipeline.enqueueSpeechSentence(
            "confirm", wavData: wav(sampleRate: 16_000, channels: 1, frames: 160))
        await harness.pipeline.finishSpeechQueue()
        #expect(await waitUntil {
            harness.events.events.contains(.speechPlaybackFinished) && !harness.pipeline.isSpeaking
        })
        harness.events.events.removeAll()

        let speech = pcm(samples: 1_600, value: 12_000)
        let silence = pcm(samples: 1_600, value: 0)
        clock.now = 100.1
        engine.emit(speech)
        engine.emit(silence)
        engine.emit(silence)
        await settle()
        #expect(
            !harness.events.events.contains {
                if case .utteranceFinished = $0 { return true }
                return false
            },
            "speech and silence inside the post-TTS echo tail must be gated")

        clock.now = 100.35
        engine.emit(speech)
        engine.emit(silence)
        engine.emit(silence)
        #expect(await waitUntil {
            harness.events.events.contains {
                if case .utteranceFinished = $0 { return true }
                return false
            }
        })
        let utteranceCount = harness.events.events.filter {
            if case .utteranceFinished = $0 { return true }
            return false
        }.count
        #expect(utteranceCount == 1)
    }

    @Test func stopListeningDuringModelLookupDoesNotInstallTap() async throws {
        let gate = HeldModelStatus()
        let harness = makePipeline(
            modelStatus: { await gate.status($0) },
            makeTranscriber: { FakeTranscriber() })
        let task = Task {
            try await harness.pipeline.startListening(settings: settings(sttMode: .onDevicePreferred))
        }
        #expect(await waitUntil { gate.started })
        await harness.pipeline.stopListening()
        gate.resume(.installed)
        try await task.value
        #expect(!harness.pipeline.isListening)
        #expect(harness.factory.engines.isEmpty)
        #expect(!harness.session.isSessionActive)
    }

    @Test func composerCapturePreemptsCoordinatorListening() async throws {
        let harness = makePipeline()
        try await harness.pipeline.startListening(settings: studioSettings())
        let engine = try #require(harness.factory.engines.first)
        #expect(engine.tapInstalled)
        #expect(harness.session.activeCaptureOwner == .coordinatorVoice)

        try harness.session.acquire(
            owner: .composerVoiceInput,
            configuration: AppAudioLeaseConfiguration(options: [.defaultToSpeaker], wantsExclusiveCapture: true))
        #expect(!harness.pipeline.isListening)
        #expect(!engine.tapInstalled)
        #expect(harness.session.activeCaptureOwner == .composerVoiceInput)
        #expect(harness.session.activeOwners == Set([.composerVoiceInput]))
        #expect(harness.events.events.contains(.failed(VoiceRecorderError.microphoneUnavailable.message)))
    }

    @Test func cancelledFinishRecognizerDoesNotEmitLateUtterance() async throws {
        let transcriber = FakeTranscriber()
        transcriber.holdFinish = true
        let harness = makePipeline(
            autoComplete: false,
            modelStatus: { _ in .installed },
            makeTranscriber: { transcriber })
        try await harness.pipeline.startListening(
            settings: settings(sttMode: .onDevicePreferred, vadSilenceSeconds: 0.2))
        let engine = try #require(harness.factory.engines.first)
        let silence = pcm(samples: 1_600, value: 0)
        let speech = pcm(samples: 1_600, value: 12_000)
        engine.emit(silence)
        engine.emit(speech)
        #expect(await waitUntil { transcriber.started })
        engine.emit(silence)
        engine.emit(silence)
        #expect(await waitUntil { transcriber.finishCallCount == 1 })

        await harness.pipeline.cancelAllAudio()
        transcriber.releaseFinish()
        #expect(await waitUntil { transcriber.finishReturned })
        await settle()
        #expect(
            !harness.events.events.contains {
                if case .utteranceFinished = $0 { return true }
                return false
            },
            "a cancelled recognizer finish must not emit into the next turn")
    }

    @Test func inFlightEarconKeepsLeaseUntilPlaybackCompletes() async throws {
        let harness = makePipeline(autoComplete: false)
        harness.pipeline.playEarcon(.listeningStart)
        harness.pipeline.playEarcon(.confirmPrompt)
        let engine = try #require(harness.factory.engines.first)
        #expect(engine.scheduledBuffers.count == 2)
        #expect(harness.session.isSessionActive)
        #expect(harness.session.activeOwners.contains(.coordinatorVoice))

        engine.completeFirstPending()
        await settle()
        #expect(harness.session.isSessionActive)
        #expect(harness.session.activeOwners.contains(.coordinatorVoice))

        engine.completePending()
        #expect(await waitUntil { !harness.session.isSessionActive })
    }

    @Test func startListeningDoesNotDropInFlightEarconLease() async throws {
        let harness = makePipeline(autoComplete: false)
        harness.pipeline.playEarcon(.listeningStart)
        let engine = try #require(harness.factory.engines.first)
        #expect(harness.session.isSessionActive)

        try await harness.pipeline.startListening(settings: studioSettings())
        #expect(engine.tapInstalled)
        #expect(harness.session.isSessionActive)
        #expect(harness.session.activeOwners.contains(.coordinatorVoice))
        #expect(harness.session.activeCaptureOwner == .coordinatorVoice)
        #expect(!harness.backend.activeCalls.contains { !$0.active })

        engine.completePending()
        await settle()
        #expect(harness.session.isSessionActive)
        #expect(harness.pipeline.isListening)

        await harness.pipeline.stopListening()
        #expect(await waitUntil { !harness.session.isSessionActive })
    }

    @Test func speechPlaybackMutesMicrophoneUntilPlaybackEnds() async throws {
        let harness = makePipeline(autoComplete: false)
        try await harness.pipeline.startListening(
            settings: studioSettings(vadSilenceSeconds: 0.2))
        let engine = try #require(harness.factory.engines.first)
        await harness.pipeline.enqueueSpeechSentence(
            "confirm", wavData: wav(sampleRate: 16_000, channels: 1, frames: 160))
        #expect(await waitUntil { engine.scheduledBuffers.count == 1 && harness.pipeline.isSpeaking })

        engine.emit(pcm(samples: 1_600, value: 12_000))
        engine.emit(pcm(samples: 1_600, value: 0))
        engine.emit(pcm(samples: 1_600, value: 0))
        await settle()
        #expect(
            !harness.events.events.contains {
                if case .utteranceFinished = $0 { return true }
                return false
            },
            "audio captured while speech is playing must not become a user utterance")
        #expect(harness.pipeline.isListening)
        await harness.pipeline.cancelAllAudio()
    }

    @Test func staleEarconCompletionDoesNotDropNewEarconLease() async throws {
        let harness = makePipeline(autoComplete: false)
        harness.pipeline.playEarcon(.proactiveChime)
        let engine = try #require(harness.factory.engines.first)
        #expect(engine.scheduledBuffers.count == 1)
        #expect(harness.session.isSessionActive)

        await harness.pipeline.cancelAllAudio()
        harness.pipeline.playEarcon(.listeningStart)
        #expect(engine.scheduledBuffers.count == 2)
        #expect(harness.session.isSessionActive)
        await settle()
        #expect(harness.session.isSessionActive)
        #expect(harness.session.activeOwners.contains(.coordinatorVoice))

        engine.completePending()
        #expect(await waitUntil { !harness.session.isSessionActive })
    }

    @Test func vadVoiceBargeInTriggersDuringSpeakingWhenEnabled() {
        var vad = CoordinatorVAD(configuration: .init(
            silenceDuration: 0.2,
            preSpeechDuration: 0.3,
            echoTailDuration: 0.3,
            speechThreshold: 0.02,
            allowsVoiceBargeIn: true,
            bargeInSpeechThreshold: 0.045,
            bargeInMinDuration: 0.16,
            bargeInOnsetGuard: 0.22))
        vad.beginListening()
        vad.beginSpeaking(at: 10.0)

        let loudChunk = pcm(samples: 1_600, value: 6_000)
        // Inside onset guard (t = 10.1): stays gated so initial speaker click does not trigger.
        let duringGuard = vad.process(pcm: loudChunk, at: 10.1)
        #expect(duringGuard.isGated)
        #expect(!duringGuard.bargeInTriggered)

        // First loud frame after guard (0.1s < 0.16s): accumulates without triggering yet.
        let firstLoud = vad.process(pcm: loudChunk, at: 10.30)
        #expect(!firstLoud.bargeInTriggered)

        // Second sustained loud frame (0.2s >= 0.16s): triggers immediate voice barge-in with pre-speech PCM.
        let secondLoud = vad.process(pcm: loudChunk, at: 10.40)
        #expect(secondLoud.bargeInTriggered)
        #expect(secondLoud.speechStarted)
        #expect(!secondLoud.isGated)
        #expect((secondLoud.utterancePCM?.isEmpty ?? true) == false)
    }

    @Test func vadExtendsSilenceWhenPartialTranscriptLooksLikeFragment() {
        #expect(CoordinatorVAD.extraSilenceForFragment("", baseSilence: 0.65) == 0)
        #expect(CoordinatorVAD.extraSilenceForFragment("What is the status?", baseSilence: 0.65) == 0)
        #expect(CoordinatorVAD.extraSilenceForFragment("Show me the agents", baseSilence: 0.65) == 0)
        #expect(CoordinatorVAD.extraSilenceForFragment("Wait, and", baseSilence: 0.65) > 0.5)
        #expect(CoordinatorVAD.extraSilenceForFragment("Can you check the", baseSilence: 0.65) > 0.5)
        #expect(CoordinatorVAD.extraSilenceForFragment("Hold on,", baseSilence: 0.65) > 0.5)
        #expect(CoordinatorVAD.extraSilenceForFragment("I want to um", baseSilence: 0.65) > 0.5)

        var vad = CoordinatorVAD(configuration: .init(
            silenceDuration: 0.2,
            preSpeechDuration: 0.1,
            speechThreshold: 0.02))
        vad.beginListening()
        let speech = pcm(samples: 1_600, value: 6_000)
        let quiet = pcm(samples: 1_600, value: 0)
        _ = vad.process(pcm: speech, at: 0.1)

        // 0.3s of silence exceeds base 0.2s, but stays open when fragment extension is active.
        let extra = CoordinatorVAD.extraSilenceForFragment("Can you check the", baseSilence: 0.2)
        #expect(!vad.process(pcm: quiet, at: 0.2, trailingSilenceExtension: extra).speechEnded)
        #expect(!vad.process(pcm: quiet, at: 0.3, trailingSilenceExtension: extra).speechEnded)
        #expect(!vad.process(pcm: quiet, at: 0.4, trailingSilenceExtension: extra).speechEnded)
        // Once the extension clears (user finished sentence) or enough silence passes, it ends cleanly.
        #expect(vad.process(pcm: quiet, at: 0.5, trailingSilenceExtension: 0).speechEnded)
    }

    @Test func vadClassifiesBackchannelsRespectingEndpointingContext() {
        let pureContinuers = ["mm-hmm", "mhm", "uh-huh", "yeah", "yep", "okay", "ok", "got it", "right", "sure", "hmm", "hm", "Yeah."]
        for phrase in pureContinuers {
            #expect(
                CoordinatorVAD.classifyBargeInTranscript(phrase, context: .normal) == .pureBackchannel,
                "expected '\(phrase)' to be ignored as pure backchannel in .normal")
            #expect(
                CoordinatorVAD.classifyBargeInTranscript(phrase, context: .confirmSimple) == .overrideOrSpeech,
                "expected '\(phrase)' to be treated as speech in .confirmSimple")
            #expect(
                CoordinatorVAD.classifyBargeInTranscript(phrase, context: .confirmWithCode) == .overrideOrSpeech,
                "expected '\(phrase)' to be treated as speech in .confirmWithCode")
        }

        let overrides = ["wait", "stop", "no", "hold on", "cancel", "skip", "nevermind", "never mind", "yeah wait a second", "show me logs"]
        for phrase in overrides {
            #expect(
                CoordinatorVAD.classifyBargeInTranscript(phrase, context: .normal) == .overrideOrSpeech,
                "expected '\(phrase)' to trigger barge-in override in .normal")
        }
    }

    @Test func vadContextAwareFastCloseEndpointing() {
        let base = 0.65
        let expectedFastClose = 0.35 - base

        // .normal fast-closes only unambiguous standalone commands, not yes/no.
        #expect(CoordinatorVAD.silenceAdjustment(for: "skip", baseSilence: base, context: .normal) == expectedFastClose)
        #expect(CoordinatorVAD.silenceAdjustment(for: "next card", baseSilence: base, context: .normal) == expectedFastClose)
        #expect(CoordinatorVAD.silenceAdjustment(for: "stop.", baseSilence: base, context: .normal) == expectedFastClose)
        #expect(CoordinatorVAD.silenceAdjustment(for: "yes", baseSilence: base, context: .normal) == 0)
        #expect(CoordinatorVAD.silenceAdjustment(for: "no", baseSilence: base, context: .normal) == 0)
        #expect(CoordinatorVAD.silenceAdjustment(for: "approve 42", baseSilence: base, context: .normal) == 0)

        // .confirmSimple also fast-closes affirmative/negative/choice responses.
        #expect(CoordinatorVAD.silenceAdjustment(for: "yes", baseSilence: base, context: .confirmSimple) == expectedFastClose)
        #expect(CoordinatorVAD.silenceAdjustment(for: "yeah", baseSilence: base, context: .confirmSimple) == expectedFastClose)
        #expect(CoordinatorVAD.silenceAdjustment(for: "no", baseSilence: base, context: .confirmSimple) == expectedFastClose)
        #expect(CoordinatorVAD.silenceAdjustment(for: "go ahead", baseSilence: base, context: .confirmSimple) == expectedFastClose)
        #expect(CoordinatorVAD.silenceAdjustment(for: "one", baseSilence: base, context: .confirmSimple) == expectedFastClose)

        // .confirmWithCode never fast-closes bare verbs, only cancel/stop/no or <verb> <2-digit code>.
        #expect(CoordinatorVAD.silenceAdjustment(for: "approve", baseSilence: base, context: .confirmWithCode) == 0)
        #expect(CoordinatorVAD.silenceAdjustment(for: "confirm", baseSilence: base, context: .confirmWithCode) == 0)
        #expect(CoordinatorVAD.silenceAdjustment(for: "deny", baseSilence: base, context: .confirmWithCode) == 0)
        #expect(CoordinatorVAD.silenceAdjustment(for: "approve 42", baseSilence: base, context: .confirmWithCode) == expectedFastClose)
        #expect(CoordinatorVAD.silenceAdjustment(for: "confirm 07", baseSilence: base, context: .confirmWithCode) == expectedFastClose)
        #expect(CoordinatorVAD.silenceAdjustment(for: "no", baseSilence: base, context: .confirmWithCode) == expectedFastClose)
        #expect(CoordinatorVAD.silenceAdjustment(for: "stop", baseSilence: base, context: .confirmWithCode) == expectedFastClose)
        #expect(CoordinatorVAD.silenceAdjustment(for: "cancel", baseSilence: base, context: .confirmWithCode) == expectedFastClose)

        // When user already configured <= 0.35s, fast-close adjustment is 0.
        #expect(CoordinatorVAD.silenceAdjustment(for: "skip", baseSilence: 0.25, context: .normal) == 0)

        // Negative adjustment shortens VAD trailing silence down to 0.20s floor.
        var vad = CoordinatorVAD(configuration: .init(
            silenceDuration: 0.65,
            preSpeechDuration: 0.1,
            speechThreshold: 0.02))
        vad.beginListening()
        let speech = pcm(samples: 1_600, value: 6_000)
        let quiet = pcm(samples: 1_600, value: 0)
        _ = vad.process(pcm: speech, at: 0.1)
        let adj = CoordinatorVAD.silenceAdjustment(for: "skip", baseSilence: 0.65, context: .normal)
        #expect(!vad.process(pcm: quiet, at: 0.2, trailingSilenceExtension: adj).speechEnded)
        #expect(!vad.process(pcm: quiet, at: 0.3, trailingSilenceExtension: adj).speechEnded)
        #expect(!vad.process(pcm: quiet, at: 0.4, trailingSilenceExtension: adj).speechEnded)
        #expect(vad.process(pcm: quiet, at: 0.5, trailingSilenceExtension: adj).speechEnded)
    }

    @Test func pipelineDucksOnCandidateBargeInAndRestoresOnBackchannelDiscard() async throws {
        let clock = ClockBox(now: 100)
        let transcriber = FakeTranscriber()
        transcriber.finishText = "mm-hmm"
        let harness = makePipeline(
            autoComplete: false,
            modelStatus: { _ in .installed },
            makeTranscriber: { transcriber },
            clock: { clock.now })
        harness.pipeline.setVoiceBargeInEnabled(true)
        harness.pipeline.setEndpointingContext(.normal)

        try await harness.pipeline.startListening(
            settings: settings(sttMode: .onDevicePreferred, vadSilenceSeconds: 0.2))
        let engine = try #require(harness.factory.engines.first)
        await harness.pipeline.enqueueSpeechSentence(
            "Working on your request now.", wavData: wav(sampleRate: 16_000, channels: 1, frames: 160))
        #expect(await waitUntil { engine.scheduledBuffers.count == 1 && harness.pipeline.isSpeaking })

        let loud = pcm(samples: 1_600, value: 12_000)
        let quiet = pcm(samples: 1_600, value: 0)
        clock.now = 100.3
        engine.emit(loud)
        clock.now = 100.4
        engine.emit(loud)
        #expect(await waitUntil { transcriber.started })
        #expect(engine.volumeHistory.contains(where: { $0 < 1.0 }), "candidate barge-in must duck playback")

        var heard = VoiceHeard()
        heard.revising = "mm-hmm"
        transcriber.emit(heard)
        await settle()
        #expect(harness.pipeline.isSpeaking, "pure backchannel must not cancel speech")
        #expect(
            !harness.events.events.contains {
                if case .transcriptUpdated = $0 { return true }
                return false
            },
            "backchannel must not flash in liveCaption while verifying barge-in")

        clock.now = 100.5
        engine.emit(quiet)
        clock.now = 100.6
        engine.emit(quiet)
        #expect(await waitUntil { transcriber.finished && engine.currentVolume == 1.0 })
        await settle()
        #expect(harness.pipeline.isSpeaking)
        #expect(!harness.events.events.contains(.voiceBargeInStarted))
        #expect(
            !harness.events.events.contains {
                if case .utteranceFinished = $0 { return true }
                return false
            })
        await harness.pipeline.cancelAllAudio()
    }

    @Test func pipelineDucksAndConfirmsBargeInOnBackchannelDuringConfirmation() async throws {
        let clock = ClockBox(now: 100)
        let transcriber = FakeTranscriber()
        transcriber.finishText = "yeah"
        let harness = makePipeline(
            autoComplete: false,
            modelStatus: { _ in .installed },
            makeTranscriber: { transcriber },
            clock: { clock.now })
        harness.pipeline.setVoiceBargeInEnabled(true)
        harness.pipeline.setEndpointingContext(.confirmSimple)

        try await harness.pipeline.startListening(
            settings: settings(sttMode: .onDevicePreferred, vadSilenceSeconds: 0.2))
        let engine = try #require(harness.factory.engines.first)
        await harness.pipeline.enqueueSpeechSentence(
            "Should I send it?", wavData: wav(sampleRate: 16_000, channels: 1, frames: 160))
        #expect(await waitUntil { engine.scheduledBuffers.count == 1 && harness.pipeline.isSpeaking })

        let loud = pcm(samples: 1_600, value: 12_000)
        clock.now = 100.3
        engine.emit(loud)
        clock.now = 100.4
        engine.emit(loud)
        #expect(await waitUntil { transcriber.started })
        #expect(engine.volumeHistory.contains(where: { $0 < 1.0 }))

        var heard = VoiceHeard()
        heard.revising = "yeah"
        transcriber.emit(heard)
        #expect(await waitUntil { !harness.pipeline.isSpeaking })
        #expect(engine.currentVolume == 1.0, "volume must restore after confirmed barge-in")
        #expect(harness.events.events.contains(.voiceBargeInStarted))
        await harness.pipeline.cancelAllAudio()
    }

    @Test func vadNeuralProbabilityIgnoresLoudRoadNoise() {
        var vad = CoordinatorVAD(configuration: .init(
            silenceDuration: 0.2,
            preSpeechDuration: 0.1,
            speechThreshold: 0.02,
            allowsVoiceBargeIn: true,
            bargeInSpeechThreshold: 0.022,
            bargeInMinDuration: 0.10,
            bargeInOnsetGuard: 0.12))
        vad.beginListening()

        // Loud road noise: RMS > 0.05 (10_000 / 32_768 ≈ 0.305)
        let roadNoise = pcm(samples: 1_600, value: 10_000)
        let listeningOutput = vad.process(pcm: roadNoise, at: 0.1, speechProbability: 0.15)
        #expect(!listeningOutput.speechStarted)
        #expect(vad.phase == .listening)
        #expect(listeningOutput.level > 0, "UI metering must still reflect RMS level")

        // Barge-in also ignores loud road noise when neural probability is low.
        vad.beginSpeaking(at: 1.0)
        let bargeInAttempt = vad.process(pcm: roadNoise, at: 1.3, speechProbability: 0.15)
        #expect(bargeInAttempt.isGated)
        #expect(!bargeInAttempt.bargeInTriggered)
        #expect(!bargeInAttempt.speechStarted)
        #expect(vad.phase == .listening)
    }

    @Test func vadNeuralProbabilityHysteresisAndBargeInAtModerateRMS() {
        var vad = CoordinatorVAD(configuration: .init(
            silenceDuration: 0.2,
            preSpeechDuration: 0.1,
            speechThreshold: 0.02,
            allowsVoiceBargeIn: true,
            bargeInSpeechThreshold: 0.022,
            bargeInMinDuration: 0.10,
            bargeInOnsetGuard: 0.12))
        vad.beginListening()

        // Moderate RMS (~0.009), below default RMS speech threshold of 0.02.
        let moderateSpeech = pcm(samples: 1_600, value: 300)

        // Just below onset threshold (0.50) does not trigger speech.
        #expect(!vad.process(pcm: moderateSpeech, at: 0.1, speechProbability: 0.49).speechStarted)
        #expect(vad.phase == .listening)

        // High probability (0.80) triggers onset even at moderate RMS.
        let onset = vad.process(pcm: moderateSpeech, at: 0.2, speechProbability: 0.80)
        #expect(onset.speechStarted)
        #expect(vad.phase == .speech)
        #expect(onset.level > 0)

        // Stays in .speech down to 0.35 (does not accumulate trailing silence).
        #expect(!vad.process(pcm: moderateSpeech, at: 0.3, speechProbability: 0.35).speechEnded)
        #expect(!vad.process(pcm: moderateSpeech, at: 0.4, speechProbability: 0.35).speechEnded)
        #expect(!vad.process(pcm: moderateSpeech, at: 0.5, speechProbability: 0.35).speechEnded)
        #expect(vad.phase == .speech)

        // Drops below 0.35 -> accumulates trailing silence and ends after 0.2s.
        #expect(!vad.process(pcm: moderateSpeech, at: 0.6, speechProbability: 0.34).speechEnded)
        #expect(vad.process(pcm: moderateSpeech, at: 0.7, speechProbability: 0.34).speechEnded)
        #expect(vad.phase == .listening)

        // Barge-in requires >= 0.65 and sustained onset frames when gated.
        vad.beginSpeaking(at: 1.0)
        #expect(!vad.process(pcm: moderateSpeech, at: 1.3, speechProbability: 0.64).bargeInTriggered)
        #expect(vad.isInputGated(at: 1.3))
        let firstBargeInFrame = vad.process(pcm: moderateSpeech, at: 1.4, speechProbability: 0.80)
        #expect(!firstBargeInFrame.bargeInTriggered, "single brief frame must not trigger barge-in")
        let bargeIn = vad.process(pcm: moderateSpeech, at: 1.5, speechProbability: 0.80)
        #expect(bargeIn.bargeInTriggered)
        #expect(bargeIn.speechStarted)
        #expect(!bargeIn.isGated)
        #expect(vad.phase == .speech)
    }

    @Test func vadNilSpeechProbabilityFallsBackToRMS() {
        var vad = CoordinatorVAD(configuration: .init(
            silenceDuration: 0.2,
            preSpeechDuration: 0.1,
            speechThreshold: 0.02))
        vad.beginListening()

        let quiet = pcm(samples: 1_600, value: 300) // RMS ≈ 0.009 < 0.02
        let loud = pcm(samples: 1_600, value: 6_000) // RMS ≈ 0.183 >= 0.02

        #expect(!vad.process(pcm: quiet, at: 0.1, speechProbability: nil).speechStarted)
        #expect(vad.phase == .listening)

        let onset = vad.process(pcm: loud, at: 0.2, speechProbability: nil)
        #expect(onset.speechStarted)
        #expect(vad.phase == .speech)
    }

    @Test func vadNoiseFloorNeverTrainsUpwardDuringActiveSpeechAndUsesContinuationHysteresis() {
        var vad = CoordinatorVAD(configuration: .init(
            silenceDuration: 0.5,
            preSpeechDuration: 0.1,
            speechThreshold: 0.02))
        vad.beginListening()

        let moderateSpeech = pcm(samples: 1_600, value: 1_000)
        let softSyllable = pcm(samples: 1_600, value: 600)
        let silence = pcm(samples: 1_600, value: 0)
        let softBandRMS = CoordinatorVAD.speechBandRMS(of: softSyllable, sampleRate: VoicePCM.sampleRate)
        #expect(softBandRMS < 0.02 && softBandRMS >= 0.013)

        let onset = vad.process(pcm: moderateSpeech, at: 0.1)
        #expect(onset.speechStarted)
        #expect(vad.phase == .speech)

        for step in 2...50 {
            let output = vad.process(pcm: moderateSpeech, at: Double(step) * 0.1)
            #expect(!output.speechEnded, "noise floor must never train upward and cut off active speech")
            #expect(vad.phase == .speech)
            #expect(vad.noiseFloorRMS == 0)
        }

        for step in 51...58 {
            let output = vad.process(pcm: softSyllable, at: Double(step) * 0.1)
            #expect(!output.speechEnded)
            #expect(vad.phase == .speech)
            #expect(vad.trailingSilence == 0)
        }

        var ended = false
        for step in 59...65 {
            if vad.process(pcm: silence, at: Double(step) * 0.1).speechEnded {
                ended = true
                break
            }
        }
        #expect(ended)
    }

    @Test func vadBargeInRejectsLowFrequencyRoadRumbleAndRequiresNeuralScoreWhenSileroActive() {
        var vad = CoordinatorVAD(configuration: .init(
            silenceDuration: 0.5,
            preSpeechDuration: 0.2,
            echoTailDuration: 0.3,
            speechThreshold: 0.02,
            allowsVoiceBargeIn: true))
        vad.beginListening()
        vad.beginSpeaking(at: 10.0)

        let roadRumble = sinePCM(samples: 1_600, frequency: 80, amplitude: 0.12)
        for step in 0..<6 {
            let out = vad.process(pcm: roadRumble, at: 10.3 + Double(step) * 0.1)
            #expect(!out.bargeInTriggered)
            #expect(out.isGated)
        }

        let speechTone = sinePCM(samples: 1_600, frequency: 800, amplitude: 0.10)
        let singleSpike = vad.process(pcm: speechTone, at: 11.0)
        #expect(!singleSpike.bargeInTriggered)
        let sustained = vad.process(pcm: speechTone, at: 11.1)
        #expect(sustained.bargeInTriggered)
        #expect(vad.phase == .speech)

        vad.beginSpeaking(at: 20.0)
        for step in 0..<5 {
            let out = vad.process(
                pcm: speechTone,
                at: 20.3 + Double(step) * 0.1,
                speechProbability: nil,
                isNeuralVADActive: true)
            #expect(!out.bargeInTriggered)
            #expect(out.isGated)
        }
        let neural1 = vad.process(
            pcm: speechTone,
            at: 21.0,
            speechProbability: 0.82,
            speechProbabilitySequence: 1,
            isNeuralVADActive: true)
        #expect(!neural1.bargeInTriggered)
        let neural2 = vad.process(
            pcm: speechTone,
            at: 21.1,
            speechProbability: 0.85,
            speechProbabilitySequence: 2,
            isNeuralVADActive: true)
        #expect(neural2.bargeInTriggered)
    }

    @Test func vadStaleRepeatedNeuralLowScoreDoesNotCutOffActiveSpeech() {
        var vad = CoordinatorVAD(configuration: .init(
            silenceDuration: 0.2,
            preSpeechDuration: 0.1,
            speechThreshold: 0.02))
        vad.beginListening()

        let speechTone = sinePCM(samples: 1_600, frequency: 800, amplitude: 0.08)
        let onset = vad.process(
            pcm: speechTone,
            at: 0.1,
            speechProbability: 0.85,
            speechProbabilitySequence: 1,
            isNeuralVADActive: true)
        #expect(onset.speechStarted)

        let breath = vad.process(
            pcm: speechTone,
            at: 0.2,
            speechProbability: 0.15,
            speechProbabilitySequence: 2,
            isNeuralVADActive: true)
        #expect(!breath.speechEnded)

        let resumed1 = vad.process(
            pcm: speechTone,
            at: 0.3,
            speechProbability: 0.15,
            speechProbabilitySequence: 2,
            isNeuralVADActive: true)
        let resumed2 = vad.process(
            pcm: speechTone,
            at: 0.4,
            speechProbability: 0.15,
            speechProbabilitySequence: 2,
            isNeuralVADActive: true)
        #expect(!resumed1.speechEnded)
        #expect(!resumed2.speechEnded)
        #expect(vad.phase == .speech)
        #expect(vad.trailingSilence == 0)

        #expect(CoordinatorNeuralVAD.isReadingFresh(samplesSinceUpdate: CoordinatorNeuralVAD.chunkSize, age: 0.25))
        #expect(!CoordinatorNeuralVAD.isReadingFresh(samplesSinceUpdate: CoordinatorNeuralVAD.maxStaleSamples + 1, age: 0.25))
        #expect(!CoordinatorNeuralVAD.isReadingFresh(samplesSinceUpdate: 0, age: CoordinatorNeuralVAD.maxStaleAge + 0.01))
    }

    @Test func pipelineGraceWindowScalesForLongSilenceAndRevisingTextAndSpeechEndDoesNotGateActiveBargeIn() async throws {
        #expect(CoordinatorAudioPipeline.finishGraceMilliseconds(baseSilence: 0.65, useFastClose: true, hasRevisingText: false) == 250)
        #expect(CoordinatorAudioPipeline.finishGraceMilliseconds(baseSilence: 0.65, useFastClose: false, hasRevisingText: false) == 1_000)
        #expect(CoordinatorAudioPipeline.finishGraceMilliseconds(baseSilence: 0.65, useFastClose: false, hasRevisingText: true) == 1_500)
        #expect(CoordinatorAudioPipeline.finishGraceMilliseconds(baseSilence: 5.0, useFastClose: false, hasRevisingText: false) == 1_800)
        #expect(CoordinatorAudioPipeline.finishGraceMilliseconds(baseSilence: 5.0, useFastClose: false, hasRevisingText: true) == 2_500)

        let clock = ClockBox(now: 100)
        let transcriber = FakeTranscriber()
        transcriber.finishText = "check the build logs"
        let harness = makePipeline(
            autoComplete: false,
            modelStatus: { _ in .installed },
            makeTranscriber: { transcriber },
            clock: { clock.now })
        harness.pipeline.setVoiceBargeInEnabled(true)

        try await harness.pipeline.startListening(
            settings: settings(sttMode: .onDevicePreferred, vadSilenceSeconds: 0.2))
        let engine = try #require(harness.factory.engines.first)
        await harness.pipeline.enqueueSpeechSentence(
            "Almost done.", wavData: wav(sampleRate: 16_000, channels: 1, frames: 160))
        await harness.pipeline.finishSpeechQueue()
        #expect(await waitUntil { engine.scheduledBuffers.count == 1 && harness.pipeline.isSpeaking })

        let loud = pcm(samples: 1_600, value: 12_000)
        let quiet = pcm(samples: 1_600, value: 0)
        clock.now = 100.3
        engine.emit(loud)
        clock.now = 100.4
        engine.emit(loud)
        #expect(await waitUntil { transcriber.started })

        engine.completePending()
        #expect(await waitUntil { !harness.pipeline.isSpeaking })

        let framesBefore = transcriber.recorder.snapshot().reduce(0, +)
        clock.now = 100.45
        engine.emit(loud)
        let framesAfter = transcriber.recorder.snapshot().reduce(0, +)
        #expect(framesAfter > framesBefore, "mid-sentence barge-in speech must not be dropped by post-TTS echo tail")

        clock.now = 100.55
        engine.emit(quiet)
        clock.now = 100.65
        engine.emit(quiet)
        #expect(await waitUntil {
            harness.events.events.contains(.utteranceFinished(settledText: "check the build logs", wavData: nil))
        })
        await harness.pipeline.cancelAllAudio()
    }

    @Test func pipelineHandsFreeRestoresListeningAfterSpeechCapTimeout() async throws {
        let clock = ClockBox(now: 100)
        let harness = makePipeline(clock: { clock.now })
        harness.pipeline.setVoiceBargeInEnabled(true)

        try await harness.pipeline.startListening(
            settings: studioSettings(vadSilenceSeconds: 0.2))
        let engine = try #require(harness.factory.engines.first)

        let oneSecondSpeech = pcm(samples: 16_000, value: 12_000)
        for step in 0..<185 {
            clock.now = 100.0 + Double(step)
            engine.emit(oneSecondSpeech)
            let finishedCount = harness.events.events.filter {
                if case .utteranceFinished = $0 { return true }
                return false
            }.count
            if finishedCount == 1 { break }
        }
        let afterFirstCount = harness.events.events.filter {
            if case .utteranceFinished = $0 { return true }
            return false
        }.count
        #expect(afterFirstCount == 1, "speech cap timeout must emit the completed utterance")
        #expect(harness.pipeline.isListening)

        let shortSpeech = pcm(samples: 1_600, value: 12_000)
        let shortSilence = pcm(samples: 1_600, value: 0)
        clock.now = 300.0
        engine.emit(shortSpeech)
        clock.now = 300.1
        engine.emit(shortSilence)
        clock.now = 300.2
        engine.emit(shortSilence)

        let afterSecondCount = harness.events.events.filter {
            if case .utteranceFinished = $0 { return true }
            return false
        }.count
        #expect(afterSecondCount == 2, "hands-free pipeline must restore VAD to listening after speech-cap timeout")
        await harness.pipeline.cancelAllAudio()
    }

    @Test func vadNegativeNeuralGraceIsBoundedAcrossConsecutiveLowScoresForBothCallbackSizes() {
        for callbackSamples in [1_600, 4_096] {
            var vad = CoordinatorVAD(configuration: .init(
                silenceDuration: 5.0,
                maxListenDuration: 30.0,
                maxSpeechDuration: 180.0,
                speechThreshold: 0.02))
            vad.beginListening()

            let onsetChunk = sinePCM(samples: callbackSamples, frequency: 800, amplitude: 0.12)
            let onset = vad.process(
                pcm: onsetChunk,
                at: 0.1,
                speechProbability: 0.92,
                speechProbabilitySequence: 1,
                isNeuralVADActive: true)
            #expect(onset.speechStarted)

            let bgChunk = sinePCM(samples: callbackSamples, frequency: 800, amplitude: 0.03)
            let dt = Double(callbackSamples) / 16_000.0
            var samplesSinceSeq = 0
            var seq: UInt64 = 2
            var endedAt: TimeInterval?
            var didTimeout = false
            var elapsed: TimeInterval = 0

            for step in 0..<200 {
                elapsed += dt
                let out = vad.process(
                    pcm: bgChunk,
                    at: 0.2 + Double(step) * dt,
                    speechProbability: 0.01,
                    speechProbabilitySequence: seq,
                    isNeuralVADActive: true)
                samplesSinceSeq += callbackSamples
                if samplesSinceSeq >= CoordinatorNeuralVAD.chunkSize {
                    samplesSinceSeq -= CoordinatorNeuralVAD.chunkSize
                    seq += 1
                }
                if out.speechEnded {
                    endedAt = elapsed
                    didTimeout = out.timedOut
                    break
                }
            }
            #expect(endedAt != nil, "speech must end on 5s silence for callback size \(callbackSamples)")
            #expect(!didTimeout, "must end on silence rather than 180s cap for callback size \(callbackSamples)")
            #expect((endedAt ?? 999) < 6.0)
        }
    }

    @Test func vadBargeInRequiresDistinctNeuralSequencesAndPreservesFirstScoredOnsetBuffer() throws {
        var vad = CoordinatorVAD(configuration: .init(
            silenceDuration: 0.5,
            preSpeechDuration: 0.5,
            echoTailDuration: 0.3,
            speechThreshold: 0.02,
            allowsVoiceBargeIn: true))
        vad.beginListening()
        vad.beginSpeaking(at: 0.0)

        let silent1600 = pcm(samples: 1_600, value: 0)
        let firstCached = vad.process(
            pcm: silent1600,
            at: 0.3,
            speechProbability: 0.87,
            speechProbabilitySequence: 1,
            isNeuralVADActive: true)
        let secondCached = vad.process(
            pcm: silent1600,
            at: 0.4,
            speechProbability: 0.87,
            speechProbabilitySequence: 1,
            isNeuralVADActive: true)
        #expect(!firstCached.bargeInTriggered)
        #expect(!secondCached.bargeInTriggered, "repeated cached Silero reading must not count as independent speech")

        _ = vad.process(pcm: silent1600, at: 0.5, speechProbability: 0.05, speechProbabilitySequence: 2, isNeuralVADActive: true)
        _ = vad.process(pcm: silent1600, at: 0.6, speechProbability: 0.05, speechProbabilitySequence: 2, isNeuralVADActive: true)

        vad.beginSpeaking(at: 0.7)

        func markedBuffer(marker: Int16) -> Data {
            var data = sinePCM(samples: 4_096, frequency: 800, amplitude: 0.10)
            var le = marker.littleEndian
            withUnsafeBytes(of: &le) { bytes in
                data.replaceSubrange(0..<2, with: bytes)
            }
            return data
        }

        let buf0 = markedBuffer(marker: 1_000)
        let buf1 = markedBuffer(marker: 1_001)
        let buf2 = markedBuffer(marker: 1_002)

        _ = vad.process(pcm: buf0, at: 1.0, speechProbability: 0.01, speechProbabilitySequence: 3, isNeuralVADActive: true)
        let candidate = vad.process(pcm: buf1, at: 1.256, speechProbability: 0.91, speechProbabilitySequence: 4, isNeuralVADActive: true)
        #expect(!candidate.bargeInTriggered)
        let confirmed = vad.process(pcm: buf2, at: 1.512, speechProbability: 0.91, speechProbabilitySequence: 5, isNeuralVADActive: true)
        #expect(confirmed.bargeInTriggered)

        let prefix = try #require(confirmed.utterancePCM)
        func sampleAt(_ data: Data, sampleIndex: Int) -> Int16 {
            let offset = sampleIndex * 2
            let bits = UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
            return Int16(bitPattern: bits)
        }
        #expect(prefix.count == 3 * 4_096 * 2)
        #expect(sampleAt(prefix, sampleIndex: 0) == 1_000)
        #expect(sampleAt(prefix, sampleIndex: 4_096) == 1_001)
        #expect(sampleAt(prefix, sampleIndex: 8_192) == 1_002)
    }

    @Test func pipelineFinishWithGraceReturnsFallbackBeforeHeldRecognizerReleasesAndPreservesRepeatedWords() async throws {
        let transcriber = FakeTranscriber()
        transcriber.holdFinish = true
        transcriber.finishText = "late response after release"
        let harness = makePipeline(
            autoComplete: false,
            modelStatus: { _ in .installed },
            makeTranscriber: { transcriber })

        try await harness.pipeline.startListening(
            settings: settings(sttMode: .onDevicePreferred, vadSilenceSeconds: 0.65))
        let engine = try #require(harness.factory.engines.first)
        let speech = pcm(samples: 1_600, value: 12_000)
        let silence = pcm(samples: 1_600, value: 0)

        engine.emit(speech)
        #expect(await waitUntil { transcriber.started })
        var heard = VoiceHeard()
        heard.settled = "skip"
        transcriber.emit(heard)

        for _ in 0..<4 {
            engine.emit(silence)
        }
        #expect(await waitUntil { transcriber.finishCallCount == 1 })
        #expect(
            await waitUntil(timeout: .seconds(1)) {
                harness.events.events.contains(.utteranceFinished(settledText: "skip", wavData: nil))
            },
            "grace deadline must return fallback without awaiting a cancellation-insensitive recognizer.finish()")
        #expect(!transcriber.finishReturned)

        transcriber.releaseFinish()
        #expect(await waitUntil { transcriber.finishReturned })
        await settle()
        let finishedEvents = harness.events.events.filter {
            if case .utteranceFinished = $0 { return true }
            return false
        }
        #expect(finishedEvents.count == 1)

        let repeatTranscriber = FakeTranscriber()
        repeatTranscriber.holdFinish = true
        let repeatHarness = makePipeline(
            autoComplete: false,
            modelStatus: { _ in .installed },
            makeTranscriber: { repeatTranscriber })
        try await repeatHarness.pipeline.startListening(
            settings: settings(sttMode: .onDevicePreferred, vadSilenceSeconds: 0.2))
        let repeatEngine = try #require(repeatHarness.factory.engines.first)
        repeatEngine.emit(speech)
        #expect(await waitUntil { repeatTranscriber.started })
        repeatTranscriber.emit(VoiceHeard(settled: "No", revising: " no, stop"))
        repeatEngine.emit(silence)
        repeatEngine.emit(silence)
        #expect(await waitUntil { repeatTranscriber.finishCallCount == 1 })
        #expect(
            await waitUntil(timeout: .seconds(3)) {
                repeatHarness.events.events.contains(.utteranceFinished(settledText: "No no, stop", wavData: nil))
            },
            "recognizer fallback must preserve exact segment boundaries on repeated leading words")
        repeatTranscriber.releaseFinish()
        await settle()
    }

    @Test func vadPreservesCandidateBargeInPCMAcrossEndSpeakingAndEchoTailExpiry() throws {
        for chunkSamples in [1_600, 1_365] {
            // Case A: TTS starts at 0, ends at 0.31s while frame 1 (at 0.30s) is an unconfirmed candidate,
            // then frames 2 & 3 confirm barge-in inside the echo tail (0.40s, 0.50s).
            var vadA = CoordinatorVAD(configuration: .init(
                silenceDuration: 0.5,
                preSpeechDuration: 0.5,
                echoTailDuration: 0.3,
                speechThreshold: 0.02,
                allowsVoiceBargeIn: true))
            vadA.beginListening()
            vadA.beginSpeaking(at: 0.0)

            let f1 = sinePCM(samples: chunkSamples, frequency: 800, amplitude: 0.12)
            let f2 = sinePCM(samples: chunkSamples, frequency: 1_000, amplitude: 0.11)
            let f3 = sinePCM(samples: chunkSamples, frequency: 1_200, amplitude: 0.10)

            var capturedA = Data()
            var triggeredA = false
            let out1 = vadA.process(pcm: f1, at: 0.30)
            #expect(!out1.bargeInTriggered)
            vadA.endSpeaking(at: 0.31)
            for (chunk, timestamp) in [(f2, 0.40), (f3, 0.50)] {
                let out = vadA.process(pcm: chunk, at: timestamp)
                if out.bargeInTriggered { triggeredA = true }
                if let pcm = out.utterancePCM { capturedA.append(pcm) }
            }
            #expect(triggeredA)
            #expect(capturedA == f1 + f2 + f3)

            // Case B: Frame 1 at 0.59s (inside echo tail ending at 0.61s), frame 2 at 0.69s (ungated onset).
            var vadB = CoordinatorVAD(configuration: .init(
                silenceDuration: 0.5,
                preSpeechDuration: 0.5,
                echoTailDuration: 0.3,
                speechThreshold: 0.02,
                allowsVoiceBargeIn: true))
            vadB.beginListening()
            vadB.beginSpeaking(at: 0.0)
            vadB.endSpeaking(at: 0.31)

            #expect(!vadB.process(pcm: f1, at: 0.59).bargeInTriggered)
            let onsetB = vadB.process(pcm: f2, at: 0.69)
            #expect(onsetB.speechStarted)
            #expect(onsetB.utterancePCM == f1 + f2)
        }
    }

    @Test func pipelineIsolatesLateCallbackFromTimedOutPrewarmedRecognizer() async throws {
        let transcriberA = FakeTranscriber()
        transcriberA.holdFinish = true
        let transcriberB = FakeTranscriber()
        transcriberB.holdFinish = true
        var queue: [FakeTranscriber] = [transcriberA, transcriberB]

        let harness = makePipeline(
            autoComplete: false,
            modelStatus: { _ in .installed },
            makeTranscriber: {
                guard !queue.isEmpty else { return FakeTranscriber() }
                return queue.removeFirst()
            })
        harness.pipeline.setVoiceBargeInEnabled(true)

        try await harness.pipeline.startListening(
            settings: settings(sttMode: .onDevicePreferred, vadSilenceSeconds: 0.65))
        let engine = try #require(harness.factory.engines.first)
        #expect(await waitUntil { transcriberA.started })

        let speech = pcm(samples: 1_600, value: 12_000)
        let silence = pcm(samples: 1_600, value: 0)

        // Turn 1 adopts prewarmed recognizer A and hits fast-close grace timeout with "skip".
        engine.emit(speech)
        transcriberA.emit(VoiceHeard(settled: "skip", revising: ""))
        for _ in 0..<4 {
            engine.emit(silence)
        }
        #expect(await waitUntil { transcriberA.finishCallCount == 1 })
        #expect(await waitUntil(timeout: .seconds(1)) {
            harness.events.events.contains(.utteranceFinished(settledText: "skip", wavData: nil))
        })
        #expect(!transcriberA.finishReturned)

        // Recognizer B prewarms and is adopted by Turn 2.
        #expect(await waitUntil { transcriberB.started })
        harness.events.events.removeAll()
        engine.emit(speech)
        transcriberB.emit(VoiceHeard(settled: "check the build", revising: ""))

        // Late callback from timed-out recognizer A must NOT overwrite B's live caption or fallback.
        transcriberA.emit(VoiceHeard(settled: "skip paragraph", revising: ""))
        await settle()
        #expect(!harness.events.events.contains(.transcriptUpdated(settled: "skip paragraph", revising: "")))
        #expect(harness.events.events.contains(.transcriptUpdated(settled: "check the build", revising: "")))

        for _ in 0..<7 {
            engine.emit(silence)
        }
        #expect(await waitUntil { transcriberB.finishCallCount == 1 })
        #expect(
            await waitUntil(timeout: .seconds(2)) {
                harness.events.events.contains(.utteranceFinished(settledText: "check the build", wavData: nil))
            },
            "late callback from recognizer A must never poison recognizer B's fallback")
        #expect(!harness.events.events.contains(.utteranceFinished(settledText: "skip paragraph", wavData: nil)))

        transcriberA.releaseFinish()
        transcriberB.releaseFinish()
        await harness.pipeline.cancelAllAudio()
    }

    // MARK: - Track skip

    private final class SkipBridge: CoordinatorConsoleBridge {
        var hosts: [Host] = []
        var connectedHostIDs: Set<Host.ID> = []
        var agents: [ConsoleAgent] = []
        var savedAgentIDs: Set<ConsoleAgent.ID> = []
        var workspacesByHost: [Host.ID: [ConsoleWorkspace]] = [:]
        var actionQueueItems: [ActionQueueItem] = []
        private(set) var prompted: [ConsoleAgent.ID] = []
        private(set) var otherActions = 0

        func capabilities(for _: Host.ID) -> HostCapabilities { HostCapabilities(serverKind: .herdrTUI) }
        func offersPortPreview(for _: Host.ID) -> Bool { false }
        func portPreviewLink(for _: Host.ID) -> PortPreviewLink? { nil }
        func refreshActionQueue() {}
        func enrichActionQueue(agentID _: ConsoleAgent.ID, force _: Bool) async {}
        func isActionQueueHostReady(for _: Host.ID) -> Bool { true }
        func canAnswerInline(agent _: ConsoleAgent) -> Bool { true }
        func isLocallyDismissedInActionQueue(_: ConsoleAgent.ID) -> Bool { false }
        func recentChatTail(
            for _: ConsoleAgent.ID, maxEntries _: Int, maxBytes _: Int
        ) -> [CoordinatorTranscriptSnippet]? { nil }
        func readAgentScreen(for _: ConsoleAgent) async throws -> ANSIScreen { ANSIScreen(rows: []) }

        func deliverAgentPrompt(_: String, to agentID: ConsoleAgent.ID) async -> AgentDeliveryOutcome {
            prompted.append(agentID)
            return .sent(agentID)
        }
        func performActionQueueChoice(agentID _: ConsoleAgent.ID, choice _: ActionQueueChoice) async -> Bool {
            otherActions += 1
            return true
        }
        func launchAgentSession(
            on hostID: Host.ID, workspace _: ConsoleWorkspace, kind _: SupportedAgentKind, suppressAutoTrust _: Bool
        ) async throws -> ConsoleAgent.ID {
            otherActions += 1
            return ConsoleAgent.ID(hostID: hostID, paneID: "launched")
        }
        func stopAgent(_: ConsoleAgent.ID) async -> AgentStopOutcome {
            otherActions += 1
            return .stopped
        }
        func focusAgent(_: ConsoleAgent.ID, surface _: AgentDetailSurface?) {}
    }

    private final class SkipSettings: CoordinatorSettingsReading {
        var snapshot = CoordinatorSettingsSnapshot.default
        func apiKey(for _: String) -> String? { nil }
        func hasConsent(for _: String) -> Bool { true }
    }

    private final class SkipAudio: CoordinatorAudioIO {
        var onEvent: (@MainActor (CoordinatorAudioEvent) -> Void)?
        var isListening = false
        var isSpeaking = false
        var onCancelAllAudio: @MainActor () -> Void = {}
        func requestPermission() async -> Bool { true }
        func startListening(settings _: CoordinatorSettingsSnapshot) async throws { isListening = true }
        func stopListening() async { isListening = false }
        func enqueueSpeechSentence(_: String, wavData _: Data?) async {}
        func finishSpeechQueue() async {}
        func playEarcon(_: CoordinatorEarconKind) {}
        func cancelAllAudio() async {
            isListening = false
            onCancelAllAudio()
            isSpeaking = false
        }
        func teardownForBackground() async { isListening = false }
    }

    private actor SkipTransport: StudioTransport {
        func listModels() async throws -> [StudioModelInfo] { [] }
        func streamChat(
            messages _: [StudioChatMessage], tools _: [StudioToolDefinition], model _: String,
            disableReasoning _: Bool, onEvent _: @escaping @Sendable (StudioChatStreamEvent) async -> Void
        ) async throws {}
        func transcribeAudio(wavData _: Data, model _: String, prompt _: String?) async throws -> String { "" }
        func synthesizeSpeech(text _: String, model _: String, voice _: String, speed _: Double) async throws -> Data {
            Data()
        }
        func cancelInFlightRequests() async {}
    }

    private final class SkipTurns: CoordinatorBackend {
        var onRun: @MainActor () async -> CoordinatorTurnResult = { .completed(assistantText: "") }
        func resetConversation() {}
        func runTurn(
            userText _: String, onSentence _: @escaping @MainActor (String) -> Void,
            onToolActivity _: @escaping @MainActor (String) -> Void
        ) async -> CoordinatorTurnResult { await onRun() }
        func cancelCurrentTurn() async {}
    }

    @Test(arguments: [
        (CoordinatorTrackSkip.next, "b", "c"), (.next, "c", "a"), (.next, "gone", "a"), (.next, nil, "a"),
        (.previous, "b", "a"), (.previous, "a", "c"), (.previous, "gone", "c"), (.previous, nil, "c"),
    ] as [(CoordinatorTrackSkip, String?, String)])
    func aTrackSkipWrapsAroundTheBlockedAgents(skip: CoordinatorTrackSkip, from: String?, to: String) {
        #expect(skip.target(from: from, among: ["a", "b", "c"]) == to)
        #expect(skip.target(from: from, among: []) == nil)
        #expect(skip.target(from: from, among: ["a"]) == "a")
    }

    @Test func trackSkipsRunInOrderOneAtATimeUntilCancelled() async {
        let backend = FakeRemoteBackend()
        var running = 0
        var handled: [CoordinatorTrackSkip] = []
        let task = Task {
            await CoordinatorTrackSkip.receive(from: backend) { skip in
                running += 1
                #expect(running == 1)
                await settle()
                handled.append(skip)
                running -= 1
            }
        }
        #expect(await waitUntil { backend.registeredCommands == [.nextTrack, .previousTrack] })
        for command in [CoordinatorRemoteCommand.nextTrack, .nextTrack, .previousTrack] {
            backend.handlers[command]?(command)
        }
        #expect(await waitUntil { handled == [.next, .next, .previous] })

        task.cancel()
        await task.value
        #expect(backend.registeredCommands.isEmpty)
    }

    /// Two blocked Agents, and a store and gate that wait for the first's prompt.
    @MainActor
    private final class SkipHarness {
        let agents: [ConsoleAgent]
        let bridge = SkipBridge()
        let turns = SkipTurns()
        let audio = SkipAudio()
        let gate: CoordinatorSafetyGate
        let store: CoordinatorStore
        private let clock: Clock

        @MainActor
        private final class Clock { var now = Date(timeIntervalSince1970: 1_800_000_000) }

        init() {
            let host = Host(name: "Studio", address: "studio.local", username: "dev")
            agents = ["p1", "p2"].map { pane in
                ConsoleAgent(
                    hostID: host.id, hostName: host.displayName,
                    agent: Agent(
                        terminalID: pane, kind: "claude", title: pane, status: .blocked, workspaceID: "", tabID: "t",
                        paneID: pane, cwd: "/var/empty", revision: 1),
                    workspaceLabel: nil, repositoryCheckout: nil)
            }
            bridge.hosts = [host]
            bridge.connectedHostIDs = [host.id]
            bridge.agents = agents
            let clock = Clock()
            self.clock = clock
            gate = CoordinatorSafetyGate(bridge: bridge, now: { clock.now })
            store = CoordinatorStore(
                bridge: bridge, settings: SkipSettings(), audio: audio, transport: SkipTransport(), gate: gate,
                backend: turns)
        }

        func stage() {
            gate.stageTaintedWrite(
                agentID: agents[0].id, agentSession: nil, writeSpec: .sendPrompt(prompt: "deploy"))
        }

        /// Says the words that approve what waits, and returns who was sent a prompt.
        func approve() async -> [ConsoleAgent.ID] {
            turns.onRun = { .completed(assistantText: "") }
            gate.noteConfirmationPromptFinished()
            clock.now += 1
            await store.handleSettledUtterance("yes, send it")
            #expect(bridge.otherActions == 0)
            return bridge.prompted
        }
    }

    /// The control without a skip proves the same words do approve. A turn
    /// stages at the gate before the store shows it, so both are covered.
    @Test(arguments: [nil, CoordinatorTrackSkip.next, .previous], [true, false])
    func aSkipCancelsWhatWaitsForApprovalBeforeItMoves(skip: CoordinatorTrackSkip?, storeShowsIt: Bool) async throws {
        let harness = SkipHarness()
        let (store, gate, audio, agents) = (harness.store, harness.gate, harness.audio, harness.agents)
        if storeShowsIt {
            harness.turns.onRun = {
                harness.stage()
                return .pendingUserConfirmation
            }
            await store.sendUserText("deploy it", fromVoice: false)
        } else {
            harness.stage()
        }
        #expect(gate.pendingAction != nil)
        #expect((store.pendingAction != nil) == storeShowsIt)

        if let skip {
            audio.isSpeaking = true
            var armedWhileStoppingSpeech: [Bool] = []
            audio.onCancelAllAudio = { armedWhileStoppingSpeech.append(gate.pendingAction != nil) }
            // The approval card hides the carousel, so no Agent is focused
            // and only the scope names the one on screen.
            let target = await store.skip(
                skip, from: storeShowsIt ? nil : agents[0].id, scope: storeShowsIt ? agents[0].id : nil,
                among: agents.map(\.id))
            #expect(target == agents[1].id)
            #expect(store.carouselCommand?.action == .focusAgent(agents[1].id))
            #expect(armedWhileStoppingSpeech == [false])
            #expect(gate.pendingAction == nil)
            #expect(store.pendingAction == nil)
        }
        #expect(await harness.approve() == (skip == nil ? [agents[0].id] : []))
    }

    @Test func aSkipWithNoBlockedAgentStillCancels() async {
        let harness = SkipHarness()
        harness.stage()
        #expect(await harness.store.skip(.next, from: nil, scope: nil, among: []) == nil)
        #expect(harness.gate.pendingAction == nil)
        #expect(harness.store.carouselCommand == nil)
    }

    @Test(arguments: [true, false])
    func aSkipEndsTheTurnUnderWayAndDropsWhatItStages(stagesBeforeTheSkip: Bool) async throws {
        let harness = SkipHarness()
        var isRunning = false
        harness.turns.onRun = {
            if stagesBeforeTheSkip { harness.stage() }
            isRunning = true
            // Until the skip cancels the turn.
            try? await Task.sleep(for: .seconds(60))
            if !stagesBeforeTheSkip { harness.stage() }
            return .pendingUserConfirmation
        }
        let turn = Task { await harness.store.sendUserText("deploy it", fromVoice: false) }
        #expect(await waitUntil { isRunning })
        #expect(harness.store.pendingAction == nil)

        let target = await harness.store.skip(
            .next, from: harness.agents[0].id, scope: nil, among: harness.agents.map(\.id))
        #expect(target == harness.agents[1].id)
        #expect(harness.gate.pendingAction == nil)
        await turn.value
        #expect(harness.gate.pendingAction == nil)
        #expect(harness.store.pendingAction == nil)
        #expect(!harness.store.hasActiveTurn)
        #expect(await harness.approve().isEmpty)
    }
}
