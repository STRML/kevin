import Foundation

@MainActor
final class CmuxPaneAttach {
    enum Input: Equatable, Sendable {
        case text(String)
        case paste(String)
        case key(String)
        case click(MouseTarget, sendBy: ContinuousClock.Instant)
        /// `take` claims the size; without it the owner's grid changes.
        case viewport(Int, Int, take: Bool = false)
        case clearViewport
        /// The wheel over a 0-based cell of the pane; positive lines are older.
        /// One not started out by `sendBy` is dropped.
        case scroll(lines: Int, column: Int, row: Int, sendBy: ContinuousClock.Instant? = nil)
    }

    struct MouseTarget: Equatable, Sendable {
        let grid: CmuxGrid
        let size: CmuxGrid.Size
        let column: Int
        let row: Int
        let acceptedInput: Int
        let epoch: Int

        func sameCell(as other: Self) -> Bool {
            guard column == other.column, row == other.row, size == other.size, epoch == other.epoch,
                  acceptedInput == other.acceptedInput, grid.renderEpoch == other.grid.renderEpoch,
                  grid.columns == other.grid.columns, grid.rows == other.grid.rows,
                  grid.activeScreen == other.grid.activeScreen else { return false }
            return grid.rowSpans.filter { $0.row == row } == other.grid.rowSpans.filter { $0.row == row }
        }
    }

    /// The first hypothesis fixes both the line being edited and the latest
    /// time to send it. Edits after that deadline start another write.
    @MainActor private final class Replacement {
        let before: String
        var after: String
        let deadline: ContinuousClock.Instant
        var tally: Int

        init(before: String, after: String, deadline: ContinuousClock.Instant, tally: Int) {
            self.before = before
            self.after = after
            self.deadline = deadline
            self.tally = tally
        }
    }

    private var replacement: Replacement?
    private(set) var inputEpoch = 0
    typealias ReadEdit = @MainActor @Sendable () async throws -> String?
    typealias WriteEdit = @MainActor (@escaping ReadEdit) async throws -> Void
    private let writeEdit: WriteEdit
    private let paneHasPendingInput: @MainActor () -> Bool

    /// A resize from a view that no longer owns the size. Nothing was sent.
    struct SizeLost: Error, Equatable {}

    static var unpressableKey: TransportError {
        .hostFeatureUnavailable(feature: String(
            localized: "cmux can't press that key, so nothing after it was sent. Check the terminal, then tap Reattach."))
    }

    /// How long the view's grid must hold before it is asked for, as on Rex.
    nonisolated static let defaultSizeSettle: Duration = .milliseconds(150)

    let surfaceID: String
    private let sizeSettle: Duration
    private let write: @MainActor (Input) async throws -> Void
    /// Carries a scroll and returns the Host's answer to it, when it gave one.
    /// `withdrawal` is set when the finger no longer wants the unit, and is read
    /// again where the unit waits to be written. A line already being written
    /// is never cut short.
    private let scroll: @MainActor (Input, _ withdrawal: CmuxCancellation) async throws -> CmuxReply?
    private let release: @MainActor () async -> Void
    /// Carries typed input, a paste or a key and returns the Host's answer, which names the screens
    /// out when it was sent.
    private let writeTyped: @MainActor (Input) async throws -> CmuxReply?
    private let input: TerminalAttachInputQueue
    private let tally: TerminalInputTally
    private struct AutoResyncKey {
        let columns: Int
        let server: TerminalSizeReport.Grid
    }

    private var lastModeList: [CmuxGrid.Mode] = []
    private var lastActiveScreen: CmuxGrid.Screen?
    private var hasEmittedInitialModeState = false
    private var pendingGrid: CmuxGrid?
    private var lastGrid: CmuxGrid?
    var onGridReceived: (@MainActor (CmuxGrid) -> Void)?
    var onFullRepaint: (@MainActor () -> Void)?
    var currentGrid: CmuxGrid? { lastGrid }
    /// The screen the renderer last read, and the pane row at its top.
    private var shown: (grid: CmuxGrid, top: Int)?
    /// Predicted echo, where the Host fences typed input and a locator reads the program's editor.
    private var prediction: CmuxPrediction?
    /// Whether the last frame carried a prediction guess.
    private var paintedGuess = false
    private var pendingFullRepaintCallback = false
    private var reader: CheckedContinuation<Void, Never>?
    private var readID: UUID?
    private let reports = AsyncStream<TerminalSizeReport>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private var report = TerminalSizeReport(owner: "other", client: "local", offersSizeTakeOver: true)
    private var inputTask: Task<Void, Never>?
    private var closed = false
    private var failure: (any Error)?
    private var released = false
    private var size: TerminalSizeReport.Grid?
    /// Whether this view sizes the terminal: from a take until it leaves, is
    /// refused, or another viewer takes it.
    private var holdsSize = false
    private var asked: TerminalSizeReport.Grid?
    private var settling: Task<Void, Never>?
    private var autoResyncTask: Task<Void, Never>?
    private var autoResyncAttempts: [AutoResyncKey] = []
    private static let maxAutoResyncAttempts = 32
    private var lastAutoResyncAt: ContinuousClock.Instant?
    var autoResyncDelay: Duration = .milliseconds(4500)
    var autoResyncCooldown: Duration = .seconds(15)
    /// Asks since the Host's grid last moved, which space them out.
    private var convergenceRetries = 0
    private static let maxConvergenceRetries = 8
    /// Asks this view has made on its own for the size it wants. The Host's grid
    /// reaching that size and leaving it again gives none back: this view asking
    /// and the Host loop nudging would otherwise answer each other for good. A
    /// size the user asks for starts over, and so does one that held for `convergedFor`.
    private var automaticAsks = 0
    private static let maxAutomaticAsks = 24
    private var convergedAt: ContinuousClock.Instant?
    private static let convergedFor: Duration = .seconds(30)
    private var openingOutcome: TerminalSizeTake?
    private var deferredOpeningFit = false
    /// Whether the Host may hold a size of this view's: from the moment one is
    /// asked for until a clear is answered or another viewer takes it.
    private var sizeMayBeHeld = false
    private var sizesAsked = 0
    private var clearing: Task<Void, Never>?
    private static let maxClearRetries = 5
    private let now: @MainActor () -> ContinuousClock.Instant
    private var wheel: CmuxWheel
    private var lastNativeScrollOlder: Bool?
    private var isScrolling = false
    private var scrollWake: Task<Void, Never>?
    private var inFlight: (id: Int, withdrawal: CmuxCancellation)?
    private var lastSequence = 0

    /// Whether input this view accepted can still reach the program.
    var hasPendingInput: Bool { input.holdsTalliedInput || isScrolling }

    init(surfaceID: String, tally: TerminalInputTally = TerminalInputTally(),
         sizeSettle: Duration = CmuxPaneAttach.defaultSizeSettle,
         now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now },
         paneHasPendingInput: @escaping @MainActor () -> Bool = { false },
         writeEdit: WriteEdit? = nil,
         write: @escaping @MainActor (Input) async throws -> Void,
         scroll: (@MainActor (Input, _ withdrawal: CmuxCancellation) async throws -> CmuxReply?)? = nil,
         typedWrite: (@MainActor (Input) async throws -> CmuxReply?)? = nil,
         predictionLocator: PredictionEngine.Locator? = nil,
         predictionProgram: (@MainActor () -> ChatProgram?)? = nil,
         isPredictable: @escaping @MainActor () -> Bool = { true },
         lastHeard: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now },
         linkStaleAfter: Duration = .seconds(7),
         predictionExpiryFloor: Duration = PredictionEngine.expiryFloor,
         release: @escaping @MainActor () async -> Void) {
        self.surfaceID = surfaceID
        self.tally = tally
        input = TerminalAttachInputQueue(tally: tally)
        self.sizeSettle = sizeSettle
        self.now = now
        self.write = write
        self.scroll = scroll ?? { input, withdrawal in
            guard !withdrawal.isCancelled else { throw TerminalAttachInputError.notSent }
            try await write(input)
            return nil
        }
        wheel = CmuxWheel(origin: now())
        self.paneHasPendingInput = paneHasPendingInput
        if let writeEdit {
            self.writeEdit = writeEdit
        } else {
            self.writeEdit = { read in
                if let text = try await read() { try await write(.text(text)) }
            }
        }
        writeTyped = typedWrite ?? { input in
            try await write(input)
            return nil
        }
        self.release = release
        prediction = predictionLocator.map { locate in
            CmuxPrediction(locate: locate, now: now, isReadable: isPredictable,
                program: predictionProgram,
                heardAt: lastHeard, staleAfter: linkStaleAfter, expiryFloor: predictionExpiryFloor,
                repaint: { [weak self] in self?.repaint() })
        }
    }

    /// `fitting` takes the size as it opens, for a view that shows the terminal.
    func open(columns: Int? = nil, rows: Int? = nil, fitting: Bool = false, openingFit: TerminalSizeTake? = nil) -> TerminalAttachSession {
        if let columns, let rows {
            let isUsable = Self.isUsableSize(columns, rows)
            if isUsable || !fitting {
                size = .init(columns: columns, rows: rows)
                openingOutcome = isUsable ? openingFit : .refused
                if openingFit == .taken, isUsable {
                    asked = size
                    holdsSize = true
                    sizeMayBeHeld = true
                    report.owner = report.client
                }
                report.local = size
                reports.continuation.yield(report)
            } else {
                deferredOpeningFit = true
                openingOutcome = .taken
            }
        }
        inputTask = Task {
            do {
                try await input.pump(
                    write: { @Sendable bytes in try await self.type(bytes) },
                    resize: { @Sendable cols, rows in await self.resize(cols, rows) },
                    scroll: { @Sendable bytes in await self.scrolled(bytes) })
            } catch {
                finish(throwing: error)
            }
        }
        // Queued before the view can leave, so a leave's clear goes out behind it.
        if fitting && openingFit == nil && !deferredOpeningFit { input.perform { await self.takeAsOpened() } }
        return TerminalAttachSession(
            output: { AsyncThrowingStream(unfolding: { try await self.next() }) },
            input: input, inputBeginsWithOutput: true,
            paster: TerminalAttachPaster(refusal: { _ in nil }, paste: { [input] text in
                input.perform(isInput: true) { try await self.sendPaste(text) }
            }),
            cmuxPane: self,
            sizeReports: reports.stream,
            sizeOwnership: TerminalSizeOwnership(
                take: { await self.takeSize(onItsOwn: false) }, fit: { await self.takeSize(onItsOwn: true) },
                opened: { fitting ? await self.openingTake() : nil },
                viewerLeft: { [input] in input.perform { await self.leaveView() } }),
            // In the queue's order, ahead of the new drag's first rows.
            scrollDragBegan: { [input] in input.perform { await self.forgetWheel() } },
            ender: { await self.end() })
    }

    var tracksMouse: Bool { lastGrid?.tracksMouse == true }
    var usesAlternateScreen: Bool { lastGrid?.activeScreen == .alternate }

    func mouseTarget(column: Int, row: Int, size local: CmuxGrid.Size, viewport: [String]) -> MouseTarget? {
        guard !closed, !paneHasPendingInput(), !paintedGuess, let shown, shown.grid == lastGrid, shown.grid.showsLiveRows,
              shown.grid.tracksMouse,
              size?.columns == local.columns, size?.rows == local.rows, viewport.count == local.rows,
              (0..<min(local.columns, shown.grid.columns)).contains(column), (0..<local.rows).contains(row),
              row + shown.top < shown.grid.rows,
              Self.matchesViewport(shown.grid, top: shown.top, size: local, viewport: viewport)
        else { return nil }
        return MouseTarget(grid: shown.grid, size: local, column: column, row: row + shown.top, acceptedInput: tally.count, epoch: inputEpoch)
    }

    /// Direct-mode mouse target validated directly against `lastGrid` without
    /// requiring a Ghostty viewport readback.
    func directMouseTarget(column: Int, row: Int, size local: CmuxGrid.Size) -> MouseTarget? {
        guard !closed, !paneHasPendingInput(), let grid = lastGrid, grid.showsLiveRows,
              grid.tracksMouse,
              size?.columns == local.columns, size?.rows == local.rows
        else { return nil }
        let top = CmuxGrid.firstRow(gridRows: grid.rows, localRows: local.rows, cursorRow: grid.cursor?.row)
        guard (0..<min(local.columns, grid.columns)).contains(column),
              (0..<local.rows).contains(row),
              row + top < grid.rows
        else { return nil }
        return MouseTarget(grid: grid, size: local, column: column, row: row + top, acceptedInput: tally.count, epoch: inputEpoch)
    }

    private static func matchesViewport(_ grid: CmuxGrid, top: Int, size local: CmuxGrid.Size, viewport: [String]) -> Bool {
        let rows = grid.rowTexts
        guard rows.count == grid.rows, viewport.count == local.rows else { return false }
        for i in 0..<local.rows {
            let gridRow = i + top
            let rawExpected = gridRow < rows.count ? rows[gridRow] : ""
            let expected = rawExpected.prefix(local.columns)
            let visible = viewport[i].prefix(local.columns)
            let trimmedExpected = expected.dropLast(expected.reversed().prefix(while: { $0 == " " }).count)
            let trimmedVisible = visible.dropLast(visible.reversed().prefix(while: { $0 == " " }).count)
            guard trimmedExpected == trimmedVisible else { return false }
        }
        return true
    }

    func click(_ target: MouseTarget) {
        guard !closed, !paintedGuess, target.grid == lastGrid, target.acceptedInput == tally.count else { return }
        let sendBy = now() + .milliseconds(200)
        input.perform(isInput: true) { try await self.deliverClick(target, sendBy: sendBy) }
    }

    private func deliverClick(_ target: MouseTarget, sendBy: ContinuousClock.Instant) async throws {
        guard now() < sendBy, acceptsQueuedClick(target) else { return }
        try await send(.click(target, sendBy: sendBy))
    }

    func acceptsQueuedClick(_ target: MouseTarget) -> Bool {
        !closed && inputEpoch == target.epoch && tally.count == target.acceptedInput + 1 && lastGrid == target.grid
            && size?.columns == target.size.columns && size?.rows == target.size.rows
    }

    func invalidateScreenInput() {
        inputEpoch &+= 1
        replacement = nil
        dropWheel()
    }

    /// A local, unmarked suffix edit. Adjacent rewrites share a FIFO slot;
    /// a key, paste, click or another view's input separates them.
    func replaceText(from before: String, to after: String, starting: Bool) -> Bool {
        guard !closed, after.unicodeScalars.allSatisfy({ $0.properties.generalCategory != .control }) else { return false }
        prediction?.reset()
        let instant = ContinuousClock.now
        if let replacement, instant < replacement.deadline, replacement.tally == tally.count, replacement.after == before {
            replacement.after = after
            tally.add()
            replacement.tally = tally.count
            return true
        }
        guard starting else { return false }
        let group = Replacement(before: before, after: after, deadline: instant + .milliseconds(150), tally: 0)
        replacement = group
        let epoch = inputEpoch
        input.perform(isInput: true) { try await self.deliverReplacement(group, epoch: epoch) }
        group.tally = tally.count
        return true
    }

    private func deliverReplacement(_ group: Replacement, epoch: Int) async throws {
        dropWheel()
        do {
            // On a shared pane this closure runs inside the same write turn as keys, paste and clicks.
            try await writeEdit { [self] in
                guard !closed, inputEpoch == epoch else { return nil }
                try await Task.sleep(until: group.deadline, clock: .continuous)
                guard !closed, inputEpoch == epoch else { return nil }
                if replacement === group { replacement = nil }
                let text = Self.editBytes(from: group.before, to: group.after)
                return text.isEmpty ? nil : text
            }
        } catch { finish(throwing: error); throw error }
    }

    static func editBytes(from before: String, to after: String) -> String {
        let shared = zip(before, after).prefix { $0.0 == $0.1 }.count
        return String(repeating: "\u{7f}", count: before.count - shared) + String(after.dropFirst(shared))
    }

    private func type(_ bytes: Data) async throws {
        for item in TmuxKeyReader.read(bytes) {
            let keys = PredictedKey.read([item]).count
            switch item {
            case .text(let text): try await typed(.text(text), keys: keys)
            case .paste(let text): try await typed(.paste(text), keys: keys)
            case .key(let key):
                // Ends the view, so nothing typed behind the key can run a line without it.
                guard let input = Input.keystroke(Self.keyName(key.name)) else {
                    prediction?.fenced(keys, reply: .failure(Self.unpressableKey))
                    throw Self.unpressableKey
                }
                try await typed(input, keys: keys)
            case .reports(let reports):
                // Wheel reports in the key stream are not a drag's: the drag's own
                // reports come by `scrolled`, with a begin and a momentum.
                wheel.endDrag()
                turnWheel(reports)
            }
        }
    }

    /// A new drag: its first rows start over, and a unit still on its way
    /// from the last one is called back.
    private func forgetWheel() {
        prediction?.reset()
        wheel.beginDrag()
        cancelUnwantedUnit()
    }

    private func dropWheel() {
        wheel.clear()
        cancelUnwantedUnit()
    }

    /// The write queues, on the pane and on the connection, drop a withdrawn
    /// unit that has not started out, so one the finger has left is not written late.
    private func cancelUnwantedUnit() {
        guard let inFlight, !wheel.admits(inFlight.id) else { return }
        inFlight.withdrawal.cancel()
    }

    private func typed(_ input: Input, keys: Int) async throws {
        dropWheel()
        guard !closed else { throw TerminalAttachInputError.sessionEnded }
        do {
            let reply = try await writeTyped(input)
            prediction?.fenced(keys, reply: .success(reply))
        } catch {
            prediction?.fenced(keys, reply: .failure(error))
            throw error
        }
    }

    /// Bytes the view accepted, before the queue has written any of them: what they type is drawn
    /// now, where a locator reads the program's editor.
    func predict(_ bytes: Data, guessing: Bool) {
        guard !closed else { return }
        prediction?.accept(bytes, guessing: guessing)
    }

    /// A paste the view accepted, which goes as one write.
    func predictPaste() {
        guard !closed else { return }
        prediction?.acceptPaste()
    }

    func requestNativeScroll(older: Bool, lines: Int = 1, viewportRow: Int? = nil) {
        guard !closed, lines > 0, lastGrid?.takesWheel == true, let shown else { return }
        if let previousOlder = lastNativeScrollOlder, previousOlder != older {
            forgetWheel()
        }
        lastNativeScrollOlder = older
        prediction?.reset()
        let col = max(0, shown.grid.columns / 2)
        let row: Int
        if let viewportRow {
            row = min(max(viewportRow + shown.top, 0), max(0, shown.grid.rows - 1))
        } else {
            row = max(0, shown.grid.rows / 2)
        }
        wheel.requestLines(older: older, lines: lines, column: col, row: row, at: now())
        cancelUnwantedUnit()
        sendScroll()
    }

    func beginNativeScrollDrag() {
        guard !closed else { return }
        lastNativeScrollOlder = nil
        forgetWheel()
    }

    /// A scroll gesture's bytes. The terminal view writes arrow keys for one
    /// on an alternate screen, which must not move a menu's selection, so only
    /// wheel reports count.
    private func scrolled(_ bytes: Data) {
        for case .reports(let reports) in TmuxKeyReader.read(bytes) { turnWheel(reports) }
    }

    /// Without mouse tracking cmux moves the Mac's view, or turns the wheel
    /// into arrow keys. Raw click reports and motion never enter the wheel path.
    private func turnWheel(_ reports: [TmuxReport]) {
        if reports.contains(where: { $0.wheel != nil }) { prediction?.reset() }
        guard lastGrid?.takesWheel == true, let shown else { return }
        for notch in reports.compactMap(\.wheel) {
            wheel.turn(older: notch.button == .wheelUp,
                       column: min(max(notch.column - 1, 0), shown.grid.columns - 1),
                       row: min(max(notch.row - 1 + shown.top, 0), shown.grid.rows - 1), at: now())
        }
        cancelUnwantedUnit()
        sendScroll()
    }

    /// One unit is out at a time, beside the input queue: typing waits for it
    /// only until it can no longer leave. The ledger says when the next may go.
    private func sendScroll() {
        guard lastGrid?.takesWheel == true else { return dropWheel() }
        guard !closed, !isScrolling, let unit = wheel.take(at: now()) else { return wakeForScroll() }
        isScrolling = true
        let withdrawal = CmuxCancellation()
        inFlight = (unit.id, withdrawal)
        Task { [weak self] in
            guard let self else { return }
            await deliver(unit, withdrawal: withdrawal)
            inFlight = nil
            isScrolling = false
            sendScroll()
        }
    }

    /// Typing, leaving or the program letting go of the mouse can come first.
    /// A unit the Host did not take is not repeated.
    private func deliver(_ unit: CmuxWheel.Unit, withdrawal: CmuxCancellation) async {
        guard !closed, wheel.admits(unit.id) else { return wheel.refused(unit.id, at: now()) }
        do {
            let reply = try await scroll(unit.input, withdrawal)
            wheel.replied(unit.id, reply?.queued == true ? .queued : .sent, afterSeq: reply?.afterSeq, at: now())
        } catch CmuxFailure.deliveryUnknown {
            wheel.replied(unit.id, .unknown, afterSeq: nil, at: now())
        } catch {
            wheel.refused(unit.id, at: now())
        }
    }

    /// A gap, a pause or an unseen unit holds the next one back with no event
    /// to end it, so the wheel looks again soon, until nothing waits.
    private func wakeForScroll() {
        guard wheel.isBusy, !closed, scrollWake == nil else { return }
        scrollWake = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(20))
            guard let self, !Task.isCancelled else { return }
            scrollWake = nil
            sendScroll()
        }
    }

    private func sendPaste(_ text: String) async throws {
        dropWheel()
        do { try await typed(.paste(text), keys: 1) }
        catch { finish(throwing: error); throw error }
    }

    static func keyName(_ name: String) -> String {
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
        try await write(intent)
    }

    static func isUsableSize(_ columns: Int, _ rows: Int) -> Bool {
        columns >= 10 && rows >= 2
    }

    private static func isUsableSize(_ grid: TerminalSizeReport.Grid) -> Bool {
        isUsableSize(grid.columns, grid.rows)
    }

    private func resize(_ columns: Int, _ rows: Int) async {
        guard Self.isUsableSize(columns, rows) else { return }
        let grid = TerminalSizeReport.Grid(columns: columns, rows: rows)
        let changed = grid != size
        let serverMismatch = report.server != nil && report.server != grid
        size = grid
        let previousRetries = convergenceRetries
        if changed {
            refillAutomaticAsks()
            cancelAutoResync()
            wheel.rebase()
            prediction?.reset()
        }
        report.local = grid
        reports.continuation.yield(report)
        if changed {
            AppLog.event(.info, .cmux, "cmux pane size", fields: [
                "local": "\(grid.columns)x\(grid.rows)",
                "server": report.server.map { "\($0.columns)x\($0.rows)" } ?? "nil",
                "asked": asked.map { "\($0.columns)x\($0.rows)" } ?? "nil",
                "holdsSize": "\(holdsSize)",
                "retries": "\(previousRetries)",
            ])
        }
        if deferredOpeningFit {
            deferredOpeningFit = false
            await takeAsOpened()
            return
        }
        let needsResync = serverMismatch
            && !(report.server.map { hasAutoResynced(for: grid, server: $0) } ?? false)
        if holdsSize, changed || (needsResync && settling == nil && spendAutomaticAsk()) {
            settle(after: sizeSettle, fatalOnError: changed)
        }
    }

    private func refillAutomaticAsks() {
        convergenceRetries = 0
        automaticAsks = 0
        convergedAt = nil
    }

    /// The Host's grid is another size. Only one that held for `convergedFor`
    /// until now gives back what was spent on it.
    private func loseConvergence() {
        if let convergedAt, now() - convergedAt >= Self.convergedFor { automaticAsks = 0 }
        convergedAt = nil
    }

    private func spendAutomaticAsk() -> Bool {
        guard automaticAsks < Self.maxAutomaticAsks else { return false }
        automaticAsks += 1
        return true
    }

    /// Asks again for a size the Host's grid does not show yet, later each time.
    private func retryConvergence() {
        guard settling == nil, convergenceRetries < Self.maxConvergenceRetries, spendAutomaticAsk() else { return }
        convergenceRetries += 1
        settle(after: min(sizeSettle * (3 * convergenceRetries), .seconds(2)), fatalOnError: false)
    }

    private func settle(after delay: Duration, fatalOnError: Bool) {
        settling?.cancel()
        settling = Task { [weak self] in
            guard (try? await Task.sleep(for: delay)) != nil, let self else { return }
            self.settling = nil
            input.perform { await self.askSettled(after: delay, fatalOnError: fatalOnError) }
        }
    }

    private func cancelAutoResync() {
        autoResyncTask?.cancel()
        autoResyncTask = nil
    }

    private func recordAutoResync(columns: Int, server: TerminalSizeReport.Grid) {
        if autoResyncAttempts.count >= Self.maxAutoResyncAttempts {
            autoResyncAttempts.removeFirst()
        }
        autoResyncAttempts.append(AutoResyncKey(columns: columns, server: server))
    }

    /// Suppresses repeated auto-resyncs for a column width cmux keeps clamped
    /// or while the server stays on the same grid.
    private func hasAutoResynced(for target: TerminalSizeReport.Grid, server: TerminalSizeReport.Grid) -> Bool {
        autoResyncAttempts.contains {
            $0.columns == target.columns && (server.columns != target.columns || $0.server == server)
        }
    }

    private func scheduleAutoResyncIfNeeded(for target: TerminalSizeReport.Grid) {
        guard !closed, holdsSize, Self.isUsableSize(target),
              let server = report.server, server != target,
              !hasAutoResynced(for: target, server: server),
              autoResyncTask == nil
        else { return }
        if let last = lastAutoResyncAt, now() - last < autoResyncCooldown {
            return
        }
        autoResyncTask = Task { [weak self] in
            guard let self else { return }
            let delay = self.autoResyncDelay
            guard (try? await Task.sleep(for: delay)) != nil else { return }
            self.autoResyncTask = nil
            guard !self.closed, self.holdsSize, self.size == target,
                  let currentServer = self.report.server, currentServer != target,
                  !self.hasAutoResynced(for: target, server: currentServer)
            else { return }
            if let last = self.lastAutoResyncAt, self.now() - last < self.autoResyncCooldown {
                return
            }
            guard self.spendAutomaticAsk() else { return }
            self.recordAutoResync(columns: target.columns, server: currentServer)
            self.lastAutoResyncAt = self.now()
            self.forceResyncSize(reason: "auto")
        }
    }

    /// Takes the size again while still holding it. The Host loop keeps the
    /// size policy and nudges cmux off its stale grid; a clear first would hand
    /// the pane back to the Mac's own width in between.
    func forceResyncSize(reason: String = "tap") {
        guard !closed, holdsSize, let target = size, Self.isUsableSize(target) else { return }
        settling?.cancel()
        settling = nil
        cancelAutoResync()
        if reason == "auto" {
            convergenceRetries = 0
        } else {
            refillAutomaticAsks()
            autoResyncAttempts.removeAll()
        }
        AppLog.event(.info, .cmux, "cmux pane force-resync", fields: [
            "local": "\(target.columns)x\(target.rows)",
            "server": report.server.map { "\($0.columns)x\($0.rows)" } ?? "nil",
            "reason": reason,
        ])
        input.perform { await self.performForceResync(target) }
    }

    private func performForceResync(_ target: TerminalSizeReport.Grid) async {
        guard !closed, holdsSize, size == target else { return }
        // A lost answer keeps the live session running; the next resize or tap can retry.
        _ = try? await ask(target, take: true)
    }

    private enum AskOutcome {
        case accepted
        case clamped
        case refused
    }

    private func askSettled(after delay: Duration, fatalOnError: Bool) async {
        let serverMatches = report.server == nil || report.server == size
        guard !closed, holdsSize, let size, size.rows >= 2, size != asked || !serverMatches else { return }
        do {
            let outcome = try await ask(size, take: false)
            switch outcome {
            case .refused:
                if holdsSize {
                    settle(after: min(delay * 2, .seconds(5)), fatalOnError: fatalOnError)
                }
            case .clamped:
                // Host already reported this size clamped after exhausting nudges;
                // stop convergence retries instead of spamming full-grid replays while typing.
                convergenceRetries = Self.maxConvergenceRetries
            case .accepted:
                if holdsSize, let server = report.server, server != size,
                   !hasAutoResynced(for: size, server: server)
                {
                    retryConvergence()
                    scheduleAutoResyncIfNeeded(for: size)
                }
            }
        } catch {
            if fatalOnError {
                finish(throwing: error)
            } else {
                // A background convergence retry failure must never kill an otherwise live session;
                // if the link itself dropped, the surface's own disconnect path ends and reattaches it.
                settling?.cancel()
                settling = nil
            }
        }
    }

    /// `.refused` when the Host refused for now and took nothing. Throws when its
    /// answer was lost.
    private func ask(_ grid: TerminalSizeReport.Grid, take: Bool) async throws -> AskOutcome {
        guard !closed else { throw TerminalAttachInputError.sessionEnded }
        let held = sizeMayBeHeld
        let before = asked
        sizeMayBeHeld = true
        sizesAsked += 1
        asked = grid
        let reply: CmuxReply?
        do {
            reply = try await writeTyped(.viewport(grid.columns, grid.rows, take: take))
        } catch is SizeLost {
            if holdsSize { lostSize() }
            return .refused
        } catch TerminalAttachInputError.notSent {
            sizeMayBeHeld = held
            asked = before
            return .refused
        }
        if reply?.viewportClamped == true {
            let clampedServer = reply?.viewportServerSize.map {
                TerminalSizeReport.Grid(columns: $0.columns, rows: $0.rows)
            } ?? report.server
            if let clampedServer, clampedServer != grid,
               !hasAutoResynced(for: grid, server: clampedServer)
            {
                recordAutoResync(columns: grid.columns, server: clampedServer)
                cancelAutoResync()
            }
            return .clamped
        }
        return .accepted
    }

    private func takeSize(onItsOwn: Bool) async -> TerminalSizeTake {
        guard !closed else { return .notSent }
        do {
            try await input.performAcknowledged { try await self.claim(onItsOwn: onItsOwn) }
            return holdsSize ? .taken : (size == nil ? .notSent : .refused)
        } catch { return .unknown }
    }

    private func takeAsOpened() async {
        do {
            try await claim(onItsOwn: true)
            openingOutcome = holdsSize ? .taken : .refused
        } catch {
            openingOutcome = .unknown
        }
    }

    private func openingTake() async -> TerminalSizeTake {
        try? await input.performAcknowledged {}
        return openingOutcome ?? .notSent
    }

    /// Asks once. A take made on its own sends nothing while the view holds the
    /// size. One refused or never answered leaves the view claiming nothing.
    private func claim(onItsOwn: Bool) async throws {
        clearing?.cancel()
        guard let size, Self.isUsableSize(size), !(onItsOwn && holdsSize) else { return }
        settling?.cancel()
        settling = nil
        refillAutomaticAsks()
        holdsSize = true
        report.owner = report.client
        reports.continuation.yield(report)
        var accepted = false
        defer { if !accepted { releaseSizeClaim() } }
        let outcome = try await ask(size, take: true)
        accepted = outcome != .refused
        if outcome == .clamped {
            convergenceRetries = Self.maxConvergenceRetries
        } else if outcome == .accepted, report.server != size {
            retryConvergence()
        }
    }

    /// Another viewer took the size.
    func lostSize() {
        sizeMayBeHeld = false
        report.takenAway += 1
        releaseSizeClaim()
    }

    private func releaseSizeClaim() {
        settling?.cancel()
        settling = nil
        cancelAutoResync()
        autoResyncAttempts.removeAll()
        holdsSize = false
        asked = nil
        report.owner = "other"
        reports.continuation.yield(report)
    }

    private func leaveView() async {
        deferredOpeningFit = false
        dropWheel()
        clearing?.cancel()
        if holdsSize { releaseSizeClaim() }
        guard sizeMayBeHeld else { return }
        if await clearsSize() { return }
        guard !closed else { return }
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
            // A lost reply could leave the Mac holding phone width; end the
            // retained attach so teardown detaches and restores the viewport.
            finish(throwing: error)
            return true
        }
        if asked == sizesAsked { sizeMayBeHeld = false }
        return true
    }

    private func keepClearing() async {
        var delay = Duration.milliseconds(100)
        var attempts = 0
        while (try? await Task.sleep(for: delay)) != nil, !closed, !holdsSize, sizeMayBeHeld {
            if await clearsSize() { return }
            attempts += 1
            if attempts >= Self.maxClearRetries {
                // Bounded retry cap: force teardown/detach so the Host restores
                // desktop width atomically instead of retrying indefinitely.
                if !closed, !holdsSize, sizeMayBeHeld {
                    finish(throwing: TransportError.timedOut)
                }
                return
            }
            delay = min(delay * 2, .seconds(5))
        }
    }

    func receive(_ grid: CmuxGrid?, sequence: Int = 0) {
        guard !closed, let grid, grid.surfaceID.caseInsensitiveCompare(surfaceID) == .orderedSame else { return }
        let dimensions = TerminalSizeReport.Grid(columns: grid.columns, rows: grid.rows)
        let serverChanged = dimensions != report.server
        if serverChanged {
            report.server = dimensions
            reports.continuation.yield(report)
        }
        let before = lastGrid
        let isNewer = sequence > lastSequence
        if holdsSize, let size {
            if dimensions == size {
                convergenceRetries = 0
                if convergedAt == nil { convergedAt = now() }
                autoResyncAttempts.removeAll()
                cancelAutoResync()
                if asked == size {
                    settling?.cancel()
                    settling = nil
                }
            } else {
                loseConvergence()
                if serverChanged { convergenceRetries = 0 }
                if isNewer || before == nil, asked == size { retryConvergence() }
                if asked == size {
                    scheduleAutoResyncIfNeeded(for: size)
                }
            }
        }
        lastGrid = grid
        onGridReceived?(grid)
        if isNewer {
            lastSequence = sequence
            prediction?.received(grid, sequence: sequence)
        }
        if grid.takesWheel {
            let comparable = before.flatMap { $0.takesWheel && $0.hasShape(of: grid) ? $0 : nil }
            if comparable == nil { wheel.rebase() }
            let rows = wheel.awaitsGrid && isNewer
                ? comparable.map { (old: $0.rowTexts, new: grid.rowTexts) } : nil
            wheel.gridArrived(rows: rows, sequence: isNewer ? sequence : nil, at: now())
            sendScroll()
        } else {
            dropWheel()
        }
        if reader != nil,
           hasEmittedInitialModeState,
           !pendingFullRepaintCallback,
           lastActiveScreen == grid.activeScreen,
           lastModeList == grid.modes
        {
            if grid.isFull, grid.isPaintable {
                let localRows = size?.rows ?? grid.rows
                let top = CmuxGrid.firstRow(gridRows: grid.rows, localRows: localRows, cursorRow: grid.cursor?.row)
                shown = (grid, top)
                paintedGuess = false
            }
            return
        }
        pendingGrid = grid
        deliverPending()
    }

    /// Kept as a no-op hook for `AttachTerminalStore`.
    func takePaintMark() -> String? { nil }

    /// Resets cached mode state and re-arms size convergence + direct repaint
    /// callback after a retained view remounts.
    func forgetEncoderAndRepaint() {
        lastModeList = []
        lastActiveScreen = nil
        hasEmittedInitialModeState = false
        shown = nil
        paintedGuess = false
        pendingFullRepaintCallback = true
        asked = nil
        convergenceRetries = 0
        if holdsSize, size != nil {
            settle(after: sizeSettle, fatalOnError: false)
        }
        guard !closed, let lastGrid else { return }
        pendingGrid = lastGrid
        deliverPending()
    }

    /// Re-delivers `lastGrid` for mode/prediction updates.
    private func repaint() {
        guard !closed, let lastGrid else { return }
        pendingGrid = lastGrid
        deliverPending()
    }

    private func deliverPending() {
        reader?.resume()
        reader = nil
    }

    /// Emits only terminal mode-delta VT escapes (direct CoreText rendering
    /// owns all rows, styles, scrollback, and cursor).
    private func paint(_ grid: CmuxGrid) -> Data? {
        guard grid.isFull, grid.isPaintable else { return nil }
        let localRows = size?.rows ?? grid.rows
        let top = CmuxGrid.firstRow(gridRows: grid.rows, localRows: localRows, cursorRow: grid.cursor?.row)
        shown = (grid, top)
        paintedGuess = false
        if pendingFullRepaintCallback {
            pendingFullRepaintCallback = false
            onFullRepaint?()
        }
        let firstEmit = !hasEmittedInitialModeState
        let screenChanged = lastActiveScreen != grid.activeScreen
        let modesChanged = firstEmit || grid.modes != lastModeList
        var out = ""
        if firstEmit || screenChanged {
            out += grid.activeScreen == .alternate ? "\u{1B}[?1049h" : "\u{1B}[?1049l"
            lastActiveScreen = grid.activeScreen
        }
        if modesChanged {
            let previousModes = Set(lastModeList)
            let nextModes = Set(grid.modes)
            for mode in previousModes where !nextModes.contains(mode) && mode.on {
                out += "\u{1B}[\(mode.ansi ? "" : "?")\(mode.code)l"
            }
            for mode in nextModes where firstEmit || !previousModes.contains(mode) {
                out += "\u{1B}[\(mode.ansi ? "" : "?")\(mode.code)\(mode.on ? "h" : "l")"
            }
            lastModeList = grid.modes
        }
        if firstEmit {
            hasEmittedInitialModeState = true
            return Data(out.utf8)
        }
        return out.isEmpty ? nil : Data(out.utf8)
    }

    private func next() async throws -> Data? {
        guard readID == nil else { throw CancellationError() }
        let id = UUID()
        readID = id
        defer { readID = nil }
        return try await withTaskCancellationHandler {
            while true {
                try Task.checkCancellation()
                if let failure { throw failure }
                if closed { return nil }
                if let grid = pendingGrid {
                    pendingGrid = nil
                    if let bytes = paint(grid) { return bytes }
                } else {
                    await withCheckedContinuation { reader = $0 }
                }
            }
        } onCancel: {
            Task { @MainActor in
                if self.readID == id { self.deliverPending() }
            }
        }
    }

    func finish(throwing error: (any Error)? = nil) {
        guard !closed else { return }
        if let error, !(error is CancellationError) {
            AppLog.event(
                .error, .cmux, "cmux pane attach ended with error",
                fields: [
                    "surface": surfaceID,
                    "cols": "\(size?.columns ?? 0)",
                    "rows": "\(size?.rows ?? 0)",
                    "holdsSize": "\(holdsSize)",
                    "error": AppLog.describeError(error),
                ])
        }
        closed = true
        failure = error
        scrollWake?.cancel()
        scrollWake = nil
        reports.continuation.finish()
        input.abandon()
        inputTask?.cancel()
        inputTask = nil
        settling?.cancel()
        settling = nil
        cancelAutoResync()
        prediction?.end()
        let waiting = reader
        reader = nil
        pendingGrid = nil
        lastGrid = nil
        waiting?.resume()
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
        // cmux names neither byte's key, and passes the byte on as input.
        case "ctrl-_", "ctrl-/": return .text("\u{1F}")
        case "ctrl-^": return .text("\u{1E}")
        case "esc": return .key(CmuxKey.escape.name)
        case let wire: return CmuxKey(named: wire).map { .key($0.name) }
        }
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
        case .viewport(let cols, let rows, let take):
            return .viewport(attachment, columns: cols, rows: rows, take: take)
        case .clearViewport: return .clearViewport(attachment)
        case .scroll(let lines, let column, let row, let sendBy):
            return .scroll(attachment, lines: lines, column: column, row: row, sendBy: sendBy)
        case .click(let cell, let sendBy): return .click(attachment, column: cell.column, row: cell.row, sendBy: sendBy)
        case .key(let name):
            guard let key = CmuxKey(named: name) else { throw TerminalAttachInputError.notSent }
            return .key(attachment, key)
        }
    }
}

/// Wheel notches turned into one-line scroll units. cmux turns each line into
/// three notches, so a unit is what three notches of finger travel ask for.
/// What may leave, and when, is the ledger's: a unit stays unresolved until a
/// later grid shows the rows moving its way or its write-off time passes.
struct CmuxWheel {
    struct Unit {
        let id: Int
        let input: CmuxPaneAttach.Input
    }

    static let notchesPerLine = 3
    /// Maximum wheel lines dispatched in one RPC (matches cmux `SCROLL_LIMIT`).
    static let maxBatchLines = 10
    /// Lines of finger travel that may wait ahead of what was dispatched.
    private static let backlogLines = 4
    /// For wheel reports that come with no drag to say when one starts: after
    /// this long, they belong to a new touch.
    private static let rest = Duration.seconds(1)
    /// How long a wanted line may wait to leave, and a dispatched unit to be sent.
    private static let lifetime = Duration.milliseconds(200)
    private static let matcher = RowShiftMatcher(maximumShift: 36)
    private static let shiftsKept = 4

    private let origin: ContinuousClock.Instant
    private var ledger = ScrollIntentLedger()
    private var notches = 0
    /// Lines dispatched in this touch and not written off.
    private var committed = 0
    /// Maximum lines per dispatched unit: 1 for raw wheel reports, up to `maxBatchLines`
    /// for native scroll prefetch batches so a single RPC jumps multiple rows cleanly.
    private var batchMaxLines = 1
    private var cell = (column: 0, row: 0)
    private var last: ContinuousClock.Instant?
    private var waitingSince: ContinuousClock.Instant?
    private var units: [Int: (line: Int, touch: Int)] = [:]
    private var touch = 0
    /// Whether a drag has begun since typing or leaving: it says when a touch
    /// starts, so a pause inside one is not a new touch.
    private var dragging = false
    /// Matched shifts no unit has claimed yet: a grid can come before the
    /// answer that says which screens could show a unit.
    private var shifts: [(rows: Int, seq: Int)] = []

    init(origin: ContinuousClock.Instant) {
        self.origin = origin
    }

    private var wanted: Int { notches / Self.notchesPerLine }

    /// Whether something still needs a later look: a line waiting to leave or a unit unseen.
    var isBusy: Bool { ledger.unresolved > 0 || wanted != committed }

    var awaitsGrid: Bool { ledger.unresolved > 0 }

    mutating func turn(older: Bool, column: Int, row: Int, at now: ContinuousClock.Instant) {
        let rested = last.map { now - $0 > Self.rest } ?? false
        if rested { startOver(newTouch: !dragging) } else if cell != (column, row) { startOver(newTouch: false) }
        batchMaxLines = 1
        cell = (column, row)
        last = now
        let ahead = Self.backlogLines * Self.notchesPerLine + Self.notchesPerLine - 1
        notches = min(max(notches + (older ? 1 : -1), committed * Self.notchesPerLine - ahead),
                      committed * Self.notchesPerLine + ahead)
        if wanted != committed, waitingSince == nil { waitingSince = now }
    }

    /// Queues a multi-line native scroll batch (up to `maxBatchLines`) to send in
    /// one `mobile.terminal.scroll` RPC instead of serializing 1 line per RTT.
    mutating func requestLines(older: Bool, lines: Int, column: Int, row: Int, at now: ContinuousClock.Instant) {
        let clamped = min(max(1, lines), Self.maxBatchLines)
        let rested = last.map { now - $0 > Self.rest } ?? false
        if rested { startOver(newTouch: !dragging) } else if cell != (column, row) { startOver(newTouch: false) }
        batchMaxLines = max(batchMaxLines, clamped)
        cell = (column, row)
        last = now
        let deltaNotches = (older ? clamped : -clamped) * Self.notchesPerLine
        let ahead = max(Self.backlogLines, batchMaxLines) * Self.notchesPerLine + Self.notchesPerLine - 1
        notches = min(max(notches + deltaNotches, committed * Self.notchesPerLine - ahead),
                      committed * Self.notchesPerLine + ahead)
        if wanted != committed, waitingSince == nil { waitingSince = now }
    }

    mutating func take(at now: ContinuousClock.Instant) -> Unit? {
        let offset = now - origin
        for id in ledger.expire(at: offset) { release(id, at: now) }
        let remaining = wanted - committed
        guard remaining != 0 else {
            waitingSince = nil
            return nil
        }
        let since = waitingSince ?? now
        waitingSince = since
        guard now - since <= Self.lifetime else {
            notches = committed * Self.notchesPerLine
            waitingSince = nil
            return nil
        }
        let step = min(abs(remaining), max(1, batchMaxLines))
        let line = remaining > 0 ? step : -step
        guard ledger.canDispatch(target: committed + line, at: offset) else { return nil }
        let id = ledger.dispatch(direction: line > 0 ? .older : .newer, target: committed + line, at: offset)
        units[id] = (line, touch)
        committed += line
        waitingSince = wanted == committed ? nil : now
        return Unit(id: id, input: .scroll(lines: line, column: cell.column, row: cell.row, sendBy: now + Self.lifetime))
    }

    mutating func replied(
        _ id: Int, _ delivery: ScrollIntentLedger.Delivery, afterSeq: Int?, at now: ContinuousClock.Instant
    ) {
        ledger.reply(id, delivery, afterSeq: afterSeq, at: now - origin)
        if delivery == .sent { claimShifts(at: now) } else { units[id] = nil }
    }

    /// The Host took nothing of it: it was never sent, expired or was turned away.
    mutating func refused(_ id: Int, at now: ContinuousClock.Instant) {
        ledger.refused(id, at: now - origin)
        units[id] = nil
    }

    /// A newer screen, with the rows of it and of the one before when a unit awaits one.
    mutating func gridArrived(
        rows: (old: [String], new: [String])?, sequence: Int?, at now: ContinuousClock.Instant
    ) {
        if let sequence { ledger.gridArrived(seq: sequence) }
        if let rows, let sequence {
            let detectedShift: Int?
            if case .shift(let shift) = Self.matcher.match(old: rows.old, new: rows.new), shift != 0 {
                detectedShift = shift
            } else {
                detectedShift = TerminalRowStore.detectAlternateScrollShift(
                    old: rows.old,
                    new: rows.new,
                    maximumShift: 36)
            }
            if let detectedShift, detectedShift != 0 {
                shifts = Array((shifts + [(detectedShift, sequence)]).suffix(Self.shiftsKept))
            }
        }
        claimShifts(at: now)
        for id in ledger.expire(at: now - origin) { release(id, at: now) }
    }

    /// A shift is shared out among the oldest units it could show, up to what
    /// one unit moves each, so two units seen in one screen are both credited
    /// and neither is sent again. What moves with no unit to claim it waits.
    private mutating func claimShifts(at now: ContinuousClock.Instant) {
        let offset = now - origin
        var unclaimed: [(rows: Int, seq: Int)] = []
        for shift in shifts {
            var left = abs(shift.rows)
            var credited = 0
            while left > 0, let oldest = ledger.oldestID, credited == 0 || left >= ledger.maximumCredit {
                let unitRows = max(ledger.maximumCredit, abs(units[oldest]?.line ?? 1) * Self.notchesPerLine)
                let rows = min(left, ledger.maximumCredit)
                guard ledger.observe(shift: shift.rows < 0 ? -rows : rows, seq: shift.seq, at: offset) else { break }
                units[oldest] = nil
                credited += 1
                left -= min(left, unitRows)
            }
            if credited == 0 { unclaimed.append(shift) }
        }
        shifts = unclaimed
    }

    /// A new touch, or typing and leaving: what waited is dropped, and the
    /// ledger's attempts and stop start over.
    mutating func clear() {
        startOver(newTouch: true)
        last = nil
        dragging = false
    }

    /// Input that is not a drag's: a later pause is a new touch again.
    mutating func endDrag() {
        dragging = false
    }

    mutating func beginDrag() {
        clear()
        dragging = true
    }

    /// The screens no longer compare with the ones before: nothing seen so far
    /// can credit a unit.
    mutating func rebase() {
        shifts = []
    }

    /// Whether the unit still has its place: the touch it came from goes on and
    /// the finger still wants a line its way.
    func admits(_ id: Int) -> Bool {
        guard let unit = units[id], unit.touch == touch else { return false }
        return (wanted - (committed - unit.line)) * unit.line > 0
    }

    /// A unit nothing showed is written off with the finger travel that asked
    /// for it: another attempt at its target needs fresh travel. One the Host
    /// turned away or only queued is given up, never repeated.
    private mutating func release(_ id: Int, at now: ContinuousClock.Instant) {
        guard let unit = units.removeValue(forKey: id), unit.touch == touch else { return }
        committed -= unit.line
        notches -= unit.line * Self.notchesPerLine
        waitingSince = wanted == committed ? nil : now
    }

    /// A new touch also gives the ledger its attempts and its stop back; a
    /// finger moving to another cell keeps both.
    private mutating func startOver(newTouch: Bool) {
        notches = 0
        committed = 0
        batchMaxLines = 1
        waitingSince = nil
        shifts = []
        touch += 1
        if newTouch { ledger.beginGesture() }
    }
}

extension CmuxGrid {
    /// The text of each visible row, with a space for every column no span
    /// covers, for telling how rows moved between two screens.
    var rowTexts: [String] {
        var texts = [String](repeating: "", count: max(rows, 0))
        var widths = [Int](repeating: 0, count: texts.count)
        for span in rowSpans.sorted(by: { ($0.row, $0.column) < ($1.row, $1.column) }) where texts.indices.contains(span.row) {
            texts[span.row] += String(repeating: " ", count: max(span.column - widths[span.row], 0)) + span.text
            widths[span.row] = max(widths[span.row], span.column + (span.cellWidth ?? span.text.count))
        }
        return texts
    }

    /// Whether rows of this screen and of `other` stand for the same cells.
    func hasShape(of other: CmuxGrid) -> Bool {
        columns == other.columns && rows == other.rows && activeScreen == other.activeScreen && anchor == other.anchor
    }

    /// Only where the wheel reaches the program: elsewhere cmux turns it into
    /// arrow keys or moves the Mac's own view.
    var takesWheel: Bool {
        activeScreen == .alternate && tracksMouse
    }

    var tracksMouse: Bool {
        modes.contains { !$0.ansi && [1000, 1002, 1003].contains($0.code) && $0.on }
    }
}
