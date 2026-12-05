import SwiftUI
import UIKit

/// The shared Agent Row Layout leads each card, after the Agent's program
/// mark inside a ring that shows its status; Heeler Pin follows Row 1, and
/// each row's right side ends its line (`AgentCardLines`): by default the
/// Host name ends Row 1 and the Checkout's Changes totals end Row 2. On a
/// Workspace card Row 1 reads one way whether the Agent
/// shares its checkout's or stands under the title alone: a size under a
/// list row's, in the regular weight beside the card's semibold titles.
/// Fields retain their emphasis using accessible semantic colors; plugin
/// colors and weights do not replace app typography.
struct AgentCardView: View {
    let agent: ConsoleAgent
    var layout: AgentRowLayout = .consoleDefault
    var isPinned: Bool = false
    /// The Agents list's read of this Agent's Checkout; nil where the card
    /// is only a preview.
    var changes: ChangesStore? = nil
    /// Totals shown in place of a read, for the Agent List Fields preview.
    var sampleChanges: ChangesBadge? = nil
    /// The program name after Row 1 when another row reads the same; see
    /// `AgentTitleQualifier`.
    var qualifier: String? = nil
    /// Set for a saved Chat entry point, which lists in an unproven Host's
    /// place: its Host's readiness, since the entry has no status of its own.
    var saved: HostReadiness? = nil
    /// Fields the surrounding card already shows.
    var hiddenTokens: Set<AgentRowToken> = []
    /// Where the card stands for its checkout or Workspace: Row 1 gives way
    /// to that title, and every row of the layout follows it.
    var heading: AgentCardHeading? = nil
    /// False where a header above the card names the Host.
    var showsHost = true
    /// Where the Agent's mark goes.
    var lead = AgentCardLead.row
    /// Precomputed presentation from the list row's memoization key so the row
    /// avoids running `AgentRowRenderer` twice per pass.
    var precomputedPresentation: AgentCardPresentation? = nil
    var messageMember: AgentListMessageMember?
    /// Whether the Agent ended a turn since the user last opened it: a dot
    /// at the row's leading edge.
    var isUnread = false

    var cardColumn = CardIconWidth()

    /// A list row's avatar and the gap after it.
    private static let rowAvatarDiameter: CGFloat = 34
    private static let rowLeadSpacing: CGFloat = 12
    private static let compactAvatarDiameter: CGFloat = 30
    private static let compactLeadSpacing: CGFloat = 10
    /// Row 1 on a Workspace card.
    fileprivate static let cardTitleFont = Font.subheadline

    private var totalsSource: ChangesRowTotals.Source? {
        if let changes { .store(changes) } else { sampleChanges.map { .sample($0) } }
    }

    private var presentation: AgentCardPresentation {
        precomputedPresentation
            ?? AgentCardPresentation(agent: agent, layout: layout, hiding: hiddenTokens, leadsWithMark: true)
    }

    private var mark: AgentKindMark { AgentKindMark(kind: agent.agent.kind) }

    /// A saved entry has no status of its own, and a status without a title
    /// has no capsule.
    private var showsStatusBadge: Bool { saved == nil && agent.agent.status.displayTitle != nil }

    private static let standardDefaultRowPatterns: [[AgentRow]] = [
        AgentRowLayout.consoleDefault.rows,
        [[.init(.workspace)], [.init(.terminalTitleStripped)]],
        [[.init(.workspace)], [.init(.terminalTitleStripped)], [.init(.agent)]],
    ]

    private var isStandardDefaultLayout: Bool {
        if layout == .consoleDefault { return true }
        let trimmedRows = Self.trimmingEmptyTrailingRows(layout.rows)
        return Self.standardDefaultRowPatterns.contains(trimmedRows)
            && Self.trimmingEmptyTrailingRows(layout.effectiveTrailing)
                == Self.trimmingEmptyTrailingRows(AgentRowLayout.defaultTrailing)
            && layout.rowGap == 0
            && layout.rowsByAgent.isEmpty
    }

    private var isCompactDefaultLayout: Bool {
        guard isStandardDefaultLayout else { return false }
        return lead == .row || heading == nil
    }

    private static func trimmingEmptyTrailingRows(_ rows: [AgentRow]) -> [AgentRow] {
        Array(rows.reversed().drop(while: \.isEmpty).reversed())
    }

    private var showsCompactStatusBadge: Bool {
        guard saved == nil else { return false }
        switch agent.agent.status {
        case .blocked, .error, .working, .done: return true
        default: return false
        }
    }

    var body: some View {
        let _ = PerfTrace.count("AgentCardView.body")
        let presentation = presentation
        let lines = resolvedLines(for: presentation)
        // The ring says the status unless the row's capsule does.
        let speaksStatus = isCompactDefaultLayout ? !showsCompactStatusBadge : !lines.places(.statusBadge)
        Group {
            if let heading, lead == .card {
                // A card of its own: its checkout's symbol on the heading's
                // line, and the mark beside the Agent's own lines below it.
                VStack(alignment: .leading, spacing: 6) {
                    // Centered on the heading's line, not on its baseline:
                    // the line's baseline can come from the pin beside the
                    // title, which lifts the symbol above the title.
                    HStack(alignment: .center, spacing: cardColumn.spacing) {
                        ConsoleWorkspaceCardIcon(systemName: heading.systemImage)
                        VStack(alignment: .leading, spacing: 3) {
                            titleLine(presentation, trailing: lines.title)
                            if let counts = heading.statusCounts {
                                Text(verbatim: counts).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    HStack(alignment: .center, spacing: cardColumn.spacing) {
                        markView(side: cardColumn.value, speaksStatus: speaksStatus)
                        if isStandardDefaultLayout {
                            VStack(alignment: .leading, spacing: 2) {
                                compactTitleLine(presentation)
                                compactMetadataLine
                                if let messageMember, messageMember.message != nil {
                                    lastMessage
                                }
                            }
                        } else {
                            VStack(alignment: .leading, spacing: 6) {
                                let first = lines.details.firstIndex { !$0.leading.isEmpty }
                                detailLineViews(lines.details, titleLine: first)
                                if first == nil { lastMessage }
                            }
                        }
                    }
                }
            } else if isCompactDefaultLayout {
                HStack(alignment: .center, spacing: Self.compactLeadSpacing) {
                    markView(side: Self.compactAvatarDiameter, speaksStatus: speaksStatus)
                    VStack(alignment: .leading, spacing: 2) {
                        compactTitleLine(presentation)
                        compactMetadataLine
                        if let messageMember, messageMember.message != nil {
                            lastMessage
                        }
                    }
                }
            } else {
                HStack(alignment: .center, spacing: lead == .card ? cardColumn.spacing : Self.rowLeadSpacing) {
                    markView(side: leadSide, speaksStatus: speaksStatus)
                    VStack(alignment: .leading, spacing: 6) {
                        titleLine(presentation, trailing: lines.title)
                        // One secondary line: the last message when there is one, else the
                        // detail. A layout that asks for several detail rows gets them all.
                        if messageMember?.message != nil, !lines.hasSeveralDetailRows {
                            lastMessage
                        } else {
                            detailLineViews(lines.details)
                        }
                    }
                }
            }
        }
        .padding(.vertical, isCompactDefaultLayout ? 2 : 4)
        .overlay(alignment: .leading) { unreadDot }
        // Terminal blank rows become bounded extra card spacing on a phone.
        .padding(.bottom, CGFloat(min(layout.rowGap, 3)) * 8)
    }

    /// In the list's leading margin, so the avatar and text keep their places.
    @ViewBuilder private var unreadDot: some View {
        if isUnread {
            Circle()
                .fill(Color.accentColor)
                .frame(width: Self.unreadDotDiameter, height: Self.unreadDotDiameter)
                .offset(x: -(Self.unreadDotDiameter + 4))
                .accessibilityHidden(true)
        }
    }

    private static let unreadDotDiameter: CGFloat = 8

    @ViewBuilder private var lastMessage: some View {
        if let messageMember { AgentListMessageRow(member: messageMember) }
    }

    private var leadSide: CGFloat {
        switch lead {
        case .row: Self.rowAvatarDiameter
        case .card: cardColumn.value
        }
    }

    /// The avatar, which VoiceOver reads first as the program and, where
    /// `speaksStatus`, the status.
    private func markView(side: CGFloat, speaksStatus: Bool) -> some View {
        let mark = mark
        let status = saved == nil ? agent.agent.status : .unknown
        let spoken = speaksStatus ? status.displayTitle : nil
        return AgentStatusAvatar(mark: mark, status: status, diameter: side)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: [mark.label, spoken, isUnread ? String(localized: "Unread") : nil]
                .compactMap { $0 }.joined(separator: ", ")))
    }

    /// Line 1 of the compact default row: title, pin, and right-aligned timestamp.
    private func compactTitleLine(_ presentation: AgentCardPresentation) -> some View {
        let titleTokens: [RenderedToken]
        if let firstRow = layout.rows.first,
           firstRow.map(\.token) == [.workspace],
           presentation.rows.count > 1,
           !presentation.rows[1].isEmpty
        {
            titleTokens = presentation.rows[1]
        } else {
            titleTokens = presentation.rows.first ?? []
        }
        return HStack(alignment: .center, spacing: 4) {
            AgentCardTitle(
                tokens: titleTokens, qualifier: qualifier, isSaved: saved != nil,
                isCompactDefault: true)
            if isPinned {
                Image(systemName: "pin.fill")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .layoutPriority(1)
                    .accessibilityLabel("Pinned")
            }
            Spacer(minLength: 6)
            if let messageMember { AgentListMemberTime(member: messageMember) }
            if saved != nil {
                SavedChatBadge()
                    .fixedSize()
            }
        }
    }

    /// Line 2 of the compact default row: `<workspace> · <repo>/<folder> · <host>` + `<lines> <status>`.
    /// Line counts (`+N -M`) always yield first before workspace, repo, folder, host, or status badge
    /// truncate on narrow widths (such as the split sidebar).
    @ViewBuilder
    private var compactMetadataLine: some View {
        let segments = AgentCardMetadataSegments.resolve(
            for: agent, showsHost: showsHostText, hiding: hiddenTokens)
        let hasLines = showsTotals
        let hasTrailing = hasLines || showsCompactStatusBadge
        if segments.hasLeftContent || hasTrailing {
            Group {
                if hasLines && segments.hasLeftContent {
                    ViewThatFits(in: .horizontal) {
                        compactMetadataVariant(
                            segments: segments,
                            showsFolder: segments.folder != nil,
                            showsLines: true,
                            truncatesLeft: false)
                        compactMetadataVariant(
                            segments: segments,
                            showsFolder: segments.folder != nil,
                            showsLines: false,
                            truncatesLeft: false)
                        if segments.folder != nil {
                            compactMetadataVariant(
                                segments: segments,
                                showsFolder: false,
                                showsLines: false,
                                truncatesLeft: false)
                        }
                        compactMetadataVariant(
                            segments: segments,
                            showsFolder: segments.folder != nil,
                            showsLines: false,
                            truncatesLeft: true)
                    }
                } else {
                    compactMetadataVariant(
                        segments: segments,
                        showsFolder: segments.folder != nil,
                        showsLines: hasLines,
                        truncatesLeft: true)
                }
            }
            .lineLimit(1)
        }
    }

    private func compactMetadataVariant(
        segments: AgentCardMetadataSegments,
        showsFolder: Bool,
        showsLines: Bool,
        truncatesLeft: Bool
    ) -> some View {
        let visibleFolder = showsFolder ? segments.folder : nil
        let hasRepoBlock = segments.repo != nil || visibleFolder != nil
        let hasTrailing = (showsLines && showsTotals) || showsCompactStatusBadge
        return HStack(alignment: .center, spacing: 6) {
            if segments.hasLeftContent {
                compactMetadataLeftCluster(
                    segments: segments, visibleFolder: visibleFolder, hasRepoBlock: hasRepoBlock, truncatesLeft: truncatesLeft)
            }
            Spacer(minLength: 4)
            if hasTrailing {
                HStack(alignment: .center, spacing: 5) {
                    if showsLines, let totalsSource {
                        ChangesRowTotals(source: totalsSource, font: .caption2)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    if showsCompactStatusBadge {
                        AgentStatusBadge(status: agent.agent.status, isCompact: true)
                            .fixedSize()
                    }
                }
                .layoutPriority(1)
            }
        }
    }

    @ViewBuilder
    private func compactMetadataLeftCluster(
        segments: AgentCardMetadataSegments,
        visibleFolder: String?,
        hasRepoBlock: Bool,
        truncatesLeft: Bool
    ) -> some View {
        let hasFolderPrefixSlash = segments.repo != nil || (segments.workspace != nil && agent.repositoryCheckout != nil)
        let cluster = HStack(alignment: .center, spacing: 0) {
            if let workspace = segments.workspace {
                Text(verbatim: workspace)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(
                        Color.primary.opacity(0.11),
                        in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .padding(.trailing, hasRepoBlock || segments.host != nil ? 5 : 0)
                    .layoutPriority(0.8)
            }
            if let repo = segments.repo {
                Text(verbatim: repo)
                    .font(.system(.caption2, design: .monospaced).weight(.medium))
                    .foregroundStyle(.primary.opacity(0.84))
                    .lineLimit(1)
                    .layoutPriority(0.9)
            }
            if let visibleFolder {
                Text(verbatim: hasFolderPrefixSlash ? "/\(visibleFolder)" : visibleFolder)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(hasFolderPrefixSlash ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
                    .layoutPriority(0.3)
            }
            if segments.host != nil, hasRepoBlock {
                Text(verbatim: RenderedToken.separator.text)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            if segments.host != nil {
                compactHostText
                    .layoutPriority(0.5)
            }
        }
        .lineLimit(1)
        if truncatesLeft {
            cluster
        } else {
            cluster.fixedSize(horizontal: true, vertical: false)
        }
    }

    @ViewBuilder
    private var compactHostText: some View {
        if saved != nil {
            hostText(font: .caption2)
        } else {
            Text(verbatim: agent.hostName)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
    }

    /// Row 1, or the heading in its place, with the pin, its right side,
    /// and a saved entry's badge after it.
    private func titleLine(
        _ presentation: AgentCardPresentation, trailing: [AgentCardTrailing]
    ) -> some View {
        // Centered, not baseline-aligned: the status capsule is smaller
        // type with padding, so baseline alignment drops it below Row 1.
        HStack(alignment: .center) {
            if let heading {
                ConsoleCheckoutTitleText(title: heading.title, font: heading.font, isQuiet: !heading.isProminent)
            } else {
                AgentCardTitle(
                    tokens: presentation.rows.first ?? [], qualifier: qualifier, isSaved: saved != nil,
                    isOnCard: lead == .card)
            }
            if isPinned {
                Image(systemName: "pin.fill")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .layoutPriority(1)
                    .accessibilityLabel("Pinned")
            }
            Spacer(minLength: 8)
            if let messageMember { AgentListMemberTime(member: messageMember) }
            if !trailing.isEmpty { trailingView(trailing) }
            if saved != nil {
                // Whole at any text size; the title truncates instead.
                SavedChatBadge()
                    .fixedSize()
            }
        }
    }

    /// Whether the totals have anything to show; a line that would hold
    /// only them appears only then.
    private var showsTotals: Bool {
        totalsSource.map { ChangesRowTotals(source: $0).hasTotals } ?? false
    }

    private func resolvedLines(for presentation: AgentCardPresentation) -> AgentCardLines {
        let headingTakesTitle = heading != nil
        let showsHost = showsHostText
        let showsBadge = showsStatusBadge
        let requiresHost = saved != nil
        guard totalsSource != nil else {
            return AgentCardLines(
                presentation: presentation, headingTakesTitle: headingTakesTitle,
                showsHost: showsHost, showsTotals: false, showsStatusBadge: showsBadge,
                requiresHost: requiresHost)
        }
        let withoutTotals = AgentCardLines(
            presentation: presentation, headingTakesTitle: headingTakesTitle,
            showsHost: showsHost, showsTotals: false, showsStatusBadge: showsBadge,
            requiresHost: requiresHost)
        let withTotals = AgentCardLines(
            presentation: presentation, headingTakesTitle: headingTakesTitle,
            showsHost: showsHost, showsTotals: true, showsStatusBadge: showsBadge,
            requiresHost: requiresHost)
        if Self.canDeferTotalsObservation(withoutTotals: withoutTotals, withTotals: withTotals) {
            return withTotals
        }
        return showsTotals ? withTotals : withoutTotals
    }

    /// True when `.changes` sits at the end of a non-empty detail line with no
    /// preceding trailing sibling, so `ChangesRowTotals` alone can observe
    /// `ChangesStore.phase` without invalidating `AgentCardView.body` or
    /// changing the card's line count.
    private static func canDeferTotalsObservation(
        withoutTotals: AgentCardLines, withTotals: AgentCardLines
    ) -> Bool {
        let titleDefers =
            withoutTotals.title == withTotals.title
            || (withoutTotals.title.isEmpty && withTotals.title == [.changes])
        guard titleDefers,
            withoutTotals.details.count == withTotals.details.count
        else { return false }
        for (without, with) in zip(withoutTotals.details, withTotals.details) where without != with {
            guard !with.leading.isEmpty, without.trailing.isEmpty, with.trailing == [.changes]
            else { return false }
        }
        return true
    }

    /// The lines under the title. `titleLine` is the one holding Row 1 under
    /// a card's heading, which reads as Row 1 does on the card's other rows.
    ///
    /// SwiftUI can build these lines on its async render thread, as it built
    /// the file counts in `ChangesRowTotals.fileCounts(_:style:)` (#471), so
    /// the content is `@Sendable` and builds each line in `MainActorContent`.
    func detailLineViews(
        _ lines: [AgentCardLines.Line], titleLine: Int? = nil
    ) -> ForEach<[(offset: Int, element: AgentCardLines.Line)], Int, some View> {
        ForEach(Array(lines.enumerated()), id: \.offset) { @Sendable index, line in
            let isTitle = index == titleLine
            MainActorContent {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if !line.leading.isEmpty {
                        AgentRowText(tokens: line.leading, isSecondary: !isTitle || saved != nil)
                            .font(isTitle ? Self.cardTitleFont : .caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    if !line.trailing.isEmpty {
                        Spacer(minLength: line.leading.isEmpty ? 0 : 8)
                        trailingView(line.trailing, isOwnLine: line.leading.isEmpty)
                    }
                }
                if isTitle { lastMessage }
            }
        }
    }

    /// A line's right side, which keeps its width: the line's own fields
    /// truncate first. `isOwnLine` where nothing leads the line, whose Host
    /// gives way to the totals.
    private func trailingView(_ entries: [AgentCardTrailing], isOwnLine: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            trailingEntryViews(entries, isOwnLine: isOwnLine)
        }
        .layoutPriority(1)
    }

    /// Text entries read apart by a separator, the totals by a gap. The
    /// Host and the totals keep their width before the text fields. Built
    /// as `detailLineViews` builds its lines.
    func trailingEntryViews(
        _ entries: [AgentCardTrailing], isOwnLine: Bool = false
    ) -> ForEach<[(offset: Int, element: AgentCardTrailing)], Int, some View> {
        ForEach(Array(entries.enumerated()), id: \.offset) { @Sendable index, entry in
            let followsText = index > 0 && entries[index - 1].isText && entry.isText
            let priority: Double = switch entry {
            case .fields, .changes: 0
            case .host: isOwnLine ? 0 : 1
            case .statusBadge: 1
            }
            MainActorContent {
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    if followsText {
                        Text(verbatim: RenderedToken.separator.text)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    trailingEntry(entry)
                }
                .padding(.leading, index > 0 && !followsText ? 8 : 0)
                .layoutPriority(priority)
            }
        }
    }

    @ViewBuilder
    private func trailingEntry(_ entry: AgentCardTrailing) -> some View {
        switch entry {
        case .fields(let tokens):
            AgentRowText(tokens: tokens, isSecondary: true)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        case .host:
            hostText()
        case .statusBadge:
            // Whole at any text size; the line's text truncates instead.
            AgentStatusBadge(status: agent.agent.status)
                .fixedSize()
        case .changes:
            if let totalsSource { ChangesRowTotals(source: totalsSource) }
        }
    }

    /// A saved entry keeps its Host, whose tone stands in for a status.
    private var showsHostText: Bool { showsHost || saved != nil }

    private func hostText(font: Font = .caption) -> some View {
        Group {
            if let saved {
                // The Host's state beside its name, in its tone, so a saved row
                // says which machine it waits for and how that is going.
                HStack(spacing: 4) {
                    HostToneBadge(tone: saved.tone)
                        .frame(width: 7, height: 7)
                    Text(verbatim: agent.hostName)
                        .foregroundStyle(saved.tone.tint)
                }
                .font(font)
                .lineLimit(1)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: "\(agent.hostName), \(saved.text)"))
            } else {
                Text(verbatim: agent.hostName)
                    .font(font)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}

/// Row 1 of a card, with the program name after it when one is needed. The
/// title truncates first: the name is the part that tells the rows apart.
private struct AgentCardTitle: View {
    let tokens: [RenderedToken]
    let qualifier: String?
    /// A saved entry's title recedes, so it never reads as a running Agent.
    var isSaved = false
    var isOnCard = false
    var isCompactDefault = false

    private var font: Font {
        if isOnCard { return AgentCardView.cardTitleFont }
        if isCompactDefault { return isSaved ? .subheadline.weight(.medium) : .subheadline.weight(.semibold) }
        return isSaved ? .body.weight(.medium) : .headline
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            AgentRowText(tokens: tokens, isSecondary: isSaved)
                .lineLimit(1)
            if let qualifier {
                Text(verbatim: "· \(qualifier)")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .layoutPriority(1)
                    .accessibilityLabel(Text(verbatim: qualifier))
            }
        }
        .font(font)
    }
}

/// Keep per-field emphasis through the final Text instead of flattening the
/// rendered tokens into a String. Separators retain the row's base emphasis.
struct AgentRowText: View {
    let tokens: [RenderedToken]
    var isSecondary = false

    var body: some View {
        Text(attributedText)
    }

    private var attributedText: AttributedString {
        var result = AttributedString()
        for token in tokens {
            var span = AttributedString(token.text)
            let color: UIColor = if token.dim == true {
                isSecondary ? .tertiaryLabel : .secondaryLabel
            } else {
                isSecondary ? .secondaryLabel : .label
            }
            span.foregroundColor = Color(uiColor: color)
            result.append(span)
        }
        return result
    }
}

/// The title a card takes in Row 1's place, as `AgentCardView.heading`.
struct AgentCardHeading {
    let title: ConsoleCheckoutTitle
    /// A card of its own reads as an Agent's title; a checkout inside a
    /// repository's card, a size down and in the secondary color.
    var isProminent = false
    /// The checkout's symbol, in the card's icon column beside the title.
    let systemImage: String

    var statusCounts: String?

    var font: Font { isProminent ? .headline : .subheadline.weight(.semibold) }
}

/// Where an Agent card puts its program mark.
enum AgentCardLead: Equatable {
    /// Before the card's rows, as an Agents list row leads.
    case row
    /// In a Workspace card's icon column, which a heading's symbol shares.
    case card
}

struct AgentCardPresentation: Equatable, Sendable {
    /// The rows' left sides that render, which titles read.
    let rows: [[RenderedToken]]
    /// The row slot each of `rows` came from.
    let slots: [Int]
    /// The row slots with fields that all show nothing here: a field the
    /// surrounding list already shows, or one with no value.
    let emptiedSlots: Set<Int>
    /// Each row slot's right side (`layout.effectiveTrailing`, rendered).
    let trailing: [[AgentCardTrailing]]
    /// Whether the row's lead is the program's own mark, which names the
    /// Agent as its kind word would.
    let isMarked: Bool

    var headline: String { rows.first?.map(\.text).joined() ?? String(localized: "Agent") }
    var additionalRows: [String] { rows.dropFirst().map { $0.map(\.text).joined() } }

    /// `leadsWithMark` for an Agents list row, which leads with the
    /// program's mark: the kind word leaves rows it would only repeat (see
    /// `AgentRowRenderer.render`).
    init(
        agent: ConsoleAgent, layout: AgentRowLayout = .heelerDefault, hiding: Set<AgentRowToken> = [],
        leadsWithMark: Bool = false
    ) {
        isMarked = leadsWithMark && AgentKindMark.names(kind: agent.agent.kind)
        var omitsMarkedKind = leadsWithMark
        var rendered = AgentRowRenderer.renderSlots(
            layout: layout, agent: agent, hiding: hiding, omittingMarkedKind: omitsMarkedKind)
        // Where the card shows every other field, the kind word keeps its
        // configured style in place of the bare name.
        if rendered.isEmpty, leadsWithMark {
            omitsMarkedKind = false
            rendered = AgentRowRenderer.renderSlots(layout: layout, agent: agent, hiding: hiding)
        }
        if rendered.isEmpty {
            let name = agent.agent.displayName
            rows = [[RenderedToken(
                token: .agent,
                text: name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? String(localized: "Agent") : name,
                fg: nil, bold: nil, dim: nil)]]
            slots = [0]
        } else {
            rows = rendered.map(\.tokens)
            slots = rendered.map(\.slot)
        }
        let configured = layout.rows(forAgentKind: agent.agent.kind).enumerated().filter { !$0.element.isEmpty }
        emptiedSlots = Set(configured.map(\.offset)).subtracting(slots)
        trailing = AgentRowRenderer.renderTrailing(
            layout: layout, agent: agent, hiding: hiding, omittingMarkedKind: omitsMarkedKind)
    }

    /// Bound by graphemes, preserving literal plugin text and whole emoji.
    var switcherTitle: String {
        let singleLine = headline.components(separatedBy: .newlines).joined(separator: " ")
        return singleLine.count > 48 ? String(singleLine.prefix(47)) + "…" : singleLine
    }

    /// Whether the mark or the first `rowCount` rows already name the
    /// Agent itself, so two Agents sharing a title are told apart without
    /// help.
    func namesAgent(inFirst rowCount: Int) -> Bool {
        isMarked || rows.prefix(rowCount).contains { row in row.contains { $0.token == .agent } }
    }

    /// `namesAgent` for the whole card, right sides included.
    var cardNamesAgent: Bool {
        namesAgent(inFirst: rows.count) || trailing.joined().contains { entry in
            guard case .fields(let tokens) = entry else { return false }
            return tokens.contains { $0.token == .agent }
        }
    }
}

/// One entry on the right of a card's line.
enum AgentCardTrailing: Equatable, Sendable {
    /// Text fields, with separators between them.
    case fields([RenderedToken])
    /// The Agent's status in its capsule.
    case statusBadge
    /// The Host's name, or a saved entry's Host with its readiness tone.
    case host
    /// The Checkout's Changes totals.
    case changes

    /// The entry the card draws for `token`, or nil for a text field.
    init?(drawing token: AgentRowToken) {
        switch token {
        case .statusBadge: self = .statusBadge
        case .host: self = .host
        case .changes: self = .changes
        default: return nil
        }
    }

    /// Reads as text, so a separator stands between two of these.
    var isText: Bool {
        switch self {
        case .fields, .host: true
        case .statusBadge, .changes: false
        }
    }
}

/// A card's lines: the title's, which ends with any right side of the row
/// slots up to the one it shows, then one line per later slot that shows
/// anything, on either side. A row whose fields all show nothing gives way:
/// its right side ends the line above, while a row configured empty keeps
/// its line for its right side. Under a heading, Row 1's status badge ends the
/// heading's line, which names the Agent as Row 1 would. By default
/// (`AgentRowLayout.defaultTrailing`) the Host ends Row 1 and the Checkout's
/// Changes totals end Row 2. A saved entry always shows its Host, whose tone
/// stands in for a status.
struct AgentCardLines: Equatable, Sendable {
    struct Line: Equatable, Sendable {
        var leading: [RenderedToken]
        var trailing: [AgentCardTrailing]
    }

    /// Ends the title's line, before the status.
    var title: [AgentCardTrailing] = []
    var details: [Line] = []

    /// Whether the layout itself asks for more than one line under the title.
    var hasSeveralDetailRows: Bool {
        details.lazy.filter { !$0.leading.isEmpty || !$0.trailing.isEmpty }.count > 1
    }

    /// `headingTakesTitle` where a heading stands in Row 1's place, so every
    /// row is a line under it. `showsHost`, `showsTotals`, and
    /// `showsStatusBadge` say whether those entries have anything to show.
    init(
        presentation: AgentCardPresentation, headingTakesTitle: Bool,
        showsHost: Bool, showsTotals: Bool, showsStatusBadge: Bool = false, requiresHost: Bool = false
    ) {
        func shown(_ entries: [AgentCardTrailing]) -> [AgentCardTrailing] {
            entries.filter { entry in
                switch entry {
                case .fields: true
                case .statusBadge: showsStatusBadge
                case .host: showsHost
                case .changes: showsTotals
                }
            }
        }
        var trailing = presentation.trailing
        let leading = Dictionary(
            zip(presentation.slots, presentation.rows), uniquingKeysWith: { first, _ in first })
        let titleSlot = headingTakesTitle ? -1 : presentation.slots.first ?? 0
        let slotCount = max(trailing.count, (presentation.slots.last ?? 0) + 1)
        if headingTakesTitle, let row = trailing.first, row.contains(.statusBadge) {
            title = shown([.statusBadge])
            trailing[0] = row.filter { $0 != .statusBadge }
        }
        title += trailing.prefix(titleSlot + 1).flatMap(shown)
        for slot in titleSlot + 1..<max(titleSlot + 1, slotCount) {
            let line = Line(
                leading: leading[slot] ?? [],
                trailing: trailing.indices.contains(slot) ? shown(trailing[slot]) : [])
            if line.leading.isEmpty, line.trailing.isEmpty { continue }
            guard line.leading.isEmpty, presentation.emptiedSlots.contains(slot) else {
                details.append(line)
                continue
            }
            if details.isEmpty {
                title += line.trailing
            } else {
                details[details.count - 1].trailing += line.trailing
            }
        }
        if requiresHost, !places(.host) {
            if details.isEmpty { details = [Line(leading: [], trailing: [])] }
            details[0].trailing.insert(.host, at: 0)
        }
    }

    /// Whether any line ends with `entry`.
    func places(_ entry: AgentCardTrailing) -> Bool {
        title.contains(entry) || details.contains { $0.trailing.contains(entry) }
    }
}

/// The program name that follows an Agent's title when another Agent on
/// screen reads the same: two programs in one workspace, under a layout that
/// leads with the workspace, are otherwise told apart only by position. The
/// name is the one notifications use ("proj · Pi"), and only titles that
/// collide get one, and only when the program actually separates them.
enum AgentTitleQualifier {
    /// Each Agent's title as shown, and whether what is shown already names
    /// the Agent.
    struct Shown {
        let title: String
        let namesAgent: Bool
    }

    static func qualifiers(
        for agents: [ConsoleAgent], shown: (ConsoleAgent) -> Shown
    ) -> [ConsoleAgent.ID: String] {
        let entries = agents.map {
            (id: $0.id, shown: shown($0), program: AgentNotificationIdentity.kindLabel($0.agent.kind))
        }
        let programsByTitle = Dictionary(grouping: entries, by: \.shown.title)
            .mapValues { Set($0.map(\.program)) }
        var qualifiers: [ConsoleAgent.ID: String] = [:]
        for entry in entries where !entry.shown.namesAgent {
            guard let programs = programsByTitle[entry.shown.title], programs.count > 1 else {
                continue
            }
            qualifiers[entry.id] = entry.program
        }
        return qualifiers
    }
}

/// Ends a saved Chat entry's title, which has no status capsule: outlined
/// where every status is filled, so it never reads as one.
private struct SavedChatBadge: View {
    var body: some View {
        Text("Saved")
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .overlay(Capsule().strokeBorder(.tertiary, lineWidth: 1))
    }
}

/// Status rendered as a tinted capsule; Blocked gets the loudest color
/// because it is the one asking for the user. Working keeps a live solving
/// orb inside the capsule — a still badge cannot tell a busy Agent from a
/// finished one at a glance.
struct AgentStatusBadge: View {
    let status: AgentStatus
    var isCompact = false

    var body: some View {
        HStack(spacing: isCompact ? 3 : 4) {
            if status == .working {
                SolvingOrbView(size: isCompact ? 10 : 12)
                    .accessibilityHidden(true)
            }
            Text(status.displayTitle ?? "")
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
        }
        .padding(.horizontal, isCompact ? 5 : 6)
        .padding(.vertical, isCompact ? 1 : 2)
        .background(Color(status.tintUIColor).opacity(0.15), in: Capsule())
        .foregroundStyle(Color(status.inkUIColor))
    }
}

#Preview {
    List {
        AgentCardView(
            agent: ConsoleAgent(
                hostID: UUID(),
                hostName: "devbox",
                agent: Agent(
                    terminalID: "term_a", kind: "claude", title: "Fix the flaky test",
                    status: .blocked, workspaceID: "w1", tabID: "w1:t1", paneID: "w1:p1",
                    cwd: "/work/proj", revision: 3),
                workspaceLabel: "proj",
                repositoryCheckout: RepositoryCheckout(
                    repoKey: "/work/proj/.git",
                    repoName: "proj",
                    repoRoot: "/work/proj",
                    checkoutPath: "/work/proj-wt",
                    isLinkedWorktree: true)))
        // No workspace in the snapshot: the Agent's own name takes the lead.
        AgentCardView(
            agent: ConsoleAgent(
                hostID: UUID(),
                hostName: "devbox",
                agent: Agent(
                    terminalID: "term_b", kind: "claude", title: "Draft the release notes",
                    status: .working, workspaceID: "w2", tabID: "w2:t1", paneID: "w2:p1",
                    cwd: "/tmp", revision: 1),
                workspaceLabel: nil,
                repositoryCheckout: nil))
    }
}

enum AgentListMessagePreference {
    static let key = "console.show-last-message"
    static let defaultValue = true
}

private struct AgentListMessageRow: View {
    let member: AgentListMessageMember

    var body: some View {
        if let message = member.message { AgentListMessageLine(text: message.displayText, lineLimit: 1) }
    }
}

struct AgentListMessageLine: View {
    let text: String
    var lineLimit = 2

    var body: some View {
        Text(verbatim: text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(lineLimit)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilitySortPriority(-1)
    }
}

private struct AgentListMemberTime: View {
    let member: AgentListMessageMember

    var body: some View {
        if let at = member.activityAt { AgentListMessageTime(date: Date(timeIntervalSince1970: Double(at) / 1000)) }
    }
}

struct AgentListMessageTime: View {
    let date: Date

    var body: some View {
        Text(.currentDate, format: AgentPreviewAge(since: date))
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .fixedSize()
            .accessibilitySortPriority(-1)
    }
}

/// SwiftUI schedules just the label's next change, at the message's minute, hour or day boundary.
struct AgentPreviewAge: DiscreteFormatStyle {
    let since: Date

    func format(_ now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince(since))
        guard seconds >= 60 else { return String(localized: "now", comment: "Agent message less than a minute old") }
        let step = step(for: seconds)
        let amount = Int(seconds / step)
        switch step {
        case 60: return String(localized: "\(amount)m", comment: "Compact elapsed minutes on an Agent row")
        case 3_600: return String(localized: "\(amount)h", comment: "Compact elapsed hours on an Agent row")
        default: return String(localized: "\(amount)d", comment: "Compact elapsed days on an Agent row")
        }
    }

    func discreteInput(after date: Date) -> Date? {
        let seconds = max(0, date.timeIntervalSince(since))
        let step = step(for: seconds)
        return since.addingTimeInterval(((seconds / step).rounded(.down) + 1) * step)
    }

    func discreteInput(before date: Date) -> Date? {
        let seconds = date.timeIntervalSince(since)
        guard seconds >= 60 else { return nil }
        let step = step(for: seconds)
        let boundary = since.addingTimeInterval((seconds / step).rounded(.down) * step)
        return input(before: boundary)
    }

    private func step(for seconds: TimeInterval) -> TimeInterval {
        if seconds >= 86_400 { return 86_400 }
        if seconds >= 3_600 { return 3_600 }
        return 60
    }
}

/// Line 2 metadata tokens for compact `AgentCardView` rows: `<workspace>`, `<repo>`,
/// optional relative `<folder>`, and `<host>`.
struct AgentCardMetadataSegments: Equatable, Sendable {
    let workspace: String?
    let repo: String?
    let folder: String?
    let host: String?

    var hasLeftContent: Bool {
        workspace != nil || repo != nil || folder != nil || host != nil
    }

    static func resolve(
        for agent: ConsoleAgent,
        showsHost: Bool = true,
        hiding hiddenTokens: Set<AgentRowToken> = []
    ) -> AgentCardMetadataSegments {
        let rawRepo = nonemptyTrimmed(agent.repositoryCheckout?.repoName)
        let workspace = hiddenTokens.contains(.workspace)
            ? nil
            : resolvedWorkspace(for: agent, hasRepo: rawRepo != nil)
        let repo: String? = if let rawRepo, let workspace,
            workspace.caseInsensitiveCompare(rawRepo) == .orderedSame {
            nil
        } else {
            rawRepo
        }
        let folder = resolvedFolder(for: agent, repoName: rawRepo, workspace: workspace)
        let host = showsHost && !hiddenTokens.contains(.host) ? nonemptyTrimmed(agent.hostName) : nil
        return AgentCardMetadataSegments(workspace: workspace, repo: repo, folder: folder, host: host)
    }

    private static func resolvedWorkspace(for agent: ConsoleAgent, hasRepo: Bool) -> String? {
        if let label = nonemptyTrimmed(agent.workspaceLabel) { return label }
        guard !hasRepo, let dir = nonemptyTrimmed(agent.directory) else { return nil }
        return nonemptyTrimmed(RemoteHostPath.lastComponent(of: dir))
    }

    private static func resolvedFolder(
        for agent: ConsoleAgent,
        repoName: String?,
        workspace: String?
    ) -> String? {
        guard let rawDir = nonemptyTrimmed(agent.directory) ?? nonemptyTrimmed(agent.agent.cwd) else {
            return nil
        }
        let cleanDir = strippingTrailingSeparators(rawDir)
        guard !cleanDir.isEmpty else { return nil }
        guard let checkout = agent.repositoryCheckout,
              let repo = repoName ?? nonemptyTrimmed(checkout.repoName) else {
            // Non-git or pre-checkout fallback: derive leaf folder when meaningful and distinct from workspace.
            guard cleanDir != "/", cleanDir != "~" else { return nil }
            guard let leaf = nonemptyTrimmed(RemoteHostPath.lastComponent(of: cleanDir)),
                  leaf != "/", leaf != "\\" else { return nil }
            if let workspace, workspace.caseInsensitiveCompare(leaf) == .orderedSame {
                return nil
            }
            return leaf
        }
        if let checkoutPath = nonemptyTrimmed(checkout.checkoutPath) {
            let cleanCheckout = strippingTrailingSeparators(checkoutPath)
            if cleanDir == cleanCheckout { return nil }
            if let relative = relativeSubpath(of: cleanDir, under: cleanCheckout) {
                return formatRelativeFolder(relative, repoName: repo)
            }
        }
        if let repoRoot = nonemptyTrimmed(checkout.repoRoot) {
            let cleanRepoRoot = strippingTrailingSeparators(repoRoot)
            if cleanDir != cleanRepoRoot, let relative = relativeSubpath(of: cleanDir, under: cleanRepoRoot) {
                return formatRelativeFolder(relative, repoName: repo)
            }
        }
        return nil
    }

    private static func relativeSubpath(of cleanDir: String, under cleanRoot: String) -> String? {
        guard !cleanRoot.isEmpty, cleanDir != cleanRoot else { return nil }
        let prefix = cleanRoot.hasSuffix("/") || cleanRoot.hasSuffix("\\") ? cleanRoot : cleanRoot + "/"
        let altPrefix = cleanRoot.contains("\\") ? cleanRoot + "\\" : prefix
        let matchedPrefix: String? =
            cleanDir.hasPrefix(prefix) ? prefix : (cleanDir.hasPrefix(altPrefix) ? altPrefix : nil)
        guard let matchedPrefix else { return nil }
        let relative = strippingTrailingSeparators(String(cleanDir.dropFirst(matchedPrefix.count)))
        return relative.isEmpty ? nil : relative
    }

    private static func formatRelativeFolder(_ relative: String, repoName: String) -> String? {
        let leaf = RemoteHostPath.lastComponent(of: relative)
        if leaf.caseInsensitiveCompare(repoName) == .orderedSame {
            return relative.count <= 28 ? relative : nil
        }
        return leaf
    }

    private static func strippingTrailingSeparators(_ path: String) -> String {
        var result = path
        while result.count > 1, let last = result.last, last == "/" || last == "\\" {
            result.removeLast()
        }
        return result
    }

    private static func nonemptyTrimmed(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
