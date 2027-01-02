import SwiftUI
import UIKit

/// Controls over an Agent or terminal. On a horizontal screen separate glass
/// pieces float over the terminal: Back at the leading end, the Agent's title
/// beside it, and at the far end a More menu that stays put. On an iPhone Duo
/// vertical bar, native toolbar items hold Back, the surface switch and More,
/// leaving only the optional title over the content.
///
/// Back is the way out of a detail pushed over the list, on an iPhone or in
/// a compact iPad window, which the edge swipe alone never showed (#396).
/// Beside an iPad's sidebar there is nothing to go back to, so the header
/// keeps only its menu.
///
/// The menu holds the screen's actions and the item that folds or unfolds
/// the header, each titled in one word. Actions are plain values rather than
/// views, so a screen can leave out the ones it cannot offer.
///
/// An Agent that has Chat also shows a button for the surface it is not
/// showing, Chat or its terminal, sharing the menu's capsule on a horizontal
/// header and joining the native side bar on iPhone Duo, so the other surface
/// stays one tap away while the title is folded.
///
/// Level with a horizontal detail column bar, the menu and surface button
/// move into it as `AgentDetailHeaderBarControls`: the bar sits above the
/// screen and takes every touch across its row, so controls drawn under it
/// could not be pressed.
struct AgentDetailHeader: View {
    static let controlSize: CGFloat = 44
    /// How much of the glass shows, the rest letting output through.
    static let glassOpacity: Double = 0.9
    /// Buttons sharing a capsule sit closer than standalone ones.
    static let capsuleButtonWidth: CGFloat = 36
    static let capsuleInset: CGFloat = (controlSize - capsuleButtonWidth) / 2

    /// Where the header's top edge sits. Beside an iPad's sidebar it lines
    /// up with the detail column's bar, level with the sidebar's buttons and
    /// Show Sidebar, even while output starts below the bar; elsewhere it
    /// rides just below the output's top. A bar's buttons fill a control's
    /// height from its top edge, with the bar's remaining height below
    /// them, so the header starts at that edge rather than centering.
    static func top(outputTop: CGFloat, barRow: NavigationBarBand?) -> CGFloat {
        guard let barRow, levelsWithBar(barRow) else { return outputTop + 4 }
        return barRow.top
    }

    /// What a header that shares the bar's row leaves at each end for the bar's
    /// own controls.
    struct Slots: Equatable {
        var leading: CGFloat
        var trailing: CGFloat
    }

    /// The gap kept between the title and a bar control.
    static let barGap: CGFloat = 8
    /// The spacing of the header's own row, which the slots count in their gap.
    static let rowSpacing: CGFloat = 8

    /// The room the title leaves at each end: from the header's own edge to the
    /// bar's control that stands there, and a gap, however far in it stands. With
    /// no measured control, or with the header not measured yet, `fallback`.
    static func barSlots(
        frame: CGRect,
        band: NavigationBarBand?,
        fallback: CGFloat,
        leadingAccessoryMaxX: CGFloat? = nil
    ) -> Slots {
        guard frame.width > 0 else { return Slots(leading: fallback, trailing: fallback) }
        var slots = Slots(leading: fallback, trailing: fallback)
        let leadingEdge: CGFloat? = switch (band?.leadingMaxX, leadingAccessoryMaxX) {
        case (let a?, let b?): max(a, b)
        case (let a?, nil): a
        case (nil, let b?): b
        case (nil, nil): nil
        }
        if let edge = leadingEdge { slots.leading = max(0, edge - frame.minX + barGap) }
        if let edge = band?.trailingMinX { slots.trailing = max(0, frame.maxX - edge + barGap) }
        return slots
    }

    /// The least width a title capsule is worth drawing in (wide enough for a
    /// short ellipsized title when a leading queue alert pill shares the bar).
    static let minimumTitleWidth: CGFloat = 80
    /// Horizontal breathing room inside the title capsule and minimum pill width
    /// so short titles keep balanced pill proportions instead of collapsing to a circle.
    static let titlePillHorizontalPadding: CGFloat = 20
    static let coverTitlePillHorizontalPadding: CGFloat = 16
    static let minimumTitlePillWidth: CGFloat = 112

    /// Whether the title has room between the bar's controls. When it has not, it
    /// leaves the row, since a title that overlaps a control is worse than none.
    /// A header not measured yet is never hidden.
    static func titleFits(frame: CGRect, slots: Slots) -> Bool {
        guard frame.width > 0 else { return true }
        return frame.width - slots.leading - slots.trailing >= minimumTitleWidth
    }

    /// How far down from the top of the screen content may start, so nothing
    /// rests under the title capsule: the capsule's bottom edge and a gap.
    static func contentClearance(top: CGFloat) -> CGFloat {
        top + controlSize + 4
    }

    /// Minimum clear horizontal room between the leading and trailing header
    /// slots required before rendering the opportunistic usage capsule beside
    /// the title pill.
    static let minimumOpportunisticUsageWidth: CGFloat = 280

    /// Whether there is enough unobstructed room in the header row to show a
    /// compact subscription usage capsule beside the title pill without
    /// crowding the title, colliding with `Next (N)`, or cramping narrow bars.
    static func showsOpportunisticUsageBadge(
        frame: CGRect,
        slots: Slots,
        hasNextActionQueue: Bool,
        summary: AgentHeaderUsageSummary?
    ) -> Bool {
        guard frame.width > 0, !hasNextActionQueue,
            let badge = summary?.badgeText, !badge.isEmpty
        else { return false }
        return frame.width - slots.leading - slots.trailing >= minimumOpportunisticUsageWidth
    }

    /// Resolves where detail header actions live from the measured navigation
    /// bar band and vertical-toolbar environment.
    static func controlPlacement(
        barRow: NavigationBarBand?,
        usesVerticalToolbar: Bool
    ) -> AgentDetailHeaderControlPlacement {
        AgentDetailHeaderControlPlacement(
            headerSharesBar: levelsWithBar(barRow),
            usesVerticalToolbar: usesVerticalToolbar)
    }

    /// Resolves the detail header's top offset, preferring the Duo portrait
    /// cover frame when active.
    static func backHeaderTop(
        portraitCoverHeaderFrame: CGRect?,
        outputTop: CGFloat,
        barRow: NavigationBarBand?
    ) -> CGFloat {
        portraitCoverHeaderFrame?.minY ?? top(outputTop: outputTop, barRow: barRow)
    }

    /// Whether the header shares the bar's row, which then holds the
    /// header's trailing controls.
    static func levelsWithBar(_ barRow: NavigationBarBand?) -> Bool {
        guard let barRow else { return false }
        return barRow.bottom - barRow.top >= controlSize
    }

    let palette: TerminalThemePalette
    @Binding var isExpanded: Bool
    /// Nil where the detail stands beside the list rather than over it.
    let onBack: (() -> Void)?
    var actions: [AgentDetailHeaderAction] = []
    /// Nil for a screen with one surface, such as a shell terminal.
    var surfaceSwitch: AgentDetailSurfaceSwitch?
    /// Nil for a screen that names nothing, such as a shell terminal.
    var title: AgentDetailHeaderTitle?
    /// Temporarily replaces the task title and reveals it even while folded,
    /// without changing the user's expansion preference or the other controls.
    var connectionStatusTitle: String?
    var catchUp: ChatCatchUp.Presentation = .none

    /// Chat's confirmed model and effort sit beside the launch folder.
    var sessionSettings: AgentSessionSettings?
    /// The whole title opens the native model menu when switching is supported.
    var sessionControls: AgentSessionControls?
    /// How many other Agents ask for the user, which the back button shows.
    var attentionCount = 0
    /// Where this header's actions live. A horizontal bar keeps their room
    /// clear so the expanded title stays centred; a vertical bar stands
    /// outside the content and needs no horizontal reservation.
    var controlPlacement = AgentDetailHeaderControlPlacement.floating
    var holdsControlRoom = false
    /// Global trailing edge of a custom leading toolbar pill (such as the
    /// Action Queue "Next (N)" alert) so the title shifts right and ellipsizes
    /// cleanly even when UIKit hosts the pill outside `UIControl` subviews.
    var leadingAccessoryMaxX: CGFloat? = nil
    /// Host subscription usage limits surfaced in menus and opportunistically
    /// in wide header bars.
    var usageSummary: AgentHeaderUsageSummary? = nil
    /// Triggers a refresh of the Host's subscription usage store when offered.
    var onRefreshUsage: (@MainActor () -> Void)? = nil

    @Environment(\.portraitCoverHeaderFrame) private var coverFrame
    @State private var trailingWidth: CGFloat = 0
    @State private var trailingSafeInset: CGFloat = 0
    @State private var frame = CGRect.zero
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.detailBarRow) private var barRow
    @Environment(\.actionQueueNextProvider) private var actionQueueNext

    private var hasNextActionQueue: Bool {
        (actionQueueNext?.remainingCount ?? 0) > 0
    }

    /// Both side slots are this wide while expanded, so the title sits at the
    /// header's centre rather than between controls of different widths.
    private var slotWidth: CGFloat {
        if holdsControlRoom { return Self.sharedCapsuleWidth }
        return controlPlacement == .horizontalToolbar
            ? barControlsWidth : max(trailingWidth, Self.controlSize)
    }

    static let sharedCapsuleWidth = 2 * capsuleButtonWidth + 2 * capsuleInset

    /// As wide as `AgentDetailHeaderTrailingControls` draws in the bar.
    private var barControlsWidth: CGFloat {
        surfaceSwitch == nil ? Self.controlSize : Self.sharedCapsuleWidth
    }

    private var showsTitle: Bool {
        (isExpanded || connectionStatusTitle != nil || catchUp != .none) && titleFitsBar
    }

    /// Level with the bar, whether the title has room between its controls.
    private var titleFitsBar: Bool {
        guard controlPlacement == .horizontalToolbar else { return true }
        return Self.titleFits(
            frame: frame,
            slots: Self.barSlots(
                frame: frame, band: barRow, fallback: slotWidth,
                leadingAccessoryMaxX: effectiveLeadingAccessoryMaxX))
    }

    private var effectiveLeadingAccessoryMaxX: CGFloat? {
        hasNextActionQueue ? leadingAccessoryMaxX : nil
    }

    private var currentSlots: Slots {
        switch controlPlacement {
        case .horizontalToolbar:
            return Self.barSlots(
                frame: frame, band: barRow, fallback: slotWidth,
                leadingAccessoryMaxX: effectiveLeadingAccessoryMaxX)
        case .floating:
            return Slots(leading: slotWidth, trailing: slotWidth)
        case .verticalToolbar:
            return Slots(leading: 0, trailing: 0)
        }
    }

    private var showsUsageBadge: Bool {
        showsTitle && Self.showsOpportunisticUsageBadge(
            frame: frame,
            slots: currentSlots,
            hasNextActionQueue: hasNextActionQueue,
            summary: usageSummary)
    }

    private var trailingSlotWidth: CGFloat? {
        showsTitle && controlPlacement.reservesHorizontalControlWidth
            ? barSlot(\.trailing) : nil
    }

    /// Level with the bar, the title keeps to what the bar's own controls
    /// leave, not to the middle of the screen; elsewhere the slots are equal.
    private func barSlot(_ edge: KeyPath<Slots, CGFloat>) -> CGFloat {
        guard controlPlacement == .horizontalToolbar else { return slotWidth }
        let slots = Self.barSlots(
            frame: frame, band: barRow, fallback: slotWidth,
            leadingAccessoryMaxX: effectiveLeadingAccessoryMaxX)
        return max(0, slots[keyPath: edge] - Self.rowSpacing)
    }

    var body: some View {
        let _ = PerfTrace.count("AgentDetailHeader.body")
        if let coverFrame {
            GeometryReader { proxy in
                coverRow(width: coverFrame.width)
                    .foregroundStyle(palette.foreground)
                    .position(x: coverFrame.midX - proxy.frame(in: .global).minX, y: Self.controlSize / 2)
            }
            .frame(height: Self.controlSize)
        } else if controlPlacement == .horizontalToolbar {
            standardRow
                .toolbar {
                    if showsTitle, let title {
                        ToolbarItem(placement: .principal) {
                            HStack(spacing: Self.rowSpacing) {
                                titlePill(title, expandsInRow: false)
                                if showsUsageBadge, let usageSummary, let badgeText = usageSummary.badgeText {
                                    AgentHeaderUsageBadge(
                                        summary: usageSummary,
                                        badgeText: badgeText,
                                        palette: palette,
                                        onRefresh: onRefreshUsage)
                                }
                            }
                            .foregroundStyle(palette.foreground)
                        }
                    }
                }
        } else {
            standardRow
        }
    }

    private var standardRow: some View {
        let usesPrincipalToolbarTitle = controlPlacement == .horizontalToolbar && coverFrame == nil
        return HStack(alignment: .top, spacing: Self.rowSpacing) {
            leadingSlot
            if !usesPrincipalToolbarTitle, showsTitle, let title {
                titlePill(title)
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.6).combined(with: .opacity))
            } else {
                Spacer(minLength: 0)
            }
            if !usesPrincipalToolbarTitle, showsUsageBadge, let usageSummary, let badgeText = usageSummary.badgeText {
                AgentHeaderUsageBadge(
                    summary: usageSummary,
                    badgeText: badgeText,
                    palette: palette,
                    onRefresh: onRefreshUsage)
            }
            trailingControls
                .frame(width: trailingSlotWidth, alignment: .trailing)
        }
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.trailing.rounded() } action: { inset in
            if abs(inset - trailingSafeInset) > 0.5 { trailingSafeInset = inset }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { next in
            if abs(next.minX - frame.minX) > 0.5
                || abs(next.minY - frame.minY) > 0.5
                || abs(next.width - frame.width) > 0.5
                || abs(next.height - frame.height) > 0.5
            {
                frame = next
            }
        }
        .padding(.leading, controlPlacement == .horizontalToolbar ? 0 : trailingSafeInset)
        .foregroundStyle(palette.foreground)
    }

    private var hiddenTitleMenu: AgentHeaderModelMenu? {
        guard let controls = sessionControls, !controls.modelChoices.isEmpty else { return nil }
        return AgentHeaderModelMenu(controls: controls, settings: sessionSettings, isRecovering: connectionStatusTitle != nil)
    }

    enum CoverContents {
        case title, controls, compactControls, backAndMenu, navigationMenu
    }

    static func coverContents(width: CGFloat, backWidth: CGFloat, hasSwitch: Bool) -> CoverContents {
        let actionsWidth = hasSwitch ? sharedCapsuleWidth : controlSize
        let controlsWidth = backWidth + (backWidth > 0 ? 4 : 0) + actionsWidth
        if width >= controlsWidth + 4 + 32 { return .title }
        if width >= controlsWidth { return .controls }
        // When a Live Activity narrows the cover bar, drop the Back attention
        // badge first (saving 24 pt) before folding the surface switch into More.
        let compactBackWidth: CGFloat = backWidth > 0 ? controlSize : 0
        let compactControlsWidth = compactBackWidth + (compactBackWidth > 0 ? 4 : 0) + actionsWidth
        if width >= compactControlsWidth { return .compactControls }
        if backWidth > 0, width >= compactBackWidth + 4 + controlSize { return .backAndMenu }
        return .navigationMenu
    }

    private func coverRow(width: CGFloat) -> some View {
        let backWidth = onBack == nil ? 0 : AgentDetailHeaderBackButton.width(count: attentionCount)
        let contents = Self.coverContents(width: width, backWidth: backWidth, hasSwitch: surfaceSwitch != nil)
        return HStack(spacing: 4) {
            if contents == .navigationMenu {
                Menu {
                    if let onBack { Button("Back", systemImage: "chevron.left", action: onBack) }
                    if let surfaceSwitch { AgentDetailSurfaceButton(control: surfaceSwitch) }
                    Menu("More", systemImage: "ellipsis") { coverMoreItems }
                } label: {
                    Label("Agent actions", systemImage: "ellipsis")
                        .frame(width: Self.controlSize, height: Self.controlSize)
                }
                .labelStyle(.iconOnly)
                .menuOrder(.fixed)
                .background(ThemeVeil.strip, in: Capsule())
                .accessibilityIdentifier("agent.header.navigation")
            } else {
                coverControls(contents)
            }
        }
        .frame(width: width, height: Self.controlSize, alignment: .leading)
    }

    private var coverMoreItems: some View {
        AgentDetailHeaderMenuItems(
            actions: actions, isExpanded: $isExpanded, details: details, modelMenu: hiddenTitleMenu,
            usageSummary: usageSummary, onRefreshUsage: onRefreshUsage)
    }

    @ViewBuilder private func coverControls(_ contents: CoverContents) -> some View {
        if let onBack {
            let shownAttention = (contents == .compactControls || contents == .backAndMenu) ? 0 : attentionCount
            AgentDetailHeaderBackButton(attentionCount: shownAttention, action: onBack)
        }
        if contents == .title, showsTitle, let title {
            titlePill(title)
        } else if contents == .title, !showsTitle, hasNextActionQueue {
            ActionQueueNextPill(usesHeaderGlass: true)
        }
        let foldsSwitch = contents == .backAndMenu
        AgentDetailHeaderTrailingControls(palette: palette, isExpanded: $isExpanded, actions: actions,
                                          surfaceSwitch: foldsSwitch ? nil : surfaceSwitch,
                                          foldedSurfaceSwitch: foldsSwitch ? surfaceSwitch : nil,
                                          details: details,
                                          modelMenu: contents == .title && showsTitle ? nil : hiddenTitleMenu,
                                          usageSummary: usageSummary, onRefreshUsage: onRefreshUsage)
    }

    @ViewBuilder
    private var leadingSlot: some View {
        if controlPlacement != .verticalToolbar {
            if let onBack, controlPlacement == .floating {
                HStack(spacing: 6) {
                    AgentDetailHeaderBackButton(attentionCount: attentionCount, action: onBack)
                    if hasNextActionQueue {
                        ActionQueueNextPill(usesHeaderGlass: true)
                    }
                }
                .frame(
                    width: (showsTitle && !hasNextActionQueue)
                        ? max(barSlot(\.leading), AgentDetailHeaderBackButton.width(count: attentionCount)) : nil,
                    alignment: .leading)
            } else if controlPlacement == .floating, hasNextActionQueue {
                ActionQueueNextPill(usesHeaderGlass: true)
            } else if showsTitle {
                Color.clear.frame(width: barSlot(\.leading), height: Self.controlSize)
            }
        }
    }

    @ViewBuilder
    private var trailingControls: some View {
        switch controlPlacement {
        case .horizontalToolbar:
            if showsTitle {
                Color.clear.frame(width: barSlot(\.trailing), height: Self.controlSize)
            }
        case .floating where holdsControlRoom:
            Color.clear.frame(width: slotWidth, height: Self.controlSize)
        case .floating:
            AgentDetailHeaderTrailingControls(
                palette: palette, isExpanded: $isExpanded, actions: actions,
                surfaceSwitch: surfaceSwitch, details: details,
                usageSummary: usageSummary, onRefreshUsage: onRefreshUsage)
            .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { width in
                if abs(width - trailingWidth) > 0.5 { trailingWidth = width }
            }
        case .verticalToolbar:
            EmptyView()
        }
    }

    /// What the pill's menu and the More menu's header say of the Agent: its
    /// harness, folder, model and effort.
    private var details: [AgentDetailHeaderDetails.Line] {
        guard let title else { return [] }
        return AgentDetailHeaderDetails.lines(title: title, settings: sessionSettings)
    }

    /// The Agent's name alone, in a pill with balanced padding, centred in the
    /// room between the buttons. A tap opens what the name leaves out: harness,
    /// folder, model and effort, and where the Agent has them to switch, the
    /// model and effort menus.
    @ViewBuilder
    private func titlePill(_ title: AgentDetailHeaderTitle, expandsInRow: Bool = true) -> some View {
        let primary = connectionStatusTitle ?? title.title
        let lines = details
        let largeContentText = lines.isEmpty ? primary : "\(primary)\n\(lines.map(\.text).joined(separator: " · "))"
        let spokenStatus: String? = switch catchUp {
        case .updating where connectionStatusTitle == nil: String(localized: "Updating…")
        case .upToDate where connectionStatusTitle == nil: String(localized: "Up to date")
        default: nil
        }
        let spokenValue = ([primary, spokenStatus].compactMap { $0 } + lines.map(\.text)).joined(separator: ", ")
        let controls = sessionControls.flatMap { $0.modelChoices.isEmpty ? nil : $0 }
        let label: LocalizedStringKey = controls == nil ? "Agent details" : "Agent settings"

        Group {
            if lines.isEmpty, controls == nil, usageSummary == nil {
                titleLabel(primary)
            } else {
                Menu {
                    AgentDetailHeaderDetailItems(lines: lines)
                    if let usageSummary {
                        AgentHeaderUsageMenuSection(summary: usageSummary, onRefresh: onRefreshUsage)
                    }
                    if let controls {
                        AgentHeaderModelMenu(controls: controls, settings: sessionSettings, isRecovering: connectionStatusTitle != nil)
                    }
                } label: {
                    titleLabel(primary)
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .menuOrder(.fixed)
                .accessibilityLabel(label)
                .accessibilityHint("Shows folder, model and effort for \(title.title)")
                .accessibilityIdentifier("agent-header-model")
            }
        }
        .accessibilityValue(Text(verbatim: spokenValue))
        .accessibilityShowsLargeContentViewer {
            Text(verbatim: largeContentText)
        }
        .frame(maxWidth: expandsInRow ? .infinity : nil)
    }

    private func titleLabel(_ primary: String) -> some View {
        AgentTitlePillLayout(
            preferredPadding: coverFrame == nil
                ? Self.titlePillHorizontalPadding : Self.coverTitlePillHorizontalPadding,
            minimumPillWidth: Self.minimumTitlePillWidth,
            height: Self.controlSize
        ) {
            HStack(spacing: 6) {
                if connectionStatusTitle == nil, catchUp == .upToDate {
                    Image(systemName: "checkmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.success)
                        .accessibilityHidden(true)
                } else if connectionStatusTitle != nil || catchUp == .updating {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(palette.foreground)
                        .frame(width: 16, height: 16)
                        .accessibilityHidden(true)
                }
                Text(verbatim: primary)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(palette.foreground)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .headerGlass(in: .capsule)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// Sizes the header's title capsule with generous horizontal breathing room and
/// balanced pill proportions while capping cleanly to the room between controls.
private struct AgentTitlePillLayout: Layout {
    let preferredPadding: CGFloat
    let minimumPillWidth: CGFloat
    let height: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else {
            return CGSize(width: minimumPillWidth, height: height)
        }
        let maxWidth = proposal.width ?? .infinity
        let padding = horizontalPadding(for: maxWidth)
        let maxContentWidth = maxWidth.isFinite ? max(0, maxWidth - 2 * padding) : nil
        let measured = content.sizeThatFits(ProposedViewSize(width: maxContentWidth, height: height))
        let targetWidth = max(measured.width + 2 * padding, minimumPillWidth)
        let width = maxWidth.isFinite ? min(maxWidth, targetWidth) : targetWidth
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let content = subviews.first else { return }
        let padding = horizontalPadding(for: bounds.width)
        let contentProposal = ProposedViewSize(
            width: max(0, bounds.width - 2 * padding),
            height: height)
        content.place(
            at: CGPoint(x: bounds.midX, y: bounds.midY),
            anchor: .center,
            proposal: contentProposal)
    }

    private func horizontalPadding(for availableWidth: CGFloat) -> CGFloat {
        guard availableWidth.isFinite, availableWidth < 100 else { return preferredPadding }
        return min(preferredPadding, max(8, availableWidth * 0.15))
    }
}

/// Where the detail header's actions are drawn. Vertical wins when a regular
/// detail also has a measured horizontal bar: the system has already moved
/// that bar to the display's side.
enum AgentDetailHeaderControlPlacement: Equatable {
    case floating
    case horizontalToolbar
    case verticalToolbar

    init(headerSharesBar: Bool, usesVerticalToolbar: Bool) {
        if usesVerticalToolbar {
            self = .verticalToolbar
        } else if headerSharesBar {
            self = .horizontalToolbar
        } else {
            self = .floating
        }
    }

    var reservesHorizontalControlWidth: Bool { self != .verticalToolbar }
}

/// Actions of the native horizontal detail bar, beside Show Sidebar. Each
/// button gets its own UIKit touch target within the trailing group.
struct AgentDetailHeaderBarControls: ToolbarContent {
    let palette: TerminalThemePalette
    @Binding var isExpanded: Bool
    var actions: [AgentDetailHeaderAction] = []
    var surfaceSwitch: AgentDetailSurfaceSwitch?
    var details: [AgentDetailHeaderDetails.Line] = []
    var onBack: (() -> Void)?
    var attentionCount = 0
    var showsTrailingControls = true
    var usageSummary: AgentHeaderUsageSummary? = nil
    var onRefreshUsage: (@MainActor () -> Void)? = nil
    var onNextPillMaxXChange: (@MainActor (CGFloat?) -> Void)? = nil

    var body: some ToolbarContent {
        if let onBack {
            ToolbarItem(placement: .topBarLeading) {
                AgentDetailHeaderBackButton(attentionCount: attentionCount, action: onBack)
            }
            .toolbarItemBackground(.hidden)
        }
        ToolbarItem(placement: .topBarLeading) {
            ActionQueueNextPill(usesHeaderGlass: false, onFrameMaxXChange: onNextPillMaxXChange)
        }
        .toolbarItemBackground(.hidden)
        if showsTrailingControls {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if let surfaceSwitch {
                    AgentDetailSurfaceButton(control: surfaceSwitch)
                        .tint(palette.foreground)
                }
                Menu {
                    AgentDetailHeaderMenuItems(
                        actions: actions, isExpanded: $isExpanded, details: details,
                        usageSummary: usageSummary, onRefreshUsage: onRefreshUsage)
                } label: {
                    Label("More", systemImage: "ellipsis")
                }
                .tint(palette.foreground)
                .accessibilityIdentifier("agent.header.more")
            }
        }
    }
}

/// The horizontal header's far end on its own glass: the surface button and
/// the More menu sharing a capsule, or the menu alone on a circle.
struct AgentDetailHeaderTrailingControls: View {
    let palette: TerminalThemePalette
    @Binding var isExpanded: Bool
    let actions: [AgentDetailHeaderAction]
    let surfaceSwitch: AgentDetailSurfaceSwitch?
    /// Placed inside the More menu when a Live Activity narrows the cover bar
    /// enough that only Back and More fit side by side.
    var foldedSurfaceSwitch: AgentDetailSurfaceSwitch? = nil
    /// What the menu's header says of the Agent.
    var details: [AgentDetailHeaderDetails.Line] = []

    var modelMenu: AgentHeaderModelMenu? = nil
    var usageSummary: AgentHeaderUsageSummary? = nil
    var onRefreshUsage: (@MainActor () -> Void)? = nil

    /// A bar button's glyph size and weight, as Show Sidebar beside these
    /// draws it, so the symbols keep the balance SF Symbols gives them.
    static let glyphFont = Font.system(size: 17)

    var body: some View {
        if let surfaceSwitch {
            HStack(spacing: 0) {
                AgentDetailSurfaceButton(control: surfaceSwitch)
                    .frame(
                        width: AgentDetailHeader.capsuleButtonWidth,
                        height: AgentDetailHeader.controlSize)
                    .contentShape(.rect)
                    .buttonStyle(.plain)
                moreMenu(width: AgentDetailHeader.capsuleButtonWidth)
            }
            .padding(.horizontal, AgentDetailHeader.capsuleInset)
            .fixedSize()
            .headerGlass(in: .capsule)
            .foregroundStyle(palette.foreground)
        } else {
            moreMenu(width: AgentDetailHeader.controlSize)
                .headerGlass(in: .circle)
        }
    }

    /// Stays at the far end in both states: the screen's actions, then the
    /// item that folds or unfolds the header.
    private func moreMenu(width: CGFloat) -> some View {
        Menu {
            AgentDetailHeaderMenuItems(
                actions: actions, isExpanded: $isExpanded, details: details, modelMenu: modelMenu,
                foldedSurfaceSwitch: foldedSurfaceSwitch,
                usageSummary: usageSummary, onRefreshUsage: onRefreshUsage)
        } label: {
            Image(systemName: "ellipsis")
                .font(Self.glyphFont)
                .foregroundStyle(palette.foreground)
                .frame(width: width, height: AgentDetailHeader.controlSize)
                .contentShape(.rect)
        }
        // Plain, or a bar pads the menu as one of its own buttons.
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel("More")
        .accessibilityIdentifier("agent.header.more")
    }
}

/// The one-tap swap to the Agent surface not showing. Its Label gives a
/// native toolbar both a symbol and the title it needs for expanded forms;
/// the horizontal custom capsule applies its own frame and plain style.
private struct AgentDetailSurfaceButton: View {
    let control: AgentDetailSurfaceSwitch
    var pointSize: CGFloat = 17

    var body: some View {
        let target = control.other
        Button {
            control.select(target)
        } label: {
            Label {
                Text(target.showTitle)
            } icon: {
                AgentDetailSurfaceGlyph(glyph: target.showGlyph, pointSize: pointSize)
            }
            .labelStyle(.iconOnly)
        }
        .accessibilityHint(target.showAccessibilityHint)
        .accessibilityIdentifier("agent.header.surface")
    }
}

/// A surface's existing symbol, shared by the custom horizontal capsule and
/// the native vertical toolbar item.
private struct AgentDetailSurfaceGlyph: View {
    let glyph: AgentGlyph
    var pointSize: CGFloat = 17

    @ViewBuilder
    var body: some View {
        switch glyph {
        case .symbol(let name):
            Image(systemName: name)
                .font(.system(size: pointSize))
        case .codeBubble:
            // Flattened because a native toolbar extracts a Label's symbol
            // representation and would discard an overlay on an SF Symbol.
            Image(uiImage: CodeBubbleGlyph.image(pointSize: pointSize))
        }
    }
}

struct AgentHeaderModelMenu: View {
    let controls: AgentSessionControls
    let settings: AgentSessionSettings?
    let isRecovering: Bool

    var body: some View {
        Menu("Model", systemImage: "cpu") {
            Section("Model") {
                Picker("Model", selection: Binding(
                    get: { controls.modelChoices.first { controls.modelMatches(settings?.model, $0.id) }?.id ?? "" },
                    set: { controls.setModel($0) })
                ) {
                    ForEach(controls.modelChoices, id: \.id) { choice in
                        Text(choice.title).tag(choice.id)
                    }
                }
                .labelsHidden()
                .disabled(!controls.isEnabled || isRecovering)
            }
            if !controls.effortChoices.isEmpty {
                Section("Effort") {
                    Picker("Effort", selection: Binding(
                        get: { settings?.effort ?? "" }, set: { controls.setEffort($0) })
                    ) {
                        ForEach(controls.effortChoices, id: \.self) { level in
                            Text(level).tag(level)
                        }
                    }
                    .labelsHidden()
                    .disabled(!controls.isEnabled || isRecovering)
                }
            }
        }
    }
}

/// The More menu's items: the screen's actions, then the item that folds
/// or unfolds the header.
private struct AgentDetailHeaderMenuItems: View {
    let actions: [AgentDetailHeaderAction]
    @Binding var isExpanded: Bool
    /// Heads the menu: what the title pill leaves out.
    var details: [AgentDetailHeaderDetails.Line] = []

    var modelMenu: AgentHeaderModelMenu? = nil
    var foldedSurfaceSwitch: AgentDetailSurfaceSwitch? = nil
    var usageSummary: AgentHeaderUsageSummary? = nil
    var onRefreshUsage: (@MainActor () -> Void)? = nil
    var showsHeaderExpansionToggle: Bool = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let foldedSurfaceSwitch {
            AgentDetailSurfaceButton(control: foldedSurfaceSwitch)
        }
        if let modelMenu { modelMenu }
        if !details.isEmpty {
            Section {
                AgentDetailHeaderDetailItems(lines: details)
            }
        }
        if let usageSummary {
            AgentHeaderUsageMenuSection(summary: usageSummary, onRefresh: onRefreshUsage)
        }
        ForEach(Array(actions.enumerated()), id: \.offset) { @Sendable item in
            MainActorContent {
                let action = item.element
                Button(action: action.perform) {
                    Label(action.title, systemImage: action.systemImage)
                    if let subtitle = action.subtitle {
                        Text(verbatim: subtitle)
                    }
                }
            }
        }
        if showsHeaderExpansionToggle {
            Button(
                isExpanded ? "Collapse" : "Expand",
                // A window's top bar, which is what this shows and hides: put
                // away while it is out, filled in while it is folded.
                systemImage: isExpanded
                    ? "menubar.arrow.up.rectangle" : "inset.filled.topthird.rectangle"
            ) {
                withAnimation(reduceMotion ? nil : .snappy) {
                    isExpanded.toggle()
                }
            }
        }
    }
}

#if compiler(>=6.4)
@available(iOS 27.1, *)
private struct AgentDetailHeaderVerticalBarControls: ToolbarContent {
    @Binding var isExpanded: Bool
    let actions: [AgentDetailHeaderAction]
    let surfaceSwitch: AgentDetailSurfaceSwitch?
    let onBack: (() -> Void)?
    var details: [AgentDetailHeaderDetails.Line] = []
    var attentionCount = 0
    var usageSummary: AgentHeaderUsageSummary? = nil
    var onRefreshUsage: (@MainActor () -> Void)? = nil

    var body: some ToolbarContent {
        if let onBack {
            ToolbarItem(placement: .cancellationAction) {
                Button(action: onBack) {
                    Label {
                        Text("Back")
                    } icon: {
                        Image(uiImage: AgentDetailHeaderBackGlyph.image(count: attentionCount))
                    }
                    .labelStyle(.iconOnly)
                }
                .accessibilityValue(AgentDetailHeaderAttention.spokenValue(attentionCount) ?? "")
            }
            .visibilityPriority(.high)
        }
        if let surfaceSwitch {
            ToolbarItem(placement: .primaryAction) {
                AgentDetailSurfaceButton(control: surfaceSwitch)
            }
            // The code bubble is a small custom symbol which supports the
            // vertical representation even though SwiftUI cannot infer it.
            .axisBehavior(.verticalPreferred)
            .visibilityPriority(.high)
        }
        ToolbarOverflowMenu {
            AgentDetailHeaderMenuItems(
                actions: actions, isExpanded: $isExpanded, details: details,
                usageSummary: usageSummary, onRefreshUsage: onRefreshUsage)
        }
    }
}
#endif

/// The task title and launch folder; Chat adds its live model separately.
struct AgentDetailHeaderTitle: Equatable {
    let title: String
    let kind: String
    let directory: String?
    var repoName: String? = nil
    var repoRoot: String? = nil
    var checkoutPath: String? = nil
    var connection: String?

    var folder: String? { directory.map(RemoteHostPath.lastComponent(of:)) }
    var repoOrFolder: String? {
        if let repoName, !repoName.isEmpty { return repoName }
        return folder
    }
}

extension AgentDetailHeaderTitle {
    /// The task title as the Console list shows it, the harness's kind for
    /// its mark, and the directory its program runs in (`agent.cwd`). Keep
    /// the home folder's name rather than shortening it to `~`.
    init(_ agent: ConsoleAgent) {
        self.init(
            title: AgentTerminalView.displayTitle(for: agent),
            kind: agent.agent.kind,
            directory: agent.agent.cwd.isEmpty ? nil : agent.agent.cwd,
            repoName: agent.repositoryCheckout?.repoName,
            repoRoot: agent.repositoryCheckout?.repoRoot,
            checkoutPath: agent.repositoryCheckout?.checkoutPath)
    }

    init(hostName: String, serverKind: ServerKind?) {
        self.init(
            title: hostName, kind: "", directory: nil,
            connection: serverKind?.displayName ?? String(localized: "Host"))
    }
}

/// The surface an Agent detail shows, and how to swap it, for
/// `AgentDetailHeader`'s surface button. Main-actor isolated, and so
/// Sendable, for the same reason as `AgentDetailHeaderAction`.
@MainActor
struct AgentDetailSurfaceSwitch {
    let current: AgentDetailSurface
    let select: (AgentDetailSurface) -> Void

    /// The surface the header's button brings up.
    var other: AgentDetailSurface {
        switch current {
        case .chat: .terminal
        case .terminal: .chat
        }
    }
}

@MainActor
struct AgentDetailHeaderAction: Identifiable {
    let actionID: String
    let title: LocalizedStringKey
    let systemImage: String
    var subtitle: String?
    let perform: () -> Void

    init(
        id: String? = nil,
        title: LocalizedStringKey,
        systemImage: String,
        subtitle: String? = nil,
        perform: @escaping () -> Void
    ) {
        actionID = id ?? systemImage
        self.title = title
        self.systemImage = systemImage
        self.subtitle = subtitle
        self.perform = perform
    }

    nonisolated var id: String { actionID }
}

/// The header's Back: a round button, or with other Agents asking for the user a
/// capsule that adds how many.
struct AgentDetailHeaderBackButton: View {
    let attentionCount: Int
    let action: () -> Void

    /// Wide enough for a chevron and a two-character count.
    private static let badgedWidth: CGFloat = 68

    static func width(count: Int) -> CGFloat {
        AgentDetailHeaderAttention.badge(count) == nil ? AgentDetailHeader.controlSize : badgedWidth
    }

    var body: some View {
        let badge = AgentDetailHeaderAttention.badge(attentionCount)
        let button = Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 17, weight: .semibold))
                if let badge {
                    Text(verbatim: badge)
                        .font(.system(size: 13, weight: .bold).monospacedDigit())
                        .foregroundStyle(.background)
                        .padding(.horizontal, 6)
                        .frame(minWidth: 22, minHeight: 22)
                        .background(Capsule().fill(.primary))
                }
            }
            .frame(width: Self.width(count: attentionCount), height: AgentDetailHeader.controlSize)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Back")
        .accessibilityValue(AgentDetailHeaderAttention.spokenValue(attentionCount) ?? "")
        if badge == nil {
            button.headerGlass(in: .circle)
        } else {
            button.headerGlass(in: .capsule)
        }
    }
}

/// The back button's count of the other Agents that ask for the user. Which
/// Agents do is the store's to say (`ConsoleStore.attentionAgentIDs`): those
/// shown as blocked, in error or done, by the same effective status as the
/// switcher's dots.
enum AgentDetailHeaderAttention {
    static func count(ids: Set<ConsoleAgent.ID>, excluding open: ConsoleAgent.ID) -> Int {
        ids.count - (ids.contains(open) ? 1 : 0)
    }

    /// "3", or "9+" past nine; nil for none, which shows no count.
    static func badge(_ count: Int) -> String? {
        switch count {
        case ...0: nil
        case 1...9: String(count)
        default: "9+"
        }
    }

    static func spokenValue(_ count: Int) -> String? {
        switch count {
        case ...0: nil
        case 1: String(localized: "1 other agent needs attention")
        default: String(localized: "\(count) other agents need attention")
        }
    }
}

extension ConsoleStore {
    /// How many Agents other than `open` ask for the user. Every use of the
    /// count, the header's, the rail's and Chat's header key, comes through here.
    func attentionCount(excluding open: ConsoleAgent.ID) -> Int {
        AgentDetailHeaderAttention.count(ids: attentionAgentIDs, excluding: open)
    }

    /// Reads the Host's existing Usage store for `agent` and projects any
    /// active subscription limits for `AgentDetailHeader`.
    /// Reads the Host's existing Usage store for `agent` and overlays any
    /// live terminal statusline reading captured directly from `agent`'s pane
    /// so per-account `5h`/`7d` limits stay current to the second.
    func headerUsageSummary(
        for agent: ConsoleAgent,
        model: String? = nil,
        now: Date = .now
    ) -> AgentHeaderUsageSummary? {
        let hostSummary: AgentHeaderUsageSummary? =
            if let store = agentUsageStoreIfRead(for: agent.hostID),
               case .available(let report) = store.state
            {
                AgentHeaderUsageSummary.from(report: report, agentKind: agent.agent.kind, model: model, now: now)
            } else {
                nil
            }
        if let live = terminalStatusUsage[agent.id] {
            if let hostSummary {
                return hostSummary.applyingTerminalStatus(
                    live.reading, observedAt: live.observedAt, agentKind: agent.agent.kind, now: now)
            }
            return AgentHeaderUsageSummary.fromTerminalStatus(
                live.reading, observedAt: live.observedAt, agentKind: agent.agent.kind, now: now)
        }
        return hostSummary
    }

    /// Returns a refresh action for the Host's Usage store when Usage is enabled.
    func refreshHeaderUsageAction(for hostID: Host.ID) -> (@MainActor () -> Void)? {
        guard let store = agentUsageStoreIfRead(for: hostID) else { return nil }
        return {
            Task { await store.forceRefresh() }
        }
    }

    /// Refreshes both the pane's live terminal statusline reading (instant)
    /// and the Host Helper's Usage store.
    func refreshHeaderUsageAction(for agent: ConsoleAgent) -> (@MainActor () -> Void)? {
        let store = agentUsageStoreIfRead(for: agent.hostID)
        let hasLiveStatus = terminalStatusUsage[agent.id] != nil
        guard store != nil || hasLiveStatus else { return nil }
        return { [weak self] in
            Task { @MainActor in
                if let self {
                    _ = try? await self.readAgentScreen(agent.agent.paneID, on: agent.hostID)
                }
                await store?.forceRefresh()
            }
        }
    }

    /// Triggers one opportunistic Usage refresh when opening an Agent on a
    /// connected Host whose Usage store has not succeeded yet or whose last
    /// reading is stale / has expired windows.
    func refreshIdleHeaderUsageIfConnected(for hostID: Host.ID) async {
        guard let store = agentUsageStoreIfRead(for: hostID),
            hostStatuses[hostID] == .connected,
            !store.isLoading
        else { return }
        switch store.state {
        case .idle, .failed:
            await store.refresh()
        case .available(let report):
            let isStale = store.readAt.map { Date.now.timeIntervalSince($0) >= 90 } ?? true
            let hasExpiredWindow = (report.programs ?? []).contains { program in
                (program.usageLimits.windows ?? []).contains(where: \.expired)
            }
            if isStale || report.refreshing == true || hasExpiredWindow {
                await store.refresh()
            }
        default:
            break
        }
    }
}

/// The rail's Back as one template image, for a native toolbar item, which
/// takes a symbol or an image and drops a view laid over it: the chevron, and
/// with other Agents asking for the user a capsule beside it whose count is cut
/// out of it.
enum AgentDetailHeaderBackGlyph {
    static func image(count: Int, pointSize: CGFloat = 17) -> UIImage {
        let configuration = UIImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold, scale: .medium)
        guard
            let chevron = UIImage(systemName: "chevron.left", withConfiguration: configuration)?
                .withTintColor(.black, renderingMode: .alwaysOriginal)
        else { return UIImage() }
        guard let badge = AgentDetailHeaderAttention.badge(count) else {
            return chevron.withRenderingMode(.alwaysTemplate)
        }
        let text = NSAttributedString(
            string: badge,
            attributes: [.font: UIFont.systemFont(ofSize: 11, weight: .bold), .foregroundColor: UIColor.black])
        let textSize = text.size()
        let capsule = CGSize(width: max(16, ceil(textSize.width) + 8), height: 16)
        let gap: CGFloat = 3
        let size = CGSize(
            width: chevron.size.width + gap + capsule.width, height: max(chevron.size.height, capsule.height))
        let drawn = UIGraphicsImageRenderer(size: size).image { context in
            chevron.draw(at: CGPoint(x: 0, y: (size.height - chevron.size.height) / 2))
            let box = CGRect(
                x: chevron.size.width + gap, y: (size.height - capsule.height) / 2, width: capsule.width,
                height: capsule.height)
            UIColor.black.setFill()
            UIBezierPath(roundedRect: box, cornerRadius: capsule.height / 2).fill()
            context.cgContext.setBlendMode(.clear)
            text.draw(at: CGPoint(x: box.midX - textSize.width / 2, y: box.midY - textSize.height / 2))
        }
        return drawn.withRenderingMode(.alwaysTemplate)
    }
}

/// What the title pill leaves out of the title: the Agent's harness, launch
/// folder, model and effort, as lines for the pill's menu and the More menu's
/// header.
enum AgentDetailHeaderDetails {
    struct Line: Equatable, Identifiable {
        let id: String
        let symbol: String
        let text: String
    }

    static func lines(title: AgentDetailHeaderTitle, settings: AgentSessionSettings?) -> [Line] {
        if let connection = title.connection {
            return [Line(id: "connection", symbol: "desktopcomputer", text: connection)]
        }
        var lines: [Line] = []
        let kind = AgentKindMark(kind: title.kind).label
        if !kind.isEmpty { lines.append(Line(id: "kind", symbol: "terminal", text: kind)) }
        if let folder = title.folder, !folder.isEmpty {
            lines.append(Line(id: "folder", symbol: "folder", text: folder))
        }
        if let model = settings?.model, !model.isEmpty {
            lines.append(Line(id: "model", symbol: "cpu", text: AgentSessionSettings.modelTitle(model)))
        }
        if let effort = settings?.effort, !effort.isEmpty {
            lines.append(Line(id: "effort", symbol: "gauge.with.dots.needle.33percent", text: effort))
        }
        return lines
    }
}

/// The lines as a menu shows what it cannot change: dimmed rows.
private struct AgentDetailHeaderDetailItems: View {
    let lines: [AgentDetailHeaderDetails.Line]

    var body: some View {
        ForEach(lines) { line in
            Button(action: {}) {
                Label(line.text, systemImage: line.symbol)
            }
            .disabled(true)
        }
    }
}

/// Live subscription quota and context percentage scraped from the bottom
/// statusline of an agent's terminal screen (e.g. `agy-statusline.sh` or
/// Claude Code `cship`: `22% | ⌛ 5h 7% (2h24m) 📅 7d 4% (6d8h)`).
struct TerminalStatusUsage: Equatable, Sendable {
    struct Reading: Equatable, Sendable {
        let fiveHourPercent: Int?
        let fiveHourResetText: String?
        let sevenDayPercent: Int?
        let sevenDayResetText: String?
        let contextPercent: Int?
    }

    let reading: Reading
    let observedAt: Date

    private static let fiveHourRegex = try! NSRegularExpression(
        pattern: #"(⌛\s*)?\b5h\s+(\d{1,3})%(?:\s*\(([0-9]+[dhm](?:[0-9]+[dhm])*)\))?"#,
        options: [.caseInsensitive])
    private static let sevenDayRegex = try! NSRegularExpression(
        pattern: #"((?:📅|📆)\s*)?\b7d\s+(\d{1,3})%(?:\s*\(([0-9]+[dhm](?:[0-9]+[dhm])*)\))?"#,
        options: [.caseInsensitive])
    private static let contextBeforeSeparatorRegex = try! NSRegularExpression(
        pattern: #"(?:^|[\s█▓▒░▆▅▄▃▂▁■□▪▫])(\d{1,3})%\s*[│|]"#)
    private static let resetComponentRegex = try! NSRegularExpression(
        pattern: #"(\d+)([dhm])"#,
        options: [.caseInsensitive])

    static func parse(viewportText: String) -> Reading? {
        parse(lines: viewportText.components(separatedBy: .newlines))
    }

    static func parse(lines: [String]) -> Reading? {
        let tail = lines
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .suffix(8)
        guard !tail.isEmpty else { return nil }

        // Scan bottom-up so the statusline at the bottom of the screen always wins
        // over any earlier conversation text.
        for line in tail.reversed() {
            if let reading = parseStatusLine(line) {
                return reading
            }
        }
        return nil
    }

    private static func parseStatusLine(_ line: String) -> Reading? {
        let nsRange = NSRange(line.startIndex..., in: line)
        let fiveMatch = firstMatch(fiveHourRegex, in: line, range: nsRange)
        let sevenMatch = firstMatch(sevenDayRegex, in: line, range: nsRange)
        guard fiveMatch != nil || sevenMatch != nil else { return nil }

        let hasBoth = fiveMatch != nil && sevenMatch != nil
        let hasSignal = (fiveMatch?.hasEmojiOrReset == true) || (sevenMatch?.hasEmojiOrReset == true)
        guard hasBoth || hasSignal else { return nil }

        let contextPct = parseContextPercent(in: line, range: nsRange)
        return Reading(
            fiveHourPercent: fiveMatch?.percent,
            fiveHourResetText: fiveMatch?.resetText,
            sevenDayPercent: sevenMatch?.percent,
            sevenDayResetText: sevenMatch?.resetText,
            contextPercent: contextPct)
    }

    private struct WindowMatch {
        let percent: Int
        let resetText: String?
        let hasEmojiOrReset: Bool
    }

    private static func firstMatch(
        _ regex: NSRegularExpression,
        in line: String,
        range: NSRange
    ) -> WindowMatch? {
        guard let match = regex.firstMatch(in: line, range: range),
              let pctRange = Range(match.range(at: 2), in: line),
              let pct = Int(line[pctRange]),
              (0...100).contains(pct)
        else { return nil }
        let hasEmoji = match.range(at: 1).location != NSNotFound
        let resetText: String? =
            if match.range(at: 3).location != NSNotFound,
               let resetRange = Range(match.range(at: 3), in: line)
            {
                String(line[resetRange])
            } else {
                nil
            }
        return WindowMatch(
            percent: pct,
            resetText: resetText,
            hasEmojiOrReset: hasEmoji || resetText != nil)
    }

    private static func parseContextPercent(in line: String, range: NSRange) -> Int? {
        guard let match = contextBeforeSeparatorRegex.firstMatch(in: line, range: range),
              let pctRange = Range(match.range(at: 1), in: line),
              let pct = Int(line[pctRange]),
              (0...100).contains(pct)
        else { return nil }
        return pct
    }

    static func parseResetDuration(_ text: String) -> TimeInterval? {
        let nsRange = NSRange(text.startIndex..., in: text)
        let matches = resetComponentRegex.matches(in: text, range: nsRange)
        guard !matches.isEmpty else { return nil }
        var total: TimeInterval = 0
        for match in matches {
            guard let numRange = Range(match.range(at: 1), in: text),
                  let unitRange = Range(match.range(at: 2), in: text),
                  let value = Double(text[numRange])
            else { continue }
            switch text[unitRange].lowercased() {
            case "d": total += value * 86_400
            case "h": total += value * 3_600
            case "m": total += value * 60
            default: break
            }
        }
        return total > 0 ? total : nil
    }
}

/// Compact subscription usage summary projected from a Host's existing
/// `AgentUsageReport` for `AgentDetailHeader` and its dropdown menus.
struct AgentHeaderUsageSummary: Equatable, Sendable {
    enum PressureLevel: Equatable, Sendable {
        case normal
        case elevated
        case high

        init(usedPercent: Int) {
            switch usedPercent {
            case 90...: self = .high
            case 75..<90: self = .elevated
            default: self = .normal
            }
        }
    }

    struct BadgeSegment: Equatable, Sendable {
        let text: String
        let pressureLevel: PressureLevel
    }

    struct WindowSummary: Equatable, Sendable, Identifiable {
        let id: String
        let shortLabel: String
        let usedPercent: Int
        let resetsAt: Date?
        let isExpired: Bool

        var compactText: String { "\(shortLabel) \(usedPercent)%" }
    }

    struct SubscriptionRow: Equatable, Sendable, Identifiable {
        let id: String
        let title: String
        let program: String
        let windows: [WindowSummary]
        let primaryUsedPercent: Int

        var compactWindowsText: String {
            windows.map(\.compactText).joined(separator: " · ")
        }

        /// Formats all active limit windows together with each window's own
        /// reset countdown (e.g. both 5h and 7d resets instead of only the
        /// soonest one).
        func subtitle(now: Date, locale: Locale) -> String {
            if windows.count <= 1 {
                let metrics = compactWindowsText
                guard let reset = windows.first?.resetsAt, reset > now else {
                    return metrics
                }
                let countdown = AgentUsageStyle.countdown(to: reset, now: now, locale: locale)
                return "\(metrics) · \(String(localized: "resets in \(countdown)"))"
            }
            return windows.map { window in
                guard let reset = window.resetsAt, reset > now else {
                    return window.compactText
                }
                let countdown = AgentUsageStyle.countdown(to: reset, now: now, locale: locale)
                    .replacingOccurrences(of: " ", with: "\u{00A0}")
                let resetText = String(localized: "resets \(countdown)")
                    .replacingOccurrences(of: " ", with: "\u{00A0}")
                return "\(window.compactText)\u{00A0}(\(resetText))"
            }.joined(separator: " · ")
        }
    }

    let rows: [SubscriptionRow]
    let badgeText: String?
    let pressureLevel: PressureLevel

    static func normalizedProgram(for agentKind: String) -> String? {
        switch agentKind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "claude", "claude-code", "claudecode": "claude"
        case "codex": "codex"
        case "agy", "antigravity": "agy"
        default: nil
        }
    }

    static func from(
        report: AgentUsageReport?,
        agentKind: String,
        model: String? = nil,
        now: Date = .now
    ) -> AgentHeaderUsageSummary? {
        guard let programs = report?.programs, !programs.isEmpty else { return nil }
        var rows: [SubscriptionRow] = []
        for program in programs {
            if program.program == "claude", let accounts = program.accounts {
                let readableRows: [(AgentUsageReport.Account, [WindowSummary])] = accounts.compactMap { account in
                    guard account.isReadable, let limits = account.usageLimits else { return nil }
                    let windows = activeWindows(from: limits, program: program.program, now: now)
                    guard !windows.isEmpty else { return nil }
                    return (account, windows)
                }
                if readableRows.count > 1 {
                    for (account, windows) in readableRows {
                        rows.append(SubscriptionRow(
                            id: "\(program.program):\(account.id)",
                            title: "Claude · \(account.displayName)",
                            program: program.program,
                            windows: windows,
                            primaryUsedPercent: windows.map(\.usedPercent).max() ?? 0))
                    }
                    continue
                } else if let (onlyAccount, windows) = readableRows.first {
                    let title = onlyAccount.isDefault && onlyAccount.name == nil
                        ? program.displayName
                        : "Claude · \(onlyAccount.displayName)"
                    rows.append(SubscriptionRow(
                        id: "\(program.program):\(onlyAccount.id)",
                        title: title,
                        program: program.program,
                        windows: windows,
                        primaryUsedPercent: windows.map(\.usedPercent).max() ?? 0))
                    continue
                }
            }
            let windows = activeWindows(from: program.usageLimits, program: program.program, now: now)
            guard !windows.isEmpty else { continue }
            rows.append(SubscriptionRow(
                id: program.program,
                title: program.displayName,
                program: program.program,
                windows: windows,
                primaryUsedPercent: windows.map(\.usedPercent).max() ?? 0))
        }
        guard !rows.isEmpty else { return nil }

        let targetProgram = normalizedProgram(for: agentKind)
        let primaryRow = targetProgram.flatMap { target in rows.first { $0.program == target } }
        let badgeWindows: [WindowSummary] = primaryRow.map { row in
            Self.badgeWindows(for: row, model: model)
        } ?? []
        let badgeText: String? = badgeWindows.isEmpty
            ? nil
            : badgeWindows.prefix(2).map { Self.badgeWindowText($0, program: primaryRow?.program ?? "") }
                .joined(separator: " · ")
        let pressurePercent = badgeWindows.map(\.usedPercent).max()
            ?? primaryRow?.primaryUsedPercent
            ?? rows.map(\.primaryUsedPercent).max() ?? 0
        return AgentHeaderUsageSummary(
            rows: rows,
            badgeText: badgeText,
            pressureLevel: PressureLevel(usedPercent: pressurePercent))
    }

    private static func badgeWindows(for row: SubscriptionRow, model: String?) -> [WindowSummary] {
        guard row.program == "agy" else { return row.windows }
        let lowered = model?.lowercased() ?? ""
        let prefersThirdParty = lowered.contains("claude") || lowered.contains("opus")
            || lowered.contains("sonnet") || lowered.contains("haiku")
            || lowered.contains("gpt") || lowered.contains("codex")
        let preferredPrefix = prefersThirdParty ? "agy:3p-" : "agy:gemini-"
        let matched = row.windows.filter { $0.id.hasPrefix(preferredPrefix) }
        let chosen = matched.isEmpty ? row.windows : matched
        return chosen.sorted { lhs, rhs in
            let lRank = lhs.id.hasSuffix("-5h") ? 0 : (lhs.id.hasSuffix("-weekly") ? 1 : 2)
            let rRank = rhs.id.hasSuffix("-5h") ? 0 : (rhs.id.hasSuffix("-weekly") ? 1 : 2)
            return lRank < rRank
        }
    }

    private static func badgeWindowText(_ window: WindowSummary, program: String) -> String {
        guard program == "agy" else { return window.compactText }
        if window.id.hasSuffix("-5h") || window.shortLabel.localizedCaseInsensitiveContains("5-hour") {
            return "5h \(window.usedPercent)%"
        }
        if window.id.hasSuffix("-weekly") || window.shortLabel.localizedCaseInsensitiveContains("weekly") {
            return "7d \(window.usedPercent)%"
        }
        if window.shortLabel.localizedCaseInsensitiveContains("daily") {
            return "1d \(window.usedPercent)%"
        }
        return window.compactText
    }

    func applyingTerminalStatus(
        _ reading: TerminalStatusUsage.Reading,
        observedAt: Date,
        agentKind: String,
        now: Date = .now
    ) -> AgentHeaderUsageSummary {
        let liveWindows = Self.terminalStatusWindows(from: reading, observedAt: observedAt)
        guard !liveWindows.isEmpty else { return self }
        let program = Self.normalizedProgram(for: agentKind) ?? "terminal"
        let displayTitle = Self.terminalStatusTitle(for: program)
        let liveRow = SubscriptionRow(
            id: "\(program):terminal",
            title: displayTitle,
            program: program,
            windows: liveWindows,
            primaryUsedPercent: liveWindows.map(\.usedPercent).max() ?? 0)
        var updatedRows = rows.filter { $0.program != program }
        updatedRows.insert(liveRow, at: 0)
        let badge = liveWindows.prefix(2).map(\.compactText).joined(separator: " · ")
        let pressure = liveWindows.map(\.usedPercent).max() ?? 0
        return AgentHeaderUsageSummary(
            rows: updatedRows,
            badgeText: badge,
            pressureLevel: PressureLevel(usedPercent: pressure))
    }

    static func fromTerminalStatus(
        _ reading: TerminalStatusUsage.Reading,
        observedAt: Date,
        agentKind: String,
        now: Date = .now
    ) -> AgentHeaderUsageSummary? {
        let liveWindows = terminalStatusWindows(from: reading, observedAt: observedAt)
        guard !liveWindows.isEmpty else { return nil }
        let program = normalizedProgram(for: agentKind) ?? "terminal"
        let row = SubscriptionRow(
            id: "\(program):terminal",
            title: terminalStatusTitle(for: program),
            program: program,
            windows: liveWindows,
            primaryUsedPercent: liveWindows.map(\.usedPercent).max() ?? 0)
        let badge = liveWindows.prefix(2).map(\.compactText).joined(separator: " · ")
        let pressure = liveWindows.map(\.usedPercent).max() ?? 0
        return AgentHeaderUsageSummary(
            rows: [row],
            badgeText: badge,
            pressureLevel: PressureLevel(usedPercent: pressure))
    }

    private static func terminalStatusTitle(for program: String) -> String {
        switch program {
        case "agy": "Antigravity"
        case "claude": "Claude"
        case "codex": "Codex"
        default: "Session"
        }
    }

    private static func terminalStatusWindows(
        from reading: TerminalStatusUsage.Reading,
        observedAt: Date
    ) -> [WindowSummary] {
        var windows: [WindowSummary] = []
        if let pct = reading.fiveHourPercent {
            let resetsAt = reading.fiveHourResetText
                .flatMap(TerminalStatusUsage.parseResetDuration)
                .map { observedAt.addingTimeInterval($0) }
            windows.append(WindowSummary(
                id: "terminal:5h",
                shortLabel: "5h",
                usedPercent: pct,
                resetsAt: resetsAt,
                isExpired: false))
        }
        if let pct = reading.sevenDayPercent {
            let resetsAt = reading.sevenDayResetText
                .flatMap(TerminalStatusUsage.parseResetDuration)
                .map { observedAt.addingTimeInterval($0) }
            windows.append(WindowSummary(
                id: "terminal:7d",
                shortLabel: "7d",
                usedPercent: pct,
                resetsAt: resetsAt,
                isExpired: false))
        }
        return windows
    }

    private static func activeWindows(
        from limits: AgentUsageReport.Program.UsageLimits,
        program: String,
        now: Date
    ) -> [WindowSummary] {
        guard limits.state == "ok" || limits.state == "throttled" else { return [] }
        return (limits.windows ?? []).compactMap { window in
            let resetsAt = AgentUsageLimitsView.date(window.resetsAt)
            let isExpired = window.expired || (resetsAt.map { $0 <= now } ?? false)
            guard !isExpired, let rawPercent = window.usedPercent else { return nil }
            let usedPercent = max(0, min(100, Int(rawPercent.rounded())))
            return WindowSummary(
                id: window.id,
                shortLabel: shortLabel(for: window, program: program),
                usedPercent: usedPercent,
                resetsAt: resetsAt,
                isExpired: false)
        }
    }

    private static func shortLabel(
        for window: AgentUsageReport.Program.UsageLimits.Window,
        program: String
    ) -> String {
        if let label = window.label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            return label
        }
        if program == "claude" {
            switch window.id {
            case "sevenDayOpus": return "7d Opus"
            case "sevenDaySonnet": return "7d Sonnet"
            default: break
            }
        }
        if let minutes = window.durationMinutes, minutes > 0 {
            if minutes.isMultiple(of: 1_440) { return "\(minutes / 1_440)d" }
            if minutes.isMultiple(of: 60) { return "\(minutes / 60)h" }
            return "\(minutes)m"
        }
        return window.id.isEmpty ? "Quota" : window.id
    }

    static func badgeSegments(for text: String, summary: AgentHeaderUsageSummary) -> [BadgeSegment] {
        let parts = text.split(separator: "·").map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
        guard !parts.isEmpty else { return [] }
        return parts.map { part in
            if let percent = parsedTrailingPercent(in: part) {
                return BadgeSegment(text: part, pressureLevel: PressureLevel(usedPercent: percent))
            }
            for row in summary.rows {
                for window in row.windows {
                    if window.compactText == part
                        || badgeWindowText(window, program: row.program) == part
                    {
                        return BadgeSegment(
                            text: part,
                            pressureLevel: PressureLevel(usedPercent: window.usedPercent))
                    }
                }
            }
            return BadgeSegment(text: part, pressureLevel: summary.pressureLevel)
        }
    }

    private static func parsedTrailingPercent(in segment: String) -> Int? {
        let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasSuffix("%") else { return nil }
        let beforePercent = trimmed.dropLast()
        var digitStart = beforePercent.endIndex
        while digitStart > beforePercent.startIndex {
            let prev = beforePercent.index(before: digitStart)
            if beforePercent[prev].isASCII, beforePercent[prev].isNumber {
                digitStart = prev
            } else {
                break
            }
        }
        guard digitStart < beforePercent.endIndex else { return nil }
        return Int(beforePercent[digitStart..<beforePercent.endIndex])
    }
}

/// Subscription Usage submenu embedded in both the title pill menu and More menu.
private struct AgentHeaderUsageMenuSection: View {
    let summary: AgentHeaderUsageSummary
    let onRefresh: (@MainActor () -> Void)?

    var body: some View {
        Menu {
            AgentHeaderUsageMenuContent(summary: summary, onRefresh: onRefresh)
        } label: {
            Label("Subscription Usage", systemImage: "gauge.with.dots.needle.67percent")
            if let badgeText = summary.badgeText {
                Text(verbatim: badgeText)
            }
        }
    }
}

/// Shared menu rows listing every active subscription and an optional refresh action.
private struct AgentHeaderUsageMenuContent: View {
    let summary: AgentHeaderUsageSummary
    let onRefresh: (@MainActor () -> Void)?
    @Environment(\.locale) private var locale

    var body: some View {
        let now = Date.now
        Section("Subscription Usage") {
            ForEach(summary.rows) { row in
                Button(action: {}) {
                    Label(row.title, systemImage: "gauge.with.dots.needle.67percent")
                    Text(verbatim: Self.rowSubtitle(row, now: now, locale: locale))
                }
                .disabled(true)
            }
        }
        if let onRefresh {
            Section {
                Button("Refresh Usage", systemImage: "arrow.clockwise", action: onRefresh)
            }
        }
    }

    private static func rowSubtitle(
        _ row: AgentHeaderUsageSummary.SubscriptionRow,
        now: Date,
        locale: Locale
    ) -> String {
        row.subtitle(now: now, locale: locale)
    }
}

/// Renders per-window usage segments (`5h 3% · 7d 93%`) so each window carries
/// its own pressure dot and tint instead of applying the maximum pressure across
/// every window.
private struct AgentUsageBadgeSegmentsView: View {
    let segments: [AgentHeaderUsageSummary.BadgeSegment]
    let fallbackText: String
    let fontSize: CGFloat
    let dotSize: CGFloat
    let spacing: CGFloat
    let successColor: Color
    let primaryNeutralColor: Color
    let secondaryNeutralColor: Color
    let separatorColor: Color

    private var hasPressuredSegment: Bool {
        segments.contains { $0.pressureLevel != .normal }
    }

    private func pressureColor(for level: AgentHeaderUsageSummary.PressureLevel) -> Color {
        switch level {
        case .normal: successColor
        case .elevated: Color(uiColor: .systemOrange)
        case .high: Color(uiColor: .systemRed)
        }
    }

    var body: some View {
        HStack(spacing: spacing) {
            if segments.isEmpty {
                Circle()
                    .fill(successColor)
                    .frame(width: dotSize, height: dotSize)
                    .accessibilityHidden(true)
                Text(verbatim: fallbackText)
                    .font(.system(size: fontSize, weight: .medium).monospacedDigit())
                    .foregroundStyle(primaryNeutralColor)
            } else {
                if !hasPressuredSegment {
                    Circle()
                        .fill(successColor)
                        .frame(width: dotSize, height: dotSize)
                        .accessibilityHidden(true)
                }
                ForEach(Array(segments.enumerated()), id: \.offset) { index, segment in
                    if index > 0 {
                        Text(verbatim: "·")
                            .font(.system(size: fontSize, weight: .medium))
                            .foregroundStyle(separatorColor)
                    }
                    if segment.pressureLevel != .normal {
                        HStack(spacing: spacing) {
                            Circle()
                                .fill(pressureColor(for: segment.pressureLevel))
                                .frame(width: dotSize, height: dotSize)
                                .accessibilityHidden(true)
                            Text(verbatim: segment.text)
                                .font(.system(size: fontSize, weight: .semibold).monospacedDigit())
                                .foregroundStyle(pressureColor(for: segment.pressureLevel))
                        }
                    } else {
                        Text(verbatim: segment.text)
                            .font(.system(size: fontSize, weight: .medium).monospacedDigit())
                            .foregroundStyle(index == 0 ? primaryNeutralColor : secondaryNeutralColor)
                    }
                }
            }
        }
        .lineLimit(1)
    }
}

/// Compact glass capsule shown opportunistically beside the title pill on wide
/// bars, tinted per window by subscription pressure and opening the full usage breakdown.
private struct AgentHeaderUsageBadge: View {
    let summary: AgentHeaderUsageSummary
    let badgeText: String
    let palette: TerminalThemePalette
    let onRefresh: (@MainActor () -> Void)?

    var body: some View {
        let segments = AgentHeaderUsageSummary.badgeSegments(for: badgeText, summary: summary)
        Menu {
            AgentHeaderUsageMenuContent(summary: summary, onRefresh: onRefresh)
        } label: {
            AgentUsageBadgeSegmentsView(
                segments: segments,
                fallbackText: badgeText,
                fontSize: 12,
                dotSize: 7,
                spacing: 5,
                successColor: palette.success,
                primaryNeutralColor: palette.foreground,
                secondaryNeutralColor: palette.foreground,
                separatorColor: palette.foreground.opacity(0.55))
            .padding(.horizontal, 11)
            .frame(height: AgentDetailHeader.controlSize)
            .contentShape(.capsule)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .headerGlass(in: .capsule)
        .accessibilityLabel("Subscription usage")
        .accessibilityValue(Text(verbatim: badgeText))
        .accessibilityIdentifier("agent.header.usage")
    }
}

/// Shared detail-surface navigation, window keyboard attachment, background,
/// and toolbar chrome used by both Chat and Terminal surfaces.
private struct AgentDetailNavigationChromeModifier: ViewModifier {
    let keyboardInset: TerminalKeyboardInset
    let mountedWindow: WindowReference
    @Binding var windowControlsHeight: CGFloat
    let surfaceBackground: Color
    let surfaceEdges: Edge.Set
    let showsBackButton: Bool
    let portraitCoverHeaderFrame: CGRect?
    let toolbarColorScheme: ColorScheme?
    let controlPlacement: AgentDetailHeaderControlPlacement
    let palette: TerminalThemePalette
    @Binding var isHeaderExpanded: Bool
    let actions: [AgentDetailHeaderAction]
    let surfaceSwitch: AgentDetailSurfaceSwitch?
    let onBack: (() -> Void)?
    let details: [AgentDetailHeaderDetails.Line]
    let attentionCount: Int
    let usageSummary: AgentHeaderUsageSummary?
    let onRefreshUsage: (@MainActor () -> Void)?
    let onNextPillMaxXChange: (@MainActor (CGFloat?) -> Void)?
    let hidesTopDetailBar: Bool
    @Environment(\.isDuoInnerLandscape) private var isDuoInnerLandscape

    func body(content: Content) -> some View {
        let ignoredContainerEdges: Edge.Set =
            (hidesTopDetailBar && isDuoInnerLandscape) ? [.top, .horizontal] : .top
        let base = content
            .onWindowControlsHeightChange { windowControlsHeight = $0 }
            .background {
                // Keyboard geometry and the status bar inset follow this view's
                // own window, not whichever window of the app is key. The reader
                // also anchors the keyboard measurement to this screen's own
                // bottom edge, which a tab bar can hold above the window's (see
                // `TerminalKeyboardInset.contentBottomInset`).
                WindowReader(
                    onWindow: { window in
                        keyboardInset.attach(to: window)
                        mountedWindow.attach(window)
                    },
                    onView: { window, view in
                        keyboardInset.attach(to: window, contentAnchor: view)
                    },
                    onLayout: keyboardInset.contentEdgeDidChange)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            // Through every safe-area region, not only the container's: SwiftUI
            // can take the home-indicator inset for a keyboard's, and a
            // container-only background then leaves it the app's own color.
            .background {
                surfaceBackground
                    .ignoresSafeArea(.all, edges: surfaceEdges)
            }
            .ignoresSafeArea(.container, edges: ignoredContainerEdges)
            .modifier(OptionalNavigationBarColorScheme(colorScheme: toolbarColorScheme))
            .navigationBarBackButtonHidden(true)
            .interactivePopGestureEnabled(showsBackButton)
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            // `toolbarColorScheme` takes effect only while the bar background is
            // visible. A clear visible background keeps the bar visually absent
            // and the content unobscured while still applying status-bar contrast.
            .toolbarBackground(Color.clear, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)

        if hidesTopDetailBar {
            base
                .toolbar(.hidden, for: .navigationBar)
        } else {
            base
                .toolbar(portraitCoverHeaderFrame == nil ? .visible : .hidden, for: .navigationBar)
                .detailHeaderBarControls(
                    controlPlacement,
                    palette: palette,
                    isExpanded: $isHeaderExpanded,
                    actions: actions,
                    surfaceSwitch: surfaceSwitch,
                    onBack: onBack,
                    details: details,
                    attentionCount: attentionCount,
                    usageSummary: usageSummary,
                    onRefreshUsage: onRefreshUsage,
                    onNextPillMaxXChange: onNextPillMaxXChange)
                .prioritizesVerticalDetailToolbar()
        }
    }
}

private struct OptionalNavigationBarColorScheme: ViewModifier {
    let colorScheme: ColorScheme?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let colorScheme {
            content.toolbarColorScheme(colorScheme, for: .navigationBar)
        } else {
            content
        }
    }
}

extension View {
    /// Applies the shared window/keyboard reader, safe-area background,
    /// navigation bar configuration, and detail header toolbar controls used
    /// by both Agent Chat and Agent Terminal surfaces.
    func agentDetailNavigationChrome(
        keyboardInset: TerminalKeyboardInset,
        mountedWindow: WindowReference,
        windowControlsHeight: Binding<CGFloat>,
        surfaceBackground: Color,
        surfaceEdges: Edge.Set,
        showsBackButton: Bool,
        portraitCoverHeaderFrame: CGRect?,
        toolbarColorScheme: ColorScheme? = nil,
        controlPlacement: AgentDetailHeaderControlPlacement,
        palette: TerminalThemePalette,
        isHeaderExpanded: Binding<Bool>,
        actions: [AgentDetailHeaderAction],
        surfaceSwitch: AgentDetailSurfaceSwitch?,
        onBack: (() -> Void)?,
        details: [AgentDetailHeaderDetails.Line],
        attentionCount: Int,
        usageSummary: AgentHeaderUsageSummary? = nil,
        onRefreshUsage: (@MainActor () -> Void)? = nil,
        onNextPillMaxXChange: (@MainActor (CGFloat?) -> Void)? = nil,
        hidesTopDetailBar: Bool = false
    ) -> some View {
        modifier(AgentDetailNavigationChromeModifier(
            keyboardInset: keyboardInset,
            mountedWindow: mountedWindow,
            windowControlsHeight: windowControlsHeight,
            surfaceBackground: surfaceBackground,
            surfaceEdges: surfaceEdges,
            showsBackButton: showsBackButton,
            portraitCoverHeaderFrame: portraitCoverHeaderFrame,
            toolbarColorScheme: toolbarColorScheme,
            controlPlacement: controlPlacement,
            palette: palette,
            isHeaderExpanded: isHeaderExpanded,
            actions: actions,
            surfaceSwitch: surfaceSwitch,
            onBack: onBack,
            details: details,
            attentionCount: attentionCount,
            usageSummary: usageSummary,
            onRefreshUsage: onRefreshUsage,
            onNextPillMaxXChange: onNextPillMaxXChange,
            hidesTopDetailBar: hidesTopDetailBar))
    }

    /// Lightweight chrome modifier when the top detail bar is hidden and
    /// controls live in the bottom bar: avoids evaluating `actions`, `details`,
    /// `attentionCount`, or `usageSummary` inside the detail view's `body`.
    func agentDetailHiddenNavigationChrome(
        keyboardInset: TerminalKeyboardInset,
        mountedWindow: WindowReference,
        windowControlsHeight: Binding<CGFloat>,
        surfaceBackground: Color,
        surfaceEdges: Edge.Set,
        showsBackButton: Bool,
        portraitCoverHeaderFrame: CGRect?,
        toolbarColorScheme: ColorScheme? = nil,
        controlPlacement: AgentDetailHeaderControlPlacement,
        palette: TerminalThemePalette,
        isHeaderExpanded: Binding<Bool>
    ) -> some View {
        modifier(AgentDetailNavigationChromeModifier(
            keyboardInset: keyboardInset,
            mountedWindow: mountedWindow,
            windowControlsHeight: windowControlsHeight,
            surfaceBackground: surfaceBackground,
            surfaceEdges: surfaceEdges,
            showsBackButton: showsBackButton,
            portraitCoverHeaderFrame: portraitCoverHeaderFrame,
            toolbarColorScheme: toolbarColorScheme,
            controlPlacement: controlPlacement,
            palette: palette,
            isHeaderExpanded: isHeaderExpanded,
            actions: [],
            surfaceSwitch: nil,
            onBack: nil,
            details: [],
            attentionCount: 0,
            usageSummary: nil,
            onRefreshUsage: nil,
            onNextPillMaxXChange: nil,
            hidesTopDetailBar: true))
    }

    /// Puts the actions in their native toolbar. On a vertical bar the system
    /// supplies the overflow menu.
    ///
    /// `onBack` puts Back in the bar as well, for a screen whose header
    /// leaves it out. On iPhone Duo the system draws the bar along the
    /// display's side, Back first, where the floating one would sit at the
    /// top across the screen from the bar.
    func detailHeaderBarControls(
        _ placement: AgentDetailHeaderControlPlacement,
        palette: TerminalThemePalette,
        isExpanded: Binding<Bool>,
        actions: [AgentDetailHeaderAction],
        surfaceSwitch: AgentDetailSurfaceSwitch? = nil,
        onBack: (() -> Void)? = nil,
        details: [AgentDetailHeaderDetails.Line] = [],
        attentionCount: Int = 0,
        showsHorizontalTrailingControls: Bool = true,
        usageSummary: AgentHeaderUsageSummary? = nil,
        onRefreshUsage: (@MainActor () -> Void)? = nil,
        onNextPillMaxXChange: (@MainActor (CGFloat?) -> Void)? = nil
    ) -> some View {
        toolbar {
            #if compiler(>=6.4)
            if #available(iOS 27.1, *), placement == .verticalToolbar {
                AgentDetailHeaderVerticalBarControls(
                    isExpanded: isExpanded, actions: actions,
                    surfaceSwitch: surfaceSwitch, onBack: onBack, details: details,
                    attentionCount: attentionCount,
                    usageSummary: usageSummary, onRefreshUsage: onRefreshUsage)
            }
            #endif
            if placement == .horizontalToolbar {
                AgentDetailHeaderBarControls(
                    palette: palette, isExpanded: isExpanded, actions: actions,
                    surfaceSwitch: surfaceSwitch, details: details, onBack: onBack,
                    attentionCount: attentionCount, showsTrailingControls: showsHorizontalTrailingControls,
                    usageSummary: usageSummary, onRefreshUsage: onRefreshUsage,
                    onNextPillMaxXChange: onNextPillMaxXChange)
            }
        }
    }

    /// Agent and terminal details are task-oriented: when their native side
    /// controls compete with tabs, keep the controls and compact the tabs.
    @ViewBuilder
    func prioritizesVerticalDetailToolbar() -> some View {
        #if compiler(>=6.4)
        if #available(iOS 27.1, *) {
            toolbarVerticalCompressionBehavior(.prefersToolbarItems)
        } else {
            self
        }
        #else
        self
        #endif
    }

    /// Publishes `usesVerticalToolbar` for the screens below, from the
    /// system's vertical bar edge where the SDK and system have one. Behind
    /// a compiler check so Xcode 26 still builds it.
    @ViewBuilder
    func readsVerticalToolbar() -> some View {
        #if compiler(>=6.4)
        if #available(iOS 27.1, *) {
            modifier(VerticalToolbarReader())
        } else {
            self
        }
        #else
        self
        #endif
    }

    /// Liquid Glass where the system has it, a blur before that. The glass
    /// sits behind the icons at part strength, so the output under the
    /// buttons still shows through while the icons stay solid. Chat's
    /// floating buttons share it at their own strength.
    func headerGlass(
        in shape: some Shape, opacity: Double = AgentDetailHeader.glassOpacity
    ) -> some View {
        background {
            Group {
                if #available(iOS 26, *) {
                    Color.clear.glassEffect(.regular, in: shape)
                } else {
                    shape.fill(.ultraThinMaterial)
                }
            }
            .opacity(opacity)
        }
        .contentShape(shape)
    }
}

extension EnvironmentValues {
    /// Whether the system draws this screen's bars along the display's side,
    /// as iPhone Duo does on its outer display and on its inner one in
    /// landscape. A detail's Back, surface switch and More controls then move
    /// from its floating header into the bar.
    @Entry var usesVerticalToolbar = false
    @Entry var fitsAgentDetailToWindow = false
    @Entry var portraitCoverHeaderFrame: CGRect? = nil
    /// Unobstructed top-edge bar region beside the camera and corner status cluster
    /// on iPhone Duo portrait panels (outer cover or unfolded inner display).
    @Entry var duoTopCameraSideFrame: CGRect? = nil
    /// Whether the Agent detail is on the unfolded Duo inner display in portrait,
    /// where only the top-right corner holds the status cluster (no Dynamic Island
    /// across the top).
    @Entry var isDuoInnerPortrait = false
    /// Whether the Agent detail is on the unfolded Duo inner display in landscape,
    /// where iOS 27 otherwise reserves a ~64 pt vertical side rail even when the
    /// detail controls live in the bottom bar.
    @Entry var isDuoInnerLandscape = false
}

/// Computes the top inset for `AgentTerminalView` so compact notched phones and
/// windowed iPads keep full status/control clearance while Duo portrait and
/// outer cover panels reclaim the dead band above line 1 (matching Chat mode).
enum AgentTerminalTopInset {
    static let duoInnerPortraitInset: CGFloat = 4

    static func resolve(
        statusBarInset: CGFloat,
        windowControlsHeight: CGFloat,
        isDuoInnerPortrait: Bool,
        isDuoOuterDisplay: Bool = false
    ) -> CGFloat {
        if isDuoInnerPortrait || isDuoOuterDisplay {
            return max(windowControlsHeight, duoInnerPortraitInset)
        }
        return max(statusBarInset, windowControlsHeight)
    }
}

/// Resolves the compact context meter text for Chat so it stays in sync with
/// Terminal: prefers live terminal-scraped context percentages (e.g. `87%`)
/// over raw unnormalized transcript token counts (e.g. `454K`), which also
/// go stale on projected transcripts where only gated tool calls hydrate.
enum AgentSessionContextText {
    static func resolve(terminalStatusText: String?, transcriptContextTokens: Int?) -> String? {
        if let terminalStatusText, !terminalStatusText.isEmpty {
            return terminalStatusText
        }
        return transcriptContextTokens.map(AgentSessionUsage.compactTokens)
    }
}

/// Selects the frosted status-bar backdrop treatment for Agent detail surfaces.
/// Regular iPhones and iPads have a full-width top status bar, while iPhone Duo
/// portrait/cover panels place only a compact status cluster in the top-trailing
/// corner (and unfolded Duo landscape puts it in the system side rail).
enum AgentStatusBarScrimStyle: Equatable, Sendable {
    case none
    case topBand(height: CGFloat, fadeTail: CGFloat)
    case trailingCorner(width: CGFloat, height: CGFloat)

    static let defaultFadeTail: CGFloat = 20
    static let duoCornerWidth: CGFloat = 148
    static let duoCornerMinHeight: CGFloat = 54

    static func resolve(
        statusBarInset: CGFloat,
        isDuoInnerPortrait: Bool,
        isDuoOuterDisplay: Bool
    ) -> Self {
        guard statusBarInset > 0 else { return .none }
        if isDuoInnerPortrait || isDuoOuterDisplay {
            return .trailingCorner(
                width: duoCornerWidth,
                height: max(statusBarInset + 10, duoCornerMinHeight))
        }
        return .topBand(height: statusBarInset, fadeTail: defaultFadeTail)
    }
}

/// Subtle frosted material + theme-colored fade behind the system status bar so
/// scrolling Chat messages (or Duo top-right terminal cells) stay legible under
/// the clock and status icons without adding a hard bar.
struct AgentStatusBarScrim: View {
    let color: Color
    let style: AgentStatusBarScrimStyle

    var body: some View {
        switch style {
        case .none:
            EmptyView()
        case let .topBand(height, fadeTail):
            let total = height + fadeTail
            let solidStop = total > 0 ? min(0.95, height / total) : 0.75
            ZStack {
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .opacity(0.35)
                    .mask(
                        LinearGradient(
                            stops: [
                                .init(color: .black, location: 0),
                                .init(color: .black.opacity(0.55), location: solidStop),
                                .init(color: .clear, location: 1),
                            ],
                            startPoint: .top,
                            endPoint: .bottom)
                    )
                LinearGradient(
                    stops: [
                        .init(color: color, location: 0),
                        .init(color: color.opacity(0.92), location: solidStop * 0.72),
                        .init(color: color.opacity(0.68), location: solidStop),
                        .init(color: color.opacity(0), location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom)
            }
            .frame(maxWidth: .infinity)
            .frame(height: total)
            .ignoresSafeArea(.container, edges: .top)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        case let .trailingCorner(width, height):
            let mask = RadialGradient(
                stops: [
                    .init(color: .black, location: 0),
                    .init(color: .black.opacity(0.85), location: 0.55),
                    .init(color: .clear, location: 1),
                ],
                center: .topTrailing,
                startRadius: 8,
                endRadius: max(width, height))
            ZStack {
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .mask(mask)
                Rectangle()
                    .fill(color.opacity(0.58))
                    .mask(mask)
            }
            .frame(width: width, height: height)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .ignoresSafeArea(.container, edges: .top)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// Pure hardware-panel checks for iPhone Duo's unique native resolutions
/// (`1398 × 2034` cover display, `2007 × 2853` unfolded inner display).
/// Unfolded Duo inner panels can report `.pad` user-interface idiom on iOS 27,
/// so inner-panel detection must not require `.phone`.
enum AgentDuoDisplay {
    static func isOuterDisplay(nativePixelSize size: CGSize, idiom: UIUserInterfaceIdiom) -> Bool {
        let coverPanel = min(size.width, size.height) == 1398 && max(size.width, size.height) == 2034
        return idiom == .phone && coverPanel
    }

    static func isInnerDisplay(nativePixelSize size: CGSize, idiom: UIUserInterfaceIdiom) -> Bool {
        let innerPanel = min(size.width, size.height) == 2007 && max(size.width, size.height) == 2853
        return (idiom == .phone || idiom == .pad) && innerPanel
    }
}

extension UIWindow {
    /// Whether the window is on the Duo cover panel. Native pixels identify the active panel across rotation and
    /// Display Zoom.
    var isDuoOuterDisplay: Bool {
        guard let display = windowScene?.screen else { return false }
        return AgentDuoDisplay.isOuterDisplay(
            nativePixelSize: display.nativeBounds.size,
            idiom: traitCollection.userInterfaceIdiom)
    }

    /// Whether the window is on the unfolded Duo inner panel (2007 x 2853 native pixels).
    var isDuoInnerDisplay: Bool {
        guard let display = windowScene?.screen else { return false }
        return AgentDuoDisplay.isInnerDisplay(
            nativePixelSize: display.nativeBounds.size,
            idiom: traitCollection.userInterfaceIdiom)
    }
}

extension View {
    /// A sheet's navigation bar goes vertical on the Duo cover display as an Agent detail's does, and the side
    /// column takes about 76 pt of the sheet's width. Keep the bar horizontal there.
    @ViewBuilder func keepsToolbarHorizontalOnOuterDisplay() -> some View {
        #if compiler(>=6.4)
        if #available(iOS 27.1, *) {
            modifier(OuterDisplayHorizontalToolbar())
        } else { self }
        #else
        self
        #endif
    }

    /// The Duo cover display has a narrow, full-height system reservation while its
    /// native bar is vertical. Keep the system status and detail actions horizontal
    /// on this display for the entire lifetime of either Agent surface.
    @ViewBuilder func usesAgentDetailToolbar() -> some View {
        #if compiler(>=6.4)
        if #available(iOS 27.1, *) {
            modifier(AgentDetailToolbar())
        } else { self }
        #else
        self
        #endif
    }
}

#if compiler(>=6.4)
@available(iOS 27.1, *)
private struct OuterDisplayHorizontalToolbar: ViewModifier {
    @State private var mounted = WindowReference()
    @State private var outerDisplay = false

    func body(content: Content) -> some View {
        content
            .toolbarVerticalBehavior(outerDisplay ? .disabled : .automatic)
            .background {
                WindowReader(onWindow: mounted.attach, onLayout: {
                    guard let window = mounted.window else { return }
                    let outer = window.isDuoOuterDisplay
                    if outerDisplay != outer { outerDisplay = outer }
                })
            }
    }
}

@available(iOS 27.1, *)
private struct AgentDetailToolbar: ViewModifier {
    @Environment(\.detailBarRow) private var parentBand
    @Environment(\.detailTopChromeInset) private var parentTop
    @State private var mounted = WindowReference()
    @State private var outerDisplay = false
    @State private var innerPortrait = false
    @State private var innerLandscape = false
    @State private var portraitHeaderFrame: CGRect?
    @State private var cameraSideFrame: CGRect?
    @State private var band: NavigationBarBand?

    func body(content: Content) -> some View {
        let nativeBand = outerDisplay ? band ?? parentBand : parentBand
        let nativeInset = outerDisplay ? max(parentTop, nativeBand?.bottom ?? 0) : parentTop
        content
            // Agent detail controls live in the bottom bar on every display, so
            // never reserve iOS 27's ~64-76 pt vertical side toolbar rail.
            .environment(\.usesVerticalToolbar, false)
            .environment(\.fitsAgentDetailToWindow, outerDisplay)
            .environment(\.isDuoInnerPortrait, innerPortrait)
            .environment(\.isDuoInnerLandscape, innerLandscape)
            .environment(\.portraitCoverHeaderFrame, portraitHeaderFrame)
            .environment(\.duoTopCameraSideFrame, cameraSideFrame)
            .environment(\.detailBarRow, portraitHeaderFrame == nil ? nativeBand : nil)
            .environment(\.detailTopChromeInset, portraitHeaderFrame.map { AgentDetailHeader.contentClearance(top: $0.minY) } ?? nativeInset)
            .toolbarVerticalBehavior(.disabled)
            .background {
                WindowReader(onWindow: { window in
                    mounted.attach(window)
                    Task { @MainActor in
                        syncDisplayTraits(from: window)
                    }
                }, onLayout: {
                    guard let window = mounted.window else { return }
                    syncDisplayTraits(from: window)
                })
                if outerDisplay && portraitHeaderFrame == nil {
                    NavigationBarTopReader { band = $0 }
                }
            }
    }

    private func syncDisplayTraits(from window: UIWindow) {
        let outer = window.isDuoOuterDisplay
        if outerDisplay != outer { outerDisplay = outer }
        let inner = window.isDuoInnerDisplay
        let isInnerPort = inner && window.bounds.height > window.bounds.width
        let isInnerLand = inner && window.bounds.width > window.bounds.height
        if innerPortrait != isInnerPort { innerPortrait = isInnerPort }
        if innerLandscape != isInnerLand { innerLandscape = isInnerLand }
        let frame = outer && window.bounds.height > window.bounds.width ? Self.statusBandRow(in: window) : nil
        if portraitHeaderFrame != frame { portraitHeaderFrame = frame }
        let sideFrame: CGRect?
        if let frame {
            sideFrame = frame
        } else if isInnerPort, let candidate = Self.statusBandRow(in: window),
                  candidate.width <= window.bounds.width - 100
        {
            sideFrame = candidate
        } else {
            sideFrame = nil
        }
        if cameraSideFrame != sideFrame { cameraSideFrame = sideFrame }
    }

    /// UIKit's bar region leaves room for the live status items on the cover display.
    private static func statusBandRow(in window: UIWindow) -> CGRect? {
        let windowFrame = window.bounds
        let safe = window.safeAreaInsets
        let band = CGRect(x: windowFrame.minX + safe.left, y: windowFrame.minY,
                          width: windowFrame.width - safe.left - safe.right, height: safe.top)
        guard band.height >= AgentDetailHeader.controlSize else { return nil }
        let region = UIView.LayoutRegion.bar(onEdge: UIRectEdge.top, extent: AgentDetailHeader.controlSize)
        let bar = windowFrame.inset(by: window.edgeInsets(for: region))
        guard bar.height >= AgentDetailHeader.controlSize - 0.01, bar.width >= AgentDetailHeader.controlSize,
              band.insetBy(dx: -0.01, dy: -0.01).contains(bar) else { return nil }
        let margin = min(4, (bar.width - AgentDetailHeader.controlSize) / 2)
        return bar.insetBy(dx: margin, dy: 0)
    }
}
#endif

/// The native side bar can inset the entire detail. Give the terminal and its input rows
/// the part of their column inside the window's hardware safe area, down to the home indicator.
struct AgentDetailViewport<Content: View>: View {
    let window: UIWindow?
    @ViewBuilder let content: () -> Content
    @Environment(\.fitsAgentDetailToWindow) private var fitsWindow
    @Environment(\.isDuoInnerPortrait) private var isDuoInnerPortrait
    @Environment(\.isDuoInnerLandscape) private var isDuoInnerLandscape
    @Environment(\.layoutDirection) private var direction

    var body: some View {
        let ignoredEdges: Edge.Set =
            fitsWindow ? .all : (isDuoInnerLandscape ? .horizontal : (isDuoInnerPortrait ? .top : []))
        GeometryReader { proxy in
            let frame = proxy.frame(in: .global)
            let safe = fitsWindow ? window.map { $0.bounds.inset(by: $0.safeAreaInsets) } : nil
            let left = max(0, (safe?.minX ?? frame.minX) - frame.minX)
            let right = max(0, frame.maxX - (safe?.maxX ?? frame.maxX))
            let bottom = max(0, frame.maxY - (safe?.maxY ?? frame.maxY))
            content()
                .frame(width: max(0, proxy.size.width - left - right),
                       height: max(0, proxy.size.height - bottom), alignment: .top)
                .padding(.leading, direction == .leftToRight ? left : right)
        }
        .ignoresSafeArea(.container, edges: ignoredEdges)
    }
}

#if compiler(>=6.4)
@available(iOS 27.1, *)
private struct VerticalToolbarReader: ViewModifier {
    @Environment(\.toolbarVerticalEdge) private var toolbarVerticalEdge

    func body(content: Content) -> some View {
        content.environment(\.usesVerticalToolbar, toolbarVerticalEdge != nil)
    }
}
#endif

/// The theme's background behind the header's band, solid under the title
/// capsule and fading out below it, so that nothing scrolling under the capsule
/// can be read through its glass, in every layout and with Reduce Transparency
/// on. It reserves no room: content starts below it by `contentClearance`.
struct AgentDetailHeaderBackdrop: View {
    let color: Color
    /// Where the header's top edge sits (`AgentDetailHeader.top`).
    let top: CGFloat

    /// How far it fades below the capsule's edge.
    static let tail: CGFloat = 18

    static func height(top: CGFloat) -> CGFloat {
        AgentDetailHeader.contentClearance(top: top) + tail
    }

    /// The share of the background that covers a point `y` down from the top.
    static func opacity(at y: CGFloat, top: CGFloat) -> Double {
        let solid = AgentDetailHeader.contentClearance(top: top)
        guard y > solid else { return 1 }
        return max(0, 1 - Double((y - solid) / tail))
    }

    var body: some View {
        let height = Self.height(top: top)
        let solid = AgentDetailHeader.contentClearance(top: top) / height
        LinearGradient(
            stops: [
                .init(color: color, location: 0),
                .init(color: color, location: solid),
                .init(color: color.opacity(0), location: 1),
            ],
            startPoint: .top, endPoint: .bottom
        )
        .frame(height: height)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

extension EnvironmentValues {
    @Entry var movesConsoleTabsForTyping = false
    @Entry var consoleKeyboardNavigation: ConsoleKeyboardNavigation? = nil
    @Entry var actionQueueNextProvider: ActionQueueNextProvider? = nil
    @Entry var noteUserTyping: (@MainActor () -> Void)? = nil
}

/// Defers intrusive prompt presentation while the user is actively typing
/// until they have paused for `quietDuration` (default 3 seconds).
@MainActor
@Observable
final class TypingPromptPause {
    static let defaultQuietDuration: Duration = .seconds(3)

    private(set) var isDeferringPrompt = false
    @ObservationIgnored private let quietDuration: Duration
    @ObservationIgnored private var resumeTask: Task<Void, Never>?

    init(quietDuration: Duration = TypingPromptPause.defaultQuietDuration) {
        self.quietDuration = quietDuration
    }

    func noteTyping() {
        isDeferringPrompt = true
        resumeTask?.cancel()
        let delay = quietDuration
        resumeTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.resumeTask = nil
            self.isDeferringPrompt = false
        }
    }

    func cancel() {
        resumeTask?.cancel()
        resumeTask = nil
        isDeferringPrompt = false
    }
}

/// Supplies the next highest-priority Action Queue agent to `AgentDetailHeader`
/// without requiring every intermediate surface wrapper to forward extra callbacks.
@MainActor
final class ActionQueueNextProvider {
    let console: ConsoleStore
    let currentAgentID: ConsoleAgent.ID
    let onNavigate: @MainActor (ConsoleAgent.ID) -> Void

    init(
        console: ConsoleStore,
        currentAgentID: ConsoleAgent.ID,
        onNavigate: @escaping @MainActor (ConsoleAgent.ID) -> Void
    ) {
        self.console = console
        self.currentAgentID = currentAgentID
        self.onNavigate = onNavigate
    }

    var nextAgent: ConsoleAgent? {
        console.nextActionQueueAgent(excluding: currentAgentID)
    }

    var remainingCount: Int {
        console.actionQueueCount(excluding: currentAgentID)
    }
}

/// Compact "Next (N)" pill shown in `AgentDetailHeader` when another agent waits in the
/// Action Queue, navigating directly to that agent without backing out to the list.
struct ActionQueueNextPill: View {
    var usesHeaderGlass: Bool = true
    var isCompact: Bool = false
    var pillHeight: CGFloat? = nil
    var overrideNextAgent: ConsoleAgent? = nil
    var overrideCount: Int? = nil
    var overrideAction: (@MainActor () -> Void)? = nil
    var onFrameMaxXChange: (@MainActor (CGFloat?) -> Void)? = nil

    @Environment(\.actionQueueNextProvider) private var provider

    private var nextAgent: ConsoleAgent? {
        overrideNextAgent ?? provider?.nextAgent
    }

    private var remainingCount: Int {
        overrideCount ?? provider?.remainingCount ?? 0
    }

    var body: some View {
        if let next = nextAgent, remainingCount > 0 {
            let isUrgent = next.agent.status == .blocked || next.agent.status == .error
            let dotColor = Color(uiColor: isUrgent ? AgentStatusPalette.redInk : AgentStatusPalette.greenInk)
            let washColor = Color(uiColor: isUrgent ? AgentStatusPalette.red : AgentStatusPalette.green)
            let resolvedHeight = pillHeight ?? (usesHeaderGlass ? AgentDetailHeader.controlSize : 32)
            let button = Button {
                if let overrideAction {
                    overrideAction()
                } else {
                    provider?.onNavigate(next.id)
                }
            } label: {
                HStack(spacing: isCompact ? 4 : 5) {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                    Text(isCompact
                         ? String(localized: "Next \(remainingCount)")
                         : String(localized: "Next (\(remainingCount))"))
                        .font(.system(size: isCompact ? 12 : 13, weight: .semibold).monospacedDigit())
                        .lineLimit(1)
                    if !isCompact {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.horizontal, isCompact ? 9 : 12)
                .frame(height: resolvedHeight)
                .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .fixedSize()
            .accessibilityLabel("Next agent needing attention")
            .accessibilityValue(String(localized: "\(remainingCount) remaining"))
            .accessibilityIdentifier("agent.header.next-action-queue")

            Group {
                if usesHeaderGlass {
                    button.headerGlass(in: .capsule)
                } else {
                    button.background(washColor.opacity(0.18), in: Capsule())
                        .overlay(Capsule().strokeBorder(dotColor.opacity(0.28), lineWidth: 0.75))
                }
            }
            .onGeometryChange(for: CGFloat?.self) { proxy in
                let rect = proxy.frame(in: .global)
                return rect.width >= 20 ? rect.maxX : nil
            } action: { maxX in
                onFrameMaxXChange?(maxX)
            }
            .onDisappear { onFrameMaxXChange?(nil) }
        } else if onFrameMaxXChange != nil {
            Color.clear
                .frame(width: 0, height: 0)
                .onAppear { onFrameMaxXChange?(nil) }
        }
    }
}

/// Model backing the unified all-bottom control bar (`AgentBottomControlBar`)
/// that replaces the top floating header and horizontal agent chip scroller on
/// Agent Chat and Agent Terminal surfaces.
@MainActor
struct AgentBottomControlBarModel {
    let palette: TerminalThemePalette
    let status: AgentStatus
    let title: AgentDetailHeaderTitle
    var connectionStatusTitle: String? = nil
    var isQuietlyReconnecting: Bool = false
    var catchUp: ChatCatchUp.Presentation = .none
    var sessionSettings: AgentSessionSettings? = nil
    var sessionControls: AgentSessionControls? = nil
    var onBack: (() -> Void)? = nil
    var onRevealSidebar: (() -> Void)? = nil
    var attentionCount: Int = 0
    var actions: [AgentDetailHeaderAction] = []
    var surfaceSwitch: AgentDetailSurfaceSwitch? = nil
    var usageSummary: AgentHeaderUsageSummary? = nil
    var onRefreshUsage: (@MainActor () -> Void)? = nil
    var onOpenFiles: (@MainActor () -> Void)? = nil
    /// Compact per-session context readout (e.g. `273K` or `44.0%`).
    var sessionContextText: String? = nil
}

/// All-bottom agent control bar living in the former quick-switcher row:
/// `[<]` back/sidebar, flexible `[● Title ▾]` menu (details, usage, model/effort,
/// switch agent), Action Queue `Next` pill, opportunistic Usage badge on wide
/// widths, and `[Chat/Term | •••]` shared capsule.
struct AgentBottomControlBar: View {
    let model: AgentBottomControlBarModel
    let switcher: TerminalAgentSwitcher
    var hidesInlineUsage = false
    var trailingPadding: CGFloat = 4

    enum UsageDisplay: Equatable {
        case hidden
        case primaryWindow
        case full
    }

    static let controlHeight: CGFloat = 32
    static let compactNextWidthThreshold: CGFloat = 380
    static let inlineModelWidthThreshold: CGFloat = 320
    static let inlineEffortWidthThreshold: CGFloat = 400
    static let compactUsageWidthThreshold: CGFloat = 420
    static let fullUsageWidthThreshold: CGFloat = 520
    static let compactBackBadgeThreshold: CGFloat = 290

    static func inlineModelText(
        for width: CGFloat,
        settings: AgentSessionSettings?,
        connectionStatusTitle: String?
    ) -> String? {
        guard connectionStatusTitle == nil,
              width >= inlineModelWidthThreshold,
              let raw = settings?.model, !raw.isEmpty
        else { return nil }
        if width >= inlineEffortWidthThreshold, let line = settings?.modelLine {
            return line
        }
        return AgentSessionSettings.modelTitle(raw)
    }

    static func usageDisplay(for width: CGFloat, summary: AgentHeaderUsageSummary?) -> UsageDisplay {
        guard width >= compactUsageWidthThreshold,
              let badge = summary?.badgeText, !badge.isEmpty
        else { return .hidden }
        return width >= fullUsageWidthThreshold ? .full : .primaryWindow
    }

    static func usageBadgeText(for summary: AgentHeaderUsageSummary, mode: UsageDisplay) -> String? {
        switch mode {
        case .hidden:
            return nil
        case .full:
            return summary.badgeText
        case .primaryWindow:
            if let badge = summary.badgeText {
                return badge.split(separator: "·", maxSplits: 1).first?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? badge
            }
            return nil
        }
    }

    @State private var barWidth: CGFloat = 0
    @State private var isShowingSessionSheet = false
    @State private var isOnScreen = false
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    private var hairline: CGFloat { 1 / max(displayScale, 1) }

    private var details: [AgentDetailHeaderDetails.Line] {
        AgentDetailHeaderDetails.lines(title: model.title, settings: model.sessionSettings)
    }

    private var controls: AgentSessionControls? {
        model.sessionControls.flatMap { $0.modelChoices.isEmpty ? nil : $0 }
    }

    private var inlineRepoTitle: String? {
        guard model.connectionStatusTitle == nil,
              let repo = model.title.repoOrFolder?.trimmingCharacters(in: .whitespacesAndNewlines),
              !repo.isEmpty,
              repo.caseInsensitiveCompare(model.title.title) != .orderedSame
        else { return nil }
        return repo
    }

    private var offersSessionSheet: Bool {
        switcher.items.count > 1
            || controls != nil
            || (model.sessionSettings?.modelLine?.isEmpty == false)
    }

    private var usageDisplayMode: UsageDisplay {
        guard !hidesInlineUsage else { return .hidden }
        return Self.usageDisplay(for: barWidth, summary: model.usageSummary)
    }

    private var showsBackBadge: Bool {
        barWidth == 0 || barWidth >= Self.compactBackBadgeThreshold
    }

    private var isCompactNextPill: Bool {
        barWidth > 0 && barWidth < Self.compactNextWidthThreshold
    }

    private var pillFill: Color {
        Color(uiColor: .secondarySystemFill)
    }

    private var pillBorder: Color {
        Color(uiColor: .separator).opacity(0.45)
    }

    var body: some View {
        HStack(spacing: 6) {
            leadingNavigationButton
            titlePillMenu
                .layoutPriority(1)
            ActionQueueNextPill(
                usesHeaderGlass: false,
                isCompact: isCompactNextPill,
                pillHeight: Self.controlHeight)
            if let summary = model.usageSummary,
               let badgeText = Self.usageBadgeText(for: summary, mode: usageDisplayMode)
            {
                bottomUsageBadge(summary: summary, text: badgeText)
            }
            trailingActionCapsule
        }
        .padding(.leading, 8)
        .padding(.trailing, trailingPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .top) {
            if model.isQuietlyReconnecting || model.connectionStatusTitle != nil {
                ReconnectShimmerHairline(tint: model.palette.foreground)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            if abs(width - barWidth) > 0.5 { barWidth = width }
        }
    }

    @ViewBuilder
    private var leadingNavigationButton: some View {
        if let onBack = model.onBack {
            let badge = showsBackBadge ? AgentDetailHeaderAttention.badge(model.attentionCount) : nil
            Button(action: onBack) {
                HStack(spacing: 3) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 14, weight: .semibold))
                    if let badge {
                        Text(verbatim: badge)
                            .font(.system(size: 11, weight: .bold).monospacedDigit())
                            .foregroundStyle(.background)
                            .padding(.horizontal, 5)
                            .frame(minWidth: 18, minHeight: 18)
                            .background(Capsule().fill(.primary))
                    }
                }
                .foregroundStyle(Color(uiColor: .label))
                .padding(.horizontal, badge == nil ? 0 : 8)
                .frame(minWidth: Self.controlHeight)
                .frame(height: Self.controlHeight)
                .background(pillFill, in: Capsule())
                .overlay(Capsule().strokeBorder(pillBorder, lineWidth: hairline))
                .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .fixedSize()
            .accessibilityLabel("Back")
            .accessibilityValue(AgentDetailHeaderAttention.spokenValue(model.attentionCount) ?? "")
            .accessibilityIdentifier("agent.header.back")
        } else if let onRevealSidebar = model.onRevealSidebar {
            Button(action: onRevealSidebar) {
                Image(systemName: "sidebar.left")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Color(uiColor: .label))
                    .frame(width: Self.controlHeight, height: Self.controlHeight)
                    .background(pillFill, in: Circle())
                    .overlay(Circle().strokeBorder(pillBorder, lineWidth: hairline))
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .fixedSize()
            .accessibilityLabel("Show Sidebar")
            .accessibilityIdentifier("agent.header.sidebar")
        }
    }

    private var titlePillMenu: some View {
        let primary = model.connectionStatusTitle ?? model.title.title
        let spokenStatus: String? = switch model.catchUp {
        case .updating where model.connectionStatusTitle == nil: String(localized: "Updating…")
        case .upToDate where model.connectionStatusTitle == nil: String(localized: "Up to date")
        default: nil
        }
        let spokenValue = ([primary, inlineRepoTitle, spokenStatus].compactMap { $0 }).joined(separator: ", ")

        let pillLabel = HStack(spacing: 5) {
            titleStatusIndicator
                .fixedSize()
                .layoutPriority(3)
            Text(verbatim: primary)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(Color(uiColor: .label))
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(2)
            if let repo = inlineRepoTitle {
                Text(verbatim: "· \(repo)")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(0)
            }
            Spacer(minLength: 0)
            if offersSessionSheet {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .layoutPriority(3)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 10)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .frame(height: Self.controlHeight)
        .background(pillFill, in: Capsule())
        .overlay(Capsule().strokeBorder(pillBorder, lineWidth: hairline))
        .contentShape(.capsule)

        return Group {
            if offersSessionSheet {
                Button {
                    isShowingSessionSheet = true
                } label: {
                    pillLabel
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Session and agents")
                .accessibilityValue(Text(verbatim: spokenValue))
                .accessibilityHint("Opens model settings and switches between open agents")
            } else {
                pillLabel
                    .accessibilityLabel("Agent")
                    .accessibilityValue(Text(verbatim: spokenValue))
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity)
        .accessibilityIdentifier("agent-header-model")
        .sheet(isPresented: $isShowingSessionSheet) {
            AgentSessionSwitcherSheet(
                model: model,
                switcher: switcher,
                controls: controls)
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
    }

    private func switcherItemIcon(_ item: TerminalAgentSwitcherItem) -> String {
        if item.id == switcher.selectedID { return "checkmark" }
        switch item.status {
        case .blocked, .error: return "exclamationmark.circle"
        case .working: return "circle.fill"
        default: return "circle"
        }
    }

    @ViewBuilder
    private var titleStatusIndicator: some View {
        if model.connectionStatusTitle != nil || model.catchUp == .updating {
            ProgressView()
                .controlSize(.mini)
                .frame(width: 12, height: 12)
                .accessibilityHidden(true)
        } else if model.isQuietlyReconnecting {
            let isPaused = reduceMotion || scenePhase != .active || !isOnScreen
            TimelineView(.animation(minimumInterval: 1.0 / 8.0, paused: isPaused)) { context in
                let opacity = isPaused
                    ? 0.72
                    : 0.42 + 0.58 * (0.5 + 0.5 * sin(context.date.timeIntervalSinceReferenceDate * 4.2))
                Circle()
                    .fill(Color(uiColor: model.status.inkUIColor).opacity(opacity))
                    .frame(width: 7, height: 7)
            }
            .onAppear { isOnScreen = true }
            .onDisappear { isOnScreen = false }
            .accessibilityHidden(true)
        } else if model.catchUp == .upToDate {
            Image(systemName: "checkmark")
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(model.palette.success)
                .accessibilityHidden(true)
        } else {
            Circle()
                .fill(Color(uiColor: model.status.inkUIColor))
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
        }
    }

    private func bottomUsageBadge(summary: AgentHeaderUsageSummary, text: String) -> some View {
        let segments = AgentHeaderUsageSummary.badgeSegments(for: text, summary: summary)
        return Menu {
            AgentHeaderUsageMenuContent(summary: summary, onRefresh: model.onRefreshUsage)
        } label: {
            AgentUsageBadgeSegmentsView(
                segments: segments,
                fallbackText: text,
                fontSize: 11.5,
                dotSize: 6,
                spacing: 4,
                successColor: model.palette.success,
                primaryNeutralColor: Color(uiColor: .label),
                secondaryNeutralColor: Color(uiColor: .label),
                separatorColor: Color(uiColor: .secondaryLabel))
            .padding(.horizontal, 9)
            .frame(height: Self.controlHeight)
            .background(pillFill, in: Capsule())
            .overlay(Capsule().strokeBorder(pillBorder, lineWidth: hairline))
            .contentShape(.capsule)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Subscription usage")
        .accessibilityValue(Text(verbatim: text))
        .accessibilityIdentifier("agent.header.usage")
    }

    @ViewBuilder
    private var trailingActionCapsule: some View {
        if let surfaceSwitch = model.surfaceSwitch {
            HStack(spacing: 0) {
                AgentDetailSurfaceButton(control: surfaceSwitch, pointSize: 14)
                    .foregroundStyle(Color(uiColor: .label))
                    .frame(width: 32, height: Self.controlHeight)
                    .contentShape(.rect)
                    .buttonStyle(.plain)
                Rectangle()
                    .fill(Color(uiColor: .separator))
                    .frame(width: hairline, height: 14)
                moreMenuButton(width: 32)
            }
            .padding(.horizontal, 2)
            .fixedSize()
            .background(pillFill, in: Capsule())
            .overlay(Capsule().strokeBorder(pillBorder, lineWidth: hairline))
        } else {
            moreMenuButton(width: Self.controlHeight)
                .background(pillFill, in: Circle())
                .overlay(Circle().strokeBorder(pillBorder, lineWidth: hairline))
        }
    }

    private func moreMenuButton(width: CGFloat) -> some View {
        Menu {
            AgentDetailHeaderMenuItems(
                actions: model.actions,
                isExpanded: .constant(true),
                details: details,
                modelMenu: controls.map {
                    AgentHeaderModelMenu(
                        controls: $0,
                        settings: model.sessionSettings,
                        isRecovering: model.connectionStatusTitle != nil)
                },
                usageSummary: model.usageSummary,
                onRefreshUsage: model.onRefreshUsage,
                showsHeaderExpansionToggle: false)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color(uiColor: .label))
                .frame(width: width, height: Self.controlHeight)
                .contentShape(.rect)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel("More")
        .accessibilityIdentifier("agent.header.more")
    }
}

/// Rich bottom-bar session inspector and agent switcher sheet presented when
/// tapping the title pill: displays the active session header, model/effort
/// controls (removed from the bar itself so session + repo own the pill), and
/// styled agent switcher cards with status avatars, workspace/repo metadata,
/// and status pills.
struct AgentSessionSwitcherSheet: View {
    let model: AgentBottomControlBarModel
    let switcher: TerminalAgentSwitcher
    let controls: AgentSessionControls?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.displayScale) private var displayScale

    private var hairline: CGFloat { 1 / max(displayScale, 1) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    currentSessionCard
                    if controls != nil || model.sessionSettings?.modelLine != nil {
                        modelSection
                    }
                    if switcher.items.count > 1 {
                        agentsSection
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("Session")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private var currentSessionCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                AgentStatusAvatar(
                    mark: AgentKindMark(kind: model.title.kind),
                    status: model.status,
                    diameter: 38)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: model.title.title)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 6) {
                        if let repo = model.title.repoOrFolder {
                            Label {
                                Text(verbatim: repo)
                                    .lineLimit(1)
                            } icon: {
                                Image(systemName: "folder.fill")
                                    .font(.system(size: 10))
                            }
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                        }
                        if let statusTitle = model.status.displayTitle {
                            statusBadge(status: model.status, title: statusTitle)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            if let directory = model.title.directory {
                Text(verbatim: directory)
                    .font(.caption.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color(uiColor: .separator).opacity(0.35), lineWidth: hairline)
        )
    }

    @ViewBuilder
    private var modelSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Model")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
                .padding(.horizontal, 4)

            VStack(alignment: .leading, spacing: 12) {
                if let controls {
                    let isInteractive = controls.isEnabled && model.connectionStatusTitle == nil
                    let ordered = Self.orderedModelChoices(
                        from: controls.modelChoices,
                        activeModel: model.sessionSettings?.model,
                        matches: controls.modelMatches)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(ordered.choices, id: \.id) { choice in
                                let isSelected = choice.id == ordered.selectedID
                                Button {
                                    if !isSelected {
                                        controls.setModel(choice.id)
                                    }
                                    dismiss()
                                } label: {
                                    HStack(spacing: 5) {
                                        if isSelected {
                                            Image(systemName: "checkmark")
                                                .font(.system(size: 11, weight: .bold))
                                        }
                                        Text(verbatim: choice.title)
                                            .font(.subheadline.weight(isSelected ? .semibold : .medium))
                                            .lineLimit(1)
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .foregroundStyle(isSelected ? Color.white : Color(uiColor: .label))
                                    .background(
                                        Capsule().fill(isSelected ? Color.accentColor : Color(uiColor: .tertiarySystemFill))
                                    )
                                }
                                .buttonStyle(.plain)
                                .disabled(!isInteractive && !isSelected)
                                .opacity(isInteractive || isSelected ? 1 : 0.55)
                            }
                        }
                    }

                    if !controls.effortChoices.isEmpty {
                        Divider()
                        HStack(spacing: 8) {
                            Text("Effort")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(controls.effortChoices, id: \.self) { level in
                                        let isSelected = model.sessionSettings?.effort?.caseInsensitiveCompare(level) == .orderedSame
                                        Button {
                                            controls.setEffort(level)
                                            dismiss()
                                        } label: {
                                            Text(verbatim: level)
                                                .font(.caption.weight(isSelected ? .semibold : .medium))
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 5)
                                                .foregroundStyle(isSelected ? Color.white : Color(uiColor: .label))
                                                .background(
                                                    Capsule().fill(isSelected ? Color.accentColor : Color(uiColor: .tertiarySystemFill))
                                                )
                                        }
                                        .buttonStyle(.plain)
                                        .disabled(!isInteractive)
                                        .opacity(isInteractive ? 1 : 0.55)
                                    }
                                }
                            }
                        }
                    }

                    if !isInteractive {
                        Text(model.connectionStatusTitle != nil
                            ? String(localized: "Reconnect to switch models.")
                            : String(localized: "Model switching is available while the agent is idle."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if let line = model.sessionSettings?.modelLine {
                    HStack(spacing: 8) {
                        Image(systemName: "cpu")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Text(verbatim: line)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                        Spacer(minLength: 0)
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color(uiColor: .separator).opacity(0.35), lineWidth: hairline)
            )
        }
    }

    private var agentsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Open Agents")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                Spacer()
                Text(switcher.items.count.formatted())
                    .font(.footnote.weight(.medium).monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 4)

            VStack(spacing: 0) {
                ForEach(Array(switcher.items.enumerated()), id: \.element.id) { index, item in
                    let isSelected = item.id == switcher.selectedID
                    if index > 0 {
                        Divider().padding(.leading, 58)
                    }
                    Button {
                        dismiss()
                        if !isSelected {
                            switcher.onSelect(item.id)
                        }
                    } label: {
                        HStack(alignment: .center, spacing: 12) {
                            AgentStatusAvatar(
                                mark: AgentKindMark(kind: item.kind),
                                status: item.status,
                                diameter: 34)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 5) {
                                    Text(verbatim: item.title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                    if item.isPinned {
                                        Image(systemName: "pin.fill")
                                            .font(.system(size: 10))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                let meta = Self.subtitleParts(for: item)
                                if !meta.isEmpty {
                                    Text(verbatim: meta.joined(separator: " · "))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }
                            }
                            Spacer(minLength: 8)
                            if let statusTitle = item.status.displayTitle {
                                statusBadge(status: item.status, title: statusTitle)
                            }
                            if isSelected {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(isSelected ? Color.accentColor.opacity(0.08) : Color.clear)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            }
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color(uiColor: .separator).opacity(0.35), lineWidth: hairline)
            )
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    /// Places the currently active model first in the strip so it is immediately
    /// visible and highlighted without scrolling. If the active model is not in
    /// `choices`, inserts a leading selected chip for it.
    nonisolated static func orderedModelChoices(
        from choices: [(id: String, title: String)],
        activeModel: String?,
        matches: (String?, String) -> Bool
    ) -> (choices: [(id: String, title: String)], selectedID: String?) {
        if let index = choices.firstIndex(where: { matches(activeModel, $0.id) }) {
            let selected = choices[index]
            var reordered = choices
            reordered.remove(at: index)
            reordered.insert(selected, at: 0)
            return (reordered, selected.id)
        }
        if let trimmed = activeModel?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            return ([(id: trimmed, title: trimmed)] + choices, trimmed)
        }
        return (choices, nil)
    }

    private func statusBadge(status: AgentStatus, title: String) -> some View {
        let ink = Color(uiColor: status.inkUIColor)
        return Text(verbatim: title)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(ink)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule().fill(ink.opacity(0.14)))
    }

    private static func subtitleParts(for item: TerminalAgentSwitcherItem) -> [String] {
        var parts: [String] = []
        if let ws = item.workspaceLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !ws.isEmpty {
            parts.append(ws)
        }
        if let repo = item.repoName?.trimmingCharacters(in: .whitespacesAndNewlines), !repo.isEmpty,
           !parts.contains(where: { $0.caseInsensitiveCompare(repo) == .orderedSame }) {
            parts.append(repo)
        }
        if let qualifier = item.qualifier?.trimmingCharacters(in: .whitespacesAndNewlines), !qualifier.isEmpty {
            parts.append(qualifier)
        }
        return parts
    }
}

/// Quiet single-line metadata strip rendered beneath `AgentBottomControlBar`
/// while the keyboard is closed, occupying the upper band of the bottom safe
/// area without shrinking the conversation viewport. Each segment is silently
/// tappable (no pill borders or button chrome) with generous vertical hit slop.
struct AgentBottomClosedFooter: View {
    static let height: CGFloat = 22
    static let barHeightWithFooter: CGFloat = 40
    static let fullUsageWidthThreshold: CGFloat = 360
    private static let touchSlop: CGFloat = 10

    static func distanceToWindowBottom(
        windowHeight: CGFloat,
        outerMaxY: CGFloat,
        fallbackBottomSafeArea: CGFloat
    ) -> CGFloat {
        guard windowHeight > 0, outerMaxY > 0 else { return fallbackBottomSafeArea }
        return max(0, windowHeight - outerMaxY)
    }

    static func safeAreaOverlap(bottomSafeArea: CGFloat, footerHeight: CGFloat = height) -> CGFloat {
        // Only tuck into a bare home-indicator safe area (<= 44 pt). Larger
        // bottom insets mean a floating bottom TabView bar sits underneath,
        // where tucking downward would slide the footer behind the tab bar.
        let clearance: CGFloat = bottomSafeArea >= 30 ? 16 : 12
        guard bottomSafeArea > clearance, bottomSafeArea <= 44 else { return 0 }
        return min(footerHeight, bottomSafeArea - clearance)
    }

    static func horizontalInset(bottomSafeArea: CGFloat) -> CGFloat {
        (bottomSafeArea >= 20 && bottomSafeArea <= 44) ? 22 : 12
    }

    static func usageText(for summary: AgentHeaderUsageSummary, width: CGFloat) -> String? {
        guard let badge = summary.badgeText, !badge.isEmpty else { return nil }
        if width == 0 || width >= fullUsageWidthThreshold {
            return badge
        }
        return badge.split(separator: "·", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? badge
    }

    let model: AgentBottomControlBarModel
    var changes: AgentDetailChanges? = nil
    var hostTelemetry: HostTelemetryPresentation? = nil
    var hostTelemetryProvider: (@MainActor () -> HostTelemetryPresentation?)? = nil
    var chromeColorScheme: ColorScheme = .dark
    var bottomSafeArea: CGFloat = 0

    @Environment(\.showAgentStatusExplanation) private var showStatusExplanation
    @State private var footerWidth: CGFloat = 0

    private var details: [AgentDetailHeaderDetails.Line] {
        AgentDetailHeaderDetails.lines(title: model.title, settings: model.sessionSettings)
    }

    private var controls: AgentSessionControls? {
        model.sessionControls.flatMap { $0.modelChoices.isEmpty ? nil : $0 }
    }

    private var showsPermissionMode: Bool {
        guard let session = model.sessionSettings else { return false }
        return session.notablePermissionMode != nil || model.sessionControls?.setPermissionMode != nil
    }

    var body: some View {
        let store = changes?.store
        let showsGit = store.map {
            TideGitItem(phase: $0.phase, timedOutKeepingContent: $0.timedOutKeepingContent) != nil
        } ?? false
        let showsTotals = store.map {
            ChangesBadge(phase: $0.phase, timedOutKeepingContent: $0.timedOutKeepingContent) != nil
        } ?? false
        let showsChangesGroup = showsGit || showsTotals
        let openChanges = showsChangesGroup ? changes?.open : nil
        let showsStatus = model.status.displayTitle != nil || showStatusExplanation != nil
        let location = AgentStatusLocation.resolve(title: model.title, changes: store)
        let usageText = model.usageSummary.flatMap { Self.usageText(for: $0, width: footerWidth) }

        HStack(spacing: 0) {
            if showsStatus {
                statusItem
                    .layoutPriority(2)
            }
            if let location {
                if showsStatus { footerDivider }
                AgentStatusLocationView(
                    location: location,
                    font: .system(size: 11.5, weight: .medium),
                    iconSize: 10,
                    alignment: .center,
                    touchSlop: Self.touchSlop,
                    onOpenFiles: model.onOpenFiles,
                    accessibilityIdentifier: "agent.footer.location")
                    .layoutPriority(0.5)
            }
            if showsPermissionMode, let session = model.sessionSettings {
                if showsStatus || location != nil { footerDivider }
                AgentPermissionModeLabel(settings: session, controls: model.sessionControls)
                    .layoutPriority(1)
            }
            if showsChangesGroup, let store {
                if showsStatus || location != nil || showsPermissionMode { footerDivider }
                changesItem(store: store, open: openChanges)
                    .layoutPriority(-1)
            }
            Spacer(minLength: 8)
            if let contextText = model.sessionContextText, !contextText.isEmpty {
                sessionContextItem(contextText)
                    .layoutPriority(1)
            }
            if let summary = model.usageSummary, let usageText {
                if model.sessionContextText != nil { footerDivider }
                usageItem(summary: summary, text: usageText)
                    .layoutPriority(1)
            }
            ClosedFooterTelemetrySlot(
                fallback: hostTelemetry,
                provider: hostTelemetryProvider,
                showsLeadingDivider: usageText != nil || model.sessionContextText != nil,
                chromeColorScheme: chromeColorScheme,
                title: model.title,
                onRefreshUsage: model.onRefreshUsage)
        }
        .padding(.horizontal, Self.horizontalInset(bottomSafeArea: bottomSafeArea))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .environment(\.colorScheme, chromeColorScheme)
        .modifier(AgentDetailChangesVisibility(changes: changes))
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            if abs(width - footerWidth) > 0.5 { footerWidth = width }
        }
    }

    private var footerDivider: some View {
        Rectangle()
            .fill(Color(uiColor: .separator).opacity(0.65))
            .frame(width: 1, height: 9)
            .padding(.horizontal, 6)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private var statusItem: some View {
        if let title = model.status.displayTitle {
            let label = HStack(spacing: 4) {
                Circle()
                    .fill(Color(uiColor: model.status.inkUIColor))
                    .frame(width: 6, height: 6)
                    .overlay {
                        if model.status == .working {
                            Circle()
                                .stroke(Color(uiColor: model.status.inkUIColor).opacity(0.32), lineWidth: 1.5)
                                .frame(width: 9, height: 9)
                        }
                    }
                    .frame(width: model.status == .working ? 9 : 6, height: 9)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color(uiColor: model.status.inkUIColor))
                    .lineLimit(1)
            }
            .fixedSize()
            .padding(.vertical, Self.touchSlop)
            .contentShape(Rectangle())
            .padding(.vertical, -Self.touchSlop)

            if !details.isEmpty || controls != nil || model.surfaceSwitch != nil {
                Menu {
                    if !details.isEmpty {
                        Section(model.title.title) {
                            AgentDetailHeaderDetailItems(lines: details)
                        }
                    }
                    if let controls {
                        AgentHeaderModelMenu(
                            controls: controls,
                            settings: model.sessionSettings,
                            isRecovering: model.connectionStatusTitle != nil)
                    }
                    if let surfaceSwitch = model.surfaceSwitch {
                        Section {
                            AgentDetailSurfaceButton(control: surfaceSwitch)
                        }
                    }
                } label: {
                    label
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .menuOrder(.fixed)
                .accessibilityLabel("Agent status")
                .accessibilityValue(title)
                .accessibilityIdentifier("agent.footer.status")
            } else {
                label
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Agent status")
                    .accessibilityValue(title)
                    .accessibilityIdentifier("agent.footer.status")
            }
        } else if let showStatusExplanation {
            Button(action: showStatusExplanation) {
                HStack(spacing: 3) {
                    Text("Unknown")
                    Image(systemName: "info.circle")
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
                .padding(.vertical, Self.touchSlop)
                .contentShape(Rectangle())
                .padding(.vertical, -Self.touchSlop)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Agent status")
            .accessibilityValue("Unknown")
            .accessibilityHint("Explains why")
            .accessibilityIdentifier("agent.footer.status")
        }
    }

    @ViewBuilder
    private func changesItem(store: ChangesStore, open: (() -> Void)?) -> some View {
        let content = HStack(spacing: 6) {
            TideGitPrompt(store: store, font: .system(size: 11, weight: .medium))
                .lineLimit(1)
            ChangesRowTotals(
                store: store,
                font: .system(size: 11, weight: .semibold).monospacedDigit(),
                identifier: "agent.footer.changes-totals")
                .fixedSize()
        }
        .padding(.vertical, Self.touchSlop)
        .contentShape(Rectangle())
        .padding(.vertical, -Self.touchSlop)

        if let open {
            Button(action: open) {
                content
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens Changes")
            .accessibilityIdentifier("agent.footer.changes")
        } else {
            content
                .accessibilityIdentifier("agent.footer.changes")
        }
    }

    private func sessionContextItem(_ text: String) -> some View {
        let label = HStack(spacing: 3.5) {
            Image(systemName: "rectangle.stack")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(verbatim: text)
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(Color(uiColor: .label).opacity(0.76))
                .lineLimit(1)
        }
        .fixedSize()
        .padding(.vertical, Self.touchSlop)
        .contentShape(Rectangle())
        .padding(.vertical, -Self.touchSlop)

        return Group {
            if let summary = model.usageSummary {
                Menu {
                    Section("Current Session") {
                        Button(action: {}) {
                            Label("Context: \(text)", systemImage: "rectangle.stack")
                        }
                        .disabled(true)
                    }
                    AgentHeaderUsageMenuContent(summary: summary, onRefresh: model.onRefreshUsage)
                } label: {
                    label
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
            } else if !details.isEmpty || controls != nil {
                Menu {
                    Section("Current Session") {
                        Button(action: {}) {
                            Label("Context: \(text)", systemImage: "rectangle.stack")
                        }
                        .disabled(true)
                        AgentDetailHeaderDetailItems(lines: details)
                    }
                    if let controls {
                        AgentHeaderModelMenu(
                            controls: controls,
                            settings: model.sessionSettings,
                            isRecovering: model.connectionStatusTitle != nil)
                    }
                } label: {
                    label
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
            } else {
                label
            }
        }
        .accessibilityLabel("Session context")
        .accessibilityValue(Text(verbatim: text))
        .accessibilityIdentifier("agent.footer.context")
    }

    private func usageItem(summary: AgentHeaderUsageSummary, text: String) -> some View {
        let segments = AgentHeaderUsageSummary.badgeSegments(for: text, summary: summary)
        return Menu {
            AgentHeaderUsageMenuContent(summary: summary, onRefresh: model.onRefreshUsage)
        } label: {
            AgentUsageBadgeSegmentsView(
                segments: segments,
                fallbackText: text,
                fontSize: 11,
                dotSize: 5.5,
                spacing: 4,
                successColor: model.palette.success,
                primaryNeutralColor: Color(uiColor: .label).opacity(0.84),
                secondaryNeutralColor: Color(uiColor: .secondaryLabel),
                separatorColor: Color(uiColor: .secondaryLabel))
            .fixedSize()
            .padding(.vertical, Self.touchSlop)
            .contentShape(Rectangle())
            .padding(.vertical, -Self.touchSlop)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel("Subscription usage")
        .accessibilityValue(Text(verbatim: text))
        .accessibilityIdentifier("agent.footer.usage")
    }
}

/// Isolates Host latency reads so periodic telemetry ticks only redraw the
/// trailing latency text in `AgentBottomClosedFooter`.
private struct ClosedFooterTelemetrySlot: View {
    let fallback: HostTelemetryPresentation?
    let provider: (@MainActor () -> HostTelemetryPresentation?)?
    let showsLeadingDivider: Bool
    let chromeColorScheme: ColorScheme
    let title: AgentDetailHeaderTitle
    let onRefreshUsage: (@MainActor () -> Void)?

    var body: some View {
        if let telemetry = provider?() ?? fallback {
            HStack(spacing: 0) {
                if showsLeadingDivider {
                    Rectangle()
                        .fill(Color(uiColor: .separator).opacity(0.65))
                        .frame(width: 1, height: 9)
                        .padding(.horizontal, 6)
                        .accessibilityHidden(true)
                }
                Menu {
                    Section(title.connection ?? "Host Connection") {
                        Button(action: {}) {
                            Label(telemetry.accessibilityValue, systemImage: "network")
                        }
                        .disabled(true)
                    }
                    if let onRefreshUsage {
                        Section {
                            Button("Refresh Usage", systemImage: "arrow.clockwise", action: onRefreshUsage)
                        }
                    }
                } label: {
                    Text(verbatim: telemetry.title)
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(chromeColorScheme == .dark ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                        .padding(.vertical, -10)
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .accessibilityLabel(telemetry.accessibilityLabel)
                .accessibilityValue(telemetry.accessibilityValue)
                .accessibilityIdentifier("agent.footer.telemetry")
            }
        }
    }
}

/// Each app-drawn keyboard registers for its own visible lifetime in this window.
@MainActor @Observable
final class ConsoleKeyboardNavigation {
    // Detail's keyboard inset pauses capture when its custom dock replaces UIKit.
    // This window-only reader also sees a search or settings text field.
    let native = TerminalKeyboardInset()
    private var docks: Set<UUID> = []

    func setDock(_ id: UUID, visible: Bool) {
        if visible {
            if !docks.contains(id) { docks.insert(id) }
        } else if docks.contains(id) {
            docks.remove(id)
        }
    }

    func movesTabs(enabled: Bool, nativeHeight: CGFloat) -> Bool {
        enabled && (nativeHeight > 0 || !docks.isEmpty)
    }
}

private struct CustomDockNavigation: ViewModifier {
    let visible: Bool
    @Environment(\.consoleKeyboardNavigation) private var navigation
    @State private var token = UUID()

    func body(content: Content) -> some View {
        content.onAppear { navigation?.setDock(token, visible: visible) }
            .onChange(of: visible) { _, shown in navigation?.setDock(token, visible: shown) }
            .onDisappear { navigation?.setDock(token, visible: false) }
    }
}

extension View {
    func customKeyboardForTabNavigation(_ visible: Bool) -> some View {
        modifier(CustomDockNavigation(visible: visible))
    }
}
