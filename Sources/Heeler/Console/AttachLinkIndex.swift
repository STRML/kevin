import Foundation
import Observation

/// One exact HTTP(S) target observed during the current Attach.
struct AttachLink: Identifiable, Equatable {
    let target: String
    let url: URL

    var id: String { target }
    var host: String { url.host ?? "" }
}

@MainActor
@Observable
final class AttachLinkIndex {
    private enum StreamCommand: Sendable {
        case chunk(Data, generation: UInt64)
        case finish(generation: UInt64)
        case reset(generation: UInt64)
    }

    private static let maximumLinkCount = 20

    private(set) var links: [AttachLink] = []

    @ObservationIgnored private var streamObservedTargets: Set<String> = []
    @ObservationIgnored private var viewportOnlyTargets: Set<String> = []
    @ObservationIgnored private var streamGeneration: UInt64 = 0
    @ObservationIgnored private let streamContinuation: AsyncStream<StreamCommand>.Continuation
    @ObservationIgnored private var pendingStream: AsyncStream<StreamCommand>?

    init() {
        let (stream, continuation) = AsyncStream.makeStream(of: StreamCommand.self)
        pendingStream = stream
        streamContinuation = continuation
    }

    deinit {
        streamContinuation.finish()
    }

    func receive(_ data: Data) {
        guard !data.isEmpty else { return }
        startStreamWorkerIfNeeded()
        streamContinuation.yield(.chunk(data, generation: streamGeneration))
    }

    private var lastViewportText: String?

    func receiveViewportText(_ text: String) {
        guard text != lastViewportText else { return }
        lastViewportText = text
        scanViewportText(text)
    }

    private struct ViewportWrapSuspect {
        let lineStart: Int
        let rawLineEnd: Int
        let trimmedEnd: Int
        let nextLineStart: Int
    }

    private func scanViewportText(_ text: String) {
        guard !text.isEmpty else { return }
        var contiguous = text
        if contiguous.utf8.withContiguousStorageIfAvailable({ _ in true }) == nil {
            contiguous.makeContiguousUTF8()
        }

        enum FastScanOutcome {
            case needsFullScanner
            case completed(targets: [String], needsWrappedScan: Bool)
        }

        let outcome: FastScanOutcome = contiguous.utf8.withContiguousStorageIfAvailable { buf -> FastScanOutcome in
            guard let base = buf.baseAddress else {
                return .completed(targets: [], needsWrappedScan: false)
            }
            let count = buf.count
            var ranges: [(Int, Int)] = []
            var wrapSuspects: [ViewportWrapSuspect] = []
            var lineStart = 0
            var lineHasNonASCII = false
            var maxASCIILineLen = 0
            var lastURLRawEnd = -1
            var i = 0

            while i < count {
                let b = base[i]
                if b < 0x80 {
                    if b == 0x0A {
                        let rawLineEnd = (i > lineStart && base[i - 1] == 0x0D) ? (i - 1) : i
                        if !lineHasNonASCII {
                            let len = rawLineEnd - lineStart
                            if len > maxASCIILineLen {
                                maxASCIILineLen = len
                            }
                        }
                        var trimmedEnd = rawLineEnd
                        while trimmedEnd > lineStart {
                            let tb = base[trimmedEnd - 1]
                            if tb == 0x20 || tb == 0x09 {
                                trimmedEnd -= 1
                            } else {
                                break
                            }
                        }
                        if trimmedEnd > lineStart,
                           lastURLRawEnd >= trimmedEnd
                            || Self.endsWithSchemePrefix(base, lineStart: lineStart, trimmedEnd: trimmedEnd)
                        {
                            wrapSuspects.append(ViewportWrapSuspect(
                                lineStart: lineStart,
                                rawLineEnd: rawLineEnd,
                                trimmedEnd: trimmedEnd,
                                nextLineStart: i + 1))
                        }
                        lineStart = i + 1
                        lineHasNonASCII = false
                        lastURLRawEnd = -1
                        i += 1
                        continue
                    }
                    if b == 0x1B {
                        return .needsFullScanner
                    }
                    if b == 0x2F, i >= 6, base[i - 1] == 0x2F, base[i - 2] == 0x3A {
                        let schemeStart: Int?
                        if i >= 7,
                           (base[i - 7] | 0x20) == 0x68,
                           (base[i - 6] | 0x20) == 0x74,
                           (base[i - 5] | 0x20) == 0x74,
                           (base[i - 4] | 0x20) == 0x70,
                           (base[i - 3] | 0x20) == 0x73
                        {
                            schemeStart = i - 7
                        } else if (base[i - 6] | 0x20) == 0x68,
                                  (base[i - 5] | 0x20) == 0x74,
                                  (base[i - 4] | 0x20) == 0x74,
                                  (base[i - 3] | 0x20) == 0x70
                        {
                            schemeStart = i - 6
                        } else {
                            schemeStart = nil
                        }

                        if let start = schemeStart {
                            var end = i + 1
                            while end < count {
                                let cb = base[end]
                                if cb < 0x80 {
                                    if cb == 0x1B {
                                        return .needsFullScanner
                                    }
                                    if PlainAttachLinkScanner.isBoundary(cb) {
                                        break
                                    }
                                    end += 1
                                } else {
                                    lineHasNonASCII = true
                                    guard let advance = Self.validUTF8SequenceLength(base, at: end, count: count) else {
                                        if cb <= 0x9F {
                                            return .needsFullScanner
                                        }
                                        end += 1
                                        continue
                                    }
                                    end += advance
                                }
                            }
                            lastURLRawEnd = end
                            if end - start <= PlainAttachLinkScanner.maximumTargetBytes {
                                let trimmedEnd = Self.trimTrailingPunctuationEnd(base, start: start, end: end)
                                if trimmedEnd > start {
                                    ranges.append((start, trimmedEnd))
                                }
                            }
                            i = end
                            continue
                        }
                    }
                    i += 1
                } else {
                    lineHasNonASCII = true
                    guard let advance = Self.validUTF8SequenceLength(base, at: i, count: count) else {
                        if b <= 0x9F {
                            return .needsFullScanner
                        }
                        i += 1
                        continue
                    }
                    i += advance
                }
            }

            if !lineHasNonASCII, count >= lineStart {
                let rawLineEnd = (count > lineStart && base[count - 1] == 0x0D) ? (count - 1) : count
                let len = rawLineEnd - lineStart
                if len > maxASCIILineLen {
                    maxASCIILineLen = len
                }
            }

            var targets: [String] = []
            if !ranges.isEmpty {
                targets.reserveCapacity(ranges.count)
                for (start, end) in ranges {
                    targets.append(String(decoding: buf[start..<end], as: UTF8.self))
                }
            }

            var needsWrappedScan = false
            if !wrapSuspects.isEmpty {
                let minEffectiveColumns = max(1, maxASCIILineLen)
                for suspect in wrapSuspects {
                    var nextEnd = suspect.nextLineStart
                    while nextEnd < count, base[nextEnd] != 0x0A {
                        nextEnd += 1
                    }
                    if nextEnd > suspect.nextLineStart, base[nextEnd - 1] == 0x0D {
                        nextEnd -= 1
                    }
                    if Self.canPotentiallyWrapJoin(
                        base: base,
                        suspect: suspect,
                        nextLineEnd: nextEnd,
                        minEffectiveColumns: minEffectiveColumns)
                    {
                        needsWrappedScan = true
                        break
                    }
                }
            }

            return .completed(targets: targets, needsWrappedScan: needsWrappedScan)
        } ?? .needsFullScanner

        switch outcome {
        case .needsFullScanner:
            var viewportScanner = AttachLinkScanner()
            viewportScanner.receive(text.utf8) { target in
                recordViewportTarget(target)
            }
            viewportScanner.finishOutput { target in
                recordViewportTarget(target)
            }
            for target in TerminalLinkPolicy.webURLTargets(inViewportText: text) {
                recordViewportTarget(target)
            }

        case .completed(let targets, let needsWrappedScan):
            for target in targets {
                recordViewportTarget(target)
            }
            if needsWrappedScan {
                for target in TerminalLinkPolicy.webURLTargets(inViewportText: text) {
                    recordViewportTarget(target)
                }
            }
        }
    }

    private static func validUTF8SequenceLength(
        _ base: UnsafePointer<UInt8>,
        at index: Int,
        count: Int
    ) -> Int? {
        let b = base[index]
        if b >= 0xC2, b <= 0xDF {
            return (index + 1 < count && (base[index + 1] & 0xC0) == 0x80) ? 2 : nil
        }
        if b >= 0xE0, b <= 0xEF {
            return (index + 2 < count
                && (base[index + 1] & 0xC0) == 0x80
                && (base[index + 2] & 0xC0) == 0x80) ? 3 : nil
        }
        if b >= 0xF0, b <= 0xF4 {
            return (index + 3 < count
                && (base[index + 1] & 0xC0) == 0x80
                && (base[index + 2] & 0xC0) == 0x80
                && (base[index + 3] & 0xC0) == 0x80) ? 4 : nil
        }
        return nil
    }

    /// Returns true if `base[lineStart..<trimmedEnd]` ends with a non-empty proper prefix
    /// of `"http://"` or `"https://"` (case-insensitive), which could complete across a wrap.
    private static func endsWithSchemePrefix(
        _ base: UnsafePointer<UInt8>,
        lineStart: Int,
        trimmedEnd: Int
    ) -> Bool {
        let len = trimmedEnd - lineStart
        guard len > 0 else { return false }
        let last = base[trimmedEnd - 1]
        let lower = last | 0x20
        switch lower {
        case 0x68: // 'h'
            return true
        case 0x74: // 't' -> "ht" or "htt"
            if len >= 2, (base[trimmedEnd - 2] | 0x20) == 0x68 { return true }
            return len >= 3
                && (base[trimmedEnd - 2] | 0x20) == 0x74
                && (base[trimmedEnd - 3] | 0x20) == 0x68
        case 0x70: // 'p' -> "http"
            return len >= 4
                && (base[trimmedEnd - 2] | 0x20) == 0x74
                && (base[trimmedEnd - 3] | 0x20) == 0x74
                && (base[trimmedEnd - 4] | 0x20) == 0x68
        case 0x73: // 's' -> "https"
            return len >= 5
                && (base[trimmedEnd - 2] | 0x20) == 0x70
                && (base[trimmedEnd - 3] | 0x20) == 0x74
                && (base[trimmedEnd - 4] | 0x20) == 0x74
                && (base[trimmedEnd - 5] | 0x20) == 0x68
        default:
            if last == 0x3A { // ':' -> "http:" or "https:"
                if len >= 5,
                   (base[trimmedEnd - 2] | 0x20) == 0x70,
                   (base[trimmedEnd - 3] | 0x20) == 0x74,
                   (base[trimmedEnd - 4] | 0x20) == 0x74,
                   (base[trimmedEnd - 5] | 0x20) == 0x68
                {
                    return true
                }
                return len >= 6
                    && (base[trimmedEnd - 2] | 0x20) == 0x73
                    && (base[trimmedEnd - 3] | 0x20) == 0x70
                    && (base[trimmedEnd - 4] | 0x20) == 0x74
                    && (base[trimmedEnd - 5] | 0x20) == 0x74
                    && (base[trimmedEnd - 6] | 0x20) == 0x68
            }
            if last == 0x2F { // '/' -> "http:/" or "https:/"
                guard len >= 6, base[trimmedEnd - 2] == 0x3A else { return false }
                if (base[trimmedEnd - 3] | 0x20) == 0x70,
                   (base[trimmedEnd - 4] | 0x20) == 0x74,
                   (base[trimmedEnd - 5] | 0x20) == 0x74,
                   (base[trimmedEnd - 6] | 0x20) == 0x68
                {
                    return true
                }
                return len >= 7
                    && (base[trimmedEnd - 3] | 0x20) == 0x73
                    && (base[trimmedEnd - 4] | 0x20) == 0x70
                    && (base[trimmedEnd - 5] | 0x20) == 0x74
                    && (base[trimmedEnd - 6] | 0x20) == 0x74
                    && (base[trimmedEnd - 7] | 0x20) == 0x68
            }
            return false
        }
    }

    /// Conservative superset of `TerminalLinkPolicy.wrapJoinLowerPrefixCount` so we only
    /// run full multi-row wrap joining when a URL-bearing line can actually join its next line.
    private static func canPotentiallyWrapJoin(
        base: UnsafePointer<UInt8>,
        suspect: ViewportWrapSuspect,
        nextLineEnd: Int,
        minEffectiveColumns: Int
    ) -> Bool {
        let upperLen = suspect.rawLineEnd - suspect.lineStart
        let nextLen = nextLineEnd - suspect.nextLineStart
        guard upperLen > 0, nextLen > 0 else { return false }

        let upperLast = base[suspect.rawLineEnd - 1]
        let lowerFirst = base[suspect.nextLineStart]

        // 1. Standard full-width terminal soft wrap.
        if upperLen >= minEffectiveColumns,
           upperLast != 0x20, upperLast != 0x09,
           lowerFirst != 0x20, lowerFirst != 0x09
        {
            return true
        }

        // 2. Padded, indented, quoted, or box-bordered TUI wrap (` `, `|`, `>`, or UTF-8 box gutter `0xE2 ...`).
        if lowerFirst == 0x20 || lowerFirst == 0x7C || lowerFirst == 0x3E || lowerFirst == 0xE2 {
            return true
        }

        // 3. Zero-indent right-margined pure-token wrap.
        let trimmedLen = suspect.trimmedEnd - suspect.lineStart
        guard upperLen >= minEffectiveColumns
            || trimmedLen >= max(40, minEffectiveColumns - 6)
            || trimmedLen >= 60
        else {
            return false
        }
        var j = suspect.lineStart
        while j < suspect.trimmedEnd {
            let b = base[j]
            if b == 0x20 || b == 0x09 {
                return false
            }
            j += 1
        }
        return true
    }

    private static func trimTrailingPunctuationEnd(
        _ base: UnsafePointer<UInt8>,
        start: Int,
        end: Int
    ) -> Int {
        var curEnd = end
        while curEnd > start {
            let last = base[curEnd - 1]
            switch last {
            case 0x2E, 0x2C, 0x3B, 0x3A, 0x21: // '.', ',', ';', ':', '!'
                curEnd -= 1
            case 0x29, 0x5D, 0x7D: // ')', ']', '}'
                let openByte: UInt8 = last == 0x29 ? 0x28 : (last == 0x5D ? 0x5B : 0x7B)
                var openCount = 0
                var closeCount = 0
                var j = start
                while j < curEnd {
                    let b = base[j]
                    if b == openByte {
                        openCount += 1
                    } else if b == last {
                        closeCount += 1
                    }
                    j += 1
                }
                if closeCount > openCount {
                    curEnd -= 1
                } else {
                    return curEnd
                }
            default:
                return curEnd
            }
        }
        return curEnd
    }

    func finishOutput() {
        guard pendingStream == nil else { return }
        streamContinuation.yield(.finish(generation: streamGeneration))
    }

    func clear() {
        streamGeneration &+= 1
        if pendingStream == nil {
            streamContinuation.yield(.reset(generation: streamGeneration))
        }
        streamObservedTargets.removeAll(keepingCapacity: false)
        viewportOnlyTargets.removeAll(keepingCapacity: false)
        links.removeAll(keepingCapacity: false)
        lastViewportText = nil
    }

    private func startStreamWorkerIfNeeded() {
        guard let stream = pendingStream else { return }
        pendingStream = nil
        let initialGeneration = streamGeneration
        Task.detached(priority: .utility) { [weak self] in
            var scanner = AttachLinkScanner()
            var activeGeneration = initialGeneration
            for await command in stream {
                var batch: [String] = []
                let deliveryGeneration: UInt64
                switch command {
                case .reset(let generation):
                    activeGeneration = generation
                    scanner = AttachLinkScanner()
                    continue
                case .chunk(let data, let generation):
                    guard generation == activeGeneration else { continue }
                    deliveryGeneration = generation
                    scanner.receive(data) { batch.append($0) }
                case .finish(let generation):
                    guard generation == activeGeneration else { continue }
                    deliveryGeneration = generation
                    scanner.finishOutput { batch.append($0) }
                }
                guard !batch.isEmpty else { continue }
                let discovered = batch
                await MainActor.run {
                    self?.applyStreamTargets(discovered, generation: deliveryGeneration)
                }
            }
        }
    }

    private func applyStreamTargets(_ targets: [String], generation: UInt64) {
        guard generation == streamGeneration else { return }
        for target in targets {
            recordStreamTarget(target)
        }
    }

    private func recordStreamTarget(_ target: String) {
        guard let url = TerminalLinkPolicy.url(for: target) else { return }
        removeViewportOnlyPrefixes(of: target)
        guard record(target, url: url) else { return }
        streamObservedTargets.insert(target)
        viewportOnlyTargets.remove(target)
    }

    private func recordViewportTarget(_ target: String) {
        if streamObservedTargets.contains(target) || viewportOnlyTargets.contains(target) {
            return
        }
        guard let url = TerminalLinkPolicy.url(for: target) else { return }
        let targetLen = target.utf8.count
        guard
            !links.contains(where: {
                $0.target.utf8.count > targetLen && $0.target.hasPrefix(target)
            })
        else {
            return
        }
        removeViewportOnlyPrefixes(of: target)
        guard record(target, url: url, moveExistingToFront: false) else { return }
        if !streamObservedTargets.contains(target) {
            viewportOnlyTargets.insert(target)
        }
    }

    private func removeViewportOnlyPrefixes(of target: String) {
        guard !viewportOnlyTargets.isEmpty else { return }
        let targetLen = target.utf8.count
        var hasPrefixMatch = false
        for existing in viewportOnlyTargets {
            if existing.utf8.count < targetLen, target.hasPrefix(existing) {
                hasPrefixMatch = true
                break
            }
        }
        guard hasPrefixMatch else { return }
        let prefixes = viewportOnlyTargets.filter {
            $0.utf8.count < targetLen && target.hasPrefix($0)
        }
        links.removeAll { prefixes.contains($0.target) }
        viewportOnlyTargets.subtract(prefixes)
    }

    @discardableResult
    private func record(
        _ target: String,
        url: URL,
        moveExistingToFront: Bool = true
    ) -> Bool {
        if links.first?.target == target {
            return true
        }
        let isKnown = streamObservedTargets.contains(target) || viewportOnlyTargets.contains(target)
        if !moveExistingToFront, isKnown {
            return true
        }
        let link = AttachLink(target: target, url: url)
        if isKnown {
            links.removeAll { $0.target == link.target }
        }
        links.insert(link, at: 0)
        if links.count > Self.maximumLinkCount {
            for evicted in links[Self.maximumLinkCount...] {
                streamObservedTargets.remove(evicted.target)
                viewportOnlyTargets.remove(evicted.target)
            }
            links.removeLast(links.count - Self.maximumLinkCount)
        }
        return true
    }
}

private struct AttachLinkScanner: Sendable {
    private enum State: Equatable {
        case text
        case escape
        case escapeSequence
        case csi
        case osc
        case oscEscape
        case stringControl
        case stringControlEscape
    }

    private var state = State.text
    private var plain = PlainAttachLinkScanner()
    private var osc = OSC8Accumulator()
    private var isOSC8LabelActive = false
    private var utf8BytesOwed = 0

    mutating func receive(_ data: Data, record: (String) -> Void) {
        data.withUnsafeBytes { buffer in
            for byte in buffer {
                receive(byte, record: record)
            }
        }
    }

    mutating func receive(_ utf8: String.UTF8View, record: (String) -> Void) {
        let scanned = utf8.withContiguousStorageIfAvailable { buffer -> Bool in
            for byte in buffer {
                receive(byte, record: record)
            }
            return true
        }
        if scanned == nil {
            for byte in utf8 {
                receive(byte, record: record)
            }
        }
    }

    mutating func finishOutput(record: (String) -> Void) {
        if state != .text {
            finishPlainCandidate(record: record)
        } else if !isOSC8LabelActive, let target = plain.finishOutput() {
            record(target)
        }
        state = .text
        osc.reset()
        isOSC8LabelActive = false
        utf8BytesOwed = 0
    }

    private mutating func receive(_ byte: UInt8, record: (String) -> Void) {
        let continuesCharacter = continuesUTF8Character(byte)
        switch state {
        case .text:
            if continuesCharacter {
                receivePrintable(byte, record: record)
            } else {
                receiveText(byte, record: record)
            }

        case .escape:
            receiveAfterEscape(byte, record: record)

        case .escapeSequence:
            if (0x30...0x7E).contains(byte) {
                state = .text
            } else if byte == 0x1B {
                state = .escape
            }

        case .csi:
            if (0x40...0x7E).contains(byte) {
                if byte != 0x6D {
                    finishPlainCandidate(record: record)
                }
                state = .text
            } else if byte == 0x1B {
                finishPlainCandidate(record: record)
                state = .escape
            }

        case .osc:
            if byte == 0x07 || (byte == 0x9C && !continuesCharacter) {
                finishOSC(record: record)
            } else if byte == 0x1B {
                state = .oscEscape
            } else {
                osc.receive(byte)
            }

        case .oscEscape:
            if byte == 0x5C {
                finishOSC(record: record)
            } else {
                osc.invalidate()
                state = byte == 0x1B ? .oscEscape : .osc
            }

        case .stringControl:
            if byte == 0x9C, !continuesCharacter {
                state = .text
            } else if byte == 0x1B {
                state = .stringControlEscape
            }

        case .stringControlEscape:
            state = byte == 0x5C ? .text : .stringControl
        }
    }

    private mutating func receiveText(_ byte: UInt8, record: (String) -> Void) {
        switch byte {
        case 0x1B:
            state = .escape
        case 0x9B:
            state = .csi
        case 0x9D:
            osc.reset()
            state = .osc
        case 0x90, 0x98, 0x9E, 0x9F:
            finishPlainCandidate(record: record)
            state = .stringControl
        case 0x80...0x9F:
            finishPlainCandidate(record: record)
        default:
            receivePrintable(byte, record: record)
        }
    }

    private mutating func receivePrintable(_ byte: UInt8, record: (String) -> Void) {
        guard !isOSC8LabelActive else { return }
        plain.receive(byte, record: record)
    }

    /// Whether `byte` continues the UTF-8 character in progress. A lead byte
    /// starts counting the bytes its character still owes; any other byte
    /// ends the character, so a lone C1 byte stays a control.
    private mutating func continuesUTF8Character(_ byte: UInt8) -> Bool {
        if utf8BytesOwed > 0, (0x80...0xBF).contains(byte) {
            utf8BytesOwed -= 1
            return true
        }
        switch byte {
        case 0xC2...0xDF: utf8BytesOwed = 1
        case 0xE0...0xEF: utf8BytesOwed = 2
        case 0xF0...0xF4: utf8BytesOwed = 3
        default: utf8BytesOwed = 0
        }
        return false
    }

    private mutating func receiveAfterEscape(
        _ byte: UInt8,
        record: (String) -> Void
    ) {
        switch byte {
        case 0x5B:
            state = .csi
        case 0x5D:
            osc.reset()
            state = .osc
        case 0x50, 0x58, 0x5E, 0x5F:
            finishPlainCandidate(record: record)
            state = .stringControl
        case 0x20...0x2F:
            finishPlainCandidate(record: record)
            state = .escapeSequence
        default:
            finishPlainCandidate(record: record)
            state = .text
        }
    }

    private mutating func finishOSC(record: (String) -> Void) {
        defer {
            osc.reset()
            state = .text
        }
        guard let hyperlink = osc.hyperlink else {
            finishPlainCandidate(record: record)
            return
        }

        finishPlainCandidate(record: record)
        switch hyperlink {
        case .close:
            isOSC8LabelActive = false
        case .open(let target):
            isOSC8LabelActive = true
            if let target {
                record(target)
            }
        }
    }

    private mutating func finishPlainCandidate(record: (String) -> Void) {
        guard !isOSC8LabelActive, let target = plain.finishOutput() else { return }
        record(target)
    }
}

private struct OSC8Accumulator: Sendable {
    enum Hyperlink {
        case open(String?)
        case close
    }

    private enum Field: Equatable {
        case command
        case parameters
        case target
        case ignored
    }

    private enum CommandMatch: Equatable {
        case empty
        case matchedEight
        case invalid
    }

    private static let maximumTargetBytes = 32 * 1024

    private var field = Field.command
    private var commandMatch = CommandMatch.empty
    private var target = Data()
    private var isTargetOversized = false

    var hyperlink: Hyperlink? {
        guard field == .target else { return nil }
        guard !target.isEmpty else { return .close }
        guard !isTargetOversized,
            let target = String(data: target, encoding: .utf8)
        else {
            return .open(nil)
        }
        return .open(target)
    }

    mutating func receive(_ byte: UInt8) {
        switch field {
        case .command:
            if byte == 0x3B {
                field = commandMatch == .matchedEight ? .parameters : .ignored
            } else if commandMatch == .empty, byte == 0x38 {
                commandMatch = .matchedEight
            } else {
                commandMatch = .invalid
                field = .ignored
            }

        case .parameters:
            if byte == 0x3B {
                field = .target
            }

        case .target:
            guard !isTargetOversized else { return }
            guard target.count < Self.maximumTargetBytes else {
                target.removeAll(keepingCapacity: false)
                isTargetOversized = true
                return
            }
            target.append(byte)

        case .ignored:
            break
        }
    }

    mutating func invalidate() {
        field = .ignored
        commandMatch = .empty
        target.removeAll(keepingCapacity: false)
        isTargetOversized = false
    }

    mutating func reset() {
        field = .command
        commandMatch = .empty
        target.removeAll(keepingCapacity: true)
        isTargetOversized = false
    }
}

private struct PlainAttachLinkScanner: Sendable {
    static let maximumTargetBytes = 32 * 1024
    private static let httpsScheme: UInt64 = 0x6874_7470_733A_2F2F
    private static let httpScheme: UInt64 = 0x0068_7474_703A_2F2F
    private static let httpMask: UInt64 = 0x00FF_FFFF_FFFF_FFFF

    private var recentRaw: UInt64 = 0
    private var recentLower: UInt64 = 0
    private var recentCount = 0
    private var candidate: [UInt8] = []
    private var isOversized = false

    mutating func receive(_ data: Data, record: (String) -> Void) {
        data.withUnsafeBytes { buffer in
            for byte in buffer {
                receive(byte, record: record)
            }
        }
    }

    mutating func receive(_ byte: UInt8, record: (String) -> Void) {
        if Self.isBoundary(byte) {
            if let target = finishCandidate() {
                record(target)
            }
            recentRaw = 0
            recentLower = 0
            recentCount = 0
            return
        }

        if !candidate.isEmpty || isOversized {
            appendToCandidate(byte)
            return
        }

        recentRaw = (recentRaw << 8) | UInt64(byte)
        recentLower = (recentLower << 8) | UInt64(Self.lowercasedASCII(byte))
        if recentCount < 8 {
            recentCount += 1
        }
        guard byte == 0x2F else { return }
        let schemeLength: Int
        if recentCount >= 8, recentLower == Self.httpsScheme {
            schemeLength = 8
        } else if recentCount >= 7, (recentLower & Self.httpMask) == Self.httpScheme {
            schemeLength = 7
        } else {
            return
        }
        candidate.removeAll(keepingCapacity: true)
        candidate.reserveCapacity(schemeLength + 32)
        for shift in stride(from: (schemeLength - 1) * 8, through: 0, by: -8) {
            candidate.append(UInt8(truncatingIfNeeded: recentRaw >> shift))
        }
        recentRaw = 0
        recentLower = 0
        recentCount = 0
    }

    mutating func finishOutput() -> String? {
        defer {
            recentRaw = 0
            recentLower = 0
            recentCount = 0
        }
        return finishCandidate()
    }

    private mutating func appendToCandidate(_ byte: UInt8) {
        guard !isOversized else { return }
        guard candidate.count < Self.maximumTargetBytes else {
            candidate.removeAll(keepingCapacity: false)
            isOversized = true
            return
        }
        candidate.append(byte)
    }

    private mutating func finishCandidate() -> String? {
        defer {
            candidate.removeAll(keepingCapacity: true)
            isOversized = false
        }
        guard !isOversized, let text = String(bytes: candidate, encoding: .utf8) else {
            return nil
        }
        let target = Self.removingSurroundingPunctuation(from: text)
        return target.isEmpty ? nil : target
    }

    private static func lowercasedASCII(_ byte: UInt8) -> UInt8 {
        (byte >= 0x41 && byte <= 0x5A) ? (byte | 0x20) : byte
    }

    private static func isTrailingSentencePunctuation(_ character: Character) -> Bool {
        switch character {
        case ".", ",", ";", ":", "!":
            true
        default:
            false
        }
    }

    private static func removingSurroundingPunctuation(from text: String) -> String {
        var target = text
        while let last = target.last {
            if isTrailingSentencePunctuation(last) {
                target.removeLast()
                continue
            }
            let opening: Character
            switch last {
            case ")": opening = "("
            case "]": opening = "["
            case "}": opening = "{"
            default: return target
            }
            var openingCount = 0
            var closingCount = 0
            for ch in target {
                if ch == opening {
                    openingCount += 1
                } else if ch == last {
                    closingCount += 1
                }
            }
            if closingCount > openingCount {
                target.removeLast()
            } else {
                break
            }
        }
        return target
    }

    static func isBoundary(_ byte: UInt8) -> Bool {
        byte <= 0x20 || byte == 0x7F
            || byte == 0x22 || byte == 0x27
            || byte == 0x3C || byte == 0x3E
    }
}
