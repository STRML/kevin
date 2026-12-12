import CoreText
import GhosttyTerminal
import QuartzCore
import UIKit

private final class WeakHistoryScrollRef: @unchecked Sendable {
    weak var value: TerminalHistoryScrollView?
    init(_ value: TerminalHistoryScrollView) { self.value = value }
}

final class NativeTerminalScrollView: UIScrollView {
    var shouldBeginPan: ((UIPanGestureRecognizer) -> Bool)?

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === panGestureRecognizer {
            guard shouldBeginPan?(panGestureRecognizer) ?? true else { return false }
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }
}

/// Native `UIScrollView`-backed 120 Hz terminal history overlay over ``TerminalRowStore``.
///
/// The overlay stays completely hidden (with zero retained tile bitmaps) while resting at the
/// live bottom edge so Ghostty renders directly with cursor, selection, and links. The moment a
/// one-finger vertical drag begins, `scrollView.panGestureRecognizer` (attached directly to
/// `HeelerTerminalView`) drives native UIKit deceleration, rubber-band, and scroll indicators over
/// 16-row CoreText tiles drawn directly from structured `CmuxGrid` spans.
@MainActor
final class TerminalHistoryScrollView: UIView, UIScrollViewDelegate {
    static let rowsPerTile = 16
    private static let remoteScrollCooldown: CFTimeInterval = 0.040
    private static let remoteSyncFollowUpDelay: Duration = .milliseconds(80)
    private static let upwardResponseTimeout: CFTimeInterval = 0.180
    private static let remoteSyncDeadbandRows = 2
    private static let remoteSyncRowsPerTick = 3
    private static let remoteSyncMaxTicks = 10
    private static let remoteSyncMaxUpwardLines = 8
    private static let maxStalledRemoteSyncs = 15
    private static let maxStalledUpwardSyncs = 3

    private(set) var store = TerminalRowStore()
    let scrollView = NativeTerminalScrollView()
    private let tileContainer = UIView()
    private let pinnedTopView = UIImageView()
    private let pinnedBottomView = UIImageView()

    private struct ActiveTile {
        let view: UIImageView
        let virtualStart: Int
        let virtualEnd: Int
        let rowStartOffset: CGFloat
    }

    private var activeTiles: [Int: ActiveTile] = [:]
    private var tilePool: [UIImageView] = []
    /// Monotonic virtual row index corresponding to `store.bodyRows[0]`.
    /// Decrements on top prepend and increments on top trim so interior tiles
    /// stay cached and only shift their `frame.origin.y` instead of re-rasterizing.
    private var tileRowOrigin: Int = 0
    private var renderedPinnedTop: [TerminalStyledRow] = []
    private var renderedPinnedBottom: [TerminalStyledRow] = []

    // Geometry and typography synced from HeelerTerminalView.
    private var gridOrigin: CGPoint = .zero
    private var cellSize = CGSize(width: 8, height: 16)
    private var localGridSize = (columns: 80, rows: 24)
    private var fontSize: Float = TerminalZoomSettings.defaultFontSize
    private var fontFamily: String?
    private var fallbackTheme: TerminalTheme = .default

    private var cachedFonts: FontSet?
    private var cachedPalette: ResolvedPalette?
    private var pendingLiveGrid: CmuxGrid?
    private var lastRenderScale: CGFloat = 0
    private var isAdjustingOffset = false
    private var isUserDragging = false
    private var lastScrollOffsetY: CGFloat = 0
    private var lastDragDirectionDown = false
    private var wantsLiveBottom = false
    private var lastRemoteScrollAt: CFTimeInterval = 0
    private var lastViewingHistory = false
    private var remoteSyncTask: Task<Void, Never>?
    private var consecutiveStalledSyncs = 0
    private var lastSyncedWindowStart: Int?
    private var lastSyncedBodyCount: Int?
    private var lastSyncedRemoteScrollBack: Int?
    private var awaitingUpwardResponse = false
    private var consecutiveStalledUpwardSyncs = 0
    private var reachedRemoteTop = false
    private nonisolated(unsafe) var memoryWarningObserver: (any NSObjectProtocol)?
    private nonisolated(unsafe) var backgroundObserver: (any NSObjectProtocol)?

    /// Called when `.alternate` mode needs older (`true`) or newer (`false`) rows from the Mac.
    var onRequestRemoteScroll: ((_ older: Bool, _ lines: Int) -> Void)?
    /// Called when the user starts a vertical drag on the history scroll view.
    var onDragBegan: (() -> Void)?
    /// Called just before a deferred live grid is flushed into `store` so metrics stay current.
    var onWillFlushPendingGrid: (() -> Void)?
    /// Called right before showing the history overlay so metrics match Ghostty pixel-for-pixel.
    var onWillShowOverlay: (() -> Void)?
    /// Called whenever `isViewingHistory` transitions.
    var onViewingHistoryChanged: ((_ isViewingHistory: Bool) -> Void)?

    /// True when resting at the live bottom edge with nothing below to scroll to.
    var isAtLiveBottomWithNothingBelow: Bool {
        !store.isEmpty
            && !isViewingHistory
            && store.distanceFromLiveBottom == 0
            && store.remoteScrollBackLines == nil
    }

    /// Flushes any deferred live grid before deciding whether a pan gesture at
    /// the bottom edge has scrolled-back remote history below it.
    func isAtLiveBottomWithNothingBelowForPan() -> Bool {
        flushPendingLiveGridIfNeeded()
        return isAtLiveBottomWithNothingBelow
    }

    var panGestureRecognizer: UIPanGestureRecognizer { scrollView.panGestureRecognizer }

    var hasContent: Bool { !store.isEmpty || pendingLiveGrid != nil }

    var isDecelerating: Bool { scrollView.isDecelerating }

    var isDragging: Bool { scrollView.isDragging }

    /// True while the user is scrolled away from the live bottom edge or actively dragging/gliding.
    var isViewingHistory: Bool {
        guard !store.isEmpty else { return false }
        if scrollView.isDragging || scrollView.isDecelerating { return true }
        if store.distanceFromLiveBottom > 0 { return true }
        if wantsLiveBottom && store.remoteScrollBackLines != nil { return true }
        return scrollView.contentOffset.y < maxOffsetY - 1.0
    }

    var activeTileCountForTesting: Int { activeTiles.count }

    /// Maps a point in this view's coordinate space to the visible history rows
    /// and 0-based cell indices, including surrounding body rows so wrapped URLs
    /// and media paths straddling the viewport edge still resolve completely.
    func visibleLinesAndCell(
        at point: CGPoint
    ) -> (lines: [String], row: Int, column: Int, gridColumns: Int)? {
        guard !store.isEmpty, cellSize.width > 0, cellSize.height > 0 else { return nil }
        let gridColumns = max(1, store.columns > 0 ? store.columns : localGridSize.columns)
        let column = Int(floor((point.x - gridOrigin.x) / cellSize.width))
        guard column >= 0, column < gridColumns else { return nil }

        if !store.pinnedTopRows.isEmpty,
           point.y >= gridOrigin.y,
           point.y < pinnedTopHeight
        {
            let row = Int(floor((point.y - gridOrigin.y) / cellSize.height))
            guard row >= 0, row < store.pinnedTopRows.count else { return nil }
            return (store.pinnedTopRows.map(\.plainText), row, column, gridColumns)
        }

        if !store.pinnedBottomRows.isEmpty,
           point.y >= pinnedBottomTop,
           point.y < bounds.height
        {
            let row = Int(floor((point.y - pinnedBottomTop) / cellSize.height))
            guard row >= 0, row < store.pinnedBottomRows.count else { return nil }
            return (store.pinnedBottomRows.map(\.plainText), row, column, gridColumns)
        }

        let body = bodyFrame
        guard body.contains(point), !store.bodyRows.isEmpty else { return nil }
        let contentY = (point.y - body.minY) + scrollView.contentOffset.y
        let bodyRow = Int(floor(contentY / cellSize.height))
        guard bodyRow >= 0, bodyRow < store.bodyRows.count else { return nil }

        let contextMargin = 16
        let sliceStart = max(0, bodyRow - contextMargin)
        let sliceEnd = min(store.bodyRows.count, bodyRow + contextMargin + 1)
        let lines = store.bodyRows[sliceStart ..< sliceEnd].map(\.plainText)
        return (lines, bodyRow - sliceStart, column, gridColumns)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        clipsToBounds = true
        backgroundColor = .clear
        isHidden = true

        scrollView.isUserInteractionEnabled = false
        scrollView.delegate = self
        scrollView.alwaysBounceVertical = true
        scrollView.alwaysBounceHorizontal = false
        scrollView.showsVerticalScrollIndicator = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.decelerationRate = .normal
        scrollView.bounces = true
        scrollView.clipsToBounds = true
        scrollView.backgroundColor = .clear
        addSubview(scrollView)

        tileContainer.isUserInteractionEnabled = false
        tileContainer.backgroundColor = .clear
        scrollView.addSubview(tileContainer)

        for strip in [pinnedTopView, pinnedBottomView] {
            strip.isUserInteractionEnabled = false
            strip.contentMode = .topLeft
            strip.isHidden = true
            addSubview(strip)
        }

        let ref = WeakHistoryScrollRef(self)
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                ref.value?.purgeTiles()
            }
        }
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                ref.value?.didEnterBackground()
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        remoteSyncTask?.cancel()
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
        if let backgroundObserver {
            NotificationCenter.default.removeObserver(backgroundObserver)
        }
    }

    /// Drops stale scroll state when backgrounding so reopening the app never
    /// fights live frames with leftover remote sync or `distanceFromLiveBottom`.
    func didEnterBackground() {
        reset()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        let scale = renderScale
        if abs(scale - lastRenderScale) > 0.01 {
            purgeTiles()
            renderedPinnedTop = []
            renderedPinnedBottom = []
            if !isHidden {
                renderVisibleTiles()
                renderPinnedStripsIfNeeded(force: true)
            }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutScrollGeometry(keepPinnedToBottom: !isViewingHistory)
        if !isHidden {
            renderVisibleTiles()
            renderPinnedStripsIfNeeded(force: false)
        }
    }

    // MARK: - Sync From Terminal View

    func updateMetrics(
        gridOrigin: CGPoint,
        cellSize: CGSize,
        columns: Int,
        rows: Int,
        fontSize: Float,
        fontFamily: String?,
        theme: TerminalTheme
    ) {
        let fontChanged = self.cellSize != cellSize
            || self.fontSize != fontSize
            || self.fontFamily != fontFamily
        let paletteChanged = self.fallbackTheme != theme
        let visualChanged = self.gridOrigin != gridOrigin || fontChanged || paletteChanged
        let gridSizeChanged = self.localGridSize.columns != max(1, columns)
            || self.localGridSize.rows != max(1, rows)
        self.gridOrigin = gridOrigin
        self.cellSize = CGSize(width: max(1, cellSize.width), height: max(1, cellSize.height))
        self.localGridSize = (max(1, columns), max(1, rows))
        self.fontSize = fontSize
        self.fontFamily = fontFamily
        self.fallbackTheme = theme

        if visualChanged || gridSizeChanged {
            if fontChanged {
                cachedFonts = nil
            }
            if paletteChanged {
                cachedPalette = nil
            }
            purgeTiles()
            renderedPinnedTop = []
            renderedPinnedBottom = []
            layoutScrollGeometry(keepPinnedToBottom: !isViewingHistory)
            if !isHidden {
                renderVisibleTiles()
                renderPinnedStripsIfNeeded(force: true)
            }
        }
    }

    /// Fast path for live terminal frames while the history overlay is hidden at
    /// the live bottom edge: avoids 50 Hz `TerminalRowStore.ingest` and
    /// `CATransaction` layout churn on `@MainActor` until the user starts scrolling.
    func ingestLive(_ grid: CmuxGrid) {
        if isHidden, !wantsLiveBottom, !isUserDragging, !scrollView.isDragging, !scrollView.isDecelerating {
            pendingLiveGrid = grid
            return
        }
        pendingLiveGrid = nil
        ingest(grid)
    }

    private func flushPendingLiveGridIfNeeded() {
        guard let grid = pendingLiveGrid else { return }
        pendingLiveGrid = nil
        onWillFlushPendingGrid?()
        ingest(grid)
    }

    func ingest(_ grid: CmuxGrid) {
        pendingLiveGrid = nil
        let previousOffsetY = scrollView.contentOffset.y
        let previousMaxOffsetY = maxOffsetY
        let wasAtPhoneBottom = previousOffsetY >= previousMaxOffsetY - 1.0
        let wasAtBottom = !isViewingHistory
        let preserveHistory = !wasAtBottom
            && !(wantsLiveBottom && wasAtPhoneBottom)
            && !(wasAtPhoneBottom && !isUserDragging && !scrollView.isDragging && !scrollView.isDecelerating)
        let oldTheme = store.theme
        let update = store.ingest(
            grid,
            localColumns: localGridSize.columns,
            localRows: localGridSize.rows,
            preserveHistoryOnUnmatched: preserveHistory)

        if store.theme != oldTheme {
            cachedPalette = nil
        }

        let rowHeight = cellSize.height
        let hadPrepended = update.prependedTopRows > 0
        let hadTrimmed = update.trimmedTopRows > 0

        if update.prependedTopRows > 0 {
            reachedRemoteTop = false
            consecutiveStalledUpwardSyncs = 0
        }
        let remoteMovedUp = update.prependedTopRows > 0
            || (lastSyncedWindowStart.map { store.liveWindowStart < $0 } ?? false)
        let remoteMovedDown = (lastSyncedWindowStart.map { store.liveWindowStart > $0 } ?? false)
            || (lastSyncedRemoteScrollBack != store.remoteScrollBackLines)
        if awaitingUpwardResponse && (remoteMovedUp || update.reset) {
            awaitingUpwardResponse = false
            lastRemoteScrollAt = 0
        } else if !awaitingUpwardResponse && remoteMovedDown {
            lastRemoteScrollAt = 0
        }

        if update.reset || store.theme != oldTheme {
            purgeTiles()
        } else {
            if hadPrepended || hadTrimmed {
                tileRowOrigin += update.trimmedTopRows - update.prependedTopRows
            }
            if let dirty = update.dirtyRowRange {
                invalidateTiles(forBodyRows: dirty)
            }
        }

        if update.pinnedBandsChanged || update.reset || store.theme != oldTheme {
            renderedPinnedTop = []
            renderedPinnedBottom = []
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layoutScrollGeometry(keepPinnedToBottom: false)

        let rowDelta = update.prependedTopRows - update.trimmedTopRows + update.pinnedTopOffsetAdjustment
        let settledAtLiveBottom = !isUserDragging && !scrollView.isDragging && !scrollView.isDecelerating
            && store.distanceFromLiveBottom == 0 && store.remoteScrollBackLines == nil
            && (wasAtBottom || (wasAtPhoneBottom && (wantsLiveBottom || update.appendedBottomRows > 0)))
        if update.reset || settledAtLiveBottom {
            setContentOffsetSilently(CGPoint(x: 0, y: maxOffsetY))
        } else if hadPrepended || hadTrimmed || update.pinnedTopOffsetAdjustment != 0 {
            let deltaY = CGFloat(rowDelta) * rowHeight
            if deltaY != 0 {
                isAdjustingOffset = true
                let floorY: CGFloat = (deltaY < 0 && previousOffsetY >= 0) ? 0 : -scrollView.bounds.height
                let nextY = max(floorY, previousOffsetY + deltaY)
                // Mutate `bounds.origin` directly instead of assigning `contentOffset` so
                // UIKit preserves active deceleration velocity across top-prepends instead
                // of halting flick momentum.
                var shiftedBounds = scrollView.bounds
                shiftedBounds.origin = CGPoint(x: 0, y: nextY)
                scrollView.bounds = shiftedBounds
                lastScrollOffsetY = nextY
                isAdjustingOffset = false
            }
        }
        CATransaction.commit()

        if store.distanceFromLiveBottom == 0 && store.remoteScrollBackLines == nil {
            wantsLiveBottom = false
        }

        updateVisibility()
        if !isHidden {
            renderVisibleTiles()
            renderPinnedStripsIfNeeded(force: update.pinnedBandsChanged || update.reset)
            syncRemoteScrollIfNeeded()
        } else if wantsLiveBottom && (store.distanceFromLiveBottom > 0 || store.remoteScrollBackLines != nil) {
            syncRemoteScrollIfNeeded()
        }
    }

    func scrollToLiveBottom(animated: Bool = false) {
        flushPendingLiveGridIfNeeded()
        guard !store.isEmpty else { return }
        if !scrollView.isDragging {
            isUserDragging = false
        }
        wantsLiveBottom = store.distanceFromLiveBottom > 0 || store.remoteScrollBackLines != nil
        lastDragDirectionDown = true
        consecutiveStalledSyncs = 0
        if animated {
            scrollView.setContentOffset(CGPoint(x: 0, y: maxOffsetY), animated: true)
        } else {
            setContentOffsetSilently(CGPoint(x: 0, y: maxOffsetY))
            updateVisibility()
        }
        if store.distanceFromLiveBottom > 0 || store.remoteScrollBackLines != nil {
            syncRemoteScrollIfNeeded()
        }
    }

    /// Stops active momentum deceleration in place and returns whether momentum was running.
    @discardableResult
    func stopMomentumIfRunning() -> Bool {
        guard scrollView.isDecelerating else { return false }
        setContentOffsetSilently(scrollView.contentOffset)
        return true
    }

    func reset() {
        cancelRemoteSync()
        isUserDragging = false
        lastDragDirectionDown = false
        wantsLiveBottom = false
        pendingLiveGrid = nil
        store.reset()
        purgeTiles()
        renderedPinnedTop = []
        renderedPinnedBottom = []
        pinnedTopView.image = nil
        pinnedTopView.isHidden = true
        pinnedBottomView.image = nil
        pinnedBottomView.isHidden = true
        isHidden = true
        setContentOffsetSilently(.zero)
        notifyViewingHistoryIfChanged()
    }

    func cancelRemoteSync() {
        remoteSyncTask?.cancel()
        remoteSyncTask = nil
        consecutiveStalledSyncs = 0
        consecutiveStalledUpwardSyncs = 0
        awaitingUpwardResponse = false
        reachedRemoteTop = false
        lastSyncedWindowStart = nil
        lastSyncedBodyCount = nil
        lastSyncedRemoteScrollBack = nil
    }

    func purgeTiles() {
        for (_, tile) in activeTiles {
            tile.view.image = nil
            tile.view.isHidden = true
            tilePool.append(tile.view)
        }
        activeTiles.removeAll(keepingCapacity: true)
        tileRowOrigin = 0
    }

    // MARK: - UIScrollViewDelegate

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        flushPendingLiveGridIfNeeded()
        guard !store.isEmpty else { return }
        remoteSyncTask?.cancel()
        remoteSyncTask = nil
        lastRemoteScrollAt = 0
        awaitingUpwardResponse = false
        isUserDragging = true
        lastScrollOffsetY = scrollView.contentOffset.y
        lastDragDirectionDown = false
        consecutiveStalledSyncs = 0
        consecutiveStalledUpwardSyncs = 0
        onDragBegan?()
        showOverlay()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !isAdjustingOffset, !store.isEmpty else { return }

        let y = scrollView.contentOffset.y
        let dy = y - lastScrollOffsetY
        if abs(dy) > 0.5 {
            lastDragDirectionDown = dy > 0
            lastScrollOffsetY = y
        }
        let atPhoneBottom = y >= maxOffsetY - max(1.0, cellSize.height * 0.5)
        let pullingPastBottom = y >= maxOffsetY + cellSize.height * 0.35
        if pullingPastBottom || (lastDragDirectionDown && atPhoneBottom) {
            wantsLiveBottom = true
        } else if !lastDragDirectionDown && !atPhoneBottom {
            wantsLiveBottom = false
        }

        if isHidden, scrollView.isDragging || scrollView.isDecelerating || y < maxOffsetY - 1.0 {
            showOverlay()
        }

        if !isHidden {
            renderVisibleTiles()
        }

        syncRemoteScrollIfNeeded()
        updateVisibility()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        isUserDragging = false
        if !decelerate {
            consecutiveStalledSyncs = 0
            syncRemoteScrollIfNeeded()
            updateVisibility()
        }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        isUserDragging = false
        consecutiveStalledSyncs = 0
        syncRemoteScrollIfNeeded()
        updateVisibility()
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        consecutiveStalledSyncs = 0
        syncRemoteScrollIfNeeded()
        updateVisibility()
    }

    // MARK: - Layout & Visibility

    private var pinnedTopHeight: CGFloat {
        store.pinnedTopRows.isEmpty ? 0 : gridOrigin.y + CGFloat(store.pinnedTopRows.count) * cellSize.height
    }

    private var pinnedBottomTop: CGFloat {
        guard !store.pinnedBottomRows.isEmpty else { return bounds.height }
        let rowsAbove = max(0, store.viewportRows - store.pinnedBottomRows.count)
        return min(bounds.height, gridOrigin.y + CGFloat(rowsAbove) * cellSize.height)
    }

    private var bodyFrame: CGRect {
        let top = store.pinnedTopRows.isEmpty ? gridOrigin.y : pinnedTopHeight
        let gridBottom = min(bounds.height, top + CGFloat(store.visibleBodyRowCount) * cellSize.height)
        let bottom = store.pinnedBottomRows.isEmpty ? gridBottom : pinnedBottomTop
        return CGRect(x: 0, y: top, width: bounds.width, height: max(0, bottom - top))
    }

    var maxOffsetY: CGFloat {
        max(0, scrollView.contentSize.height - scrollView.bounds.height)
    }

    private func layoutScrollGeometry(keepPinnedToBottom: Bool) {
        let body = bodyFrame
        let wasAdjusting = isAdjustingOffset
        isAdjustingOffset = true
        defer { isAdjustingOffset = wasAdjusting }
        if !scrollView.frame.equalTo(body) {
            scrollView.frame = body
        }
        // Only show the native vertical scroll indicator in `.primary` mode where total
        // scrollback height is known upfront. In `.alternate` mode, rows are discovered
        // lazily and prepended at the top as the user scrolls up, which would make
        // UIKit's indicator thumb jump downward and shrink on every prefetch batch.
        let wantsIndicator = store.mode == .primary
        if scrollView.showsVerticalScrollIndicator != wantsIndicator {
            scrollView.showsVerticalScrollIndicator = wantsIndicator
        }
        let totalHeight = max(body.height, CGFloat(store.bodyRows.count) * cellSize.height)
        if scrollView.contentSize.width != body.width || abs(scrollView.contentSize.height - totalHeight) > 0.5 {
            scrollView.contentSize = CGSize(width: body.width, height: totalHeight)
            tileContainer.frame = CGRect(x: 0, y: 0, width: body.width, height: totalHeight)
        }
        if keepPinnedToBottom {
            scrollView.contentOffset = CGPoint(x: 0, y: maxOffsetY)
        }

        if !store.pinnedTopRows.isEmpty, pinnedTopHeight > 0 {
            let nextFrame = CGRect(x: 0, y: 0, width: bounds.width, height: pinnedTopHeight)
            if !pinnedTopView.frame.equalTo(nextFrame) {
                pinnedTopView.frame = nextFrame
            }
        }
        if !store.pinnedBottomRows.isEmpty, bounds.height > pinnedBottomTop {
            let nextFrame = CGRect(
                x: 0, y: pinnedBottomTop, width: bounds.width, height: bounds.height - pinnedBottomTop)
            if !pinnedBottomView.frame.equalTo(nextFrame) {
                pinnedBottomView.frame = nextFrame
            }
        }
    }

    private func setContentOffsetSilently(_ offset: CGPoint) {
        isAdjustingOffset = true
        scrollView.contentOffset = offset
        lastScrollOffsetY = offset.y
        isAdjustingOffset = false
    }

    private func showOverlay() {
        flushPendingLiveGridIfNeeded()
        if isHidden {
            onWillShowOverlay?()
        }
        let palette = resolvedPalette()
        if backgroundColor != palette.background {
            backgroundColor = palette.background
        }
        if scrollView.backgroundColor != palette.background {
            scrollView.backgroundColor = palette.background
        }
        let desiredIndicatorStyle: UIScrollView.IndicatorStyle = palette.isDark ? .white : .black
        if scrollView.indicatorStyle != desiredIndicatorStyle {
            scrollView.indicatorStyle = desiredIndicatorStyle
        }
        let wantsIndicator = store.mode == .primary
        if scrollView.showsVerticalScrollIndicator != wantsIndicator {
            scrollView.showsVerticalScrollIndicator = wantsIndicator
        }
        if isHidden {
            isHidden = false
            renderVisibleTiles()
            renderPinnedStripsIfNeeded(force: true)
        }
        notifyViewingHistoryIfChanged()
    }

    private func updateVisibility() {
        let remoteStillScrolledBack = wantsLiveBottom && store.remoteScrollBackLines != nil
        let atLiveBottom = !store.isEmpty
            && !isUserDragging
            && !scrollView.isDragging
            && !scrollView.isDecelerating
            && store.distanceFromLiveBottom == 0
            && !remoteStillScrolledBack
            && scrollView.contentOffset.y >= maxOffsetY - 1.0
        if atLiveBottom {
            cancelRemoteSync()
            if !isHidden {
                isHidden = true
                purgeTiles()
            }
        }
        notifyViewingHistoryIfChanged()
    }

    private func notifyViewingHistoryIfChanged() {
        let current = isViewingHistory
        guard current != lastViewingHistory else { return }
        lastViewingHistory = current
        onViewingHistoryChanged?(current)
    }

    /// Maximum wheel lines per upward alternate-screen prefetch request that
    /// still leaves >=45% visible body overlap for `TerminalRowStore` stitching.
    private var upwardPrefetchLines: Int {
        let body = max(4, store.visibleBodyRowCount)
        let maxSafeRows = max(Self.remoteSyncRowsPerTick, (body * 55) / 100)
        let maxSafeLines = max(1, maxSafeRows / Self.remoteSyncRowsPerTick)
        return min(Self.remoteSyncMaxUpwardLines, maxSafeLines)
    }

    /// Keeps the remote alternate-screen terminal synchronized with the phone's
    /// scroll offset in both directions and drives deep upward prefetching and
    /// catch-up ticks so both top and bottom edges feel native.
    func syncRemoteScrollIfNeeded() {
        guard store.mode == .alternate, !store.isEmpty, cellSize.height > 0 else {
            cancelRemoteSync()
            return
        }
        // When the overlay is hidden, never drive remote scroll except an
        // explicit downward return-to-bottom (`wantsLiveBottom == true`).
        if isHidden && !wantsLiveBottom {
            cancelRemoteSync()
            return
        }

        if store.liveWindowStart != lastSyncedWindowStart
            || store.bodyRows.count != lastSyncedBodyCount
            || store.remoteScrollBackLines != lastSyncedRemoteScrollBack
        {
            consecutiveStalledSyncs = 0
        }

        let rowH = cellSize.height
        let y = scrollView.contentOffset.y
        let bodyH = scrollView.bounds.height
        let maxY = maxOffsetY
        let maxTopRow = max(0, store.bodyRows.count - store.visibleBodyRowCount)
        let clampedY = min(max(0, y), maxY)
        let targetTopRow = min(maxTopRow, max(0, Int(round(clampedY / rowH))))
        let atPhoneBottom = y >= maxY - max(1.0, rowH * 0.5)
        let pullingPastBottom = y >= maxY + rowH * 0.35
        let pullingPastTop = y <= -(rowH * 0.35)
        let isActivelyMoving = isUserDragging || scrollView.isDragging || scrollView.isDecelerating
        // Prefetch 1.5x viewport heights ahead while actively scrolling up (matching Chat).
        let activeTopThreshold = max(bodyH * 1.5, rowH * 36)
        let remoteScrollBack = store.remoteScrollBackLines ?? 0
        let effectiveDistanceFromBottom = max(
            store.distanceFromLiveBottom,
            (wantsLiveBottom || pullingPastBottom) ? remoteScrollBack : 0)

        if y > rowH * 4, lastDragDirectionDown {
            reachedRemoteTop = false
            consecutiveStalledUpwardSyncs = 0
        }

        let desired: (older: Bool, lines: Int)?
        if isHidden {
            // Hidden overlay with explicit `wantsLiveBottom`: only drive downward catch-up.
            if effectiveDistanceFromBottom > 0 {
                let ticks = min(
                    Self.remoteSyncMaxTicks,
                    max(1, (effectiveDistanceFromBottom + Self.remoteSyncRowsPerTick - 1) / Self.remoteSyncRowsPerTick))
                desired = (older: false, lines: ticks)
            } else {
                desired = nil
            }
        } else if (isActivelyMoving || y > maxY), pullingPastBottom {
            // Only send wheel-down when remote history actually sits below us;
            // when already at the live bottom, stay silent so bottom bounce never jerks.
            if effectiveDistanceFromBottom > 0 {
                let ticks = min(
                    Self.remoteSyncMaxTicks,
                    max(2, (effectiveDistanceFromBottom + Self.remoteSyncRowsPerTick - 1) / Self.remoteSyncRowsPerTick))
                desired = (older: false, lines: ticks)
            } else {
                desired = nil
            }
        } else if (isActivelyMoving || y < 0), pullingPastTop {
            desired = reachedRemoteTop ? nil : (older: true, lines: upwardPrefetchLines)
        } else if atPhoneBottom, effectiveDistanceFromBottom > 0 {
            let ticks = min(
                Self.remoteSyncMaxTicks,
                max(1, (effectiveDistanceFromBottom + Self.remoteSyncRowsPerTick - 1) / Self.remoteSyncRowsPerTick))
            desired = (older: false, lines: ticks)
        } else if isActivelyMoving, !lastDragDirectionDown, !atPhoneBottom, !reachedRemoteTop, maxY > 0,
                  y <= activeTopThreshold
        {
            desired = (older: true, lines: upwardPrefetchLines)
        } else {
            let rowError = targetTopRow - store.liveWindowStart
            if rowError > Self.remoteSyncDeadbandRows {
                let ticks = min(Self.remoteSyncMaxTicks, max(1, rowError / Self.remoteSyncRowsPerTick))
                desired = (older: false, lines: ticks)
            } else if isActivelyMoving, rowError < -Self.remoteSyncDeadbandRows, !reachedRemoteTop {
                let ticks = min(upwardPrefetchLines, max(1, (-rowError) / Self.remoteSyncRowsPerTick))
                desired = (older: true, lines: ticks)
            } else {
                desired = nil
            }
        }

        guard let request = desired else {
            remoteSyncTask?.cancel()
            remoteSyncTask = nil
            consecutiveStalledSyncs = 0
            return
        }

        if !request.older {
            awaitingUpwardResponse = false
        }

        if !isActivelyMoving,
           lastSyncedWindowStart == store.liveWindowStart,
           lastSyncedBodyCount == store.bodyRows.count,
           lastSyncedRemoteScrollBack == store.remoteScrollBackLines,
           consecutiveStalledSyncs >= Self.maxStalledRemoteSyncs
        {
            wantsLiveBottom = false
            remoteSyncTask?.cancel()
            remoteSyncTask = nil
            updateVisibility()
            return
        }

        let now = CACurrentMediaTime()
        let elapsed = now - lastRemoteScrollAt
        if request.older, awaitingUpwardResponse {
            if elapsed < Self.upwardResponseTimeout {
                let remainingMs = max(10, Int(ceil((Self.upwardResponseTimeout - elapsed) * 1000)))
                scheduleRemoteSyncFollowUp(after: .milliseconds(remainingMs))
                return
            }
            // The previous upward batch got no new rows within the timeout window.
            awaitingUpwardResponse = false
            if lastSyncedWindowStart == store.liveWindowStart,
               lastSyncedBodyCount == store.bodyRows.count,
               store.liveWindowStart == 0
            {
                consecutiveStalledUpwardSyncs += 1
                if consecutiveStalledUpwardSyncs >= Self.maxStalledUpwardSyncs {
                    reachedRemoteTop = true
                    remoteSyncTask?.cancel()
                    remoteSyncTask = nil
                    return
                }
            }
        }
        if elapsed < Self.remoteScrollCooldown {
            let remainingMs = max(10, Int(ceil((Self.remoteScrollCooldown - elapsed) * 1000)))
            scheduleRemoteSyncFollowUp(after: .milliseconds(remainingMs))
            return
        }

        lastRemoteScrollAt = now
        if request.older {
            awaitingUpwardResponse = true
        }
        if !isActivelyMoving {
            if lastSyncedWindowStart == store.liveWindowStart,
               lastSyncedBodyCount == store.bodyRows.count,
               lastSyncedRemoteScrollBack == store.remoteScrollBackLines
            {
                consecutiveStalledSyncs += 1
            } else {
                consecutiveStalledSyncs = 0
            }
        } else {
            consecutiveStalledSyncs = 0
        }
        lastSyncedWindowStart = store.liveWindowStart
        lastSyncedBodyCount = store.bodyRows.count
        lastSyncedRemoteScrollBack = store.remoteScrollBackLines
        onRequestRemoteScroll?(request.older, request.lines)
        scheduleRemoteSyncFollowUp(after: Self.remoteSyncFollowUpDelay)
    }

    private func scheduleRemoteSyncFollowUp(after delay: Duration) {
        remoteSyncTask?.cancel()
        remoteSyncTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.remoteSyncTask = nil
            self.syncRemoteScrollIfNeeded()
        }
    }

    // MARK: - Tiled CoreText Rendering

    private static func floorDiv(_ value: Int, _ divisor: Int) -> Int {
        let q = value / divisor
        let r = value % divisor
        return r < 0 ? q - 1 : q
    }

    private func invalidateTiles(forBodyRows rowRange: Range<Int>) {
        guard !rowRange.isEmpty else { return }
        let firstTile = Self.floorDiv(rowRange.lowerBound + tileRowOrigin, Self.rowsPerTile)
        let lastTile = Self.floorDiv(rowRange.upperBound - 1 + tileRowOrigin, Self.rowsPerTile)
        for index in firstTile...lastTile {
            if let tile = activeTiles.removeValue(forKey: index) {
                tile.view.image = nil
                tile.view.isHidden = true
                tilePool.append(tile.view)
            }
        }
    }

    private func renderVisibleTiles() {
        let rowCount = store.bodyRows.count
        guard rowCount > 0, scrollView.bounds.width > 0, cellSize.height > 0 else {
            purgeTiles()
            return
        }
        let visibleTop = max(0, scrollView.contentOffset.y)
        let visibleBottom = max(visibleTop, scrollView.contentOffset.y + scrollView.bounds.height)
        let firstVisibleBodyRow = max(0, Int(floor(visibleTop / cellSize.height)) - Self.rowsPerTile)
        let lastVisibleBodyRow = min(
            rowCount - 1,
            max(firstVisibleBodyRow, Int(floor(visibleBottom / cellSize.height)) + Self.rowsPerTile))
        let firstTile = Self.floorDiv(firstVisibleBodyRow + tileRowOrigin, Self.rowsPerTile)
        let lastTile = Self.floorDiv(lastVisibleBodyRow + tileRowOrigin, Self.rowsPerTile)
        let needed = firstTile...lastTile

        // Recycle tiles outside the visible + 1-tile margin window.
        let staleKeys = activeTiles.keys.filter { !needed.contains($0) }
        for key in staleKeys {
            if let tile = activeTiles.removeValue(forKey: key) {
                tile.view.image = nil
                tile.view.isHidden = true
                tilePool.append(tile.view)
            }
        }

        let palette = resolvedPalette()
        let fonts = resolvedFonts()
        let scale = renderScale
        lastRenderScale = scale
        let width = ceil(scrollView.bounds.width * scale) / scale

        for tileIndex in needed {
            let tileVirtualStart = tileIndex * Self.rowsPerTile
            let tileVirtualEnd = tileVirtualStart + Self.rowsPerTile
            let virtualStart = max(tileVirtualStart, tileRowOrigin)
            let virtualEnd = min(tileVirtualEnd, tileRowOrigin + rowCount)
            guard virtualStart < virtualEnd else { continue }

            let startRow = virtualStart - tileRowOrigin
            let endRow = virtualEnd - tileRowOrigin
            let exactTop = CGFloat(startRow) * cellSize.height
            let exactBottom = CGFloat(endRow) * cellSize.height
            let snappedTop = floor(exactTop * scale) / scale
            let snappedBottom = (endRow == rowCount ? ceil(exactBottom * scale) : floor(exactBottom * scale)) / scale
            let height = max(1 / scale, snappedBottom - snappedTop)
            let rowStartOffset = exactTop - snappedTop

            if let existing = activeTiles[tileIndex],
               existing.virtualStart == virtualStart,
               existing.virtualEnd == virtualEnd,
               abs(existing.rowStartOffset - rowStartOffset) < (0.5 / scale),
               abs(existing.view.frame.width - width) < 0.01,
               abs(existing.view.frame.height - height) < 0.01
            {
                if abs(existing.view.frame.origin.y - snappedTop) > 0.01 {
                    existing.view.frame = CGRect(x: 0, y: snappedTop, width: width, height: height)
                }
                continue
            }

            let rows = store.bodyRows[startRow..<endRow]
            let image = renderRows(
                rows, width: width, height: height, topPadding: rowStartOffset,
                scale: scale, palette: palette, fonts: fonts)
            let view = activeTiles.removeValue(forKey: tileIndex)?.view ?? tilePool.popLast() ?? {
                let iv = UIImageView()
                iv.isUserInteractionEnabled = false
                iv.contentMode = .topLeft
                tileContainer.addSubview(iv)
                return iv
            }()
            view.image = image
            view.frame = CGRect(x: 0, y: snappedTop, width: width, height: height)
            view.isHidden = false
            activeTiles[tileIndex] = ActiveTile(
                view: view,
                virtualStart: virtualStart,
                virtualEnd: virtualEnd,
                rowStartOffset: rowStartOffset)
        }
    }

    private func renderPinnedStripsIfNeeded(force: Bool) {
        let palette = resolvedPalette()
        let fonts = resolvedFonts()
        let scale = renderScale
        lastRenderScale = scale
        let snappedWidth = ceil(bounds.width * scale) / scale
        if store.pinnedTopRows.isEmpty {
            pinnedTopView.isHidden = true
            pinnedTopView.image = nil
            renderedPinnedTop = []
        } else if force || store.pinnedTopRows != renderedPinnedTop {
            let height = ceil(pinnedTopHeight * scale) / scale
            if snappedWidth > 0, height > 0 {
                pinnedTopView.image = renderRows(
                    store.pinnedTopRows, width: snappedWidth, height: height,
                    topPadding: gridOrigin.y, scale: scale, palette: palette, fonts: fonts)
                pinnedTopView.frame = CGRect(x: 0, y: 0, width: snappedWidth, height: height)
                pinnedTopView.isHidden = false
                renderedPinnedTop = store.pinnedTopRows
            }
        }

        if store.pinnedBottomRows.isEmpty {
            pinnedBottomView.isHidden = true
            pinnedBottomView.image = nil
            renderedPinnedBottom = []
        } else if force || store.pinnedBottomRows != renderedPinnedBottom {
            let snappedTop = floor(pinnedBottomTop * scale) / scale
            let height = ceil((bounds.height - snappedTop) * scale) / scale
            if snappedWidth > 0, height > 0 {
                pinnedBottomView.image = renderRows(
                    store.pinnedBottomRows, width: snappedWidth, height: height,
                    topPadding: pinnedBottomTop - snappedTop, scale: scale, palette: palette, fonts: fonts)
                pinnedBottomView.frame = CGRect(
                    x: 0, y: snappedTop, width: snappedWidth, height: height)
                pinnedBottomView.isHidden = false
                renderedPinnedBottom = store.pinnedBottomRows
            }
        }
    }

    private var renderScale: CGFloat {
        max(window?.screen.nativeScale ?? 0, window?.screen.scale ?? 0, traitCollection.displayScale, 2.0)
    }

    private func renderRows<Rows: Collection>(
        _ rows: Rows,
        width: CGFloat,
        height: CGFloat,
        topPadding: CGFloat,
        scale: CGFloat,
        palette: ResolvedPalette,
        fonts: FontSet
    ) -> UIImage where Rows.Element == TerminalStyledRow {
        let format = UIGraphicsImageRendererFormat()
        format.opaque = true
        format.preferredRange = .standard
        format.scale = scale
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        let cellW = cellSize.width
        let cellH = cellSize.height
        let originX = gridOrigin.x
        let baselineOffset = (cellH - fonts.regular.lineHeight) / 2
        let flipMatrix = CGAffineTransform(scaleX: 1, y: -1)
        let thinRule = max(1.0 / scale, 1.0)
        let thickRule = max(1.5, 2.0 / scale)
        let thinHOffset = floor((cellH - thinRule) * 0.5 * scale) / scale
        let thickHOffset = floor((cellH - thickRule) * 0.5 * scale) / scale
        let thinVOffset = floor((cellW - thinRule) * 0.5 * scale) / scale
        let thickVOffset = floor((cellW - thickRule) * 0.5 * scale) / scale

        return renderer.image { ctx in
            let cg = ctx.cgContext
            cg.setAllowsAntialiasing(true)
            cg.setShouldAntialias(true)
            cg.setShouldSmoothFonts(false)
            cg.setAllowsFontSubpixelPositioning(true)
            cg.setShouldSubpixelPositionFonts(true)
            cg.setAllowsFontSubpixelQuantization(false)
            cg.setShouldSubpixelQuantizeFonts(false)
            cg.textMatrix = flipMatrix

            cg.setFillColor(palette.background.cgColor)
            cg.fill(CGRect(x: 0, y: 0, width: width, height: height))

            var glyphs: [CGGlyph] = []
            var positions: [CGPoint] = []
            glyphs.reserveCapacity(128)
            positions.reserveCapacity(128)

            func drawTextRun(
                _ rawText: String,
                runColumn: Int,
                rowY: CGFloat,
                baselineY: CGFloat,
                table: FontVariantTable,
                fgCGColor: CGColor,
                glyphs: inout [CGGlyph],
                positions: inout [CGPoint]
            ) {
                var text = rawText
                if text.utf8.withContiguousStorageIfAvailable({ _ in true }) == nil {
                    text.makeContiguousUTF8()
                }
                let utf8 = text.utf8
                let asciiGlyphs = table.asciiGlyphs
                glyphs.removeAll(keepingCapacity: true)
                positions.removeAll(keepingCapacity: true)

                utf8.withContiguousStorageIfAvailable { buf in
                    guard let base = buf.baseAddress else { return }
                    let count = buf.count
                    var col = runColumn
                    var i = 0

                    while i < count {
                        let b = base[i]
                        if b == 0x20 {
                            col += 1
                            i += 1
                            continue
                        }
                        if b > 0x20, b < 0x7F {
                            let sliceStart = i
                            i += 1
                            while i < count {
                                let nb = base[i]
                                guard nb >= 0x20, nb < 0x7F else { break }
                                i += 1
                            }
                            // If the ASCII slice is followed by a combining mark (U+0300...U+036F),
                            // back off 1 ASCII byte so the base + combining mark draw together.
                            if i < count, (base[i] == 0xCC || base[i] == 0xCD), i > sliceStart {
                                i -= 1
                            }
                            if i > sliceStart {
                                var j = sliceStart
                                while j < i {
                                    let ab = base[j]
                                    if ab != 0x20 {
                                        let g = asciiGlyphs[Int(ab &- 0x20)]
                                        if g != 0 {
                                            glyphs.append(g)
                                            positions.append(CGPoint(x: originX + CGFloat(col) * cellW, y: 0))
                                        } else {
                                            let line = table.fallbackLine(for: String(UnicodeScalar(ab)))
                                            cg.textPosition = CGPoint(x: originX + CGFloat(col) * cellW, y: baselineY)
                                            CTLineDraw(line, cg)
                                            cg.setFillColor(fgCGColor)
                                            cg.textMatrix = flipMatrix
                                        }
                                    }
                                    col += 1
                                    j += 1
                                }
                                continue
                            }
                        }

                        // Fast UTF-8 match for box-drawing rules:
                        // ─ (E2 94 80), ━ (E2 94 81), │ (E2 94 82), ┃ (E2 94 83).
                        if b == 0xE2, i + 2 < count, base[i + 1] == 0x94 {
                            let ruleByte = base[i + 2]
                            if ruleByte == 0x80 || ruleByte == 0x81 {
                                let startCol = col
                                while i + 2 < count,
                                      base[i] == 0xE2,
                                      base[i + 1] == 0x94,
                                      base[i + 2] == ruleByte
                                {
                                    col += 1
                                    i += 3
                                }
                                let isThick = ruleByte == 0x81
                                cg.fill(CGRect(
                                    x: originX + CGFloat(startCol) * cellW,
                                    y: rowY + (isThick ? thickHOffset : thinHOffset),
                                    width: CGFloat(col - startCol) * cellW,
                                    height: isThick ? thickRule : thinRule))
                                continue
                            }
                            if ruleByte == 0x82 || ruleByte == 0x83 {
                                let isThick = ruleByte == 0x83
                                cg.fill(CGRect(
                                    x: originX + CGFloat(col) * cellW + (isThick ? thickVOffset : thinVOffset),
                                    y: rowY,
                                    width: isThick ? thickRule : thinRule,
                                    height: cellH))
                                col += 1
                                i += 3
                                continue
                            }
                        }

                        if b < 0x20 || b == 0x7F {
                            i += 1
                            continue
                        }

                        let utf8Idx = utf8.index(utf8.startIndex, offsetBy: i)
                        let charIndex = utf8Idx.samePosition(in: text)
                            ?? text.index(before: text.index(after: utf8Idx))
                        let cluster = text[charIndex]
                        let nextChar = text.index(after: charIndex)
                        let nextByteOffset = utf8.distance(from: utf8.startIndex, to: nextChar)
                        let w = CmuxCellWidth.of(cluster)
                        let x = originX + CGFloat(col) * cellW

                        let byteLen = nextByteOffset - i
                        var singleBMPUnit: UInt16?
                        if byteLen == 2, b >= 0xC2, b <= 0xDF, i + 1 < count {
                            singleBMPUnit = (UInt16(b & 0x1F) << 6) | UInt16(base[i + 1] & 0x3F)
                        } else if byteLen == 3, b >= 0xE0, b <= 0xEF, i + 2 < count {
                            singleBMPUnit = (UInt16(b & 0x0F) << 12)
                                | (UInt16(base[i + 1] & 0x3F) << 6)
                                | UInt16(base[i + 2] & 0x3F)
                        }

                        if let unit = singleBMPUnit, let resolved = table.resolvedGlyph(for: unit) {
                            if resolved.isPrimary {
                                glyphs.append(resolved.glyph)
                                positions.append(CGPoint(x: x, y: 0))
                            } else {
                                var g = resolved.glyph
                                var p = CGPoint(x: x, y: 0)
                                cg.textPosition = CGPoint(x: 0, y: baselineY)
                                CTFontDrawGlyphs(resolved.font, &g, &p, 1, cg)
                            }
                        } else {
                            let line = table.fallbackLine(for: String(cluster))
                            cg.textPosition = CGPoint(x: x, y: baselineY)
                            CTLineDraw(line, cg)
                            cg.setFillColor(fgCGColor)
                            cg.textMatrix = flipMatrix
                        }

                        col += max(1, w)
                        i = nextByteOffset > i ? nextByteOffset : i + 1
                    }
                }

                if !glyphs.isEmpty {
                    cg.textPosition = CGPoint(x: 0, y: baselineY)
                    CTFontDrawGlyphs(table.ctFont, glyphs, positions, glyphs.count, cg)
                }
            }

            for (rowIndex, row) in rows.enumerated() where !row.runs.isEmpty {
                let rowY = topPadding + CGFloat(rowIndex) * cellH
                for run in row.runs {
                    let flags = run.style.flags
                    guard !flags.contains(.invisible) else { continue }
                    var fg = palette.resolve(run.style.foreground, defaultColor: palette.foreground)
                    var bg = palette.resolve(run.style.background, defaultColor: palette.background)
                    let hasExplicitBG = run.style.background != .default
                    if flags.contains(.inverse) {
                        swap(&fg, &bg)
                    }
                    if flags.contains(.faint) {
                        fg = fg.withAlphaComponent(0.6)
                    }

                    let runX = originX + CGFloat(run.column) * cellW
                    let runW = CGFloat(run.width) * cellW
                    if hasExplicitBG || flags.contains(.inverse) {
                        cg.setFillColor(bg.cgColor)
                        cg.fill(CGRect(x: runX, y: rowY, width: runW, height: cellH))
                    }

                    let hasDecoration = flags.contains(.underline) || flags.contains(.strikethrough)
                    if !hasDecoration, run.text.isEmpty || run.text.utf8.allSatisfy({ $0 == 0x20 }) {
                        continue
                    }

                    let table = fonts.table(bold: flags.contains(.bold), italic: flags.contains(.italic))
                    let fgCGColor = fg.cgColor
                    cg.setFillColor(fgCGColor)

                    let baselineY = rowY + baselineOffset + table.ascent
                    if !run.text.isEmpty {
                        drawTextRun(
                            run.text,
                            runColumn: run.column,
                            rowY: rowY,
                            baselineY: baselineY,
                            table: table,
                            fgCGColor: fgCGColor,
                            glyphs: &glyphs,
                            positions: &positions)
                    }

                    if flags.contains(.underline) {
                        let thickness = max(1.0 / scale, round(table.underlineThickness * scale) / scale)
                        let rawY = baselineY - table.underlinePosition
                        let underlineY = min(rowY + cellH - thickness, max(rowY, round(rawY * scale) / scale))
                        cg.fill(CGRect(x: runX, y: underlineY, width: runW, height: thickness))
                    }
                    if flags.contains(.strikethrough) {
                        let thickness = max(1.0 / scale, round(table.underlineThickness * scale) / scale)
                        let rawY = baselineY - table.xHeight * 0.5
                        let strikeY = min(rowY + cellH - thickness, max(rowY, round(rawY * scale) / scale))
                        cg.fill(CGRect(x: runX, y: strikeY, width: runW, height: thickness))
                    }
                }
            }
        }
    }

    // MARK: - Font & Palette Resolution

    private final class FontVariantTable {
        struct ResolvedGlyph {
            let font: CTFont
            let glyph: CGGlyph
            let isPrimary: Bool
        }

        let ctFont: CTFont
        let ascent: CGFloat
        let underlinePosition: CGFloat
        let underlineThickness: CGFloat
        let xHeight: CGFloat
        /// Pre-resolved glyphs for printable ASCII `0x20...0x7E` (95 entries, indexed by `byte - 0x20`).
        let asciiGlyphs: [CGGlyph]
        /// Color-independent CoreText attributes using the context's fill color so fallback
        /// `CTLine`s never need per-run dictionary allocations and can be cached across colors.
        private let ctAttributes: [NSAttributedString.Key: Any]
        private var nonASCIIGlyphs: [UInt16: ResolvedGlyph?] = [:]
        private var fallbackLines: [String: CTLine] = [:]

        private static let maxGlyphCacheEntries = 512
        private static let maxLineCacheEntries = 256

        init(uiFont: UIFont) {
            let ctFont = uiFont as CTFont
            self.ctFont = ctFont
            self.ascent = CTFontGetAscent(ctFont)
            self.underlinePosition = CTFontGetUnderlinePosition(ctFont)
            self.underlineThickness = max(1.0, CTFontGetUnderlineThickness(ctFont))
            self.xHeight = CTFontGetXHeight(ctFont)

            var chars = [UniChar](repeating: 0, count: 95)
            for idx in 0..<95 {
                chars[idx] = UniChar(0x20 + idx)
            }
            var glyphs = [CGGlyph](repeating: 0, count: 95)
            CTFontGetGlyphsForCharacters(ctFont, &chars, &glyphs, 95)
            self.asciiGlyphs = glyphs

            self.ctAttributes = [
                NSAttributedString.Key(kCTFontAttributeName as String): ctFont,
                NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
            ]
        }

        func resolvedGlyph(for utf16Unit: UInt16) -> ResolvedGlyph? {
            if let cached = nonASCIIGlyphs[utf16Unit] {
                return cached
            }
            var unit = utf16Unit
            var glyph: CGGlyph = 0
            let resolved: ResolvedGlyph?
            if CTFontGetGlyphsForCharacters(ctFont, &unit, &glyph, 1), glyph != 0 {
                resolved = ResolvedGlyph(font: ctFont, glyph: glyph, isPrimary: true)
            } else if let cfStr = CFStringCreateWithCharacters(kCFAllocatorDefault, &unit, 1) {
                let fallback = CTFontCreateForString(ctFont, cfStr, CFRange(location: 0, length: 1))
                let traits = CTFontGetSymbolicTraits(fallback)
                if !traits.contains(.traitColorGlyphs),
                   CTFontGetGlyphsForCharacters(fallback, &unit, &glyph, 1),
                   glyph != 0
                {
                    resolved = ResolvedGlyph(font: fallback, glyph: glyph, isPrimary: false)
                } else {
                    resolved = nil
                }
            } else {
                resolved = nil
            }
            if nonASCIIGlyphs.count >= Self.maxGlyphCacheEntries {
                nonASCIIGlyphs.removeAll(keepingCapacity: true)
            }
            nonASCIIGlyphs[utf16Unit] = resolved
            return resolved
        }

        func fallbackLine(for text: String) -> CTLine {
            if let cached = fallbackLines[text] {
                return cached
            }
            let attr = NSAttributedString(string: text, attributes: ctAttributes)
            let line = CTLineCreateWithAttributedString(attr)
            if fallbackLines.count >= Self.maxLineCacheEntries {
                fallbackLines.removeAll(keepingCapacity: true)
            }
            fallbackLines[text] = line
            return line
        }
    }

    private struct FontSet {
        let regular: UIFont
        let bold: UIFont
        let italic: UIFont
        let boldItalic: UIFont
        let kern: CGFloat
        let regularTable: FontVariantTable
        let boldTable: FontVariantTable
        let italicTable: FontVariantTable
        let boldItalicTable: FontVariantTable

        init(regular: UIFont, bold: UIFont, italic: UIFont, boldItalic: UIFont, kern: CGFloat) {
            self.regular = regular
            self.bold = bold
            self.italic = italic
            self.boldItalic = boldItalic
            self.kern = kern
            self.regularTable = FontVariantTable(uiFont: regular)
            self.boldTable = FontVariantTable(uiFont: bold)
            self.italicTable = FontVariantTable(uiFont: italic)
            self.boldItalicTable = FontVariantTable(uiFont: boldItalic)
        }

        func table(bold: Bool, italic: Bool) -> FontVariantTable {
            switch (bold, italic) {
            case (false, false): regularTable
            case (true, false): boldTable
            case (false, true): italicTable
            case (true, true): boldItalicTable
            }
        }
    }

    private func resolvedFonts() -> FontSet {
        if let cachedFonts { return cachedFonts }
        // libghostty evaluates `font-size` at 96 DPI (vs UIKit's 72 DPI), and defaults to
        // embedded JetBrains Mono when `fontFamily` is nil. Match Ghostty's exact rasterized
        // cell advance so overlay tiles are pixel-identical in size and spacing.
        let ghosttyPt = CGFloat(max(6, fontSize)) * (96.0 / 72.0)
        let probe = Self.resolveBaseFont(family: fontFamily, size: ghosttyPt)
        let probeWidth = ("M" as NSString).size(withAttributes: [.font: probe]).width
        let pt: CGFloat
        if probeWidth > 0.5, cellSize.width > 1 {
            let ratio = min(max(cellSize.width / probeWidth, 0.75), 1.5)
            pt = ghosttyPt * ratio
        } else {
            pt = ghosttyPt
        }

        let base = Self.resolveBaseFont(family: fontFamily, size: pt)
        let bold = Self.resolveBoldFont(base: base, family: fontFamily, size: pt)
        let italic = base.fontDescriptor.withSymbolicTraits(.traitItalic).map { UIFont(descriptor: $0, size: pt) }
            ?? base
        let boldItalic = bold.fontDescriptor.withSymbolicTraits([.traitBold, .traitItalic])
            .map { UIFont(descriptor: $0, size: pt) } ?? bold

        let sampleWidth = ("M" as NSString).size(withAttributes: [.font: base]).width
        let kern = cellSize.width - sampleWidth
        let set = FontSet(regular: base, bold: bold, italic: italic, boldItalic: boldItalic, kern: kern)
        cachedFonts = set
        return set
    }

    private static func resolveBaseFont(family: String?, size pt: CGFloat) -> UIFont {
        if let family, !family.isEmpty,
           let named = UIFont(name: family, size: pt)
            ?? UIFontDescriptor(fontAttributes: [.family: family])
                .matchingFontDescriptors(withMandatoryKeys: [.family]).first
                .map({ UIFont(descriptor: $0, size: pt) })
        {
            return named
        }
        if let jb = UIFont(name: "JetBrainsMono-Regular", size: pt)
            ?? UIFontDescriptor(fontAttributes: [.family: "JetBrains Mono"])
                .matchingFontDescriptors(withMandatoryKeys: [.family]).first
                .map({ UIFont(descriptor: $0, size: pt) })
        {
            return jb
        }
        return .monospacedSystemFont(ofSize: pt, weight: .regular)
    }

    private static func resolveBoldFont(base: UIFont, family: String?, size pt: CGFloat) -> UIFont {
        if (family == nil || family?.isEmpty == true),
           let jbBold = UIFont(name: "JetBrainsMono-Bold", size: pt)
        {
            return jbBold
        }
        if family == "IBM Plex Mono", let plexBold = UIFont(name: "IBMPlexMono-Bold", size: pt) {
            return plexBold
        }
        return base.fontDescriptor.withSymbolicTraits(.traitBold).map { UIFont(descriptor: $0, size: pt) }
            ?? .monospacedSystemFont(ofSize: pt, weight: .bold)
    }

    private struct ResolvedPalette {
        let background: UIColor
        let foreground: UIColor
        let ansi16: [UIColor]
        let isDark: Bool

        func resolve(_ color: CmuxGrid.Style.Color, defaultColor: UIColor) -> UIColor {
            switch color {
            case .default:
                return defaultColor
            case .rgb(let rgb):
                return UIColor(
                    red: CGFloat(rgb.red) / 255,
                    green: CGFloat(rgb.green) / 255,
                    blue: CGFloat(rgb.blue) / 255,
                    alpha: 1)
            case .palette(let index):
                return paletteColor(index)
            }
        }

        private func paletteColor(_ index: Int) -> UIColor {
            if (0..<ansi16.count).contains(index) {
                return ansi16[index]
            }
            if (16...231).contains(index) {
                let n = index - 16
                let r = n / 36
                let g = (n / 6) % 6
                let b = n % 6
                let levels: [CGFloat] = [0, 95, 135, 175, 215, 255]
                return UIColor(red: levels[r] / 255, green: levels[g] / 255, blue: levels[b] / 255, alpha: 1)
            }
            if (232...255).contains(index) {
                let gray = CGFloat(8 + (index - 232) * 10) / 255
                return UIColor(red: gray, green: gray, blue: gray, alpha: 1)
            }
            return foreground
        }
    }

    private func resolvedPalette() -> ResolvedPalette {
        if let cachedPalette { return cachedPalette }
        let isDark = traitCollection.userInterfaceStyle != .light
        var bg: UIColor = isDark ? UIColor(white: 0.08, alpha: 1) : .white
        var fg: UIColor = isDark ? UIColor(white: 0.92, alpha: 1) : UIColor(white: 0.12, alpha: 1)
        var ansi: [UIColor] = Self.defaultANSI16

        let config = isDark ? fallbackTheme.dark : fallbackTheme.light
        for rawLine in config.rendered.split(separator: "\n") {
            let parts = rawLine.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespaces)
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            switch key {
            case "background":
                if let c = Self.color(hex: value) { bg = c }
            case "foreground":
                if let c = Self.color(hex: value) { fg = c }
            case "palette":
                let entry = value.split(separator: "=", maxSplits: 1)
                if entry.count == 2,
                   let idx = Int(entry[0].trimmingCharacters(in: .whitespaces)),
                   (0..<16).contains(idx),
                   let c = Self.color(hex: entry[1].trimmingCharacters(in: .whitespaces))
                {
                    ansi[idx] = c
                }
            default:
                break
            }
        }

        if let gridTheme = store.theme {
            if let rgb = gridTheme.background { bg = Self.color(rgb: rgb) }
            if let rgb = gridTheme.foreground { fg = Self.color(rgb: rgb) }
            for (idx, rgb) in gridTheme.palette.prefix(16).enumerated() {
                ansi[idx] = Self.color(rgb: rgb)
            }
        }

        var white: CGFloat = 0
        let bgDark = bg.getWhite(&white, alpha: nil) ? white < 0.5 : isDark
        let resolved = ResolvedPalette(background: bg, foreground: fg, ansi16: ansi, isDark: bgDark)
        cachedPalette = resolved
        return resolved
    }

    private static func color(rgb: CmuxGrid.RGB) -> UIColor {
        UIColor(red: CGFloat(rgb.red) / 255, green: CGFloat(rgb.green) / 255, blue: CGFloat(rgb.blue) / 255, alpha: 1)
    }

    private static func color(hex: String) -> UIColor? {
        guard let rgb = CmuxGrid.RGB(hex: hex) else { return nil }
        return color(rgb: rgb)
    }

    private static let defaultANSI16: [UIColor] = [
        UIColor(red: 0.00, green: 0.00, blue: 0.00, alpha: 1),
        UIColor(red: 0.80, green: 0.24, blue: 0.24, alpha: 1),
        UIColor(red: 0.25, green: 0.72, blue: 0.35, alpha: 1),
        UIColor(red: 0.85, green: 0.68, blue: 0.22, alpha: 1),
        UIColor(red: 0.28, green: 0.54, blue: 0.88, alpha: 1),
        UIColor(red: 0.74, green: 0.36, blue: 0.78, alpha: 1),
        UIColor(red: 0.22, green: 0.72, blue: 0.76, alpha: 1),
        UIColor(red: 0.82, green: 0.82, blue: 0.82, alpha: 1),
        UIColor(red: 0.45, green: 0.45, blue: 0.48, alpha: 1),
        UIColor(red: 0.96, green: 0.42, blue: 0.42, alpha: 1),
        UIColor(red: 0.42, green: 0.88, blue: 0.52, alpha: 1),
        UIColor(red: 0.98, green: 0.84, blue: 0.40, alpha: 1),
        UIColor(red: 0.46, green: 0.70, blue: 0.98, alpha: 1),
        UIColor(red: 0.88, green: 0.54, blue: 0.92, alpha: 1),
        UIColor(red: 0.40, green: 0.88, blue: 0.92, alpha: 1),
        UIColor(red: 1.00, green: 1.00, blue: 1.00, alpha: 1),
    ]
}
