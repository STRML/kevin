import GhosttyTerminal
import UIKit

struct TerminalDialogFrame {
    let agent: ConsoleAgent.ID
    let connection: UUID
    let attachment: CmuxAttachment
    let pid: Int
    let program: ChatProgram
    let grid: CmuxGrid
    let sequence: Int
    let io: BlockedScreenIO
    let claudeRun: UUID?
    let localWrites: Int

    func sameTerminal(as other: Self) -> Bool {
        agent == other.agent && connection == other.connection && attachment == other.attachment &&
            pid == other.pid && program == other.program && grid.renderEpoch == other.grid.renderEpoch
    }
}

@MainActor
struct TerminalDialogSource {
    let session: TerminalInputController.SessionGeneration
    var frame: () -> TerminalDialogFrame?
    var focusInput: () -> Void
}

/// Coordinates write-in prompt state between a live terminal's `TerminalDialogInteraction`
/// and the `AgentComposerStore` bound to the same `TerminalInputController`, without requiring
/// view-layer coupling.
@MainActor
enum TerminalWriteInBridge {
    private final class Entry {
        weak var controller: TerminalInputController?
        var state: TerminalWriteInState = .empty
        var focusHandler: (@MainActor (TerminalWriteInTarget) async -> Bool)?
        var stateChanged: (@MainActor (TerminalWriteInState) -> Void)?
        var activateWriteIn: (@MainActor (TerminalWriteInTarget, Bool) -> Bool)?

        init(controller: TerminalInputController) {
            self.controller = controller
        }
    }

    private static var entries: [ObjectIdentifier: Entry] = [:]

    private static func entry(for controller: TerminalInputController) -> Entry {
        prune()
        let key = ObjectIdentifier(controller)
        if let existing = entries[key] { return existing }
        let created = Entry(controller: controller)
        entries[key] = created
        return created
    }

    private static func prune() {
        entries = entries.filter { $0.value.controller != nil }
    }

    static func state(for controller: TerminalInputController?) -> TerminalWriteInState {
        guard let controller else { return .empty }
        prune()
        return entries[ObjectIdentifier(controller)]?.state ?? .empty
    }

    static func activeTarget(for controller: TerminalInputController?) -> TerminalWriteInTarget? {
        state(for: controller).activeTarget
    }

    static func focusHandler(for controller: TerminalInputController?) -> (@MainActor (TerminalWriteInTarget) async -> Bool)? {
        guard let controller else { return nil }
        prune()
        return entries[ObjectIdentifier(controller)]?.focusHandler
    }

    static func update(
        state: TerminalWriteInState,
        for controller: TerminalInputController?,
        focusHandler: (@MainActor (TerminalWriteInTarget) async -> Bool)?
    ) {
        guard let controller else { return }
        let item = entry(for: controller)
        let changed = item.state != state
        item.state = state
        item.focusHandler = focusHandler
        if changed { item.stateChanged?(state) }
    }

    static func bindComposer(
        for controller: TerminalInputController?,
        stateChanged: @escaping @MainActor (TerminalWriteInState) -> Void,
        activateWriteIn: @escaping @MainActor (TerminalWriteInTarget, Bool) -> Bool
    ) -> TerminalWriteInState {
        guard let controller else { return .empty }
        let item = entry(for: controller)
        item.stateChanged = stateChanged
        item.activateWriteIn = activateWriteIn
        return item.state
    }

    static func unbindComposer(for controller: TerminalInputController?) {
        guard let controller else { return }
        prune()
        guard let item = entries[ObjectIdentifier(controller)] else { return }
        item.stateChanged = nil
        item.activateWriteIn = nil
    }

    @discardableResult
    static func activate(
        _ target: TerminalWriteInTarget,
        requestFocus: Bool,
        for controller: TerminalInputController?
    ) -> Bool {
        guard let controller else { return false }
        prune()
        return entries[ObjectIdentifier(controller)]?.activateWriteIn?(target, requestFocus) ?? false
    }
}

/// Pure state tracker for dialog layout convergence, arming, write-in detection,
/// and reliable `Send` target resolution across live terminal redraws.
struct TerminalDialogLayoutTracker {
    private(set) var dialog: BlockedDialog?
    private(set) var layout: TerminalDialogLayout?
    private(set) var verifiedLayout: (fingerprint: DialogFingerprint, layout: TerminalDialogLayout)?
    private(set) var writeInState: TerminalWriteInState = .empty
    var arm = TerminalDialogArm()
    var lastSent: (attachment: CmuxAttachment, dialog: BlockedDialog, choice: TerminalDialogChoice)?

    static func isLocalLive(
        grid: CmuxGrid,
        usesAlternateScreen: Bool,
        scrollbar: (total: UInt64, offset: UInt64, len: UInt64)?,
        mapperRows: Int
    ) -> Bool {
        if grid.activeScreen == .alternate && usesAlternateScreen { return true }
        if let scrollbar {
            return scrollbar.len == UInt64(mapperRows)
                && scrollbar.total >= scrollbar.len
                && scrollbar.offset == scrollbar.total - scrollbar.len
        }
        return grid.showsLiveRows
    }

    mutating func detach() {
        arm.clear()
        dialog = nil
        layout = nil
        verifiedLayout = nil
        writeInState = .empty
        lastSent = nil
    }

    mutating func disarm() {
        arm.clear()
    }

    struct RefreshUpdate {
        let dialogOrLayoutChanged: Bool
        let armedNotice: Bool
        let tracksMouseChangedToTrue: Bool
        let sameDialogIdentity: Bool
    }

    mutating func applyRefresh(
        dialog nextDialog: BlockedDialog?,
        screen: ANSIScreen?,
        program: ChatProgram,
        newLayout: TerminalDialogLayout?,
        attachment: CmuxAttachment,
        tracksMouse: Bool
    ) -> RefreshUpdate {
        let previousDialog = dialog
        let previousLayout = layout
        dialog = nextDialog

        if let screen {
            writeInState = TerminalWriteInDetector.detect(screen: screen, dialog: nextDialog, program: program)
        } else {
            writeInState = .empty
        }

        if let newLayout, newLayout.verified, let fingerprint = nextDialog?.fingerprint {
            verifiedLayout = (fingerprint, newLayout)
        } else if nextDialog == nil || nextDialog?.fingerprint != verifiedLayout?.fingerprint
            || (newLayout != nil && newLayout?.tracksMouse != verifiedLayout?.layout.tracksMouse)
        {
            verifiedLayout = nil
        }

        let sameIdentity = previousDialog?.fingerprint != nil
            && previousDialog?.fingerprint == nextDialog?.fingerprint
        let tracksMouseChangedToTrue = tracksMouse && previousLayout?.tracksMouse == false

        var armedNotice = false
        if previousDialog != nextDialog || newLayout != previousLayout {
            let armedChoice = arm.choice
            if tracksMouseChangedToTrue {
                arm.clear()
                lastSent = nil
                armedNotice = armedChoice != nil
            } else if !sameIdentity {
                arm.clear()
                armedNotice = armedChoice != nil
            } else if let armedChoice,
                      let effective = Self.resolvedLayout(
                        current: newLayout, verified: verifiedLayout, fingerprint: nextDialog?.fingerprint),
                      effective.verified,
                      !effective.targets.contains(where: { $0.choice == armedChoice })
            {
                arm.clear()
                armedNotice = true
            }

            if let held = lastSent,
               held.attachment != attachment || held.dialog.fingerprint != nextDialog?.fingerprint
                || held.dialog.focus != nextDialog?.focus
            {
                lastSent = nil
            }
            layout = newLayout
            return RefreshUpdate(
                dialogOrLayoutChanged: true,
                armedNotice: armedNotice,
                tracksMouseChangedToTrue: tracksMouseChangedToTrue,
                sameDialogIdentity: sameIdentity)
        }
        return RefreshUpdate(
            dialogOrLayoutChanged: false,
            armedNotice: false,
            tracksMouseChangedToTrue: false,
            sameDialogIdentity: sameIdentity)
    }

    var effectiveLayout: TerminalDialogLayout? {
        Self.resolvedLayout(current: layout, verified: verifiedLayout, fingerprint: dialog?.fingerprint)
    }

    func effectiveLayout(for fingerprint: DialogFingerprint?) -> TerminalDialogLayout? {
        guard let fingerprint, dialog?.fingerprint == fingerprint else { return nil }
        return Self.resolvedLayout(current: layout, verified: verifiedLayout, fingerprint: fingerprint)
    }

    func activationTarget(for choice: TerminalDialogChoice, in fingerprint: DialogFingerprint?) -> TerminalDialogLayout.Target? {
        guard let effective = effectiveLayout(for: fingerprint), effective.tracksMouse else { return nil }
        return effective.targets.first { $0.choice == choice && $0.activationColumn != nil }
    }

    func canAnswer(_ choice: TerminalDialogChoice, in fingerprint: DialogFingerprint?) -> BlockedDialog? {
        guard let dialog, let fingerprint, dialog.fingerprint == fingerprint else { return nil }
        if effectiveLayout(for: fingerprint)?.targets.contains(where: { $0.choice == choice }) == true {
            return dialog
        }
        guard (try? TerminalDialogAnswer.plan(choice, on: dialog)) != nil else { return nil }
        return dialog
    }

    private static func resolvedLayout(
        current: TerminalDialogLayout?,
        verified: (fingerprint: DialogFingerprint, layout: TerminalDialogLayout)?,
        fingerprint: DialogFingerprint?
    ) -> TerminalDialogLayout? {
        if let current, current.verified { return current }
        if let fingerprint, let verified, verified.fingerprint == fingerprint {
            return verified.layout
        }
        return current
    }
}

@MainActor
final class TerminalDialogInteraction: NSObject, UIGestureRecognizerDelegate {
    private weak var view: HeelerTerminalView?
    var source: TerminalDialogSource?
    private let tap = UITapGestureRecognizer()
    private let outside = UITapGestureRecognizer()
    private let outline = UIView()
    private let hint = UILabel()
    private var elements: [TerminalChoiceElement] = []
    private var wasAccessible: Bool?
    private var frame: TerminalDialogFrame?
    private var screen: ANSIScreen?
    private var headsUp: ClaudeHeadsUp?
    private var noticeTargets: [ClaudeHeadsUp.Option] = []
    private var noticeDown: (shown: ClaudeHeadsUp.Shown, digit: String)?
    private var sentNotice: ClaudeHeadsUp?
    private var noticeAttempt: UUID?
    private var readsConclusively = true
    private var tracker = TerminalDialogLayoutTracker()
    private var dialog: BlockedDialog? { tracker.dialog }
    private var layout: TerminalDialogLayout? { tracker.effectiveLayout }
    var writeInState: TerminalWriteInState { tracker.writeInState }
    private var timeout: Task<Void, Never>?
    private var sending: Task<Void, Never>?
    private var down: TerminalDialogChoice?
    private var downLocation: CGPoint?
    private var staleTouch = false
    private var scrollbar: TerminalScrollbar?

    init(_ view: HeelerTerminalView) {
        self.view = view
        super.init()
        tap.addTarget(self, action: #selector(tapped))
        tap.delegate = self
        tap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue),
                                 NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        for other in view.gestureRecognizers ?? [] where other is UITapGestureRecognizer {
            other.require(toFail: tap)
        }
        view.addGestureRecognizer(tap)
        outside.delegate = self
        outside.cancelsTouchesInView = false
        outline.isUserInteractionEnabled = false
        outline.layer.borderColor = UIColor.systemYellow.cgColor
        outline.layer.borderWidth = 2
        outline.layer.cornerRadius = 3
        hint.isUserInteractionEnabled = false
        hint.isAccessibilityElement = false
        hint.textAlignment = .center
        hint.font = UIFont.preferredFont(forTextStyle: .caption1)
        hint.adjustsFontForContentSizeCategory = true
        hint.textColor = .label
        hint.backgroundColor = .secondarySystemBackground
        hint.layer.cornerRadius = 4
        hint.clipsToBounds = true
        outline.isHidden = true
        hint.isHidden = true
        view.addSubview(outline)
        view.addSubview(hint)
        NotificationCenter.default.addObserver(self, selector: #selector(resigningActive),
                                               name: UIApplication.willResignActiveNotification, object: nil)
    }

    @objc private func resigningActive() { detach() }

    func scrollbarChanged(_ bar: TerminalScrollbar) {
        guard bar != scrollbar else { return }
        scrollbar = bar
        clear()
        view?.reportViewportTextSoon()
    }

    func clear() {
        disarm()
        noticeAttempt = nil
        sending?.cancel()
        if down != nil || noticeDown != nil { staleTouch = true }
    }

    func detach() {
        clear()
        view?.clickConfirmation?.cancel()
        frame = nil
        screen = nil
        headsUp = nil
        noticeTargets = []
        sentNotice = nil
        tracker.detach()
        TerminalWriteInBridge.update(state: .empty, for: view?.inputController, focusHandler: nil)
        setAccessibility([])
    }

    private func disarm() {
        tracker.disarm()
        timeout?.cancel()
        outline.isHidden = true
        hint.isHidden = true
        if sending == nil { outside.view?.removeGestureRecognizer(outside) }
    }

    func refresh(_ text: String) {
        guard let view, let next = source?.frame(), view.window?.windowScene?.activationState == .foregroundActive,
              view.dialogMetricsReady,
              !view.dialogSelectionActive else { detach(); return }
        let grid = next.grid
        let mapper = view.gridPointMapper
        let localLive = TerminalDialogLayoutTracker.isLocalLive(
            grid: grid, usesAlternateScreen: view.dialogUsesAlternateScreen,
            scrollbar: scrollbar.map { ($0.total, $0.offset, $0.len) }, mapperRows: mapper.rows)
        guard localLive else { detach(); return }
        let replaced = frame?.sameTerminal(as: next) != true
        if replaced { detach() }
        let priorNotice = headsUp
        let priorTargets = noticeTargets
        var parsedDialog = dialog
        if replaced || frame?.sequence != next.sequence {
            let read = grid.chatScreen
            screen = read
            headsUp = next.program == .claude ? ClaudeHeadsUp.read(read) : nil
            if sentNotice != headsUp {
                sentNotice = nil
                noticeAttempt = nil
            }
            let parsed = BlockedDialogParser.parse(read, program: next.program)
            parsedDialog = parsed.dialog
            readsConclusively = parsed.excerpt == nil
        }
        frame = next
        let top = CmuxGridEncoder.firstRow(gridRows: grid.rows, localRows: mapper.rows, cursorRow: grid.cursor?.row)
        let viewport = text.components(separatedBy: "\n")
        if let headsUp, let screen, viewport.count == mapper.rows {
            noticeTargets = headsUp.targets(screen: screen, viewport: viewport, columns: mapper.columns, firstRow: top)
        } else { noticeTargets = [] }
        let newLayout = screen.flatMap { read in parsedDialog.map {
            TerminalDialogLayout(dialog: $0, screen: read, viewport: viewport, columns: mapper.columns,
                                 firstRow: top, live: viewport.count == mapper.rows, tracksMouse: grid.tracksMouse)
        } }
        view.clickConfirmation?.keep(dialog: parsedDialog, layout: newLayout, sequence: next.sequence,
                                     conclusive: readsConclusively)
        let update = tracker.applyRefresh(
            dialog: parsedDialog,
            screen: screen,
            program: next.program,
            newLayout: newLayout,
            attachment: next.attachment,
            tracksMouse: grid.tracksMouse)
        let writeInFocusHandler: (@MainActor (TerminalWriteInTarget) async -> Bool)?
        if tracker.writeInState.hasBlockedDialog {
            writeInFocusHandler = { [weak self] (target: TerminalWriteInTarget) async -> Bool in
                guard let self else { return false }
                return await self.focusWriteInTarget(target)
            }
        } else {
            writeInFocusHandler = nil
        }
        TerminalWriteInBridge.update(
            state: tracker.writeInState,
            for: view.inputController,
            focusHandler: writeInFocusHandler)
        if update.dialogOrLayoutChanged {
            let hadArmNotice = update.armedNotice
            if update.tracksMouseChangedToTrue {
                clear()
            } else if tracker.arm.choice == nil {
                disarm()
            } else if !outline.isHidden, let armedChoice = tracker.arm.choice,
                      let updatedRegion = region(of: armedChoice) {
                outline.frame = updatedRegion
                show(String(localized: "Tap again to choose"), beside: updatedRegion)
            }
            if let down, let downLocation, !update.sameDialogIdentity
                || (newLayout?.verified == true && target(at: downLocation) != down)
            {
                staleTouch = true
            }
            view.clickConfirmation?.moved()
            rebuildAccessibility()
            if hadArmNotice { notice(BlockedCardStore.changedMessage) }
        } else if priorNotice != headsUp || priorTargets != noticeTargets {
            rebuildAccessibility()
        }
    }

    /// What the cell at a viewport row and column is, as the parser names it.
    func reading(row: Int, column: Int) -> TerminalClickConfirmation.Reading? {
        refreshNow()
        guard let dialog, let choice = layout?.choice(row: row, column: column) else { return nil }
        if var writeIn = writeInState.target(for: choice) {
            writeIn.isExplicitlySelected = true
            _ = TerminalWriteInBridge.activate(writeIn, requestFocus: false, for: view?.inputController)
        }
        return TerminalClickConfirmation.reading(of: choice, in: dialog)
    }

    /// The cells a choice covers, in the terminal view's coordinates.
    func region(of choice: TerminalDialogChoice) -> CGRect? {
        let region = layout?.targets.filter { $0.choice == choice }.reduce(CGRect.null) { $0.union(rect($1)) }
        guard let region, !region.isNull else { return nil }
        return region
    }

    /// The cell that clicks a choice's label, in the terminal view's coordinates, while the dialog on
    /// screen is the one `fingerprint` names and the program reads the mouse.
    func activationPoint(of choice: TerminalDialogChoice, in fingerprint: DialogFingerprint?) -> CGPoint? {
        refreshNow()
        guard let target = tracker.activationTarget(for: choice, in: fingerprint) else { return nil }
        return labelPoint(of: target)
    }

    private func labelPoint(of target: TerminalDialogLayout.Target) -> CGPoint? {
        guard let mapper = view?.gridPointMapper, let column = target.activationColumn else { return nil }
        return CGPoint(x: mapper.gridOrigin.x + (CGFloat(column) + 0.5) * mapper.cellSize.width, y: rect(target).midY)
    }

    private func refreshNow() {
        guard let view, let text = view.terminalSession.readViewportText() else { detach(); return }
        refresh(text)
    }

    func handlesTap(at point: CGPoint) -> Bool {
        guard let view, !view.isTouchScrollMomentumRunning, !view.dialogSelectionActive else {
            return false
        }
        return noticeAction(at: point) != nil || target(at: point) != nil
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let view else { return false }
        if gestureRecognizer === outside {
            // Tapping outside the terminal cancels an armed double-tap outline,
            // never an already-dispatched Send task.
            if touch.view?.isDescendant(of: view) != true { disarm() }
            return false
        }
        guard source != nil else { return false }
        let wasArmed = tracker.arm.choice != nil
        refreshNow()
        noticeDown = nil
        let point = touch.location(in: view)
        if !view.isTouchScrollMomentumRunning, !view.dialogSelectionActive,
           let action = noticeAction(at: point) {
            down = nil
            downLocation = nil
            noticeDown = action
            staleTouch = false
            return true
        }
        let invalidated = wasArmed && tracker.arm.choice == nil
        let option = target(at: point)
        guard let option, !view.isTouchScrollMomentumRunning, !view.dialogSelectionActive else {
            down = nil
            downLocation = nil
            disarm()
            return false
        }
        down = option
        downLocation = point
        staleTouch = invalidated
        return true
    }

    @objc private func tapped() {
        let intended = down
        defer { down = nil; downLocation = nil; noticeDown = nil }
        refreshNow()
        if let held = noticeDown {
            guard !staleTouch, let view, let current = noticeAction(at: tap.location(in: view)),
                  current.shown == held.shown, current.digit == held.digit else {
                notice(BlockedCardStore.changedMessage)
                return
            }
            activateNotice(held.shown, digit: held.digit)
            return
        }
        guard let view, let intended, !staleTouch, target(at: tap.location(in: view)) == intended else {
            disarm()
            notice(BlockedCardStore.changedMessage)
            return
        }
        activate(intended)
    }

    private func noticeAction(at point: CGPoint) -> (shown: ClaudeHeadsUp.Shown, digit: String)? {
        guard let frame, let run = frame.claudeRun, let headsUp,
              let target = noticeTargets.first(where: { rect(row: $0.row, columns: $0.columns).contains(point) })
        else { return nil }
        return (.init(offer: headsUp, run: run, localWrites: frame.localWrites), target.digit)
    }

    private func activateNotice(_ shown: ClaudeHeadsUp.Shown, digit: String) {
        guard let frame, sending == nil || sending?.isCancelled == true, sentNotice != shown.offer else { return }
        sentNotice = shown.offer
        let attempt = UUID()
        noticeAttempt = attempt
        sending = Task { [weak self] in
            guard let self else { return }
            defer {
                sending = nil
                if noticeAttempt == attempt { noticeAttempt = nil }
            }
            do {
                try await shown.send(digit, io: frame.io) { [weak self] in
                    guard let self, noticeAttempt == attempt, view?.window?.windowScene?.activationState == .foregroundActive,
                          let next = source?.frame(), next.sameTerminal(as: frame), headsUp == shown.offer,
                          !noticeTargets.isEmpty, next.claudeRun == shown.run, next.localWrites == shown.localWrites
                    else { return false }
                    return !Task.isCancelled
                }
            } catch {
                if !Task.isCancelled { notice(ClaudeHeadsUp.feedback(for: error)) }
                if !(error is ClaudeHeadsUp.DeliveryUnknown) { sentNotice = nil }
            }
        }
    }

    private func target(at point: CGPoint) -> TerminalDialogChoice? {
        guard view?.inputController?.liveCmuxPane?.tracksMouse != true else { return nil }
        return layout?.keyTargets.first { rect($0).contains(point) }?.choice
    }

    private func rect(_ target: TerminalDialogLayout.Target) -> CGRect {
        rect(row: target.row, columns: target.columns)
    }

    private func rect(row: Int, columns: Range<Int>) -> CGRect {
        guard let mapper = view?.gridPointMapper else { return .zero }
        let origin = mapper.gridOrigin
        return CGRect(x: origin.x + CGFloat(columns.lowerBound) * mapper.cellSize.width,
                      y: origin.y + CGFloat(row) * mapper.cellSize.height,
                      width: CGFloat(columns.count) * mapper.cellSize.width, height: mapper.cellSize.height)
    }

    private func activate(_ choice: TerminalDialogChoice) {
        guard sending == nil || sending?.isCancelled == true, let frame, !frame.grid.tracksMouse,
              let dialog, let view,
              let target = layout?.targets.first(where: { $0.choice == choice }) else { return }

        if var writeIn = writeInState.target(for: choice) {
            // Tapping a write-in option once focuses the TUI field and opens write-in
            // answer mode in the Composer (or Direct Input if no Composer is attached).
            disarm()
            writeIn.isExplicitlySelected = true
            let handledByComposer = TerminalWriteInBridge.activate(
                writeIn, requestFocus: true, for: view.inputController)
            if writeIn.isFocusedOnScreen {
                if !handledByComposer { source?.focusInput() }
                return
            }
            typeAnswer(
                choice, on: dialog, frame: frame, mouseAllowed: false,
                suppressFocusFallback: handledByComposer)
            return
        }

        guard tracker.lastSent?.choice != choice else {
            notice(String(localized: "Waiting for the terminal to change."))
            return
        }
        if tracker.arm.tap(choice, now: .now) {
            disarm()
            tracker.lastSent = (frame.attachment, dialog, choice)
            typeAnswer(choice, on: dialog, frame: frame, mouseAllowed: false)
        } else {
            let region = layout?.targets.filter { $0.choice == choice }.reduce(CGRect.null) { $0.union(rect($1)) }
            outline.frame = region ?? rect(target)
            outline.isHidden = false
            view.bringSubviewToFront(outline)
            show(String(localized: "Tap again to choose"), beside: outline.frame)
            if let window = view.window { window.addGestureRecognizer(outside) }
            expire(after: TerminalDialogArm.lifetime)
        }
    }

    /// Focuses a write-in option on the TUI when the user sends from the Composer
    /// after tapping an unfocused write-in row.
    private func focusWriteInTarget(_ target: TerminalWriteInTarget) async -> Bool {
        if target.isFocusedOnScreen { return true }
        guard let frame, let dialog, let ordinal = target.ordinal ?? target.optionNumber else { return false }
        let choice = TerminalDialogChoice.option(ordinal)
        do {
            _ = try await TerminalDialogAnswer.send(choice, on: dialog, io: frame.io, fenced: frame.grid.tracksMouse) { [weak self] in
                guard let self, self.view?.window?.windowScene?.activationState == .foregroundActive,
                      let current = source?.frame(), current.sameTerminal(as: frame) else { return false }
                return !Task.isCancelled
            }
            return true
        } catch {
            return false
        }
    }

    /// Types a choice of the dialog on screen as its program takes it, where the program may read the mouse
    /// and still not take a click: the confirmation's Send for Antigravity CLI's menu. False when the
    /// screen is not that dialog, the pane has input it has not settled, or an answer is already on its
    /// way. The terminal's input count is checked again at the write, so input typed after Send stops it.
    func answer(_ choice: TerminalDialogChoice, in fingerprint: DialogFingerprint?,
                finished: @escaping @MainActor (TerminalClickConfirmation.Writing) -> Void) -> Bool {
        refreshNow()
        guard sending == nil || sending?.isCancelled == true,
              let frame, frame.localWrites != CmuxPaneInput.unsettled,
              let dialog = tracker.canAnswer(choice, in: fingerprint) else { return false }
        typeAnswer(choice, on: dialog, frame: frame, mouseAllowed: true, finished: finished)
        return true
    }

    func stopAnswer() { sending?.cancel() }

    private func typeAnswer(_ choice: TerminalDialogChoice, on dialog: BlockedDialog, frame: TerminalDialogFrame,
                            mouseAllowed: Bool, suppressFocusFallback: Bool = false,
                            finished: @escaping @MainActor (TerminalClickConfirmation.Writing) -> Void = { _ in }) {
        outside.view?.removeGestureRecognizer(outside)
        sending = Task { [weak self] in
            guard let self else { return }
            defer { sending = nil }
            var mayHaveTyped = false
            do {
                let plan = try TerminalDialogAnswer.plan(choice, on: dialog)
                let fence = try await TerminalDialogAnswer.send(choice, on: dialog, io: frame.io, fenced: mouseAllowed,
                                                                deliveryMayHaveStarted: { mayHaveTyped = $0 }) { [weak self] in
                    guard let self, self.view?.window?.windowScene?.activationState == .foregroundActive,
                          let current = source?.frame(), mouseAllowed || !current.grid.tracksMouse,
                          current.sameTerminal(as: frame),
                          !mouseAllowed || current.localWrites == frame.localWrites else { return false }
                    return !Task.isCancelled
                }
                if !Task.isCancelled, plan.focusesInput {
                    if var writeIn = writeInState.target(for: choice) {
                        writeIn.isExplicitlySelected = true
                        let handled = TerminalWriteInBridge.activate(
                            writeIn, requestFocus: true, for: view?.inputController)
                        if !handled && !suppressFocusFallback { source?.focusInput() }
                    } else if !suppressFocusFallback {
                        source?.focusInput()
                    }
                }
                finished(.sent(after: fence?.sequence))
            } catch {
                finished(mayHaveTyped ? .unknown : .notSent)
                tracker.lastSent = nil
                guard self.view?.window?.windowScene?.activationState == .foregroundActive, source?.frame() != nil else { return }
                if mayHaveTyped { notice(String(localized: "Answer stopped. Check the terminal before trying again.")) }
                else { notice((error as? HerdrCoreChatTyping.Refusal)?.message ?? BlockedCardStore.changedMessage) }
            }
        }
    }

    private func notice(_ message: String) {
        show(message, beside: .zero)
        expire(after: .seconds(4))
    }

    private func show(_ message: String, beside area: CGRect) {
        guard let view else { return }
        hint.text = message
        hint.numberOfLines = 0
        let width = max(1, view.bounds.width - 12)
        let size = hint.sizeThatFits(CGSize(width: max(1, width - 12), height: .greatestFiniteMagnitude))
        let h = size.height + 6
        hint.frame = CGRect(x: min(max(0, area.minX), max(0, width - size.width)), y: area.minY >= h ? area.minY - h : area.maxY,
                            width: min(size.width + 12, width), height: h)
        hint.isHidden = false
        view.bringSubviewToFront(hint)
        UIAccessibility.post(notification: .announcement, argument: message)
    }

    private func expire(after delay: Duration) {
        timeout?.cancel()
        timeout = Task { [weak self] in
            guard (try? await Task.sleep(for: delay)) != nil else { return }
            self?.disarm()
        }
    }

    private func rebuildAccessibility() {
        if let view, headsUp != nil, !noticeTargets.isEmpty {
            setAccessibility(noticeTargets.map { option in
                let button = TerminalChoiceElement(accessibilityContainer: view)
                button.accessibilityLabel = option.label
                button.accessibilityTraits = .button
                let area = rect(row: option.row, columns: option.columns)
                button.accessibilityFrameInContainerSpace = area
                button.activate = { [weak self, weak button] in
                    guard let self else { return false }
                    refreshNow()
                    guard let button, elements.contains(where: { $0 === button }),
                          let action = noticeAction(at: CGPoint(x: area.midX, y: area.midY)),
                          action.digit == option.digit else { return false }
                    activateNotice(action.shown, digit: action.digit)
                    return true
                }
                return button
            })
            return
        }
        guard let view, let layout, let dialog else { setAccessibility([]); return }
        var seen = Set<TerminalDialogChoice>()
        let buttons = layout.accessibilityTargets.compactMap { target -> TerminalChoiceElement? in
            let choice = target.choice
            guard seen.insert(choice).inserted else { return nil }
            let button = TerminalChoiceElement(accessibilityContainer: view)
            switch choice {
            case .option(let n):
                guard let option = dialog.option(n) else { return nil }
                button.accessibilityLabel = String(localized: "Option \(n), \(option.label)")
            case .tab(let label): button.accessibilityLabel = label
            case .notes: button.accessibilityLabel = String(localized: "Notes")
            }
            button.accessibilityTraits = .button
            button.accessibilityFrameInContainerSpace = layout.targets.filter { $0.choice == choice }
                .reduce(CGRect.null) { $0.union(rect($1)) }
            button.activate = { [weak self, weak button] in
                self?.refreshNow()
                guard let self, let button, elements.contains(where: { $0 === button }) else { return false }
                if layout.tracksMouse {
                    guard let view = self.view, let frame = self.frame, let point = labelPoint(of: target),
                          view.clickAccessibleOption(at: point, grid: frame.grid) else { return false }
                    if (try? TerminalDialogAnswer.plan(choice, on: dialog))?.focusesInput == true {
                        source?.focusInput()
                    }
                    return true
                }
                activate(choice)
                return true
            }
            return button
        }
        setAccessibility(buttons)
    }

    private func setAccessibility(_ buttons: [TerminalChoiceElement]) {
        guard let view else { return }
        elements = buttons
        if buttons.isEmpty {
            if let wasAccessible {
                view.accessibilityElements = nil
                view.isAccessibilityElement = wasAccessible
                self.wasAccessible = nil
            }
        } else {
            if wasAccessible == nil { wasAccessible = view.isAccessibilityElement }
            view.isAccessibilityElement = false
            view.accessibilityElements = buttons
        }
    }
}

private final class TerminalChoiceElement: UIAccessibilityElement {
    var activate: (() -> Bool)?
    override func accessibilityActivate() -> Bool { activate?() ?? false }
}
