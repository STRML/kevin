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

    let surfaceID: String
    private let write: @MainActor (Input) async throws -> Void
    private let release: @MainActor () async -> Void
    private let input = TerminalAttachInputQueue()
    private var encoder = CmuxGridEncoder()
    private var pendingGrid: CmuxGrid?
    private var reader: CheckedContinuation<Data?, any Error>?
    private var inputTask: Task<Void, Never>?
    private var closed = false
    private var failure: (any Error)?
    private var released = false
    private var visible = true
    private var size: (Int, Int)?
    private var claimedSize = false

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
            if visible { input.resize(cols: columns, rows: rows) }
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
            sizeOwnership: TerminalSizeOwnership(
                take: { await self.takeSize() }, fit: { await self.takeSize() }, opened: { nil },
                viewerLeft: { [input] in input.perform { try await self.leaveView() } }),
            ender: { await self.end() })
    }

    private func type(_ bytes: Data) async throws {
        for item in TmuxKeyReader.read(bytes) {
            switch item {
            case .text(let text): try await send(.text(text))
            case .paste(let text): try await send(.paste(text))
            case .key(let key): try await send(.key(Self.keyName(key.name)))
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
        let names = ["BTab": "shift-tab", "BSpace": "backspace", "DC": "delete", "IC": "insert",
                     "PPage": "page-up", "NPage": "page-down"]
        return (modifiers + [names[String(key)] ?? key.lowercased()]).joined(separator: "-")
    }

    private func send(_ intent: Input) async throws {
        guard !closed else { throw TerminalAttachInputError.sessionEnded }
        try await write(intent)
    }

    private func resize(_ columns: Int, _ rows: Int) async throws {
        guard columns > 0, rows > 0 else { return }
        size = (columns, rows)
        guard visible else { return }
        claimedSize = true
        try await send(.viewport(columns, rows))
    }

    private func takeSize() async -> TerminalSizeTake {
        guard !closed, let size else { return .notSent }
        visible = true
        do {
            try await resize(size.0, size.1)
            return .taken
        } catch { return .unknown }
    }

    private func leaveView() async throws {
        visible = false
        guard claimedSize else { return }
        claimedSize = false
        try await write(.clearViewport)
    }

    func receive(_ grid: CmuxGrid?) {
        guard !closed, let grid, grid.surfaceID.caseInsensitiveCompare(surfaceID) == .orderedSame else { return }
        pendingGrid = grid
        guard let reader, let paint = paint() else { return }
        self.reader = nil
        reader.resume(returning: paint)
    }

    // Only the newest full grid waits for a slow renderer. Each diff is computed
    // against the last grid the renderer actually read.
    private func paint() -> Data? {
        guard let grid = pendingGrid else { return nil }
        pendingGrid = nil
        let bytes = encoder.encode(grid).bytes
        return bytes.isEmpty ? nil : bytes
    }

    private func next() async throws -> Data? {
        try Task.checkCancellation()
        if let failure { throw failure }
        if closed { return nil }
        if let bytes = paint() { return bytes }
        guard reader == nil else { throw CancellationError() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { reader = $0 }
        } onCancel: {
            Task { @MainActor in
                self.reader?.resume(throwing: CancellationError())
                self.reader = nil
            }
        }
    }

    func finish(throwing error: (any Error)? = nil) {
        guard !closed else { return }
        closed = true
        failure = error
        input.abandon()
        inputTask?.cancel()
        inputTask = nil
        let waiting = reader
        reader = nil
        pendingGrid = nil
        if let error { waiting?.resume(throwing: error) } else { waiting?.resume(returning: nil) }
    }

    private func end() async {
        finish()
        guard !released else { return }
        released = true
        try? await leaveView()
        await release()
    }
}
