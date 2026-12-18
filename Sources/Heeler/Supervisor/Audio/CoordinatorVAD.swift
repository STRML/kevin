import Foundation

/// Energy based voice activity detector for 16 kHz mono Int16 PCM.
///
/// Pure and deterministic: callers pass chunks and timestamps, so unit tests
/// drive onset, trailing silence, timeouts, and the post-TTS echo gate without
/// real audio hardware.
struct CoordinatorVAD: Sendable {
    struct Configuration: Equatable, Sendable {
        var sampleRate: Double
        var silenceDuration: TimeInterval
        var maxListenDuration: TimeInterval
        var preSpeechDuration: TimeInterval
        var echoTailDuration: TimeInterval
        var speechThreshold: Double
        var allowsVoiceBargeIn: Bool
        var bargeInSpeechThreshold: Double
        var bargeInMinDuration: TimeInterval
        var bargeInOnsetGuard: TimeInterval

        init(
            sampleRate: Double = VoicePCM.sampleRate,
            silenceDuration: TimeInterval = 1.0,
            maxListenDuration: TimeInterval = 30.0,
            preSpeechDuration: TimeInterval = 0.5,
            echoTailDuration: TimeInterval = 0.3,
            speechThreshold: Double = 0.02,
            allowsVoiceBargeIn: Bool = false,
            bargeInSpeechThreshold: Double = 0.022,
            bargeInMinDuration: TimeInterval = 0.10,
            bargeInOnsetGuard: TimeInterval = 0.12
        ) {
            self.sampleRate = sampleRate
            self.silenceDuration = silenceDuration
            self.maxListenDuration = maxListenDuration
            self.preSpeechDuration = preSpeechDuration
            self.echoTailDuration = echoTailDuration
            self.speechThreshold = speechThreshold
            self.allowsVoiceBargeIn = allowsVoiceBargeIn
            self.bargeInSpeechThreshold = bargeInSpeechThreshold
            self.bargeInMinDuration = bargeInMinDuration
            self.bargeInOnsetGuard = bargeInOnsetGuard
        }
    }

    enum Phase: Equatable, Sendable {
        case idle
        case listening
        case speech
    }

    struct Output: Equatable, Sendable {
        var level: Double
        var isGated: Bool
        var speechStarted: Bool
        var speechEnded: Bool
        var timedOut: Bool
        var bargeInTriggered: Bool = false
        /// PCM to append to the active utterance (the pre-speech ring on onset,
        /// then the current speech chunk).
        var utterancePCM: Data?
        /// The whole utterance when `speechEnded` is true.
        var utterance: Data?
    }

    var configuration: Configuration
    private(set) var phase: Phase = .idle
    private(set) var isMuted = false
    private(set) var muteUntil: TimeInterval = 0
    /// Adaptive ambient noise floor (exponential moving average of quiet/cabin RMS),
    /// preventing steady car road noise from triggering false speech or barge-in.
    private(set) var noiseFloorRMS: Double = 0

    private var listenedDuration: TimeInterval = 0
    private var trailingSilence: TimeInterval = 0
    private var speakingStartedAt: TimeInterval = 0
    private var bargeInSpeechDuration: TimeInterval = 0
    private var bargeInQuietFrames = 0
    private var ringBuffer = Data()
    private var utterance = Data()

    init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    func isInputGated(at now: TimeInterval) -> Bool {
        isMuted || now < muteUntil
    }

    mutating func beginListening() {
        phase = .listening
        listenedDuration = 0
        trailingSilence = 0
        ringBuffer.removeAll(keepingCapacity: true)
        utterance.removeAll(keepingCapacity: true)
    }

    mutating func stopListening() {
        phase = .idle
        trailingSilence = 0
        ringBuffer.removeAll(keepingCapacity: true)
        utterance.removeAll(keepingCapacity: true)
    }

    mutating func reset() {
        phase = .idle
        isMuted = false
        muteUntil = 0
        listenedDuration = 0
        trailingSilence = 0
        speakingStartedAt = 0
        bargeInSpeechDuration = 0
        bargeInQuietFrames = 0
        noiseFloorRMS = 0
        ringBuffer.removeAll(keepingCapacity: true)
        utterance.removeAll(keepingCapacity: true)
    }

    mutating func beginSpeaking(at now: TimeInterval) {
        isMuted = true
        speakingStartedAt = now
        bargeInSpeechDuration = 0
        bargeInQuietFrames = 0
        muteUntil = max(muteUntil, now + Self.echoTail(configuration.echoTailDuration))
        trailingSilence = 0
        ringBuffer.removeAll(keepingCapacity: true)
        utterance.removeAll(keepingCapacity: true)
        if phase == .speech {
            phase = .listening
        }
    }

    mutating func endSpeaking(at now: TimeInterval) {
        isMuted = false
        bargeInSpeechDuration = 0
        bargeInQuietFrames = 0
        muteUntil = max(muteUntil, now + Self.echoTail(configuration.echoTailDuration))
    }

    /// Re-engages muted speaking state if a candidate voice barge-in turned out to be
    /// non-speech noise (e.g. a road bump in the car) while TTS is still playing.
    mutating func resumeSpeakingMute(at now: TimeInterval) {
        isMuted = true
        bargeInSpeechDuration = 0
        bargeInQuietFrames = 0
        trailingSilence = 0
        if phase == .speech {
            phase = .listening
        }
        utterance.removeAll(keepingCapacity: true)
        ringBuffer.removeAll(keepingCapacity: true)
        muteUntil = max(muteUntil, now + Self.echoTail(configuration.echoTailDuration))
    }

    /// Adaptive threshold: in a quiet room equals `base`; in a noisy car cabin
    /// rises above steady ambient hum while capping at 0.08 so deliberate human
    /// speech can always interrupt reliably.
    func effectiveThreshold(base: Double) -> Double {
        max(base, min(noiseFloorRMS, 0.032) * 2.5)
    }

    private mutating func updateNoiseFloor(with rms: Double) {
        // Track steady ambient noise (up to 0.045 RMS) while ignoring clear speech bursts.
        guard rms <= 0.045 else { return }
        let cap = 0.032
        let sample = min(rms, cap)
        if sample < noiseFloorRMS {
            // Adapt down quickly when the cabin quiets (e.g. stopping at a red light).
            noiseFloorRMS = noiseFloorRMS * 0.85 + sample * 0.15
        } else {
            // Adapt smoothly upward over ~1s of steady hum so brief quiet speech isn't swallowed.
            noiseFloorRMS = noiseFloorRMS * 0.92 + sample * 0.08
        }
    }

    mutating func process(pcm: Data, at now: TimeInterval) -> Output {
        let gated = isInputGated(at: now)
        var output = Output(
            level: 0,
            isGated: gated,
            speechStarted: false,
            speechEnded: false,
            timedOut: false,
            bargeInTriggered: false,
            utterancePCM: nil,
            utterance: nil)

        guard phase != .idle else { return output }

        if gated {
            let rms = Self.rms(of: pcm)
            if rms <= 0.045 {
                updateNoiseFloor(with: rms)
            }
            guard configuration.allowsVoiceBargeIn,
                now >= speakingStartedAt + configuration.bargeInOnsetGuard
            else {
                return output
            }
            let sampleCount = pcm.count / MemoryLayout<Int16>.size
            let duration = Double(sampleCount) / configuration.sampleRate
            appendToRingBuffer(pcm)
            let bargeInThreshold = effectiveThreshold(base: configuration.bargeInSpeechThreshold)
            if rms >= bargeInThreshold {
                bargeInQuietFrames = 0
                bargeInSpeechDuration += duration
                if bargeInSpeechDuration >= configuration.bargeInMinDuration {
                    isMuted = false
                    muteUntil = 0
                    bargeInSpeechDuration = 0
                    bargeInQuietFrames = 0
                    phase = .speech
                    listenedDuration = 0
                    trailingSilence = 0
                    utterance = ringBuffer
                    ringBuffer.removeAll(keepingCapacity: true)
                    let decibels = rms > 0 ? Float(20 * log10(rms)) : -160
                    output.level = SystemVoiceRecorder.level(decibels: decibels)
                    output.isGated = false
                    output.bargeInTriggered = true
                    output.speechStarted = true
                    output.utterancePCM = utterance
                }
            } else {
                if bargeInSpeechDuration > 0 {
                    // Allow a single brief consonant/breath dip without resetting barge-in onset.
                    bargeInQuietFrames += 1
                    if bargeInQuietFrames > 1 {
                        bargeInSpeechDuration = 0
                        bargeInQuietFrames = 0
                    }
                }
            }
            return output
        }

        let sampleCount = pcm.count / MemoryLayout<Int16>.size
        let duration = Double(sampleCount) / configuration.sampleRate
        let rms = Self.rms(of: pcm)
        if rms <= 0.045 {
            updateNoiseFloor(with: rms)
        }
        let decibels = rms > 0 ? Float(20 * log10(rms)) : -160
        output.level = SystemVoiceRecorder.level(decibels: decibels)
        listenedDuration += duration
        let speechThreshold = effectiveThreshold(base: configuration.speechThreshold)
        let hasSpeech = rms >= speechThreshold

        switch phase {
        case .listening:
            appendToRingBuffer(pcm)
            if hasSpeech {
                phase = .speech
                trailingSilence = 0
                utterance = ringBuffer
                ringBuffer.removeAll(keepingCapacity: true)
                output.speechStarted = true
                output.utterancePCM = utterance
            }
        case .speech:
            utterance.append(pcm)
            output.utterancePCM = pcm
            if hasSpeech {
                trailingSilence = 0
            } else {
                trailingSilence += duration
                if trailingSilence >= configuration.silenceDuration {
                    output.speechEnded = true
                    output.utterance = utterance
                    phase = .listening
                    listenedDuration = 0
                    trailingSilence = 0
                    utterance.removeAll(keepingCapacity: true)
                }
            }
        case .idle:
            break
        }

        if listenedDuration >= configuration.maxListenDuration {
            output.timedOut = true
            if phase == .speech {
                output.speechEnded = true
                output.utterance = utterance
            }
            phase = .idle
            trailingSilence = 0
            utterance.removeAll(keepingCapacity: true)
            ringBuffer.removeAll(keepingCapacity: true)
        }
        return output
    }

    private mutating func appendToRingBuffer(_ pcm: Data) {
        let maximumBytes = Int(configuration.preSpeechDuration * configuration.sampleRate) * MemoryLayout<Int16>.size
        guard maximumBytes > 0 else {
            ringBuffer.removeAll(keepingCapacity: true)
            return
        }
        ringBuffer.append(pcm)
        if ringBuffer.count > maximumBytes {
            ringBuffer.removeFirst(ringBuffer.count - maximumBytes)
        }
    }

    private static func echoTail(_ duration: TimeInterval) -> TimeInterval {
        max(0.3, duration)
    }

    private static func rms(of pcm: Data) -> Double {
        let sampleCount = pcm.count / MemoryLayout<Int16>.size
        guard sampleCount > 0 else { return 0 }
        return pcm.withUnsafeBytes { raw -> Double in
            var sum = 0.0
            for sampleIndex in 0..<sampleCount {
                let offset = sampleIndex * 2
                let bits = UInt16(raw[offset]) | (UInt16(raw[offset + 1]) << 8)
                let sample = Double(Int16(bitPattern: bits)) / 32_768
                sum += sample * sample
            }
            return (sum / Double(sampleCount)).squareRoot()
        }
    }
}
