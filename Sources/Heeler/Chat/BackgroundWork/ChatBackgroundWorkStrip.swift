import SwiftUI
import UIKit

/// What runs beside the conversation, over the Composer: an Antigravity CLI
/// Swarm's row when the Agent runs one, then Chat's Background Work
/// (ADR 0024), up to three rows, running work first. Two rows or more stand
/// under a line that counts them by state and folds them into itself, which the
/// user's choice keeps; with more tasks than rows the line opens the sheet
/// that lists them all instead. Each is one line while
/// the Composer is open or a Blocked card stands in its place, whatever
/// that choice. Every row opens its sheet; nothing here stops work. Empty
/// when there is nothing to list, so its height drops to zero. A swipe either
/// way takes a row off the strip, as does the row's Dismiss action; the work
/// itself goes on.
struct ChatBackgroundWorkStrip: View {
    let work: ChatBackgroundWork
    let isHostConnected: Bool
    let isCondensed: Bool
    /// Whether finished rows still show once no unfinished Background Work
    /// remains (for example while the foreground turn is still running).
    var showsFinishedWork = true
    /// Whether the user folded the rows into the line that counts them.
    var isFolded = false
    var toggleFold: () -> Void = {}
    /// Opens the sheet at a row's id, or at no row.
    let open: (String?) -> Void
    /// Takes a row off the strip, by its id. Nothing is stopped.
    var dismiss: (String) -> Void = { _ in }
    /// The Agent's Swarm, which leads the strip.
    var swarm: AgySwarmSnapshot? = nil
    var openSwarm: () -> Void = {}

    @Environment(\.locale) private var locale
    @Environment(\.calendar) private var calendar
    @Environment(\.themeColors) private var themeColors

    private var showsWork: Bool {
        !work.rows.isEmpty && (showsFinishedWork || work.hasUnfinished)
    }

    /// Every non-empty strip can be minimized down to its one-line summary bar.
    private var isFoldable: Bool { showsWork }

    var body: some View {
        if swarm != nil || showsWork {
            let shape = RoundedRectangle(cornerRadius: isCondensed ? 14 : 16, style: .continuous)
            VStack(spacing: 0) {
                if let swarm {
                    // Folded work takes the Swarm to its one line with it.
                    ChatSwarmLiveBar(
                        swarm: swarm, isCondensed: isCondensed || (isFoldable && isFolded), open: openSwarm)
                }
                if showsWork {
                    // Only a running row's time moves, so only then does it tick.
                    if presentation(at: .now).ticks {
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            content(presentation(at: context.date))
                        }
                    } else {
                        content(presentation(at: .now))
                    }
                }
            }
            .clipShape(shape)
            // Glass in the theme's background, as the Composer's card under
            // it is: the conversation scrolling beneath shows through both.
            .themeGlass(in: shape, theme: themeColors)
            // The strip grows up from the Composer, so what it holds keeps
            // to its top edge: a row that comes or goes rides under the
            // line over it, not across it.
            .geometryGroup()
            // A row is a finger tall at least, and never squeezed to that.
            .fixedSize(horizontal: false, vertical: true)
            // The Composer card's inset, so the edges line up.
            .padding(.horizontal, 12)
            .padding(.top, 4)
        }
    }

    private func presentation(at now: Date) -> ChatBackgroundWorkPresentation {
        ChatBackgroundWorkPresentation(
            work: work, isHostConnected: isHostConnected, now: now, locale: locale, calendar: calendar)
    }

    /// The counting line in whichever part it plays, then the rows unless
    /// it stands for them. The line keeps its place across the fold, so
    /// folding moves the rows and not the line.
    private func content(_ presentation: ChatBackgroundWorkPresentation) -> some View {
        let isLed = swarm != nil
        let role = ChatBackgroundWorkSummaryRole.resolve(
            isCondensed: isCondensed, isFoldable: isFoldable, isFolded: isFolded, overflow: presentation.overflow)
        let dismissVisible: (() -> Void)? =
            if let sole = presentation.soleRowID {
                { dismiss(sole) }
            } else if !presentation.rows.isEmpty {
                {
                    for row in presentation.rows {
                        dismiss(row.id)
                    }
                }
            } else {
                nil
            }
        return VStack(spacing: 0) {
            if let role, let summary = presentation.summary {
                ChatBackgroundWorkSummaryLine(
                    summary: summary,
                    role: role,
                    isLed: isLed,
                    overflowCount: presentation.overflow,
                    openSheet: presentation.overflow > 0 && !role.opensSheet ? { open(nil) } : nil,
                    action: {
                        if role.opensSheet { open(nil) } else { toggleFold() }
                    },
                    onDismiss: dismissVisible)
            }
            if role?.showsRows ?? true {
                ChatBackgroundWorkRows(
                    presentation: presentation, isLed: isLed || role != nil, open: open, dismiss: dismiss
                )
                .transition(.opacity)
            }
        }
    }
}

/// What the strip's count line does, from the state of the strip.
enum ChatBackgroundWorkSummaryRole: Equatable {
    /// Over the rows, which it minimizes into a single bar.
    case folds
    /// In the rows' place by the user's choice, which it expands back.
    case unfolds
    /// In the rows' place while the Composer is open or a Blocked card stands
    /// in its place.
    case opensSheet
    /// Legacy alias retained for callers that treat overflow as sheet-opening.
    case opensSheetOverRows

    static func resolve(isCondensed: Bool, isFoldable: Bool, isFolded: Bool, overflow: Int) -> Self? {
        if isCondensed { return .opensSheet }
        guard isFoldable else { return nil }
        return isFolded ? .unfolds : .folds
    }

    /// Whether the rows stand under the line.
    var showsRows: Bool {
        switch self {
        case .folds, .opensSheetOverRows: true
        case .unfolds, .opensSheet: false
        }
    }

    var opensSheet: Bool {
        switch self {
        case .opensSheet, .opensSheetOverRows: true
        case .folds, .unfolds: false
        }
    }
}

enum ChatBackgroundWorkStyle {
    /// Where the user's choice to fold the strip's rows is kept, for every
    /// Agent's Chat.
    static let foldedDefaultsKey = "chat.background-work-folded"
    static let hint = String(localized: "Shows all background work.")
    /// How far a swipe has to go, in points, to take a row off the strip.
    static let swipeThreshold: CGFloat = 56
    /// Predicted flick distance that also commits a quick swipe.
    static let swipeFlickThreshold: CGFloat = 120
    /// How far a strip row stands in from the strip's edge.
    static let rowInset: CGFloat = 14
    /// Between a row's glyph and its text.
    static let glyphSpacing: CGFloat = 10
    /// A strip row's glyph column, before Dynamic Type scales it.
    static let glyphColumn: CGFloat = 16
}

/// Catppuccin Mocha/Latte tokens for Background Work, built on
/// `AgentStatusPalette` so working/done/failed mean the same thing here as
/// in the Console's Agent switcher.
enum ChatBackgroundWorkPalette {
    private static let blueInkUI = UIColor { traits in
        let rgb: UInt32 = traits.userInterfaceStyle == .dark ? 0x89B4FA : 0x1450C8
        return UIColor(
            red: CGFloat((rgb >> 16) & 0xFF) / 255,
            green: CGFloat((rgb >> 8) & 0xFF) / 255,
            blue: CGFloat(rgb & 0xFF) / 255,
            alpha: 1)
    }

    static let workflowTint = Color(uiColor: blueInkUI)

    static func statusInk(_ status: ChatBackgroundWorkPresentation.Status) -> Color {
        switch status {
        case .running: Color(uiColor: AgentStatusPalette.yellowInk)
        case .completed: Color(uiColor: AgentStatusPalette.greenInk)
        case .failed: Color(uiColor: AgentStatusPalette.redInk)
        case .stopped, .unconfirmed, .quiet: Color(uiColor: AgentStatusPalette.mutedInk)
        }
    }
}

/// A row of the strip over the Composer: a finger tall, and under a
/// hairline that starts where its text does unless it leads the strip.
struct ChatStripRow: ViewModifier {
    let glyphColumn: CGFloat
    let isDivided: Bool
    var minHeight: CGFloat = 44

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, ChatBackgroundWorkStyle.rowInset)
            .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .leading)
            .contentShape(.rect)
            .chatRowDivider(
                isDivided,
                inset: ChatBackgroundWorkStyle.rowInset + glyphColumn + ChatBackgroundWorkStyle.glyphSpacing)
    }
}

/// What ends a strip row that opens a sheet.
struct ChatStripChevron: View {
    var body: some View {
        Image(systemName: "chevron.right")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(Color(uiColor: .tertiaryLabel))
            .accessibilityHidden(true)
    }
}

private struct ChatBackgroundWorkRows: View {
    let presentation: ChatBackgroundWorkPresentation
    /// Whether the Swarm's row stands over these.
    let isLed: Bool
    let open: (String?) -> Void
    let dismiss: (String) -> Void

    @ScaledMetric(relativeTo: .subheadline) private var glyphColumn = ChatBackgroundWorkStyle.glyphColumn

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(presentation.stripRows.enumerated()), id: \.element.id) { index, row in
                MainActorContent {
                    ChatSwipeableStripRow(
                        onTap: { open(row.id) },
                        onDismiss: { dismiss(row.id) }
                    ) {
                        ChatBackgroundWorkRowLabel(row: row, glyphColumn: glyphColumn)
                            .modifier(ChatStripRow(glyphColumn: glyphColumn, isDivided: isLed || index > 0))
                    }
                    .hoverEffect(.highlight)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(row.accessibilityLabel)
                    .accessibilityHint(ChatBackgroundWorkStyle.hint)
                    .accessibilityAddTraits(row.status == .running ? [.isButton, .updatesFrequently] : .isButton)
                    .accessibilityAction(.default) { open(row.id) }
                    .accessibilityIdentifier("chat.background-work.\(row.id)")
                }
                .transition(.opacity)
            }
        }
        .animation(.snappy, value: presentation.stripRows.map(\.id))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Background work")
        .accessibilityIdentifier("chat.background-work")
    }
}

/// A strip row that supports both tap and reliable horizontal swipe-to-dismiss
/// without fighting a `Button` tap recognizer or firing a tap on release.
private struct ChatSwipeableStripRow<Content: View>: View {
    let onTap: () -> Void
    let onDismiss: (() -> Void)?
    @ViewBuilder let content: () -> Content

    @State private var offset: CGFloat = 0
    @State private var isHorizontalDrag = false

    var body: some View {
        ZStack {
            if onDismiss != nil, abs(offset) > 8 {
                HStack {
                    if offset > 0 {
                        dismissCue
                            .padding(.leading, ChatBackgroundWorkStyle.rowInset)
                        Spacer()
                    } else {
                        Spacer()
                        dismissCue
                            .padding(.trailing, ChatBackgroundWorkStyle.rowInset)
                    }
                }
                .opacity(min(1, abs(offset) / ChatBackgroundWorkStyle.swipeThreshold))
            }
            content()
                .offset(x: offset)
                .opacity(1 - min(abs(offset) / 240, 0.5))
                .contentShape(.rect)
                .onTapGesture {
                    guard !isHorizontalDrag, abs(offset) < 2 else { return }
                    onTap()
                }
        }
        .highPriorityGesture(
            DragGesture(minimumDistance: 10)
                .onChanged { value in
                    guard onDismiss != nil else { return }
                    let dx = value.translation.width
                    let dy = value.translation.height
                    if !isHorizontalDrag {
                        guard abs(dx) > abs(dy) * 1.15 else { return }
                        isHorizontalDrag = true
                    }
                    offset = dx
                }
                .onEnded { value in
                    guard onDismiss != nil else { return }
                    let wasHorizontal = isHorizontalDrag
                    isHorizontalDrag = false
                    let travelled = value.translation.width
                    let predicted = value.predictedEndTranslation.width
                    let shouldDismiss = wasHorizontal && (
                        abs(travelled) >= ChatBackgroundWorkStyle.swipeThreshold
                            || abs(predicted) >= ChatBackgroundWorkStyle.swipeFlickThreshold
                    )
                    guard shouldDismiss else {
                        withAnimation(.snappy) { offset = 0 }
                        return
                    }
                    withAnimation(.snappy) {
                        offset = (travelled == 0 ? predicted : travelled) > 0 ? 320 : -320
                        onDismiss?()
                    }
                },
            including: onDismiss == nil ? .subviews : .all
        )
        .accessibilityAction(named: Text("Dismiss")) {
            onDismiss?()
        }
    }

    private var dismissCue: some View {
        Image(systemName: "xmark.circle.fill")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Color(uiColor: .secondaryLabel))
            .accessibilityHidden(true)
    }
}

/// One row of the strip: its state as a glyph, what it is, its kind when
/// room allows, and its time, which moves in place.
private struct ChatBackgroundWorkRowLabel: View {
    let row: ChatBackgroundWorkPresentation.Row
    let glyphColumn: CGFloat

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .caption) private var barWidth: CGFloat = 30

    var body: some View {
        HStack(alignment: .center, spacing: ChatBackgroundWorkStyle.glyphSpacing) {
            ChatBackgroundWorkGlyph(status: row.status, size: .regular)
                .frame(width: glyphColumn)
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 3) {
                    title
                    HStack(spacing: 8) {
                        kind
                        meta
                    }
                }
                .padding(.vertical, 8)
                Spacer(minLength: 0)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: ChatBackgroundWorkStyle.glyphSpacing) {
                        title
                        Spacer(minLength: 0)
                        kind
                    }
                    title
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                meta
            }
        }
    }

    private var title: some View {
        Text(verbatim: row.stripHeadline)
            .font(.subheadline)
            .foregroundStyle(row.status == .completed || row.status == .stopped ? .secondary : .primary)
            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
    }

    private var kind: some View {
        Text(verbatim: row.stripKind)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }

    /// Never wraps and keeps its digits' width, so a tick can't move the
    /// row or the conversation above it.
    private var meta: some View {
        HStack(spacing: 6) {
            if let fraction = row.fraction {
                if row.status == .running {
                    ProgressView(
                        value: Double(min(fraction.done, fraction.total)),
                        total: Double(max(fraction.total, 1)))
                        .progressViewStyle(.linear)
                        .tint(ChatBackgroundWorkPalette.workflowTint)
                        .frame(width: barWidth)
                }
                Text(verbatim: "\(fraction.done)/\(fraction.total)")
                    .foregroundStyle(.secondary)
            }
            if let time = row.time {
                Text(verbatim: time)
                    .foregroundStyle(
                        row.status == .running ? ChatBackgroundWorkPalette.statusInk(.running) : .secondary)
            } else if let note = row.shortNote {
                Text(verbatim: note)
                    .font(.caption)
                    .foregroundStyle(ChatBackgroundWorkPalette.statusInk(row.status))
            }
        }
        .font(.system(.caption, design: .monospaced))
        .lineLimit(1)
        .fixedSize()
    }
}

/// The line that counts the rows by state. Over them it is their heading
/// and folds them; in their place it shows their state as one glyph, and
/// either brings them back or, with no room for them, opens the sheet.
private struct ChatBackgroundWorkSummaryLine: View {
    typealias Role = ChatBackgroundWorkSummaryRole

    let summary: ChatBackgroundWorkPresentation.Summary
    let role: Role
    /// Whether the Swarm's line stands over this one.
    let isLed: Bool
    var overflowCount: Int = 0
    var openSheet: (() -> Void)? = nil
    let action: () -> Void
    var onDismiss: (() -> Void)? = nil

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .subheadline) private var glyphColumn = ChatBackgroundWorkStyle.glyphColumn

    var body: some View {
        ChatSwipeableStripRow(onTap: action, onDismiss: onDismiss) {
            HStack(spacing: 0) {
                // The rows under a heading each show their own. It shrinks
                // into the line's edge as the counts take its place, so
                // the two never cross.
                if !role.showsRows {
                    ChatBackgroundWorkGlyph(status: summary.status, size: .regular)
                        .frame(width: glyphColumn)
                        .padding(.trailing, ChatBackgroundWorkStyle.glyphSpacing)
                        .transition(.scale(scale: 0.01, anchor: .leading).combined(with: .opacity))
                }
                Text(counts)
                    .font(.footnote.monospacedDigit())
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                    .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? 8 : 0)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let openSheet, overflowCount > 0 {
                    Button(action: openSheet) {
                        HStack(spacing: 3) {
                            Text("+\(overflowCount)")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Show all background work")
                    .padding(.leading, 8)
                }
                // Down when expanded (minimize), up when minimized (expand),
                // right when tapping opens the sheet.
                ChatStripChevron()
                    .rotationEffect(.degrees(role == .folds ? 90 : role == .unfolds ? -90 : 0))
                    .padding(.leading, ChatBackgroundWorkStyle.glyphSpacing)
            }
            .modifier(ChatStripRow(glyphColumn: glyphColumn, isDivided: isLed, minHeight: role.showsRows ? 34 : 38))
        }
        .hoverEffect(.highlight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Background work")
        .accessibilityValue(spokenValue)
        .accessibilityHint(role.opensSheet ? ChatBackgroundWorkStyle.hint : "")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, action)
        .accessibilityIdentifier(role.opensSheet ? "chat.background-work.summary" : "chat.background-work.fold")
    }

    /// Each count in its state's ink: a failure red wherever the line
    /// stands, what runs read first while the line stands alone.
    private var counts: AttributedString {
        var line = AttributedString()
        for count in summary.counts {
            if !line.characters.isEmpty {
                var separator = AttributedString(" · ")
                separator.swiftUI.foregroundColor = .secondary
                line += separator
            }
            var part = AttributedString(count.text)
            part.swiftUI.foregroundColor =
                switch count.status {
                case .failed: ChatBackgroundWorkPalette.statusInk(.failed)
                case .running where !role.showsRows: .primary
                default: .secondary
                }
            line += part
        }
        return line
    }

    private var spokenValue: String {
        switch role {
        case .folds: [summary.accessibilityValue, String(localized: "Expanded")].joinedAsPhrases()
        case .unfolds: [summary.accessibilityValue, String(localized: "Collapsed")].joinedAsPhrases()
        case .opensSheet, .opensSheetOverRows: summary.accessibilityValue
        }
    }
}

/// Calm static status arc for running background work. Avoids continuous
/// Core Animation rotation inside live glass chrome that would otherwise lock
/// ProMotion at 120 Hz. `Equatable` so 1-second strip timer ticks never rebuild
/// the glyph.
struct ChatBackgroundWorkSpinningArc: View, Equatable {
    var size: CGFloat = 13
    var lineWidth: CGFloat = 2

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.size == rhs.size && lhs.lineWidth == rhs.lineWidth
    }

    var body: some View {
        ZStack {
            Circle()
                .stroke(lineWidth: lineWidth)
                .opacity(0.24)
            Circle()
                .trim(from: 0, to: 0.28)
                .stroke(style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-45))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// A piece of work's state as one glyph, in `AgentStatusPalette`: an arc
/// that turns while it runs, then a tick, a cross, a stop, or a clock for
/// work no read vouches for.
struct ChatBackgroundWorkGlyph: View {
    enum Size {
        /// A Workflow's agent.
        case small
        /// A strip row.
        case regular
        /// A sheet row.
        case large

        var font: Font {
            switch self {
            case .small: .caption
            case .regular: .subheadline
            case .large: .callout
            }
        }

        var arc: CGFloat {
            switch self {
            case .small: 13
            case .regular: 15
            case .large: 17
            }
        }
    }

    let status: ChatBackgroundWorkPresentation.Status
    var size: Size = .small

    var body: some View {
        Group {
            switch status {
            case .running:
                ChatBackgroundWorkSpinningArc(size: size.arc, lineWidth: 2)
                    .equatable()
                    // Sits on the line as a symbol does, not on its foot.
                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] - size.arc * 0.16 }
            case .unconfirmed, .quiet:
                Image(systemName: "clock")
            case .completed:
                Image(systemName: "checkmark")
                    .fontWeight(.bold)
            case .failed:
                Image(systemName: "xmark")
                    .fontWeight(.bold)
            case .stopped:
                Image(systemName: "stop.circle")
            }
        }
        .font(size.font)
        .foregroundStyle(ChatBackgroundWorkPalette.statusInk(status))
        .accessibilityHidden(true)
    }
}
