import GameController
import SwiftUI
import UIKit

/// One chip in the keyboard's Agent switcher: the label it shows, the
/// status its dot carries, and whether it is pinned.
struct TerminalAgentSwitcherItem: Equatable, Sendable {
    let id: ConsoleAgent.ID
    let title: String
    let status: AgentStatus
    let isPinned: Bool
    /// The program name after the title when another chip reads the same;
    /// see `AgentTitleQualifier`.
    var qualifier: String? = nil
    var kind: String = ""
    var repoName: String? = nil
    var workspaceLabel: String? = nil
    var hostName: String? = nil
}

extension TerminalAgentSwitcherItem {
    @MainActor
    private struct TitleCacheKey: Equatable {
        let layout: AgentRowLayout
        let hostName: String
        let backend: AgentBackend?
        let hostUsername: String?
        let workspaceLabel: String?
        let tabLabel: String?
        let paneLabel: String?
        let tabPosition: Int?
        let workspaceTabCount: Int
        let repoName: String?
        let kind: String
        let name: String?
        let title: String
        let paneTitle: String?
        let terminalTitle: String?
        let terminalTitleStripped: String?
        let cwd: String
        let tokens: [String: String]?
    }

    @MainActor
    private struct ResolvedEntry: Equatable {
        let id: ConsoleAgent.ID
        let title: String
        let namesAgent: Bool
        let program: String
    }

    @MainActor
    private struct ItemsCacheKey: Equatable {
        let pinsID: ObjectIdentifier
        let pinsRevision: UInt64
        let agents: [ConsoleAgent]
        let hostFilter: Set<Host.ID>
        let shownID: ConsoleAgent.ID?
        let layoutsByHost: [Host.ID: AgentRowLayout]
    }

    @MainActor private static var cachedTitleKeyByAgent: [ConsoleAgent.ID: TitleCacheKey] = [:]
    @MainActor private static var cachedShownByAgent: [ConsoleAgent.ID: AgentTitleQualifier.Shown] = [:]
    @MainActor private static var cachedResolved: [ResolvedEntry] = []
    @MainActor private static var cachedQualifiers: [ConsoleAgent.ID: String] = [:]
    @MainActor private static var cachedItems: (key: ItemsCacheKey, items: [TerminalAgentSwitcherItem])?

    /// Status has a fixed-size dot; in the title it would resize a chip on
    /// every status change.
    private static let statusFields: Set<AgentRowToken> = [.status, .stateText, .stateIcon, .statusBadge]

    /// Maps a Console row through the same pin store the list uses, so a pin
    /// made on either surface shows up on the other.
    @MainActor
    init(
        agent: ConsoleAgent, pins: PinnedAgentsStore, layout: AgentRowLayout = .heelerDefault,
        qualifier: String? = nil
    ) {
        self.init(
            id: agent.id,
            title: AgentCardPresentation(agent: agent, layout: layout, hiding: Self.statusFields).switcherTitle,
            status: agent.agent.status,
            isPinned: pins.isPinned(hostID: agent.hostID, paneID: agent.agent.paneID),
            qualifier: qualifier,
            kind: agent.agent.kind,
            repoName: agent.repositoryCheckout?.repoName
                ?? (agent.agent.cwd.isEmpty ? nil : RemoteHostPath.lastComponent(of: agent.agent.cwd)),
            workspaceLabel: agent.workspaceLabel,
            hostName: agent.hostName)
    }

    /// The strip's chips, in the Console's order. A chip shows only Row 1,
    /// so chips whose Row 1 reads the same carry their program's name.
    ///
    /// `hostFilter` is the lists' Host filter: the strip offers the Agents
    /// on the Hosts the lists show, and empty offers every Host's. Neither
    /// the Agents list's status filter nor its search narrows the strip. The
    /// Agent on screen, `shownID`, keeps its chip on a Host outside the
    /// filter (a notification opens one there), so the strip always marks
    /// where the user is.
    @MainActor
    static func items(
        for agents: [ConsoleAgent], onHosts hostFilter: Set<Host.ID> = [],
        showing shownID: ConsoleAgent.ID? = nil, pins: PinnedAgentsStore,
        layout: (Host.ID) -> AgentRowLayout
    ) -> [TerminalAgentSwitcherItem] {
        let pinsRevision = pins.revision
        var layoutsByHost: [Host.ID: AgentRowLayout] = [:]
        for agent in agents where layoutsByHost[agent.hostID] == nil {
            layoutsByHost[agent.hostID] = layout(agent.hostID)
        }
        let cacheKey = ItemsCacheKey(
            pinsID: ObjectIdentifier(pins),
            pinsRevision: pinsRevision,
            agents: agents,
            hostFilter: hostFilter,
            shownID: shownID,
            layoutsByHost: layoutsByHost)
        if let cached = cachedItems, cached.key == cacheKey {
            return cached.items
        }

        let visibleAgents = hostFilter.isEmpty
            ? agents
            : agents.filter { hostFilter.contains($0.hostID) || $0.id == shownID }
        var resolved: [ResolvedEntry] = []
        resolved.reserveCapacity(visibleAgents.count)

        for agent in visibleAgents {
            let hostLayout = layoutsByHost[agent.hostID] ?? layout(agent.hostID)
            let titleKey = TitleCacheKey(
                layout: hostLayout,
                hostName: agent.hostName,
                backend: agent.backend,
                hostUsername: agent.hostUsername,
                workspaceLabel: agent.workspaceLabel,
                tabLabel: agent.tabLabel,
                paneLabel: agent.paneLabel,
                tabPosition: agent.tabPosition,
                workspaceTabCount: agent.workspaceTabCount,
                repoName: agent.repoName,
                kind: agent.agent.kind,
                name: agent.agent.name,
                title: agent.agent.title,
                paneTitle: agent.agent.paneTitle,
                terminalTitle: agent.agent.terminalTitle,
                terminalTitleStripped: agent.agent.terminalTitleStripped,
                cwd: agent.agent.cwd,
                tokens: agent.agent.tokens)
            let shown: AgentTitleQualifier.Shown
            if cachedTitleKeyByAgent[agent.id] == titleKey,
                let cached = cachedShownByAgent[agent.id]
            {
                shown = cached
            } else {
                let card = AgentCardPresentation(agent: agent, layout: hostLayout, hiding: Self.statusFields)
                shown = .init(title: card.switcherTitle, namesAgent: card.namesAgent(inFirst: 1))
                cachedTitleKeyByAgent[agent.id] = titleKey
                cachedShownByAgent[agent.id] = shown
            }
            resolved.append(
                ResolvedEntry(
                    id: agent.id,
                    title: shown.title,
                    namesAgent: shown.namesAgent,
                    program: AgentNotificationIdentity.kindLabel(agent.agent.kind)))
        }

        if cachedTitleKeyByAgent.count > visibleAgents.count * 2 + 16 {
            let live = Set(visibleAgents.map(\.id))
            cachedTitleKeyByAgent = cachedTitleKeyByAgent.filter { live.contains($0.key) }
            cachedShownByAgent = cachedShownByAgent.filter { live.contains($0.key) }
        }

        let qualifiers: [ConsoleAgent.ID: String]
        if resolved == cachedResolved {
            qualifiers = cachedQualifiers
        } else {
            let programsByTitle = Dictionary(grouping: resolved, by: \.title)
                .mapValues { Set($0.map(\.program)) }
            var computed: [ConsoleAgent.ID: String] = [:]
            for entry in resolved where !entry.namesAgent {
                guard let programs = programsByTitle[entry.title], programs.count > 1 else { continue }
                computed[entry.id] = entry.program
            }
            cachedResolved = resolved
            cachedQualifiers = computed
            qualifiers = computed
        }

        let built = zip(visibleAgents, resolved).map { agent, entry in
            TerminalAgentSwitcherItem(
                id: agent.id,
                title: entry.title,
                status: agent.agent.status,
                isPinned: pins.isPinned(hostID: agent.hostID, paneID: agent.agent.paneID),
                qualifier: qualifiers[agent.id],
                kind: agent.agent.kind,
                repoName: agent.repositoryCheckout?.repoName
                    ?? (agent.agent.cwd.isEmpty ? nil : RemoteHostPath.lastComponent(of: agent.agent.cwd)),
                workspaceLabel: agent.workspaceLabel,
                hostName: agent.hostName)
        }
        cachedItems = (cacheKey, built)
        return built
    }
}

/// Pure update-diffing rules for `TerminalAgentSwitcherBar` and `TerminalAgentChip`.
enum TerminalAgentSwitcherUpdateDiff {
    struct ChipPatch: Equatable, Sendable {
        let updatesTitle: Bool
        let updatesSelection: Bool
        let updatesQualifier: Bool
        let updatesPin: Bool
        let updatesStatus: Bool
        let updatesAccessibilityLabel: Bool
        let updatesAccessibilityValue: Bool
    }

    static func shouldSkipScheduledUpdate(
        hasChips: Bool,
        hasPendingUpdate: Bool,
        currentItems: [TerminalAgentSwitcherItem],
        currentSelectedID: ConsoleAgent.ID?,
        nextItems: [TerminalAgentSwitcherItem],
        nextSelectedID: ConsoleAgent.ID?
    ) -> Bool {
        hasChips && !hasPendingUpdate && currentItems == nextItems && currentSelectedID == nextSelectedID
    }

    static func chipPatch(
        from previousItem: TerminalAgentSwitcherItem?,
        previousSelected: Bool?,
        to item: TerminalAgentSwitcherItem,
        selected: Bool
    ) -> ChipPatch? {
        if previousItem == item, previousSelected == selected {
            return nil
        }
        return ChipPatch(
            updatesTitle: previousItem?.title != item.title,
            updatesSelection: previousSelected != selected,
            updatesQualifier: previousItem == nil || previousItem?.qualifier != item.qualifier,
            updatesPin: previousItem == nil || previousItem?.isPinned != item.isPinned,
            updatesStatus: previousItem?.status != item.status,
            updatesAccessibilityLabel:
                previousItem == nil
                || previousItem?.title != item.title
                || previousItem?.qualifier != item.qualifier,
            updatesAccessibilityValue:
                previousItem == nil
                || previousItem?.status != item.status
                || previousItem?.isPinned != item.isPinned)
    }
}

/// How often the strip takes new items: at most four a second, the latest
/// always, so a stream of status and title changes costs a bounded number of
/// layout passes.
struct TerminalAgentSwitcherUpdateThrottle {
    static let interval: Duration = .milliseconds(250)

    private var lastApplied: ContinuousClock.Instant?

    func delay(at now: ContinuousClock.Instant) -> Duration {
        guard let lastApplied else { return .zero }
        return max(.zero, Self.interval - (now - lastApplied))
    }

    mutating func didApply(at now: ContinuousClock.Instant) {
        lastApplied = now
    }
}

/// What an Agent surface hands its switcher: the Agents to offer, the one
/// currently on screen, where a tap goes, and where a Pin / Unpin goes.
struct TerminalAgentSwitcher {
    var items: [TerminalAgentSwitcherItem]
    var selectedID: ConsoleAgent.ID?
    var onSelect: @MainActor (ConsoleAgent.ID) -> Void
    var onTogglePin: @MainActor (ConsoleAgent.ID) -> Void
}

/// Whether a hardware keyboard is attached right now.
struct HardwareKeyboard {
    let isConnected: @MainActor () -> Bool

    /// None: every screen behaves as it does on touch.
    static let absent = HardwareKeyboard { false }

    /// The device's. `GCKeyboard.coalesced` is never nil on the Simulator,
    /// whose software keyboard would then come up over every Agent that
    /// opens, so there the `-simulatesHardwareKeyboard YES` launch argument
    /// says one is attached.
    static let system = HardwareKeyboard {
        #if targetEnvironment(simulator)
        UserDefaults.standard.bool(forKey: "simulatesHardwareKeyboard")
        #else
        GCKeyboard.coalesced != nil
        #endif
    }
}

/// Carries the user's "I am still typing" intent across the Agent surface
/// teardown a switch forces. Deliberately not observable: arming it must not
/// invalidate the SwiftUI view that is about to be replaced anyway, and the
/// new surface has to read the intent before its first layout.
@MainActor
final class TerminalKeyboardHandoff {
    private var armedID: ConsoleAgent.ID?
    private var armedMode: TerminalKeyboardMode = .text
    private let hardwareKeyboard: HardwareKeyboard
    /// The user put the keyboard away; see `opensFocused`.
    private var isKeptDown = false
    /// Whether a sheet or an alert stands over the Agent's screen. Its owner
    /// sets this; see `opensFocused`.
    var isCovered: @MainActor () -> Bool = { false }

    init(hardwareKeyboard: HardwareKeyboard = .absent) {
        self.hardwareKeyboard = hardwareKeyboard
    }

    /// Whether an Agent that opens with no handoff takes the keyboard
    /// anyway. With a hardware keyboard attached, focus brings up iPadOS's
    /// shortcut bar and no software keyboard, so nothing covers the screen
    /// and the first key typed should reach the Agent (#646). A keyboard the
    /// user put away stays away until it comes up again or a keyboard
    /// connects. An Agent's screen rebuilt under a sheet leaves the keys
    /// with the sheet: no handoff says the user meant them for the Agent.
    var opensFocused: Bool { !isKeptDown && hardwareKeyboard.isConnected() && !isCovered() }

    /// The user hid the keyboard with its button or a pull, not a screen
    /// putting it away on its own.
    func keyboardWasPutAway() {
        isKeptDown = true
    }

    /// The keyboard came up, or a hardware keyboard connected.
    func keyboardCameUp() {
        isKeptDown = false
    }

    func arm(for id: ConsoleAgent.ID, mode: TerminalKeyboardMode = .text) {
        armedID = id
        armedMode = mode
    }

    /// Read before the destination builds its input view. Consuming focus
    /// later must not briefly present the Apple keyboard for a tools handoff.
    func mode(for id: ConsoleAgent.ID) -> TerminalKeyboardMode? {
        armedID == id ? armedMode : nil
    }

    func cancel(for id: ConsoleAgent.ID) {
        guard armedID == id else { return }
        armedID = nil
    }

    /// Reads and clears the intent — a handoff is good for exactly one screen,
    /// so a later push from the Agent list starts with the keyboard down.
    func consume(_ id: ConsoleAgent.ID) -> Bool {
        guard armedID == id else { return false }
        armedID = nil
        return true
    }

    private var shellTerminalArmed = false

    /// Whether a screen is about to take the keyboard over. The screen being
    /// left must then keep first responder until that screen claims it,
    /// instead of dismissing on its way out: a dismissal starts UIKit's hide
    /// animation, and the next claim can only re-present the keyboard after
    /// it has fully dropped.
    var isArmed: Bool { armedID != nil || shellTerminalArmed }

    /// Whether the next Shell Terminal screen takes the keyboard over; read
    /// by the screen that stands in for it while its connection is prepared.
    var isShellTerminalArmed: Bool { shellTerminalArmed }

    /// The keyboard is up and a Shell Terminal is about to be presented. Not
    /// keyed by identity: the destination is often unknown when the intent
    /// is captured (New Terminal creates it first; Open Terminal may ask
    /// which one), so the next Shell Terminal screen to come up takes it.
    func armShellTerminal() {
        shellTerminalArmed = true
    }

    /// The Shell Terminal never came up (creation failed), so the intent
    /// must not raise the keyboard on an unrelated later open.
    func cancelShellTerminal() {
        shellTerminalArmed = false
    }

    func consumeShellTerminal() -> Bool {
        defer { shellTerminalArmed = false }
        return shellTerminalArmed
    }
}

/// Where a window's Agent strip is scrolled to, carried across the Agent
/// surface teardown a switch forces. The strip that comes back starts where
/// the last one stood, so a chip that was fully on screen stays where the
/// user tapped it instead of landing against the strip's edge. Not
/// observable, like `TerminalKeyboardHandoff`: a strip reads it once, as it
/// is made.
@MainActor
final class TerminalAgentSwitcherScroll {
    var offset: CGFloat = 0
}

extension EnvironmentValues {
    /// The window's strip position, for each strip made in it. Nil outside
    /// the Console, where a strip starts at its first chip.
    @Entry var agentSwitcherScroll: TerminalAgentSwitcherScroll? = nil
}

/// The switcher row: a horizontally scrolling strip of Agent chips, resting
/// on the terminal's bottom edge so switching Agents never costs a trip back
/// to the Console.
///
/// It rides the terminal rather than the keyboard accessory on purpose: an
/// Agent is worth switching to whether or not the user is typing, and living
/// on the keyboard meant UIKit tore the strip down and rebuilt it — losing its
/// scroll position — every time the keyboard moved.
@MainActor
final class TerminalAgentSwitcherBar: UIView, UIScrollViewDelegate,
    UIContextMenuInteractionDelegate
{
    static let preferredHeight: CGFloat = 40

    static func preferredHeight(for traits: UITraitCollection) -> CGFloat {
        let chipHeight = TerminalAgentChip.scaledHeight(for: traits)
        return max(preferredHeight, chipHeight + 12)
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: Self.preferredHeight(for: traitCollection))
    }

    var onSelect: (@MainActor (ConsoleAgent.ID) -> Void)?
    var onTogglePin: (@MainActor (ConsoleAgent.ID) -> Void)?

    /// The strip as it currently reads, in order.
    private(set) var chips: [TerminalAgentChip] = []

    /// The stack's arranged chips, in layout order. `chips` is the model;
    /// this is what the stack is actually laying out, so a leftover hole
    /// after a reorder shows up here.
    var arrangedChips: [TerminalAgentChip] {
        row.arrangedSubviews.compactMap { $0 as? TerminalAgentChip }
    }

    /// Gutter between the strip's ends and the first and last chip.
    private static let rowInset: CGFloat = 8

    private let scrollView = StripScrollView()
    private let row = UIStackView()
    private let fadeMaskLayer = CAGradientLayer()
    private var items: [TerminalAgentSwitcherItem] = []
    private var selectedID: ConsoleAgent.ID?
    private var scrollsToSelectionOnLayout = false
    /// Where the window's last strip stood, which this one starts from. Kept
    /// through every layout pass until the user scrolls or the selection
    /// changes here: the strip is measured over several passes, and an early
    /// one clamps the offset against a content width still short of its chips.
    private var restoredOffset: CGFloat?
    /// Told where this strip stands, for the next one; see
    /// `TerminalAgentSwitcherScroll`.
    var scroll: TerminalAgentSwitcherScroll? {
        didSet { restoredOffset = scroll?.offset }
    }
    private var pendingUpdate: (items: [TerminalAgentSwitcherItem], selectedID: ConsoleAgent.ID?)?
    private var throttle = TerminalAgentSwitcherUpdateThrottle()
    private var isFlushScheduled = false
    private var holdsOrderForDrag = false
    private var isWritingOffset = false
    private struct RevealSignature: Equatable {
        let offset: CGFloat
        let contentWidth: CGFloat
        let visibleWidth: CGFloat
    }
    private static let maximumRevealPasses = 8
    private var userScrolled = false
    private var handOffset: CGFloat?
    private var lastWidth: CGFloat = 0
    private var lastReveal: RevealSignature?
    private var revealPasses = 0
    /// Counted for the churn test and for a trace of a runaway strip.
    private(set) var appliedUpdateCount = 0
    private(set) var layoutPassCount = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        configureScrollView()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    /// Takes SwiftUI's latest items from `updateUIView`, which runs inside
    /// SwiftUI's own graph update. Laying the strip out from inside that
    /// update can reach the hosting view above, which then renders the same
    /// graph from inside its update, and AttributeGraph spins on the cycle
    /// (the app hangs at 100% CPU). So the latest items apply on a later
    /// main-queue turn, outside the update, and no more than four times a
    /// second (`TerminalAgentSwitcherUpdateThrottle`): the last one always
    /// lands. A reorder jumps; it never slides. The first items apply at
    /// once, so the strip never draws empty.
    func scheduleUpdate(items: [TerminalAgentSwitcherItem], selectedID: ConsoleAgent.ID?) {
        guard appliedUpdateCount > 0 || pendingUpdate != nil else {
            throttle.didApply(at: .now)
            update(items: items, selectedID: selectedID)
            return
        }
        if TerminalAgentSwitcherUpdateDiff.shouldSkipScheduledUpdate(
            hasChips: !chips.isEmpty,
            hasPendingUpdate: pendingUpdate != nil,
            currentItems: self.items,
            currentSelectedID: self.selectedID,
            nextItems: items,
            nextSelectedID: selectedID)
        {
            return
        }
        pendingUpdate = (items, selectedID)
        scheduleFlush()
    }

    private func scheduleFlush(after minimumDelay: Duration = .zero) {
        guard !isFlushScheduled, !holdsOrderForDrag, pendingUpdate != nil else { return }
        isFlushScheduled = true
        let delay = max(minimumDelay, throttle.delay(at: .now))
        let seconds = Double(delay.components.seconds) + Double(delay.components.attoseconds) / 1e18
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            self?.flush()
        }
    }

    private func flush() {
        isFlushScheduled = false
        guard let pending = pendingUpdate, !holdsOrderForDrag else { return }
        // A finger can rest on a chip before UIKit recognizes a drag. A tap
        // has no drag-end delegate callback, so check again on the next tick.
        if scrollView.isTracking {
            scheduleFlush(after: TerminalAgentSwitcherUpdateThrottle.interval)
            return
        }
        guard throttle.delay(at: .now) == .zero else {
            scheduleFlush()
            return
        }
        pendingUpdate = nil
        throttle.didApply(at: .now)
        update(items: pending.items, selectedID: pending.selectedID)
    }

    func update(items: [TerminalAgentSwitcherItem], selectedID: ConsoleAgent.ID?) {
        guard items != self.items || selectedID != self.selectedID else { return }
        appliedUpdateCount += 1
        let span = PerfTrace.begin("switcher.update")
        defer { PerfTrace.end(span) }
        let selectionChanged = selectedID != self.selectedID
        // A strip that stays through a switch already stands where the user
        // left it.
        if selectionChanged, self.selectedID != nil {
            restoredOffset = nil
        }
        let previousIDs = chips.map(\.id)
        let previousPinByID = Dictionary(
            self.items.map { ($0.id, $0.isPinned) }, uniquingKeysWith: { first, _ in first })
        self.items = items
        self.selectedID = selectedID

        // Chips are reused by Agent identity so a status change does not
        // restart the Working dot's pulse or throw away the scroll offset.
        var reusable = Dictionary(chips.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var ordered: [TerminalAgentChip] = []
        for item in items {
            let chip = reusable.removeValue(forKey: item.id) ?? makeChip(id: item.id)
            ordered.append(chip)
        }
        let stale = Array(reusable.values)
        chips = ordered

        let orderChanged = ordered.map(\.id) != previousIDs
        let layoutChanged =
            orderChanged
            || items.contains { previousPinByID[$0.id] != $0.isPinned }
        for (item, chip) in zip(items, ordered) {
            chip.apply(item, selected: item.id == selectedID)
        }
        if !stale.isEmpty || orderChanged {
            syncArrangedSubviews(ordered, removing: stale)
        }
        // A reorder moves chips inside a row whose width stays the same, so
        // nothing lays the strip out again on its own, and the open Agent's
        // chip can land off screen: an Agent restarted in its pane arrives
        // last, then moves to its sorted place.
        if layoutChanged, scrollsToSelectionOnLayout {
            setNeedsLayout()
        }

        if selectionChanged {
            userScrolled = false
            handOffset = nil
            scrollsToSelectionOnLayout = true
            lastReveal = nil
            revealPasses = 0
            setNeedsLayout()
        }
    }

    /// `insertArrangedSubview` of an already-arranged view moves it
    /// (UIKit's contract). Remove then reinsert is the same move, written
    /// so the destination index is obvious.
    private func syncArrangedSubviews(
        _ ordered: [TerminalAgentChip], removing stale: [TerminalAgentChip]
    ) {
        for chip in stale {
            row.removeArrangedSubview(chip)
            chip.removeFromSuperview()
        }
        for (index, chip) in ordered.enumerated() {
            if let current = row.arrangedSubviews.firstIndex(of: chip) {
                if current == index { continue }
                row.removeArrangedSubview(chip)
            }
            row.insertArrangedSubview(chip, at: index)
        }
    }

    /// An Agent switch builds a whole new terminal, so the strip that comes
    /// back starts at offset zero — with the chip the user just picked off
    /// screen if the list is long. It starts from where the window's last
    /// strip stood instead (`restoredOffset`), and moves only when the open
    /// Agent's chip is not fully in view there. The strip is measured over
    /// several passes (no width at all on the first update, chip widths
    /// later still), so rather than firing once, it keeps the open Agent in
    /// view on every layout until the user scrolls it themselves.
    override func layoutSubviews() {
        super.layoutSubviews()
        layoutPassCount += 1
        defer { updateEdgeFadeMask() }
        if bounds.width != lastWidth {
            lastWidth = bounds.width
            rearmReveal()
        }
        guard scrollsToSelectionOnLayout,
              let selectedID,
              let chip = chips.first(where: { $0.id == selectedID })
        else {
            restoreHandOffset()
            return
        }
        // The chips lay out inside the row's own pass, and they have no frame
        // to scroll to until that has run.
        row.layoutIfNeeded()
        let visibleWidth = scrollView.bounds.width
        let contentWidth = scrollView.contentSize.width
        let chipFrame = chip.convert(chip.bounds, to: scrollView)
        // A content width the scroll view has not published yet means the row
        // is still short of its chips: mid-pass the open Agent looks like it
        // fits when it does not. Stay armed and wait for the real measure.
        guard visibleWidth > 0, contentWidth > 0, chipFrame.width > 0 else { return }

        // Scrolled by hand rather than with `scrollRectToVisible`: that one is
        // a no-op mid-layout, which is exactly when the strip needs it. A
        // chip wholly in view stays where it is, with or without its gutter,
        // so it does not shift under the user; one that is cut off moves the
        // least that brings it and its gutter into view.
        let leading = chipFrame.minX - TerminalAgentChip.spacing
        let trailing = chipFrame.maxX + TerminalAgentChip.spacing
        // Where the last strip stood is first held to what this one can
        // show: its chips may be fewer, and a chip in view at the nearest
        // offset this strip reaches must not move either.
        let maxOffsetX = max(contentWidth - visibleWidth, 0)
        var offsetX = min(max(restoredOffset ?? scrollView.contentOffset.x, 0), maxOffsetX)
        if chipFrame.maxX > offsetX + visibleWidth {
            offsetX = trailing - visibleWidth
        }
        if chipFrame.minX < offsetX {
            offsetX = leading
        }
        offsetX = min(max(offsetX, 0), maxOffsetX)
        let scale = max(traitCollection.displayScale, 1)
        offsetX = (offsetX * scale).rounded() / scale
        // A strip already taken off screen is no longer where the user is.
        if window != nil {
            scroll?.offset = offsetX
        }
        disarmWhenSettled(offset: offsetX, contentWidth: contentWidth, visibleWidth: visibleWidth)
        guard abs(offsetX - scrollView.contentOffset.x) >= 0.5 / scale else { return }
        isWritingOffset = true
        scrollView.contentOffset.x = offsetX
        isWritingOffset = false
    }

    /// A strip measured late (chips settle after fonts load) still reveals the
    /// open Agent, as long as the user has not taken the strip over.
    private func contentWidthChanged() {
        rearmReveal()
        setNeedsLayout()
    }

    private func rearmReveal() {
        guard !userScrolled, selectedID != nil else { return }
        scrollsToSelectionOnLayout = true
        lastReveal = nil
        revealPasses = 0
    }

    /// Where the user left a hand-scrolled strip survives an empty inventory
    /// and its return: UIKit clamps the offset to zero when the chips go, and
    /// no reveal is armed to bring it back.
    private func restoreHandOffset() {
        guard let target = handOffset, !chips.isEmpty,
              !scrollView.isDragging, !scrollView.isDecelerating
        else { return }
        let visibleWidth = scrollView.bounds.width
        let contentWidth = scrollView.contentSize.width
        guard visibleWidth > 0, contentWidth > 0 else { return }
        let scale = max(traitCollection.displayScale, 1)
        let offsetX = (min(max(target, 0), max(contentWidth - visibleWidth, 0)) * scale).rounded() / scale
        guard abs(offsetX - scrollView.contentOffset.x) >= 0.5 / scale else { return }
        isWritingOffset = true
        scrollView.contentOffset.x = offsetX
        isWritingOffset = false
    }

    var contentOffsetX: CGFloat { scrollView.contentOffset.x }

    /// What a drag does to the strip, for tests that cannot drag.
    func scrollByHand(to offsetX: CGFloat) {
        userScrolled = true
        scrollsToSelectionOnLayout = false
        scrollView.contentOffset.x = offsetX
        handOffset = offsetX
        scroll?.offset = offsetX
    }

    /// Keeping the open Agent in view ends once two passes in a row agree on
    /// where the strip belongs and how wide it is, or after eight passes: a
    /// strip that never settles would otherwise lay itself out forever.
    private func disarmWhenSettled(offset: CGFloat, contentWidth: CGFloat, visibleWidth: CGFloat) {
        let signature = RevealSignature(offset: offset, contentWidth: contentWidth, visibleWidth: visibleWidth)
        revealPasses += 1
        if signature == lastReveal || revealPasses >= Self.maximumRevealPasses {
            scrollsToSelectionOnLayout = false
            lastReveal = nil
            revealPasses = 0
            return
        }
        lastReveal = signature
    }

    /// An Agent switch rebuilds the screen around the strip, which comes back
    /// at its start.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            setNeedsLayout()
        } else if holdsOrderForDrag {
            finishDrag()
        }
    }

    /// The user looking around the strip outranks keeping the open Agent in
    /// view; the next switch arms it again.
    func scrollViewWillBeginDragging(_: UIScrollView) {
        holdsOrderForDrag = true
        userScrolled = true
        scrollsToSelectionOnLayout = false
        restoredOffset = nil
    }

    func scrollViewDidEndDragging(_: UIScrollView, willDecelerate: Bool) {
        if !willDecelerate { finishDrag() }
    }

    func scrollViewDidEndDecelerating(_: UIScrollView) {
        finishDrag()
    }

    private func finishDrag() {
        holdsOrderForDrag = false
        scheduleFlush()
    }

    /// A scroll position the user did not ask for — UIKit clamping the strip
    /// against a content size it has only just published. Bounds do not change
    /// for that, so this is the only signal that the open Agent may have slid
    /// off screen.
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateEdgeFadeMask()
        guard !isWritingOffset else { return }
        guard scrollsToSelectionOnLayout,
              !scrollView.isDragging, !scrollView.isDecelerating
        else {
            // Where the user put the strip, for the next one to start from.
            // A strip not yet laid out still reads zero, which is nobody's
            // choice.
            let isByHand = scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating
            if !scrollsToSelectionOnLayout, isByHand, window != nil {
                handOffset = scrollView.contentOffset.x
                scroll?.offset = scrollView.contentOffset.x
            }
            return
        }
        setNeedsLayout()
    }

    private func makeChip(id: ConsoleAgent.ID) -> TerminalAgentChip {
        let chip = TerminalAgentChip(id: id)
        chip.addTarget(self, action: #selector(chipTapped), for: .touchUpInside)
        // Context menu, not a long-press recognizer: the system menu does not
        // delay the tap that switches Agents.
        chip.addInteraction(UIContextMenuInteraction(delegate: self))
        return chip
    }

    /// The chip long-press: one item, Pin or Unpin, matching the Console row.
    func pinMenu(for item: TerminalAgentSwitcherItem) -> UIMenu {
        let title = item.isPinned ? String(localized: "Unpin") : String(localized: "Pin")
        let image = UIImage(systemName: item.isPinned ? "pin.slash" : "pin")
        return UIMenu(children: [
            UIAction(title: title, image: image) { [weak self] _ in
                self?.performPinToggle(for: item)
            }
        ])
    }

    /// The Pin / Unpin action: same path the menu item takes.
    func performPinToggle(for item: TerminalAgentSwitcherItem) {
        onTogglePin?(item.id)
    }

    /// The item the interaction's chip currently represents. Nil when the
    /// view is not a chip or that Agent has left the strip.
    func pinItem(for interaction: UIContextMenuInteraction) -> TerminalAgentSwitcherItem? {
        guard let chip = interaction.view as? TerminalAgentChip,
              let item = items.first(where: { $0.id == chip.id })
        else { return nil }
        return item
    }

    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        configurationForMenuAtLocation _: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard let item = pinItem(for: interaction) else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) {
            [weak self] _ in
            self?.pinMenu(for: item)
        }
    }

    @objc private func chipTapped(_ chip: TerminalAgentChip) {
        guard chip.id != selectedID else { return }
        onSelect?(chip.id)
    }

    private func configureScrollView() {
        fadeMaskLayer.startPoint = CGPoint(x: 0, y: 0.5)
        fadeMaskLayer.endPoint = CGPoint(x: 1, y: 0.5)

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.alwaysBounceHorizontal = true
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.delegate = self
        scrollView.onContentWidthChange = { [weak self] in self?.contentWidthChanged() }
        addSubview(scrollView)

        row.translatesAutoresizingMaskIntoConstraints = false
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = TerminalAgentChip.spacing
        scrollView.addSubview(row)

        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            row.leadingAnchor.constraint(
                equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: Self.rowInset),
            row.trailingAnchor.constraint(
                equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -Self.rowInset),
            row.centerYAnchor.constraint(equalTo: scrollView.frameLayoutGuide.centerYAnchor),
            row.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor),
        ])

        addInteraction(UILargeContentViewerInteraction())
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.invalidateIntrinsicContentSize()
            self.setNeedsLayout()
        }
    }

    private func updateEdgeFadeMask() {
        let width = bounds.width
        guard width > 0 else {
            if layer.mask != nil {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                layer.mask = nil
                CATransaction.commit()
            }
            return
        }
        let scrolled = max(0, scrollView.contentOffset.x)
        let fadeStrength = min(1, scrolled / 12)
        guard fadeStrength > 0.01 else {
            if layer.mask != nil {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                layer.mask = nil
                CATransaction.commit()
            }
            return
        }
        let fadeFraction = min(16 / width, 0.25)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fadeMaskLayer.frame = bounds
        fadeMaskLayer.colors = [
            UIColor.black.withAlphaComponent(1 - fadeStrength).cgColor,
            UIColor.black.cgColor,
            UIColor.black.cgColor,
        ]
        fadeMaskLayer.locations = [0, NSNumber(value: Double(fadeFraction)), 1]
        if layer.mask !== fadeMaskLayer {
            layer.mask = fadeMaskLayer
        }
        CATransaction.commit()
    }
}

/// A scroll view that says when its content width lands. Nothing else
/// announces the pass that finally sizes the strip, and the bounds do not
/// change for it, so no layout would otherwise be asked for.
private final class StripScrollView: UIScrollView {
    var onContentWidthChange: (() -> Void)?

    override var contentSize: CGSize {
        didSet {
            guard contentSize.width != oldValue.width else { return }
            onContentWidthChange?()
        }
    }
}

/// One Agent chip: a status dot and a label in a capsule, filled when it is
/// the Agent on screen. A pin glyph marks a pinned Agent.
final class TerminalAgentChip: UIControl {
    static let spacing: CGFloat = 6
    private static let baseHeight: CGFloat = 28
    private static let maximumScaledHeight: CGFloat = 32
    private static let baseMaximumWidth: CGFloat = 148
    private static let maximumScaledWidth: CGFloat = 164
    private static let baseFontPointSize: CGFloat = 13
    private static let maximumFontPointSize: CGFloat = 15
    private static let basePinFontPointSize: CGFloat = 11
    private static let maximumPinFontPointSize: CGFloat = 13
    private static let qualifierSpacing: CGFloat = 4
    private static let dotSize: CGFloat = 8
    private static let pulseKey = "herdr.agentChip.pulse"

    static func scaledFont(for traits: UITraitCollection) -> UIFont {
        UIFontMetrics(forTextStyle: .footnote).scaledFont(
            for: .systemFont(ofSize: baseFontPointSize),
            maximumPointSize: maximumFontPointSize,
            compatibleWith: traits)
    }

    static func scaledPinFont(for traits: UITraitCollection) -> UIFont {
        UIFontMetrics(forTextStyle: .caption2).scaledFont(
            for: .systemFont(ofSize: basePinFontPointSize),
            maximumPointSize: maximumPinFontPointSize,
            compatibleWith: traits)
    }

    static func scaledHeight(for traits: UITraitCollection) -> CGFloat {
        let metrics = UIFontMetrics(forTextStyle: .footnote)
        let scaled = metrics.scaledValue(for: baseHeight, compatibleWith: traits)
        return min(ceil(max(baseHeight, scaled)), maximumScaledHeight)
    }

    static func scaledMaximumWidth(for traits: UITraitCollection) -> CGFloat {
        let metrics = UIFontMetrics(forTextStyle: .footnote)
        let scaled = metrics.scaledValue(for: baseMaximumWidth, compatibleWith: traits)
        return min(ceil(max(baseMaximumWidth, scaled)), maximumScaledWidth)
    }

    let id: ConsoleAgent.ID
    var title: String? { label.text }
    var qualifier: String? { qualifierLabel.isHidden ? nil : qualifierText }
    var isPulsing: Bool { dot.layer.animation(forKey: Self.pulseKey) != nil }
    var showsPinIndicator: Bool { !pinView.isHidden }

    private let dot = UIView()
    private let label = UILabel()
    private let qualifierLabel = UILabel()
    private var qualifierText: String?
    private var heightConstraint: NSLayoutConstraint?
    private var widthLimit: NSLayoutConstraint?
    private let pinView = UIImageView()
    private var isWorking = false
    private var appliedItem: TerminalAgentSwitcherItem?
    private var appliedSelected: Bool?

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.5 : 1 }
    }

    init(id: ConsoleAgent.ID) {
        self.id = id
        super.init(frame: .zero)
        configureContent()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // Leaving the window strips layer animations.
        if window != nil {
            updatePulse()
        }
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        let extraHeight = max(0, AgentDisplayDensity.controlHeight - bounds.height)
        return bounds.insetBy(dx: 0, dy: -extraHeight / 2).contains(point)
    }

    func apply(_ item: TerminalAgentSwitcherItem, selected: Bool) {
        guard let patch = TerminalAgentSwitcherUpdateDiff.chipPatch(
            from: appliedItem,
            previousSelected: appliedSelected,
            to: item,
            selected: selected)
        else { return }
        appliedItem = item
        appliedSelected = selected
        accessibilityIdentifier = "terminal.agent.\(item.id.hostID.uuidString).\(item.id.paneID)"

        isSelected = selected
        if patch.updatesTitle {
            label.text = item.title
        }
        if patch.updatesSelection {
            label.textColor = selected ? .label : .secondaryLabel
            qualifierLabel.textColor = label.textColor
            backgroundColor = selected ? ThemeVeil.selection : .clear
            accessibilityTraits = selected ? [.button, .selected] : .button
            accessibilityHint = selected ? nil : String(localized: "Switches to that Agent")
        }
        if patch.updatesQualifier {
            qualifierText = item.qualifier
            qualifierLabel.text = item.qualifier.map { "· \($0)" }
            qualifierLabel.textColor = label.textColor
            // UIStackView balances arranged-subview hidden flips made inside
            // animation blocks with an internal counter; assigning the value the
            // view already has unbalances it, after which the opposite
            // assignment stops taking effect and the glyph sticks. Write only
            // real changes.
            if qualifierLabel.isHidden != (item.qualifier == nil) {
                qualifierLabel.isHidden = item.qualifier == nil
            }
            updateWidthLimit()
        }
        if patch.updatesPin {
            if pinView.isHidden != !item.isPinned {
                pinView.isHidden = !item.isPinned
            }
            largeContentImage = item.isPinned ? UIImage(systemName: "pin.fill") : nil
        }
        if patch.updatesStatus {
            dot.backgroundColor = item.status.inkUIColor
            isWorking = item.status == .working
            updatePulse()
        }
        if patch.updatesAccessibilityLabel {
            accessibilityLabel = item.qualifier.map { "\(item.title), \($0)" } ?? item.title
            largeContentTitle = item.qualifier.map { "\(item.title) · \($0)" } ?? item.title
        }
        if patch.updatesAccessibilityValue {
            let value = [item.isPinned ? String(localized: "Pinned") : nil, item.status.displayTitle].compactMap { $0 }
            accessibilityValue = value.isEmpty ? nil : value.joined(separator: ", ")
        }
    }

    private func configureContent() {
        translatesAutoresizingMaskIntoConstraints = false
        layer.cornerCurve = .continuous
        isAccessibilityElement = true
        showsLargeContentViewer = true
        scalesLargeContentImage = true

        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.layer.cornerRadius = Self.dotSize / 2

        let initialFont = Self.scaledFont(for: traitCollection)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = initialFont
        label.adjustsFontForContentSizeCategory = true
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        qualifierLabel.font = initialFont
        qualifierLabel.adjustsFontForContentSizeCategory = true
        qualifierLabel.lineBreakMode = .byTruncatingTail
        qualifierLabel.isHidden = true
        qualifierLabel.setContentHuggingPriority(.required, for: .horizontal)
        qualifierLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let titleRow = UIStackView(arrangedSubviews: [label, qualifierLabel])
        titleRow.axis = .horizontal
        titleRow.alignment = .firstBaseline
        titleRow.spacing = Self.qualifierSpacing

        pinView.translatesAutoresizingMaskIntoConstraints = false
        pinView.image = UIImage(systemName: "pin.fill")
        pinView.adjustsImageSizeForAccessibilityContentSizeCategory = false
        pinView.tintColor = .secondaryLabel
        pinView.isHidden = true
        pinView.setContentHuggingPriority(.required, for: .horizontal)
        pinView.setContentCompressionResistancePriority(.required, for: .horizontal)

        let content = UIStackView(arrangedSubviews: [dot, titleRow, pinView])
        content.translatesAutoresizingMaskIntoConstraints = false
        content.axis = .horizontal
        content.alignment = .center
        content.spacing = Self.spacing
        content.isUserInteractionEnabled = false
        addSubview(content)

        let height = heightAnchor.constraint(equalToConstant: Self.baseHeight)
        heightConstraint = height
        let width = widthAnchor.constraint(lessThanOrEqualToConstant: Self.baseMaximumWidth)
        width.priority = .required
        widthLimit = width
        NSLayoutConstraint.activate([
            height,
            width,
            dot.widthAnchor.constraint(equalToConstant: Self.dotSize),
            dot.heightAnchor.constraint(equalToConstant: Self.dotSize),
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            content.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        updateDynamicTypeMetrics()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.updateDynamicTypeMetrics()
        }
    }

    private func updateDynamicTypeMetrics() {
        let font = Self.scaledFont(for: traitCollection)
        label.font = font
        qualifierLabel.font = font
        let chipHeight = Self.scaledHeight(for: traitCollection)
        heightConstraint?.constant = chipHeight
        layer.cornerRadius = chipHeight / 2
        pinView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(
            font: Self.scaledPinFont(for: traitCollection))
        updateWidthLimit()
        invalidateIntrinsicContentSize()
    }

    private func updateWidthLimit() {
        let baseWidth = Self.scaledMaximumWidth(for: traitCollection)
        widthLimit?.constant = baseWidth
            + (qualifierText == nil
                ? 0 : qualifierLabel.intrinsicContentSize.width + Self.qualifierSpacing)
    }

    /// Working is the one status worth animating: a still dot cannot tell a
    /// busy Agent from an idle one at a glance.
    private func updatePulse() {
        guard isWorking, !UIAccessibility.isReduceMotionEnabled else {
            dot.layer.removeAnimation(forKey: Self.pulseKey)
            return
        }
        guard dot.layer.animation(forKey: Self.pulseKey) == nil else { return }
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 1
        pulse.toValue = 0.25
        pulse.duration = 0.75
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        dot.layer.add(pulse, forKey: Self.pulseKey)
    }
}

/// Trailing icon that enters or leaves Direct Input without living inside
/// the chip scroller. The same glyph on every width.
enum TerminalAgentSwitcherModeControl {
    case button(
        systemImage: String,
        accessibilityLabel: String,
        accessibilityHint: String,
        action: () -> Void)
}

/// The resident Agent strip: the chips over their own fill, with the keyboard
/// toggle pinned at the trailing edge — outside the scroll view, so the one
/// control that summons the keyboard back can never scroll out of reach.
struct TerminalAgentSwitcherRow: View {
    let switcher: TerminalAgentSwitcher
    let isKeyboardUp: Bool
    let toggleKeyboard: () -> Void
    var isToolsKeyboardPresented = false
    var switchKeyboard: (() -> Void)?
    /// Optional Hide Composer / Show Composer.
    var modeControl: TerminalAgentSwitcherModeControl?
    /// When provided, replaces the horizontal scrolling agent chips with the
    /// unified bottom control bar (back, title menu, Next queue, usage, surface switch, More).
    var bottomBar: AgentBottomControlBarModel? = nil
    /// Hides the trailing keyboard toggle while the keyboard is closed (for
    /// Composer surfaces where tapping the Message input already opens it),
    /// and reveals the quiet single-line metadata footer beneath the bar.
    var hidesKeyboardButtonWhenClosed = false
    var bottomSafeAreaInset: CGFloat = 0
    var windowHeight: CGFloat = 0
    var chromeColorScheme: ColorScheme = .dark
    var changes: AgentDetailChanges? = nil
    var hostTelemetry: HostTelemetryPresentation? = nil
    var hostTelemetryProvider: (@MainActor () -> HostTelemetryPresentation?)? = nil
    var minimumHeight: CGFloat = 0
    var pullKeyboard: (() -> Void)?
    /// Matches `UIPasteControl`'s fixed glyph size in the row below. The
    /// optically smaller Composer symbol is corrected at its call site.
    private static let glyphPointSize: CGFloat = 12
    private static let composerGlyphPointSize: CGFloat = 14
    private static let glyphSlotSize: CGFloat = 18
    private static let groupedGlyphOffset: CGFloat = 2
    @Environment(\.displayScale) private var displayScale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.agentSwitcherScroll) private var scroll
    @State private var measuredBottomSafeArea: CGFloat = 0
    @State private var measuredOuterMaxY: CGFloat = 0

    private var hairline: CGFloat { 1 / max(displayScale, 1) }

    private var rowHeight: CGFloat {
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))
        return max(minimumHeight, TerminalAgentSwitcherBar.preferredHeight(for: traits))
    }

    private var showsKeyboardToggleButton: Bool {
        isKeyboardUp || !hidesKeyboardButtonWhenClosed
    }

    private var showsTrailingButtons: Bool {
        modeControl != nil || (isKeyboardUp && switchKeyboard != nil) || showsKeyboardToggleButton
    }

    private var showsClosedFooter: Bool {
        bottomBar != nil && !isKeyboardUp && hidesKeyboardButtonWhenClosed
    }

    private var mainRowHeight: CGFloat {
        showsClosedFooter ? max(AgentBottomClosedFooter.barHeightWithFooter, rowHeight - 4) : rowHeight
    }

    private var effectiveBottomSafeArea: CGFloat {
        let fallback = max(bottomSafeAreaInset, measuredBottomSafeArea)
        return AgentBottomClosedFooter.distanceToWindowBottom(
            windowHeight: windowHeight,
            outerMaxY: measuredOuterMaxY,
            fallbackBottomSafeArea: fallback)
    }

    private var footerOverlap: CGFloat {
        showsClosedFooter ? AgentBottomClosedFooter.safeAreaOverlap(bottomSafeArea: effectiveBottomSafeArea) : 0
    }

    private var trailingButtonWidth: CGFloat {
        bottomBar == nil ? 44 : 38
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if let bottomBar {
                    AgentBottomControlBar(
                        model: bottomBar,
                        switcher: switcher,
                        hidesInlineUsage: showsClosedFooter && bottomBar.usageSummary != nil,
                        trailingPadding: showsTrailingButtons ? 4 : 8)
                } else {
                    StripRepresentable(switcher: switcher, scroll: scroll, minimumHeight: minimumHeight)
                }
                if showsTrailingButtons {
                    Rectangle()
                        .fill(Color(uiColor: .separator))
                        .frame(width: hairline, height: min(mainRowHeight - 16, max(20, mainRowHeight * 0.5)))
                    keyboardButtons
                }
            }
            .frame(height: mainRowHeight)
            if showsClosedFooter, let bottomBar {
                AgentBottomClosedFooter(
                    model: bottomBar,
                    changes: changes,
                    hostTelemetry: hostTelemetry,
                    hostTelemetryProvider: hostTelemetryProvider,
                    chromeColorScheme: chromeColorScheme,
                    bottomSafeArea: effectiveBottomSafeArea)
                .frame(height: AgentBottomClosedFooter.height)
            }
        }
        .padding(.bottom, -footerOverlap)
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { inset in
            if abs(inset - measuredBottomSafeArea) > 0.5 { measuredBottomSafeArea = inset }
        }
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { maxY in
            if abs(maxY - measuredOuterMaxY) > 0.5 { measuredOuterMaxY = maxY }
        }
        .background(alignment: .top) {
            Rectangle()
                .fill(Color(uiColor: .separator))
                .frame(height: hairline)
        }
        .background(ThemeVeil.strip)
    }

    @ViewBuilder private var keyboardButtons: some View {
        if let modeControl {
            modeControlView(modeControl)
        }
        if isKeyboardUp, let switchKeyboard {
            trailingIconButton(
                systemImage: isToolsKeyboardPresented
                    ? "keyboard" : "wrench.and.screwdriver",
                pointSize: Self.glyphPointSize,
                horizontalOffset: 0,
                accessibilityLabel: isToolsKeyboardPresented
                    ? String(localized: "Show iOS keyboard") : String(localized: "Show tools keyboard"),
                action: switchKeyboard)
        }
        if showsKeyboardToggleButton {
            trailingIconButton(
                systemImage: isKeyboardUp
                    ? "keyboard.chevron.compact.down" : "keyboard",
                pointSize: Self.glyphPointSize,
                horizontalOffset: bottomBar == nil ? -Self.groupedGlyphOffset : 0,
                accessibilityLabel: isKeyboardUp ? String(localized: "Dismiss keyboard") : String(localized: "Show keyboard"),
                action: toggleKeyboard)
            .accessibilityIdentifier("switcher.keyboard")
            .modifier(KeyboardPull(action: pullKeyboard))
            .padding(.trailing, bottomBar == nil ? 8 : 4)
        } else if modeControl != nil {
            Color.clear.frame(width: 4, height: 1)
        }
    }

    @ViewBuilder
    private func modeControlView(_ control: TerminalAgentSwitcherModeControl) -> some View {
        switch control {
        case let .button(systemImage, accessibilityLabel, accessibilityHint, action):
            trailingIconButton(
                systemImage: systemImage,
                pointSize: Self.composerGlyphPointSize,
                horizontalOffset: bottomBar == nil ? Self.groupedGlyphOffset : 0,
                accessibilityLabel: accessibilityLabel,
                accessibilityHint: accessibilityHint,
                action: action)
        }
    }

    @ViewBuilder
    private func trailingIconButton(
        systemImage: String,
        pointSize: CGFloat,
        horizontalOffset: CGFloat,
        accessibilityLabel: String,
        accessibilityHint: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        let targetHeight = max(44, rowHeight)
        let width = trailingButtonWidth
        let button = Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: pointSize))
                .foregroundStyle(Color(uiColor: .label))
                .frame(width: Self.glyphSlotSize, height: Self.glyphSlotSize)
                .offset(x: horizontalOffset)
                .frame(width: width, height: rowHeight)
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(.plain)
        .frame(width: width, height: targetHeight)
        .contentShape(Rectangle())
        .padding(.vertical, (rowHeight - targetHeight) / 2)
        .accessibilityLabel(accessibilityLabel)

        if let accessibilityHint {
            button.accessibilityHint(accessibilityHint)
        } else {
            button
        }
    }

    /// The keyboard button already owns a 44 pt target. Its handle needs no separate row.
    private struct KeyboardPull: ViewModifier {
        let action: (() -> Void)?

        func body(content: Content) -> some View {
            if let action {
                content.overlay(alignment: .top) {
                    Capsule().fill(.tertiary).frame(width: 18, height: 2)
                        .padding(.top, 3).allowsHitTesting(false)
                }
                .highPriorityGesture(DragGesture(minimumDistance: 12, coordinateSpace: .global)
                    .onEnded { drag in
                        if AgentComposerKeyboardPull.reachesHidingDistance(translation: drag.translation.height)
                            || AgentComposerKeyboardPull.isFlickDown(translation: drag.translation.height,
                                                                   predictedTranslation: drag.predictedEndTranslation.height) {
                            action()
                        }
                    })
            } else {
                content
            }
        }
    }

    private struct StripRepresentable: UIViewRepresentable {
        let switcher: TerminalAgentSwitcher
        let scroll: TerminalAgentSwitcherScroll?
        let minimumHeight: CGFloat

        func makeUIView(context: Context) -> TerminalAgentSwitcherBar {
            let bar = TerminalAgentSwitcherBar()
            bar.scroll = scroll
            bar.traitOverrides.preferredContentSizeCategory = UIContentSizeCategory(context.environment.dynamicTypeSize)
            return bar
        }

        func sizeThatFits(
            _ proposal: ProposedViewSize,
            uiView _: TerminalAgentSwitcherBar,
            context: Context
        ) -> CGSize? {
            let traits = UITraitCollection(
                preferredContentSizeCategory: UIContentSizeCategory(context.environment.dynamicTypeSize))
            return CGSize(
                width: proposal.width ?? 0,
                height: max(minimumHeight, TerminalAgentSwitcherBar.preferredHeight(for: traits)))
        }

        func updateUIView(_ bar: TerminalAgentSwitcherBar, context: Context) {
            let category = UIContentSizeCategory(context.environment.dynamicTypeSize)
            if bar.traitOverrides.preferredContentSizeCategory != category {
                bar.traitOverrides.preferredContentSizeCategory = category
            }
            bar.onSelect = switcher.onSelect
            bar.onTogglePin = switcher.onTogglePin
            bar.scheduleUpdate(items: switcher.items, selectedID: switcher.selectedID)
        }
    }
}
