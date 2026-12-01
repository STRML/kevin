import Foundation

@MainActor
final class CmuxPaneAttach {
    enum Input: Equatable, Sendable {
        case text(String)
        case paste(String)
        case key(String)
        case viewport(Int, Int)
        case clearViewport
    }

    static var unpressableKey: TransportError {
        .hostFeatureUnavailable(feature: String(
            localized: "cmux can't press that key, so nothing after it was sent. Check the terminal, then tap Reattach."))
    }

    let surfaceID: String
    private let write: @MainActor (Input) async throws -> Void
    private let release: @MainActor () async -> Void
    private let input = TerminalAttachInputQueue()
    private var encoder = CmuxGridEncoder()
    private var pendingGrid: CmuxGrid?
    private var lastGrid: CmuxGrid?
    private var reader: CheckedContinuation<Data?, any Error>?
    private var readID: UUID?
    private let reports = AsyncStream<TerminalSizeReport>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private var report = TerminalSizeReport(owner: "other", client: "local", offersSizeTakeOver: true)
    private var lostSizeOwnership = true
    private var inputTask: Task<Void, Never>?
    private var closed = false
    private var failure: (any Error)?
    private var released = false
    private var visible = true
    private var size: (Int, Int)?
    private var claimedSize = false
    /// Whether the Host may hold a size of this view's: from the moment one is
    /// asked for until a clear is answered or another viewer takes it.
    private var sizeMayBeHeld = false
    private var sizesAsked = 0
    private var clearing: Task<Void, Never>?

    init(surfaceID: String, write: @escaping @MainActor (Input) async throws -> Void,
         release: @escaping @MainActor () async -> Void) {
        self.surfaceID = surfaceID
        self.write = write
        self.release = release
    }

    func open(columns: Int? = nil, rows: Int? = nil, visible: Bool = true) -> TerminalAttachSession {
        self.visible = visible
        if let columns, let rows {
            size = (columns, rows)
            report.local = .init(columns: columns, rows: rows)
            reports.continuation.yield(report)
        }
        inputTask = Task {
            do {
                try await input.pump(
                    write: { @Sendable bytes in try await self.type(bytes) },
                    resize: { @Sendable cols, rows in try await self.resize(cols, rows) })
            } catch {
                finish(throwing: error)
            }
        }
        return TerminalAttachSession(
            output: { AsyncThrowingStream(unfolding: { try await self.next() }) },
            input: input, inputBeginsWithOutput: true,
            paster: TerminalAttachPaster(refusal: { _ in nil }, paste: { [input] text in
                input.perform { try await self.sendPaste(text) }
            }),
            sizeReports: reports.stream,
            sizeOwnership: TerminalSizeOwnership(
                take: { await self.takeSize() }, fit: { await self.showWithoutTakingSize() },
                opened: { .notSent },
                viewerLeft: { [input] in input.perform { await self.leaveView() } }),
            ender: { await self.end() })
    }

    private func type(_ bytes: Data) async throws {
        for item in TmuxKeyReader.read(bytes) {
            switch item {
            case .text(let text): try await send(.text(text))
            case .paste(let text): try await send(.paste(text))
            case .key(let key):
                // Ends the view, so nothing typed behind the key can run a line without it.
                guard let input = Input.keystroke(Self.keyName(key.name)) else { throw Self.unpressableKey }
                try await send(input)
            case .reports: continue
            }
        }
    }

    private func sendPaste(_ text: String) async throws {
        do { try await send(.paste(text)) }
        catch { finish(throwing: error); throw error }
    }

    private static func keyName(_ name: String) -> String {
        var key = name[...]
        var modifiers: [String] = []
        while let dash = key.firstIndex(of: "-"),
              let modifier = ["C": "ctrl", "S": "shift", "M": "alt"][String(key[..<dash])] {
            modifiers.append(modifier)
            key = key[key.index(after: dash)...]
        }
        // tmux spells a shifted letter under Ctrl or Alt as its capital alone.
        if !modifiers.isEmpty, !modifiers.contains("shift"), key.count == 1, key.first?.isUppercase == true {
            modifiers.append("shift")
        }
        let names = ["BTab": "shift-tab", "BSpace": "backspace", "DC": "delete", "IC": "insert",
                     "PPage": "page-up", "NPage": "page-down"]
        return (modifiers + [names[String(key)] ?? key.lowercased()]).joined(separator: "-")
    }

    private func send(_ intent: Input) async throws {
        guard !closed else { throw TerminalAttachInputError.sessionEnded }
        switch intent {
        case .text, .paste, .key:
            if visible, lostSizeOwnership, let size { try await claim(size) }
        case .viewport, .clearViewport: break
        }
        try await write(intent)
    }

    private func resize(_ columns: Int, _ rows: Int) async throws {
        guard columns > 0, rows > 0 else { return }
        let changed = size?.0 != columns || size?.1 != rows
        size = (columns, rows)
        if changed { receive(lastGrid) }
        report.local = .init(columns: columns, rows: rows)
        reports.continuation.yield(report)
        guard visible, !lostSizeOwnership else { return }
        claimedSize = true
        report.owner = report.client
        reports.continuation.yield(report)
        let held = sizeMayBeHeld
        sizeMayBeHeld = true
        sizesAsked += 1
        do {
            try await send(.viewport(columns, rows))
        } catch TerminalAttachInputError.notSent {
            // The Host took no new size, so the next typing asks again.
            sizeMayBeHeld = held
            releaseSizeClaim()
        }
    }

    private func takeSize() async -> TerminalSizeTake {
        guard !closed, let size else { return .notSent }
        do {
            try await input.performAcknowledged { try await self.claim(size) }
            return claimedSize ? .taken : .refused
        } catch { return .unknown }
    }

    private func claim(_ size: (Int, Int)) async throws {
        clearing?.cancel()
        visible = true
        lostSizeOwnership = false
        try await resize(size.0, size.1)
    }

    private func showWithoutTakingSize() -> TerminalSizeTake {
        visible = true
        return claimedSize ? .taken : .notSent
    }

    /// Another viewer took the size.
    func lostSize() {
        sizeMayBeHeld = false
        report.takenAway += 1
        releaseSizeClaim()
    }

    private func releaseSizeClaim() {
        lostSizeOwnership = true
        claimedSize = false
        report.owner = "other"
        reports.continuation.yield(report)
    }

    private func leaveView() async {
        visible = false
        lostSizeOwnership = true
        clearing?.cancel()
        if claimedSize { releaseSizeClaim() }
        guard sizeMayBeHeld else { return }
        if await clearsSize() { return }
        // Off the input queue, so that coming back can take the size meanwhile.
        clearing = Task { [weak self] in await self?.keepClearing() }
    }

    /// False when the Host refused the clear only for now.
    private func clearsSize() async -> Bool {
        let asked = sizesAsked
        do {
            try await write(.clearViewport)
        } catch TerminalAttachInputError.notSent {
            return false
        } catch {
            // The attachment is gone; releasing it gives the size back.
            return true
        }
        if asked == sizesAsked { sizeMayBeHeld = false }
        return true
    }

    private func keepClearing() async {
        var delay = Duration.milliseconds(100)
        while (try? await Task.sleep(for: delay)) != nil, !closed, !visible, sizeMayBeHeld {
            if await clearsSize() { return }
            delay = min(delay * 2, .seconds(5))
        }
    }

    func receive(_ grid: CmuxGrid?) {
        guard !closed, let grid, grid.surfaceID.caseInsensitiveCompare(surfaceID) == .orderedSame else { return }
        let dimensions = TerminalSizeReport.Grid(columns: grid.columns, rows: grid.rows)
        if dimensions != report.server {
            report.server = dimensions
            reports.continuation.yield(report)
        }
        lastGrid = grid
        pendingGrid = grid
        guard let reader, let paint = paint() else { return }
        self.reader = nil
        readID = nil
        reader.resume(returning: paint)
    }

    // Only the newest full grid waits for a slow renderer. Each diff is computed
    // against the last grid the renderer actually read.
    private func paint() -> Data? {
        guard let grid = pendingGrid else { return nil }
        pendingGrid = nil
        let bytes = encoder.encode(grid, local: size.map { CmuxGrid.Size(columns: $0.0, rows: $0.1) }).bytes
        return bytes.isEmpty ? nil : bytes
    }

    private func next() async throws -> Data? {
        try Task.checkCancellation()
        if let failure { throw failure }
        if closed { return nil }
        if let bytes = paint() { return bytes }
        guard reader == nil else { throw CancellationError() }
        let id = UUID()
        readID = id
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { reader = $0 }
        } onCancel: {
            Task { @MainActor in
                guard self.readID == id else { return }
                self.readID = nil
                self.reader?.resume(throwing: CancellationError())
                self.reader = nil
            }
        }
    }

    func finish(throwing error: (any Error)? = nil) {
        guard !closed else { return }
        closed = true
        failure = error
        readID = nil
        reports.continuation.finish()
        input.abandon()
        inputTask?.cancel()
        inputTask = nil
        let waiting = reader
        reader = nil
        pendingGrid = nil
        lastGrid = nil
        if let error { waiting?.resume(throwing: error) } else { waiting?.resume(returning: nil) }
    }

    private func end() async {
        finish()
        guard !released else { return }
        released = true
        await leaveView()
        await release()
    }
}

extension CmuxPaneAttach.Input {
    /// How cmux types the key `name`, in the `agent.send_keys` grammar or as
    /// read from the terminal's bytes; nil when cmux has no way to.
    static func keystroke(_ name: String) -> Self? {
        switch name {
        case "space": return .text(" ")
        case "plus": return .text("+")
        default: break
        }
        if name.count == 1 { return name.unicodeScalars.allSatisfy(isTypable) ? .text(name) : nil }
        switch name.lowercased().replacingOccurrences(of: "+", with: "-") {
        // cmux presses these two as kitty sequences even to a program on a legacy keyboard.
        case "ctrl-i": return .text("\t")
        case "ctrl-m": return .text("\r")
        case "esc": return .key(CmuxKey.escape.name)
        case let wire:
            if let key = CmuxKey(named: wire) { return .key(key.name) }
            return (sequence(wire) ?? editingBytes(name.lowercased())).map { .text($0) }
        }
    }

    /// The control byte of each punctuation key that has one.
    private static let controlBytes: [Unicode.Scalar: Unicode.Scalar] = [
        "/": "\u{1F}", "_": "\u{1F}", "^": "\u{1E}", "?": "\u{7F}", "[": "\u{1B}",
    ]

    /// Ctrl and Alt over punctuation or a digit as a legacy terminal sends them:
    /// the control byte, behind Escape for Alt. cmux names none of these keys.
    private static func editingBytes(_ name: String) -> String? {
        var key = Substring(name)
        var held: Set<String> = []
        while let modifier = ["ctrl", "alt"].first(where: { key.hasPrefix($0 + "-") || key.hasPrefix($0 + "+") }) {
            guard held.insert(modifier).inserted else { return nil }
            key = key.dropFirst(modifier.count + 1)
        }
        guard !held.isEmpty, key.unicodeScalars.count == 1, var typed = key.unicodeScalars.first,
              typed.value > 0x20, typed.value < 0x7F, !typed.properties.isAlphabetic else { return nil }
        if held.contains("ctrl") {
            guard let byte = controlBytes[typed] else { return nil }
            typed = byte
        }
        return (held.contains("alt") ? "\u{1B}" : "") + String(typed)
    }

    /// Keys cmux names none for, or none with a modifier held.
    private static let sequencedKeys: Set<String> = Set((1...12).map { "f\($0)" })
        .union(["home", "end", "pageup", "pagedown", "insert"])

    /// The bytes a legacy terminal sends for such a key, which cmux passes on
    /// to the program as they are.
    private static func sequence(_ wire: String) -> String? {
        let spec = wire.replacingOccurrences(of: "page-", with: "page").replacingOccurrences(of: "-", with: "+")
        guard let key = spec.split(separator: "+").last, sequencedKeys.contains(String(key)),
              let bytes = TerminalKeyEncoder.encode(spec, modes: TerminalModeTracker()) else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func isTypable(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .lineSeparator, .paragraphSeparator: false
        default: true
        }
    }

    func command(_ attachment: CmuxAttachment) throws -> CmuxCommand {
        switch self {
        case .text(let text): return .input(attachment, text: text, paste: false)
        case .paste(let text): return .input(attachment, text: text, paste: true)
        case .viewport(let cols, let rows): return .viewport(attachment, columns: cols, rows: rows)
        case .clearViewport: return .clearViewport(attachment)
        case .key(let name):
            guard let key = CmuxKey(named: name) else { throw TerminalAttachInputError.notSent }
            return .key(attachment, key)
        }
    }
}
