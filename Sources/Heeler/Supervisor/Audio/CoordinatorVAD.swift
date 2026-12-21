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

    private(set) var listenedDuration: TimeInterval = 0
    private(set) var trailingSilence: TimeInterval = 0
    private(set) var lastRMS: Double = 0
    private(set) var lastTrailingSilence: TimeInterval = 0
    private(set) var lastListenedDuration: TimeInterval = 0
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

    enum BackchannelClassification: Equatable, Sendable {
        case pureBackchannel
        case overrideOrSpeech
    }

    private static let pureBackchannelTokens: Set<String> = [
        "mm-hmm", "mhm", "uh-huh", "yeah", "yep", "okay", "ok", "right", "sure", "hmm", "hm",
    ]

    private static let pureBackchannelTwoWordPhrases: Set<String> = [
        "got it", "mm hmm", "uh huh",
    ]

    private static let bargeInOverridePhrases: Set<String> = [
        "wait", "stop", "no", "hold on", "cancel", "skip", "nevermind", "never mind",
    ]

    /// Distinguishes passive listening continuers ("mm-hmm", "yeah", "got it")
    /// from deliberate interruptions during playback. During active confirmation
    /// prompts, every non-empty transcript is treated as speech/override so
    /// affirmative answers are never swallowed.
    static func classifyBargeInTranscript(
        _ text: String,
        context: CoordinatorEndpointingContext
    ) -> BackchannelClassification {
        guard context == .normal else { return .overrideOrSpeech }
        let normalized = normalizeUtteranceText(text)
        guard !normalized.isEmpty else { return .overrideOrSpeech }
        if bargeInOverridePhrases.contains(normalized) {
            return .overrideOrSpeech
        }
        let words = normalized.split(separator: " ").map(String.init)
        guard words.count <= 2 else { return .overrideOrSpeech }
        if words.count == 2 {
            let pair = "\(words[0]) \(words[1])"
            if pureBackchannelTwoWordPhrases.contains(pair) {
                return .pureBackchannel
            }
        }
        if words.allSatisfy({ pureBackchannelTokens.contains($0) }) {
            return .pureBackchannel
        }
        return .overrideOrSpeech
    }

    private static let normalFastClosePhrases: Set<String> = [
        "skip", "skip paragraph", "next card", "previous card",
        "show blocked", "show urgent", "stop", "cancel", "never mind", "nevermind",
    ]

    private static let confirmSimpleFastClosePhrases: Set<String> = normalFastClosePhrases.union([
        "yes", "yeah", "yep", "confirm", "no", "nope", "go ahead", "send it",
        "one", "two", "first", "second",
    ])

    private static let confirmWithCodeCancelPhrases: Set<String> = [
        "no", "cancel", "stop",
    ]

    /// Returns a signed trailing-silence adjustment: negative for unambiguous
    /// context-valid commands (fast-close to ~0.35s), positive for unfinished
    /// sentence fragments, or 0 for normal endpointing.
    static func silenceAdjustment(
        for text: String,
        baseSilence: TimeInterval,
        context: CoordinatorEndpointingContext
    ) -> TimeInterval {
        let normalized = normalizeUtteranceText(text)
        if !normalized.isEmpty, baseSilence < 2.0, isFastCloseCommand(normalized, context: context) {
            return min(baseSilence, 0.35) - baseSilence
        }
        return extraSilenceForFragment(text, baseSilence: baseSilence)
    }

    private static func isFastCloseCommand(
        _ normalized: String,
        context: CoordinatorEndpointingContext
    ) -> Bool {
        switch context {
        case .normal:
            return normalFastClosePhrases.contains(normalized)
        case .confirmSimple:
            return confirmSimpleFastClosePhrases.contains(normalized)
        case .confirmWithCode:
            if confirmWithCodeCancelPhrases.contains(normalized) {
                return true
            }
            let words = normalized.split(separator: " ").map(String.init)
            guard words.count == 2 else { return false }
            let verb = words[0]
            let code = words[1]
            return verb.allSatisfy(\.isLetter)
                && code.count == 2
                && code.allSatisfy { $0.isASCII && $0.isNumber }
        }
    }

    private static func normalizeUtteranceText(_ text: String) -> String {
        let lower = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = lower.trimmingCharacters(in: .punctuationCharacters)
        return stripped
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    private static let incompleteTrailingWords: Set<String> = [
        // Conjunctions & subordinators
        "and", "or", "but", "so", "yet", "nor", "because", "if", "when", "while",
        "unless", "until", "although", "though", "that", "which", "who", "where",
        // Prepositions
        "to", "for", "of", "in", "on", "at", "with", "from", "by", "about",
        "into", "onto", "over", "under", "between", "through", "after", "before",
        "without", "like",
        // Articles, determiners & possessives
        "the", "a", "an", "this", "these", "those", "my", "your", "our", "their",
        "his", "her", "its",
        // Auxiliaries, copulas & modals
        "is", "are", "was", "were", "be", "been", "being", "am",
        "have", "has", "had", "do", "does", "did",
        "can", "could", "will", "would", "should", "may", "might", "must",
        // Fillers
        "uh", "um", "er", "ah", "well",
    ]

    /// Extra trailing silence added when the live partial transcript looks like
    /// an unfinished sentence fragment so natural mid-thought pauses are not
    /// cut off prematurely.
    static func extraSilenceForFragment(_ text: String, baseSilence: TimeInterval) -> TimeInterval {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let last = trimmed.last else { return 0 }
        if last == "." || last == "?" || last == "!" {
            return 0
        }
        let extensionCap = min(max(baseSilence * 0.9, 0.55), 1.4)
        if last == "," || last == ";" || last == ":" || last == "-" || last == "—" || last == "–" || last == "…" {
            return extensionCap
        }
        let rawToken = trimmed.split(whereSeparator: { $0.isWhitespace }).last.map(String.init) ?? ""
        let word = rawToken.lowercased().trimmingCharacters(in: .punctuationCharacters)
        if incompleteTrailingWords.contains(word) {
            return extensionCap
        }
        return 0
    }

    static let neuralOnsetThreshold: Float = 0.50
    static let neuralContinuationThreshold: Float = 0.35
    static let neuralBargeInThreshold: Float = 0.65

    mutating func process(
        pcm: Data,
        at now: TimeInterval,
        trailingSilenceExtension: TimeInterval = 0,
        speechProbability: Float? = nil
    ) -> Output {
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
            let hasBargeInSpeech: Bool
            if let speechProbability {
                hasBargeInSpeech = speechProbability >= Self.neuralBargeInThreshold
            } else {
                let bargeInThreshold = effectiveThreshold(base: configuration.bargeInSpeechThreshold)
                hasBargeInSpeech = rms >= bargeInThreshold
            }
            if hasBargeInSpeech {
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
        lastRMS = rms
        if rms <= 0.045 {
            updateNoiseFloor(with: rms)
        }
        let decibels = rms > 0 ? Float(20 * log10(rms)) : -160
        output.level = SystemVoiceRecorder.level(decibels: decibels)
        listenedDuration += duration
        let hasSpeech: Bool
        if let speechProbability {
            let threshold = phase == .speech
                ? Self.neuralContinuationThreshold
                : Self.neuralOnsetThreshold
            hasSpeech = speechProbability >= threshold
        } else {
            let speechThreshold = effectiveThreshold(base: configuration.speechThreshold)
            hasSpeech = rms >= speechThreshold
        }

        switch phase {
        case .listening:
            appendToRingBuffer(pcm)
            if hasSpeech {
                phase = .speech
                listenedDuration = 0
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
                let effectiveSilence = max(0.20, configuration.silenceDuration + trailingSilenceExtension)
                if trailingSilence >= effectiveSilence {
                    lastTrailingSilence = trailingSilence
                    lastListenedDuration = listenedDuration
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
            lastTrailingSilence = trailingSilence
            lastListenedDuration = listenedDuration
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
