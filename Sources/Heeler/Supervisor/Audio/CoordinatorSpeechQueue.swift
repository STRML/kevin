@preconcurrency import AVFoundation
import Foundation
import os

// MARK: - WAV parsing and resampling

struct CoordinatorWAVHeader: Equatable, Sendable {
    let sampleRate: Double
    let channels: Int
    let bitsPerSample: Int
    let formatTag: Int
    let dataOffset: Int
    let dataLength: Int
}

enum CoordinatorAudioBufferConverter {
    static func maximumOutputFrames(for format: AVAudioFormat, duration: TimeInterval) -> AVAudioFrameCount? {
        guard format.sampleRate > 0, format.sampleRate <= 192_000 else { return nil }
        return AVAudioFrameCount(exactly: Int(format.sampleRate * duration))
    }

    /// Converts one complete buffer, feeding input in the slices the converter
    /// asks for so the final partial block is drained rather than truncated.
    static func convert(
        _ source: AVAudioPCMBuffer,
        to outputFormat: AVAudioFormat,
        maximumOutputFrames: AVAudioFrameCount? = nil
    ) -> AVAudioPCMBuffer? {
        guard source.frameLength > 0 else { return nil }
        if source.format == outputFormat {
            if let maximumOutputFrames, source.frameLength > maximumOutputFrames { return nil }
            return source
        }
        guard outputFormat.sampleRate > 0, outputFormat.sampleRate <= 192_000, outputFormat.channelCount > 0,
            let converter = AVAudioConverter(from: source.format, to: outputFormat)
        else { return nil }
        converter.primeMethod = .normal
        let expected = Double(source.frameLength) * outputFormat.sampleRate / source.format.sampleRate
        let limit = maximumOutputFrames.map(Double.init) ?? Double(UInt32.max - 1)
        guard expected.isFinite, expected > 0, expected <= limit else { return nil }
        let capacityValue = min(limit, expected.rounded(.up) + 64)
        guard capacityValue >= 1, capacityValue <= Double(UInt32.max),
            let capacity = AVAudioFrameCount(exactly: Int(capacityValue)),
            let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity)
        else { return nil }
        var offset = 0
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { packets, inputStatus in
            let remaining = Int(source.frameLength) - offset
            guard remaining > 0 else {
                inputStatus.pointee = .endOfStream
                return nil
            }
            let requested = Int(packets)
            let count = requested > 0 ? min(requested, remaining) : remaining
            guard let slice = slice(of: source, from: offset, count: count) else {
                inputStatus.pointee = .noDataNow
                return nil
            }
            offset += count
            inputStatus.pointee = .haveData
            return slice
        }
        guard status != .error, output.frameLength > 0 else { return nil }
        return output
    }

    /// Joins buffers in the same format so a sentence is converted and
    /// scheduled as one continuous playback unit.
    static func concatenate(_ buffers: [AVAudioPCMBuffer], maximumDuration: TimeInterval) -> AVAudioPCMBuffer? {
        let nonEmpty = buffers.filter { $0.frameLength > 0 }
        guard let first = nonEmpty.first else { return nil }
        let format = first.format
        guard format.sampleRate > 0, format.sampleRate <= 192_000, format.channelCount > 0,
            nonEmpty.allSatisfy({ $0.format == format })
        else { return nil }
        var total = 0
        for buffer in nonEmpty {
            let count = Int(buffer.frameLength)
            guard total <= Int.max - count else { return nil }
            total += count
        }
        let maximumFrames = format.sampleRate * maximumDuration
        guard maximumFrames.isFinite, Double(total) <= maximumFrames,
            let capacity = AVAudioFrameCount(exactly: total)
        else { return nil }
        if nonEmpty.count == 1 { return first }
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        output.frameLength = capacity
        var destinationFrame = 0
        for buffer in nonEmpty {
            guard copyFrames(
                from: buffer, fromFrame: 0, to: output, toFrame: destinationFrame,
                count: Int(buffer.frameLength))
            else { return nil }
            destinationFrame += Int(buffer.frameLength)
        }
        return output
    }

    private static func slice(of source: AVAudioPCMBuffer, from start: Int, count: Int) -> AVAudioPCMBuffer? {
        guard count > 0, start >= 0, start + count <= Int(source.frameLength),
            let copy = AVAudioPCMBuffer(pcmFormat: source.format, frameCapacity: AVAudioFrameCount(count))
        else { return nil }
        copy.frameLength = AVAudioFrameCount(count)
        guard copyFrames(from: source, fromFrame: start, to: copy, toFrame: 0, count: count) else { return nil }
        return copy
    }

    private static func copyFrames(
        from source: AVAudioPCMBuffer,
        fromFrame: Int,
        to destination: AVAudioPCMBuffer,
        toFrame: Int,
        count: Int
    ) -> Bool {
        guard count > 0, source.format == destination.format,
            fromFrame >= 0, toFrame >= 0,
            fromFrame + count <= Int(source.frameLength),
            toFrame + count <= Int(destination.frameLength)
        else { return false }
        let bytesPerFrame = Int(source.format.streamDescription.pointee.mBytesPerFrame)
        let byteCount = count * bytesPerFrame
        let sourceBuffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: source.audioBufferList))
        let destinationBuffers = UnsafeMutableAudioBufferListPointer(destination.mutableAudioBufferList)
        guard sourceBuffers.count == destinationBuffers.count else { return false }
        for index in 0..<sourceBuffers.count {
            guard let sourceData = sourceBuffers[index].mData, let destinationData = destinationBuffers[index].mData
            else { return false }
            memcpy(
                destinationData.advanced(by: toFrame * bytesPerFrame),
                sourceData.advanced(by: fromFrame * bytesPerFrame),
                byteCount)
        }
        return true
    }
}

enum CoordinatorWAVDecoder {
    static let maximumInputBytes = 32 * 1024 * 1024
    static let maximumDuration: TimeInterval = 120

    static func parse(_ data: Data) -> CoordinatorWAVHeader? {
        guard data.count <= maximumInputBytes, data.count >= 12 else { return nil }
        let base = data.startIndex
        guard String(bytes: data[base..<(base + 4)], encoding: .ascii) == "RIFF",
            String(bytes: data[(base + 8)..<(base + 12)], encoding: .ascii) == "WAVE"
        else { return nil }

        var formatTag = 0
        var channels = 0
        var sampleRate = 0
        var bits = 0
        var dataOffset: Int?
        var dataLength: Int?
        var offset = 12

        while offset + 8 <= data.count {
            let idStart = base + offset
            guard let id = String(bytes: data[idStart..<(idStart + 4)], encoding: .ascii),
                let size = readUInt32(data, at: offset + 4)
            else { break }
            let payloadStart = offset + 8
            let available = data.count - payloadStart
            if id == "fmt " {
                guard size >= 16, available >= 16,
                    let tag = readUInt16(data, at: payloadStart),
                    let channelCount = readUInt16(data, at: payloadStart + 2),
                    let rate = readUInt32(data, at: payloadStart + 4),
                    let sampleBits = readUInt16(data, at: payloadStart + 14)
                else { return nil }
                formatTag = Int(tag)
                channels = Int(channelCount)
                sampleRate = Int(rate)
                bits = Int(sampleBits)
                if formatTag == 0xFFFE {
                    guard size >= 26, available >= 26, let subFormat = readUInt16(data, at: payloadStart + 24)
                    else { return nil }
                    formatTag = Int(subFormat)
                }
            } else if id == "data" {
                dataOffset = payloadStart
                dataLength = min(Int(size), available)
                break
            }
            let advance = Int(size) + (Int(size) % 2)
            guard advance > 0 else { break }
            offset = payloadStart + advance
        }

        guard let dataOffset, let dataLength, dataLength > 0,
            formatTag == 1 || formatTag == 3,
            channels >= 1, channels <= 8,
            sampleRate >= 8_000, sampleRate <= 192_000,
            bits == 8 || bits == 16 || bits == 24 || bits == 32,
            !(formatTag == 3 && bits != 32)
        else { return nil }

        return CoordinatorWAVHeader(
            sampleRate: Double(sampleRate),
            channels: channels,
            bitsPerSample: bits,
            formatTag: formatTag,
            dataOffset: dataOffset,
            dataLength: dataLength)
    }

    static func buffers(from data: Data, outputFormat: AVAudioFormat) -> [AVAudioPCMBuffer]? {
        guard outputFormat.sampleRate > 0, outputFormat.sampleRate <= 192_000, outputFormat.channelCount > 0,
            let maximumOutputFrames = CoordinatorAudioBufferConverter.maximumOutputFrames(
                for: outputFormat, duration: maximumDuration)
        else { return nil }
        guard data.count <= maximumInputBytes, let header = parse(data) else { return nil }
        let bytesPerSample = header.bitsPerSample / 8
        let frameBytes = bytesPerSample * header.channels
        guard frameBytes > 0, header.dataOffset <= data.count else { return nil }
        let available = min(header.dataLength, data.count - header.dataOffset)
        let frameCount = available / frameBytes
        guard frameCount > 0 else { return nil }
        guard Double(frameCount) / header.sampleRate <= maximumDuration else { return nil }
        let expectedOutputFrames = Double(frameCount) * outputFormat.sampleRate / header.sampleRate
        guard expectedOutputFrames.isFinite,
            expectedOutputFrames > 0,
            expectedOutputFrames <= Double(maximumOutputFrames),
            expectedOutputFrames <= Double(UInt32.max - 1)
        else { return nil }
        guard let sourceFrames = AVAudioFrameCount(exactly: frameCount),
            let sourceFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: header.sampleRate,
                channels: AVAudioChannelCount(header.channels),
                interleaved: false),
            let source = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: sourceFrames)
        else { return nil }
        source.frameLength = sourceFrames
        guard let channelData = source.floatChannelData else { return nil }

        let payloadStart = data.startIndex + header.dataOffset
        let payloadEnd = payloadStart + frameCount * frameBytes
        data[payloadStart..<payloadEnd].withUnsafeBytes { raw in
            var byteOffset = 0
            for frame in 0..<frameCount {
                for channel in 0..<header.channels {
                    channelData[channel][frame] = decodeSample(
                        raw: raw, at: byteOffset, bits: header.bitsPerSample, isFloat: header.formatTag == 3)
                    byteOffset += bytesPerSample
                }
            }
        }

        guard let converted = CoordinatorAudioBufferConverter.convert(
            source, to: outputFormat, maximumOutputFrames: maximumOutputFrames)
        else { return nil }
        return [converted]
    }

    private static func decodeSample(raw: UnsafeRawBufferPointer, at offset: Int, bits: Int, isFloat: Bool) -> Float {
        switch (bits, isFloat) {
        case (16, _):
            let value = Int16(bitPattern: UInt16(raw[offset]) | (UInt16(raw[offset + 1]) << 8))
            return Float(value) / 32_768
        case (8, _):
            return (Float(raw[offset]) - 128) / 128
        case (24, _):
            var value = Int32(raw[offset])
                | (Int32(raw[offset + 1]) << 8)
                | (Int32(raw[offset + 2]) << 16)
            if value & 0x80_0000 != 0 { value |= ~0xFF_FFFF }
            return Float(value) / 8_388_608
        case (32, _):
            let bits = UInt32(raw[offset])
                | (UInt32(raw[offset + 1]) << 8)
                | (UInt32(raw[offset + 2]) << 16)
                | (UInt32(raw[offset + 3]) << 24)
            if isFloat {
                let value = Float(bitPattern: bits)
                return value.isFinite ? min(1, max(-1, value)) : 0
            }
            return Float(Int32(bitPattern: bits)) / 2_147_483_648
        default:
            return 0
        }
    }

    private static func readUInt16(_ data: Data, at offset: Int) -> UInt16? {
        guard offset >= 0, offset + 2 <= data.count else { return nil }
        let base = data.startIndex + offset
        return UInt16(data[base]) | (UInt16(data[base + 1]) << 8)
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= data.count else { return nil }
        let base = data.startIndex + offset
        return UInt32(data[base])
            | (UInt32(data[base + 1]) << 8)
            | (UInt32(data[base + 2]) << 16)
            | (UInt32(data[base + 3]) << 24)
    }
}

// MARK: - Speech queue

/// Plays synthesized sentences strictly in sentence order, regardless of the
/// order Studio WAVs arrive, with a synthesizer fallback for missing or
/// malformed WAVs.
@MainActor
final class CoordinatorSpeechQueue {
    private struct Sentence: Sendable {
        let index: Int
        let text: String
        let wavData: Data?
    }

    var engine: (any CoordinatorAudioEngineProtocol)?
    private let synthesizer: any CoordinatorSpeechSynthesizerProtocol

    static let synthesisFailureMessage = String(localized: "Speech synthesis failed.")
    static let playbackFailureMessage = String(localized: "Audio playback failed.")

    var onSpeechStarted: (() -> Void)?
    var onSentenceStarted: ((_ index: Int, _ duration: TimeInterval) -> Void)?
    var onSpeechFinished: (() -> Void)?
    var onPlaybackLevel: ((Double) -> Void)?
    var onError: ((String) -> Void)?

    private(set) var isSpeaking = false

    private var pending: [Int: Sentence] = [:]
    private var nextIndex = 0
    private var finishRequested = false
    private var generation = 0
    private var drainTask: Task<Void, Never>?
    private var prefetchTask: (index: Int, task: Task<[AVAudioPCMBuffer], Never>)?
    private var meterTask: Task<Void, Never>?
    private var activeTicket: PlaybackTicket?

    init(
        engine: (any CoordinatorAudioEngineProtocol)? = nil,
        synthesizer: any CoordinatorSpeechSynthesizerProtocol = CoordinatorSystemSpeechSynthesizer()
    ) {
        self.engine = engine
        self.synthesizer = synthesizer
    }

    func enqueue(index: Int, text: String, wavData: Data?) {
        pending[index] = Sentence(index: index, text: text, wavData: wavData)
        if !isSpeaking {
            finishRequested = false
            isSpeaking = true
            onSpeechStarted?()
        }
        startDrainIfNeeded()
        maybeStartPrefetch(generation: generation)
    }

    func finish() {
        finishRequested = true
        if drainTask == nil {
            if pending.isEmpty {
                finishIfDrained()
            } else {
                startDrainIfNeeded()
            }
        }
    }

    func cancelAll() {
        generation += 1
        drainTask?.cancel()
        drainTask = nil
        cancelPrefetch()
        stopPlaybackMetering()
        pending.removeAll()
        finishRequested = false
        nextIndex = 0
        activeTicket?.finish()
        activeTicket = nil
        engine?.stopPlayback()
        synthesizer.cancel()
        if isSpeaking {
            isSpeaking = false
            onSpeechFinished?()
        }
    }

    func replaceEngine(_ newEngine: (any CoordinatorAudioEngineProtocol)?) {
        engine = newEngine
        activeTicket?.finish()
        activeTicket = nil
    }

    func playEarcon(_ kind: CoordinatorEarconKind, completion: @escaping @Sendable () -> Void) {
        guard let engine, let format = engine.outputFormat ?? VoicePCM.format,
            let buffer = CoordinatorEarcon.buffer(for: kind, format: format)
        else {
            onError?(Self.playbackFailureMessage)
            completion()
            return
        }
        do {
            try engine.scheduleBuffer(buffer, completion: completion)
        } catch {
            onError?(Self.playbackFailureMessage)
            completion()
        }
    }

    private func startDrainIfNeeded() {
        guard drainTask == nil else { return }
        let gen = generation
        drainTask = Task { @MainActor [weak self] in
            await self?.drain(generation: gen)
        }
    }

    private func drain(generation gen: Int) async {
        defer {
            if gen == generation {
                cancelPrefetch()
                drainTask = nil
                finishIfDrained()
            }
        }
        while gen == generation {
            guard let sentence = takeNextSentence() else { return }
            let buffers: [AVAudioPCMBuffer]
            if let prefetched = prefetchTask, prefetched.index == sentence.index {
                prefetchTask = nil
                buffers = await prefetched.task.value
            } else {
                cancelPrefetch()
                buffers = await prepare(sentence, generation: gen)
            }
            guard gen == generation else { return }
            // Overlap synthesis/conversion of the next sentence with playback of this one
            // so AVAudioPlayerNode does not stall between sentences.
            maybeStartPrefetch(generation: gen)
            let totalDuration = buffers.reduce(0.0) { partial, buffer in
                let rate = buffer.format.sampleRate
                guard rate > 0 else { return partial }
                return partial + Double(buffer.frameLength) / rate
            }
            onSentenceStarted?(sentence.index, totalDuration)
            for buffer in buffers {
                guard gen == generation else { return }
                let scheduled = await scheduleAndWait(buffer)
                guard gen == generation else { return }
                if !scheduled { break }
            }
        }
    }

    private func peekNextSentence() -> Sentence? {
        if let sentence = pending[nextIndex] {
            return sentence
        }
        if finishRequested, let key = pending.keys.min() {
            return pending[key]
        }
        return nil
    }

    private func maybeStartPrefetch(generation gen: Int) {
        guard gen == generation, drainTask != nil else { return }
        guard let next = peekNextSentence() else { return }
        if prefetchTask?.index == next.index { return }
        cancelPrefetch()
        let task = Task { @MainActor [weak self] () -> [AVAudioPCMBuffer] in
            guard let self, gen == self.generation else { return [] }
            return await self.prepare(next, generation: gen)
        }
        prefetchTask = (index: next.index, task: task)
    }

    private func cancelPrefetch() {
        prefetchTask?.task.cancel()
        prefetchTask = nil
    }

    private func takeNextSentence() -> Sentence? {
        if let sentence = pending.removeValue(forKey: nextIndex) {
            nextIndex += 1
            return sentence
        }
        if finishRequested, let key = pending.keys.min() {
            nextIndex = key + 1
            return pending.removeValue(forKey: key)
        }
        return nil
    }

    private func prepare(_ sentence: Sentence, generation gen: Int) async -> [AVAudioPCMBuffer] {
        guard let targetFormat = engine?.outputFormat ?? VoicePCM.format else {
            onError?(Self.playbackFailureMessage)
            return []
        }
        if let wavData = sentence.wavData, !wavData.isEmpty {
            let buffers = await Task.detached(priority: .userInitiated) {
                CoordinatorWAVDecoder.buffers(from: wavData, outputFormat: targetFormat)
            }.value
            if let buffers, !buffers.isEmpty {
                return buffers
            }
        }
        guard gen == generation else { return [] }
        let synthesized: [AVAudioPCMBuffer]
        do {
            synthesized = try await synthesizer.synthesizeBuffers(for: sentence.text)
        } catch {
            guard gen == generation else { return [] }
            onError?(Self.synthesisFailureMessage)
            return []
        }
        guard gen == generation else { return [] }
        guard let maximumOutputFrames = CoordinatorAudioBufferConverter.maximumOutputFrames(
            for: targetFormat, duration: CoordinatorWAVDecoder.maximumDuration)
        else {
            onError?(Self.playbackFailureMessage)
            return []
        }
        let nonEmpty = synthesized.filter { $0.frameLength > 0 }
        guard !nonEmpty.isEmpty else { return [] }
        let transfer = AudioBufferTransfer(buffers: nonEmpty, format: targetFormat)
        let converted = await Task.detached(priority: .userInitiated) { () -> AVAudioPCMBuffer? in
            if let concatenated = CoordinatorAudioBufferConverter.concatenate(
                transfer.buffers, maximumDuration: CoordinatorWAVDecoder.maximumDuration),
                let resampled = CoordinatorAudioBufferConverter.convert(
                    concatenated, to: transfer.format, maximumOutputFrames: maximumOutputFrames)
            {
                return resampled
            }
            let convertedBuffers = transfer.buffers.compactMap {
                CoordinatorAudioBufferConverter.convert($0, to: transfer.format, maximumOutputFrames: maximumOutputFrames)
            }
            guard convertedBuffers.count == transfer.buffers.count else { return nil }
            return CoordinatorAudioBufferConverter.concatenate(
                convertedBuffers, maximumDuration: CoordinatorWAVDecoder.maximumDuration)
        }.value
        guard let converted else {
            onError?(Self.playbackFailureMessage)
            return []
        }
        return [converted]
    }

    private func scheduleAndWait(_ buffer: AVAudioPCMBuffer) async -> Bool {
        guard let engine else {
            onError?(Self.playbackFailureMessage)
            return false
        }
        startPlaybackMetering(for: buffer)
        let ticket = PlaybackTicket()
        activeTicket = ticket
        var failed = false
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            ticket.setContinuation(continuation)
            do {
                try engine.scheduleBuffer(buffer) {
                    Task { @MainActor in ticket.finish() }
                }
            } catch {
                failed = true
                ticket.finish()
            }
        }
        stopPlaybackMetering()
        if activeTicket === ticket {
            activeTicket = nil
        }
        if failed {
            onError?(Self.playbackFailureMessage)
            return false
        }
        return true
    }

    private func startPlaybackMetering(for buffer: AVAudioPCMBuffer) {
        meterTask?.cancel()
        guard onPlaybackLevel != nil else { return }
        let levels = Self.envelopeLevels(of: buffer, sliceDuration: 0.06)
        guard !levels.isEmpty else { return }
        meterTask = Task { @MainActor [weak self] in
            for level in levels {
                guard !Task.isCancelled, let self else { return }
                self.onPlaybackLevel?(level)
                try? await Task.sleep(for: .milliseconds(60))
            }
            guard !Task.isCancelled, let self else { return }
            self.onPlaybackLevel?(0)
        }
    }

    private func stopPlaybackMetering() {
        meterTask?.cancel()
        meterTask = nil
        onPlaybackLevel?(0)
    }

    private static func envelopeLevels(of buffer: AVAudioPCMBuffer, sliceDuration: TimeInterval) -> [Double] {
        let totalFrames = Int(buffer.frameLength)
        let sampleRate = buffer.format.sampleRate
        guard totalFrames > 0, sampleRate > 0, let channelData = buffer.floatChannelData else { return [] }
        let framesPerSlice = max(1, Int(sampleRate * sliceDuration))
        let channel = channelData[0]
        var levels: [Double] = []
        levels.reserveCapacity((totalFrames + framesPerSlice - 1) / framesPerSlice)
        var start = 0
        while start < totalFrames {
            let end = min(totalFrames, start + framesPerSlice)
            var sum = 0.0
            let strideStep = max(1, (end - start) / 128)
            var count = 0
            var idx = start
            while idx < end {
                let sample = Double(channel[idx])
                sum += sample * sample
                count += 1
                idx += strideStep
            }
            let rms = count > 0 ? sqrt(sum / Double(count)) : 0
            let decibels = rms > 0 ? Float(20 * log10(rms)) : -160
            levels.append(SystemVoiceRecorder.level(decibels: decibels))
            start = end
        }
        return levels
    }

    private func finishIfDrained() {
        guard finishRequested, pending.isEmpty, drainTask == nil else { return }
        finishRequested = false
        nextIndex = 0
        stopPlaybackMetering()
        if isSpeaking {
            isSpeaking = false
            onSpeechFinished?()
        }
    }
}

/// One-shot ownership transfer for immutable audio buffers into a detached
/// conversion task without blocking `@MainActor`.
private struct AudioBufferTransfer: @unchecked Sendable {
    let buffers: [AVAudioPCMBuffer]
    let format: AVAudioFormat
}

/// Resumes exactly once, whether the engine completes a buffer, fails to
/// schedule it, or barge-in cancels it.
@MainActor
private final class PlaybackTicket {
    private var continuation: CheckedContinuation<Void, Never>?
    private var isFinished = false

    func setContinuation(_ continuation: CheckedContinuation<Void, Never>) {
        if isFinished {
            continuation.resume()
            return
        }
        self.continuation = continuation
    }

    func finish() {
        guard !isFinished else { return }
        isFinished = true
        continuation?.resume()
        continuation = nil
    }
}

// MARK: - Earcons

enum CoordinatorEarcon {
    static func buffer(for kind: CoordinatorEarconKind, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let samples = samples(for: kind, sampleRate: format.sampleRate)
        guard !samples.isEmpty else { return nil }

        if format.commonFormat == .pcmFormatFloat32,
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))
        {
            buffer.frameLength = AVAudioFrameCount(samples.count)
            guard let channelData = buffer.floatChannelData else { return nil }
            let channels = Int(format.channelCount)
            if format.isInterleaved {
                let pointer = channelData[0]
                for frame in 0..<samples.count {
                    for channel in 0..<channels {
                        pointer[frame * channels + channel] = samples[frame]
                    }
                }
            } else {
                for channel in 0..<channels {
                    for frame in 0..<samples.count {
                        channelData[channel][frame] = samples[frame]
                    }
                }
            }
            return buffer
        }

        guard let monoFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate, channels: 1, interleaved: false),
            let source = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: AVAudioFrameCount(samples.count)),
            let channel = source.floatChannelData?[0]
        else { return nil }
        source.frameLength = AVAudioFrameCount(samples.count)
        for frame in 0..<samples.count {
            channel[frame] = samples[frame]
        }
        return CoordinatorAudioBufferConverter.convert(source, to: format)
    }

    private static func samples(for kind: CoordinatorEarconKind, sampleRate: Double) -> [Float] {
        struct Note {
            let frequency: Double
            let startOffset: Double
            let duration: Double
            let amplitude: Double
            let shimmer: Double
        }

        // Gentle space-age harmonic chimes: warm fundamentals, soft fifth/octave
        // shimmer, smooth cosine attack, and long exponential decay.
        let notes: [Note]
        let totalDuration: Double
        switch kind {
        case .listeningStart:
            // Soft rising glass-harp interval (D5 -> A5)
            notes = [
                Note(frequency: 587.33, startOffset: 0.0, duration: 0.22, amplitude: 0.065, shimmer: 0.18),
                Note(frequency: 880.00, startOffset: 0.075, duration: 0.26, amplitude: 0.055, shimmer: 0.22),
            ]
            totalDuration = 0.34
        case .thinkingTick:
            // Whisper-quiet warm sonar pulse (E4 + subtle octave)
            notes = [
                Note(frequency: 329.63, startOffset: 0.0, duration: 0.20, amplitude: 0.038, shimmer: 0.14),
                Note(frequency: 493.88, startOffset: 0.03, duration: 0.18, amplitude: 0.020, shimmer: 0.08),
            ]
            totalDuration = 0.22
        case .proactiveChime:
            // Airy floating major-ninth chord swell (F4 -> C5 -> G5)
            notes = [
                Note(frequency: 349.23, startOffset: 0.0, duration: 0.36, amplitude: 0.055, shimmer: 0.12),
                Note(frequency: 523.25, startOffset: 0.065, duration: 0.34, amplitude: 0.048, shimmer: 0.16),
                Note(frequency: 783.99, startOffset: 0.13, duration: 0.32, amplitude: 0.034, shimmer: 0.20),
            ]
            totalDuration = 0.46
        case .confirmPrompt:
            // Calm velvety descending fifth (G4 -> D4)
            notes = [
                Note(frequency: 392.00, startOffset: 0.0, duration: 0.24, amplitude: 0.060, shimmer: 0.14),
                Note(frequency: 293.66, startOffset: 0.095, duration: 0.28, amplitude: 0.052, shimmer: 0.10),
            ]
            totalDuration = 0.38
        }

        let totalFrames = max(1, Int(totalDuration * sampleRate))
        var output = [Float](repeating: 0, count: totalFrames)
        let twoPi = 2.0 * Double.pi
        for note in notes {
            let startFrame = max(0, Int(note.startOffset * sampleRate))
            let noteFrames = max(1, Int(note.duration * sampleRate))
            let attackFrames = max(1, Int(0.018 * sampleRate))
            let endFrame = min(totalFrames, startFrame + noteFrames)
            for frame in startFrame..<endFrame {
                let local = frame - startFrame
                let t = Double(local) / sampleRate
                let progress = Double(local) / Double(noteFrames)
                let attack = local < attackFrames
                    ? 0.5 * (1.0 - cos(Double.pi * Double(local) / Double(attackFrames)))
                    : 1.0
                let decay = exp(-progress * 4.2) * (1.0 - progress * progress)
                let env = attack * decay
                let fundamental = sin(twoPi * note.frequency * t)
                let octave = sin(twoPi * note.frequency * 2.0 * t) * note.shimmer
                let air = sin(twoPi * note.frequency * 3.002 * t) * (note.shimmer * 0.28)
                output[frame] += Float((fundamental + octave + air) * note.amplitude * env)
            }
        }
        return output
    }
}

// MARK: - Live speech synthesizer

/// Renders text through `AVSpeechSynthesizer.write` into PCM buffers so the
/// caller schedules them on the same `AVAudioPlayerNode` as Studio WAVs.
@MainActor
final class CoordinatorSystemSpeechSynthesizer: CoordinatorSpeechSynthesizerProtocol {
    private let synthesizer = AVSpeechSynthesizer()

    func synthesizeBuffers(for text: String) async throws -> [AVAudioPCMBuffer] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        try Task.checkCancellation()
        let state = SynthesisState()
        let synthesizer = self.synthesizer
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                state.setContinuation(continuation)
                let utterance = AVSpeechUtterance(string: trimmed)
                utterance.rate = AVSpeechUtteranceDefaultSpeechRate
                synthesizer.write(utterance) { buffer in
                    guard let pcm = buffer as? AVAudioPCMBuffer else { return }
                    if pcm.frameLength == 0 {
                        state.finish()
                    } else if let copy = pcm.copy() as? AVAudioPCMBuffer {
                        state.append(copy)
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.synthesizer.stopSpeaking(at: .immediate)
            }
            state.cancel()
        }
    }

    func cancel() {
        synthesizer.stopSpeaking(at: .immediate)
    }
}

private final class SynthesisState: Sendable {
    private struct State {
        var buffers: [AVAudioPCMBuffer] = []
        var continuation: CheckedContinuation<[AVAudioPCMBuffer], any Error>?
        var isFinished = false
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    func setContinuation(_ continuation: CheckedContinuation<[AVAudioPCMBuffer], any Error>) {
        let alreadyFinished = state.withLockUnchecked { state -> Bool in
            if state.isFinished { return true }
            state.continuation = continuation
            return false
        }
        if alreadyFinished {
            continuation.resume(throwing: CancellationError())
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        state.withLockUnchecked { state in
            if !state.isFinished {
                state.buffers.append(buffer)
            }
        }
    }

    func finish() {
        let result = state.withLockUnchecked { state
            -> (buffers: [AVAudioPCMBuffer], continuation: CheckedContinuation<[AVAudioPCMBuffer], any Error>?) in
            guard !state.isFinished else { return ([], nil) }
            state.isFinished = true
            let buffers = state.buffers
            state.buffers = []
            let continuation = state.continuation
            state.continuation = nil
            return (buffers, continuation)
        }
        result.continuation?.resume(returning: result.buffers)
    }

    func cancel() {
        let continuation = state.withLockUnchecked { state -> CheckedContinuation<[AVAudioPCMBuffer], any Error>? in
            guard !state.isFinished else { return nil }
            state.isFinished = true
            state.buffers = []
            let continuation = state.continuation
            state.continuation = nil
            return continuation
        }
        continuation?.resume(throwing: CancellationError())
    }
}
