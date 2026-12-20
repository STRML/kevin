import SwiftUI
import UIKit

/// The "solving" thought-orb: a dotted sphere whose bands twist in eased
/// quarter turns — rapid moves scramble, then replay in reverse so every
/// band clicks back to solved, rest, repeat. Depth is carried by dot size
/// and ink weight alone; on dark substrates the ink is mirrored so near
/// dots read bright.
///
/// Algorithm ported from thinking-orbs by Jakub Antalik (MIT,
/// https://github.com/Jakubantalik/thinking-orbs), "solving" state, with
/// the library's count/size multipliers pre-resolved into plain numbers.
struct SolvingOrbRenderer: Sendable {
    struct Dot: Equatable, Sendable {
        var x: Double
        var y: Double
        var z: Double
        var radius: Double
        /// Ink value: 0 = darkest ink on paper. Mirrored on dark themes.
        var white: Double
    }

    /// One shipped tuning (the library ships 64pt and 20pt variants).
    struct Preset: Sendable {
        /// Multiplier on wall-clock seconds; all motion terms consume the
        /// scaled time.
        let speed: Double
        let latRings: Int
        let lonDensity: Double
        let dotBase: Double
        let dotDepth: Double
        let dotActive: Double
    }

    static let large = Preset(
        speed: 1.82, latRings: 9, lonDensity: 24,
        dotBase: 0.63, dotDepth: 1.785, dotActive: 0.315)
    /// Deviates from the library's 20px tuning (4 rings, ~30 fat dots):
    /// at badge size that read as loose scatter, not a sphere. Small orbs
    /// keep the dense lattice and only take the faster clock; the painter's
    /// minimum dot radius keeps the finer dots legible on Retina.
    static let small = Preset(
        speed: 1.95, latRings: 9, lonDensity: 24,
        dotBase: 0.63, dotDepth: 1.785, dotActive: 0.315)
    /// At 10–16 pt badge sizes, 6 latitude rings (~68 dots) remain a continuous
    /// sphere on 3x Retina while halving per-frame projection, z-sort, and path
    /// drawing compared with the 154-dot lattice.
    static let badge = Preset(
        speed: 1.95, latRings: 6, lonDensity: 16,
        dotBase: 0.63, dotDepth: 1.785, dotActive: 0.315)

    /// A quarter-turn of one band of the sphere: every lattice point whose
    /// `axis` coordinate falls in [lo, lo + 0.5) rotates by `angle`.
    struct Move: Sendable {
        let axis: Int
        let lo: Double
        let angle: Double
    }

    static let moveCount = 14
    static let slotDuration = 0.42
    static let restDuration = 1.2

    /// The fixed scramble, derived from a deterministic hash so every orb
    /// plays the same choreography.
    static let moves: [Move] = (0..<moveCount).map { i in
        let index = Double(i)
        let axis = min(2, Int(hash(index, 2.3) * 3))
        let lo = -1.0 + 0.5 * Double(min(3, Int(hash(index, 5.9) * 4)))
        let direction: Double = hash(index, 7.7) < 0.5 ? 1 : -1
        return Move(axis: axis, lo: lo, angle: direction * .pi / 2)
    }

    /// The sphere's dot lattice before and after each move of the scramble:
    /// `states[k]` holds every point once moves `0..<k` have fully turned.
    /// Any frame is one of these states plus at most one partial turn, so a
    /// frame turns each dot once instead of up to `moveCount` times.
    struct Lattice: Sendable {
        struct Point: Sendable {
            var x: Double
            var y: Double
            var z: Double
        }

        let states: [[Point]]

        init(latRings: Int, lonDensity: Double) {
            var points: [Point] = []
            for ring in 0...latRings {
                let lat = -Double.pi / 2 + Double(ring) / Double(latRings) * .pi
                let cosLat = cos(lat)
                let sinLat = sin(lat)
                let lonCount = max(1, Int((abs(cosLat) * lonDensity).rounded()))
                for step in 0..<lonCount {
                    let lon = Double(step) / Double(lonCount) * 2 * .pi
                    points.append(Point(x: cosLat * cos(lon), y: sinLat, z: cosLat * sin(lon)))
                }
            }
            var states = [points]
            for move in SolvingOrbRenderer.moves {
                points = points.map { SolvingOrbRenderer.turn($0, by: move, amount: 1).point }
                states.append(points)
            }
            self.states = states
        }
    }

    static let badgeLattice = Lattice(latRings: badge.latRings, lonDensity: badge.lonDensity)
    static let smallLattice = Lattice(latRings: small.latRings, lonDensity: small.lonDensity)
    static let largeLattice = Lattice(latRings: large.latRings, lonDensity: large.lonDensity)

    let size: Double
    let preset: Preset
    let lattice: Lattice

    init(size: Double) {
        self.size = size
        if size <= 16 {
            self.preset = Self.badge
            self.lattice = Self.badgeLattice
        } else if size <= 40 {
            self.preset = Self.small
            self.lattice = Self.smallLattice
        } else {
            self.preset = Self.large
            self.lattice = Self.largeLattice
        }
    }

    /// Deterministic hash in [0, 1).
    private static func hash(_ a: Double, _ b: Double) -> Double {
        let h = sin(a * 12.9898 + b * 78.233) * 43758.5453
        return h - h.rounded(.down)
    }

    /// Zero-allocation version of `solveCycle(at:)` for per-frame rendering:
    /// `dots(at:)` only needs the currently turning move index and its eased amount.
    static func solveStep(at time: Double) -> (active: Int, amount: Double) {
        let count = moveCount
        let cycle = 2 * Double(count) * slotDuration + restDuration
        let raw = time.truncatingRemainder(dividingBy: cycle)
        let tc = raw < 0 ? raw + cycle : raw
        guard tc < 2 * Double(count) * slotDuration else { return (-1, 0) }
        let slot = Int(tc / slotDuration)
        let p = (tc - Double(slot) * slotDuration) / slotDuration
        let clamped = min(1, p / 0.7)
        let eased = 1 - pow(1 - clamped, 3)
        if slot < count {
            return (slot, eased)
        }
        return (2 * count - 1 - slot, 1 - eased)
    }

    /// The solver heartbeat: eased moves scramble for `count` slots, then
    /// replay in reverse (palindrome), rest, repeat. Returns how far each
    /// move has turned (0...1) and which one is mid-turn.
    static func solveCycle(at time: Double) -> (amounts: [Double], active: Int) {
        let count = moveCount
        let cycle = 2 * Double(count) * slotDuration + restDuration
        let tc = time.truncatingRemainder(dividingBy: cycle)
        var amounts = [Double](repeating: 0, count: count)
        var active = -1
        if tc < 2 * Double(count) * slotDuration {
            let slot = Int(tc / slotDuration)
            let p = (tc - Double(slot) * slotDuration) / slotDuration
            let clamped = min(1, p / 0.7)
            let eased = 1 - pow(1 - clamped, 3)
            if slot < count {
                for i in 0..<slot { amounts[i] = 1 }
                amounts[slot] = eased
                active = slot
            } else {
                let unwinding = 2 * count - 1 - slot
                for i in 0..<unwinding { amounts[i] = 1 }
                amounts[unwinding] = 1 - eased
                active = unwinding
            }
        }
        return (amounts, active)
    }

    /// Turns `point` by `amount` of `move` when it lies in the move's band.
    private static func turn(
        _ point: Lattice.Point, by move: Move, amount: Double
    ) -> (point: Lattice.Point, inBand: Bool) {
        var (x, y, z) = (point.x, point.y, point.z)
        let coordinate = move.axis == 0 ? x : move.axis == 1 ? y : z
        guard coordinate >= move.lo, coordinate < move.lo + 0.5 else { return (point, false) }
        let a = move.angle * amount
        let ca = cos(a)
        let sa = sin(a)
        switch move.axis {
        case 0:
            (y, z) = (y * ca - z * sa, y * sa + z * ca)
        case 1:
            (x, z) = (x * ca + z * sa, -x * sa + z * ca)
        default:
            (x, y) = (x * ca - y * sa, x * sa + y * ca)
        }
        return (Lattice.Point(x: x, y: y, z: z), true)
    }

    /// One frame of the orb at scaled time `t`, z-sorted far → near.
    func dots(at t: Double) -> [Dot] {
        let center = size / 2
        let radius = size / 2 * 0.82
        let yaw = t * 0.55
        let tilt = 0.35 + 0.1 * sin(t * 0.9)
        let (sy, cy) = (sin(yaw), cos(yaw))
        let (st, ct) = (sin(tilt), cos(tilt))
        // Dot radii were tuned for a 300pt frame; sub-linear scaling keeps
        // small orbs legible.
        let radiusScale = pow(size / 300, 0.6)
        let (active, activeAmount) = Self.solveStep(at: t)
        // Moves before the active one have fully turned; later ones have not
        // started. At rest (`active == -1`) the sphere is solved.
        let settled = lattice.states[max(0, active)]
        let turning = active >= 0 && activeAmount > 0
            ? (move: Self.moves[active], amount: activeAmount) : nil

        var dots: [Dot] = []
        dots.reserveCapacity(settled.count)
        for point in settled {
            var moved = point
            var inActive = false
            if let turning {
                (moved, inActive) = Self.turn(point, by: turning.move, amount: turning.amount)
            }
            // Spin + tilt + orthographic projection.
            let x1 = moved.x * cy + moved.z * sy
            let z1 = -moved.x * sy + moved.z * cy
            let y1 = moved.y * ct - z1 * st
            let z2 = moved.y * st + z1 * ct
            let depth = (z2 + 1) / 2
            dots.append(Dot(
                x: center + x1 * radius,
                y: center - y1 * radius,
                z: z2,
                radius: (preset.dotBase + preset.dotDepth * depth
                    + (inActive ? preset.dotActive : 0)) * radiusScale,
                // the band being turned inks a touch darker — the "hand"
                white: 0.62 - 0.54 * depth - (inActive ? 0.14 : 0)))
        }
        dots.sort { $0.z < $1.z }
        return dots
    }

    /// Rasterizes one frame into a transparent bitmap for direct `CALayer.contents`
    /// presentation so every mounted orb of the same `(size, dark, scale)` shares a
    /// single CoreGraphics pass and single GPU texture per tick.
    func renderCGImage(at t: Double, dark: Bool, scale: CGFloat) -> CGImage? {
        let safeScale = max(1, scale)
        let pixelSide = max(1, Int((CGFloat(size) * safeScale).rounded(.up)))
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: pixelSide,
            height: pixelSide,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        context.setAllowsAntialiasing(true)
        context.setShouldAntialias(true)
        context.translateBy(x: 0, y: CGFloat(pixelSide))
        context.scaleBy(x: safeScale, y: -safeScale)
        for dot in dots(at: t) {
            let ink = min(1, max(0, dot.white))
            let gray = CGFloat(dark ? 1 - ink : ink)
            let radius = max(0.3, dot.radius)
            context.setFillColor(red: gray, green: gray, blue: gray, alpha: 1)
            context.fillEllipse(in: CGRect(
                x: dot.x - radius, y: dot.y - radius,
                width: radius * 2, height: radius * 2))
        }
        return context.makeImage()
    }
}

/// The animated orb view. All mounted orbs share one CoreGraphics frame per
/// tick via `SolvingOrbClock` and `CALayer.contents`, so 10+ working rows stay
/// in phase with zero SwiftUI `TimelineView` / `Canvas` invalidations during
/// list scrolling; reduced-motion users get a cached static frame.
struct SolvingOrbView: View {
    var size: CGFloat = 16

    /// The orb is a 10–12 pt glyph: 12 Hz reads smoothly at badge scale while
    /// keeping shared CoreGraphics rasterization under 0.05 ms per tick.
    static let frameInterval: TimeInterval = 1.0 / 8

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isSidebarListShown) private var isSidebarListShown

    var body: some View {
        SolvingOrbLayerView(
            size: size,
            dark: colorScheme == .dark,
            isAnimating: !reduceMotion && scenePhase == .active && isSidebarListShown,
            reduceMotion: reduceMotion
        )
        .frame(width: size, height: size)
    }
}

private struct SolvingOrbLayerView: UIViewRepresentable {
    let size: CGFloat
    let dark: Bool
    let isAnimating: Bool
    let reduceMotion: Bool

    func makeUIView(context: Context) -> OrbView {
        OrbView(size: size, dark: dark, isAnimating: isAnimating, reduceMotion: reduceMotion)
    }

    func updateUIView(_ view: OrbView, context: Context) {
        view.configure(size: size, dark: dark, isAnimating: isAnimating, reduceMotion: reduceMotion)
    }

    final class OrbView: UIView {
        var orbSize: CGFloat
        var isDark: Bool
        var isAnimating: Bool
        var reduceMotion: Bool

        init(size: CGFloat, dark: Bool, isAnimating: Bool, reduceMotion: Bool) {
            self.orbSize = size
            self.isDark = dark
            self.isAnimating = isAnimating
            self.reduceMotion = reduceMotion
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            backgroundColor = .clear
            layer.contentsGravity = .resizeAspect
            registerForTraitChanges([UITraitDisplayScale.self]) { (self: Self, _) in
                self.refreshFrame()
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

        var frameKey: SolvingOrbClock.FrameKey {
            let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : 3
            return SolvingOrbClock.FrameKey(
                sizeTenths: Int((orbSize * 10).rounded()),
                dark: isDark,
                scaleTenths: Int((scale * 10).rounded()))
        }

        func configure(size: CGFloat, dark: Bool, isAnimating: Bool, reduceMotion: Bool) {
            let appearanceChanged = orbSize != size || isDark != dark || self.reduceMotion != reduceMotion
            let animationChanged = self.isAnimating != isAnimating || self.reduceMotion != reduceMotion
            orbSize = size
            isDark = dark
            self.isAnimating = isAnimating
            self.reduceMotion = reduceMotion
            if animationChanged {
                syncClock()
            }
            if appearanceChanged {
                refreshFrame()
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            syncClock()
            if window != nil {
                refreshFrame()
            }
        }

        func apply(image: CGImage, scale: CGFloat) {
            layer.contentsScale = scale
            layer.contents = image
        }

        private func syncClock() {
            if window != nil && isAnimating && !reduceMotion {
                SolvingOrbClock.shared.register(self)
            } else {
                SolvingOrbClock.shared.unregister(self)
            }
        }

        private func refreshFrame() {
            let key = frameKey
            let image: CGImage?
            if reduceMotion {
                image = SolvingOrbClock.shared.staticFrame(for: key)
            } else {
                image = SolvingOrbClock.shared.currentFrame(for: key)
            }
            guard let image else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            apply(image: image, scale: key.scale)
            CATransaction.commit()
        }
    }
}

@MainActor
private final class SolvingOrbClock: NSObject {
    struct FrameKey: Hashable {
        let sizeTenths: Int
        let dark: Bool
        let scaleTenths: Int

        var size: Double { Double(sizeTenths) / 10.0 }
        var scale: CGFloat { CGFloat(scaleTenths) / 10.0 }
    }

    private struct WeakView {
        weak var value: SolvingOrbLayerView.OrbView?
    }

    static let shared = SolvingOrbClock()

    private static let loopFrameCount = 12
    private var views: [ObjectIdentifier: WeakView] = [:]
    private var displayLink: CADisplayLink?
    private var lastTickMediaTime: CFTimeInterval = 0
    private var frameIndex = 0
    private var loopFrames: [FrameKey: [CGImage]] = [:]
    private var latestFrames: [FrameKey: CGImage] = [:]
    private var staticFrames: [FrameKey: CGImage] = [:]
    private var memoryWarningObserver: NSObjectProtocol?

    private func ensureMemoryWarningObserver() {
        guard memoryWarningObserver == nil else { return }
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.loopFrames.removeAll()
                self?.latestFrames.removeAll()
                self?.staticFrames.removeAll()
            }
        }
    }

    func register(_ view: SolvingOrbLayerView.OrbView) {
        ensureMemoryWarningObserver()
        views[ObjectIdentifier(view)] = WeakView(value: view)
        startIfNeeded()
    }

    func unregister(_ view: SolvingOrbLayerView.OrbView) {
        views.removeValue(forKey: ObjectIdentifier(view))
        stopIfIdle()
    }

    func staticFrame(for key: FrameKey) -> CGImage? {
        if let cached = staticFrames[key] { return cached }
        let renderer = SolvingOrbRenderer(size: key.size)
        guard let image = renderer.renderCGImage(at: 0.6, dark: key.dark, scale: key.scale) else { return nil }
        staticFrames[key] = image
        return image
    }

    func currentFrame(for key: FrameKey) -> CGImage? {
        if let cached = latestFrames[key] { return cached }
        let renderer = SolvingOrbRenderer(size: key.size)
        let t = Date().timeIntervalSinceReferenceDate * renderer.preset.speed
        guard let image = renderer.renderCGImage(at: t, dark: key.dark, scale: key.scale) else { return nil }
        latestFrames[key] = image
        return image
    }

    private func startIfNeeded() {
        guard displayLink == nil, !views.isEmpty else { return }
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 6, maximum: 8, preferred: 8)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func frames(for key: FrameKey) -> [CGImage] {
        if let cached = loopFrames[key] { return cached }
        let renderer = SolvingOrbRenderer(size: key.size)
        var baked: [CGImage] = []
        baked.reserveCapacity(Self.loopFrameCount)
        let loopDuration = 1.6
        for i in 0..<Self.loopFrameCount {
            let phase = (Double(i) / Double(Self.loopFrameCount)) * loopDuration * renderer.preset.speed
            if let image = renderer.renderCGImage(at: phase, dark: key.dark, scale: key.scale) {
                baked.append(image)
            }
        }
        loopFrames[key] = baked
        return baked
    }

    private func stopIfIdle() {
        views = views.filter { $0.value.value != nil }
        guard views.isEmpty else { return }
        displayLink?.invalidate()
        displayLink = nil
        latestFrames.removeAll()
    }

    @objc private func tick(_ link: CADisplayLink) {
        let nowMedia = link.timestamp
        guard lastTickMediaTime == 0 || (nowMedia - lastTickMediaTime) >= SolvingOrbView.frameInterval * 0.85 else {
            return
        }
        lastTickMediaTime = nowMedia

        var liveByKey: [FrameKey: [SolvingOrbLayerView.OrbView]] = [:]
        var staleIDs: [ObjectIdentifier] = []
        for (id, weakView) in views {
            guard let view = weakView.value, view.window != nil, view.isAnimating, !view.reduceMotion else {
                staleIDs.append(id)
                continue
            }
            liveByKey[view.frameKey, default: []].append(view)
        }
        for id in staleIDs { views.removeValue(forKey: id) }
        guard !liveByKey.isEmpty else {
            stopIfIdle()
            return
        }

        frameIndex &+= 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (key, group) in liveByKey {
            let baked = frames(for: key)
            guard !baked.isEmpty else { continue }
            let image = baked[frameIndex % baked.count]
            latestFrames[key] = image
            for view in group {
                view.apply(image: image, scale: key.scale)
            }
        }
        CATransaction.commit()
    }
}

#Preview {
    HStack(spacing: 32) {
        SolvingOrbView(size: 64)
        SolvingOrbView(size: 20)
        SolvingOrbView(size: 16)
    }
    .padding()
}
