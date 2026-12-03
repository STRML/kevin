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
    private var dialog: BlockedDialog?
    private var readsConclusively = true
    private var layout: TerminalDialogLayout?
    private var arm = TerminalDialogArm()
    private var timeout: Task<Void, Never>?
    private var sending: Task<Void, Never>?
    private var lastSent: (attachment: CmuxAttachment, dialog: BlockedDialog, choice: TerminalDialogChoice)?
    private var down: TerminalDialogChoice?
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
        dialog = nil
        layout = nil
        setAccessibility([])
    }

    private func disarm() {
        arm.clear()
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
        let localLive = (grid.activeScreen == .alternate && view.dialogUsesAlternateScreen) ||
            scrollbar.map { $0.len == UInt64(mapper.rows) && $0.total >= $0.len && $0.offset == $0.total - $0.len } == true
        guard localLive else { detach(); return }
        let replaced = frame?.sameTerminal(as: next) != true
        if replaced { detach() }
        let previous = dialog
        let priorNotice = headsUp
        let priorTargets = noticeTargets
        if replaced || frame?.sequence != next.sequence {
            let read = grid.chatScreen
            screen = read
            headsUp = next.program == .claude ? ClaudeHeadsUp.read(read) : nil
            if sentNotice != headsUp {
                sentNotice = nil
                noticeAttempt = nil
            }
            let parsed = BlockedDialogParser.parse(read, program: next.program)
            dialog = parsed.dialog
            readsConclusively = parsed.excerpt == nil
        }
        frame = next
        let top = CmuxGridEncoder.firstRow(gridRows: grid.rows, localRows: mapper.rows, cursorRow: grid.cursor?.row)
        let viewport = text.components(separatedBy: "\n")
        if let headsUp, let screen, viewport.count == mapper.rows {
            noticeTargets = headsUp.targets(screen: screen, viewport: viewport, columns: mapper.columns, firstRow: top)
        } else { noticeTargets = [] }
        let newLayout = screen.flatMap { read in dialog.map {
            TerminalDialogLayout(dialog: $0, screen: read, viewport: viewport, columns: mapper.columns,
                                 firstRow: top, live: viewport.count == mapper.rows, tracksMouse: grid.tracksMouse)
        } }
        view.clickConfirmation?.keep(dialog: dialog, layout: newLayout, sequence: next.sequence,
                                     conclusive: readsConclusively)
        if previous != dialog || newLayout != layout {
            let armed = arm.choice != nil
            if grid.tracksMouse && layout?.tracksMouse == false { clear() } else { disarm() }
            if down != nil { staleTouch = true }
            if let held = lastSent, held.attachment != next.attachment || held.dialog != dialog { lastSent = nil }
            layout = newLayout
            view.clickConfirmation?.moved()
            rebuildAccessibility()
            if armed { notice(BlockedCardStore.changedMessage) }
        } else if priorNotice != headsUp || priorTargets != noticeTargets {
            rebuildAccessibility()
        }
    }

    /// What the cell at a viewport row and column is, as the parser names it.
    func reading(row: Int, column: Int) -> TerminalClickConfirmation.Reading? {
        refreshNow()
        guard let dialog, let choice = layout?.choice(row: row, column: column) else { return nil }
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
        guard dialog?.fingerprint == fingerprint, let layout, layout.tracksMouse,
              let target = layout.targets.first(where: { $0.choice == choice && $0.activationColumn != nil }) else { return nil }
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
            if touch.view?.isDescendant(of: view) != true { clear() }
            return false
        }
        guard source != nil else { return false }
        let wasArmed = arm.choice != nil
        refreshNow()
        noticeDown = nil
        if !view.isTouchScrollMomentumRunning, !view.dialogSelectionActive,
           let action = noticeAction(at: touch.location(in: view)) {
            down = nil
            noticeDown = action
            staleTouch = false
            return true
        }
        let invalidated = wasArmed && arm.choice == nil
        let option = target(at: touch.location(in: view))
        guard let option, !view.isTouchScrollMomentumRunning, !view.dialogSelectionActive else {
            clear()
            return false
        }
        down = option
        staleTouch = invalidated
        return true
    }

    @objc private func tapped() {
        let intended = down
        defer { down = nil; noticeDown = nil }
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
        guard let frame, sending == nil, sentNotice != shown.offer else { return }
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
        guard sending == nil, let frame, !frame.grid.tracksMouse, let dialog, let view,
              let target = layout?.targets.first(where: { $0.choice == choice }) else { return }
        guard lastSent?.choice != choice else { notice(String(localized: "Waiting for the terminal to change.")); return }
        if arm.tap(choice, now: .now) {
            disarm()
            lastSent = (frame.attachment, dialog, choice)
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

    /// Types a choice of the dialog on screen as its program takes it, where the program may read the mouse
    /// and still not take a click: the confirmation's Send for Antigravity CLI's menu. False when the
    /// screen is not that dialog, the pane has input it has not settled, or an answer is already on its
    /// way. The terminal's input count is checked again at the write, so input typed after Send stops it.
    func answer(_ choice: TerminalDialogChoice, in fingerprint: DialogFingerprint?,
                finished: @escaping @MainActor (TerminalClickConfirmation.Writing) -> Void) -> Bool {
        refreshNow()
        guard sending == nil, let frame, frame.localWrites != CmuxPaneInput.unsettled, let dialog,
              dialog.fingerprint == fingerprint,
              layout?.targets.contains(where: { $0.choice == choice }) == true else { return false }
        typeAnswer(choice, on: dialog, frame: frame, mouseAllowed: true, finished: finished)
        return true
    }

    func stopAnswer() { sending?.cancel() }

    private func typeAnswer(_ choice: TerminalDialogChoice, on dialog: BlockedDialog, frame: TerminalDialogFrame,
                            mouseAllowed: Bool, finished: @escaping @MainActor (TerminalClickConfirmation.Writing) -> Void = { _ in }) {
        if let window = view?.window { window.addGestureRecognizer(outside) }
        sending = Task { [weak self] in
            guard let self else { return }
            defer { sending = nil; outside.view?.removeGestureRecognizer(outside) }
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
                if !Task.isCancelled, plan.focusesInput { source?.focusInput() }
                finished(.sent(after: fence?.sequence))
            } catch {
                finished(mayHaveTyped ? .unknown : .notSent)
                if !mayHaveTyped { lastSent = nil }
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
