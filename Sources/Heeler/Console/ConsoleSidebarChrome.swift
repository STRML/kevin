import SwiftUI
import UIKit

extension ToolbarContent {
    @ToolbarContentBuilder
    func toolbarItemBackground(_ visibility: Visibility) -> some ToolbarContent {
        if #available(iOS 26.0, *) {
            sharedBackgroundVisibility(visibility)
        } else {
            self
        }
    }
}

extension SearchFieldPlacement {
    /// Where the Console lists put their search field: at the bottom, by the
    /// thumb, where the system lays a toolbar search out on an iPhone, and in
    /// the navigation bar's drawer before that.
    static var consoleList: SearchFieldPlacement {
        if #available(iOS 26.0, *) {
            .toolbar
        } else {
            .navigationBarDrawer(displayMode: .automatic)
        }
    }
}

struct ConsoleListSearch: ViewModifier {
    @Binding var text: String
    @Binding var isPresented: Bool
    var focus: FocusState<ConsoleTab?>.Binding
    let tab: ConsoleTab
    let prompt: LocalizedStringKey
    let showsField: Bool

    func body(content: Content) -> some View {
        if showsField {
            content
                .searchable(
                    text: $text, isPresented: $isPresented,
                    placement: .consoleList, prompt: prompt)
                .searchFocused(focus, equals: tab)
        } else {
            content
        }
    }
}

struct ConsoleListFilterChoices: View {
    private enum HostScrollHint: Equatable {
        case fits, moreBelow, atEnd
    }

    let hosts: [HostMachine]
    @Binding var hostFilter: Set<Host.ID>
    let agentStatuses: ConsoleListPresentationStore?
    let counts: [ConsoleAgentStatusFilter: Int]
    var unreadCount: Int = 0
    var onMarkAllRead: (@MainActor () -> Void)? = nil
    let order: Binding<AgentSwitcherOrder>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var hostContentHeight: CGFloat = 220
    @State private var statusContentHeight: CGFloat = 220
    @State private var hostScrollHint = HostScrollHint.fits

    static let minimumWidth: CGFloat = 220
    static let compactWidth: CGFloat = 260
    static let regularWidth: CGFloat = 280

    static func preferredWidth(for horizontalSizeClass: UserInterfaceSizeClass?) -> CGFloat {
        horizontalSizeClass == .regular ? regularWidth : compactWidth
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let order {
                Menu {
                    Picker("Sort", selection: order) {
                        ForEach(AgentSwitcherOrder.allCases) { sort in
                            Text(sort.title).tag(sort)
                        }
                    }
                } label: {
                    HStack {
                        Text("Sort")
                        Spacer()
                        Text(order.wrappedValue.title).foregroundStyle(.secondary)
                        Image(systemName: "chevron.up.chevron.down").font(.caption)
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Sort")
                .accessibilityValue(order.wrappedValue.title)
                .accessibilityIdentifier("agents.filter.sort")
                Divider().padding(.vertical, 6)
            }
            if hosts.count > 1 {
                heading("Host")
                ScrollView {
                    VStack(spacing: 0) {
                        choice(String(localized: "All Hosts"), selected: hostFilter.isEmpty) { hostFilter.removeAll() }
                        ForEach(hosts) { @Sendable host in
                            MainActorContent {
                                choice(host.name, selected: host.isSelected(by: hostFilter)) {
                                    hostFilter = host.toggled(in: hostFilter)
                                }
                            }
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { hostContentHeight = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollIndicatorsFlash(onAppear: true)
                .frame(minHeight: 44, idealHeight: min(hostContentHeight, 220), maxHeight: min(hostContentHeight, 220))
                .accessibilityIdentifier("console.filters.hosts")
                .onScrollGeometryChange(for: HostScrollHint.self) { geometry in
                    guard geometry.contentSize.height > geometry.containerSize.height + 1 else { return .fits }
                    return geometry.visibleRect.maxY < geometry.contentSize.height - 1 ? .moreBelow : .atEnd
                } action: { _, hint in
                    hostScrollHint = hint
                }
                Image(systemName: "chevron.down.2")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .frame(height: hostScrollHint == .fits ? 0 : 16)
                    .opacity(hostScrollHint == .moreBelow ? 1 : 0)
                    .allowsHitTesting(false)
                    .accessibilityLabel("More Hosts below")
                    .accessibilityHidden(hostScrollHint != .moreBelow)
                if agentStatuses != nil { Divider().padding(.vertical, 6) }
            }
            if let agentStatuses {
                Menu {
                    Picker(
                        "Recent",
                        selection: Binding(
                            get: { agentStatuses.recentWindow },
                            set: { agentStatuses.setRecentWindow($0) }
                        )
                    ) {
                        Text("All Time").tag(Optional<ConsoleRecentActivityWindow>.none)
                        ForEach(ConsoleRecentActivityWindow.allCases) { window in
                            Text(window.title).tag(Optional(window))
                        }
                    }
                } label: {
                    HStack {
                        Text("Recent")
                        Spacer()
                        Text(agentStatuses.recentWindow?.title ?? String(localized: "All Time"))
                            .foregroundStyle(agentStatuses.recentWindow != nil ? Color.accentColor : .secondary)
                        Image(systemName: "chevron.up.chevron.down").font(.caption)
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Recent")
                .accessibilityValue(agentStatuses.recentWindow?.title ?? String(localized: "All Time"))
                .accessibilityIdentifier("agents.filter.recent")
                Divider().padding(.vertical, 6)
                heading("Agent Status")
                ScrollView {
                    VStack(spacing: 0) {
                        choice(
                            String(localized: "All Status"),
                            selected: agentStatuses.statusFilter.isEmpty && !agentStatuses.showsUnreadOnly
                        ) {
                            agentStatuses.clearStatusFilter()
                            agentStatuses.setUnreadFilter(false)
                        }
                        .accessibilityIdentifier("agents.status-filter.all")
                        choice(
                            ConsoleListPresentationStore.unreadFilterTitle(count: unreadCount),
                            selected: agentStatuses.showsUnreadOnly
                        ) {
                            agentStatuses.toggleUnreadFilter()
                        }
                        .accessibilityIdentifier("agents.status-filter.unread")
                        ForEach(ConsoleAgentStatusFilter.allCases) { @Sendable filter in
                            MainActorContent {
                                choice(
                                    filter.title(count: counts[filter] ?? 0),
                                    selected: agentStatuses.statusFilter.contains(filter)
                                ) {
                                    agentStatuses.toggleStatusFilter(filter)
                                }
                                .accessibilityIdentifier("agents.status-filter.\(filter.rawValue)")
                            }
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { statusContentHeight = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(minHeight: 44, idealHeight: min(statusContentHeight, 400), maxHeight: min(statusContentHeight, 400))
                if let onMarkAllRead {
                    Divider().padding(.vertical, 6)
                    Button {
                        withAnimation(reduceMotion ? nil : .snappy) { onMarkAllRead() }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "checkmark.circle")
                                .font(.body)
                                .frame(width: 16)
                                .accessibilityHidden(true)
                            Text("Mark All Read")
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .frame(minHeight: 44)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(unreadCount > 0 ? Color.accentColor : Color.secondary)
                    .disabled(unreadCount == 0)
                    .hoverEffect(.highlight)
                    .accessibilityIdentifier("agents.filter.mark-all-read")
                }
            }
        }
        .padding(.vertical, 8)
        .frame(
            minWidth: Self.minimumWidth,
            idealWidth: Self.preferredWidth(for: horizontalSizeClass),
            maxWidth: Self.preferredWidth(for: horizontalSizeClass))
    }

    private func heading(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 16)
            .padding(.top, 6)
            .padding(.bottom, 4)
            .accessibilityAddTraits(.isHeader)
    }

    private func choice(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button {
            withAnimation(reduceMotion ? nil : .snappy) { action() }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "checkmark")
                    .font(.caption.weight(.semibold))
                    .frame(width: 16)
                    .opacity(selected ? 1 : 0)
                    .accessibilityHidden(true)
                Text(title)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct SidebarListMenu: View {
    let shown: ConsoleTab
    let lists: [ConsoleTab]
    @Binding var isPresented: Bool
    @Binding var frame: CGRect?

    static func anchor(under title: CGRect?, in column: CGRect) -> CGPoint {
        guard let title, !title.isEmpty else { return CGPoint(x: 44, y: 40) }
        return CGPoint(x: title.midX - column.minX, y: title.maxY - column.minY - 4)
    }

    var body: some View {
        ZStack(alignment: .leading) {
            ForEach(lists) { @Sendable list in SidebarListTitle(title: list.title).hidden() }
            Button { isPresented = true } label: { SidebarListTitle(title: shown.title) }
                .buttonStyle(SidebarListTitleButtonStyle())
                .contentShape(.hoverEffect, Capsule().inset(by: 4))
                .hoverEffect(.highlight)
                .accessibilityHint("Switches to another list")
                .accessibilityIdentifier("console.sidebar-lists")
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                    frame = $0
                }
        }
    }
}

struct SidebarListChoices: View {
    let shown: ConsoleTab
    let lists: [ConsoleTab]
    @Binding var isPresented: Bool
    let select: (ConsoleTab) -> Void
    /// What waits under a tab, as Host updates do under Settings.
    let badge: (ConsoleTab) -> Text?
    @ScaledMetric(relativeTo: .body) private var symbolWidth: CGFloat = 24

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(lists) { @Sendable list in
                MainActorContent {
                    Button {
                        isPresented = false
                        select(list)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "checkmark")
                                .font(.body.weight(.semibold))
                                .opacity(list == shown ? 1 : 0)
                                .accessibilityHidden(true)
                            Image(systemName: list.symbol)
                                .frame(width: symbolWidth)
                                .accessibilityHidden(true)
                            Text(list.title)
                            Spacer(minLength: 0)
                            if let badge = badge(list) {
                                badge
                                    .font(.caption2.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5)
                                    .frame(minWidth: 16, minHeight: 16)
                                    .background(.red, in: Capsule())
                            }
                        }
                        .padding(.horizontal, 16)
                        .frame(minHeight: 44)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .accessibilityAddTraits(list == shown ? .isSelected : [])
                }
            }
        }
        .padding(.vertical, 6)
        .frame(minWidth: 220)
        .presentationCompactAdaptation(.popover)
    }
}

struct SidebarListTitle: View {
    let title: String

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.headline)
                .lineLimit(1)
                .fixedSize()
            Image(systemName: "chevron.down")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: 18, height: 18)
                .background(Color(uiColor: .tertiarySystemFill), in: .circle)
                .accessibilityHidden(true)
        }
        .foregroundStyle(.primary)
        .dynamicTypeSize(.large)
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .frame(minHeight: 44)
        .contentShape(.rect)
    }
}

struct SidebarListTitleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.35 : 1)
    }
}

struct SidebarListShown: ViewModifier {
    let isShown: Bool

    func body(content: Content) -> some View {
        content
            .environment(\.isSidebarListShown, isShown)
            .opacity(isShown ? 1 : 0)
            .allowsHitTesting(isShown)
            .disabled(!isShown)
            .accessibilityElement(children: isShown ? .contain : .ignore)
            .accessibilityHidden(!isShown)
    }
}

struct HostUpdatesPrompt: ViewModifier {
    let updates: HostUpdatesStore?
    let isAtRoot: Bool
    let isCovered: @MainActor () -> Bool
    @State private var isShowing = false
    @Environment(\.scenePhase) private var scenePhase

    private var isDue: Bool {
        updates?.isPromptDue == true && isAtRoot && scenePhase == .active
    }

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $isShowing) {
                if let updates { HostUpdatesView(store: updates, isPrompt: true) }
            }
            .task(id: isDue) {
                while isDue, !Task.isCancelled {
                    if !isCovered() {
                        present()
                        return
                    }
                    try? await Task.sleep(for: .seconds(1))
                }
            }
    }

    private func present() {
        guard let updates, updates.isPromptDue else { return }
        updates.promptDidShow()
        isShowing = true
    }
}

struct SidebarIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .imageScale(.large)
            .foregroundStyle(.primary)
            .frame(width: 44, height: 44)
            .contentShape(.rect)
            .opacity(configuration.isPressed ? 0.35 : 1)
            .roundPointerHighlight()
    }
}

extension View {
    func roundPointerHighlight() -> some View {
        contentShape(.hoverEffect, .circle).hoverEffect(.highlight)
    }

    func bottomBar(
        isShown: Bool = true,
        keyboardInset: TerminalKeyboardInset? = nil,
        @ViewBuilder _ content: @escaping () -> some View
    ) -> some View {
        modifier(SidebarBottomBar(
            isShown: isShown,
            keyboardInset: keyboardInset,
            barContent: content))
    }
}

private struct SidebarColumnBounds: Equatable {
    let frame: CGRect
    let safeBottomY: CGFloat

    static func == (lhs: Self, rhs: Self) -> Bool {
        abs(lhs.frame.minX - rhs.frame.minX) <= 0.5
            && abs(lhs.frame.minY - rhs.frame.minY) <= 0.5
            && abs(lhs.frame.width - rhs.frame.width) <= 0.5
            && abs(lhs.frame.height - rhs.frame.height) <= 0.5
            && abs(lhs.safeBottomY - rhs.safeBottomY) <= 0.5
    }
}

/// Attaches the sidebar's bottom bar while ignoring SwiftUI's two-stage
/// keyboard safe area (which can strand `safeAreaBar`'s veil mid-screen on
/// Duo after dismissal) and explicitly shrinking the column container when the
/// live keyboard frame occludes it so the list scrolls cleanly to its bottom.
private struct SidebarBottomBar<BarContent: View>: ViewModifier {
    let isShown: Bool
    let keyboardInset: TerminalKeyboardInset?
    @ViewBuilder let barContent: () -> BarContent
    @State private var columnBounds: SidebarColumnBounds?

    private var keyboardOcclusion: CGFloat {
        guard let keyboardInset else { return 0 }
        return TerminalKeyboardInset.occlusion(
            of: columnBounds?.frame ?? .zero,
            safeBottomY: columnBounds?.safeBottomY ?? 0,
            keyboardHeight: keyboardInset.height,
            keyboardFrame: keyboardInset.frameInWindow)
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if isShown {
            Group {
                if #available(iOS 26.0, *) {
                    content.safeAreaBar(edge: .bottom, content: barContent)
                } else {
                    content.safeAreaInset(edge: .bottom) { barContent().background(.bar) }
                }
            }
            .padding(.bottom, keyboardOcclusion)
            .background {
                SidebarColumnFrameReader { bounds in
                    if columnBounds != bounds { columnBounds = bounds }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .ignoresSafeArea(.keyboard, edges: .bottom)
        } else {
            content
        }
    }
}

private struct SidebarColumnFrameReader: UIViewRepresentable {
    let onChange: @MainActor (SidebarColumnBounds) -> Void

    func makeUIView(context: Context) -> ReaderView {
        ReaderView(onChange: onChange)
    }

    func updateUIView(_ view: ReaderView, context: Context) {
        view.onChange = onChange
        view.reportIfNeeded()
    }

    final class ReaderView: UIView {
        var onChange: @MainActor (SidebarColumnBounds) -> Void
        private var reported: SidebarColumnBounds?

        init(onChange: @escaping @MainActor (SidebarColumnBounds) -> Void) {
            self.onChange = onChange
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            isAccessibilityElement = false
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) is unavailable")
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            reported = nil
            reportIfNeeded()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            reportIfNeeded()
        }

        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            reportIfNeeded()
        }

        func reportIfNeeded() {
            guard let window, bounds.width > 0, bounds.height > 0 else { return }
            let frameInWindow = convert(bounds, to: window)
            let safeFrame = convert(safeAreaLayoutGuide.layoutFrame, to: window)
            let next = SidebarColumnBounds(frame: frameInWindow, safeBottomY: safeFrame.maxY)
            guard next != reported else { return }
            reported = next
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil, self.reported == next else { return }
                self.onChange(next)
            }
        }
    }
}

struct ListRowVerticalInsets: ViewModifier {
    let length: CGFloat

    nonisolated init(_ length: CGFloat) {
        self.length = length
    }

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.listRowInsets(.vertical, length)
        } else {
            content.listRowInsets(EdgeInsets(top: length, leading: 16, bottom: length, trailing: 16))
        }
    }
}

struct ConsoleStatusBarModifier: ViewModifier {
    let scheme: ColorScheme?

    @ViewBuilder
    func body(content: Content) -> some View {
        #if compiler(>=6.4)
        if #available(iOS 27.0, *) {
            content
                .toolbarVisibility(.visible, for: .statusBar)
                .toolbarColorScheme(scheme, for: .statusBar)
        } else {
            content
                .toolbarColorScheme(scheme, for: .navigationBar)
        }
        #else
        content
            .toolbarColorScheme(scheme, for: .navigationBar)
        #endif
    }
}

struct SidebarListChrome: ViewModifier {
    let shown: ConsoleTab
    let lists: [ConsoleTab]
    @Binding var isPresented: Bool
    @Binding var titleFrame: CGRect?
    let select: (ConsoleTab) -> Void
    let badge: (ConsoleTab) -> Text?

    func body(content: Content) -> some View {
        content
            .navigationTitle(shown.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    SidebarListMenu(shown: shown, lists: lists, isPresented: $isPresented, frame: $titleFrame)
                }
                .toolbarItemBackground(.hidden)
            }
            .toolbar(removing: .title)
            .toolbar(removing: .sidebarToggle)
            .overlay {
                GeometryReader { proxy in
                    let anchor = SidebarListMenu.anchor(under: titleFrame, in: proxy.frame(in: .global))
                    Color.clear
                        .frame(width: 1, height: 1)
                        .popover(isPresented: $isPresented, arrowEdge: .top) {
                            SidebarListChoices(
                                shown: shown, lists: lists, isPresented: $isPresented, select: select,
                                badge: badge)
                        }
                        .position(anchor)
                }
                .ignoresSafeArea(.container, edges: .top)
                .allowsHitTesting(false)
            }
    }
}

struct SplitColumnTheme: ViewModifier {
    let colors: ThemeColors?
    let fill: KeyPath<ThemeColors, Color>

    func body(content: Content) -> some View {
        if let colors {
            content
                .wearsTheme(colors)
                .containerBackground(colors[keyPath: fill], for: .navigation)
        } else {
            content
        }
    }
}

struct ConsoleAgentListStyle: ViewModifier {
    let showsCards: Bool
    @Environment(\.isSidebarColumn) private var isSidebarColumn
    @Environment(\.defaultMinListRowHeight) private var minRowHeight
    @Environment(\.fitsAgentDetailToWindow) private var isDuoOuter

    func body(content: Content) -> some View {
        if showsCards {
            content
                .environment(\.defaultMinListRowHeight, 0)
                .environment(\.workspaceCardMinRowHeight, minRowHeight)
                .listStyle(.insetGrouped)
                .listSectionSpacing(.custom(ConsoleWorkspaceCardMetrics.gap))
                .scrollContentBackground(.hidden)
                .background(isSidebarColumn ? Color.clear : Color(uiColor: .systemBackground))
        } else {
            content
                .listStyle(.plain)
                .listSectionSpacing(isDuoOuter ? .custom(4) : .custom(6))
                .contentMargins(.top, 0, for: .scrollContent)
        }
    }
}

struct ConsoleAgentListScrollFreeze: ViewModifier {
    let presentation: ConsoleListPresentationStore
    let rowChanges: AgentRowChanges
    let mode: ConsoleListPresentationMode
    var onScrollActiveChange: @MainActor (Bool) -> Void = { _ in }

    private nonisolated static func scrollPosition(for geometry: ScrollGeometry) -> ConsoleListScrollPosition {
        let offsetFromTop = geometry.contentOffset.y + geometry.contentInsets.top
        let maxOffsetFromTop = max(
            0,
            geometry.contentSize.height + geometry.contentInsets.top + geometry.contentInsets.bottom
                - geometry.containerSize.height)
        return ConsoleListScrollPosition(
            offsetFromTop: offsetFromTop,
            maxOffsetFromTop: maxOffsetFromTop)
    }

    func body(content: Content) -> some View {
        content
            .onScrollPhaseChange { _, newPhase, context in
                let active = newPhase == .tracking || newPhase.isScrolling
                rowChanges.setScrollActive(active)
                onScrollActiveChange(active)
                let position = Self.scrollPosition(for: context.geometry)
                if active {
                    presentation.setScrollActive(true, userInitiated: newPhase == .interacting)
                    presentation.updateScrollPosition(position)
                } else {
                    presentation.updateScrollPosition(position)
                    presentation.setScrollActive(false)
                }
            }
            .onScrollGeometryChange(for: ConsoleListScrollPosition.self) { geometry in
                Self.scrollPosition(for: geometry)
            } action: { _, position in
                presentation.updateScrollPosition(position)
            }
            .onDisappear {
                rowChanges.setScrollActive(false)
                onScrollActiveChange(false)
                presentation.resetScrollTracking()
            }
            .onChange(of: mode) { _, _ in
                rowChanges.setScrollActive(false)
                onScrollActiveChange(false)
                presentation.resetScrollTracking()
            }
    }
}

struct ConsoleDetailCoresRetention: ViewModifier {
    let cores: ConsoleDetailCores
    let held: Set<ConsoleSelection>

    func body(content: Content) -> some View {
        content.onChange(of: held) { _, held in cores.keep(only: held) }
    }
}

struct ConsoleOutcomeNoticeAlert: ViewModifier {
    let console: ConsoleStore

    func body(content: Content) -> some View {
        let notice = console.outcomeNotices.first
        content.alert(
            notice?.title ?? "",
            isPresented: Binding(
                get: { notice != nil },
                set: { if !$0, let notice { console.dismissOutcomeNotice(notice) } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(notice?.message ?? "")
        }
    }
}

extension EnvironmentValues {
    @Entry var detailTopChromeInset: CGFloat = 0
    @Entry var detailBarRow: NavigationBarBand? = nil
    @Entry var detailSurfaceEdges: Edge.Set = .all
    @Entry var isSidebarColumn = false
    @Entry var revealDetailSidebar: (@MainActor @Sendable () -> Void)? = nil
    @Entry var showsDetailBackButton = false
    @Entry var consoleHostFilter: Set<Host.ID> = []
    /// The Console's tabs, for any screen drawn where its tab bar is out of reach.
    @Entry var consoleTabs: ConsoleTabsControl? = nil
}

/// The Console's tabs in the order the tab bar shows them, the one now selected
/// and what a pick does. `ConsoleTabsMenu` draws it.
struct ConsoleTabsControl: Sendable {
    let tabs: [ConsoleTab]
    let selection: ConsoleTab
    let select: @MainActor @Sendable (ConsoleTab) -> Void
}

struct ConsoleTabsMenu<ExtraItems: View>: View {
    let control: ConsoleTabsControl?
    let buttonSize: CGFloat?
    @ViewBuilder var extraItems: () -> ExtraItems

    init(control: ConsoleTabsControl?, buttonSize: CGFloat? = nil, @ViewBuilder extraItems: @escaping () -> ExtraItems) {
        self.control = control
        self.buttonSize = buttonSize
        self.extraItems = extraItems
    }

    init(control: ConsoleTabsControl) where ExtraItems == EmptyView {
        self.init(control: control) { EmptyView() }
    }

    var body: some View {
        Menu {
            extraItems()
            if let control {
                Picker("Tabs", selection: Binding(get: { control.selection }, set: { control.select($0) })) {
                    ForEach(control.tabs) { @Sendable item in
                        Label(item.title, systemImage: item.symbol).tag(item)
                    }
                }
            }
        } label: {
            Label("Tabs", systemImage: "line.3.horizontal")
                .frame(width: buttonSize, height: buttonSize)
                .contentShape(.rect)
        }
        .accessibilityIdentifier("console.tab-menu")
    }
}

struct NavigationBarBand: Equatable, Sendable {
    var top: CGFloat = 0
    var bottom: CGFloat = 0
    /// Where the bar's controls on its leading side end, and where those on its
    /// trailing side begin, in window coordinates; nil when none was found. The
    /// title the detail's header draws between them keeps to what is left.
    var leadingMaxX: CGFloat?
    var trailingMinX: CGFloat?

    /// Resolves leading and trailing control boundaries inside a navigation bar
    /// without assuming controls sit on opposite sides of `barFrame.midX`.
    ///
    /// On iPhone Duo portrait, system status chrome reserves the bar's right
    /// side, pushing trailing toolbar buttons near or past `barFrame.midX`.
    /// Clustering nearby controls and choosing the widest inter-cluster gap
    /// keeps the title cleanly between the leading and trailing groups.
    static func controlEdges(
        barFrame: CGRect,
        usableMaxX: CGFloat? = nil,
        controlFrames: [CGRect]
    ) -> (leadingMaxX: CGFloat?, trailingMinX: CGFloat?) {
        guard barFrame.width > 0 else { return (nil, nil) }
        let insetUsableMaxX: CGFloat? = {
            guard let usableMaxX, usableMaxX < barFrame.maxX - 1, usableMaxX > barFrame.minX else { return nil }
            return usableMaxX
        }()
        let rightBound = insetUsableMaxX ?? barFrame.maxX
        let valid = controlFrames
            .filter { frame in
                frame.width >= 20 && frame.height > 0 && frame.width <= barFrame.width * 0.4
                    && frame.maxX > barFrame.minX && frame.minX < barFrame.maxX
            }
            .sorted { $0.minX < $1.minX }

        guard !valid.isEmpty else {
            return (nil, insetUsableMaxX)
        }

        // Merge controls within the same bar button group (e.g. a shared glass
        // capsule or adjacent leading buttons) into horizontal clusters.
        let clusterGap: CGFloat = 24
        var clusters: [(minX: CGFloat, maxX: CGFloat)] = []
        for frame in valid {
            if let last = clusters.last, frame.minX <= last.maxX + clusterGap {
                clusters[clusters.count - 1].maxX = max(last.maxX, frame.maxX)
            } else {
                clusters.append((minX: frame.minX, maxX: frame.maxX))
            }
        }

        if clusters.count == 1 {
            let only = clusters[0]
            let leftClear = max(0, only.minX - barFrame.minX)
            let rightClear = max(0, rightBound - only.maxX)
            if leftClear <= 64 && leftClear <= rightClear {
                return (only.maxX, insetUsableMaxX)
            }
            let trailing = insetUsableMaxX.map { min(only.minX, $0) } ?? only.minX
            return (nil, trailing)
        }

        var bestGapWidth: CGFloat = -1
        var bestLeadingMaxX: CGFloat = clusters[0].maxX
        var bestTrailingMinX: CGFloat = clusters[1].minX
        for index in 0..<(clusters.count - 1) {
            let gap = clusters[index + 1].minX - clusters[index].maxX
            if gap > bestGapWidth {
                bestGapWidth = gap
                bestLeadingMaxX = clusters[index].maxX
                bestTrailingMinX = clusters[index + 1].minX
            }
        }
        let trailing = insetUsableMaxX.map { min(bestTrailingMinX, $0) } ?? bestTrailingMinX
        return (bestLeadingMaxX, trailing)
    }
}

struct NavigationBarTopReader: UIViewRepresentable {
    let onChange: @MainActor (NavigationBarBand) -> Void

    func makeUIView(context: Context) -> ReaderView {
        ReaderView(onChange: onChange)
    }

    func updateUIView(_ view: ReaderView, context: Context) {
        view.onChange = onChange
        if !view.hasReported {
            view.scheduleReport(settle: true)
        }
    }

    final class ReaderView: UIView {
        var onChange: @MainActor (NavigationBarBand) -> Void
        private var reported: NavigationBarBand?
        var hasReported: Bool { reported != nil }
        private weak var measuredBar: UINavigationBar?
        private weak var observedBar: UINavigationBar?
        private var observedBarSubviewCount = -1
        private var observedBarIDs: [ObjectIdentifier] = []
        private var barObservations: [NSKeyValueObservation] = []
        private var pendingAsyncReport = false
        private var settleTask: Task<Void, Never>?
        private static var hostedViewTypeCache: [ObjectIdentifier: Bool] = [:]

        init(onChange: @escaping @MainActor (NavigationBarBand) -> Void) {
            self.onChange = onChange
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            isAccessibilityElement = false
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) is unavailable")
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            reported = nil
            measuredBar = nil
            clearBarObservations()
            settleTask?.cancel()
            settleTask = nil
            if window != nil {
                scheduleReport(settle: true)
            }
        }

        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            setNeedsLayout()
            scheduleReport(settle: true)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            scheduleReport(settle: false)
        }

        func scheduleReport(settle: Bool) {
            if reported == nil {
                report(refreshObservations: true)
            }
            if !pendingAsyncReport {
                pendingAsyncReport = true
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.pendingAsyncReport = false
                    self.report(refreshObservations: false)
                }
            }
            if settle {
                settleTask?.cancel()
                settleTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(150))
                    guard !Task.isCancelled, let self, self.window != nil else { return }
                    self.report(refreshObservations: true)
                    try? await Task.sleep(for: .milliseconds(250))
                    guard !Task.isCancelled, self.window != nil else { return }
                    self.report(refreshObservations: true)
                }
            }
        }

        private func clearBarObservations() {
            barObservations.removeAll()
            observedBarIDs.removeAll()
            observedBar = nil
            observedBarSubviewCount = -1
        }

        /// Observes the bar and its button-container subviews so bar button
        /// insertions or Duo portrait toolbar shifts immediately re-report
        /// without waiting for this background view to lay out again.
        private func refreshBarObservations(for bar: UINavigationBar, force: Bool) {
            let subviewCount = bar.subviews.count
            if !force, observedBar === bar, observedBarSubviewCount == subviewCount, !barObservations.isEmpty {
                return
            }
            observedBar = bar
            observedBarSubviewCount = subviewCount
            var targets: [UIView] = [bar]
            func collect(_ view: UIView, depth: Int) {
                guard depth < 5 else { return }
                for subview in view.subviews where !subview.isHidden && subview.alpha > 0.01 {
                    targets.append(subview)
                    let isHostedItem = Self.isToolbarHostedView(subview)
                    if !(subview is UIControl) && !isHostedItem {
                        collect(subview, depth: depth + 1)
                    }
                }
            }
            collect(bar, depth: 0)
            let ids = targets.map(ObjectIdentifier.init)
            guard ids != observedBarIDs else { return }
            observedBarIDs = ids
            barObservations = targets.flatMap { target -> [NSKeyValueObservation] in
                [
                    target.observe(\.frame, options: []) { [weak self] _, _ in
                        Task { @MainActor [weak self] in self?.scheduleReport(settle: false) }
                    },
                    target.observe(\.bounds, options: []) { [weak self] _, _ in
                        Task { @MainActor [weak self] in self?.scheduleReport(settle: false) }
                    },
                    target.observe(\.center, options: []) { [weak self] _, _ in
                        Task { @MainActor [weak self] in self?.scheduleReport(settle: false) }
                    },
                ]
            }
        }

        func report(refreshObservations: Bool = true) {
            guard let window, let bar = enclosingBar(in: window) else { return }
            let barChanged = measuredBar !== bar
            measuredBar = bar
            refreshBarObservations(for: bar, force: refreshObservations || barChanged)
            let frame = bar.convert(bar.bounds, to: window)
            let usableMaxX = Self.usableTrailingEdge(for: frame, in: window)
            let edges = Self.controlEdges(in: bar, window: window, barFrame: frame, usableMaxX: usableMaxX)
            let band = NavigationBarBand(
                top: frame.minY, bottom: frame.maxY, leadingMaxX: edges.leadingMaxX, trailingMinX: edges.trailingMinX)
            guard band != reported else { return }
            reported = band
            Task { @MainActor [weak self] in
                guard let self, self.window != nil, self.reported == band else { return }
                self.onChange(band)
            }
        }

        /// On iOS 27.1 Duo displays, UIKit's top bar layout region reports the
        /// trailing inset reserved for status items so the title never enters
        /// that area even before trailing bar buttons finish laying out.
        private static func usableTrailingEdge(for barFrame: CGRect, in window: UIWindow) -> CGFloat? {
            #if compiler(>=6.4)
            if #available(iOS 27.1, *) {
                guard barFrame.maxX >= window.bounds.maxX - 2 else { return nil }
                let region = UIView.LayoutRegion.bar(onEdge: UIRectEdge.top, extent: AgentDetailHeader.controlSize)
                let usable = window.bounds.inset(by: window.edgeInsets(for: region))
                guard usable.width > 0,
                      usable.maxX < barFrame.maxX - 1,
                      usable.maxX > barFrame.minX + AgentDetailHeader.controlSize
                else { return nil }
                return usable.maxX
            }
            #endif
            return nil
        }

        private static func isToolbarHostedView(_ view: UIView) -> Bool {
            let typeKey = ObjectIdentifier(type(of: view))
            if let cached = hostedViewTypeCache[typeKey] { return cached }
            let isHosted = String(describing: type(of: view)).contains("Hosting")
            hostedViewTypeCache[typeKey] = isHosted
            return isHosted
        }

        private static func controlEdges(
            in bar: UINavigationBar,
            window: UIWindow,
            barFrame: CGRect,
            usableMaxX: CGFloat?
        ) -> (leadingMaxX: CGFloat?, trailingMinX: CGFloat?) {
            guard bar.window === window else { return (nil, nil) }
            var controlFrames: [CGRect] = []
            func visit(_ view: UIView) {
                for subview in view.subviews where !subview.isHidden && subview.alpha > 0.01 {
                    if subview is UIControl || isToolbarHostedView(subview) {
                        let frame = subview.convert(subview.bounds, to: window)
                        controlFrames.append(frame)
                        continue
                    }
                    visit(subview)
                }
            }
            visit(bar)
            return NavigationBarBand.controlEdges(
                barFrame: barFrame, usableMaxX: usableMaxX, controlFrames: controlFrames)
        }

        private func enclosingBar(in window: UIWindow) -> UINavigationBar? {
            let centerX = convert(CGPoint(x: bounds.midX, y: bounds.minY), to: window).x
            func coversColumn(_ bar: UINavigationBar) -> Bool {
                let frame = bar.convert(bar.bounds, to: window)
                return bar.window === window && !bar.isHidden && bar.alpha > 0 && frame.intersects(window.bounds)
                    && frame.minX <= centerX && centerX <= frame.maxX
            }
            if let measuredBar, coversColumn(measuredBar) { return measuredBar }
            var responder: UIResponder? = self
            while let current = responder {
                if let controller = current as? UIViewController {
                    let navigation = (controller as? UINavigationController) ?? controller.navigationController
                    if let navigation, !navigation.isNavigationBarHidden, coversColumn(navigation.navigationBar) {
                        return navigation.navigationBar
                    }
                }
                responder = current.next
            }

            // A SwiftUI stack can host the UIKit bar beside the detail, outside
            // the reader's controller chain. Search the nearest shared ancestor first.
            func bar(in view: UIView) -> UINavigationBar? {
                guard !view.isHidden, view.alpha > 0 else { return nil }
                if let candidate = view as? UINavigationBar {
                    return coversColumn(candidate) ? candidate : nil
                }
                for child in view.subviews.reversed() {
                    if let match = bar(in: child) { return match }
                }
                return nil
            }
            var branch: UIView = self
            while let parent = branch.superview, parent !== window {
                for sibling in parent.subviews.reversed() where sibling !== branch {
                    if let match = bar(in: sibling) { return match }
                }
                branch = parent
            }
            return nil
        }
    }
}
