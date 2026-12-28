import Observation
import SwiftUI
import UIKit

/// Splits transient connection recovery into an invisible quiet window (where
/// existing content stays painted and only a razor-thin shimmer indicates sync)
/// and an extended window (where explicit "Reconnecting…" chrome appears).
@MainActor
@Observable
final class ReconnectVisibilityGrace {
    enum Phase: Equatable, Sendable {
        case idle
        case quiet
        case extended
    }

    static let defaultQuietDuration: Duration = .seconds(2)

    private(set) var phase: Phase = .idle
    @ObservationIgnored private let quietDuration: Duration
    @ObservationIgnored private var escalationTask: Task<Void, Never>?

    init(quietDuration: Duration = ReconnectVisibilityGrace.defaultQuietDuration) {
        self.quietDuration = quietDuration
    }

    var isQuiet: Bool { phase == .quiet }
    var isExtended: Bool { phase == .extended }
    var isActive: Bool { phase != .idle }

    func update(isRecovering: Bool) {
        guard isRecovering else {
            escalationTask?.cancel()
            escalationTask = nil
            if phase != .idle {
                phase = .idle
            }
            return
        }
        guard phase == .idle else { return }
        phase = .quiet
        let duration = quietDuration
        escalationTask?.cancel()
        escalationTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: duration)
            } catch {
                return
            }
            guard let self, !Task.isCancelled, self.phase == .quiet else { return }
            self.escalationTask = nil
            self.phase = .extended
        }
    }

    func reset() {
        escalationTask?.cancel()
        escalationTask = nil
        phase = .idle
    }
}

/// Captures a compositor snapshot (`snapshotView(afterScreenUpdates: false)`) of
/// the live terminal container so Metal/Ghostty output stays painted across
/// foreground pipeline replacement instead of flashing blank black.
@MainActor
final class TerminalSnapshotHostBox {
    weak var containerView: UIView?

    func captureSnapshot() -> UIView? {
        guard let view = containerView,
              view.window != nil,
              view.bounds.width > 1,
              view.bounds.height > 1
        else { return nil }
        return view.snapshotView(afterScreenUpdates: false)
    }
}

/// Invisible zero-hit-test anchor placed inside the terminal container to capture
/// its hosting `UIView` for compositor snapshots.
struct TerminalSnapshotAnchorView: UIViewRepresentable {
    let hostBox: TerminalSnapshotHostBox

    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.onSuperviewChanged = { [weak hostBox] superview in
            hostBox?.containerView = superview
        }
        return view
    }

    func updateUIView(_ uiView: AnchorView, context: Context) {
        uiView.onSuperviewChanged = { [weak hostBox] superview in
            hostBox?.containerView = superview
        }
        if let superview = uiView.superview {
            hostBox.containerView = superview
        }
    }

    final class AnchorView: UIView {
        var onSuperviewChanged: (@MainActor (UIView?) -> Void)?

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            onSuperviewChanged?(superview)
        }
    }
}

/// Hosts a previously captured compositor snapshot `UIView` cleanly scaled to fill
/// the terminal canvas while the replacement surface warms up behind it.
struct TerminalReconnectSnapshotBridge: UIViewRepresentable {
    let snapshot: UIView

    func makeUIView(context: Context) -> ContainerView {
        let container = ContainerView()
        container.isUserInteractionEnabled = false
        container.backgroundColor = .clear
        container.clipsToBounds = true
        container.install(snapshot)
        return container
    }

    func updateUIView(_ uiView: ContainerView, context: Context) {
        uiView.install(snapshot)
    }

    final class ContainerView: UIView {
        private weak var installedSnapshot: UIView?

        func install(_ snapshot: UIView) {
            guard installedSnapshot !== snapshot else {
                snapshot.frame = bounds
                return
            }
            installedSnapshot?.removeFromSuperview()
            snapshot.removeFromSuperview()
            snapshot.frame = bounds
            snapshot.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            snapshot.isUserInteractionEnabled = false
            addSubview(snapshot)
            installedSnapshot = snapshot
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            installedSnapshot?.frame = bounds
        }
    }
}

/// A whisper-quiet 2 pt shimmer hairline used during brief reconnects and cache
/// syncs so recovery feels effortless without layout jumps or modal banners.
struct ReconnectShimmerHairline: View {
    let tint: Color
    var height: CGFloat = 2
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    private static let period: TimeInterval = 1.6

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 12.0, paused: reduceMotion || scenePhase != .active)) { context in
            let progress = reduceMotion
                ? 0.5
                : (context.date.timeIntervalSinceReferenceDate / Self.period)
                    .truncatingRemainder(dividingBy: 1)
            let normalized = progress < 0 ? progress + 1 : progress
            GeometryReader { proxy in
                let width = max(1, proxy.size.width)
                let beamWidth = max(64, width * 0.36)
                let travel = width + beamWidth
                let offsetX = (normalized * travel) - beamWidth
                ZStack(alignment: .leading) {
                    Rectangle()
                        .fill(tint.opacity(reduceMotion ? 0.22 : 0.08))
                    if !reduceMotion {
                        LinearGradient(
                            colors: [.clear, tint.opacity(0.45), .clear],
                            startPoint: .leading,
                            endPoint: .trailing)
                        .frame(width: beamWidth)
                        .offset(x: offsetX)
                    }
                }
            }
        }
        .frame(height: height)
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Subtle monochrome shimmer fill shared by terminal, chat, and list skeletons.
private struct SkeletonShimmerBar: View {
    let color: Color
    let cornerRadius: CGFloat
    let phase: Double
    let reduceMotion: Bool
    var baseOpacity: Double = 0.09
    var highlightOpacity: Double = 0.18

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if reduceMotion {
            shape.fill(color.opacity(baseOpacity))
        } else {
            let center = -0.35 + phase * 1.7
            let start = max(0, min(1, center - 0.28))
            let mid = max(0, min(1, center))
            let end = max(0, min(1, center + 0.28))
            shape.fill(
                LinearGradient(
                    stops: [
                        .init(color: color.opacity(baseOpacity), location: start),
                        .init(color: color.opacity(highlightOpacity), location: mid),
                        .init(color: color.opacity(baseOpacity), location: end),
                    ],
                    startPoint: .leading,
                    endPoint: .trailing))
        }
    }
}

/// Calm, theme-matched terminal skeleton shown during the first 2 seconds of a
/// cold attach (before any painted frame exists), avoiding a jarring blank screen
/// or full-screen connecting diagram on quick local/Tailscale connects.
struct TerminalReconnectSkeleton: View {
    let palette: TerminalThemePalette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    private static let period: TimeInterval = 1.85
    private static let lineWidths: [CGFloat] = [0.42, 0.78, 0.64, 0.86, 0.51, 0.72, 0.34]

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 12.0, paused: reduceMotion || scenePhase != .active)) { context in
            let raw = reduceMotion
                ? 0.5
                : (context.date.timeIntervalSinceReferenceDate / Self.period)
                    .truncatingRemainder(dividingBy: 1)
            let phase = raw < 0 ? raw + 1 : raw
            GeometryReader { proxy in
                let maxLineWidth = max(120, proxy.size.width - 36)
                VStack(alignment: .leading, spacing: 11) {
                    HStack(spacing: 8) {
                        SkeletonShimmerBar(
                            color: palette.foreground, cornerRadius: 3, phase: phase,
                            reduceMotion: reduceMotion, baseOpacity: 0.14, highlightOpacity: 0.26)
                            .frame(width: 12, height: 10)
                        SkeletonShimmerBar(
                            color: palette.foreground, cornerRadius: 4, phase: phase,
                            reduceMotion: reduceMotion, baseOpacity: 0.12, highlightOpacity: 0.22)
                            .frame(width: min(220, maxLineWidth * 0.48), height: 10)
                    }
                    .padding(.bottom, 6)

                    ForEach(Array(Self.lineWidths.enumerated()), id: \.offset) { index, fraction in
                        SkeletonShimmerBar(
                            color: palette.foreground, cornerRadius: 4, phase: phase,
                            reduceMotion: reduceMotion,
                            baseOpacity: index.isMultiple(of: 3) ? 0.06 : 0.09,
                            highlightOpacity: index.isMultiple(of: 3) ? 0.13 : 0.18)
                            .frame(width: maxLineWidth * fraction, height: 9)
                    }

                    Spacer(minLength: 16)

                    Rectangle()
                        .fill(palette.foreground.opacity(0.08))
                        .frame(height: 1)

                    HStack(spacing: 8) {
                        SkeletonShimmerBar(
                            color: palette.foreground, cornerRadius: 2, phase: phase,
                            reduceMotion: reduceMotion, baseOpacity: 0.18, highlightOpacity: 0.32)
                            .frame(width: 7, height: 13)
                        SkeletonShimmerBar(
                            color: palette.foreground, cornerRadius: 4, phase: phase,
                            reduceMotion: reduceMotion, baseOpacity: 0.08, highlightOpacity: 0.16)
                            .frame(width: min(160, maxLineWidth * 0.36), height: 10)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 20)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .background(palette.background)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Restrained monochrome conversation skeleton used while loading an uncached
/// Chat transcript, replacing a bare centered spinner.
struct ChatConversationSkeleton: View {
    let caption: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    private static let period: TimeInterval = 1.8

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 12.0, paused: reduceMotion || scenePhase != .active)) { context in
            let raw = reduceMotion
                ? 0.5
                : (context.date.timeIntervalSinceReferenceDate / Self.period)
                    .truncatingRemainder(dividingBy: 1)
            let phase = raw < 0 ? raw + 1 : raw
            GeometryReader { proxy in
                let columnWidth = min(proxy.size.width - 32, 640)
                VStack(alignment: .leading, spacing: 20) {
                    HStack {
                        Spacer(minLength: 48)
                        SkeletonShimmerBar(
                            color: .primary, cornerRadius: 16, phase: phase,
                            reduceMotion: reduceMotion, baseOpacity: 0.08, highlightOpacity: 0.15)
                            .frame(width: max(120, columnWidth * 0.52), height: 34)
                    }

                    VStack(alignment: .leading, spacing: 9) {
                        SkeletonShimmerBar(
                            color: .primary, cornerRadius: 5, phase: phase,
                            reduceMotion: reduceMotion)
                            .frame(width: max(140, columnWidth * 0.88), height: 11)
                        SkeletonShimmerBar(
                            color: .primary, cornerRadius: 5, phase: phase,
                            reduceMotion: reduceMotion)
                            .frame(width: max(120, columnWidth * 0.74), height: 11)
                        SkeletonShimmerBar(
                            color: .primary, cornerRadius: 5, phase: phase,
                            reduceMotion: reduceMotion)
                            .frame(width: max(90, columnWidth * 0.56), height: 11)
                    }

                    VStack(alignment: .leading, spacing: 9) {
                        SkeletonShimmerBar(
                            color: .primary, cornerRadius: 10, phase: phase,
                            reduceMotion: reduceMotion, baseOpacity: 0.06, highlightOpacity: 0.13)
                            .frame(width: max(160, columnWidth * 0.94), height: 54)
                        SkeletonShimmerBar(
                            color: .primary, cornerRadius: 5, phase: phase,
                            reduceMotion: reduceMotion)
                            .frame(width: max(100, columnWidth * 0.62), height: 11)
                    }

                    Spacer(minLength: 12)

                    Text(caption)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                }
                .frame(maxWidth: 640, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.top, 24)
                .padding(.bottom, 20)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
    }
}

/// Restrained skeleton list shown while the Console makes its initial Host
/// connection or fetches its first Agent/Terminal snapshot.
struct ConsoleListSkeleton: View {
    let caption: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isSidebarListShown) private var isSidebarListShown

    private static let period: TimeInterval = 1.85
    private static let titleFractions: [CGFloat] = [0.56, 0.44, 0.62, 0.49]
    private static let subtitleFractions: [CGFloat] = [0.76, 0.68, 0.82, 0.61]

    var body: some View {
        TimelineView(
            .animation(minimumInterval: 1.0 / 12.0, paused: reduceMotion || scenePhase != .active || !isSidebarListShown)
        ) { context in
            let raw = reduceMotion
                ? 0.5
                : (context.date.timeIntervalSinceReferenceDate / Self.period)
                    .truncatingRemainder(dividingBy: 1)
            let phase = raw < 0 ? raw + 1 : raw
            GeometryReader { proxy in
                let rowWidth = max(160, min(proxy.size.width - 32, 600))
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(0..<4, id: \.self) { index in
                        HStack(alignment: .top, spacing: 12) {
                            Circle()
                                .fill(Color.primary.opacity(0.12))
                                .frame(width: 8, height: 8)
                                .padding(.top, 5)
                            VStack(alignment: .leading, spacing: 7) {
                                HStack {
                                    SkeletonShimmerBar(
                                        color: .primary, cornerRadius: 5, phase: phase,
                                        reduceMotion: reduceMotion, baseOpacity: 0.10, highlightOpacity: 0.19)
                                        .frame(width: rowWidth * Self.titleFractions[index], height: 12)
                                    Spacer(minLength: 8)
                                    SkeletonShimmerBar(
                                        color: .primary, cornerRadius: 4, phase: phase,
                                        reduceMotion: reduceMotion, baseOpacity: 0.07, highlightOpacity: 0.14)
                                        .frame(width: 34, height: 10)
                                }
                                SkeletonShimmerBar(
                                    color: .primary, cornerRadius: 4, phase: phase,
                                    reduceMotion: reduceMotion, baseOpacity: 0.06, highlightOpacity: 0.13)
                                    .frame(width: rowWidth * Self.subtitleFractions[index], height: 10)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 13)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(Color(uiColor: .secondarySystemGroupedBackground).opacity(0.75)))
                    }

                    Spacer(minLength: 12)

                    Text(caption)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                }
                .frame(maxWidth: 600)
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
    }
}
