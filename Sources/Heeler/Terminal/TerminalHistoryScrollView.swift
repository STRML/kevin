import CoreText
import GhosttyTerminal
import os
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
    private static let upwardResponseTimeout: CFTimeInterval = 0.450
    private static let livePollScrollbackRows = 240
    private static let remoteSyncDeadbandRows = 2
    private static let remoteSyncRowsPerTick = 3
    private static let remoteSyncMaxTicks = 10
    private static let remoteSyncMaxUpwardLines = 8
    private static let maxStalledRemoteSyncs = 15
    private static let maxStalledDownwardBottomSyncs = 3
    private static let maxStalledUpwardSyncs = 3

    private(set) var store = TerminalRowStore()
    let scrollView = NativeTerminalScrollView()
    private let tileContainer = UIView()
    private let cursorView = UIView()
    private let pinnedTopView = UIImageView()
    private let pinnedBottomView = UIImageView()
    private let findPassiveLayer = CAShapeLayer()
    private let findActiveLayer = CAShapeLayer()
    private let selectionLayer = CAShapeLayer()
    private let pinnedTopFindPassiveLayer = CAShapeLayer()
    private let pinnedTopFindActiveLayer = CAShapeLayer()
    private let pinnedTopSelectionLayer = CAShapeLayer()
    private let pinnedBottomFindPassiveLayer = CAShapeLayer()
    private let pinnedBottomFindActiveLayer = CAShapeLayer()
    private let pinnedBottomSelectionLayer = CAShapeLayer()

    let selectionLongPressGesture = UILongPressGestureRecognizer()
    private(set) var selectionRange: TerminalHistorySelectionRange?
    private(set) var findQuery = ""
    private(set) var findMatches: [TerminalSearchMatch] = []
    private(set) var currentFindMatchIndex: Int?
    private var bodyFindMatchIndices: [Int] = []
    private var pinnedTopFindMatchIndices: [Int] = []
    private var pinnedBottomFindMatchIndices: [Int] = []
    private var selectionIsDragging = false

    private struct ActiveTile {
        let view: UIImageView
        let virtualStart: Int
        let virtualEnd: Int
        let rowStartOffset: CGFloat
        let bitmapContext: OwnedBitmapContext?
        let bitmapKey: TerminalBitmapContextKey
    }

    private static let maxReusableContextsPerSize = 1
    private static let maxReusableContextKeys = 4

    private var activeTiles: [Int: ActiveTile] = [:]
    private var tilePool: [UIImageView] = []
    private var reusableContexts: [TerminalBitmapContextKey: [OwnedBitmapContext]] = [:]
    private var reusableContextLRU: [TerminalBitmapContextKey] = []
    private var pinnedTopContext: (key: TerminalBitmapContextKey, context: OwnedBitmapContext)?
    private var pinnedBottomContext: (key: TerminalBitmapContextKey, context: OwnedBitmapContext)?
    private var tileRenderGeneration: UInt64 = 0
    private var pendingMarginSpecs: [Int: TerminalTileRenderSpec] = [:]
    private var inFlightMarginKeys: [Int: TerminalMarginPrefetchKey] = [:]
    private var marginPrefetchTask: Task<Void, Never>?
    private var marginPrefetchTaskID: UInt64 = 0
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

    private var cachedFonts: TerminalFontSet?
    private var cachedPalette: TerminalResolvedPalette?
    private var pendingLiveGrid: CmuxGrid?
    /// Coalescing window for direct-mode `ingestLive(_:)` bursts (~30 Hz cap).
    /// First and sparse frames past this interval ingest immediately with zero latency.
    var directModeCoalesceInterval: CFTimeInterval = 1.0 / 30.0
    var directModeNow: () -> CFTimeInterval = { CACurrentMediaTime() }
    private var lastDirectIngestAt: CFTimeInterval = -.greatestFiniteMagnitude
    private var directCoalesceTask: Task<Void, Never>?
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
    private var lastRequestedUpwardLines = 0
    private var upwardBatchCap: Int?
    private var observedUpwardRowsPerLine: Double?
    private var needsHiddenGeometrySync = false
    /// Whether the remote rows below the live window were put there by this
    /// view's own upward wheel, so only a downward wheel brings them back.
    private var hasScrolledRemoteUp = false
    /// When true, this view is the primary live renderer for a `cmux` pane:
    /// frames are never deferred, the view stays visible at the live bottom
    /// edge, and a lightweight cursor subview tracks `CmuxGrid.cursor`.
    var isDirectMode = false {
        didSet {
            guard isDirectMode != oldValue else { return }
            if isDirectMode {
                flushPendingLiveGridIfNeeded()
                if !store.isEmpty {
                    showOverlay()
                }
            } else {
                directCoalesceTask?.cancel()
                directCoalesceTask = nil
                lastDirectIngestAt = -.greatestFiniteMagnitude
                stopCursorBlink()
                cursorView.isHidden = true
                updateVisibility()
            }
            onCoverageChanged?()
        }
    }
    override var isHidden: Bool {
        didSet {
            if isHidden != oldValue { onCoverageChanged?() }
        }
    }
    /// Whether this view paints over the whole terminal below it.
    var coversTerminal: Bool { isDirectMode && !isHidden }
    /// Called when ``coversTerminal`` may have changed.
    var onCoverageChanged: (() -> Void)?
    private var lastCursor: CmuxGrid.Cursor?
    private var lastCursorTopRow: Int = 0
    private var lastCursorTopPadding: Int = 0
    private var lastCursorGridRows: Int = 0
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
    /// Called when a tapped URL passes `TerminalLinkPolicy` (`http`/`https` only)
    /// so the host always routes through the confirmation prompt (invariant G8).
    var onOpenLink: ((URL) -> Void)?
    /// Called when a long-press selection finishes and the host should present
    /// the standard Copy edit menu anchored at the given rect in `self` coordinates.
    var onSelectionMenuRequested: ((CGRect) -> Void)?
    /// Called when active selection presence changes (for gesture coordination).
    var onSelectionChanged: ((Bool) -> Void)?
    /// Testable pasteboard sink used by `copySelection()`.
    var copyText: (String) -> Void = { UIPasteboard.general.string = $0 }
    /// Called whenever Find match list or active index updates.
    var onFindStateChanged: ((_ currentIndex: Int?, _ totalCount: Int) -> Void)?

    var hasSelection: Bool { selectionRange != nil }

    var selectedText: String? {
        guard let selectionRange else { return nil }
        let text = store.selectedText(in: selectionRange)
        return text.isEmpty ? nil : text
    }

    var currentFindMatch: TerminalSearchMatch? {
        guard let index = currentFindMatchIndex, findMatches.indices.contains(index) else {
            return nil
        }
        return findMatches[index]
    }

    var findMatchRectsForTesting: [CGRect] {
        var rects: [CGRect] = []
        rects.reserveCapacity(findMatches.count)
        for match in findMatches {
            rects.append(rect(for: match, in: match.region, bodyOffset: 0))
        }
        return rects
    }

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
        if isHidden && needsHiddenGeometrySync { return false }
        return scrollView.contentOffset.y < maxOffsetY - 1.0
    }

    var activeTileCountForTesting: Int { activeTiles.count }

    /// Plain text of the currently visible viewport rows (pinned top, bottom
    /// body viewport rows, and pinned bottom). Used when `isDirectMode` is the
    /// primary renderer instead of reading back from `libghostty`.
    func liveViewportText() -> String? {
        if isDirectMode, pendingLiveGrid != nil {
            flushPendingLiveGridIfNeeded()
        }
        guard !store.isEmpty else { return nil }
        var lines: [String] = []
        lines.reserveCapacity(store.viewportRows > 0 ? store.viewportRows : store.bodyRows.count)
        for row in store.pinnedTopRows { lines.append(row.plainText) }
        let bodyCount = store.bodyRows.count
        let visibleBody = max(0, min(bodyCount, store.visibleBodyRowCount))
        let start = max(0, bodyCount - visibleBody)
        for row in store.bodyRows[start..<bodyCount] { lines.append(row.plainText) }
        for row in store.pinnedBottomRows { lines.append(row.plainText) }
        return lines.joined(separator: "\n")
    }

    /// Maps a point in this view's coordinate space to the visible history rows
    /// and 0-based cell indices, including surrounding body rows so wrapped URLs
    /// and media paths straddling the viewport edge still resolve completely.
    func visibleLinesAndCell(
        at point: CGPoint
    ) -> (lines: [String], row: Int, column: Int, gridColumns: Int)? {
        if isDirectMode, pendingLiveGrid != nil {
            flushPendingLiveGridIfNeeded()
        }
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

        cursorView.isUserInteractionEnabled = false
        cursorView.isHidden = true
        cursorView.layer.zPosition = 10
        tileContainer.addSubview(cursorView)

        Self.configureHighlightLayer(findPassiveLayer, fill: UIColor.systemYellow.withAlphaComponent(0.28), z: 5)
        Self.configureHighlightLayer(findActiveLayer, fill: UIColor.systemOrange.withAlphaComponent(0.62), z: 6)
        Self.configureHighlightLayer(selectionLayer, fill: UIColor.systemBlue.withAlphaComponent(0.32), z: 7)
        tileContainer.layer.addSublayer(findPassiveLayer)
        tileContainer.layer.addSublayer(findActiveLayer)
        tileContainer.layer.addSublayer(selectionLayer)

        for strip in [pinnedTopView, pinnedBottomView] {
            strip.isUserInteractionEnabled = false
            strip.contentMode = .topLeft
            strip.isHidden = true
            addSubview(strip)
        }

        for (passive, active, selection) in [
            (pinnedTopFindPassiveLayer, pinnedTopFindActiveLayer, pinnedTopSelectionLayer),
            (pinnedBottomFindPassiveLayer, pinnedBottomFindActiveLayer, pinnedBottomSelectionLayer),
        ] {
            Self.configureHighlightLayer(passive, fill: UIColor.systemYellow.withAlphaComponent(0.28), z: 12)
            Self.configureHighlightLayer(active, fill: UIColor.systemOrange.withAlphaComponent(0.62), z: 13)
            Self.configureHighlightLayer(selection, fill: UIColor.systemBlue.withAlphaComponent(0.32), z: 14)
            layer.addSublayer(passive)
            layer.addSublayer(active)
            layer.addSublayer(selection)
        }

        selectionLongPressGesture.minimumPressDuration = 0.35
        selectionLongPressGesture.allowableMovement = 10
        selectionLongPressGesture.cancelsTouchesInView = true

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
        directCoalesceTask?.cancel()
        remoteSyncTask?.cancel()
        marginPrefetchTask?.cancel()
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
                layoutCursorView()
            }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutScrollGeometry(keepPinnedToBottom: !isViewingHistory)
        if !isHidden {
            renderVisibleTiles()
            renderPinnedStripsIfNeeded(force: false)
            layoutCursorView()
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
        let clampedCellSize = CGSize(width: max(1, cellSize.width), height: max(1, cellSize.height))
        let fontChanged = self.cellSize != clampedCellSize
            || self.fontSize != fontSize
            || self.fontFamily != fontFamily
        let paletteChanged = self.fallbackTheme != theme
        let visualChanged = self.gridOrigin != gridOrigin || fontChanged || paletteChanged
        let gridSizeChanged = self.localGridSize.columns != max(1, columns)
            || self.localGridSize.rows != max(1, rows)
        self.gridOrigin = gridOrigin
        self.cellSize = clampedCellSize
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
            clearSelection()
            purgeTiles()
            renderedPinnedTop = []
            renderedPinnedBottom = []
            layoutScrollGeometry(keepPinnedToBottom: !isViewingHistory)
            if !isHidden {
                renderVisibleTiles()
                renderPinnedStripsIfNeeded(force: true)
                layoutCursorView()
                updateSelectionOverlay()
                updateFindOverlay()
            }
        }
    }

    /// Fast path for live terminal frames while the history overlay is hidden at
    /// the live bottom edge: avoids 50 Hz `TerminalRowStore.ingest` and
    /// `CATransaction` layout churn on `@MainActor` until the user starts scrolling.
    /// For primary-screen panes, still absorbs deep opening backfills and periodic
    /// scrollback advances so history past the live poll window is never lost.
    func ingestLive(_ grid: CmuxGrid) {
        if !isDirectMode,
           isHidden, !wantsLiveBottom, !awaitingUpwardResponse,
           !isUserDragging, !scrollView.isDragging, !scrollView.isDecelerating
        {
            if grid.activeScreen == .primary, shouldCheckpointPrimaryHistory(for: grid) {
                onWillFlushPendingGrid?()
                let oldTheme = store.theme
                if let previous = pendingLiveGrid,
                   needsPendingPrimaryBridge(previous: previous, incoming: grid)
                {
                    _ = store.ingest(
                        previous,
                        localColumns: localGridSize.columns,
                        localRows: localGridSize.rows)
                }
                _ = store.ingest(
                    grid,
                    localColumns: localGridSize.columns,
                    localRows: localGridSize.rows)
                if store.theme != oldTheme {
                    cachedPalette = nil
                }
                pendingLiveGrid = nil
                needsHiddenGeometrySync = true
                return
            }
            pendingLiveGrid = grid
            return
        }
        if isDirectMode {
            let elapsed = directModeNow() - lastDirectIngestAt
            if let previous = pendingLiveGrid,
               needsPendingPrimaryBridge(previous: previous, incoming: grid)
            {
                ingest(previous)
            }
            if grid.activeScreen == .primary, elapsed < directModeCoalesceInterval {
                pendingLiveGrid = grid
                if directCoalesceTask == nil {
                    let delayNs = UInt64(max(1, ((directModeCoalesceInterval - elapsed) * 1_000_000_000).rounded(.up)))
                    directCoalesceTask = Task { @MainActor [weak self] in
                        guard (try? await Task.sleep(nanoseconds: delayNs)) != nil, let self else { return }
                        self.directCoalesceTask = nil
                        self.flushPendingLiveGridIfNeeded()
                    }
                }
                return
            }
        }
        ingest(grid)
    }

    private func needsPendingPrimaryBridge(previous: CmuxGrid, incoming: CmuxGrid) -> Bool {
        guard incoming.activeScreen == .primary,
              !store.isEmpty,
              store.mode == .primary,
              previous.activeScreen == .primary,
              previous.scrollbackRows > 0,
              let storedTotal = store.historyTotal,
              let incomingTotal = incoming.historyRows,
              incomingTotal > storedTotal
        else { return false }
        return incomingTotal - storedTotal > UInt64(max(0, incoming.scrollbackRows))
    }

    private func shouldCheckpointPrimaryHistory(for grid: CmuxGrid) -> Bool {
        guard grid.isFull, grid.isPaintable, grid.scrollbackRows > 0 else { return false }
        let storedHistoryCount = max(0, store.bodyRows.count - store.viewportRows)
        let needsSeed = store.isEmpty
            || storedHistoryCount == 0
            || store.mode != .primary
            || store.surfaceID != grid.surfaceID
            || store.renderEpoch != grid.renderEpoch
            || store.rowSpaceRevision != grid.rowSpaceRevision
            || (store.historyTotal.map { (grid.historyRows ?? 0) < $0 } ?? true)
        if needsSeed {
            return grid.openingHistory != nil || grid.scrollbackRows >= Self.livePollScrollbackRows / 2
        }
        guard let storedTotal = store.historyTotal,
              let incomingTotal = grid.historyRows,
              incomingTotal > storedTotal
        else { return false }
        let threshold = max(1, UInt64(grid.scrollbackRows / 2))
        return incomingTotal - storedTotal >= threshold
    }

    private func flushPendingLiveGridIfNeeded() {
        directCoalesceTask?.cancel()
        directCoalesceTask = nil
        if let grid = pendingLiveGrid {
            pendingLiveGrid = nil
            needsHiddenGeometrySync = false
            onWillFlushPendingGrid?()
            ingest(grid)
        } else if needsHiddenGeometrySync {
            needsHiddenGeometrySync = false
            onWillFlushPendingGrid?()
            purgeTiles()
            layoutScrollGeometry(keepPinnedToBottom: true)
        }
    }

    func ingest(_ grid: CmuxGrid) {
        directCoalesceTask?.cancel()
        directCoalesceTask = nil
        if isDirectMode {
            lastDirectIngestAt = directModeNow()
        }
        let hadPendingHiddenGeometrySync = needsHiddenGeometrySync
        pendingLiveGrid = nil
        needsHiddenGeometrySync = false
        let previousOffsetY = scrollView.contentOffset.y
        let previousMaxOffsetY = maxOffsetY
        let wasAtPhoneBottom = previousOffsetY >= previousMaxOffsetY - 1.0
        let wasAtBottom = !isViewingHistory
            || (isHidden && hadPendingHiddenGeometrySync
                && !isUserDragging && !scrollView.isDragging && !scrollView.isDecelerating
                && store.distanceFromLiveBottom == 0)
        let preserveHistory = !wasAtBottom
            && !(wantsLiveBottom && wasAtPhoneBottom)
            && !(wasAtPhoneBottom && !isUserDragging && !scrollView.isDragging && !scrollView.isDecelerating)
        let oldTheme = store.theme
        let targetRows = max(1, localGridSize.rows)
        lastCursor = grid.cursor
        lastCursorGridRows = grid.rows
        lastCursorTopRow = CmuxGrid.firstRow(
            gridRows: grid.rows, localRows: targetRows, cursorRow: grid.cursor?.row)
        lastCursorTopPadding = (grid.activeScreen == .alternate && targetRows > grid.rows) ? (targetRows - grid.rows) : 0
        let update = store.ingest(
            grid,
            localColumns: localGridSize.columns,
            localRows: localGridSize.rows,
            preserveHistoryOnUnmatched: preserveHistory)

        if store.theme != oldTheme {
            cachedPalette = nil
            let palette = resolvedPalette()
            if backgroundColor != palette.background {
                backgroundColor = palette.background
            }
            if scrollView.backgroundColor != palette.background {
                scrollView.backgroundColor = palette.background
            }
        }

        let rowHeight = cellSize.height
        let hadPrepended = update.prependedTopRows > 0
        let hadTrimmed = update.trimmedTopRows > 0

        let wasAwaitingUpward = awaitingUpwardResponse
        if update.prependedTopRows > 0 {
            reachedRemoteTop = false
            consecutiveStalledUpwardSyncs = 0
            if wasAwaitingUpward, lastRequestedUpwardLines > 0 {
                let measured = Double(update.prependedTopRows) / Double(lastRequestedUpwardLines)
                if let existing = observedUpwardRowsPerLine {
                    observedUpwardRowsPerLine = max(measured, existing * 0.7 + measured * 0.3)
                } else {
                    observedUpwardRowsPerLine = max(Double(Self.remoteSyncRowsPerTick), measured)
                }
            }
        }
        if update.reset && !update.unmatched {
            observedUpwardRowsPerLine = nil
        }
        let remoteMovedUp = update.prependedTopRows > 0
            || (lastSyncedWindowStart.map { store.liveWindowStart < $0 } ?? false)
        let remoteMovedDown = (lastSyncedWindowStart.map { store.liveWindowStart > $0 } ?? false)
            || (lastSyncedRemoteScrollBack != store.remoteScrollBackLines)
        if awaitingUpwardResponse && update.unmatched {
            awaitingUpwardResponse = false
            if update.reset && lastRequestedUpwardLines > 1 {
                // The upward scroll burst overshot the viewport with no overlapping rows
                // and reset `lastLiveRows`: halve the batch size and retry cleanly.
                lastRemoteScrollAt = 0
                upwardBatchCap = max(1, lastRequestedUpwardLines / 2)
                consecutiveStalledUpwardSyncs = 0
            } else {
                // Either history is preserved (so `lastLiveRows` stayed frozen) or the
                // batch is already 1 line: keep cooldown and count toward `reachedRemoteTop`.
                consecutiveStalledUpwardSyncs += 1
                if consecutiveStalledUpwardSyncs >= Self.maxStalledUpwardSyncs {
                    reachedRemoteTop = true
                    remoteSyncTask?.cancel()
                    remoteSyncTask = nil
                }
            }
            lastRequestedUpwardLines = 0
        } else if awaitingUpwardResponse && (remoteMovedUp || update.reset) {
            awaitingUpwardResponse = false
            lastRequestedUpwardLines = 0
            lastRemoteScrollAt = 0
        } else if !awaitingUpwardResponse && remoteMovedDown {
            lastRemoteScrollAt = 0
        }

        if update.reset || store.theme != oldTheme {
            if update.reset {
                clearSelection()
            }
            purgeTiles()
        } else {
            if hadPrepended || hadTrimmed {
                tileRowOrigin += update.trimmedTopRows - update.prependedTopRows
                adjustSelectionForRowShift(prepended: update.prependedTopRows, trimmed: update.trimmedTopRows)
            }
            if let dirty = update.dirtyRowRange {
                invalidateTiles(forBodyRows: dirty)
            }
        }
        if !findQuery.isEmpty {
            refreshFindMatches(preservingCurrentMatch: !update.reset)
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
        let keepPullOffsetOnUpwardOvershoot =
            update.reset && update.unmatched && wasAwaitingUpward
            && (isUserDragging || scrollView.isDragging || scrollView.isDecelerating)
            && previousOffsetY < 0
        if (update.reset && !keepPullOffsetOnUpwardOvershoot) || settledAtLiveBottom {
            setContentOffsetSilently(CGPoint(x: 0, y: maxOffsetY))
        } else if hadPrepended, wasAwaitingUpward,
                  !isUserDragging, !scrollView.isDragging, !scrollView.isDecelerating,
                  previousMaxOffsetY <= 1.0, previousOffsetY >= -1.0
        {
            // The user flicked up from an initial 0-scrollback alternate screen and released
            // before the Mac replied: reveal the newly prepended older rows instead of shifting
            // the offset all the way back down to the old bottom.
            setContentOffsetSilently(.zero)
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
            if !awaitingUpwardResponse { hasScrolledRemoteUp = false }
        }

        if isDirectMode && isHidden && !store.isEmpty {
            showOverlay()
        }
        updateVisibility()
        if !isHidden {
            renderVisibleTiles()
            renderPinnedStripsIfNeeded(force: update.pinnedBandsChanged || update.reset)
            layoutCursorView()
            updateSelectionOverlay()
            updateFindOverlay()
            syncRemoteScrollIfNeeded()
        } else if wantsLiveBottom && (store.distanceFromLiveBottom > 0 || store.remoteScrollBackLines != nil) {
            syncRemoteScrollIfNeeded()
        }
    }

    func scrollToLiveBottom(animated: Bool = false) {
        cancelRemoteSync()
        stopMomentumIfRunning()
        flushPendingLiveGridIfNeeded()
        guard !store.isEmpty else { return }
        if !scrollView.isDragging {
            isUserDragging = false
        }
        wantsLiveBottom = store.distanceFromLiveBottom > 0 || store.remoteScrollBackLines != nil
        awaitingUpwardResponse = false
        lastRequestedUpwardLines = 0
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
        directCoalesceTask?.cancel()
        directCoalesceTask = nil
        lastDirectIngestAt = -.greatestFiniteMagnitude
        cancelRemoteSync()
        observedUpwardRowsPerLine = nil
        needsHiddenGeometrySync = false
        hasScrolledRemoteUp = false
        isUserDragging = false
        lastDragDirectionDown = false
        wantsLiveBottom = false
        pendingLiveGrid = nil
        store.reset()
        cachedPalette = nil
        purgeTiles()
        renderedPinnedTop = []
        renderedPinnedBottom = []
        pinnedTopView.image = nil
        pinnedTopView.isHidden = true
        pinnedBottomView.image = nil
        pinnedBottomView.isHidden = true
        pinnedTopContext = nil
        pinnedBottomContext = nil
        lastCursor = nil
        lastCursorTopRow = 0
        lastCursorTopPadding = 0
        lastCursorGridRows = 0
        clearSelection()
        clearFind()
        stopCursorBlink()
        cursorView.isHidden = true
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
        lastRequestedUpwardLines = 0
        reachedRemoteTop = false
        lastRequestedUpwardLines = 0
        upwardBatchCap = nil
        lastSyncedWindowStart = nil
        lastSyncedBodyCount = nil
        lastSyncedRemoteScrollBack = nil
    }

    func purgeTiles() {
        tileRenderGeneration &+= 1
        pendingMarginSpecs.removeAll(keepingCapacity: true)
        inFlightMarginKeys.removeAll(keepingCapacity: true)
        marginPrefetchTask?.cancel()
        marginPrefetchTask = nil
        for (_, tile) in activeTiles {
            recycleTile(tile, keepBitmapContext: false)
        }
        activeTiles.removeAll(keepingCapacity: true)
        for view in tilePool { view.removeFromSuperview() }
        tilePool.removeAll()
        reusableContexts.removeAll(keepingCapacity: false)
        reusableContextLRU.removeAll(keepingCapacity: false)
        pinnedTopContext = nil
        pinnedBottomContext = nil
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
        lastRequestedUpwardLines = 0
        reachedRemoteTop = false
        upwardBatchCap = nil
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
            updateFindOverlay()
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

    // MARK: - Selection, Link Tapping & In-Scrollback Find

    private static func configureHighlightLayer(_ layer: CAShapeLayer, fill: UIColor, z: CGFloat) {
        layer.fillColor = fill.cgColor
        layer.strokeColor = nil
        layer.zPosition = z
        layer.actions = ["path": NSNull(), "bounds": NSNull(), "position": NSNull(), "fillColor": NSNull()]
    }

    /// Maps a point in this view's coordinate space to a region and 0-based cell.
    func hitTestCell(
        at point: CGPoint,
        clampingColumn: Bool = false
    ) -> (region: TerminalHistoryRegion, cell: TerminalHistoryCell)? {
        if isDirectMode, pendingLiveGrid != nil {
            flushPendingLiveGridIfNeeded()
        }
        guard !store.isEmpty, cellSize.width > 0, cellSize.height > 0 else { return nil }
        let gridColumns = max(1, store.columns > 0 ? store.columns : localGridSize.columns)
        let rawColumn = Int(floor((point.x - gridOrigin.x) / cellSize.width))
        let column: Int
        if clampingColumn {
            column = min(max(0, rawColumn), gridColumns - 1)
        } else {
            guard rawColumn >= 0, rawColumn < gridColumns else { return nil }
            column = rawColumn
        }

        if !store.pinnedTopRows.isEmpty,
           point.y >= gridOrigin.y,
           point.y < pinnedTopHeight
        {
            let row = Int(floor((point.y - gridOrigin.y) / cellSize.height))
            guard row >= 0, row < store.pinnedTopRows.count else { return nil }
            return (.pinnedTop, TerminalHistoryCell(row: row, column: column))
        }

        if !store.pinnedBottomRows.isEmpty,
           point.y >= pinnedBottomTop,
           point.y < bounds.height
        {
            let row = Int(floor((point.y - pinnedBottomTop) / cellSize.height))
            guard row >= 0, row < store.pinnedBottomRows.count else { return nil }
            return (.pinnedBottom, TerminalHistoryCell(row: row, column: column))
        }

        let body = bodyFrame
        guard !store.bodyRows.isEmpty, clampingColumn || body.contains(point) else { return nil }
        guard body.contains(point) else {
            if point.y < body.minY {
                let topRow = max(0, min(store.bodyRows.count - 1, Int(floor(scrollView.contentOffset.y / cellSize.height))))
                return (.body, TerminalHistoryCell(row: topRow, column: column))
            }
            let bottomRow = max(
                0,
                min(store.bodyRows.count - 1, Int(floor((scrollView.contentOffset.y + body.height - 0.5) / cellSize.height))))
            return (.body, TerminalHistoryCell(row: bottomRow, column: column))
        }
        let contentY = (point.y - body.minY) + scrollView.contentOffset.y
        let bodyRow = Int(floor(contentY / cellSize.height))
        guard bodyRow >= 0, bodyRow < store.bodyRows.count else { return nil }
        return (.body, TerminalHistoryCell(row: bodyRow, column: column))
    }

    /// Resolves a tapped `http`/`https` URL inside visible scrollback rows,
    /// strictly enforcing `TerminalLinkPolicy` (hard invariant G8).
    func webURL(at point: CGPoint) -> URL? {
        guard let hit = visibleLinesAndCell(at: point) else { return nil }
        return TerminalLinkPolicy.url(
            inViewportLines: hit.lines,
            atRow: hit.row,
            column: hit.column,
            gridColumns: hit.gridColumns)
    }

    /// Handles a tap on the history overlay: clears active selection first,
    /// otherwise forwards only `TerminalLinkPolicy`-approved web URLs to
    /// `onOpenLink` (which presents the confirmation prompt, never auto-opening).
    @discardableResult
    func handleTap(at point: CGPoint) -> Bool {
        if hasSelection {
            clearSelection()
            return true
        }
        if let url = webURL(at: point) {
            onOpenLink?(url)
            return true
        }
        return false
    }

    @discardableResult
    func beginSelection(at point: CGPoint) -> Bool {
        guard !isHidden, let hit = hitTestCell(at: point, clampingColumn: false) else {
            return false
        }
        let rows = store.rows(in: hit.region)
        guard rows.indices.contains(hit.cell.row) else { return false }
        let wordRange = rows[hit.cell.row].wordColumnRange(at: hit.cell.column)
        let maxCol = max(0, max(1, store.columns) - 1)
        let startCol = min(max(0, wordRange.lowerBound), maxCol)
        let endCol = min(max(startCol, wordRange.upperBound - 1), maxCol)
        selectionIsDragging = true
        selectionRange = TerminalHistorySelectionRange(
            region: hit.region,
            anchor: TerminalHistoryCell(row: hit.cell.row, column: startCol),
            head: TerminalHistoryCell(row: hit.cell.row, column: endCol))
        updateSelectionOverlay()
        onSelectionChanged?(true)
        return true
    }

    func updateSelection(at point: CGPoint) {
        guard selectionIsDragging, var current = selectionRange else { return }
        let rows = store.rows(in: current.region)
        guard !rows.isEmpty, cellSize.width > 0, cellSize.height > 0 else { return }
        let maxCol = max(0, max(1, store.columns) - 1)
        let col = min(max(0, Int(floor((point.x - gridOrigin.x) / cellSize.width))), maxCol)
        let row: Int
        switch current.region {
        case .pinnedTop:
            row = min(max(0, Int(floor((point.y - gridOrigin.y) / cellSize.height))), rows.count - 1)
        case .pinnedBottom:
            row = min(max(0, Int(floor((point.y - pinnedBottomTop) / cellSize.height))), rows.count - 1)
        case .body:
            let contentY = (point.y - bodyFrame.minY) + scrollView.contentOffset.y
            row = min(max(0, Int(floor(contentY / cellSize.height))), rows.count - 1)
        }
        let nextHead = TerminalHistoryCell(row: row, column: col)
        guard nextHead != current.head else { return }
        current.head = nextHead
        selectionRange = current
        updateSelectionOverlay()
    }

    func endSelection() {
        guard selectionIsDragging else { return }
        selectionIsDragging = false
        guard let selectionRange else { return }
        let rects = selectionRects(for: selectionRange)
        guard let anchor = rects.reduce(CGRect?.none, { acc, rect in
            acc.map { $0.union(rect) } ?? rect
        }) else { return }
        onSelectionMenuRequested?(anchor)
    }

    @discardableResult
    func copySelection() -> String? {
        guard let text = selectedText else { return nil }
        copyText(text)
        clearSelection()
        return text
    }

    func clearSelection() {
        selectionIsDragging = false
        let hadSelection = selectionRange != nil
        selectionRange = nil
        updateSelectionOverlay()
        if hadSelection {
            onSelectionChanged?(false)
        }
    }

    private func adjustSelectionForRowShift(prepended: Int, trimmed: Int) {
        guard var current = selectionRange, current.region == .body else { return }
        let delta = prepended - trimmed
        guard delta != 0 else { return }
        let count = store.bodyRows.count
        let newAnchorRow = current.anchor.row + delta
        let newHeadRow = current.head.row + delta
        guard (0..<count).contains(newAnchorRow), (0..<count).contains(newHeadRow) else {
            clearSelection()
            return
        }
        current.anchor.row = newAnchorRow
        current.head.row = newHeadRow
        selectionRange = current
    }

    /// Selection highlight rectangles in this view's coordinate space.
    func selectionRects(for range: TerminalHistorySelectionRange) -> [CGRect] {
        let rows = store.rows(in: range.region)
        guard !rows.isEmpty, cellSize.width > 0, cellSize.height > 0 else { return [] }
        let start = range.start
        let end = range.end
        guard start.row >= 0, start.row < rows.count else { return [] }
        let lastRow = min(rows.count - 1, max(start.row, end.row))
        let maxCol = max(1, store.columns > 0 ? store.columns : localGridSize.columns)
        let originY: CGFloat
        switch range.region {
        case .pinnedTop: originY = gridOrigin.y
        case .pinnedBottom: originY = pinnedBottomTop
        case .body: originY = bodyFrame.minY - scrollView.contentOffset.y
        }
        var rects: [CGRect] = []
        rects.reserveCapacity(lastRow - start.row + 1)
        for rowIdx in start.row...lastRow {
            let low = rowIdx == start.row ? max(0, min(maxCol - 1, start.column)) : 0
            let high = rowIdx == lastRow ? max(low + 1, min(maxCol, end.column + 1)) : maxCol
            rects.append(CGRect(
                x: gridOrigin.x + CGFloat(low) * cellSize.width,
                y: originY + CGFloat(rowIdx) * cellSize.height,
                width: CGFloat(high - low) * cellSize.width,
                height: cellSize.height))
        }
        return rects
    }

    private func updateSelectionOverlay() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        guard let range = selectionRange, !isHidden, cellSize.width > 0, cellSize.height > 0 else {
            selectionLayer.path = nil
            pinnedTopSelectionLayer.path = nil
            pinnedBottomSelectionLayer.path = nil
            return
        }
        let rows = store.rows(in: range.region)
        guard !rows.isEmpty else {
            selectionLayer.path = nil
            pinnedTopSelectionLayer.path = nil
            pinnedBottomSelectionLayer.path = nil
            return
        }
        let start = range.start
        let end = range.end
        let lastRow = min(rows.count - 1, max(start.row, end.row))
        let maxCol = max(1, store.columns > 0 ? store.columns : localGridSize.columns)
        let path = CGMutablePath()
        let baseY: CGFloat = switch range.region {
        case .pinnedTop: gridOrigin.y
        case .pinnedBottom: pinnedBottomTop
        case .body: 0
        }
        for rowIdx in max(0, start.row)...lastRow {
            let low = rowIdx == start.row ? max(0, min(maxCol - 1, start.column)) : 0
            let high = rowIdx == lastRow ? max(low + 1, min(maxCol, end.column + 1)) : maxCol
            path.addRect(CGRect(
                x: gridOrigin.x + CGFloat(low) * cellSize.width,
                y: baseY + CGFloat(rowIdx) * cellSize.height,
                width: CGFloat(high - low) * cellSize.width,
                height: cellSize.height))
        }
        selectionLayer.path = range.region == .body ? path : nil
        pinnedTopSelectionLayer.path = range.region == .pinnedTop ? path : nil
        pinnedBottomSelectionLayer.path = range.region == .pinnedBottom ? path : nil
    }

    /// Runs a case-insensitive search over `store` and jumps to the newest
    /// match at or above the current viewport bottom (wrapping to the last match).
    @discardableResult
    func find(_ query: String, scrollToMatch: Bool = true, animated: Bool = true) -> Int {
        flushPendingLiveGridIfNeeded()
        findQuery = query
        guard !query.isEmpty else {
            clearFind()
            return 0
        }
        rebuildFindMatches()
        guard !findMatches.isEmpty else {
            currentFindMatchIndex = nil
            updateFindOverlay()
            onFindStateChanged?(nil, 0)
            return 0
        }
        let visibleBottomRow = cellSize.height > 0
            ? Int(floor((scrollView.contentOffset.y + scrollView.bounds.height) / cellSize.height))
            : store.bodyRows.count
        let initialIndex = findMatches.lastIndex { match in
            match.region != .body || match.row <= visibleBottomRow
        } ?? (findMatches.count - 1)
        currentFindMatchIndex = initialIndex
        if scrollToMatch {
            self.scrollToMatch(at: initialIndex, animated: animated)
        } else {
            updateFindOverlay()
        }
        onFindStateChanged?(initialIndex, findMatches.count)
        return findMatches.count
    }

    @discardableResult
    func findNext(animated: Bool = true) -> TerminalSearchMatch? {
        guard !findMatches.isEmpty else { return nil }
        let next = ((currentFindMatchIndex ?? -1) + 1) % findMatches.count
        currentFindMatchIndex = next
        scrollToMatch(at: next, animated: animated)
        onFindStateChanged?(next, findMatches.count)
        return findMatches[next]
    }

    @discardableResult
    func findPrevious(animated: Bool = true) -> TerminalSearchMatch? {
        guard !findMatches.isEmpty else { return nil }
        let prev = ((currentFindMatchIndex ?? 0) - 1 + findMatches.count) % findMatches.count
        currentFindMatchIndex = prev
        scrollToMatch(at: prev, animated: animated)
        onFindStateChanged?(prev, findMatches.count)
        return findMatches[prev]
    }

    func clearFind() {
        let hadState = !findQuery.isEmpty || !findMatches.isEmpty || currentFindMatchIndex != nil
        findQuery = ""
        findMatches = []
        bodyFindMatchIndices = []
        pinnedTopFindMatchIndices = []
        pinnedBottomFindMatchIndices = []
        currentFindMatchIndex = nil
        updateFindOverlay()
        if hadState {
            onFindStateChanged?(nil, 0)
        }
    }

    func scrollToMatch(at index: Int, animated: Bool = true) {
        guard findMatches.indices.contains(index) else { return }
        let match = findMatches[index]
        guard !store.isEmpty else { return }
        wantsLiveBottom = false
        showOverlay()
        if match.region == .body, cellSize.height > 0 {
            let matchY = CGFloat(match.row) * cellSize.height
            let targetY = matchY - max(0, (scrollView.bounds.height - cellSize.height) / 2)
            let clampedY = min(max(0, targetY), maxOffsetY)
            if animated {
                scrollView.setContentOffset(CGPoint(x: 0, y: clampedY), animated: true)
            } else {
                setContentOffsetSilently(CGPoint(x: 0, y: clampedY))
                renderVisibleTiles()
                updateVisibility()
            }
        }
        updateFindOverlay()
    }

    private func refreshFindMatches(preservingCurrentMatch: Bool) {
        let previous = preservingCurrentMatch ? currentFindMatch : nil
        rebuildFindMatches()
        if findMatches.isEmpty {
            currentFindMatchIndex = nil
        } else if let previous, let exact = findMatches.firstIndex(of: previous) {
            currentFindMatchIndex = exact
        } else if let currentFindMatchIndex {
            self.currentFindMatchIndex = min(currentFindMatchIndex, findMatches.count - 1)
        } else {
            currentFindMatchIndex = findMatches.count - 1
        }
        onFindStateChanged?(currentFindMatchIndex, findMatches.count)
    }

    private func rebuildFindMatches() {
        findMatches = store.search(query: findQuery)
        bodyFindMatchIndices = []
        pinnedTopFindMatchIndices = []
        pinnedBottomFindMatchIndices = []
        for (idx, match) in findMatches.enumerated() {
            switch match.region {
            case .pinnedTop: pinnedTopFindMatchIndices.append(idx)
            case .body: bodyFindMatchIndices.append(idx)
            case .pinnedBottom: pinnedBottomFindMatchIndices.append(idx)
            }
        }
    }

    private func rect(for match: TerminalSearchMatch, in region: TerminalHistoryRegion, bodyOffset: CGFloat) -> CGRect {
        let originY: CGFloat = switch region {
        case .pinnedTop: gridOrigin.y
        case .pinnedBottom: pinnedBottomTop
        case .body: bodyOffset
        }
        return CGRect(
            x: gridOrigin.x + CGFloat(match.columnRange.lowerBound) * cellSize.width,
            y: originY + CGFloat(match.row) * cellSize.height,
            width: CGFloat(match.columnRange.count) * cellSize.width,
            height: cellSize.height)
    }

    /// Binary-searches sorted body matches to emit CoreAnimation paths solely
    /// for matches intersecting the visible scroll viewport (O(log N + visible)).
    private func updateFindOverlay() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        guard !isHidden, !findMatches.isEmpty, cellSize.width > 0, cellSize.height > 0 else {
            findPassiveLayer.path = nil
            findActiveLayer.path = nil
            pinnedTopFindPassiveLayer.path = nil
            pinnedTopFindActiveLayer.path = nil
            pinnedBottomFindPassiveLayer.path = nil
            pinnedBottomFindActiveLayer.path = nil
            return
        }

        let topVisibleRow = max(0, Int(floor(scrollView.contentOffset.y / cellSize.height)) - 1)
        let bottomVisibleRow = max(
            topVisibleRow,
            Int(ceil((scrollView.contentOffset.y + scrollView.bounds.height) / cellSize.height)) + 1)

        var low = 0
        var high = bodyFindMatchIndices.count
        while low < high {
            let mid = (low + high) / 2
            if findMatches[bodyFindMatchIndices[mid]].row < topVisibleRow {
                low = mid + 1
            } else {
                high = mid
            }
        }

        let bodyPassive = CGMutablePath()
        let bodyActive = CGMutablePath()
        var idx = low
        while idx < bodyFindMatchIndices.count {
            let matchIndex = bodyFindMatchIndices[idx]
            let match = findMatches[matchIndex]
            if match.row > bottomVisibleRow { break }
            let box = rect(for: match, in: .body, bodyOffset: 0)
            if matchIndex == currentFindMatchIndex {
                bodyActive.addRect(box)
            } else {
                bodyPassive.addRect(box)
            }
            idx += 1
        }
        findPassiveLayer.path = bodyPassive
        findActiveLayer.path = bodyActive

        func fillPinned(_ indices: [Int], region: TerminalHistoryRegion, passiveLayer: CAShapeLayer, activeLayer: CAShapeLayer) {
            let passive = CGMutablePath()
            let active = CGMutablePath()
            for matchIndex in indices {
                let box = rect(for: findMatches[matchIndex], in: region, bodyOffset: 0)
                if matchIndex == currentFindMatchIndex {
                    active.addRect(box)
                } else {
                    passive.addRect(box)
                }
            }
            passiveLayer.path = passive
            activeLayer.path = active
        }
        fillPinned(
            pinnedTopFindMatchIndices, region: .pinnedTop,
            passiveLayer: pinnedTopFindPassiveLayer, activeLayer: pinnedTopFindActiveLayer)
        fillPinned(
            pinnedBottomFindMatchIndices, region: .pinnedBottom,
            passiveLayer: pinnedBottomFindPassiveLayer, activeLayer: pinnedBottomFindActiveLayer)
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
        if selectionRange != nil { updateSelectionOverlay() }
        if !findMatches.isEmpty { updateFindOverlay() }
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
            layoutCursorView()
            updateSelectionOverlay()
            updateFindOverlay()
        }
        notifyViewingHistoryIfChanged()
    }

    private func updateVisibility() {
        let remoteStillScrolledBack = wantsLiveBottom && store.remoteScrollBackLines != nil
        let atLiveBottom = !store.isEmpty
            && !isUserDragging
            && !scrollView.isDragging
            && !scrollView.isDecelerating
            && !awaitingUpwardResponse
            && store.distanceFromLiveBottom == 0
            && !remoteStillScrolledBack
            && scrollView.contentOffset.y >= maxOffsetY - 1.0
        if atLiveBottom {
            cancelRemoteSync()
            if !isDirectMode && !isHidden {
                clearSelection()
                isHidden = true
                purgeTiles()
            }
        }
        notifyViewingHistoryIfChanged()
    }

    // MARK: - Direct-Mode Cursor Overlay

    private func layoutCursorView() {
        guard isDirectMode,
              !isHidden,
              !store.isEmpty,
              let cursor = lastCursor,
              cursor.visible,
              store.distanceFromLiveBottom == 0,
              cellSize.width > 0,
              cellSize.height > 0
        else {
            stopCursorBlink()
            cursorView.isHidden = true
            return
        }
        let targetCols = max(1, localGridSize.columns)
        let targetRows = max(1, localGridSize.rows)
        let localRow = cursor.row - lastCursorTopRow + lastCursorTopPadding
        guard (0..<targetCols).contains(cursor.column),
              (0..<targetRows).contains(localRow),
              cursor.row < lastCursorGridRows
        else {
            stopCursorBlink()
            cursorView.isHidden = true
            return
        }
        let bodyLocalRow = localRow - store.pinnedTopRows.count
        guard bodyLocalRow >= 0, bodyLocalRow < store.visibleBodyRowCount else {
            stopCursorBlink()
            cursorView.isHidden = true
            return
        }
        let liveStartInBody = max(0, store.bodyRows.count - store.visibleBodyRowCount)
        let rowY = CGFloat(liveStartInBody + bodyLocalRow) * cellSize.height
        let cellX = gridOrigin.x + CGFloat(cursor.column) * cellSize.width
        let palette = resolvedPalette()
        let tint = UIColor(cgColor: palette.foregroundCG).withAlphaComponent(cursor.shape == .block ? 0.55 : 0.9)

        switch cursor.shape {
        case .block:
            cursorView.frame = CGRect(x: cellX, y: rowY, width: cellSize.width, height: cellSize.height)
            cursorView.backgroundColor = tint
            cursorView.layer.borderWidth = 0
            cursorView.layer.borderColor = nil
        case .blockHollow:
            cursorView.frame = CGRect(x: cellX, y: rowY, width: cellSize.width, height: cellSize.height)
            cursorView.backgroundColor = .clear
            cursorView.layer.borderWidth = 1.0
            cursorView.layer.borderColor = tint.cgColor
        case .bar:
            let barW = max(1.5, min(2.5, cellSize.width * 0.2))
            cursorView.frame = CGRect(x: cellX, y: rowY, width: barW, height: cellSize.height)
            cursorView.backgroundColor = tint
            cursorView.layer.borderWidth = 0
            cursorView.layer.borderColor = nil
        case .underline:
            let lineH = max(1.5, min(3.0, cellSize.height * 0.15))
            cursorView.frame = CGRect(
                x: cellX, y: rowY + cellSize.height - lineH, width: cellSize.width, height: lineH)
            cursorView.backgroundColor = tint
            cursorView.layer.borderWidth = 0
            cursorView.layer.borderColor = nil
        }
        cursorView.isHidden = false
        tileContainer.bringSubviewToFront(cursorView)

        if cursor.blinking {
            if cursorView.layer.animation(forKey: "cmuxCursorBlink") == nil {
                let blink = CABasicAnimation(keyPath: "opacity")
                blink.fromValue = 1.0
                blink.toValue = 0.15
                blink.duration = 0.55
                blink.autoreverses = true
                blink.repeatCount = .infinity
                blink.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                cursorView.layer.add(blink, forKey: "cmuxCursorBlink")
            }
        } else {
            stopCursorBlink()
        }
    }

    private func stopCursorBlink() {
        cursorView.layer.removeAnimation(forKey: "cmuxCursorBlink")
        cursorView.layer.opacity = 1.0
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
        let body = max(4, store.estimatedScrollableBodyRowCount)
        let maxSafeRows = max(Double(Self.remoteSyncRowsPerTick), Double(body) * 0.55)
        let rowsPerLine = max(Double(Self.remoteSyncRowsPerTick), observedUpwardRowsPerLine ?? Double(Self.remoteSyncRowsPerTick))
        let maxSafeLines = max(1, Int(floor(maxSafeRows / rowsPerLine)))
        let capped = upwardBatchCap.map { min(maxSafeLines, $0) } ?? maxSafeLines
        return min(Self.remoteSyncMaxUpwardLines, capped)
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
            if awaitingUpwardResponse {
                let elapsed = CACurrentMediaTime() - lastRemoteScrollAt
                if elapsed < Self.upwardResponseTimeout {
                    let remainingMs = max(10, Int(ceil((Self.upwardResponseTimeout - elapsed) * 1000)))
                    scheduleRemoteSyncFollowUp(after: .milliseconds(remainingMs))
                    return
                }
            }
            let timedOut = awaitingUpwardResponse
            awaitingUpwardResponse = false
            lastRequestedUpwardLines = 0
            remoteSyncTask?.cancel()
            remoteSyncTask = nil
            consecutiveStalledSyncs = 0
            if timedOut {
                updateVisibility()
            }
            return
        }

        if !request.older {
            awaitingUpwardResponse = false
        }

        let downwardBottomStallLimit = (!request.older && atPhoneBottom && store.remoteScrollBackLines == nil)
            ? Self.maxStalledDownwardBottomSyncs
            : Self.maxStalledRemoteSyncs
        let hasStalled = lastSyncedWindowStart == store.liveWindowStart
            && lastSyncedBodyCount == store.bodyRows.count
            && lastSyncedRemoteScrollBack == store.remoteScrollBackLines
            && consecutiveStalledSyncs >= downwardBottomStallLimit
        if !isActivelyMoving, hasStalled || (!request.older && atPhoneBottom && isGridMismatchDrift) {
            if !request.older && atPhoneBottom && (store.distanceFromLiveBottom > 0 || store.remoteScrollBackLines != nil) {
                let staleDistance = store.distanceFromLiveBottom
                let staleRemoteScrollBack = store.remoteScrollBackLines
                let preSnapBodyRows = store.bodyRows.count
                let preSnapWindowStart = store.liveWindowStart
                let snap = store.snapToLiveBottom()
                AppLog.event(
                    .info, .terminal, "Snapped stalled native scroll overlay back to live bottom",
                    fields: [
                        "staleDistance": "\(staleDistance)",
                        "staleRemoteScrollBack": "\(staleRemoteScrollBack ?? 0)",
                        "preSnapBodyRows": "\(preSnapBodyRows)",
                        "preSnapWindowStart": "\(preSnapWindowStart)",
                        "localRows": "\(localGridSize.rows)",
                        "gridRows": "\(lastCursorGridRows)",
                        "pinnedTop": "\(store.pinnedTopRows.count)",
                        "pinnedBottom": "\(store.pinnedBottomRows.count)",
                    ])
                if let dirty = snap.dirtyRowRange {
                    invalidateTiles(forBodyRows: dirty)
                }
                layoutScrollGeometry(keepPinnedToBottom: true)
                if !findQuery.isEmpty {
                    refreshFindMatches(preservingCurrentMatch: true)
                }
            }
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
                    updateVisibility()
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
            hasScrolledRemoteUp = true
            lastRequestedUpwardLines = request.lines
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

    /// Rows below the live window that come only from a server grid still at
    /// another height than this view. No wheel can clear them.
    private var isGridMismatchDrift: Bool {
        guard lastCursorGridRows > 0, !hasScrolledRemoteUp, store.remoteScrollBackLines == nil else { return false }
        let drift = store.distanceFromLiveBottom
        return drift > 0 && drift <= abs(localGridSize.rows - lastCursorGridRows)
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

    private func dequeueTileView() -> UIImageView {
        if let pooled = tilePool.popLast() {
            return pooled
        }
        let iv = UIImageView()
        iv.isUserInteractionEnabled = false
        iv.contentMode = .topLeft
        tileContainer.addSubview(iv)
        return iv
    }

    private func touchReusableContextKey(_ key: TerminalBitmapContextKey) {
        if reusableContextLRU.last != key {
            reusableContextLRU.removeAll { $0 == key }
            reusableContextLRU.append(key)
        }
    }

    private func borrowReusableContext(for key: TerminalBitmapContextKey) -> OwnedBitmapContext? {
        guard var bucket = reusableContexts[key], !bucket.isEmpty else {
            return nil
        }
        let ctx = bucket.removeLast()
        if bucket.isEmpty {
            reusableContexts.removeValue(forKey: key)
            reusableContextLRU.removeAll { $0 == key }
        } else {
            reusableContexts[key] = bucket
        }
        return ctx
    }

    private func returnReusableContext(_ context: OwnedBitmapContext, for key: TerminalBitmapContextKey) {
        if reusableContexts[key] == nil {
            while reusableContexts.count >= Self.maxReusableContextKeys,
                  !reusableContextLRU.isEmpty
            {
                let oldest = reusableContextLRU.removeFirst()
                reusableContexts.removeValue(forKey: oldest)
            }
        }
        var bucket = reusableContexts[key] ?? []
        if bucket.count < Self.maxReusableContextsPerSize {
            bucket.append(context)
            reusableContexts[key] = bucket
        }
        touchReusableContextKey(key)
    }

    private func recycleTile(_ tile: ActiveTile, keepBitmapContext: Bool) {
        tile.view.image = nil
        tile.view.isHidden = true
        tilePool.append(tile.view)
        if keepBitmapContext, let bitmapContext = tile.bitmapContext {
            returnReusableContext(bitmapContext, for: tile.bitmapKey)
        }
    }

    private func currentTileWindows() -> (strict: ClosedRange<Int>, needed: ClosedRange<Int>)? {
        let rowCount = store.bodyRows.count
        guard rowCount > 0, scrollView.bounds.width > 0, cellSize.height > 0 else {
            return nil
        }
        let visibleTop = max(0, scrollView.contentOffset.y)
        let visibleBottom = max(visibleTop, scrollView.contentOffset.y + scrollView.bounds.height)

        let strictFirstBodyRow = max(0, min(rowCount - 1, Int(floor(visibleTop / cellSize.height))))
        let strictLastBodyRow = max(
            strictFirstBodyRow,
            min(rowCount - 1, Int(floor(max(visibleTop, visibleBottom - 0.5) / cellSize.height))))
        let strictFirstTile = Self.floorDiv(strictFirstBodyRow + tileRowOrigin, Self.rowsPerTile)
        let strictLastTile = Self.floorDiv(strictLastBodyRow + tileRowOrigin, Self.rowsPerTile)

        let firstVisibleBodyRow = max(
            0,
            min(rowCount - 1, Int(floor(visibleTop / cellSize.height)) - Self.rowsPerTile))
        let lastVisibleBodyRow = min(
            rowCount - 1,
            max(firstVisibleBodyRow, Int(floor(visibleBottom / cellSize.height)) + Self.rowsPerTile))
        let firstTile = Self.floorDiv(firstVisibleBodyRow + tileRowOrigin, Self.rowsPerTile)
        let lastTile = Self.floorDiv(lastVisibleBodyRow + tileRowOrigin, Self.rowsPerTile)

        return (strict: strictFirstTile...strictLastTile, needed: firstTile...lastTile)
    }

    private func invalidateTiles(forBodyRows rowRange: Range<Int>) {
        guard !rowRange.isEmpty else { return }
        let firstTile = Self.floorDiv(rowRange.lowerBound + tileRowOrigin, Self.rowsPerTile)
        let lastTile = Self.floorDiv(rowRange.upperBound - 1 + tileRowOrigin, Self.rowsPerTile)
        for index in firstTile...lastTile {
            pendingMarginSpecs.removeValue(forKey: index)
            inFlightMarginKeys.removeValue(forKey: index)
            if let tile = activeTiles.removeValue(forKey: index) {
                recycleTile(tile, keepBitmapContext: true)
            }
        }
    }

    private func renderVisibleTiles() {
        guard let windows = currentTileWindows() else {
            purgeTiles()
            return
        }
        let rowCount = store.bodyRows.count
        let strictNeeded = windows.strict
        let needed = windows.needed

        // Recycle tiles outside the visible + 1-tile margin window.
        let staleKeys = activeTiles.keys.filter { !needed.contains($0) }
        for key in staleKeys {
            if let tile = activeTiles.removeValue(forKey: key) {
                recycleTile(tile, keepBitmapContext: true)
            }
        }
        if !pendingMarginSpecs.isEmpty {
            let stalePending = pendingMarginSpecs.keys.filter { !needed.contains($0) }
            for key in stalePending {
                pendingMarginSpecs.removeValue(forKey: key)
            }
        }
        if !inFlightMarginKeys.isEmpty {
            let staleInFlight = inFlightMarginKeys.keys.filter { !needed.contains($0) }
            for key in staleInFlight {
                inFlightMarginKeys.removeValue(forKey: key)
            }
        }

        let palette = resolvedPalette()
        let fonts = resolvedFonts()
        let scale = renderScale
        lastRenderScale = scale
        let width = ceil(scrollView.bounds.width * scale) / scale
        let widthHalfPt = Int((width * 2).rounded())
        var enqueuedMargin = false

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
                pendingMarginSpecs.removeValue(forKey: tileIndex)
                continue
            }

            let bitmapKey = TerminalBitmapContextKey(
                width: max(1, Int((width * scale).rounded())),
                height: max(1, Int((height * scale).rounded())))

            if strictNeeded.contains(tileIndex) {
                pendingMarginSpecs.removeValue(forKey: tileIndex)
                inFlightMarginKeys.removeValue(forKey: tileIndex)
                if let replaced = activeTiles.removeValue(forKey: tileIndex) {
                    recycleTile(replaced, keepBitmapContext: true)
                }

                let borrowed = borrowReusableContext(for: bitmapKey)
                let rows = store.bodyRows[startRow..<endRow]
                let rendered = TerminalTileRasterizer.rasterizeRows(
                    rows,
                    width: width,
                    height: height,
                    topPadding: rowStartOffset,
                    scale: scale,
                    cellSize: cellSize,
                    gridOrigin: gridOrigin,
                    palette: palette,
                    fonts: fonts,
                    reusing: borrowed)
                let image = rendered.map { UIImage(cgImage: $0.cgImage, scale: scale, orientation: .up) } ?? UIImage()
                let view = dequeueTileView()
                view.image = image
                view.frame = CGRect(x: 0, y: snappedTop, width: width, height: height)
                view.isHidden = false
                activeTiles[tileIndex] = ActiveTile(
                    view: view,
                    virtualStart: virtualStart,
                    virtualEnd: virtualEnd,
                    rowStartOffset: rowStartOffset,
                    bitmapContext: rendered?.context,
                    bitmapKey: bitmapKey)
            } else {
                let prefetchKey = TerminalMarginPrefetchKey(
                    generation: tileRenderGeneration,
                    tileIndex: tileIndex,
                    virtualStart: virtualStart,
                    virtualEnd: virtualEnd,
                    widthHalfPt: widthHalfPt,
                    heightHalfPt: Int((height * 2).rounded()),
                    topPaddingHalfPx: Int((rowStartOffset * scale * 2).rounded()))
                if inFlightMarginKeys[tileIndex] == prefetchKey {
                    continue
                }
                if pendingMarginSpecs[tileIndex]?.prefetchKey == prefetchKey {
                    continue
                }
                pendingMarginSpecs[tileIndex] = TerminalTileRenderSpec(
                    generation: tileRenderGeneration,
                    tileIndex: tileIndex,
                    virtualStart: virtualStart,
                    virtualEnd: virtualEnd,
                    width: width,
                    height: height,
                    topPadding: rowStartOffset,
                    scale: scale,
                    cellSize: cellSize,
                    gridOrigin: gridOrigin,
                    rows: Array(store.bodyRows[startRow..<endRow]),
                    palette: palette,
                    fonts: fonts,
                    bitmapKey: bitmapKey,
                    prefetchKey: prefetchKey)
                enqueuedMargin = true
            }
        }

        if enqueuedMargin {
            scheduleMarginPrefetchDrainIfNeeded()
        }
    }

    private func scheduleMarginPrefetchDrainIfNeeded() {
        guard marginPrefetchTask == nil, !pendingMarginSpecs.isEmpty, !isHidden else { return }
        marginPrefetchTaskID &+= 1
        let taskID = marginPrefetchTaskID
        marginPrefetchTask = Task { @MainActor [weak self] in
            await self?.drainMarginPrefetches(taskID: taskID)
        }
    }

    private func drainMarginPrefetches(taskID: UInt64) async {
        defer {
            if marginPrefetchTaskID == taskID {
                marginPrefetchTask = nil
            }
        }
        while !Task.isCancelled, !isHidden, !pendingMarginSpecs.isEmpty {
            guard let nextTileIndex = pendingMarginSpecs.keys.min(),
                  let spec = pendingMarginSpecs.removeValue(forKey: nextTileIndex)
            else { break }

            guard spec.generation == tileRenderGeneration else { continue }
            guard let windows = currentTileWindows(), windows.needed.contains(spec.tileIndex) else { continue }

            if let existing = activeTiles[spec.tileIndex],
               existing.virtualStart == spec.virtualStart,
               existing.virtualEnd == spec.virtualEnd,
               abs(existing.rowStartOffset - spec.topPadding) < (0.5 / spec.scale),
               abs(existing.view.frame.width - spec.width) < 0.01,
               abs(existing.view.frame.height - spec.height) < 0.01
            {
                continue
            }

            inFlightMarginKeys[spec.tileIndex] = spec.prefetchKey
            let borrowed = borrowReusableContext(for: spec.bitmapKey)

            let rendered = await Task.detached(priority: .userInitiated) { () -> TerminalTileRenderResult? in
                guard !Task.isCancelled else { return nil }
                guard let out = TerminalTileRasterizer.rasterizeRows(
                    spec.rows,
                    width: spec.width,
                    height: spec.height,
                    topPadding: spec.topPadding,
                    scale: spec.scale,
                    cellSize: spec.cellSize,
                    gridOrigin: spec.gridOrigin,
                    palette: spec.palette,
                    fonts: spec.fonts,
                    reusing: borrowed)
                else { return nil }
                return TerminalTileRenderResult(spec: spec, cgImage: out.cgImage, bitmapContext: out.context)
            }.value

            let stillValid = (inFlightMarginKeys[spec.tileIndex] == spec.prefetchKey)
            if stillValid {
                inFlightMarginKeys.removeValue(forKey: spec.tileIndex)
            }

            guard let rendered else { continue }

            guard stillValid,
                  !Task.isCancelled,
                  !isHidden,
                  tileRenderGeneration == spec.generation,
                  let currentWindows = currentTileWindows(),
                  currentWindows.needed.contains(spec.tileIndex),
                  spec.virtualStart >= tileRowOrigin,
                  spec.virtualEnd <= tileRowOrigin + store.bodyRows.count
            else {
                if !isHidden, tileRenderGeneration == spec.generation {
                    returnReusableContext(rendered.bitmapContext, for: spec.bitmapKey)
                }
                continue
            }

            let startRow = spec.virtualStart - tileRowOrigin
            let exactTop = CGFloat(startRow) * cellSize.height
            let snappedTop = floor(exactTop * spec.scale) / spec.scale
            let currentRowStartOffset = exactTop - snappedTop
            guard abs(currentRowStartOffset - spec.topPadding) < (0.5 / spec.scale) else {
                returnReusableContext(rendered.bitmapContext, for: spec.bitmapKey)
                continue
            }

            if let existing = activeTiles[spec.tileIndex],
               existing.virtualStart == spec.virtualStart,
               existing.virtualEnd == spec.virtualEnd,
               abs(existing.rowStartOffset - currentRowStartOffset) < (0.5 / spec.scale),
               abs(existing.view.frame.width - spec.width) < 0.01,
               abs(existing.view.frame.height - spec.height) < 0.01
            {
                returnReusableContext(rendered.bitmapContext, for: spec.bitmapKey)
                continue
            }

            if let replaced = activeTiles.removeValue(forKey: spec.tileIndex) {
                recycleTile(replaced, keepBitmapContext: true)
            }
            let view = dequeueTileView()
            view.image = UIImage(cgImage: rendered.cgImage, scale: spec.scale, orientation: .up)
            view.frame = CGRect(x: 0, y: snappedTop, width: spec.width, height: spec.height)
            view.isHidden = false
            activeTiles[spec.tileIndex] = ActiveTile(
                view: view,
                virtualStart: spec.virtualStart,
                virtualEnd: spec.virtualEnd,
                rowStartOffset: currentRowStartOffset,
                bitmapContext: rendered.bitmapContext,
                bitmapKey: spec.bitmapKey)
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
            pinnedTopContext = nil
            renderedPinnedTop = []
        } else if force || store.pinnedTopRows != renderedPinnedTop {
            let height = ceil(pinnedTopHeight * scale) / scale
            if snappedWidth > 0, height > 0 {
                let key = TerminalBitmapContextKey(
                    width: max(1, Int((snappedWidth * scale).rounded())),
                    height: max(1, Int((height * scale).rounded())))
                pinnedTopView.image = nil
                let reused = pinnedTopContext?.key == key ? pinnedTopContext?.context : nil
                let rendered = TerminalTileRasterizer.rasterizeRows(
                    store.pinnedTopRows,
                    width: snappedWidth,
                    height: height,
                    topPadding: gridOrigin.y,
                    scale: scale,
                    cellSize: cellSize,
                    gridOrigin: gridOrigin,
                    palette: palette,
                    fonts: fonts,
                    reusing: reused)
                pinnedTopContext = rendered.map { (key, $0.context) }
                pinnedTopView.image = rendered.map { UIImage(cgImage: $0.cgImage, scale: scale, orientation: .up) }
                pinnedTopView.frame = CGRect(x: 0, y: 0, width: snappedWidth, height: height)
                pinnedTopView.isHidden = false
                renderedPinnedTop = store.pinnedTopRows
            }
        }

        if store.pinnedBottomRows.isEmpty {
            pinnedBottomView.isHidden = true
            pinnedBottomView.image = nil
            pinnedBottomContext = nil
            renderedPinnedBottom = []
        } else if force || store.pinnedBottomRows != renderedPinnedBottom {
            let snappedTop = floor(pinnedBottomTop * scale) / scale
            let height = ceil((bounds.height - snappedTop) * scale) / scale
            if snappedWidth > 0, height > 0 {
                let key = TerminalBitmapContextKey(
                    width: max(1, Int((snappedWidth * scale).rounded())),
                    height: max(1, Int((height * scale).rounded())))
                pinnedBottomView.image = nil
                let reused = pinnedBottomContext?.key == key ? pinnedBottomContext?.context : nil
                let rendered = TerminalTileRasterizer.rasterizeRows(
                    store.pinnedBottomRows,
                    width: snappedWidth,
                    height: height,
                    topPadding: pinnedBottomTop - snappedTop,
                    scale: scale,
                    cellSize: cellSize,
                    gridOrigin: gridOrigin,
                    palette: palette,
                    fonts: fonts,
                    reusing: reused)
                pinnedBottomContext = rendered.map { (key, $0.context) }
                pinnedBottomView.image = rendered.map { UIImage(cgImage: $0.cgImage, scale: scale, orientation: .up) }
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

    // MARK: - Font & Palette Resolution

    private func resolvedFonts() -> TerminalFontSet {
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
        let set = TerminalFontSet(regular: base, bold: bold, italic: italic, boldItalic: boldItalic, kern: kern)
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

    private func resolvedPalette() -> TerminalResolvedPalette {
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
        let resolved = TerminalResolvedPalette(background: bg, foreground: fg, ansi16: ansi, isDark: bgDark)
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

// MARK: - Thread-Safe Off-Main Tile Rasterization

private struct TerminalBitmapContextKey: Hashable, Sendable {
    let width: Int
    let height: Int
}

private final class OwnedBitmapContext: @unchecked Sendable {
    let context: CGContext

    init(_ context: CGContext) {
        self.context = context
    }
}

private struct TerminalMarginPrefetchKey: Equatable, Sendable {
    let generation: UInt64
    let tileIndex: Int
    let virtualStart: Int
    let virtualEnd: Int
    let widthHalfPt: Int
    let heightHalfPt: Int
    let topPaddingHalfPx: Int
}

private struct TerminalTileRenderSpec: Sendable {
    let generation: UInt64
    let tileIndex: Int
    let virtualStart: Int
    let virtualEnd: Int
    let width: CGFloat
    let height: CGFloat
    let topPadding: CGFloat
    let scale: CGFloat
    let cellSize: CGSize
    let gridOrigin: CGPoint
    let rows: [TerminalStyledRow]
    let palette: TerminalResolvedPalette
    let fonts: TerminalFontSet
    let bitmapKey: TerminalBitmapContextKey
    let prefetchKey: TerminalMarginPrefetchKey
}

private struct TerminalTileRenderResult: @unchecked Sendable {
    let spec: TerminalTileRenderSpec
    let cgImage: CGImage
    let bitmapContext: OwnedBitmapContext
}

private final class TerminalFontVariantTable: @unchecked Sendable {
    struct ResolvedGlyph: @unchecked Sendable {
        let font: CTFont
        let glyph: CGGlyph
        let isPrimary: Bool
        let cellWidth: Int
    }

    private struct CachedLine: @unchecked Sendable {
        let line: CTLine
    }

    private struct CacheState: @unchecked Sendable {
        var nonASCIIGlyphs: [UInt16: ResolvedGlyph?] = [:]
        var fallbackLines: [String: CachedLine] = [:]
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
    private let cache = OSAllocatedUnfairLock(initialState: CacheState())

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
        if let cached = cache.withLock({ $0.nonASCIIGlyphs[utf16Unit] }) {
            return cached
        }
        var unit = utf16Unit
        var glyph: CGGlyph = 0
        let resolved: ResolvedGlyph?
        if CTFontGetGlyphsForCharacters(ctFont, &unit, &glyph, 1), glyph != 0 {
            let width = Unicode.Scalar(utf16Unit).map { CmuxCellWidth.of(Character($0)) } ?? 1
            resolved = ResolvedGlyph(font: ctFont, glyph: glyph, isPrimary: true, cellWidth: width)
        } else if let cfStr = CFStringCreateWithCharacters(kCFAllocatorDefault, &unit, 1) {
            let fallback = CTFontCreateForString(ctFont, cfStr, CFRange(location: 0, length: 1))
            let traits = CTFontGetSymbolicTraits(fallback)
            if !traits.contains(.traitColorGlyphs),
               CTFontGetGlyphsForCharacters(fallback, &unit, &glyph, 1),
               glyph != 0
            {
                let width = Unicode.Scalar(utf16Unit).map { CmuxCellWidth.of(Character($0)) } ?? 1
                resolved = ResolvedGlyph(font: fallback, glyph: glyph, isPrimary: false, cellWidth: width)
            } else {
                resolved = nil
            }
        } else {
            resolved = nil
        }
        cache.withLock { state in
            if state.nonASCIIGlyphs.count >= Self.maxGlyphCacheEntries {
                state.nonASCIIGlyphs.removeAll(keepingCapacity: true)
            }
            state.nonASCIIGlyphs[utf16Unit] = resolved
        }
        return resolved
    }

    func fallbackLine(for text: String) -> CTLine {
        if let cached = cache.withLock({ $0.fallbackLines[text] }) {
            return cached.line
        }
        let attr = NSAttributedString(string: text, attributes: ctAttributes)
        let line = CTLineCreateWithAttributedString(attr)
        let wrapped = CachedLine(line: line)
        cache.withLock { state in
            if state.fallbackLines.count >= Self.maxLineCacheEntries {
                state.fallbackLines.removeAll(keepingCapacity: true)
            }
            state.fallbackLines[text] = wrapped
        }
        return line
    }
}

private struct TerminalFontSet: Sendable {
    let regularLineHeight: CGFloat
    let kern: CGFloat
    let regularTable: TerminalFontVariantTable
    let boldTable: TerminalFontVariantTable
    let italicTable: TerminalFontVariantTable
    let boldItalicTable: TerminalFontVariantTable

    init(regular: UIFont, bold: UIFont, italic: UIFont, boldItalic: UIFont, kern: CGFloat) {
        self.regularLineHeight = regular.lineHeight
        self.kern = kern
        self.regularTable = TerminalFontVariantTable(uiFont: regular)
        self.boldTable = TerminalFontVariantTable(uiFont: bold)
        self.italicTable = TerminalFontVariantTable(uiFont: italic)
        self.boldItalicTable = TerminalFontVariantTable(uiFont: boldItalic)
    }

    func table(bold: Bool, italic: Bool) -> TerminalFontVariantTable {
        switch (bold, italic) {
        case (false, false): regularTable
        case (true, false): boldTable
        case (false, true): italicTable
        case (true, true): boldItalicTable
        }
    }
}

private struct TerminalResolvedPalette: @unchecked Sendable {
    static let deviceRGB: CGColorSpace = CGColorSpaceCreateDeviceRGB()

    private struct RGBColorCacheState: @unchecked Sendable {
        var colors: [UInt32: CGColor] = [:]
        var order: [UInt32] = []
    }

    private static let rgbColorCache = OSAllocatedUnfairLock(initialState: RGBColorCacheState())
    private static let maxRGBCacheEntries = 256

    let background: UIColor
    let backgroundCG: CGColor
    let foregroundCG: CGColor
    let ansi16CG: [CGColor]
    let isDark: Bool

    init(background: UIColor, foreground: UIColor, ansi16: [UIColor], isDark: Bool) {
        self.background = background
        self.backgroundCG = background.cgColor
        self.foregroundCG = foreground.cgColor
        self.ansi16CG = ansi16.map(\.cgColor)
        self.isDark = isDark
    }

    func resolve(_ color: CmuxGrid.Style.Color, defaultColor: CGColor) -> CGColor {
        switch color {
        case .default:
            return defaultColor
        case .rgb(let rgb):
            return Self.cachedRGBColor(red: rgb.red, green: rgb.green, blue: rgb.blue) ?? defaultColor
        case .palette(let index):
            if (0..<ansi16CG.count).contains(index) {
                return ansi16CG[index]
            }
            if (16...255).contains(index) {
                return Self.ansi256ExtraCG[index - 16]
            }
            return foregroundCG
        }
    }

    private static func cachedRGBColor(red: UInt8, green: UInt8, blue: UInt8) -> CGColor? {
        let key = (UInt32(red) << 16) | (UInt32(green) << 8) | UInt32(blue)
        if let hit = rgbColorCache.withLock({ state -> CGColor? in
            guard let color = state.colors[key] else { return nil }
            if state.order.last != key, let idx = state.order.firstIndex(of: key) {
                state.order.remove(at: idx)
                state.order.append(key)
            }
            return color
        }) {
            return hit
        }
        let components: [CGFloat] = [
            CGFloat(red) / 255,
            CGFloat(green) / 255,
            CGFloat(blue) / 255,
            1,
        ]
        guard let created = CGColor(colorSpace: deviceRGB, components: components) else {
            return nil
        }
        rgbColorCache.withLock { state in
            if state.colors[key] == nil {
                if state.order.count >= maxRGBCacheEntries {
                    let evicted = state.order.removeFirst()
                    state.colors.removeValue(forKey: evicted)
                }
                state.colors[key] = created
                state.order.append(key)
            }
        }
        return created
    }

    private static let ansi256ExtraCG: [CGColor] = {
        let space = deviceRGB
        let levels: [CGFloat] = [0, 95, 135, 175, 215, 255]
        var colors: [CGColor] = []
        colors.reserveCapacity(240)
        for index in 16...231 {
            let n = index - 16
            let r = n / 36
            let g = (n / 6) % 6
            let b = n % 6
            let comps: [CGFloat] = [levels[r] / 255, levels[g] / 255, levels[b] / 255, 1]
            if let cg = CGColor(colorSpace: space, components: comps) {
                colors.append(cg)
            } else {
                colors.append(UIColor(red: comps[0], green: comps[1], blue: comps[2], alpha: 1).cgColor)
            }
        }
        for index in 232...255 {
            let gray = CGFloat(8 + (index - 232) * 10) / 255
            let comps: [CGFloat] = [gray, gray, gray, 1]
            if let cg = CGColor(colorSpace: space, components: comps) {
                colors.append(cg)
            } else {
                colors.append(UIColor(red: gray, green: gray, blue: gray, alpha: 1).cgColor)
            }
        }
        return colors
    }()
}

private enum TerminalTileRasterizer {
    private static let bitmapInfo: UInt32 =
        CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    static func rasterizeRows<Rows: Collection>(
        _ rows: Rows,
        width: CGFloat,
        height: CGFloat,
        topPadding: CGFloat,
        scale: CGFloat,
        cellSize: CGSize,
        gridOrigin: CGPoint,
        palette: TerminalResolvedPalette,
        fonts: TerminalFontSet,
        reusing reusableContext: OwnedBitmapContext?
    ) -> (cgImage: CGImage, context: OwnedBitmapContext)? where Rows.Element == TerminalStyledRow {
        let pxW = max(1, Int((width * scale).rounded()))
        let pxH = max(1, Int((height * scale).rounded()))
        let ownedContext: OwnedBitmapContext
        if let reusableContext,
           reusableContext.context.width == pxW,
           reusableContext.context.height == pxH
        {
            ownedContext = reusableContext
        } else if let created = CGContext(
            data: nil,
            width: pxW,
            height: pxH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: TerminalResolvedPalette.deviceRGB,
            bitmapInfo: Self.bitmapInfo)
        {
            ownedContext = OwnedBitmapContext(created)
        } else {
            return nil
        }

        let cg = ownedContext.context
        let cellW = cellSize.width
        let cellH = cellSize.height
        let originX = gridOrigin.x
        let baselineOffset = (cellH - fonts.regularLineHeight) / 2
        let flipMatrix = CGAffineTransform(scaleX: 1, y: -1)
        let thinRule = max(1.0 / scale, 1.0)
        let thickRule = max(1.5, 2.0 / scale)
        let thinHOffset = floor((cellH - thinRule) * 0.5 * scale) / scale
        let thickHOffset = floor((cellH - thickRule) * 0.5 * scale) / scale
        let thinVOffset = floor((cellW - thinRule) * 0.5 * scale) / scale
        let thickVOffset = floor((cellW - thickRule) * 0.5 * scale) / scale

        cg.saveGState()
        cg.translateBy(x: 0, y: CGFloat(pxH))
        cg.scaleBy(x: scale, y: -scale)

        cg.setAllowsAntialiasing(true)
        cg.setShouldAntialias(true)
        cg.setShouldSmoothFonts(false)
        cg.setAllowsFontSubpixelPositioning(true)
        cg.setShouldSubpixelPositionFonts(true)
        cg.setAllowsFontSubpixelQuantization(false)
        cg.setShouldSubpixelQuantizeFonts(false)
        cg.textMatrix = flipMatrix

        cg.setFillColor(palette.backgroundCG)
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
            table: TerminalFontVariantTable,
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

                    // Fast path for single-scalar 2- or 3-byte BMP UTF-8 sequences followed by ASCII
                    // or end-of-string (avoids ICU grapheme cluster breaking for •, ✓, ❯, ⠋, etc.).
                    if b >= 0xE0, b <= 0xEF, i + 2 < count,
                       (i + 3 == count || base[i + 3] < 0x80),
                       (base[i + 1] & 0xC0) == 0x80,
                       (base[i + 2] & 0xC0) == 0x80
                    {
                        let unit = (UInt16(b & 0x0F) << 12)
                            | (UInt16(base[i + 1] & 0x3F) << 6)
                            | UInt16(base[i + 2] & 0x3F)
                        if let resolved = table.resolvedGlyph(for: unit) {
                            let x = originX + CGFloat(col) * cellW
                            if resolved.isPrimary {
                                glyphs.append(resolved.glyph)
                                positions.append(CGPoint(x: x, y: 0))
                            } else {
                                var g = resolved.glyph
                                var p = CGPoint(x: x, y: 0)
                                cg.textPosition = CGPoint(x: 0, y: baselineY)
                                CTFontDrawGlyphs(resolved.font, &g, &p, 1, cg)
                            }
                            col += max(1, resolved.cellWidth)
                            i += 3
                            continue
                        }
                    } else if b >= 0xC2, b <= 0xDF, i + 1 < count,
                              (i + 2 == count || base[i + 2] < 0x80),
                              (base[i + 1] & 0xC0) == 0x80
                    {
                        let unit = (UInt16(b & 0x1F) << 6) | UInt16(base[i + 1] & 0x3F)
                        if let resolved = table.resolvedGlyph(for: unit) {
                            let x = originX + CGFloat(col) * cellW
                            if resolved.isPrimary {
                                glyphs.append(resolved.glyph)
                                positions.append(CGPoint(x: x, y: 0))
                            } else {
                                var g = resolved.glyph
                                var p = CGPoint(x: x, y: 0)
                                cg.textPosition = CGPoint(x: 0, y: baselineY)
                                CTFontDrawGlyphs(resolved.font, &g, &p, 1, cg)
                            }
                            col += max(1, resolved.cellWidth)
                            i += 2
                            continue
                        }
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

        var currentFillColor: CGColor = palette.backgroundCG

        for (rowIndex, row) in rows.enumerated() where !row.runs.isEmpty {
            let rowY = topPadding + CGFloat(rowIndex) * cellH
            for run in row.runs {
                let flags = run.style.flags
                guard !flags.contains(.invisible) else { continue }
                var fg = palette.resolve(run.style.foreground, defaultColor: palette.foregroundCG)
                var bg = palette.resolve(run.style.background, defaultColor: palette.backgroundCG)
                let hasExplicitBG = run.style.background != .default
                if flags.contains(.inverse) {
                    swap(&fg, &bg)
                }
                if flags.contains(.faint) {
                    fg = fg.copy(alpha: fg.alpha * 0.6) ?? fg
                }

                let runX = originX + CGFloat(run.column) * cellW
                let runW = CGFloat(run.width) * cellW
                if hasExplicitBG || flags.contains(.inverse) {
                    if bg !== currentFillColor {
                        cg.setFillColor(bg)
                        currentFillColor = bg
                    }
                    cg.fill(CGRect(x: runX, y: rowY, width: runW, height: cellH))
                }

                let sanitizedText = CmuxGrid.strippingKittyPlaceholders(run.text, width: run.width)
                let hasDecoration = flags.contains(.underline) || flags.contains(.strikethrough)
                if !hasDecoration, sanitizedText.isEmpty || sanitizedText.utf8.allSatisfy({ $0 == 0x20 }) {
                    continue
                }

                let table = fonts.table(bold: flags.contains(.bold), italic: flags.contains(.italic))
                if fg !== currentFillColor {
                    cg.setFillColor(fg)
                    currentFillColor = fg
                }

                let baselineY = rowY + baselineOffset + table.ascent
                if !sanitizedText.isEmpty {
                    drawTextRun(
                        sanitizedText,
                        runColumn: run.column,
                        rowY: rowY,
                        baselineY: baselineY,
                        table: table,
                        fgCGColor: fg,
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

        cg.restoreGState()
        guard let cgImage = cg.makeImage() else {
            return nil
        }
        return (cgImage, ownedContext)
    }
}

/// Compact native search bar for in-scrollback Find inside `TerminalHistoryScrollView`.
@MainActor
final class TerminalHistoryFindBar: UIView, UITextFieldDelegate {
    private let textField = UITextField()
    private let countLabel = UILabel()
    private let previousButton = UIButton(type: .system)
    private let nextButton = UIButton(type: .system)
    private let doneButton = UIButton(type: .system)

    var onQueryChanged: ((String) -> Void)?
    var onPrevious: (() -> Void)?
    var onNext: (() -> Void)?
    var onDone: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor.secondarySystemBackground.withAlphaComponent(0.96)
        layer.cornerRadius = 12
        layer.cornerCurve = .continuous
        layer.borderWidth = 0.5
        layer.borderColor = UIColor.separator.cgColor

        textField.placeholder = String(localized: "Find in Scrollback")
        textField.autocorrectionType = .no
        textField.autocapitalizationType = .none
        textField.spellCheckingType = .no
        textField.returnKeyType = .search
        textField.clearButtonMode = .whileEditing
        textField.font = .systemFont(ofSize: 14)
        textField.delegate = self
        textField.accessibilityIdentifier = "terminal.history.find.field"
        textField.addTarget(self, action: #selector(queryDidChange), for: .editingChanged)

        countLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        countLabel.textColor = .secondaryLabel
        countLabel.textAlignment = .right
        countLabel.setContentHuggingPriority(.required, for: .horizontal)
        countLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        countLabel.accessibilityIdentifier = "terminal.history.find.count"

        let symbolConfig = UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        previousButton.setImage(UIImage(systemName: "chevron.up", withConfiguration: symbolConfig), for: .normal)
        previousButton.accessibilityLabel = String(localized: "Previous Match")
        previousButton.accessibilityIdentifier = "terminal.history.find.previous"
        previousButton.addTarget(self, action: #selector(previousTapped), for: .touchUpInside)

        nextButton.setImage(UIImage(systemName: "chevron.down", withConfiguration: symbolConfig), for: .normal)
        nextButton.accessibilityLabel = String(localized: "Next Match")
        nextButton.accessibilityIdentifier = "terminal.history.find.next"
        nextButton.addTarget(self, action: #selector(nextTapped), for: .touchUpInside)

        doneButton.setTitle(String(localized: "Done"), for: .normal)
        doneButton.titleLabel?.font = .systemFont(ofSize: 14, weight: .semibold)
        doneButton.accessibilityIdentifier = "terminal.history.find.done"
        doneButton.addTarget(self, action: #selector(doneTapped), for: .touchUpInside)

        for button in [previousButton, nextButton, doneButton] {
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
        }

        let stack = UIStackView(arrangedSubviews: [textField, countLabel, previousButton, nextButton, doneButton])
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            previousButton.widthAnchor.constraint(equalToConstant: 28),
            nextButton.widthAnchor.constraint(equalToConstant: 28),
        ])
        updateCount(currentIndex: nil, totalCount: 0, hasQuery: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func focus() {
        textField.becomeFirstResponder()
    }

    func updateCount(currentIndex: Int?, totalCount: Int, hasQuery: Bool) {
        if !hasQuery {
            countLabel.text = ""
        } else if totalCount == 0 {
            countLabel.text = "0 / 0"
        } else {
            countLabel.text = "\((currentIndex ?? 0) + 1) / \(totalCount)"
        }
        let hasMatches = totalCount > 0
        previousButton.isEnabled = hasMatches
        nextButton.isEnabled = hasMatches
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        onNext?()
        return true
    }

    @objc private func queryDidChange() {
        onQueryChanged?(textField.text ?? "")
    }

    @objc private func previousTapped() {
        onPrevious?()
    }

    @objc private func nextTapped() {
        onNext?()
    }

    @objc private func doneTapped() {
        textField.resignFirstResponder()
        onDone?()
    }
}
