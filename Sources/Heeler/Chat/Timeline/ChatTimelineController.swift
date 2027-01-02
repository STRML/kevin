import SwiftUI
import UIKit

/// What the timeline tells its owner.
struct ChatTimelineActions {
    /// The user asked for earlier history: Load Earlier Messages or Retry.
    var loadOlder: @MainActor () -> Void = {}
    /// Whether `loadOlder` can start a Host read right now.
    var canLoadOlder: @MainActor () -> Bool = { true }
    /// Haptic feedback when holding Jump to Top triggers loading earlier history.
    var topJumpLoadFeedback: @MainActor () -> Void = {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }
    /// The timeline reached the gap's row: read the next messages below the
    /// history browsed.
    var loadNewer: @MainActor () -> Void = {}
    /// The list asks for earlier history by itself while its rows do not
    /// fill the screen.
    var loadOlderAutomatically: @MainActor () -> Void = {}
    /// Whether the list follows its newest row; drives Jump to Latest.
    var followingChanged: @MainActor (Bool) -> Void = { _ in }
    /// The first layout that shows content, positioned at its end.
    var firstPositionedLayout: @MainActor () -> Void = {}
    /// An expanded tool row has no output to show, or only its start.
    var loadOutput: @MainActor (ChatEntryID) -> Void = { _ in }
    /// Shown in an expanded tool row whose output was never read.
    var missingOutputText: String = String(localized: "Output is available when connected.")
    var loadImage: ChatImagePreviewController.Loader = { _ in throw ChatImagePreviewError.unavailable }
    /// Files preview, also used for staged videos on Hosts without Files browsing.
    var previewFile: (@MainActor (String, String?) -> Void)?
    var offersFiles = false
    fileprivate var canPreviewFiles: Bool { offersFiles && previewFile != nil }
    /// The pictures image rows show; nil without a conversation store.
    var thumbnails: ChatImageThumbnails?
    /// Inline HTML page previews for `.html`/`.htm` links in assistant replies.
    var htmlPreviews: ChatHTMLPreviews?
    /// Opens a link that names the Host's loopback interface in a port
    /// preview. False when it names another place, or this Host has none:
    /// the link is then the browser's.
    var openHostLink: @MainActor (URL) -> Bool = { _ in false }
    /// An open trajectory intersects the reading viewport.
    var collapseAvailabilityChanged: @MainActor (Bool) -> Void = { _ in }
    /// An earlier user message lies above the reading viewport.
    var previousMessageAvailabilityChanged: @MainActor (Bool) -> Void = { _ in }
    /// The user message currently pinned at the top of the reading viewport, or nil.
    var stickyUserMessageChanged: @MainActor (ChatStickyUserMessage?) -> Void = { _ in }
}

/// Hands a row's interactions back to the controller that owns the list.
struct ChatRowActions {
    var toggle: @MainActor (ChatRowID) -> Void
    var loadOlder: @MainActor () -> Void
    var loadNewer: @MainActor () -> Void = {}
    var copy: @MainActor (String) -> Void
    var selectText: @MainActor (String) -> Void
    var missingOutputText: String
    /// Opens or closes one changed file's diff, by its recorded path.
    var toggleFile: @MainActor (ChatRowID, String) -> Void = { _, _ in }
    /// Shows one changed file's whole diff.
    var showFile: @MainActor (ChatRowID, String) -> Void = { _, _ in }
    /// Tries a failed output read again.
    var retryOutput: @MainActor (ChatRowID) -> Void = { _ in }
    /// How far a pull past the top has gone, for the Load Earlier row.
    var olderPull: ChatOlderPull?
    /// The pictures image rows show.
    var thumbnails: ChatImageThumbnails?
    /// Inline HTML page previews for `.html`/`.htm` links in assistant replies.
    var htmlPreviews: ChatHTMLPreviews?
    /// Opens an image row's file in the zoomable sheet, showing an optional
    /// display title and the thumbnail, when there is one, until the file is read.
    var previewImage: @MainActor (String, String?, UIImage?) -> Void = { _, _, _ in }
    var previewFile: (@MainActor (String, String?) -> Void)?
    /// Opens a link to the Host's loopback interface; false when it is not one.
    var openHostLink: @MainActor (URL) -> Bool = { _ in false }
    /// Pre-built openers shared across every cell configured by one controller,
    /// avoiding fresh closure allocations on every `ChatRowView.body` pass.
    let imageOpener: ChatImageOpener
    let hostLinkOpener: ChatHostLinkOpener

    init(
        toggle: @escaping @MainActor (ChatRowID) -> Void,
        loadOlder: @escaping @MainActor () -> Void,
        loadNewer: @escaping @MainActor () -> Void = {},
        copy: @escaping @MainActor (String) -> Void,
        selectText: @escaping @MainActor (String) -> Void,
        missingOutputText: String,
        toggleFile: @escaping @MainActor (ChatRowID, String) -> Void = { _, _ in },
        showFile: @escaping @MainActor (ChatRowID, String) -> Void = { _, _ in },
        retryOutput: @escaping @MainActor (ChatRowID) -> Void = { _ in },
        olderPull: ChatOlderPull? = nil,
        thumbnails: ChatImageThumbnails? = nil,
        htmlPreviews: ChatHTMLPreviews? = nil,
        previewImage: @escaping @MainActor (String, String?, UIImage?) -> Void = { _, _, _ in },
        previewFile: (@MainActor (String, String?) -> Void)? = nil,
        openHostLink: @escaping @MainActor (URL) -> Bool = { _ in false }
    ) {
        self.toggle = toggle
        self.loadOlder = loadOlder
        self.loadNewer = loadNewer
        self.copy = copy
        self.selectText = selectText
        self.missingOutputText = missingOutputText
        self.toggleFile = toggleFile
        self.showFile = showFile
        self.retryOutput = retryOutput
        self.olderPull = olderPull
        self.thumbnails = thumbnails
        self.htmlPreviews = htmlPreviews
        self.previewImage = previewImage
        self.previewFile = previewFile
        self.openHostLink = openHostLink
        self.imageOpener = ChatImageOpener { path, title in
            previewImage(path, title, thumbnails?.image(of: path))
        }
        self.hostLinkOpener = ChatHostLinkOpener(open: openHostLink)
    }
}

/// Computes minimal UIKit batch updates between two ordered `Hashable` ID arrays
/// without `UICollectionViewDiffableDataSource` snapshot copies or full-list
/// diffs. Monotonic timeline edits (tail appends, older-history prepends, fold
/// open/close, and multi-region non-reordering edits) produce exact `deletes`
/// and `inserts` so surviving cells keep their views untouched; reordered or
/// wholesale swaps fall back cleanly to `.reload`.
enum ChatTimelineDiff {
    enum Plan: Equatable, Sendable {
        case noChange
        case batch(deletes: [Int], inserts: [Int])
        case reload
    }

    static func plan<ID: Hashable>(from old: [ID], to new: [ID], maxBatchChanges: Int = 512) -> Plan {
        let oldCount = old.count
        let newCount = new.count
        let minCount = min(oldCount, newCount)

        var prefix = 0
        while prefix < minCount, old[prefix] == new[prefix] {
            prefix += 1
        }
        if prefix == oldCount && prefix == newCount {
            return .noChange
        }

        var suffix = 0
        let maxSuffix = minCount - prefix
        while suffix < maxSuffix, old[oldCount - 1 - suffix] == new[newCount - 1 - suffix] {
            suffix += 1
        }

        let oldMidEnd = oldCount - suffix
        let newMidEnd = newCount - suffix
        let oldMidCount = oldMidEnd - prefix
        let newMidCount = newMidEnd - prefix

        // Fast paths: pure contiguous insert (tail append, prepend, fold open)
        // or pure contiguous delete (fold close).
        if oldMidCount == 0 {
            if newMidCount > maxBatchChanges { return .reload }
            return .batch(deletes: [], inserts: Array(prefix..<newMidEnd))
        }
        if newMidCount == 0 {
            if oldMidCount > maxBatchChanges { return .reload }
            return .batch(deletes: Array(prefix..<oldMidEnd), inserts: [])
        }

        // Check middle slices for surviving items so multi-region edits preserve
        // surviving cells without rebuilding them.
        var newMidPosition: [ID: Int] = [:]
        newMidPosition.reserveCapacity(newMidCount)
        for index in prefix..<newMidEnd {
            newMidPosition[new[index]] = index
        }

        var deletes: [Int] = []
        var survivingNewPositions: [Int] = []
        var lastSurvivingNewPos = -1
        for index in prefix..<oldMidEnd {
            if let newPos = newMidPosition[old[index]] {
                // Any out-of-order move falls back to reloadData.
                if newPos <= lastSurvivingNewPos {
                    return .reload
                }
                lastSurvivingNewPos = newPos
                survivingNewPositions.append(newPos)
            } else {
                deletes.append(index)
            }
        }

        var inserts: [Int] = []
        inserts.reserveCapacity(newMidCount - survivingNewPositions.count)
        var survivingCursor = 0
        for index in prefix..<newMidEnd {
            if survivingCursor < survivingNewPositions.count, survivingNewPositions[survivingCursor] == index {
                survivingCursor += 1
            } else {
                inserts.append(index)
            }
        }

        if deletes.count + inserts.count > maxBatchChanges {
            return .reload
        }
        return .batch(deletes: deletes, inserts: inserts)
    }
}

/// A pull past the timeline's top, as the Load Earlier row shows it.
@MainActor @Observable
final class ChatOlderPull {
    enum Phase: Equatable {
        case idle
        /// Pulled, not yet far enough to load.
        case pulling
        /// Far enough: letting go loads earlier messages.
        case armed
        /// Let go while armed, until the request shows in the row.
        case requested
    }

    var phase: Phase = .idle
}

/// Pure decision for pre-positioning an initial or empty-to-populated
/// following Chat timeline to its estimated bottom before cell layout.
enum ChatInitialEndPrepositionPlan: Equatable, Sendable {
    case cancel
    case deferUntilSized
    case apply(jumpControlReserve: CGFloat?, bottomInset: CGFloat, targetOffsetY: CGFloat)

    static func decide(
        needsPreposition: Bool,
        isFollowing: Bool,
        isJumpAnimating: Bool,
        bounds: CGSize,
        itemCount: Int,
        estimatedContentHeight: CGFloat,
        minOffsetY: CGFloat,
        baseBottomInset: CGFloat,
        bottomObstruction: CGFloat,
        collapseControlReserve: CGFloat,
        jumpControlClearance: CGFloat,
        currentJumpControlReserve: CGFloat
    ) -> Self {
        guard needsPreposition, isFollowing, !isJumpAnimating else { return .cancel }
        guard bounds.width > 0, bounds.height > 0, itemCount > 0 else { return .deferUntilSized }
        let unreservedEnd = max(
            minOffsetY,
            estimatedContentHeight + baseBottomInset + bottomObstruction - bounds.height)
        let nextJumpReserve: CGFloat? =
            (jumpControlClearance > 0
                && currentJumpControlReserve != jumpControlClearance
                && unreservedEnd > minOffsetY + 1)
            ? jumpControlClearance : nil
        let effectiveJumpReserve = nextJumpReserve ?? currentJumpControlReserve
        let bottomInset = baseBottomInset + bottomObstruction + max(collapseControlReserve, effectiveJumpReserve)
        let targetOffsetY = max(
            minOffsetY,
            estimatedContentHeight + bottomInset - bounds.height)
        return .apply(
            jumpControlReserve: nextJumpReserve,
            bottomInset: bottomInset,
            targetOffsetY: targetOffsetY)
    }
}

/// Pure transition decision for `ChatTimelineController.setTopObstruction`.
struct ChatTopObstructionTransition: Equatable, Sendable {
    static let animationDuration: TimeInterval = 0.2

    let topInset: CGFloat
    let indicatorTopInset: CGFloat
    let pinsToNewMinOffset: Bool
    let animates: Bool

    static func decide(
        currentTopInset: CGFloat,
        baseTopInset: CGFloat,
        obstructionHeight: CGFloat,
        contentOffsetY: CGFloat,
        minOffsetY: CGFloat,
        isFollowing: Bool,
        isUserScrolling: Bool,
        isTracking: Bool,
        isDecelerating: Bool,
        hasWindow: Bool,
        reduceMotion: Bool
    ) -> Self? {
        let top = baseTopInset + obstructionHeight
        let delta = abs(currentTopInset - top)
        guard delta > 0 else { return nil }
        let wasAtTop = contentOffsetY <= minOffsetY + 0.5
        let pinsToTop = wasAtTop && !isFollowing && !isUserScrolling && !isTracking && !isDecelerating
        let animates = pinsToTop && delta > 0.5 && hasWindow && !reduceMotion
        return Self(
            topInset: top,
            indicatorTopInset: obstructionHeight,
            pinsToNewMinOffset: pinsToTop,
            animates: animates)
    }
}

/// The Chat timeline: a collection view of hosted SwiftUI rows that opens at
/// its newest row and stays there while it follows (`ChatFollowLatch`).
///
/// Updates keep the reader's place: a following list is pinned to its end
/// on every layout; otherwise the first visible row that survives the update
/// is put back where it was, which also covers older history arriving above.
@MainActor
final class ChatTimelineController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegate {
    /// A tap in a gap beside a tool row, which compact draws without a tap target of its own.
    private lazy var gapTap = UITapGestureRecognizer(target: self, action: #selector(tapGap(_:)))
    private var pressedGapTarget: ChatRowID?
    private(set) var actions: ChatTimelineActions
    weak var timelineModel: ChatTimelineModel? {
        didSet {
            guard timelineModel !== oldValue else { return }
            restartTimelineObservation()
        }
    }
    private var timelineObservationToken = 0

    private enum ScrollAnchor {
        case end
        /// Rows on screen, top first, with their top edge's distance from
        /// the visible top. The first one still present after an update
        /// is restored.
        case rows([(ChatRowID, CGFloat)])
    }

    private let layout = ChatTimelineLayout()
    private let projectionCache = ChatTimelineProjection.Cache()
    private lazy var collectionView = ChatCollectionView(frame: .zero, collectionViewLayout: layout)
    private var cellRegistration: UICollectionView.CellRegistration<ChatHostingCell, ChatRowID>?
    /// Rows that draw in UIKit reuse cells among themselves: switching a cell
    /// between the two kinds throws its content view away.
    private var markdownCellRegistration: UICollectionView.CellRegistration<ChatHostingCell, ChatRowID>?
    private var applied: ChatTimelineState?
    /// The newest update that arrived while the list was held past its start
    /// or its end, applied once it is back.
    private var heldState: ChatTimelineState?
    /// Every built row, folded ones included, so what a folded row has
    /// open survives its fold.
    private var allRows: [ChatRowID: ChatRow] = [:]
    /// The rows the list shows: built rows a fold leaves out of view are
    /// absent, and fold and group headers are present.
    private var rowsByID: [ChatRowID: ChatRow] = [:]
    /// Shown rows in collection view order, backing `UICollectionViewDataSource`
    /// directly without `UICollectionViewDiffableDataSource` snapshot copies.
    private var shownIDs: [ChatRowID] = []
    private var shownRows: [ChatRow] = []
    private var shownIndexByID: [ChatRowID: Int] = [:]
    /// Strictly increasing indices into `shownRows` where `row.isUserMessage` is true,
    /// enabling O(log U) sticky prompt lookups on every scroll frame.
    private var userMessageIndices: [Int] = []
    /// Bumped only when `shownIDs` changes structurally so `ChatTimelineLayout`
    /// can skip O(N) ID array comparisons on streaming reconfigures.
    private var structureGeneration = 0
    /// Cached `ChatRowActions` rebuilt only when `actions` changes.
    private var cachedRowActions: ChatRowActions?
    /// Each folded row, by the shown header that holds it.
    private var owners: [ChatRowID: ChatRowID] = [:]
    private var trajectories: [ChatTimelineProjection.Trajectory] = []
    private var trajectoryByRow: [ChatRowID: Int] = [:]
    /// Turn and group headers the reader opened. Never kept past the
    /// conversation, so every finished turn opens folded.
    private var openHeaders: Set<ChatRowID> = []
    private var expanded: Set<ChatRowID> = []
    /// The changed files whose diffs are open, by recorded path.
    private var expandedFiles: [ChatRowID: Set<String>] = [:]
    /// Bumped from one counter whenever a row opens or closes anything, so
    /// a height measured before can't pass for the new layout.
    private var disclosures: [ChatRowID: Int] = [:]
    private var lastDisclosure = 0
    private var latch = ChatFollowLatch()
    /// A disclosure is an explicit request to read from this row's top.
    /// Keep it stable through later self-sizing and asynchronously read output,
    /// until the reader scrolls, follows latest, or changes conversations.
    private var disclosureAnchor: ChatRowID?
    private var reportedFollowing = true
    private var reportedCanCollapse = false
    private var reportedCanJumpPrevious = false
    private var reportedStickyRowID: ChatRowID?
    private var reportedStickyUserMessageRevision: Int?
    private var reportedStickyUserMessage: ChatStickyUserMessage?
    /// Visual bottom y (in collection-view coordinates) when the sticky header
    /// is nestled beside the camera above `topObstruction`; nil uses `adjustedContentInset.top`.
    private var stickyTopReferenceY: CGFloat?
    /// User-message row an animated single-step jump is heading to; nil once
    /// the jump settles or anything else moves the list.
    private var activeMessageJumpTarget: ChatRowID?
    /// The floating Collapse Steps button's height above the list's bottom
    /// edge, and how much of it the bottom inset keeps clear right now.
    private var collapseControlClearance: CGFloat = 0
    private var collapseControlReserve: CGFloat = 0
    /// The floating Earlier Message button's height at the end of the list,
    /// and how much of it the bottom inset keeps clear right now.
    private var jumpControlClearance: CGFloat = 0
    private var jumpControlReserve: CGFloat = 0
    /// Where the chrome floating over the list's bottom edge begins, in
    /// window coordinates, and how much of the list it covers.
    private var bottomEdge: CGFloat?
    private var bottomObstruction: CGFloat = 0
    /// The part of the obstruction that is the keyboard, which moves with
    /// every frame of its motion, and the chrome's own part, which changes in
    /// steps.
    private var keyboardLift: CGFloat = 0
    private var keyboardIsFalling = false
    private var chromeObstruction: CGFloat?
    /// A chrome height still being given up over the keyboard's fall.
    private var chromeHandover: (excess: CGFloat, lift: CGFloat)?
    /// Set when the list may rest with its end under Collapse Steps; the
    /// next layout pass, which knows the end, moves it clear.
    private var wantsEndClearOfCollapseControl = false
    private struct PendingTopJumpLoad {
        let firstContentRowBefore: ChatRowID?
        var sawLoading = false
    }

    private var isJumpAnimating = false
    private var isTopJumpAnimating = false
    private var isHoldingTopJump = false
    private var topJumpHoldLoadTask: Task<Void, Never>?
    private var pendingTopJumpLoad: PendingTopJumpLoad?
    private var topJumpHoldSawFailure = false
    private struct BackgroundScrollSnapshot {
        let anchor: ScrollAnchor
        let wasFollowing: Bool
        let generation: Int?
    }
    /// True from `willResignActive` / `didEnterBackground` until `didBecomeActive`.
    /// Prevents transient background keyboard/safe-area transitions from clamping
    /// `contentOffset.y` or mutating `latch.isFollowing`.
    private var isAppInactive = false
    private var backgroundSnapshot: BackgroundScrollSnapshot?
    /// Re-applied across the brief foreground settle window (keyboard restoration,
    /// reconnect banners, bounds/trait layout passes) and cleared immediately on
    /// any user scroll, navigation command, or conversation switch.
    private var pendingForegroundRestore: BackgroundScrollSnapshot?
    private var foregroundRestoreClearTask: Task<Void, Never>?
    private static let foregroundRestoreSettleWindow: Duration = .milliseconds(450)
    private var hasReportedFirstLayout = false
    /// Pre-positions `contentOffset.y` to the estimated bottom before the
    /// first real cell-layout pass on an initial or empty-to-populated
    /// following load so UIKit never materializes top-of-history cells first.
    private var needsInitialEndPreposition = false
    /// The older-history state the last automatic request was made in, so
    /// one short list asks once.
    private var requestedOlderAtRowCount: Int?
    /// From a drag's start until the finger lifts.
    private var isPulling = false
    /// Previous `contentOffset.y` observed during user drag/deceleration so
    /// top-proximity prefetch only fires while scrolling upward.
    private var lastScrollOffsetY: CGFloat?
    /// Whether the active drag was backed by a live UIKit gesture (as opposed
    /// to a synthetic delegate call in unit tests).
    private var userScrollObservedGesture = false
    /// True between `scrollViewShouldScrollToTop` and `scrollViewDidScrollToTop`.
    private var isScrollToTopAnimating = false
    /// The drag pulled the list past its top far enough to load earlier
    /// history when the finger lifts.
    private var isPullArmed = false
    /// An update since the pull's request showed it in the Load Earlier row,
    /// applied or held. The row being available again after that means the
    /// request is over, not that it has yet to show.
    private var olderRequestHasShown = false
    /// True while the data source applies rows. The layout moves the offset
    /// with them before the collection view has its new content size, so
    /// what a scroll event concludes then (the list reached its end, say)
    /// does not hold. `apply` reports the scroll once the rows are in.
    private var isUpdatingRows = false
    private var scrolledWhileUpdatingRows = false
    private let olderPull = ChatOlderPull()

    /// How far past its top the list is pulled to load earlier history.
    static let pullToLoadDistance: CGFloat = 80
    /// Pause at the top before holding `↑` loads earlier history.
    static let topJumpHoldLoadDelay: Duration = .milliseconds(500)

    /// How many times a row was built into a cell, for tests.
    private(set) var cellBuilds = 0
    /// Whether the list follows its end, for tests.
    var isFollowing: Bool { latch.isFollowing }
    /// What the Load Earlier row shows of a pull, for tests.
    var olderPullPhase: ChatOlderPull.Phase { olderPull.phase }
    var projectionCacheCount: Int { projectionCache.count }
    var timeline: ChatCollectionView { collectionView }
    var geometry: ChatTimelineGeometry { layout.geometry }
    /// The user message currently stuck to the top of the viewport, for tests.
    var stickyUserMessage: ChatStickyUserMessage? { reportedStickyUserMessage }
    var canCollapseTrajectory: Bool { collapseTarget != nil }
    private var canLoadOlderHistory: Bool {
        guard actions.canLoadOlder() else { return false }
        switch rowsByID[.olderHistory]?.content {
        case .olderHistory(.available)?, .olderHistory(.failed)?:
            return true
        case .olderHistory(.loading)?:
            return isHoldingTopJump
        default:
            return false
        }
    }
    var canJumpToPreviousUserMessage: Bool {
        if isHoldingTopJump {
            return offersPreviousMessageAtEnd || canLoadOlderHistory
        }
        if isTopJumpAnimating {
            return canLoadOlderHistory && offersPreviousMessageAtEnd
        }
        if isJumpAnimating || latch.isFollowing {
            return offersPreviousMessageAtEnd
        }
        if let activeID = activeMessageJumpTarget, let activeOffset = destinationOffset(for: activeID) {
            return activeOffset > collectionView.minOffsetY + 1 || (canLoadOlderHistory && offersPreviousMessageAtEnd)
        }
        return collectionView.contentOffset.y > collectionView.minOffsetY + 1
            || (canLoadOlderHistory && offersPreviousMessageAtEnd)
    }

    /// Where a row's cell sits in the content, for tests; nil off screen.
    func cellFrame(of id: ChatRowID) -> CGRect? {
        guard let index = layout.index(of: id) else { return nil }
        return collectionView.cellForItem(at: IndexPath(item: index, section: 0))?.frame
    }

    /// The revision of the row a cell on screen was last configured with, for tests; nil off screen.
    func shownRevision(of id: ChatRowID) -> Int? {
        guard let index = layout.index(of: id) else { return nil }
        return (collectionView.cellForItem(at: IndexPath(item: index, section: 0)) as? ChatHostingCell)?.rowRevision
    }

    /// The rows with cells on screen, top first, for tests.
    var visibleRowIDs: [ChatRowID] {
        collectionView.indexPathsForVisibleItems
            .sorted { $0.item < $1.item }
            .compactMap { layout.id(at: $0.item) }
    }

    init(actions: ChatTimelineActions) {
        self.actions = actions
        super.init(nibName: nil, bundle: nil)
    }

    func updateActions(_ next: ChatTimelineActions) {
        let rowsChanged = actions.thumbnails !== next.thumbnails
            || actions.htmlPreviews !== next.htmlPreviews
            || actions.missingOutputText != next.missingOutputText
            || actions.canPreviewFiles != next.canPreviewFiles
        actions = next
        guard rowsChanged else { return }
        cachedRowActions = nil
        if isViewLoaded { collectionView.reconfigureItems(at: collectionView.indexPathsForVisibleItems) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    /// Chat's text size and font, which every cell reads from its traits;
    /// a change re-measures the rows like a system text size change.
    /// A nil size leaves the system's in place. Overrides are read only
    /// once set: reading an unset one throws.
    func setTypography(size: DynamicTypeSize?, font: ChatFontOption, percent: Int = 100,
                       density: AgentDisplayDensity = .defaultValue, reading: ChatReadingStyle = .proportional) {
        let readingChanged = !traitOverrides.contains(ChatReadingTrait.self) || traitOverrides[ChatReadingTrait.self] != reading
        let anchor = readingChanged && isViewLoaded && !rowsByID.isEmpty ? captureAnchor() : nil
        if readingChanged { traitOverrides[ChatReadingTrait.self] = reading }
        if !traitOverrides.contains(ChatDensityTrait.self) || traitOverrides[ChatDensityTrait.self] != density {
            traitOverrides[ChatDensityTrait.self] = density
        }
        if !traitOverrides.contains(ChatPercentTrait.self) || traitOverrides[ChatPercentTrait.self] != percent {
            traitOverrides[ChatPercentTrait.self] = percent
        }
        let sizeTrait = UITraitPreferredContentSizeCategory.self
        if let size {
            let category = UIContentSizeCategory(size)
            if !traitOverrides.contains(sizeTrait) || traitOverrides.preferredContentSizeCategory != category {
                traitOverrides.preferredContentSizeCategory = category
            }
        } else if traitOverrides.contains(sizeTrait) {
            traitOverrides.remove(sizeTrait)
        }
        if !traitOverrides.contains(ChatFontTrait.self) || traitOverrides.chatFont != font {
            traitOverrides.chatFont = font
        }
        if let anchor {
            collectionView.updateTraitsIfNeeded()
            layout.invalidateLayout()
            collectionView.layoutIfNeeded()
            restore(anchor)
        }
    }

    /// The rows' breathing room inside the list's edges.
    private static let contentInsets = UIEdgeInsets(top: 8, left: 0, bottom: 4, right: 0)

    override func loadView() {
        collectionView.backgroundColor = .clear
        collectionView.contentInsetAdjustmentBehavior = .never
        if #available(iOS 26, *) {
            collectionView.topEdgeEffect.isHidden = true
            collectionView.bottomEdgeEffect.isHidden = true
            collectionView.leftEdgeEffect.isHidden = true
            collectionView.rightEdgeEffect.isHidden = true
        }
        collectionView.contentInset = Self.contentInsets
        collectionView.alwaysBounceVertical = true
        collectionView.allowsSelection = false
        collectionView.keyboardDismissMode = .onDrag
        collectionView.selfSizingInvalidation = .enabledIncludingConstraints
        collectionView.accessibilityIdentifier = "chat.timeline"
        collectionView.delegate = self
        collectionView.prepareInitialPinIfNeeded = { [weak self] in
            self?.prepositionToEstimatedEndIfNeeded()
        }
        collectionView.shouldPin = { [weak self] in
            guard let self else { return false }
            return latch.isFollowing && !isJumpAnimating
        }
        collectionView.onWindowChange = { [weak self] inWindow in
            guard let self else { return }
            if inWindow {
                self.restartTimelineObservation()
            } else {
                self.stopTimelineObservation()
            }
        }
        layout.itemIDs = { [weak self] in self?.shownIDs ?? [] }
        layout.structureGeneration = { [weak self] in self?.structureGeneration ?? 0 }
        layout.rowRevision = { [weak self] id in
            guard let self, let row = rowsByID[id] else { return nil }
            var key = Hasher()
            key.combine(row.revision)
            key.combine(disclosures[id] ?? 0)
            key.combine(row.topSpacing)
            key.combine(row.followsToolRow)
            key.combine(row.isNested)
            return key.finalize()
        }
        layout.rowInfo = { [weak self] id in
            guard let self, let row = rowsByID[id] else { return nil }
            // What is open, and where the row sits, make a different
            // measurement of the same content.
            var key = Hasher()
            key.combine(row.revision)
            key.combine(disclosures[id] ?? 0)
            key.combine(row.topSpacing)
            key.combine(row.followsToolRow)
            key.combine(row.isNested)
            return (
                row.seed,
                row.extent(
                    in: self.traitCollection[ChatDensityTrait.self],
                    percent: self.traitCollection[ChatPercentTrait.self]),
                key.finalize())
        }
        layout.isFollowing = { [weak self] in self?.latch.isFollowing ?? true }
        layout.disclosureAnchor = { [weak self] in self?.disclosureAnchor }
        layout.isPastEnd = { [weak self] in self?.isHeldPastEnd ?? false }
        layout.visibleBottomOverride = { [weak self] _ in self?.visibleBottom ?? 0 }
        layout.onMeasure = { [weak self] id, height in
            guard let self, let generation = self.applied?.generation else { return }
            self.timelineModel?.recordMeasuredHeight(height, for: id, generation: generation)
        }
        layout.onForgetMeasurements = { [weak self] kept in
            guard let self, let generation = self.applied?.generation else { return }
            self.timelineModel?.forgetMeasuredHeights(keeping: kept, generation: generation)
        }

        cellRegistration = UICollectionView.CellRegistration<ChatHostingCell, ChatRowID> { [weak self] cell, _, id in
            self?.configure(cell, for: id)
        }
        markdownCellRegistration = UICollectionView.CellRegistration<ChatHostingCell, ChatRowID> { [weak self] cell, _, id in
            self?.configure(cell, for: id)
        }
        collectionView.dataSource = self
        gapTap.delegate = self
        gapTap.cancelsTouchesInView = false
        collectionView.addGestureRecognizer(gapTap)
        view = collectionView
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(didReceiveMemoryWarningNotification),
            name: UIApplication.didReceiveMemoryWarningNotification,
            object: nil)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appWillResignActiveNotification),
            name: UIApplication.willResignActiveNotification,
            object: nil)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidEnterBackgroundNotification),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidBecomeActiveNotification),
            name: UIApplication.didBecomeActiveNotification,
            object: nil)
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self, ChatFontTrait.self, ChatPercentTrait.self, ChatDensityTrait.self, ChatReadingTrait.self]) {
            (self: Self, _: UITraitCollection) in
            self.handleTrackedTraitChange()
        }
    }

    private func configure(_ cell: ChatHostingCell, for id: ChatRowID) {
        guard let row = rowsByID[id] else { return }
        PerfTrace.count("chat.cell.configure")
        cellBuilds += 1
        let configureBegan = ChatHostingCell.configureObserver == nil ? nil : ContinuousClock.now
        defer {
            if let configureBegan, let observer = ChatHostingCell.configureObserver {
                observer(id, configureBegan.millisecondsUntilNow)
            }
        }
        cell.rowID = id
        cell.rowRevision = row.revision
        let actions = resolvedRowActions
        cell.backgroundConfiguration = .clear()
        if row.drawsNativeMarkdown {
            cell.contentConfiguration = ChatMarkdownRowConfiguration(row: row, actions: actions)
            return
        }
        let isExpanded = expanded.contains(id)
        let files = expandedFiles[id] ?? []
        cell.contentConfiguration = UIHostingConfiguration {
            ChatRowView(row: row, isExpanded: isExpanded, expandedFiles: files, actions: actions)
                .modifier(ChatFontDesign())
        }
        .margins(.all, 0)
        .minSize(width: 0, height: 0)
    }

    private func handleTrackedTraitChange() {
        guard isViewLoaded else { return }
        guard !shownIDs.isEmpty,
              !latch.isUserScrolling,
              !collectionView.isTracking,
              !collectionView.isDecelerating
        else {
            layout.invalidateLayout()
            return
        }
        let anchor = (isAppInactive ? backgroundSnapshot?.anchor : pendingForegroundRestore?.anchor) ?? captureAnchor()
        UIView.performWithoutAnimation {
            let wasUpdating = isUpdatingRows
            isUpdatingRows = true
            layout.invalidateLayout()
            collectionView.layoutIfNeeded()
            restore(anchor)
            isUpdatingRows = wasUpdating
        }
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        shedRenderMemory()
    }

    @objc private func didReceiveMemoryWarningNotification() {
        shedRenderMemory()
    }

    @objc private func appWillResignActiveNotification() {
        captureBackgroundScrollSnapshotIfNeeded()
    }

    @objc private func appDidEnterBackgroundNotification() {
        captureBackgroundScrollSnapshotIfNeeded()
    }

    @objc private func appDidBecomeActiveNotification() {
        isAppInactive = false
        reconcileStaleUserScrollSessionIfNeeded()
        guard let saved = backgroundSnapshot ?? pendingForegroundRestore else { return }
        backgroundSnapshot = nil
        guard isViewLoaded,
              collectionView.window != nil,
              saved.generation == applied?.generation,
              !shownIDs.isEmpty,
              !latch.isUserScrolling,
              !collectionView.isTracking,
              !collectionView.isDecelerating
        else {
            clearPendingForegroundRestore()
            return
        }
        pendingForegroundRestore = saved
        restoreForegroundAnchorIfNeeded()
        foregroundRestoreClearTask?.cancel()
        foregroundRestoreClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.foregroundRestoreSettleWindow)
            guard !Task.isCancelled, let self else { return }
            self.pendingForegroundRestore = nil
            self.foregroundRestoreClearTask = nil
        }
    }

    private func captureBackgroundScrollSnapshotIfNeeded() {
        isAppInactive = true
        foregroundRestoreClearTask?.cancel()
        foregroundRestoreClearTask = nil
        if backgroundSnapshot == nil, let pending = pendingForegroundRestore {
            backgroundSnapshot = pending
            pendingForegroundRestore = nil
            return
        }
        pendingForegroundRestore = nil
        guard backgroundSnapshot == nil,
              isViewLoaded,
              collectionView.window != nil,
              !shownIDs.isEmpty
        else { return }
        backgroundSnapshot = BackgroundScrollSnapshot(
            anchor: captureAnchor(),
            wasFollowing: latch.isFollowing,
            generation: applied?.generation)
    }

    private func clearPendingForegroundRestore() {
        foregroundRestoreClearTask?.cancel()
        foregroundRestoreClearTask = nil
        pendingForegroundRestore = nil
    }

    private func restoreForegroundAnchorIfNeeded() {
        guard !isAppInactive,
              let saved = pendingForegroundRestore,
              isViewLoaded,
              collectionView.window != nil,
              saved.generation == applied?.generation,
              !shownIDs.isEmpty,
              !latch.isUserScrolling,
              !collectionView.isTracking,
              !collectionView.isDecelerating
        else { return }
        if saved.wasFollowing {
            if !latch.isFollowing {
                latch.reset()
                noteFollowing()
            }
        } else if latch.isFollowing {
            latch.disclosureSettled(isAtEnd: false)
            noteFollowing()
        }
        UIView.performWithoutAnimation {
            let wasUpdating = isUpdatingRows
            isUpdatingRows = true
            collectionView.layoutIfNeeded()
            restore(saved.anchor)
            isUpdatingRows = wasUpdating
        }
    }

    private func shedRenderMemory() {
        projectionCache.removeAll()
        ChatMarkdownRenderCache.shared.removeAll()
        // Only drop measured heights when off-screen. Keeping the bounded height
        // table (~64 B/row) while mounted avoids a page-sized scroll jump when
        // returning from Safari after a background memory warning.
        if isViewLoaded, collectionView.window == nil {
            let visibleIDs = Set(
                collectionView.indexPathsForVisibleItems.compactMap { layout.id(at: $0.item) })
            layout.forgetMeasurements(keeping: visibleIDs)
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        PerfTrace.setContext("chat", "shown")
        reconcileStaleUserScrollSessionIfNeeded()
        releaseHoldIfBack()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        projectionCache.removeAll()
        isHoldingTopJump = false
        isPulling = false
        userScrollObservedGesture = false
        isScrollToTopAnimating = false
        cancelTopJumpHoldLoad()
        pendingTopJumpLoad = nil
        topJumpHoldSawFailure = false
        backgroundSnapshot = nil
        clearPendingForegroundRestore()
        PerfTrace.setContext("chat", nil)
    }

    private func stopTimelineObservation() {
        timelineObservationToken &+= 1
    }

    /// Applies `timelineModel`'s rows now and as they change, while mounted in
    /// a window. SwiftUI takes no part: an update pass that read them
    /// would run again for every streamed token. Tracking starts in a turn of its
    /// own, since SwiftUI mounts the list inside a tracked body, which would
    /// take on whatever was read there.
    private func restartTimelineObservation() {
        stopTimelineObservation()
        guard isViewLoaded, collectionView.window != nil, timelineModel != nil else { return }
        applyLatestFromModel()
        let token = timelineObservationToken
        Task { [weak self] in self?.observeTimelineModel(token: token) }
    }

    private func observeTimelineModel(token: Int) {
        guard token == timelineObservationToken,
              collectionView.window != nil,
              let model = timelineModel
        else { return }
        withObservationTracking {
            _ = model.state
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.timelineObservationToken == token else { return }
                self.observeTimelineModel(token: token)
            }
        }
        applyLatestFromModel()
    }

    private func applyLatestFromModel() {
        guard let latest = timelineModel?.latest,
            applied?.generation != latest.generation || applied?.revision != latest.revision
        else { return }
        apply(latest)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let span = PerfTrace.begin("chat.did-layout")
        defer { PerfTrace.end(span) }
        updateBottomObstruction()
        restoreForegroundAnchorIfNeeded()
        liftEndClearOfCollapseControl()
        reportFirstLayoutIfReady()
        requestOlderIfShort()
        noteCollapseAvailability()
        notePreviousMessageAvailability()
    }

    private var resolvedRowActions: ChatRowActions {
        if let cachedRowActions { return cachedRowActions }
        let previewFile: @MainActor (String, String?) -> Void = { [weak self] path, title in
            self?.actions.previewFile?(path, title)
        }
        let built = ChatRowActions(
            toggle: { [weak self] id in self?.toggle(id) },
            loadOlder: { [weak self] in self?.actions.loadOlder() },
            loadNewer: { [weak self] in self?.actions.loadNewer() },
            copy: { text in UIPasteboard.general.string = text },
            selectText: { [weak self] text in self?.selectText(text) },
            missingOutputText: actions.missingOutputText,
            toggleFile: { [weak self] id, path in self?.toggleFile(id, path: path) },
            showFile: { [weak self] id, path in self?.showFile(id, path: path) },
            retryOutput: { [weak self] id in self?.retryOutput(id) },
            olderPull: olderPull,
            thumbnails: actions.thumbnails,
            htmlPreviews: actions.htmlPreviews,
            previewImage: { [weak self] path, title, thumbnail in
                self?.previewImage(path, title: title, thumbnail: thumbnail)
            },
            previewFile: actions.canPreviewFiles ? previewFile : nil,
            openHostLink: { [weak self] link in self?.actions.openHostLink(link) ?? false })
        cachedRowActions = built
        return built
    }

    private func previewImage(_ path: String, title: String? = nil, thumbnail: UIImage?) {
        if ChatImageLink.mediaKind(for: path) == .video {
            actions.previewFile?(path, title)
            return
        }
        for id in shownIDs.reversed() {
            guard let row = rowsByID[id],
                let gallery = ChatImageGalleryController.galleryItems(
                    from: row.messageImages, tappedPath: path)
            else { continue }
            let thumbnails = actions.thumbnails
            ChatImageGalleryController(
                items: gallery.items,
                initialIndex: gallery.initialIndex,
                placeholderProvider: { itemPath in
                    if itemPath == path, let thumbnail { return thumbnail }
                    return thumbnails?.image(of: itemPath)
                },
                loadImage: actions.loadImage
            )
            .present(from: self)
            return
        }
        ChatImagePreviewController(
            path: path, displayTitle: title, placeholder: thumbnail, loadImage: actions.loadImage)
            .present(from: self)
    }

    // MARK: Updates

    /// For a caller that puts an apply off to a later turn, when a newer state
    /// may be in. `apply` itself takes a lower revision: a `ChatTimelineModel`
    /// that was reset, or another one, counts from the start again.
    func applyUnlessOutdated(_ state: ChatTimelineState) {
        if let newest = heldState ?? applied, newest.generation == state.generation,
            state.revision < newest.revision
        {
            return
        }
        apply(state)
    }

    func apply(_ state: ChatTimelineState) {
        loadViewIfNeeded()
        guard cellRegistration != nil else { return }
        if olderPull.phase == .requested, !Self.offersOlderHistory(state) { olderRequestHasShown = true }
        reconcileStaleUserScrollSessionIfNeeded()
        // Applying rows clamps an offset past the end to the new end, which
        // the drag or bounce then undoes on its next frame. Past the start
        // it puts the reader's row back at the start itself, which ends the
        // bounce there and then. Within bounds, a live drag or momentum
        // deceleration holds updates of the same conversation so `restore`
        // never overwrites UIKit's active pan base or momentum target.
        if ChatFollowLatch.shouldHoldUpdate(
            isHeldPastEnd: isHeldPastEnd,
            isHeldPastStart: isHeldPastStart,
            sameGeneration: applied?.generation == state.generation,
            isHoldingTopJump: isHoldingTopJump,
            isUserScrolling: latch.isUserScrolling,
            isTracking: collectionView.isTracking,
            isDecelerating: collectionView.isDecelerating)
        {
            heldState = state
            return
        }
        heldState = nil
        if let applied, applied.generation == state.generation, applied.revision == state.revision {
            return
        }
        let span = PerfTrace.begin("chat.apply")
        defer { PerfTrace.end(span) }
        PerfTrace.count("chat.apply.rows", state.rows.count)
        let previous = applied
        let sameGeneration = previous?.generation == state.generation
        applied = state
        var keepsEveryRow = false
        if sameGeneration, let previous, state.rows.count >= previous.rows.count,
            previous.rows.count == allRows.count,
            state.rows.first?.id == previous.rows.first?.id
        {
            let prevRows = previous.rows
            let nextRows = state.rows
            let sharedCount = prevRows.count
            var matchedPrefixIDs = true
            for index in 0..<sharedCount {
                let row = nextRows[index]
                let prev = prevRows[index]
                if row.hasSameStorage(as: prev) && row.topSpacing == prev.topSpacing {
                    continue
                }
                if row.id != prev.id {
                    matchedPrefixIDs = false
                    break
                }
                allRows[row.id] = row
            }
            if matchedPrefixIDs {
                for index in sharedCount..<nextRows.count {
                    let row = nextRows[index]
                    if allRows[row.id] == nil {
                        allRows[row.id] = row
                    } else {
                        matchedPrefixIDs = false
                        break
                    }
                }
            }
            keepsEveryRow = matchedPrefixIDs
            if !matchedPrefixIDs {
                allRows = Dictionary(nextRows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            }
        } else {
            allRows = Dictionary(state.rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }

        guard let previous, sameGeneration else {
            projectionCache.removeAll()
            expanded = []
            expandedFiles = [:]
            disclosures = [:]
            openHeaders = []
            requestedOlderAtRowCount = nil
            isPulling = false
            isPullArmed = false
            olderPull.phase = .idle
            disclosureAnchor = nil
            isJumpAnimating = false
            isTopJumpAnimating = false
            isHoldingTopJump = false
            cancelTopJumpHoldLoad()
            pendingTopJumpLoad = nil
            topJumpHoldSawFailure = false
            activeMessageJumpTarget = nil
            reportedStickyRowID = nil
            reportedStickyUserMessageRevision = nil
            if reportedStickyUserMessage != nil {
                reportedStickyUserMessage = nil
                Task { @MainActor [weak self] in
                    guard let self, self.reportedStickyUserMessage == nil else { return }
                    self.actions.stickyUserMessageChanged(nil)
                }
            }
            backgroundSnapshot = nil
            clearPendingForegroundRestore()
            latch.reset()
            noteFollowing()
            if let model = timelineModel,
                model.measuredConversationGeneration == state.generation,
                !model.measuredHeights.isEmpty
            {
                layout.seedMeasurements(model.measuredHeights)
            }
            let projected = projectAllRows()
            needsInitialEndPreposition = true
            UIView.performWithoutAnimation {
                commitReload(projected)
                if collectionView.bounds.width > 0, collectionView.bounds.height > 0 {
                    if shownIDs.isEmpty {
                        let wasUpdating = isUpdatingRows
                        let hadScrolled = scrolledWhileUpdatingRows
                        isUpdatingRows = true
                        collectionView.contentOffset.y = collectionView.minOffsetY
                        isUpdatingRows = wasUpdating
                        scrolledWhileUpdatingRows = hadScrolled
                    } else {
                        prepositionToEstimatedEndIfNeeded()
                    }
                    PerfTrace.span("chat.apply.layout") { collectionView.layoutIfNeeded() }
                    if reserveJumpControlRoom() {
                        PerfTrace.span("chat.apply.layout") { collectionView.layoutIfNeeded() }
                    }
                    pinToEnd()
                }
            }
            forgetMeasurements()
            if collectionView.bounds.width > 0, collectionView.bounds.height > 0 {
                reportFirstLayoutIfReady()
                requestOlderIfShort()
                noteCollapseAvailability()
                notePreviousMessageAvailability()
            }
            return
        }

        let anchor: ScrollAnchor =
            if let pending = pendingForegroundRestore, pending.generation == state.generation {
                pending.anchor
            } else {
                captureAnchor()
            }
        let cutsJumpShort = activeMessageJumpTarget != nil || isTopJumpAnimating
        if cutsJumpShort {
            activeMessageJumpTarget = nil
            isTopJumpAnimating = false
            collectionView.setContentOffset(collectionView.contentOffset, animated: false)
        }
        let previousOpenLiveGroups: [ChatEntryID] = openHeaders.isEmpty
            ? []
            : openHeaders.compactMap { header in
                if case .liveGroup(let id) = header { return id }
                return nil
            }
        if !expanded.isEmpty {
            expanded = expanded.filter { allRows[$0] != nil }
        }
        if !expandedFiles.isEmpty {
            expandedFiles = expandedFiles.filter { allRows[$0.key] != nil }
        }
        if !disclosures.isEmpty {
            disclosures = disclosures.filter { allRows[$0.key] != nil }
        }
        if !openHeaders.isEmpty {
            openHeaders = openHeaders.filter { header in
                switch header {
                case .turn(let id), .group(let id), .liveGroup(let id): allRows[.entry(id)] != nil
                case .liveTurn, .entry, .pending, .olderHistory: false
                }
            }
        }
        let previousShownIDs = shownIDs
        let projectionResult = projectedRowsPreservingReader(
            anchor: anchor,
            previousOpenLiveGroups: previousOpenLiveGroups)
        let sameStructure = projectionResult.sameStructure
        let changed = PerfTrace.span("chat.apply.changed") { projectionResult.changed }
        PerfTrace.count("chat.apply.changed-rows", changed.count)
        // A row expanded while it ran may have output now, and one a fold
        // gave back may never have read it. The request waits for this
        // update to finish, since it changes what the list is built from.
        let revealed = sameStructure ? [] : projectionResult.shownIDs.filter { shownIndexByID[$0] == nil }
        let wanting = (changed + revealed).filter { wantsOutput($0, retrying: false) }
        if !wanting.isEmpty {
            Task { @MainActor [weak self] in
                for id in wanting { self?.requestOutput(id) }
            }
        }
        let changesRows = !sameStructure || !changed.isEmpty
        // A jump cut short still has to reach its row, and only `restore` takes it there.
        let leavesLayoutToNextPass = changesRows && !previousShownIDs.isEmpty && !cutsJumpShort
            && keepsPlaceWithoutRestore(anchor, changed: changed, sameStructure: sameStructure)
        if changesRows {
            let changesOnlyBelowViewport =
                sameStructure && !latch.isFollowing
                && changed.allSatisfy { id in
                    guard let index = layout.index(of: id) else { return false }
                    return layout.geometry.minY(at: index) >= visibleBottom
                }
            UIView.performWithoutAnimation {
                if previousShownIDs.isEmpty, !projectionResult.shownIDs.isEmpty,
                    latch.isFollowing, !isJumpAnimating
                {
                    needsInitialEndPreposition = true
                    commitReload(projectionResult)
                    if collectionView.bounds.width > 0, collectionView.bounds.height > 0 {
                        prepositionToEstimatedEndIfNeeded()
                        PerfTrace.span("chat.apply.layout") { collectionView.layoutIfNeeded() }
                        if reserveJumpControlRoom() {
                            PerfTrace.span("chat.apply.layout") { collectionView.layoutIfNeeded() }
                        }
                        pinToEnd()
                    }
                } else {
                    // The layout holds the reader's row while the rows change, so
                    // the rows built are the ones that will show.
                    layout.updateAnchor = updateAnchor(
                        anchor, in: projectionResult.shownIDs, indexByID: projectionResult.shownIndexByID)
                    isUpdatingRows = true
                    commitIncrementalUpdate(
                        from: previousShownIDs, to: projectionResult, reconfigure: changed)
                    isUpdatingRows = false
                    layout.updateAnchor = nil
                    if leavesLayoutToNextPass {
                        scrolledWhileUpdatingRows = false
                        collectionView.setNeedsLayout()
                        return
                    }
                    PerfTrace.span("chat.apply.layout") { collectionView.layoutIfNeeded() }
                    let beforeRestoreY = collectionView.contentOffset.y
                    restore(anchor)
                    let restoreMoved = abs(collectionView.contentOffset.y - beforeRestoreY) > 0.5
                    // Going back to the reader's row can show rows above it that
                    // nobody measured yet. One that measures off its guess moves
                    // everything under it, so the row goes back once they have.
                    if !changesOnlyBelowViewport, (!sameStructure || restoreMoved) {
                        PerfTrace.span("chat.apply.layout") { collectionView.layoutIfNeeded() }
                        restore(anchor)
                    }
                    if reserveJumpControlRoom(), latch.isFollowing, !isJumpAnimating {
                        PerfTrace.span("chat.apply.layout") { collectionView.layoutIfNeeded() }
                        pinToEnd()
                    }
                    if scrolledWhileUpdatingRows {
                        scrolledWhileUpdatingRows = false
                        scrollViewDidScroll(collectionView)
                    }
                }
            }
        }
        if var pending = pendingTopJumpLoad {
            if Self.isLoadingOlderHistory(state) {
                pending.sawLoading = true
                pendingTopJumpLoad = pending
            } else {
                let firstBuilt = state.rows.first(where: { $0.id != .olderHistory })?.id
                let prependedAtTop = firstBuilt != pending.firstContentRowBefore
                if pending.sawLoading || prependedAtTop || !Self.offersOlderHistory(state) {
                    pendingTopJumpLoad = nil
                    if Self.isFailedOlderHistory(state) {
                        topJumpHoldSawFailure = true
                    }
                    if olderPull.phase == .requested {
                        olderPull.phase = .idle
                    }
                }
            }
        }
        // Once the row shows the request, its own state takes over. A page
        // that landed while the list was held leaves the row available
        // again, with the request over.
        if olderPull.phase == .requested, olderRequestHasShown || !Self.offersOlderHistory(state) {
            olderPull.phase = .idle
        }
        if !keepsEveryRow { forgetMeasurements() }
        continueTopJumpHoldIfNeeded()
        // `viewDidLayoutSubviews` reports the rest once the rows are laid out.
        guard !leavesLayoutToNextPass else { return }
        reportFirstLayoutIfReady()
        requestOlderIfShort()
        noteCollapseAvailability()
        notePreviousMessageAvailability()
    }

    /// Whether the next layout pass alone leaves the reader where they are:
    /// `ChatCollectionView` pins a following list to its end, and
    /// `ChatTimelineLayout` holds the row at the top of the screen while rows
    /// from it down change height.
    private func keepsPlaceWithoutRestore(
        _ anchor: ScrollAnchor, changed: [ChatRowID], sameStructure: Bool
    ) -> Bool {
        guard collectionView.window != nil, pendingForegroundRestore == nil, !isJumpAnimating else { return false }
        switch anchor {
        case .end:
            return latch.isFollowing
        case .rows(let rows):
            guard sameStructure, let top = rows.first(where: { $0.0 != .olderHistory }),
                let topIndex = shownIndexByID[top.0]
            else { return false }
            return changed.allSatisfy { id in shownIndexByID[id].map { $0 >= topIndex } ?? false }
        }
    }

    /// Whether `state`'s Load Earlier row offers a request rather than
    /// showing one.
    private static func offersOlderHistory(_ state: ChatTimelineState) -> Bool {
        guard case .olderHistory(.available)? = state.rows.first(where: { $0.id == .olderHistory })?.content else {
            return false
        }
        return true
    }

    private static func isLoadingOlderHistory(_ state: ChatTimelineState?) -> Bool {
        guard case .olderHistory(.loading)? = state?.rows.first(where: { $0.id == .olderHistory })?.content else {
            return false
        }
        return true
    }

    private static func isFailedOlderHistory(_ state: ChatTimelineState) -> Bool {
        guard case .olderHistory(.failed)? = state.rows.first(where: { $0.id == .olderHistory })?.content else {
            return false
        }
        return true
    }

    /// Folds the applied rows as the open headers say, while keeping a live
    /// turn or live tool group open when the reader is actively reading inside
    /// it (`!latch.isFollowing`) as it settles.
    private struct ProjectionApplyResult {
        let shownIDs: [ChatRowID]
        let shownRows: [ChatRow]
        let shownIndexByID: [ChatRowID: Int]
        let sameStructure: Bool
        let changed: [ChatRowID]
    }

    private func projectedRowsPreservingReader(
        anchor: ScrollAnchor,
        previousOpenLiveGroups: [ChatEntryID]
    ) -> ProjectionApplyResult {
        let span = PerfTrace.begin("chat.apply.project")
        defer { PerfTrace.end(span) }
        var anchoredIDs: [ChatRowID] = []
        if case .rows(let rows) = anchor {
            anchoredIDs.append(contentsOf: rows.map(\.0))
        }
        if let disc = disclosureAnchor {
            anchoredIDs.append(disc)
        }
        let output = ChatTimelineProjection.projectPreservingReader(
            applied?.rows ?? [],
            turns: applied?.turns ?? [],
            precedingTurnEnd: applied?.precedingTurnEnd,
            signals: applied?.signals ?? ChatTurnSignals(),
            open: &openHeaders,
            isFollowing: latch.isFollowing,
            anchoredIDs: anchoredIDs,
            wasShown: { shownIndexByID[$0] != nil },
            previousOpenLiveGroups: previousOpenLiveGroups,
            cache: projectionCache)
        return updateProjectedState(output)
    }

    /// Folds the applied rows as the open headers say, returning the projected
    /// rows ready to commit to `collectionView`.
    private func projectAllRows() -> ProjectionApplyResult {
        let span = PerfTrace.begin("chat.apply.project")
        defer { PerfTrace.end(span) }
        let output = ChatTimelineProjection.project(
            applied?.rows ?? [], turns: applied?.turns ?? [], precedingTurnEnd: applied?.precedingTurnEnd,
            signals: applied?.signals ?? ChatTurnSignals(), open: openHeaders, cache: projectionCache)
        return updateProjectedState(output)
    }

    private func updateProjectedState(_ output: ChatTimelineProjection.Output) -> ProjectionApplyResult {
        let previousTrajectoryCount = trajectories.count
        let outRows = output.rows

        // Zero-allocation fast path when row count matches: verify identical ID
        // order and find modified rows in one indexed scan without Set, Array,
        // or Dictionary probes.
        var sameStructure = (outRows.count == shownRows.count)
        var changed: [ChatRowID] = []
        if sameStructure {
            for index in 0..<outRows.count {
                let row = outRows[index]
                let prev = shownRows[index]
                if row.hasSameStorage(as: prev) && row.placement == prev.placement {
                    continue
                }
                if row.id != prev.id {
                    sameStructure = false
                    break
                }
                if row.revision != prev.revision || row.placement != prev.placement {
                    changed.append(row.id)
                }
            }
        }

        let nextIDs: [ChatRowID]
        let nextRows: [ChatRow]
        let nextIndexByID: [ChatRowID: Int]
        if sameStructure {
            nextIDs = shownIDs
            nextRows = outRows
            nextIndexByID = shownIndexByID
            for id in changed {
                if let index = nextIndexByID[id] {
                    rowsByID[id] = outRows[index]
                }
            }
        } else {
            changed.removeAll(keepingCapacity: true)
            var dedupIDs: [ChatRowID] = []
            var dedupRows: [ChatRow] = []
            var nextRowsByID: [ChatRowID: ChatRow] = [:]
            var indexMap: [ChatRowID: Int] = [:]
            dedupIDs.reserveCapacity(outRows.count)
            dedupRows.reserveCapacity(outRows.count)
            nextRowsByID.reserveCapacity(outRows.count)
            indexMap.reserveCapacity(outRows.count)
            for row in outRows {
                if nextRowsByID[row.id] == nil {
                    let pos = dedupIDs.count
                    dedupIDs.append(row.id)
                    dedupRows.append(row)
                    nextRowsByID[row.id] = row
                    indexMap[row.id] = pos
                    if let old = rowsByID[row.id],
                        !(old.hasSameStorage(as: row) && old.placement == row.placement),
                        old.revision != row.revision || old.placement != row.placement
                    {
                        changed.append(row.id)
                    }
                }
            }
            nextIDs = dedupIDs
            nextRows = dedupRows
            nextIndexByID = indexMap
            rowsByID = nextRowsByID
        }

        owners = output.owners
        if (!sameStructure && projectionCache.count > output.trajectories.count)
            || projectionCache.count > output.trajectories.count + 32
        {
            projectionCache.prune(keeping: Set(allRows.keys))
        }
        trajectories = output.trajectories
        if sameStructure, trajectories.count == previousTrajectoryCount, !trajectories.isEmpty {
            let lastIdx = trajectories.count - 1
            for id in trajectories[lastIdx].shownIDs {
                trajectoryByRow[id] = lastIdx
            }
        } else {
            trajectoryByRow = Dictionary(minimumCapacity: nextIDs.count)
            for (index, trajectory) in trajectories.enumerated() {
                for id in trajectory.shownIDs { trajectoryByRow[id] = index }
            }
        }
        if let id = disclosureAnchor, rowsByID[id] == nil {
            disclosureAnchor = owners[id]
        }
        if let id = activeMessageJumpTarget, rowsByID[id] == nil {
            activeMessageJumpTarget = owners[id]
        }
        return ProjectionApplyResult(
            shownIDs: nextIDs,
            shownRows: nextRows,
            shownIndexByID: nextIndexByID,
            sameStructure: sameStructure,
            changed: changed)
    }

    private func commitReload(_ result: ProjectionApplyResult) {
        shownIDs = result.shownIDs
        shownRows = result.shownRows
        shownIndexByID = result.shownIndexByID
        rebuildUserMessageIndices()
        structureGeneration += 1
        PerfTrace.span("chat.apply.reload") { collectionView.reloadData() }
    }

    private func rebuildUserMessageIndices() {
        userMessageIndices.removeAll(keepingCapacity: true)
        for index in shownRows.indices where shownRows[index].isUserMessage {
            userMessageIndices.append(index)
        }
    }

    private func updateUserMessageIndicesAfterBatch(
        previousCount: Int,
        deletes: [Int],
        inserts: [Int]
    ) {
        if deletes.isEmpty, let firstInsert = inserts.first, firstInsert == previousCount,
            inserts.count == shownRows.count - previousCount
        {
            for index in previousCount..<shownRows.count where shownRows[index].isUserMessage {
                userMessageIndices.append(index)
            }
            return
        }
        rebuildUserMessageIndices()
    }

    private func commitIncrementalUpdate(
        from previousShownIDs: [ChatRowID],
        to result: ProjectionApplyResult,
        reconfigure: [ChatRowID]
    ) {
        if reconfigure.contains(where: { changesCellKind($0, in: result) }) {
            commitReload(result)
            return
        }
        if result.sameStructure {
            shownRows = result.shownRows
            let paths = reconfigure.compactMap { shownIndexByID[$0].map { IndexPath(item: $0, section: 0) } }
            guard !paths.isEmpty else { return }
            layout.invalidateEstimatedHeights(for: withoutCells(reconfigure))
            PerfTrace.span("chat.apply.diff") {
                collectionView.reconfigureItems(at: paths)
            }
            return
        }

        let plan = ChatTimelineDiff.plan(from: previousShownIDs, to: result.shownIDs)
        switch plan {
        case .noChange:
            shownRows = result.shownRows
            let paths = reconfigure.compactMap { shownIndexByID[$0].map { IndexPath(item: $0, section: 0) } }
            if !paths.isEmpty {
                layout.invalidateEstimatedHeights(for: withoutCells(reconfigure))
                PerfTrace.span("chat.apply.diff") { collectionView.reconfigureItems(at: paths) }
            }
        case .reload:
            commitReload(result)
        case .batch(let deletes, let inserts):
            let canBatch =
                !previousShownIDs.isEmpty
                && !result.shownIDs.isEmpty
                && collectionView.numberOfSections > 0
                && collectionView.numberOfItems(inSection: 0) == previousShownIDs.count
            guard canBatch else {
                commitReload(result)
                return
            }
            PerfTrace.span("chat.apply.diff") {
                layout.markReconfigured(withoutCells(reconfigure))
                collectionView.performBatchUpdates {
                    self.shownIDs = result.shownIDs
                    self.shownRows = result.shownRows
                    self.shownIndexByID = result.shownIndexByID
                    self.updateUserMessageIndicesAfterBatch(
                        previousCount: previousShownIDs.count,
                        deletes: deletes,
                        inserts: inserts)
                    self.structureGeneration += 1
                    if !deletes.isEmpty {
                        collectionView.deleteItems(at: deletes.map { IndexPath(item: $0, section: 0) })
                    }
                    if !inserts.isEmpty {
                        collectionView.insertItems(at: inserts.map { IndexPath(item: $0, section: 0) })
                    }
                }
                if !reconfigure.isEmpty {
                    let insertedSet = Set(inserts)
                    var reconfigurePaths: [IndexPath] = []
                    reconfigurePaths.reserveCapacity(reconfigure.count)
                    for id in reconfigure {
                        if let index = shownIndexByID[id], !insertedSet.contains(index) {
                            reconfigurePaths.append(IndexPath(item: index, section: 0))
                        }
                    }
                    if !reconfigurePaths.isEmpty {
                        collectionView.reconfigureItems(at: reconfigurePaths)
                    }
                }
            }
        }
    }

    /// The rows only an estimate can size. One on screen keeps its height until
    /// its cell measures: guessing in between resizes it twice for one change.
    private func withoutCells(_ ids: [ChatRowID]) -> [ChatRowID] {
        ids.filter { id in
            guard let index = shownIndexByID[id] else { return true }
            return collectionView.cellForItem(at: IndexPath(item: index, section: 0)) == nil
        }
    }

    /// A cell can only be reconfigured through the registration it came from.
    private func changesCellKind(_ id: ChatRowID, in result: ProjectionApplyResult) -> Bool {
        guard let before = shownIndexByID[id], let after = result.shownIndexByID[id] else { return false }
        return shownRows[before].drawsNativeMarkdown != result.shownRows[after].drawsNativeMarkdown
    }

    /// Keeps the heights of folded rows too, so opening a fold again lays
    /// out what was measured rather than guesses.
    private func forgetMeasurements() {
        layout.forgetMeasurements(keeping: Set(allRows.keys).union(rowsByID.keys))
    }

    /// Keeps `height` at the top clear of rows at rest, for chrome that
    /// floats over the list's top edge; rows still scroll beneath it. A list
    /// resting at its top stays there.
    func setTopObstruction(_ height: CGFloat) {
        loadViewIfNeeded()
        guard let transition = ChatTopObstructionTransition.decide(
            currentTopInset: collectionView.contentInset.top,
            baseTopInset: Self.contentInsets.top,
            obstructionHeight: height,
            contentOffsetY: collectionView.contentOffset.y,
            minOffsetY: collectionView.minOffsetY,
            isFollowing: latch.isFollowing,
            isUserScrolling: latch.isUserScrolling,
            isTracking: collectionView.isTracking,
            isDecelerating: collectionView.isDecelerating,
            hasWindow: collectionView.window != nil,
            reduceMotion: UIAccessibility.isReduceMotionEnabled)
        else { return }
        let applyTopInset = { [self] in
            collectionView.contentInset.top = transition.topInset
            collectionView.verticalScrollIndicatorInsets.top = transition.indicatorTopInset
            if transition.pinsToNewMinOffset {
                collectionView.contentOffset.y = collectionView.minOffsetY
            }
            invalidateShortContentLayoutIfNeeded()
        }
        guard transition.animates, pendingForegroundRestore == nil else {
            applyTopInset()
            restoreForegroundAnchorIfNeeded()
            collectionView.setNeedsLayout()
            return
        }
        UIView.animate(
            withDuration: ChatTopObstructionTransition.animationDuration, delay: 0,
            options: [.allowUserInteraction, .beginFromCurrentState, UIView.AnimationOptions(rawValue: 7 << 16)]
        ) { [self] in
            applyTopInset()
            collectionView.layoutIfNeeded()
        }
    }

    /// Sets the visual bottom y (in collection-view coordinates) of a sticky user
    /// prompt nestled beside the camera above `topObstruction`, or nil for standard placement.
    func setStickyTopReferenceY(_ y: CGFloat?) {
        loadViewIfNeeded()
        guard stickyTopReferenceY != y else { return }
        stickyTopReferenceY = y
        noteStickyUserMessage()
    }

    /// Keeps the list below window y `edge` clear of rows at rest, for
    /// chrome that floats over the list's bottom edge; rows still scroll
    /// beneath it. Measured against the list's own frame, which can stop
    /// short of the screen's bottom (a raised keyboard, the home indicator)
    /// by a different amount than the chrome's safe area says.
    ///
    /// `keyboardLift` is how much of that is the keyboard raising the chrome.
    func setBottomEdge(
        _ edge: CGFloat?, keyboardLift: CGFloat = 0, keyboardIsFalling: Bool = false
    ) {
        loadViewIfNeeded()
        guard bottomEdge != edge || self.keyboardLift != keyboardLift else { return }
        bottomEdge = edge
        self.keyboardLift = keyboardLift
        self.keyboardIsFalling = keyboardIsFalling
        updateBottomObstruction()
    }

    private func updateBottomObstruction() {
        var height: CGFloat = 0
        if let bottomEdge, collectionView.window != nil {
            let bottom = collectionView.convert(collectionView.bounds, to: nil).maxY
            let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : 2
            height = (max(0, bottom - bottomEdge) * scale).rounded() / scale
        }
        // The Composer folds as the keyboard falls. Its change of height is
        // spread over the fall, so the rows have one motion and cannot reverse.
        let chrome = height - keyboardLift
        let previousChrome = chromeObstruction ?? chrome
        let chromeChanged = abs(previousChrome - chrome) > 0.5
        chromeObstruction = chrome
        if !keyboardIsFalling || keyboardLift <= 0 {
            chromeHandover = nil
        } else if chromeChanged {
            chromeHandover = (previousChrome - chrome, keyboardLift)
        }
        if let chromeHandover {
            height += (chromeHandover.excess * keyboardLift / chromeHandover.lift)
        }
        guard bottomObstruction != height else { return }
        bottomObstruction = height
        guard chromeChanged, chromeHandover == nil, collectionView.window != nil,
            !isAppInactive, pendingForegroundRestore == nil,
            !collectionView.isTracking, !collectionView.isDecelerating, !latch.isUserScrolling
        else {
            settleBottomObstruction()
            return
        }
        // The chrome eases to its new height and the rows ease along.
        UIView.animate(
            withDuration: 0.25, delay: 0,
            options: [.allowUserInteraction, UIView.AnimationOptions(rawValue: 7 << 16)]
        ) { [self] in
            settleBottomObstruction()
            collectionView.layoutIfNeeded()
        }
    }

    private func settleBottomObstruction() {
        applyBottomInset()
        invalidateShortContentLayoutIfNeeded()
        restoreForegroundAnchorIfNeeded()
        collectionView.setNeedsLayout()
    }

    /// A short list's blank space above its rows (`topPadding`) follows the
    /// unobstructed height; a longer list has none, so invalidating every
    /// layout attribute on an inset change mid-scroll only stalls the frame.
    private func invalidateShortContentLayoutIfNeeded() {
        let nextVisible = ChatTimelineLayout.visibleHeight(of: collectionView)
        if layout.geometry.topPadding > 0 || layout.geometry.contentHeight < nextVisible {
            layout.invalidateLayout()
        }
    }

    /// Keeps `height` at the bottom clear of rows while Collapse Steps
    /// shows, so the button never covers the newest row.
    func setCollapseControlClearance(_ height: CGFloat) {
        loadViewIfNeeded()
        guard collapseControlClearance != height else { return }
        collapseControlClearance = height
        reserveCollapseControlRoom()
    }

    /// Keeps `height` at the bottom clear of rows while Earlier Message
    /// shows at the end of the list, so the button never covers the newest row.
    func setJumpControlClearance(_ height: CGFloat) {
        loadViewIfNeeded()
        guard jumpControlClearance != height else { return }
        jumpControlClearance = height
        reserveJumpControlRoom()
    }

    /// Keeps `width` at the trailing edge clear of rows, for chrome that
    /// floats over it, such as the Workspace terminals handle.
    func setTrailingReserve(_ width: CGFloat) {
        loadViewIfNeeded()
        guard layout.trailingReserve != width else { return }
        layout.trailingReserve = width
        collectionView.setNeedsLayout()
    }

    private var bottomControlReserve: CGFloat {
        max(collapseControlReserve, jumpControlReserve)
    }

    private var unreservedMaxOffsetY: CGFloat {
        let view = collectionView
        return max(
            view.minOffsetY,
            view.contentSize.height + view.adjustedContentInset.bottom - bottomControlReserve - view.bounds.height)
    }

    private var reserveChangesInTurn = 0
    private var reserveResetScheduled = false
    private static let maxReserveChangesPerTurn = 2

    private func canMutateControlReserveInTurn() -> Bool {
        guard reserveChangesInTurn < Self.maxReserveChangesPerTurn else { return false }
        reserveChangesInTurn += 1
        if !reserveResetScheduled {
            reserveResetScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.reserveChangesInTurn = 0
                self.reserveResetScheduled = false
            }
        }
        return true
    }

    private func reserveCollapseControlRoom() {
        let reserve = reportedCanCollapse ? collapseControlClearance : 0
        guard collapseControlReserve != reserve, canMutateControlReserveInTurn() else { return }
        collapseControlReserve = reserve
        applyBottomInset()
        invalidateShortContentLayoutIfNeeded()
        collectionView.setNeedsLayout()
    }

    @discardableResult
    private func reserveJumpControlRoom() -> Bool {
        let reserve = offersPreviousMessageAtEnd ? jumpControlClearance : 0
        guard jumpControlReserve != reserve, canMutateControlReserveInTurn() else { return false }
        jumpControlReserve = reserve
        applyBottomInset()
        invalidateShortContentLayoutIfNeeded()
        collectionView.setNeedsLayout()
        return true
    }

    private func applyBottomInset() {
        let targetBottom = Self.contentInsets.bottom + bottomObstruction + bottomControlReserve
        if abs(collectionView.contentInset.bottom - targetBottom) > 0.25 {
            collectionView.contentInset.bottom = targetBottom
        }
        if abs(collectionView.verticalScrollIndicatorInsets.bottom - bottomObstruction) > 0.25 {
            collectionView.verticalScrollIndicatorInsets.bottom = bottomObstruction
        }
        // Room given back leaves no blank space past the end at rest.
        if !isAppInactive, pendingForegroundRestore == nil,
            !collectionView.isTracking, !collectionView.isDecelerating, !latch.isUserScrolling,
            collectionView.contentOffset.y > collectionView.maxOffsetY + 0.25
        {
            collectionView.contentOffset.y = collectionView.maxOffsetY
        }
    }

    /// Where rows stop being readable: the bottom chrome covers the rest.
    private var visibleBottom: CGFloat {
        collectionView.contentOffset.y + collectionView.bounds.height - bottomObstruction
    }

    /// A list resting with its end under Collapse Steps, or past the bottom
    /// edge by no more than the button's room (a short last turn just
    /// opened, say), moves to its end so its newest rows sit above the
    /// button and take taps. Further from the end the reader is scrolling
    /// through a long turn, and the room lets its last row scroll clear.
    private func liftEndClearOfCollapseControl() {
        guard wantsEndClearOfCollapseControl else { return }
        wantsEndClearOfCollapseControl = false
        let view = collectionView
        let reserve = collapseControlReserve
        guard reserve > 0, !view.isTracking, !view.isDecelerating, !latch.isFollowing else { return }
        let end = view.maxOffsetY
        let offset = view.contentOffset.y
        guard offset < end - 0.5, offset >= end - 2 * reserve else { return }
        view.contentOffset.y = end
    }

    /// Back to the newest row and following, as after a send. Waits for the
    /// layout the send's inset changes cause before pinning.
    func followLatest() {
        clearPendingForegroundRestore()
        cancelProgrammaticJump()
        disclosureAnchor = nil
        latch.reset()
        noteFollowing()
        flushHeldStateForCommand()
        collectionView.setNeedsLayout()
    }

    /// The first open turn actually on screen, rather than the most
    /// recently expanded turn elsewhere in the conversation.
    private var collapseTarget: (trajectory: ChatTimelineProjection.Trajectory, row: ChatRowID)? {
        guard !openHeaders.isEmpty || !expanded.isEmpty || !expandedFiles.isEmpty else { return nil }
        // Making room for the button moves only a list at its end up, by as
        // far as it rests past the end without that room. Measured from no
        // later than that end, the window is the same with or without the
        // room, so making or giving it back never changes the answer; away
        // from the end it starts at the top edge.
        let view = collectionView
        let unreservedEnd = unreservedMaxOffsetY
        let top = min(view.contentOffset.y, unreservedEnd) + view.adjustedContentInset.top
        var checkedScopes: Set<Int> = []
        for index in layout.geometry.indices(from: top, to: visibleBottom) {
            guard let id = layout.id(at: index), let scope = trajectoryByRow[id],
                checkedScopes.insert(scope).inserted
            else { continue }
            let trajectory = trajectories[scope]
            // A folded turn ending at the top edge leaves the open turn
            // under it in view.
            if trajectory.shownIDs.contains(where: {
                openHeaders.contains($0) || expanded.contains($0) || expandedFiles[$0]?.isEmpty == false
            }) {
                return (trajectory, id)
            }
        }
        return nil
    }

    /// Folds this turn's groups, reasoning, tool output and file diffs in
    /// one update. Other turns keep their disclosures and measurements.
    func collapseCurrentTrajectory() {
        guard let target = collapseTarget, cellRegistration != nil else { return }
        let scope = target.trajectory
        let offset = max(0, rowTop(target.row))
        let details = scope.shownIDs.filter {
            openHeaders.contains($0) || expanded.contains($0) || expandedFiles[$0]?.isEmpty == false
        }
        let preferred = scope.turnHeader ?? details.first ?? target.row
        _ = beginDisclosure(preferred)
        let changed = Set(expanded.filter(scope.contains))
            .union(expandedFiles.keys.filter(scope.contains))
        expanded = expanded.filter { !scope.contains($0) }
        expandedFiles = expandedFiles.filter { !scope.contains($0.key) }
        openHeaders = openHeaders.filter { !scope.contains($0) }
        for id in changed {
            lastDisclosure += 1
            disclosures[id] = lastDisclosure
        }
        let previousShownIDs = shownIDs
        let projected = projectAllRows()
        var anchorID = preferred
        var visited: Set<ChatRowID> = []
        while rowsByID[anchorID] == nil, visited.insert(anchorID).inserted, let owner = owners[anchorID] {
            anchorID = owner
        }
        disclosureAnchor = anchorID
        let reconfigure = Array(
            Set(projected.changed).union(changed.filter { projected.shownIndexByID[$0] != nil }))
        UIView.performWithoutAnimation {
            commitIncrementalUpdate(from: previousShownIDs, to: projected, reconfigure: reconfigure)
            collectionView.layoutIfNeeded()
            restore(.rows([(anchorID, offset)]))
        }
        // Restore clamps to the natural end when little content follows.
        // Never add trailing space just to pin a collapsed header at the top.
        noteCollapseAvailability()
        notePreviousMessageAvailability()
        if let index = layout.index(of: anchorID),
            let cell = collectionView.cellForItem(at: IndexPath(item: index, section: 0))
        {
            UIAccessibility.post(notification: .layoutChanged, argument: cell)
        }
    }

    private struct MessageJumpTarget: Equatable {
        let id: ChatRowID
        let contentOffsetY: CGFloat
    }

    /// Keeps the same `contentInsets.top` gap above a jumped-to bubble that
    /// the first row has at `minOffsetY`, hiding the row above behind the
    /// top chrome instead of leaving its bottom edge in view.
    private func messageAnchorOffset(for row: ChatRow) -> CGFloat {
        -max(0, row.topSpacing - Self.contentInsets.top)
    }

    private func destinationOffset(for id: ChatRowID, maxOffsetY: CGFloat? = nil) -> CGFloat? {
        guard let index = layout.index(of: id), let row = rowsByID[id] else { return nil }
        let visibleTop = layout.geometry.minY(at: index) - messageAnchorOffset(for: row)
        let raw = visibleTop - collectionView.adjustedContentInset.top
        let end = maxOffsetY ?? collectionView.maxOffsetY
        return min(max(raw, collectionView.minOffsetY), end)
    }

    private var offersPreviousMessageAtEnd: Bool {
        unreservedMaxOffsetY > collectionView.minOffsetY + 1
    }

    private func cancelProgrammaticJump() {
        cancelTopJumpHoldLoad()
        let hadJump = isJumpAnimating || isTopJumpAnimating || activeMessageJumpTarget != nil
        isJumpAnimating = false
        isTopJumpAnimating = false
        activeMessageJumpTarget = nil
        if hadJump {
            collectionView.setContentOffset(collectionView.contentOffset, animated: false)
        }
    }

    private var previousUserMessageTarget: MessageJumpTarget? {
        if isTopJumpAnimating { return nil }
        if isJumpAnimating {
            let end = collectionView.maxOffsetY
            return previousUserMessageTarget(at: end, maxOffsetY: end)
        }
        if let activeID = activeMessageJumpTarget,
            let activeIndex = layout.index(of: activeID),
            let activeOffset = destinationOffset(for: activeID)
        {
            return previousUserMessageTarget(
                at: activeOffset, maxOffsetY: collectionView.maxOffsetY, before: activeIndex)
        }
        let current = min(collectionView.contentOffset.y, collectionView.maxOffsetY)
        return previousUserMessageTarget(at: current, maxOffsetY: collectionView.maxOffsetY)
    }

    private func previousUserMessageTarget(
        at referenceOffset: CGFloat, maxOffsetY: CGFloat, before limit: Int? = nil
    ) -> MessageJumpTarget? {
        let view = collectionView
        let referenceVisibleTop = referenceOffset + view.adjustedContentInset.top
        let geometricUpper = layout.geometry.indices(from: referenceVisibleTop, to: referenceVisibleTop).upperBound
        let upper = min(limit ?? geometricUpper, geometricUpper)
        guard upper > 0 else { return nil }
        for index in stride(from: upper - 1, through: 0, by: -1) {
            guard let id = layout.id(at: index), let row = rowsByID[id], row.isUserMessage else { continue }
            let top = layout.geometry.minY(at: index) - messageAnchorOffset(for: row)
            guard top < referenceVisibleTop - 1 else { continue }
            let clamped = min(max(top - view.adjustedContentInset.top, view.minOffsetY), maxOffsetY)
            if clamped < referenceOffset - 1 {
                return MessageJumpTarget(id: id, contentOffsetY: clamped)
            }
        }
        return nil
    }

    private var nextUserMessageTarget: MessageJumpTarget? {
        if isJumpAnimating { return nil }
        if isTopJumpAnimating {
            return nextUserMessageTarget(at: collectionView.minOffsetY, from: 0)
        }
        if let activeID = activeMessageJumpTarget,
            let activeIndex = layout.index(of: activeID),
            let activeOffset = destinationOffset(for: activeID)
        {
            return nextUserMessageTarget(at: activeOffset, from: activeIndex + 1)
        }
        let current = min(collectionView.contentOffset.y, collectionView.maxOffsetY)
        return nextUserMessageTarget(at: current, from: 0)
    }

    private func nextUserMessageTarget(at referenceOffset: CGFloat, from startIndex: Int) -> MessageJumpTarget? {
        let view = collectionView
        let count = layout.geometry.count
        guard startIndex < count else { return nil }
        let referenceVisibleTop = referenceOffset + view.adjustedContentInset.top
        let maxOffset = view.maxOffsetY
        for index in startIndex..<count {
            guard let id = layout.id(at: index), let row = rowsByID[id], row.isUserMessage else { continue }
            let top = layout.geometry.minY(at: index) - messageAnchorOffset(for: row)
            guard top > referenceVisibleTop + 1 else { continue }
            let raw = top - view.adjustedContentInset.top
            if ChatFollowLatch.isAtEnd(offset: min(raw, maxOffset), maxOffset: maxOffset) {
                return nil
            }
            let clamped = max(raw, view.minOffsetY)
            if clamped > referenceOffset + 1 {
                return MessageJumpTarget(id: id, contentOffsetY: clamped)
            }
        }
        return nil
    }

    /// Earlier Message: animates upward to the previous user message above
    /// the reading viewport, or to the top when only non-user rows remain above.
    func jumpToPreviousUserMessage() {
        collectionView.layoutIfNeeded()
        guard let target = previousUserMessageTarget else {
            if !isTopJumpAnimating, collectionView.contentOffset.y > collectionView.minOffsetY + 1 {
                jumpToTop()
            } else if isAtTop, canStartTopJumpHoldLoad {
                olderPull.phase = .requested
                olderRequestHasShown = false
                actions.loadOlder()
            }
            return
        }
        animateToMessageJump(target)
    }

    func refreshPreviousMessageAvailability() {
        notePreviousMessageAvailability()
    }

    /// Newer Message: animates downward to the next user message below the
    /// reading viewport, or returns to the bottom when none remains.
    func jumpToNextUserMessage() {
        collectionView.layoutIfNeeded()
        guard let target = nextUserMessageTarget else {
            jumpToLatest()
            return
        }
        animateToMessageJump(target)
    }

    /// Scrolls smoothly to a specific row, such as when tapping the sticky
    /// user message header pinned at the top of the viewport.
    func scrollToRow(_ id: ChatRowID) {
        collectionView.layoutIfNeeded()
        guard let destination = destinationOffset(for: id) else { return }
        animateToMessageJump(MessageJumpTarget(id: id, contentOffsetY: destination))
    }

    private func animateToMessageJump(_ target: MessageJumpTarget) {
        clearPendingForegroundRestore()
        cancelProgrammaticJump()
        disclosureAnchor = target.id
        layout.holdTopPadding()
        latch.disclosureSettled(isAtEnd: false)
        noteFollowing()
        let start = collectionView.contentOffset.y
        if !UIAccessibility.isReduceMotionEnabled {
            if start - target.contentOffsetY > 2 * collectionView.bounds.height {
                collectionView.contentOffset.y = min(start, target.contentOffsetY + collectionView.bounds.height)
                collectionView.layoutIfNeeded()
            } else if target.contentOffsetY - start > 2 * collectionView.bounds.height {
                collectionView.contentOffset.y = max(start, target.contentOffsetY - collectionView.bounds.height)
                collectionView.layoutIfNeeded()
            }
        }
        guard let destination = destinationOffset(for: target.id) else {
            notePreviousMessageAvailability()
            return
        }
        if UIAccessibility.isReduceMotionEnabled || abs(collectionView.contentOffset.y - destination) <= 0.5 {
            settleMessageJump(to: target.id)
            return
        }
        collectionView.setContentOffset(CGPoint(x: 0, y: destination), animated: true)
        activeMessageJumpTarget = target.id
        noteCollapseAvailability()
        notePreviousMessageAvailability()
    }

    /// Jump to Top: animates directly to the start of the timeline, stepping
    /// within one screen first when far away.
    func jumpToTop() {
        clearPendingForegroundRestore()
        collectionView.layoutIfNeeded()
        guard collectionView.contentOffset.y > collectionView.minOffsetY + 0.5 else {
            notePreviousMessageAvailability()
            continueTopJumpHoldIfNeeded()
            return
        }
        cancelProgrammaticJump()
        disclosureAnchor = nil
        layout.holdTopPadding()
        latch.disclosureSettled(isAtEnd: false)
        noteFollowing()
        let top = collectionView.minOffsetY
        if !UIAccessibility.isReduceMotionEnabled,
            collectionView.contentOffset.y - top > 2 * collectionView.bounds.height
        {
            collectionView.contentOffset.y = min(collectionView.contentOffset.y, top + collectionView.bounds.height)
            collectionView.layoutIfNeeded()
        }
        if UIAccessibility.isReduceMotionEnabled
            || abs(collectionView.contentOffset.y - collectionView.minOffsetY) <= 0.5
        {
            settleTopJump()
            return
        }
        collectionView.setContentOffset(CGPoint(x: 0, y: collectionView.minOffsetY), animated: true)
        isTopJumpAnimating = true
        noteCollapseAvailability()
        notePreviousMessageAvailability()
    }

    /// Tracks whether the user is still holding the `↑` long-press. While held
    /// at the top with earlier history available, pauses 500ms, vibrates, and
    /// loads more, then continues scrolling to the new top as updates arrive.
    func setHoldingTopJump(_ isHolding: Bool) {
        loadViewIfNeeded()
        guard isHoldingTopJump != isHolding else { return }
        isHoldingTopJump = isHolding
        if isHolding {
            topJumpHoldSawFailure = false
            continueTopJumpHoldIfNeeded()
        } else {
            cancelTopJumpHoldLoad()
            pendingTopJumpLoad = nil
            topJumpHoldSawFailure = false
        }
        notePreviousMessageAvailability()
    }

    private var isAtTop: Bool {
        collectionView.contentOffset.y <= collectionView.minOffsetY + 0.5
    }

    private var canStartTopJumpHoldLoad: Bool {
        guard actions.canLoadOlder() else { return false }
        switch rowsByID[.olderHistory]?.content {
        case .olderHistory(.available)?:
            return true
        case .olderHistory(.failed)?:
            return !topJumpHoldSawFailure
        default:
            return false
        }
    }

    private func cancelTopJumpHoldLoad() {
        topJumpHoldLoadTask?.cancel()
        topJumpHoldLoadTask = nil
    }

    private func continueTopJumpHoldIfNeeded() {
        guard isHoldingTopJump, !latch.isUserScrolling else {
            cancelTopJumpHoldLoad()
            return
        }
        if isTopJumpAnimating || pendingTopJumpLoad != nil || Self.isLoadingOlderHistory(applied) {
            cancelTopJumpHoldLoad()
            return
        }
        if !isAtTop {
            cancelTopJumpHoldLoad()
            jumpToTop()
            return
        }
        guard canStartTopJumpHoldLoad else {
            cancelTopJumpHoldLoad()
            return
        }
        guard topJumpHoldLoadTask == nil else { return }
        let delay = Self.topJumpHoldLoadDelay
        topJumpHoldLoadTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.topJumpHoldLoadTask = nil
            self.fireTopJumpHoldLoadIfReady()
        }
    }

    private func fireTopJumpHoldLoadIfReady() {
        guard isHoldingTopJump, !latch.isUserScrolling, !isTopJumpAnimating,
            pendingTopJumpLoad == nil, !Self.isLoadingOlderHistory(applied),
            isAtTop, canStartTopJumpHoldLoad
        else { return }
        let firstBuilt = applied?.rows.first(where: { $0.id != .olderHistory })?.id
        pendingTopJumpLoad = PendingTopJumpLoad(firstContentRowBefore: firstBuilt)
        olderPull.phase = .requested
        olderRequestHasShown = false
        actions.topJumpLoadFeedback()
        actions.loadOlder()
    }

    private func settleTopJump() {
        UIView.performWithoutAnimation {
            collectionView.contentOffset.y = collectionView.minOffsetY
            collectionView.layoutIfNeeded()
            collectionView.contentOffset.y = collectionView.minOffsetY
            collectionView.layoutIfNeeded()
        }
        noteCollapseAvailability()
        notePreviousMessageAvailability()
        continueTopJumpHoldIfNeeded()
        if layout.geometry.count > 0,
            let cell = collectionView.cellForItem(at: IndexPath(item: 0, section: 0))
        {
            UIAccessibility.post(notification: .layoutChanged, argument: cell)
        }
    }

    private func settleMessageJump(to id: ChatRowID) {
        guard let row = rowsByID[id] else {
            noteCollapseAvailability()
            notePreviousMessageAvailability()
            return
        }
        let anchor = ScrollAnchor.rows([(id, messageAnchorOffset(for: row))])
        UIView.performWithoutAnimation {
            collectionView.layoutIfNeeded()
            restore(anchor)
            collectionView.layoutIfNeeded()
            restore(anchor)
        }
        noteCollapseAvailability()
        notePreviousMessageAvailability()
        if let index = layout.index(of: id),
            let cell = collectionView.cellForItem(at: IndexPath(item: index, section: 0))
        {
            UIAccessibility.post(notification: .layoutChanged, argument: cell)
        }
    }

    /// Jump to Latest: animates from nearby, and first lands one screen
    /// above the end from far away, so no blank screen of unmeasured rows
    /// scrolls past.
    func jumpToLatest() {
        clearPendingForegroundRestore()
        cancelProgrammaticJump()
        disclosureAnchor = nil
        latch.reset()
        noteFollowing()
        // Held from the start, so a layout on the way cannot pin to the end
        // before the animation begins.
        isJumpAnimating = true
        collectionView.layoutIfNeeded()
        let end = collectionView.maxOffsetY
        if end - collectionView.contentOffset.y > 2 * collectionView.bounds.height {
            collectionView.contentOffset.y = max(collectionView.minOffsetY, end - collectionView.bounds.height)
            collectionView.layoutIfNeeded()
        }
        // An animation to where the list already is never starts, so it
        // never ends either, and the flag would stop every later pin.
        if UIAccessibility.isReduceMotionEnabled
            || abs(collectionView.maxOffsetY - collectionView.contentOffset.y) <= 0.25
        {
            isJumpAnimating = false
            pinToEnd()
            notePreviousMessageAvailability()
            return
        }
        collectionView.setContentOffset(CGPoint(x: 0, y: collectionView.maxOffsetY), animated: true)
    }

    private func captureAnchor() -> ScrollAnchor {
        if isTopJumpAnimating {
            let topRows = (0..<min(2, layout.geometry.count)).compactMap { index -> (ChatRowID, CGFloat)? in
                guard let id = layout.id(at: index) else { return nil }
                return (id, layout.geometry.minY(at: index))
            }
            if topRows.contains(where: { $0.0 != .olderHistory }) {
                return .rows(topRows)
            }
        }
        if let id = activeMessageJumpTarget, let row = rowsByID[id], layout.index(of: id) != nil {
            return .rows([(id, messageAnchorOffset(for: row))])
        }
        if let id = disclosureAnchor, layout.index(of: id) != nil {
            return .rows([(id, rowTop(id))])
        }
        if latch.isFollowing { return .end }
        let visibleTop = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        var rows = layout.geometry.orderedAnchorCandidates(
            visibleTop: visibleTop,
            visibleBottom: visibleBottom,
            skipping: .olderHistory
        ) { layout.id(at: $0) }
        // When the gap divider is on screen alongside the row immediately above
        // it, pin that boundary row first so forward history paging cannot
        // push the gap off-screen by forming headers or groups above it.
        let gapRow = ChatRowID.entry(ChatEntryID("history-gap"))
        if rows.contains(where: { $0.0 == gapRow }),
            let gapIndex = layout.index(of: gapRow),
            gapIndex > 0,
            let aboveGap = layout.id(at: gapIndex - 1),
            aboveGap != .olderHistory,
            let aboveIndex = rows.firstIndex(where: { $0.0 == aboveGap }),
            aboveIndex > 0
        {
            let pinned = rows.remove(at: aboveIndex)
            rows.insert(pinned, at: 0)
        }
        return rows.contains(where: { $0.0 != .olderHistory }) ? .rows(rows) : .end
    }

    /// The reader's first row that `snapshot` still shows, for the layout to
    /// hold while the rows change. `restore` settles the rest afterwards: a
    /// row a fold took away, and the Load Earlier row when it holds still.
    /// Resolves `id` if still shown, or the current fold/entry row holding
    /// the same underlying content when a group or turn header merges or settles.
    func resolvedAnchorRow(for id: ChatRowID) -> ChatRowID? {
        if rowsByID[id] != nil { return id }
        if let owner = owners[id], rowsByID[owner] != nil { return owner }
        switch id {
        case .group(let entryID), .liveGroup(let entryID), .turn(let entryID):
            let entryRow = ChatRowID.entry(entryID)
            if rowsByID[entryRow] != nil { return entryRow }
            if let owner = owners[entryRow], rowsByID[owner] != nil { return owner }
            return nil
        default:
            return nil
        }
    }

    private func updateAnchor(
        _ anchor: ScrollAnchor, in nextIDs: [ChatRowID], indexByID: [ChatRowID: Int]
    ) -> (id: ChatRowID, distance: CGFloat)? {
        switch anchor {
        case .end:
            guard !isJumpAnimating, let last = nextIDs.last else { return nil }
            return (last, -CGFloat(1 << 30))
        case .rows(let rows):
            for (id, offset) in rows where id != .olderHistory {
                if let resolved = resolvedAnchorRow(for: id), indexByID[resolved] != nil {
                    return (resolved, offset + collectionView.adjustedContentInset.top)
                }
            }
            return nil
        }
    }

    private func restore(_ anchor: ScrollAnchor) {
        switch anchor {
        case .end:
            pinToEnd()
        case .rows(var rows):
            // Earlier history loads in under the Load Earlier row, which
            // stays first: holding it still would put the reader at the top
            // of what loaded, which asks for the next page at once. With
            // nothing loaded under it, it holds still, so a row that grew
            // (a failure and its Retry) stays in view.
            if rows.first?.0 == .olderHistory {
                let rowIndex = layout.index(of: .olderHistory)
                let nextIndex = rows.count > 1 ? layout.index(of: rows[1].0) : nil
                if rowIndex == nil || nextIndex == nil || nextIndex != rowIndex.map({ $0 + 1 }) {
                    rows.removeFirst()
                }
            }
            // Resolve morphed group/turn headers (or a pinned gap-boundary row)
            // in priority order ahead of lower-priority rows, matching
            // `updateAnchor`. Folded-away child rows remain a secondary
            // fallback when a surviving sibling row is still on screen.
            let gapRow = ChatRowID.entry(ChatEntryID("history-gap"))
            let hasGapRow = rows.contains(where: { $0.0 == gapRow })
            var primary: [(ChatRowID, CGFloat)] = []
            var foldedFallback: [(ChatRowID, CGFloat)] = []
            for (position, (id, offset)) in rows.enumerated() {
                primary.append((id, offset))
                guard let successor = resolvedAnchorRow(for: id), successor != id else { continue }
                let isFoldedChild = owners[id] != nil
                let preserved = isFoldedChild ? max(offset, 0) : offset
                if !isFoldedChild || (hasGapRow && position == 0) {
                    primary.append((successor, preserved))
                } else {
                    foldedFallback.append((successor, preserved))
                }
            }
            for (id, offset) in primary + foldedFallback {
                guard let index = layout.index(of: id) else { continue }
                let visibleTop = layout.geometry.minY(at: index) - offset
                let target = visibleTop - collectionView.adjustedContentInset.top
                collectionView.contentOffset.y = min(
                    max(target, collectionView.minOffsetY), collectionView.maxOffsetY)
                return
            }
            pinToEnd()
        }
    }

    private func pinToEnd() {
        let end = collectionView.maxOffsetY
        if abs(collectionView.contentOffset.y - end) > 0.25 {
            collectionView.contentOffset.y = end
        }
    }

    /// Places `contentOffset.y` at the layout's estimated bottom before UIKit
    /// materializes cells at `minOffsetY`, avoiding a double-end cell
    /// measurement pass on cold open and `Terminal -> Show Chat` mounts.
    private func prepositionToEstimatedEndIfNeeded() {
        let count = shownIDs.count
        if needsInitialEndPreposition, latch.isFollowing, !isJumpAnimating,
            collectionView.bounds.width > 0, collectionView.bounds.height > 0, count > 0,
            bottomEdge != nil, collectionView.window != nil, chromeObstruction == nil
        {
            updateBottomObstruction()
        }
        if needsInitialEndPreposition, latch.isFollowing, !isJumpAnimating,
            collectionView.bounds.width > 0, collectionView.bounds.height > 0, count > 0
        {
            layout.prepare()
        }
        let decision = ChatInitialEndPrepositionPlan.decide(
            needsPreposition: needsInitialEndPreposition,
            isFollowing: latch.isFollowing,
            isJumpAnimating: isJumpAnimating,
            bounds: collectionView.bounds.size,
            itemCount: count,
            estimatedContentHeight: layout.collectionViewContentSize.height,
            minOffsetY: collectionView.minOffsetY,
            baseBottomInset: Self.contentInsets.bottom,
            bottomObstruction: bottomObstruction,
            collapseControlReserve: collapseControlReserve,
            jumpControlClearance: jumpControlClearance,
            currentJumpControlReserve: jumpControlReserve)
        switch decision {
        case .cancel:
            needsInitialEndPreposition = false
            return
        case .deferUntilSized:
            return
        case .apply(let nextJumpReserve, let bottomInset, _):
            needsInitialEndPreposition = false
            let wasUpdating = isUpdatingRows
            let hadScrolled = scrolledWhileUpdatingRows
            isUpdatingRows = true
            defer {
                isUpdatingRows = wasUpdating
                scrolledWhileUpdatingRows = hadScrolled
            }
            if let nextJumpReserve {
                jumpControlReserve = nextJumpReserve
                collectionView.contentInset.bottom = bottomInset
                collectionView.verticalScrollIndicatorInsets.bottom = bottomObstruction
                layout.prepare()
            }
            let size = layout.collectionViewContentSize
            if collectionView.contentSize != size {
                collectionView.contentSize = size
            }
            let end = max(
                collectionView.minOffsetY,
                size.height + collectionView.adjustedContentInset.bottom - collectionView.bounds.height)
            if abs(collectionView.contentOffset.y - end) > 0.25 {
                collectionView.contentOffset.y = end
            }
        }
    }

    /// Expands or folds a row, keeping its top edge where it is.
    func toggle(_ id: ChatRowID) {
        guard rowsByID[id]?.isExpandable == true else { return }
        if id.isHeader {
            toggleFold(id)
            return
        }
        disclose(id, expanding: !expanded.contains(id)) {
            if expanded.remove(id) == nil {
                expanded.insert(id)
            }
        }
    }

    /// Opens or closes one changed file's diff in a tool row, keeping the
    /// row's top edge where it is.
    func toggleFile(_ id: ChatRowID, path: String) {
        guard case .tool(let tool)? = rowsByID[id]?.content,
            tool.fileChanges?.files.contains(where: { $0.path == path }) == true
        else { return }
        disclose(id, expanding: expandedFiles[id]?.contains(path) != true) {
            var files = expandedFiles[id] ?? []
            if files.remove(path) == nil {
                files.insert(path)
            }
            expandedFiles[id] = files.isEmpty ? nil : files
        }
    }

    /// Whether a changed file's diff is open, for tests.
    func isFileExpanded(_ id: ChatRowID, path: String) -> Bool {
        expandedFiles[id]?.contains(path) == true
    }

    /// Applies a change to what a row shows open, reads what it now needs,
    /// and lays the row out again in place.
    private func disclose(_ id: ChatRowID, expanding: Bool, _ change: () -> Void) {
        guard cellRegistration != nil, let index = shownIndexByID[id] else { return }
        let anchor = beginDisclosure(id)
        change()
        lastDisclosure += 1
        disclosures[id] = lastDisclosure
        if wantsOutput(id, retrying: true) { requestOutput(id) }
        UIView.performWithoutAnimation {
            collectionView.reconfigureItems(at: [IndexPath(item: index, section: 0)])
            collectionView.layoutIfNeeded()
            restore(anchor)
        }
        finishDisclosure(expanding: expanding)
    }

    /// Whether a turn or group header is open, for tests.
    func isOpen(_ id: ChatRowID) -> Bool {
        openHeaders.contains(id)
    }

    /// Opens or closes a turn or group header. The rows it holds come and
    /// go below it, unanimated, and its top edge stays where it is even
    /// while the list follows: the reader asked to see what is under it.
    private func toggleFold(_ id: ChatRowID) {
        guard cellRegistration != nil else { return }
        let anchor = beginDisclosure(id)
        let expanding = !openHeaders.contains(id)
        if openHeaders.remove(id) == nil {
            openHeaders.insert(id)
        }
        let previousShownIDs = shownIDs
        let previousIndexByID = shownIndexByID
        let projected = projectAllRows()
        UIView.performWithoutAnimation {
            commitIncrementalUpdate(from: previousShownIDs, to: projected, reconfigure: projected.changed)
            collectionView.layoutIfNeeded()
            restore(anchor)
        }
        finishDisclosure(expanding: expanding)
        // Rows expanded before their turn folded read output that arrived
        // while they were away.
        for revealed in projected.shownIDs where previousIndexByID[revealed] == nil && wantsOutput(revealed, retrying: false) {
            requestOutput(revealed)
        }
        // VoiceOver stays on the header rather than a cell that left.
        if let index = layout.index(of: id),
            let cell = collectionView.cellForItem(at: IndexPath(item: index, section: 0))
        {
            UIAccessibility.post(notification: .layoutChanged, argument: cell)
        }
    }

    private func beginDisclosure(_ id: ChatRowID) -> ScrollAnchor {
        clearPendingForegroundRestore()
        flushHeldStateForCommand()
        let anchor = ScrollAnchor.rows([(id, rowTop(id))])
        disclosureAnchor = id
        activeMessageJumpTarget = nil
        isTopJumpAnimating = false
        layout.holdTopPadding()
        // Stop before UIKit measures anything. Otherwise the collection's
        // layout pass can pin to the old end before the anchor is restored.
        isJumpAnimating = false
        latch.disclosureSettled(isAtEnd: false)
        collectionView.setContentOffset(collectionView.contentOffset, animated: false)
        noteFollowing()
        return anchor
    }

    private func finishDisclosure(expanding: Bool) {
        // Even a short loading row can grow after output arrives. Expanding
        // keeps its top fixed; collapsing may naturally return to latest.
        if !expanding, isAtEnd {
            disclosureAnchor = nil
            latch.disclosureSettled(isAtEnd: true)
        }
        noteFollowing()
        noteCollapseAvailability()
        notePreviousMessageAvailability()
        if expanding {
            wantsEndClearOfCollapseControl = true
            collectionView.setNeedsLayout()
        }
    }

    private func retryOutput(_ id: ChatRowID) {
        if wantsOutput(id, retrying: true) { requestOutput(id) }
    }

    /// Shows a changed file's whole diff, as far as the row holds it.
    private func showFile(_ id: ChatRowID, path: String) {
        guard case .tool(let tool)? = rowsByID[id]?.content, let changes = tool.fileChanges,
            let file = changes.files.first(where: { $0.path == path })
        else { return }
        ChatFileDiffPresenter.present(file, path: changes.displayPath(of: file), from: collectionView)
    }

    /// Whether a tool row should read its output again: what is open needs
    /// more than the row holds (output text cut short or never read, or a
    /// diff's lines), and no read has answered. Only a tap tries a failed
    /// read again.
    private func wantsOutput(_ id: ChatRowID, retrying: Bool) -> Bool {
        guard case .tool(let tool)? = rowsByID[id]?.content, tool.output != nil else { return false }
        let isExpanded = expanded.contains(id)
        let openFiles = expandedFiles[id] ?? []
        let wantsText = isExpanded && tool.previewIsIncomplete
        let wantsDiff = tool.fileChanges?.files.contains { file in
            !file.isComplete && (tool.showsDiffAsOutput ? isExpanded : openFiles.contains(file.path))
        } ?? false
        guard wantsText || wantsDiff else { return false }
        switch tool.outputRead {
        case nil: return true
        case .failed?: return retrying
        case .loading?, .read?, .unavailable?: return false
        }
    }

    private func requestOutput(_ id: ChatRowID) {
        guard case .entry(let entryID) = id else { return }
        actions.loadOutput(entryID)
    }

    /// A row's top edge relative to the visible top.
    private func rowTop(_ id: ChatRowID) -> CGFloat {
        guard let index = layout.index(of: id) else { return 0 }
        let visibleTop = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        return layout.geometry.minY(at: index) - visibleTop
    }

    private func reportFirstLayoutIfReady() {
        guard !hasReportedFirstLayout, applied?.isReady == true,
            collectionView.bounds.width > 0, collectionView.bounds.height > 0
        else { return }
        hasReportedFirstLayout = true
        // Applies run inside SwiftUI updates, which must not change state.
        Task { @MainActor [weak self] in
            self?.actions.firstPositionedLayout()
        }
    }

    private var isAtEnd: Bool {
        ChatFollowLatch.isAtEnd(offset: collectionView.contentOffset.y, maxOffset: collectionView.maxOffsetY)
    }

    /// A drag or its bounce holding the list past its end. UIKit moves the
    /// offset itself then, and any change to it throws the rows out, so the
    /// timeline holds its rows and their heights until the list is back
    /// within its bounds.
    private var isHeldPastEnd: Bool {
        latch.isUserScrolling && collectionView.contentOffset.y > collectionView.maxOffsetY + 0.5
    }

    /// A drag or its bounce holding the list past its start: a pull for
    /// earlier history, and the bounce after it. Rows wait as they do past
    /// the end. No row is above the reader's there, so no height waits.
    private var isHeldPastStart: Bool {
        latch.isUserScrolling && collectionView.contentOffset.y < collectionView.minOffsetY - 0.5
    }

    /// True while a user drag or momentum deceleration is in progress within
    /// bounds (unless holding `↑` to load earlier history).
    private var isHoldingUpdatesForUserScroll: Bool {
        ChatFollowLatch.shouldHoldUpdate(
            isHeldPastEnd: false,
            isHeldPastStart: false,
            sameGeneration: true,
            isHoldingTopJump: isHoldingTopJump,
            isUserScrolling: latch.isUserScrolling,
            isTracking: collectionView.isTracking,
            isDecelerating: collectionView.isDecelerating)
    }

    /// Reconciles `latch.isUserScrolling` if UIKit cancelled a momentum or
    /// rubber-band scroll (e.g. during an app switch or view transition)
    /// without firing `scrollViewDidEndDecelerating`, so `heldState` never
    /// stays frozen indefinitely.
    private func reconcileStaleUserScrollSessionIfNeeded() {
        guard latch.isUserScrolling,
            !collectionView.isTracking,
            !collectionView.isDragging,
            !collectionView.isDecelerating
        else { return }
        if isPulling {
            guard userScrollObservedGesture else { return }
            isPulling = false
            isPullArmed = false
        }
        if isScrollToTopAnimating {
            guard collectionView.window == nil else { return }
            isScrollToTopAnimating = false
        }
        userScrollObservedGesture = false
        latch.userScrollEnded(isAtEnd: disclosureAnchor == nil && isAtEnd)
        noteFollowing()
    }

    /// Catches up on what the list held while it was past its start or end,
    /// or while the user was actively dragging or coasting.
    private func releaseHoldIfBack() {
        guard !isHeldPastEnd, !isHeldPastStart else { return }
        layout.applyHeldHeights()
        guard !isHoldingUpdatesForUserScroll else { return }
        if let state = heldState {
            heldState = nil
            apply(state)
        }
    }

    private func flushHeldStateForCommand() {
        guard !isHeldPastEnd, !isHeldPastStart else { return }
        layout.applyHeldHeights()
        guard !collectionView.isTracking, !collectionView.isDecelerating,
            let state = heldState
        else { return }
        heldState = nil
        apply(state)
    }

    /// Reported on the next turn: the change often happens inside a
    /// SwiftUI update, which must not mutate state.
    private func noteFollowing() {
        let following = latch.isFollowing
        if following { layout.releaseTopPadding() }
        guard following != reportedFollowing else { return }
        reportedFollowing = following
        Task { @MainActor [weak self] in
            self?.actions.followingChanged(following)
        }
    }

    private func noteCollapseAvailability() {
        let available = canCollapseTrajectory
        guard available != reportedCanCollapse else { return }
        reportedCanCollapse = available
        reserveCollapseControlRoom()
        Task { @MainActor [weak self] in
            guard let self, reportedCanCollapse == available else { return }
            actions.collapseAvailabilityChanged(available)
        }
    }

    private func notePreviousMessageAvailability() {
        reserveJumpControlRoom()
        noteStickyUserMessage()
        let available = canJumpToPreviousUserMessage
        guard available != reportedCanJumpPrevious else { return }
        reportedCanJumpPrevious = available
        Task { @MainActor [weak self] in
            guard let self, reportedCanJumpPrevious == available else { return }
            actions.previousMessageAvailabilityChanged(available)
        }
    }

    private func currentStickyUserRowIndex() -> Int? {
        guard applied?.isReady == true,
              !userMessageIndices.isEmpty,
              collectionView.bounds.height > 0,
              collectionView.contentSize.height > 0
        else { return nil }
        let clampedOffsetY = min(max(collectionView.contentOffset.y, collectionView.minOffsetY), collectionView.maxOffsetY)
        let referenceInset = stickyTopReferenceY ?? collectionView.adjustedContentInset.top
        let visibleTop = clampedOffsetY + referenceInset
        let clearance = stickyTopReferenceY == nil
            ? ChatStickyUserMessageResolver.defaultNextMessageClearance
            : ChatStickyUserMessageResolver.nestledNextMessageClearance
        let traits = collectionView.traitCollection
        let density = traits[ChatDensityTrait.self]
        let percent = traits[ChatPercentTrait.self]
        return ChatStickyUserMessageResolver.activeUserRowIndex(
            userRowIndices: userMessageIndices,
            geometry: layout.geometry,
            visibleTop: visibleTop,
            topSpacing: { index in
                guard shownRows.indices.contains(index) else { return 0 }
                return shownRows[index].topSpacing(in: density, percent: percent)
            },
            nextMessageClearance: clearance)
    }

    private func noteStickyUserMessage() {
        guard !isAppInactive, !isUpdatingRows else { return }
        let rowIndex = currentStickyUserRowIndex()
        let nextID = rowIndex.flatMap { shownIDs.indices.contains($0) ? shownIDs[$0] : nil }
        let nextRevision = rowIndex.flatMap { shownRows.indices.contains($0) ? shownRows[$0].revision : nil }
        if nextID == reportedStickyRowID, nextRevision == reportedStickyUserMessageRevision {
            return
        }
        reportedStickyRowID = nextID
        reportedStickyUserMessageRevision = nextRevision
        let next = rowIndex.flatMap { shownRows.indices.contains($0) ? ChatStickyUserMessage(row: shownRows[$0]) : nil }
        guard next != reportedStickyUserMessage else { return }
        reportedStickyUserMessage = next
        Task { @MainActor [weak self] in
            guard let self, self.reportedStickyUserMessage == next else { return }
            self.actions.stickyUserMessageChanged(next)
        }
    }

    // MARK: Scrolling

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        clearPendingForegroundRestore()
        cancelTopJumpHoldLoad()
        disclosureAnchor = nil
        isJumpAnimating = false
        isTopJumpAnimating = false
        activeMessageJumpTarget = nil
        isPulling = true
        userScrollObservedGesture = scrollView.isTracking || scrollView.isDragging
        isPullArmed = false
        isScrollToTopAnimating = false
        if olderPull.phase != .requested {
            olderPull.phase = .idle
        }
        latch.userScrollBegan()
        lastScrollOffsetY = scrollView.contentOffset.y
        noteFollowing()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if isUpdatingRows {
            scrolledWhileUpdatingRows = true
            return
        }
        let span = PerfTrace.begin("chat.scroll.did-scroll")
        defer { PerfTrace.end(span) }
        let currentY = scrollView.contentOffset.y
        let isMovingUp = lastScrollOffsetY.map { currentY < $0 - 0.5 } ?? false
        if isPulling || scrollView.isDecelerating {
            lastScrollOffsetY = currentY
        }
        if !isAppInactive, disclosureAnchor == nil { latch.scrolled(isAtEnd: isAtEnd) }
        noteFollowing()
        releaseHoldIfBack()
        notePull(isMovingUp: isMovingUp)
        requestOlderIfShort()
        noteCollapseAvailability()
        notePreviousMessageAvailability()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        isPulling = false
        userScrollObservedGesture = false
        if isPullArmed {
            isPullArmed = false
            olderPull.phase = .requested
            olderRequestHasShown = false
            actions.loadOlder()
        }
        guard !decelerate else { return }
        lastScrollOffsetY = nil
        latch.userScrollEnded(isAtEnd: disclosureAnchor == nil && isAtEnd)
        noteFollowing()
        releaseHoldIfBack()
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        userScrollObservedGesture = false
        lastScrollOffsetY = nil
        // A finger that catches the momentum or the bounce stops it here,
        // past the end as often as not; the list rests where it was caught,
        // and following there would pin it to the end under the finger.
        latch.userScrollEnded(isAtEnd: disclosureAnchor == nil && isAtEnd && !scrollView.isTracking)
        noteFollowing()
        releaseHoldIfBack()
    }

    func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        clearPendingForegroundRestore()
        cancelTopJumpHoldLoad()
        disclosureAnchor = nil
        isJumpAnimating = false
        isTopJumpAnimating = false
        activeMessageJumpTarget = nil
        isScrollToTopAnimating = true
        latch.userScrollBegan()
        noteFollowing()
        return true
    }

    func scrollViewDidScrollToTop(_ scrollView: UIScrollView) {
        isScrollToTopAnimating = false
        latch.userScrollEnded(isAtEnd: disclosureAnchor == nil && isAtEnd)
        noteFollowing()
        releaseHoldIfBack()
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        if isTopJumpAnimating {
            isTopJumpAnimating = false
            settleTopJump()
            return
        }
        if let target = activeMessageJumpTarget {
            activeMessageJumpTarget = nil
            settleMessageJump(to: target)
            return
        }
        guard isJumpAnimating else { return }
        isJumpAnimating = false
        pinToEnd()
        latch.scrolled(isAtEnd: isAtEnd)
        noteFollowing()
        notePreviousMessageAvailability()
    }

    /// Preemptively loads earlier history while scrolling upward within ~1.5
    /// viewport heights of the top edge (or immediately on overscroll), so
    /// scrolling back through long chats stays seamless without hitting a wall.
    private func notePull(isMovingUp: Bool) {
        guard case .olderHistory(.available)? = rowsByID[.olderHistory]?.content else { return }
        guard olderPull.phase != .requested, actions.canLoadOlder() else { return }
        guard !latch.isFollowing, isPulling || collectionView.isDecelerating else { return }
        let distanceFromTop = collectionView.contentOffset.y - collectionView.minOffsetY
        let isOverscrolled = distanceFromTop < -0.5
        let prefetchThreshold = max(600, layout.geometry.visibleHeight * 1.5)
        let isNearTopWhileScrollingUp = isMovingUp && distanceFromTop <= prefetchThreshold
        guard isOverscrolled || isNearTopWhileScrollingUp else { return }
        isPullArmed = false
        olderPull.phase = .requested
        olderRequestHasShown = false
        actions.loadOlder()
    }

    /// Rows that do not fill the screen leave it partly empty, so earlier
    /// history loads by itself, without a pull.
    private func requestOlderIfShort() {
        guard case .olderHistory(.available)? = rowsByID[.olderHistory]?.content else {
            requestedOlderAtRowCount = nil
            return
        }
        // Built rows, so opening or closing a fold does not ask again.
        let count = allRows.count
        guard requestedOlderAtRowCount != count, layout.geometry.contentHeight < layout.geometry.visibleHeight
        else { return }
        requestedOlderAtRowCount = count
        // An apply's offset restore scrolls too, inside a SwiftUI update.
        Task { @MainActor [weak self] in
            self?.actions.loadOlderAutomatically()
        }
    }

    // MARK: Data Source & Cells

    func numberOfSections(in collectionView: UICollectionView) -> Int {
        1
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        shownIDs.count
    }

    func collectionView(
        _ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath
    ) -> UICollectionViewCell {
        guard let cellRegistration, let markdownCellRegistration, shownIDs.indices.contains(indexPath.item) else {
            return UICollectionViewCell()
        }
        let id = shownIDs[indexPath.item]
        return collectionView.dequeueConfiguredReusableCell(
            using: rowsByID[id]?.drawsNativeMarkdown == true ? markdownCellRegistration : cellRegistration,
            for: indexPath, item: id)
    }

    /// UIKit keeps the cell of a row the list dropped, hidden, for reuse,
    /// with the row still in it, and the automation tree UI tests read
    /// still lists it: a refused Send's "Sending…" stayed there under
    /// Waiting for Conversation until the next Send (live). Such a cell lets
    /// its row go. One that only scrolled away keeps it, since UIKit may
    /// show it again without configuring it.
    func collectionView(
        _ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath
    ) {
        guard let cell = cell as? ChatHostingCell, let id = cell.rowID, shownIndexByID[id] == nil else {
            return
        }
        cell.rowID = nil
        cell.contentConfiguration = nil
    }

    // MARK: Menus

    func collectionView(
        _ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath],
        point: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard indexPaths.count == 1, let indexPath = indexPaths.first,
            shownIDs.indices.contains(indexPath.item),
            let row = rowsByID[shownIDs[indexPath.item]], let text = row.copyText
        else { return nil }
        let path = row.imagePath
        let loader = actions.loadImage
        let thumbnail = path.flatMap { actions.thumbnails?.image(of: $0) }
        let preview: UIContextMenuContentPreviewProvider? = path.map { path in
            { ChatImagePreviewController(path: path, placeholder: thumbnail, loadImage: loader) }
        }
        let named = path == nil ? row.messageImages : []
        return UIContextMenuConfiguration(identifier: path as NSString?, previewProvider: preview) { [weak self] _ in
            var items: [UIMenuElement] = []
            if let path {
                items.append(UIAction(title: String(localized: "Preview Image"), image: UIImage(systemName: "photo")) { [weak self] _ in
                    self?.previewImage(path, thumbnail: thumbnail)
                })
            }
            // The images and videos a message names, by display title or file name when it names several.
            let previews = named.map { item in
                let isVideo = item.mediaKind == .video
                let singleTitle =
                    isVideo ? String(localized: "Preview Video") : String(localized: "Preview Image")
                return UIAction(
                    title: named.count == 1
                        ? singleTitle
                        : (item.title ?? RemoteHostPath.lastComponent(of: item.path)),
                    image: UIImage(systemName: isVideo ? "film" : "photo")
                ) { [weak self] _ in
                    self?.previewImage(
                        item.path, title: item.title,
                        thumbnail: isVideo ? nil : self?.actions.thumbnails?.image(of: item.path))
                }
            }
            if previews.count == 1 {
                items += previews
            } else if !previews.isEmpty {
                let allVideos = named.allSatisfy { $0.mediaKind == .video }
                let allImages = named.allSatisfy { $0.mediaKind == .image }
                let menuTitle =
                    allVideos
                    ? String(localized: "Preview Video")
                    : allImages
                    ? String(localized: "Preview Image")
                    : String(localized: "Preview Media")
                let menuSymbol = allVideos ? "film" : "photo"
                items.append(UIMenu(title: menuTitle, image: UIImage(systemName: menuSymbol), children: previews))
            }
            items += [
                UIAction(title: String(localized: "Copy"), image: UIImage(systemName: "doc.on.doc")) { _ in
                    UIPasteboard.general.string = text
                },
                UIAction(title: String(localized: "Select Text"), image: UIImage(systemName: "selection.pin.in.out")) { _ in
                    self?.selectText(text)
                },
            ]
            return UIMenu(children: items)
        }
    }

    func collectionView(
        _ collectionView: UICollectionView,
        willPerformPreviewActionForMenuWith configuration: UIContextMenuConfiguration,
        animator: any UIContextMenuInteractionCommitAnimating
    ) {
        guard let preview = animator.previewViewController as? ChatImagePreviewController else { return }
        animator.addCompletion { [weak self] in
            guard let self else { return }
            preview.present(from: self)
        }
    }

    private func selectText(_ text: String) {
        TerminalTextSelectionPresenter.present(
            text: text, font: .preferredFont(forTextStyle: .body, compatibleWith: collectionView.traitCollection),
            adjustsFontForContentSizeCategory: true,
            accessibilityIdentifier: "chat.text-selection", from: collectionView)
    }
}

/// Pins its content to the end on every layout while the timeline follows,
/// which covers appends, rows growing, inset and keyboard changes and
/// rotation in one place.
final class ChatCollectionView: UICollectionView {
    var prepareInitialPinIfNeeded: () -> Void = {}
    var shouldPin: () -> Bool = { false }
    var onWindowChange: ((Bool) -> Void)?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        onWindowChange?(window != nil)
    }

    /// Maximum synchronous pin-to-end adjustments allowed within one runloop
    /// turn so oscillating cell measurements or inset updates can never trap
    /// Core Animation's layout commit in a watchdog loop.
    static let maxPinPassesPerTurn = 4
    private var pinPassCountInTurn = 0
    private var pinResetScheduled = false

    var minOffsetY: CGFloat { -adjustedContentInset.top }

    var maxOffsetY: CGFloat {
        max(minOffsetY, contentSize.height + adjustedContentInset.bottom - bounds.height)
    }

    override func layoutSubviews() {
        prepareInitialPinIfNeeded()
        super.layoutSubviews()
        guard shouldPin() else { return }
        let end = maxOffsetY
        guard abs(contentOffset.y - end) > 0.25 else { return }
        guard pinPassCountInTurn < Self.maxPinPassesPerTurn else { return }
        pinPassCountInTurn += 1
        if !pinResetScheduled {
            pinResetScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pinPassCountInTurn = 0
                self.pinResetScheduled = false
                if self.shouldPin() {
                    let settledEnd = self.maxOffsetY
                    if abs(self.contentOffset.y - settledEnd) > 0.25 {
                        self.contentOffset.y = settledEnd
                    }
                }
            }
        }
        contentOffset.y = end
    }
}

/// Measures its hosted row at the width the layout gives it.
final class ChatHostingCell: UICollectionViewCell {
    /// The row the cell was last configured with.
    var rowID: ChatRowID?
    var rowRevision: Int?

    /// Told how long the self-sizing of each row took, in milliseconds, for tests.
    @MainActor static var measureObserver: ((ChatRowID, Double) -> Void)?
    /// Told how long configuring each row's cell took, in milliseconds, for tests.
    @MainActor static var configureObserver: ((ChatRowID, Double) -> Void)?

    /// A hosted row pads itself by the safe area it overlaps, which for a
    /// row scrolling under the status bar or home indicator changes with
    /// every position, and so would its measured height. Rows only keep the
    /// sides, which are the same for all of them.
    override var safeAreaInsets: UIEdgeInsets {
        let insets = super.safeAreaInsets
        return UIEdgeInsets(top: 0, left: insets.left, bottom: 0, right: insets.right)
    }

    override func preferredLayoutAttributesFitting(
        _ layoutAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes {
        guard let fitted = layoutAttributes.copy() as? UICollectionViewLayoutAttributes else {
            return layoutAttributes
        }
        let span = PerfTrace.begin("chat.cell.measure")
        let began = Self.measureObserver == nil ? nil : ContinuousClock.now
        defer {
            PerfTrace.end(span)
            if let began, let observer = Self.measureObserver, let rowID {
                observer(rowID, began.millisecondsUntilNow)
            }
        }
        let size = contentView.systemLayoutSizeFitting(
            CGSize(width: layoutAttributes.size.width, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel)
        let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : 2
        fitted.size.height = (size.height * scale).rounded(.up) / scale
        return fitted
    }
}

// MARK: - Gaps beside tool rows

extension ChatTimelineController: UIGestureRecognizerDelegate {
    /// In compact a row that opens is drawn at its content, so its tap area is
    /// the blank gap beside it: a touch in the gap above a row goes to it, and
    /// where the row above opens too, the gap splits at its midpoint, the upper
    /// half to the row above. The gap below a row that opens before a row that
    /// does not is that row's. Nil away from every gap, and in comfortable, whose
    /// rows draw their own 44 pt targets. Only blank space is routed: a touch
    /// on a row's content goes to its own controls.
    func gapTapTarget(at point: CGPoint) -> ChatRowID? {
        let traits = collectionView.traitCollection
        let density = traits[ChatDensityTrait.self]
        guard density == .compact else { return nil }
        let percent = traits[ChatPercentTrait.self]
        let probe = CGRect(x: point.x, y: point.y, width: 1, height: 1)
        guard let attributes = layout.layoutAttributesForElements(in: probe),
            let cell = attributes.first(where: { $0.frame.contains(point) }),
            let id = layout.id(at: cell.indexPath.item), let row = rowsByID[id]
        else { return nil }
        let gap = row.topSpacing(in: density, percent: percent)
        guard gap > 0, point.y < cell.frame.minY + gap else { return nil }
        let opensBelow = row.content.toolRowKind == .actionable
        var above: ChatRowID?
        if cell.indexPath.item > 0, let previousID = layout.id(at: cell.indexPath.item - 1),
            rowsByID[previousID]?.content.toolRowKind == .actionable
        {
            above = previousID
        }
        switch (above, opensBelow) {
        case (let above?, true): return point.y < cell.frame.minY + gap / 2 ? above : id
        case (let above?, false): return above
        case (nil, true): return id
        case (nil, false): return nil
        }
    }

    /// The row a touch pressed in a gap, kept until it lifts: the timeline may
    /// insert, reconfigure or fold under the finger, and the tap opens only the
    /// row it began on. True when the press began in a gap.
    @discardableResult
    func beginGapTap(at point: CGPoint) -> Bool {
        pressedGapTarget = gapTapTarget(at: point)
        return pressedGapTarget != nil
    }

    /// Opens the pressed row when the gap under the lift still belongs to it,
    /// and returns it; nothing opens otherwise.
    @discardableResult
    func endGapTap(at point: CGPoint) -> ChatRowID? {
        defer { pressedGapTarget = nil }
        guard let pressed = pressedGapTarget, gapTapTarget(at: point) == pressed else { return nil }
        toggle(pressed)
        return pressed
    }

    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard recognizer === gapTap else { return false }
        return beginGapTap(at: touch.location(in: collectionView))
    }

    func gestureRecognizer(
        _ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool {
        true
    }

    @objc func tapGap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        endGapTap(at: recognizer.location(in: collectionView))
    }
}

private extension ContinuousClock.Instant {
    var millisecondsUntilNow: Double {
        let elapsed = ContinuousClock.now - self
        return Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1000
    }
}
