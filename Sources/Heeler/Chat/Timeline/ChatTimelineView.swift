import SwiftUI
import UIKit

/// SwiftUI's handle on `ChatTimelineController`. The rows come from
/// `timelineModel`, which the controller observes itself, so a streamed token
/// never re-evaluates SwiftUI; `state` is for a caller without a model.
struct ChatTimelineView: UIViewControllerRepresentable {
    var state: ChatTimelineState? = nil
    var timelineModel: ChatTimelineModel? = nil
    /// Incremented after a send: follow the newest row again, unanimated.
    let followRequest: Int
    /// Incremented by the floating Collapse Steps button.
    var collapseRequest: Int = 0
    /// Incremented by the floating Jump to Latest button.
    var jumpToLatestRequest: Int = 0
    /// Updated when the user taps the sticky user message bar to jump back to it.
    var scrollToRowRequest = ChatScrollToRowRequest()
    /// Height of the chrome floating over the list's top edge.
    var topObstruction: CGFloat = 0
    /// Visual bottom y (in collection-view coordinates) of a sticky user prompt
    /// nestled beside the camera above `topObstruction`; nil uses `adjustedContentInset.top`.
    var stickyTopReferenceY: CGFloat? = nil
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
            jumpToLatestRequest: jumpToLatestRequest,
            scrollToRowNonce: scrollToRowRequest.nonce)
    }

    func makeUIViewController(context: Context) -> ChatTimelineController {
        let controller = ChatTimelineController(actions: actions)
        controller.timelineModel = timelineModel
        controller.setTypography(size: textSize, font: font, percent: textPercent, density: density, reading: reading)
        controller.setTopObstruction(topObstruction)
        controller.setStickyTopReferenceY(stickyTopReferenceY)
        bottomEdge.controller = controller
        controller.setTrailingReserve(trailingReserve)
        controller.view.accessibilityElementsHidden = hidesFromAccessibility
        if let first = timelineModel?.latest ?? state {
            controller.apply(first)
        }
        return controller
    }

    func updateUIViewController(_ controller: ChatTimelineController, context: Context) {
        controller.updateActions(actions)
        controller.timelineModel = timelineModel
        controller.setTypography(size: textSize, font: font, percent: textPercent, density: density, reading: reading)
        controller.setTopObstruction(topObstruction)
        controller.setStickyTopReferenceY(stickyTopReferenceY)
        bottomEdge.controller = controller
        controller.setTrailingReserve(trailingReserve)
        controller.view.accessibilityElementsHidden = hidesFromAccessibility
        if timelineModel == nil, let state {
            // A cell resized inside SwiftUI's update keeps drawing its old content.
            Task { [weak controller] in controller?.applyUnlessOutdated(state) }
        }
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
        if coordinator.scrollToRowNonce != scrollToRowRequest.nonce {
            coordinator.scrollToRowNonce = scrollToRowRequest.nonce
            if let rowID = scrollToRowRequest.rowID {
                controller.scrollToRow(rowID)
            }
        }
    }

    @MainActor
    final class Coordinator {
        var followRequest: Int
        var collapseRequest: Int
        var jumpToLatestRequest: Int
        var scrollToRowNonce: Int

        init(followRequest: Int, collapseRequest: Int, jumpToLatestRequest: Int, scrollToRowNonce: Int) {
            self.followRequest = followRequest
            self.collapseRequest = collapseRequest
            self.jumpToLatestRequest = jumpToLatestRequest
            self.scrollToRowNonce = scrollToRowNonce
        }
    }
}

/// Request token passed into `ChatTimelineView` to scroll smoothly to one row.
struct ChatScrollToRowRequest: Equatable, Sendable {
    var nonce: Int = 0
    var rowID: ChatRowID?
}

/// The user message currently pinned to the top of the Chat reading viewport
/// after its bubble has scrolled past the top edge.
struct ChatStickyUserMessage: Equatable, Sendable {
    let id: ChatRowID
    let commandName: String?
    let text: String
    let attachmentSummary: String?

    init(id: ChatRowID, commandName: String? = nil, text: String, attachmentSummary: String? = nil) {
        self.id = id
        self.commandName = commandName
        self.text = text
        self.attachmentSummary = attachmentSummary
    }

    init?(row: ChatRow) {
        switch row.content {
        case .user(let message):
            let commandName = message.command.map { "/\($0.name)" }
            let rawText: String
            if let marked = row.precomputedMarkedText {
                rawText = String(marked.characters)
            } else if let command = message.command {
                rawText = command.arguments
            } else {
                rawText = message.text
            }
            let normalized = Self.normalizedPreviewText(rawText)
            let summary = Self.attachmentSummary(
                imageCount: message.imageCount,
                attachmentLabels: message.attachmentLabels,
                displayedText: normalized)
            guard commandName != nil || !normalized.isEmpty || summary != nil else { return nil }
            self.id = row.id
            self.commandName = commandName
            self.text = normalized
            self.attachmentSummary = summary
        case .pending(let echo):
            let rawText = row.precomputedMarkedText.map { String($0.characters) } ?? echo.text
            let normalized = Self.normalizedPreviewText(rawText)
            let summary = Self.attachmentSummary(
                imageCount: echo.stagedImagePaths.count,
                attachmentLabels: [],
                displayedText: normalized)
            guard !normalized.isEmpty || summary != nil else { return nil }
            self.id = row.id
            self.commandName = nil
            self.text = normalized
            self.attachmentSummary = summary
        case .notice(let notice):
            guard let command = notice.userCommandText else { return nil }
            let normalized = Self.normalizedPreviewText(command)
            guard !normalized.isEmpty else { return nil }
            self.id = row.id
            self.commandName = nil
            self.text = normalized
            self.attachmentSummary = nil
        default:
            return nil
        }
    }

    /// Collapses newlines and runs of whitespace into single spaces so multi-paragraph
    /// prompts use the compact two-line sticky bar efficiently.
    static func normalizedPreviewText(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        var result = ""
        result.reserveCapacity(min(trimmed.count, 320))
        var inWhitespace = false
        var scalarCount = 0
        let maxPreviewScalars = 320
        for scalar in trimmed.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if !inWhitespace {
                    result.append(" ")
                    inWhitespace = true
                    scalarCount += 1
                }
            } else {
                result.unicodeScalars.append(scalar)
                inWhitespace = false
                scalarCount += 1
            }
            if scalarCount >= maxPreviewScalars {
                break
            }
        }
        return result.trimmingCharacters(in: .whitespaces)
    }

    private static func attachmentSummary(
        imageCount: Int,
        attachmentLabels: [String],
        displayedText: String
    ) -> String? {
        var parts: [String] = []
        if imageCount > 0, !displayedText.contains("[Image #") {
            parts.append(
                imageCount == 1
                    ? String(localized: "1 image")
                    : String(localized: "\(imageCount) images"))
        }
        if let first = attachmentLabels.first {
            if attachmentLabels.count == 1 {
                parts.append(first)
            } else {
                parts.append(String(localized: "\(first) +\(attachmentLabels.count - 1)"))
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// Pure geometry resolver deciding which user message sticks to the top of the
/// reading viewport for a given scroll position.
enum ChatStickyUserMessageResolver {
    /// Minimum vertical clearance below `visibleTop` before the next user bubble
    /// starts, preventing the previous turn's sticky bar from overlapping the
    /// incoming user message as it approaches the top edge.
    static let defaultNextMessageClearance: CGFloat = 52
    /// Smaller cushion used when the sticky bar is nestled beside the camera above
    /// the main reading column, so `visibleTop` already aligns with the bar's bottom edge.
    static let nestledNextMessageClearance: CGFloat = 12
    /// Sub-pixel tolerance when checking whether a user bubble has exited the top edge.
    static let exitedTopTolerance: CGFloat = 2

    /// Returns the row index in `geometry` of the user message that should stick
    /// at the top of the viewport, or `nil` when no message should stick.
    static func activeUserRowIndex(
        userRowIndices: [Int],
        geometry: ChatTimelineGeometry,
        visibleTop: CGFloat,
        topSpacing: (Int) -> CGFloat,
        nextMessageClearance: CGFloat = defaultNextMessageClearance
    ) -> Int? {
        guard !userRowIndices.isEmpty else { return nil }

        // Binary search for the last user row whose clamped bubble top lies above `visibleTop`.
        // Clamping to `maxY(at:)` guarantees strict monotonicity even for zero-height edge cases.
        var low = 0
        var high = userRowIndices.count
        while low < high {
            let mid = low + (high - low) / 2
            let rowIndex = userRowIndices[mid]
            let bubbleTop = min(geometry.minY(at: rowIndex) + max(0, topSpacing(rowIndex)), geometry.maxY(at: rowIndex))
            if bubbleTop < visibleTop - 0.5 {
                low = mid + 1
            } else {
                high = mid
            }
        }

        let candidatePos = low - 1
        guard candidatePos >= 0 else { return nil }
        let candidateRow = userRowIndices[candidatePos]

        // Hide while the candidate's own real bubble is still visible on screen so it is
        // never duplicated or partially covered while reading a multi-line prompt.
        guard geometry.maxY(at: candidateRow) <= visibleTop + exitedTopTolerance else {
            return nil
        }

        // Yield cleanly when the next user bubble sits inside the sticky bar's top band.
        let nextPos = candidatePos + 1
        if nextPos < userRowIndices.count {
            let nextRow = userRowIndices[nextPos]
            let nextBubbleTop = min(geometry.minY(at: nextRow) + max(0, topSpacing(nextRow)), geometry.maxY(at: nextRow))
            if nextBubbleTop < visibleTop + nextMessageClearance {
                return nil
            }
        }

        return candidateRow
    }
}

/// Where `ChatStickyUserMessageBar` sits at the top of a Chat surface.
enum ChatStickyHeaderPlacement: Equatable, Sendable {
    /// Full reading-column pill directly beneath the status bar / banners.
    case standard(topPadding: CGFloat)
    /// Compact pill nestled inside the unobstructed band beside the camera and
    /// corner status cluster (e.g. iPhone Duo portrait panels). `frame` is in
    /// window coordinates.
    case nestledBesideCamera(frame: CGRect)

    /// Minimum horizontal room required before nestling beside the camera;
    /// narrower slots (such as when a Live Activity crowds the bar) fall back to `.standard`.
    static let minimumNestledWidth: CGFloat = 180
    /// Fallback slot height when UIKit does not report a `LayoutRegion.bar` rect.
    static let fallbackNestledHeight: CGFloat = 44

    /// Visual bottom y (in window coordinates) of the nestled pill, or nil for `.standard`.
    var nestledVisualBottom: CGFloat? {
        switch self {
        case .standard: nil
        case .nestledBesideCamera(let frame): frame.maxY
        }
    }

    static func resolve(
        windowBounds: CGRect,
        statusBarInset: CGFloat,
        topInset: CGFloat,
        headerObstruction: CGFloat,
        bannerHeight: CGFloat,
        cameraSideFrame: CGRect?,
        isDuoInnerPortrait: Bool,
        isDuoOuterDisplay: Bool,
        isAccessibilityTextSize: Bool = false
    ) -> Self {
        let standardTop = topInset + headerObstruction + bannerHeight + 4
        guard !isAccessibilityTextSize else {
            return .standard(topPadding: standardTop)
        }

        if let frame = cameraSideFrame {
            if frame.width >= minimumNestledWidth,
               frame.height >= 32,
               bannerHeight == 0 || frame.maxY <= topInset + headerObstruction
            {
                return .nestledBesideCamera(frame: frame)
            }
            // UIKit measured the live camera-side bar (including any Live Activity);
            // if it is too narrow to fit the prompt, fall back below topInset rather
            // than overlapping the system bar.
            return .standard(topPadding: standardTop)
        }

        let isDuoPortrait =
            (isDuoInnerPortrait || (isDuoOuterDisplay && windowBounds.height > windowBounds.width))
            && windowBounds.width > 0
            && statusBarInset >= 36
        if isDuoPortrait {
            let leading = ChatTimelineMetrics.horizontalPadding
            let trailing = AgentStatusBarScrimStyle.duoCornerWidth + 8
            let availableWidth = windowBounds.width - leading - trailing
            let height = min(fallbackNestledHeight, max(36, statusBarInset - 8))
            let minY = max(6, min(18, (statusBarInset - height) / 2))
            let fallbackFrame = CGRect(
                x: windowBounds.minX + leading,
                y: windowBounds.minY + minY,
                width: availableWidth,
                height: height)
            if availableWidth >= minimumNestledWidth,
               bannerHeight == 0 || fallbackFrame.maxY <= topInset + headerObstruction
            {
                return .nestledBesideCamera(frame: fallbackFrame)
            }
        }

        return .standard(topPadding: standardTop)
    }
}

/// Compact sticky header pinned at the top of Chat mode showing the active turn's
/// user prompt once it scrolls past the top edge, matching agy's sticky prompt bar.
struct ChatStickyUserMessageBar: View {
    let message: ChatStickyUserMessage?
    var placement: ChatStickyHeaderPlacement = .standard(topPadding: 0)
    let onTap: (ChatRowID) -> Void

    @Environment(\.chatFonts) private var chatFonts
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        switch placement {
        case .standard(let topPadding):
            ZStack(alignment: .top) {
                if let message {
                    pillButton(for: message, isCompact: false)
                        .chatContentColumn()
                        .padding(.top, topPadding)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: message)
            .allowsHitTesting(message != nil)

        case .nestledBesideCamera(let frame):
            GeometryReader { proxy in
                let origin = proxy.frame(in: .global).origin
                ZStack(alignment: .leading) {
                    if let message {
                        pillButton(for: message, isCompact: true)
                            .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.96, anchor: .leading)))
                    }
                }
                .frame(width: frame.width, height: frame.height, alignment: .leading)
                .offset(x: frame.minX - origin.x, y: frame.minY - origin.y)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: message)
            }
            .frame(height: max(frame.maxY, 1))
            .allowsHitTesting(message != nil)
        }
    }

    private func pillButton(for message: ChatStickyUserMessage, isCompact: Bool) -> some View {
        let cornerRadius: CGFloat = isCompact ? 18 : 14
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let lineLimit = isCompact ? (dynamicTypeSize.isAccessibilitySize ? 1 : 2) : (dynamicTypeSize.isAccessibilitySize ? 3 : 2)
        return Button {
            onTap(message.id)
        } label: {
            HStack(alignment: .center, spacing: isCompact ? 6 : 8) {
                Image(systemName: "chevron.right")
                    .font(.system(size: isCompact ? 10 : 11, weight: .bold))
                    .foregroundStyle(ChatVisualStyle.emerald)
                    .accessibilityHidden(true)
                promptText(for: message)
                    .font(chatFonts.footnote)
                    .foregroundStyle(.primary)
                    .lineLimit(lineLimit)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: isCompact ? nil : .infinity, alignment: .leading)
                Image(systemName: "arrow.up")
                    .font(.system(size: isCompact ? 10 : 11, weight: .semibold))
                    .foregroundStyle(ChatVisualStyle.dimInk)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, isCompact ? 11 : 12)
            .padding(.vertical, isCompact ? 6 : 8)
            .background {
                ZStack {
                    shape.fill(.ultraThinMaterial)
                    shape.fill(ChatVisualStyle.userBubbleFill.opacity(colorScheme == .dark ? 0.88 : 0.92))
                }
            }
            .overlay {
                shape
                    .strokeBorder(ChatVisualStyle.userBubbleBorder, lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .shadow(
                color: .black.opacity(colorScheme == .dark ? 0.34 : 0.08),
                radius: 8,
                y: 3)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel(for: message))
        .accessibilityHint("Scrolls back to this message.")
        .accessibilityIdentifier("chat.sticky-user-message")
    }

    private func promptText(for message: ChatStickyUserMessage) -> Text {
        var combined: Text?
        if let commandName = message.commandName {
            let cmd = Text(verbatim: commandName)
                .fontDesign(.monospaced)
                .foregroundStyle(ChatVisualStyle.cyanInk)
            if message.text.isEmpty {
                combined = cmd
            } else {
                combined = cmd + Text(verbatim: " ") + Text(verbatim: message.text)
            }
        } else if !message.text.isEmpty {
            combined = Text(verbatim: message.text)
        }

        if let attachmentSummary = message.attachmentSummary {
            let attachment = Text(verbatim: attachmentSummary).foregroundStyle(.secondary)
            if let existing = combined {
                return existing + Text(verbatim: " · ").foregroundStyle(.secondary) + attachment
            }
            return attachment
        }
        return combined ?? Text(verbatim: "")
    }

    private func accessibilityLabel(for message: ChatStickyUserMessage) -> String {
        var parts: [String] = []
        if let commandName = message.commandName {
            if message.text.isEmpty {
                parts.append(commandName)
            } else {
                parts.append("\(commandName) \(message.text)")
            }
        } else if !message.text.isEmpty {
            parts.append(message.text)
        }
        if let attachmentSummary = message.attachmentSummary {
            parts.append(attachmentSummary)
        }
        let body = parts.joined(separator: ", ")
        return String(localized: "You: \(body)")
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
