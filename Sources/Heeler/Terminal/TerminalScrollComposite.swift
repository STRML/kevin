import QuartzCore
import UIKit

enum TerminalScrollEdgeSide: Sendable {
    case above
    case below

    var opposite: Self {
        self == .above ? .below : .above
    }
}

/// Pure geometric & rubber-band mapping for zero-gap edge-composited terminal scrolling.
enum TerminalScrollCompositeMath {
    /// Maximum unseen over-drag ahead of cached edge strips (fraction of one row height).
    static let defaultMaxOverdragRows: CGFloat = 0.85
    /// Sub-row threshold where initial unseen drag remains exact 1:1 before smooth asymptote.
    static let exactOverdragRows: CGFloat = 0.55

    /// Maps an unclamped virtual drag offset (in points) to the presented layer translation:
    /// - 1:1 wherever cached edge strips cover the exposed edge (`-bufferedBelow ... +bufferedAbove`)
    /// - 1:1 for initial sub-row movement up to `0.55 * rowHeight`, then smooth C1 rubber-band
    ///   asymptotically capped at `0.85 * rowHeight` ahead of buffered pixels.
    static func compositedOffset(
        virtualOffset: CGFloat,
        rowHeight: CGFloat,
        bufferedAbove: CGFloat,
        bufferedBelow: CGFloat,
        maxOverdragRows: CGFloat = defaultMaxOverdragRows
    ) -> CGFloat {
        let safeRow = max(0, rowHeight)
        guard safeRow > 0 else { return 0 }
        let maxOverdrag = max(0, maxOverdragRows) * safeRow
        let covered = virtualOffset >= 0 ? max(0, bufferedAbove) : max(0, bufferedBelow)
        let magnitude = abs(virtualOffset)
        guard magnitude > covered else { return virtualOffset }

        let unseen = magnitude - covered
        let exactLimit = min(exactOverdragRows * safeRow, maxOverdrag)
        let clampedUnseen: CGFloat
        if unseen <= exactLimit {
            clampedUnseen = unseen
        } else {
            let excess = unseen - exactLimit
            let headroom = max(0, maxOverdrag - exactLimit)
            clampedUnseen = exactLimit + (headroom > 0 ? (headroom * excess) / (excess + headroom) : 0)
        }
        let total = covered + clampedUnseen
        return virtualOffset >= 0 ? total : -total
    }
}

/// A captured horizontal strip of departing scrolling rows stitched at either viewport edge.
struct TerminalScrollEdgeStrip: Equatable {
    let rowCount: Int
    let heightPoints: CGFloat
    let byteCount: Int
    let image: UIImage?

    static func byteCost(of image: UIImage) -> Int {
        if let cg = image.cgImage {
            return max(0, cg.bytesPerRow * cg.height)
        }
        let scale = max(1, image.scale)
        let widthPx = Int((image.size.width * scale).rounded(.up))
        let heightPx = Int((image.size.height * scale).rounded(.up))
        return max(0, widthPx * heightPx * 4)
    }

    /// Removes `removeRows` from the side nearest the live viewport (`.above` removes from its bottom,
    /// `.below` removes from its top), or nil when completely consumed.
    func trimmingNearestRows(
        _ removeRows: Int,
        side: TerminalScrollEdgeSide,
        rowHeight: CGFloat
    ) -> TerminalScrollEdgeStrip? {
        trimmingRows(removeRows, keepLeadingEdge: side == .above, rowHeight: rowHeight)
    }

    /// Removes `removeRows` from the edge farthest from the live viewport (`.above` removes from its top,
    /// `.below` removes from its bottom) to stay inside height/byte limits.
    func trimmingFarthestRows(
        _ removeRows: Int,
        side: TerminalScrollEdgeSide,
        rowHeight: CGFloat
    ) -> TerminalScrollEdgeStrip? {
        trimmingRows(removeRows, keepLeadingEdge: side == .below, rowHeight: rowHeight)
    }

    private func trimmingRows(
        _ removeRows: Int,
        keepLeadingEdge: Bool,
        rowHeight: CGFloat
    ) -> TerminalScrollEdgeStrip? {
        guard removeRows > 0 else { return self }
        let remainingRows = rowCount - removeRows
        guard remainingRows > 0, rowHeight > 0 else { return nil }
        let remainingHeight = CGFloat(remainingRows) * rowHeight
        let fraction = Double(remainingRows) / Double(max(1, rowCount))

        guard let image, let cg = image.cgImage else {
            return TerminalScrollEdgeStrip(
                rowCount: remainingRows,
                heightPoints: remainingHeight,
                byteCount: max(1, Int((Double(byteCount) * fraction).rounded())),
                image: nil)
        }

        let keepPxHeight = max(1, Int((Double(cg.height) * fraction).rounded()))
        let originY = keepLeadingEdge ? 0 : max(0, cg.height - keepPxHeight)
        let cropRect = CGRect(x: 0, y: originY, width: cg.width, height: min(cg.height - originY, keepPxHeight))
        guard let croppedCG = cg.cropping(to: cropRect) else { return nil }
        let croppedImage = UIImage(cgImage: croppedCG, scale: image.scale, orientation: image.imageOrientation)
        return TerminalScrollEdgeStrip(
            rowCount: remainingRows,
            heightPoints: remainingHeight,
            byteCount: Self.byteCost(of: croppedImage),
            image: croppedImage)
    }
}

/// Bounded FIFO/LIFO edge strip cache holding departing rows above and below the live surface.
struct TerminalScrollEdgeBuffer {
    static let defaultMaxBytes = 3 * 1024 * 1024
    static let defaultMaxViewportMultiple: CGFloat = 2.0

    let maxBytes: Int
    let maxViewportMultiple: CGFloat
    private(set) var viewportBodyHeight: CGFloat
    /// Ordered nearest-to-live-top first (`index 0` sits immediately above live top).
    private(set) var aboveStrips: [TerminalScrollEdgeStrip] = []
    /// Ordered nearest-to-live-bottom first (`index 0` sits immediately below live bottom).
    private(set) var belowStrips: [TerminalScrollEdgeStrip] = []

    init(
        viewportBodyHeight: CGFloat = 0,
        maxBytes: Int = defaultMaxBytes,
        maxViewportMultiple: CGFloat = defaultMaxViewportMultiple
    ) {
        self.viewportBodyHeight = max(0, viewportBodyHeight)
        self.maxBytes = max(0, maxBytes)
        self.maxViewportMultiple = max(0, maxViewportMultiple)
    }

    var aboveHeightPoints: CGFloat {
        aboveStrips.reduce(0) { $0 + $1.heightPoints }
    }

    var belowHeightPoints: CGFloat {
        belowStrips.reduce(0) { $0 + $1.heightPoints }
    }

    var totalHeightPoints: CGFloat {
        aboveHeightPoints + belowHeightPoints
    }

    var totalBytes: Int {
        aboveStrips.reduce(0) { $0 + $1.byteCount } + belowStrips.reduce(0) { $0 + $1.byteCount }
    }

    func maxHeightPoints(rowHeight: CGFloat) -> CGFloat {
        max(viewportBodyHeight, rowHeight) * maxViewportMultiple
    }

    mutating func updateViewportBodyHeight(_ height: CGFloat, rowHeight: CGFloat) {
        viewportBodyHeight = max(0, height)
        enforceBounds(keepingSide: nil, rowHeight: rowHeight)
    }

    /// Consumes `strip.rowCount` previously cached rows on the incoming side, inserts the newly
    /// departing strip at index 0 of `side`, and evicts farthest strips to obey memory & height caps.
    mutating func pushDepartingStrip(
        _ strip: TerminalScrollEdgeStrip,
        to side: TerminalScrollEdgeSide,
        rowHeight: CGFloat
    ) {
        guard strip.rowCount > 0, strip.heightPoints > 0 else { return }
        consume(rows: strip.rowCount, from: side.opposite, rowHeight: rowHeight)
        switch side {
        case .above: aboveStrips.insert(strip, at: 0)
        case .below: belowStrips.insert(strip, at: 0)
        }
        enforceBounds(keepingSide: side, rowHeight: rowHeight)
    }

    mutating func consume(rows: Int, from side: TerminalScrollEdgeSide, rowHeight: CGFloat) {
        var remaining = rows
        var list = side == .above ? aboveStrips : belowStrips
        while remaining > 0, !list.isEmpty {
            let head = list[0]
            if head.rowCount <= remaining {
                remaining -= head.rowCount
                list.removeFirst()
            } else {
                if let trimmed = head.trimmingNearestRows(remaining, side: side, rowHeight: rowHeight) {
                    list[0] = trimmed
                } else {
                    list.removeFirst()
                }
                remaining = 0
            }
        }
        if side == .above { aboveStrips = list } else { belowStrips = list }
    }

    mutating func purge() {
        aboveStrips.removeAll(keepingCapacity: false)
        belowStrips.removeAll(keepingCapacity: false)
    }

    private mutating func enforceBounds(keepingSide: TerminalScrollEdgeSide?, rowHeight: CGFloat) {
        let maxHeight = maxHeightPoints(rowHeight: rowHeight)
        while totalBytes > maxBytes || totalHeightPoints > maxHeight {
            let evictSide: TerminalScrollEdgeSide
            if let keepingSide {
                let opposite = keepingSide.opposite
                let oppositeCount = (opposite == .above ? aboveStrips : belowStrips).count
                evictSide = oppositeCount > 0 ? opposite : keepingSide
            } else {
                evictSide = aboveHeightPoints >= belowHeightPoints ? .above : .below
            }

            if !evictTail(from: evictSide, maxBytes: maxBytes, maxHeight: maxHeight, rowHeight: rowHeight) {
                break
            }
        }
    }

    private mutating func evictTail(
        from side: TerminalScrollEdgeSide,
        maxBytes: Int,
        maxHeight: CGFloat,
        rowHeight: CGFloat
    ) -> Bool {
        var list = side == .above ? aboveStrips : belowStrips
        guard !list.isEmpty else { return false }
        if list.count > 1 {
            list.removeLast()
        } else {
            let only = list[0]
            let excessRowsByHeight = rowHeight > 0 && only.heightPoints > maxHeight
                ? Int(((only.heightPoints - maxHeight) / rowHeight).rounded(.up))
                : 0
            let excessRowsByBytes = only.byteCount > maxBytes && only.byteCount > 0
                ? Int((Double(only.byteCount - maxBytes) / Double(only.byteCount) * Double(only.rowCount)).rounded(.up))
                : 0
            let removeRows = max(1, max(excessRowsByHeight, excessRowsByBytes))
            if let trimmed = only.trimmingFarthestRows(removeRows, side: side, rowHeight: rowHeight) {
                list[0] = trimmed
            } else {
                list.removeLast()
            }
        }
        if side == .above { aboveStrips = list } else { belowStrips = list }
        return true
    }
}

private final class WeakCompositeRef: @unchecked Sendable {
    weak var value: TerminalScrollCompositeHost?
    init(_ value: TerminalScrollCompositeHost) { self.value = value }
}

/// Crops departing edge strips from a pre-shift terminal frame snapshot and manages the bounded
/// overlay layers that fill exposed edges synchronously at 60/120 Hz.
@MainActor
final class TerminalScrollCompositeHost {
    private(set) var buffer: TerminalScrollEdgeBuffer
    private var baselineSnapshot: UIImage?
    private var baselineShiftRows = 0
    private(set) var needsBaselineRefresh = false
    private var baselineGeometryKey: String?
    private weak var containerView: UIView?
    private var aboveStripViews: [UIImageView] = []
    private var belowStripViews: [UIImageView] = []
    private nonisolated(unsafe) var memoryWarningObserver: (any NSObjectProtocol)?

    init(
        maxBytes: Int = TerminalScrollEdgeBuffer.defaultMaxBytes,
        maxViewportMultiple: CGFloat = TerminalScrollEdgeBuffer.defaultMaxViewportMultiple
    ) {
        self.buffer = TerminalScrollEdgeBuffer(maxBytes: maxBytes, maxViewportMultiple: maxViewportMultiple)
        let ref = WeakCompositeRef(self)
        self.memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                ref.value?.purge(removeContainer: false)
            }
        }
    }

    deinit {
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
    }

    func compositedOffset(forVirtualOffset virtualOffset: CGFloat, rowHeight: CGFloat) -> CGFloat {
        TerminalScrollCompositeMath.compositedOffset(
            virtualOffset: virtualOffset,
            rowHeight: rowHeight,
            bufferedAbove: buffer.aboveHeightPoints,
            bufferedBelow: buffer.belowHeightPoints)
    }

    /// Captures a view snapshot with any active band mask temporarily removed so the entire live
    /// scrolling body is available to slice departing rows from.
    static func unmaskedSnapshot(of view: UIView, capture: () -> UIImage?) -> UIImage? {
        let savedMask = view.layer.mask
        if savedMask != nil {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            view.layer.mask = nil
            CATransaction.commit()
        }
        defer {
            if savedMask != nil {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                view.layer.mask = savedMask
                CATransaction.commit()
            }
        }
        return capture()
    }

    func captureBaselineIfNeeded(
        bodyTop: CGFloat,
        bodyBottom: CGFloat,
        rowHeight: CGFloat,
        geometryKey: String,
        snapshot: () -> UIImage?
    ) {
        invalidateIfGeometryChanged(geometryKey, bodyTop: bodyTop, bodyBottom: bodyBottom, rowHeight: rowHeight)
        baselineSnapshot = snapshot()
        baselineShiftRows = 0
        needsBaselineRefresh = false
    }

    func didCommitShift(
        rows shift: Int,
        rowHeight: CGFloat,
        bodyTop: CGFloat,
        bodyBottom: CGFloat,
        geometryKey: String,
        snapshot: (() -> UIImage?)? = nil,
        refreshBaseline: Bool = false
    ) {
        invalidateIfGeometryChanged(geometryKey, bodyTop: bodyTop, bodyBottom: bodyBottom, rowHeight: rowHeight)
        guard shift != 0, rowHeight > 0 else {
            if refreshBaseline, let fresh = snapshot?() {
                baselineSnapshot = fresh
                baselineShiftRows = 0
                needsBaselineRefresh = false
            }
            return
        }
        let bodyHeight = max(0, bodyBottom - bodyTop)
        let bodyRows = max(1, Int((bodyHeight / rowHeight).rounded()))
        let departingSide: TerminalScrollEdgeSide = shift > 0 ? .below : .above
        var croppedRows = 0
        if let previous = baselineSnapshot,
           let strip = Self.cropDepartingStrip(
               from: previous,
               shift: shift,
               baselineShiftRows: baselineShiftRows,
               rowHeight: rowHeight,
               bodyTop: bodyTop,
               bodyBottom: bodyBottom)
        {
            croppedRows = strip.rowCount
            // Positive shift reveals older rows at top, so the bottom rows departed below live body.
            buffer.pushDepartingStrip(strip, to: departingSide, rowHeight: rowHeight)
        }
        let uncroppedRows = abs(shift) - croppedRows
        if uncroppedRows > 0 {
            buffer.consume(rows: uncroppedRows, from: departingSide.opposite, rowHeight: rowHeight)
        }
        baselineShiftRows += shift
        if refreshBaseline, let fresh = snapshot?() {
            baselineSnapshot = fresh
            baselineShiftRows = 0
            needsBaselineRefresh = false
        } else {
            needsBaselineRefresh = uncroppedRows > 0 || abs(baselineShiftRows) >= max(4, bodyRows / 2)
        }
    }

    func invalidateIfGeometryChanged(
        _ geometryKey: String,
        bodyTop: CGFloat,
        bodyBottom: CGFloat,
        rowHeight: CGFloat
    ) {
        let bodyHeight = max(0, bodyBottom - bodyTop)
        if let current = baselineGeometryKey, current != geometryKey {
            purge(removeContainer: false)
        }
        baselineGeometryKey = geometryKey
        buffer.updateViewportBodyHeight(bodyHeight, rowHeight: rowHeight)
    }

    /// Positions cached edge strips flush against the live surface's scrolling body.
    /// Pass `animated: true` when calling inside a `UIView.animate` ease block so frames
    /// animate synchronously with the live transform; keep `false` during 60/120 Hz drags.
    func layout(
        in superview: UIView?,
        relativeTo terminalView: UIView,
        offset: CGFloat,
        bodyTop: CGFloat,
        bodyBottom: CGFloat,
        animated: Bool = false
    ) {
        let bodyHeight = max(0, bodyBottom - bodyTop)
        guard let superview, bodyHeight > 0, terminalView.bounds.width > 0 else {
            containerView?.isHidden = true
            return
        }

        let origin = CGPoint(
            x: terminalView.center.x - terminalView.bounds.width / 2,
            y: terminalView.center.y - terminalView.bounds.height / 2)
        let containerFrame = CGRect(
            x: origin.x,
            y: origin.y + bodyTop,
            width: terminalView.bounds.width,
            height: bodyHeight)

        if !animated {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
        }
        defer {
            if !animated {
                CATransaction.commit()
            }
        }

        let container = ensureContainer(in: superview, relativeTo: terminalView)
        container.frame = containerFrame

        if offset == 0 && !animated {
            container.isHidden = true
            aboveStripViews.forEach { $0.isHidden = true }
            belowStripViews.forEach { $0.isHidden = true }
            return
        }

        container.isHidden = false
        if offset == 0 && animated {
            // Animate already-visible strips flush off-edge in lockstep with terminalView.transform
            // instead of hiding the container at t = 0.
            repositionVisibleStripsForEaseToZero(
                buffer.aboveStrips,
                in: aboveStripViews,
                containerWidth: container.bounds.width,
                startEdge: 0,
                stepUpward: true)
            repositionVisibleStripsForEaseToZero(
                buffer.belowStrips,
                in: belowStripViews,
                containerWidth: container.bounds.width,
                startEdge: bodyHeight,
                stepUpward: false)
            return
        }

        layoutSideStrips(
            buffer.aboveStrips,
            into: &aboveStripViews,
            container: container,
            visible: offset > 0,
            startEdge: offset,
            stepUpward: true,
            limit: 0)
        layoutSideStrips(
            buffer.belowStrips,
            into: &belowStripViews,
            container: container,
            visible: offset < 0,
            startEdge: bodyHeight + offset,
            stepUpward: false,
            limit: bodyHeight)
    }

    func purge(removeContainer: Bool = false) {
        buffer.purge()
        baselineSnapshot = nil
        baselineShiftRows = 0
        needsBaselineRefresh = false
        baselineGeometryKey = nil
        if removeContainer {
            containerView?.removeFromSuperview()
            containerView = nil
            aboveStripViews.removeAll()
            belowStripViews.removeAll()
        } else {
            containerView?.isHidden = true
            aboveStripViews.forEach { $0.isHidden = true; $0.image = nil }
            belowStripViews.forEach { $0.isHidden = true; $0.image = nil }
        }
    }

    static func cropDepartingStrip(
        from snapshot: UIImage,
        shift: Int,
        baselineShiftRows: Int = 0,
        rowHeight: CGFloat,
        bodyTop: CGFloat,
        bodyBottom: CGFloat
    ) -> TerminalScrollEdgeStrip? {
        guard shift != 0, rowHeight > 0, let cg = snapshot.cgImage else { return nil }
        let bodyHeight = max(0, bodyBottom - bodyTop)
        let bodyRows = max(1, Int((bodyHeight / rowHeight).rounded()))
        let startRow: Int
        let endRow: Int
        if shift > 0 {
            startRow = bodyRows - shift - baselineShiftRows
            endRow = bodyRows - baselineShiftRows
        } else {
            startRow = -baselineShiftRows
            endRow = -shift - baselineShiftRows
        }
        let clampedStart = max(0, startRow)
        let clampedEnd = min(bodyRows, endRow)
        let count = clampedEnd - clampedStart
        guard count > 0 else { return nil }
        let topPt = bodyTop + CGFloat(clampedStart) * rowHeight
        let stripHeight = min(max(0, bodyBottom - topPt), CGFloat(count) * rowHeight)
        guard stripHeight > 0 else { return nil }

        let scale = max(1, snapshot.scale)
        let pxY = max(0, min(CGFloat(cg.height), topPt * scale))
        let pxH = min(CGFloat(cg.height) - pxY, stripHeight * scale)
        guard pxH >= 1 else { return nil }

        let cropRect = CGRect(x: 0, y: pxY, width: CGFloat(cg.width), height: pxH)
        guard let piece = cg.cropping(to: cropRect) else { return nil }
        let image = UIImage(cgImage: piece, scale: scale, orientation: snapshot.imageOrientation)
        return TerminalScrollEdgeStrip(
            rowCount: count,
            heightPoints: stripHeight,
            byteCount: TerminalScrollEdgeStrip.byteCost(of: image),
            image: image)
    }

    private func ensureContainer(in superview: UIView, relativeTo terminalView: UIView) -> UIView {
        if let existing = containerView, existing.superview === superview {
            existing.layer.zPosition = terminalView.layer.zPosition + 0.25
            return existing
        }
        containerView?.removeFromSuperview()
        let view = UIView(frame: .zero)
        view.isUserInteractionEnabled = false
        view.clipsToBounds = true
        view.backgroundColor = .clear
        view.layer.zPosition = terminalView.layer.zPosition + 0.25
        superview.insertSubview(view, aboveSubview: terminalView)
        containerView = view
        aboveStripViews.removeAll()
        belowStripViews.removeAll()
        return view
    }

    private func layoutSideStrips(
        _ strips: [TerminalScrollEdgeStrip],
        into pool: inout [UIImageView],
        container: UIView,
        visible: Bool,
        startEdge: CGFloat,
        stepUpward: Bool,
        limit: CGFloat
    ) {
        guard visible, !strips.isEmpty else {
            pool.forEach { $0.isHidden = true }
            return
        }

        var cursor = startEdge
        var used = 0
        for strip in strips {
            if stepUpward, cursor <= limit { break }
            if !stepUpward, cursor >= limit { break }
            guard let image = strip.image else { continue }

            let imageView: UIImageView
            if used < pool.count {
                imageView = pool[used]
            } else {
                imageView = UIImageView()
                imageView.isUserInteractionEnabled = false
                imageView.contentMode = .scaleToFill
                container.addSubview(imageView)
                pool.append(imageView)
            }
            used += 1

            let y = stepUpward ? cursor - strip.heightPoints : cursor
            imageView.image = image
            imageView.frame = CGRect(x: 0, y: y, width: container.bounds.width, height: strip.heightPoints)
            imageView.isHidden = false
            cursor = stepUpward ? y : y + strip.heightPoints
        }

        while used < pool.count {
            pool[used].isHidden = true
            used += 1
        }
    }

    private func repositionVisibleStripsForEaseToZero(
        _ strips: [TerminalScrollEdgeStrip],
        in pool: [UIImageView],
        containerWidth: CGFloat,
        startEdge: CGFloat,
        stepUpward: Bool
    ) {
        var cursor = startEdge
        for (index, strip) in strips.enumerated() where index < pool.count {
            let imageView = pool[index]
            guard !imageView.isHidden else { break }
            let y = stepUpward ? cursor - strip.heightPoints : cursor
            imageView.frame = CGRect(x: 0, y: y, width: containerWidth, height: strip.heightPoints)
            cursor = stepUpward ? y : y + strip.heightPoints
        }
    }

    var isContainerHiddenForTesting: Bool {
        containerView?.isHidden ?? true
    }

    var visibleAboveStripFramesForTesting: [CGRect] {
        aboveStripViews.filter { !$0.isHidden }.map(\.frame)
    }

    var visibleBelowStripFramesForTesting: [CGRect] {
        belowStripViews.filter { !$0.isHidden }.map(\.frame)
    }
}
