import SwiftUI
import UIKit

/// SwiftUI's handle on `ChatTimelineController`.
struct ChatTimelineView: UIViewControllerRepresentable {
    let state: ChatTimelineState
    var timelineModel: ChatTimelineModel? = nil
    /// Incremented after a send: follow the newest row again, unanimated.
    let followRequest: Int
    /// Incremented by the floating Collapse Steps button.
    var collapseRequest: Int = 0
    /// Incremented by the floating Jump to Latest button.
    var jumpToLatestRequest: Int = 0
    /// Height of the chrome floating over the list's top edge.
    var topObstruction: CGFloat = 0
    /// Where the chrome floating over the list's bottom edge begins. Through
    /// a relay, since it changes on every frame of the keyboard's motion.
    var bottomEdge = ChatTimelineBottomEdge()
    /// Room at the trailing edge rows end short of, for chrome floating
    /// over it; the list still runs to the edge.
    var trailingReserve: CGFloat = 0
    /// Chat's own text size; nil follows the system's.
    var textSize: DynamicTypeSize?
    var textPercent = ChatTextSettings.defaultPercent
    var density = AgentDisplayDensity.defaultValue
    var font: ChatFontOption = .system
    var reading: ChatReadingStyle = .proportional
    /// A placeholder covers the list. SwiftUI's `accessibilityHidden` on
    /// this view leaves the collection view's rows in the accessibility
    /// tree, rows the screen doesn't show. (A refused Send's "Sending…"
    /// that stayed in UI tests' tree under the placeholder was a cell UIKit
    /// kept for reuse: `ChatTimelineController` empties those.)
    var hidesFromAccessibility = false
    let actions: ChatTimelineActions

    func makeCoordinator() -> Coordinator {
        Coordinator(
            followRequest: followRequest,
            collapseRequest: collapseRequest,
            jumpToLatestRequest: jumpToLatestRequest)
    }

    func makeUIViewController(context: Context) -> ChatTimelineController {
        let controller = ChatTimelineController(actions: actions)
        controller.timelineModel = timelineModel
        controller.setTypography(size: textSize, font: font, percent: textPercent, density: density, reading: reading)
        controller.setTopObstruction(topObstruction)
        bottomEdge.controller = controller
        controller.setTrailingReserve(trailingReserve)
        controller.view.accessibilityElementsHidden = hidesFromAccessibility
        controller.apply(state)
        return controller
    }

    func updateUIViewController(_ controller: ChatTimelineController, context: Context) {
        controller.updateActions(actions)
        controller.timelineModel = timelineModel
        controller.setTypography(size: textSize, font: font, percent: textPercent, density: density, reading: reading)
        controller.setTopObstruction(topObstruction)
        bottomEdge.controller = controller
        controller.setTrailingReserve(trailingReserve)
        controller.view.accessibilityElementsHidden = hidesFromAccessibility
        controller.apply(state)
        let coordinator = context.coordinator
        if coordinator.followRequest != followRequest {
            coordinator.followRequest = followRequest
            controller.followLatest()
        }
        if coordinator.collapseRequest != collapseRequest {
            coordinator.collapseRequest = collapseRequest
            controller.collapseCurrentTrajectory()
        }
        if coordinator.jumpToLatestRequest != jumpToLatestRequest {
            coordinator.jumpToLatestRequest = jumpToLatestRequest
            controller.jumpToLatest()
        }
    }

    @MainActor
    final class Coordinator {
        var followRequest: Int
        var collapseRequest: Int
        var jumpToLatestRequest: Int

        init(followRequest: Int, collapseRequest: Int, jumpToLatestRequest: Int) {
            self.followRequest = followRequest
            self.collapseRequest = collapseRequest
            self.jumpToLatestRequest = jumpToLatestRequest
        }
    }
}

/// Centered Liquid Glass control that returns the reader to the newest row
/// once they scroll up away from the tail.
struct ChatJumpToLatestButton: View {
    let isVisible: Bool
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            ChatFloatingIcon(systemImage: "arrow.down")
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Jump to Latest")
        .accessibilityHint("Scrolls to the newest message in this conversation.")
        .accessibilityIdentifier("chat.jump-to-latest")
        .opacity(isVisible ? 1 : 0)
        .scaleEffect(isVisible || reduceMotion ? 1 : 0.88)
        .allowsHitTesting(isVisible)
        .accessibilityHidden(!isVisible)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: isVisible)
    }
}

/// Stays reachable while the reader is deep inside expanded steps.
struct ChatCollapseTrajectoryButton: View {
    let isVisible: Bool
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            ChatFloatingIcon(systemImage: "arrow.down.and.line.horizontal.and.arrow.up")
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Collapse Current Trajectory")
        .accessibilityHint("Collapses this turn's reasoning and tool details and brings its summary into view.")
        .accessibilityIdentifier("chat.collapse-trajectory")
        .opacity(isVisible ? 1 : 0)
        .allowsHitTesting(isVisible)
        .accessibilityHidden(!isVisible)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isVisible)
    }
}

/// A glyph for Chat's floating buttons: a circle on the detail header's
/// glass, held a little more solid where it floats over the conversation's
/// text, and smaller than the header's controls so it hides less of it.
/// Taps still land anywhere in a control-sized square around it.
private struct ChatFloatingIcon: View {
    static let glassOpacity: Double = 0.9
    static let diameter: CGFloat = 36

    let systemImage: String

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.primary)
            .frame(width: Self.diameter, height: Self.diameter)
            .headerGlass(in: .circle, opacity: Self.glassOpacity)
            .frame(width: AgentDetailHeader.controlSize, height: AgentDetailHeader.controlSize)
            .contentShape(.rect)
    }
}

/// Hands the list where the bottom chrome begins without invalidating any
/// view: the surface around the list would otherwise re-evaluate on every frame
/// of the keyboard's motion, which holds the motion to about 20Hz.
@MainActor
final class ChatTimelineBottomEdge {
    weak var controller: ChatTimelineController? {
        didSet { apply() }
    }
    private var edge: CGFloat?
    private var keyboardLift: CGFloat = 0
    private var keyboardIsFalling = false

    func update(edge: CGFloat?, keyboardLift: CGFloat, keyboardIsFalling: Bool) {
        self.edge = edge
        self.keyboardLift = keyboardLift
        self.keyboardIsFalling = keyboardIsFalling
        apply()
    }

    private func apply() {
        controller?.setBottomEdge(edge, keyboardLift: keyboardLift, keyboardIsFalling: keyboardIsFalling)
    }
}
