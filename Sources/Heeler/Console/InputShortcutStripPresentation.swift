import SwiftUI

/// One control on Direct Input's shortcut strip. Views project this; they do
/// not decide which keys belong on the strip.
enum InputShortcutStripItem: Hashable, Sendable {
    case modifier(TerminalKeyModifiers)
    case key(AgentQuickKey)
    case paste
    case more
    case edit
}

extension InputShortcutStripItem {
    var name: String {
        switch self {
        case .key(let key): key.accessibilityLabel
        case .paste: String(localized: "Paste")
        case .more: String(localized: "More")
        case .edit: String(localized: "Edit Keys")
        case .modifier(.control): String(localized: "Control")
        case .modifier(.option): String(localized: "Option")
        case .modifier(.command): String(localized: "Command")
        case .modifier: String(localized: "Shift")
        }
    }

    @ViewBuilder var legend: some View {
        if let symbol {
            Image(systemName: symbol)
        } else if case .key(.shiftTab) = self {
            Text(verbatim: "⇧⇥")
        } else if case .key(.shiftEnter) = self {
            Text(verbatim: "⇧↩")
        } else if case .key(let key) = self, let title = key.title {
            Text(verbatim: title)
        }
    }

    private var symbol: String? {
        switch self {
        case .paste: "clipboard"
        case .more: "ellipsis"
        case .edit: "slider.horizontal.3"
        case .modifier(.control): "control"
        case .modifier(.option): "option"
        case .modifier(.command): "command"
        case .modifier: "shift"
        case .key(.enter): "return"
        case .key(.escape): "escape"
        case .key(.tab): "arrow.right.to.line"
        case .key(.backspace): "delete.left"
        case .key(.forwardDelete): "delete.right"
        case .key(.home): "arrow.up.to.line"
        case .key(.end): "arrow.down.to.line"
        case .key(.pageUp): "chevron.up.2"
        case .key(.pageDown): "chevron.down.2"
        case .key(.insert): "text.insert"
        case .key(.character(" ")): "space"
        case .key(let key): key.systemImageName
        }
    }
}

/// Agents scroll all keys in a single row. The Shell also keeps Enter pinned.
struct InputShortcutStripPresentation: Equatable, Sendable {
    enum SizeClass: Equatable, Sendable, CaseIterable {
        case compact
        case regular
    }

    /// Which input chrome hosts the strip.
    enum Surface: Equatable, Sendable, CaseIterable {
        /// Agent detail's Direct Input: the strip carries Paste and More.
        case directInput
        case agentComposer
        /// The Shell Terminal: its input row, directly below, already has
        /// Paste and More, so the strip carries keys only.
        case shellTerminal
    }

    /// Keys that scroll horizontally.
    let leadingItems: [InputShortcutStripItem]
    /// Only the Shell keeps Enter pinned at the trailing edge.
    let trailingItems: [InputShortcutStripItem]

    var items: [InputShortcutStripItem] { leadingItems + trailingItems }

    private static let navigation: [InputShortcutStripItem] = [
        .key(.shiftTab), .key(.up), .key(.down), .key(.left), .key(.right),
        .key(.backspace), .key(.shiftEnter), .key(.enter)
    ]

    static let shellTerminalItems: [InputShortcutStripItem] = [.key(.escape), .key(.tab)] + navigation

    init(surface: Surface = .directInput, keys: TerminalKeyConfiguration = .init()) {
        switch surface {
        case .directInput, .agentComposer:
            leadingItems = keys.items + (surface == .directInput ? [.more] : [])
            trailingItems = []
        case .shellTerminal:
            leadingItems = Array(Self.shellTerminalItems.dropLast())
            trailingItems = Array(Self.shellTerminalItems.suffix(1))
        }
    }
}

enum CustomKeyboardHeight: String, CaseIterable, Sendable {
    case compact, standard, tall

    var title: String {
        switch self {
        case .compact: String(localized: "Compact")
        case .standard: String(localized: "Standard")
        case .tall: String(localized: "Tall")
        }
    }

    func points(measured: CGFloat, windowHeight: CGFloat?) -> CGFloat {
        switch self {
        case .standard: return measured
        case .compact: return min(measured, max(132, measured - 60))
        case .tall:
            let limit = windowHeight.map { max(measured, $0 - 150) } ?? measured + 88
            return min(measured + 88, limit)
        }
    }
}

/// Where the quick keys sit: a row above the switcher, or a column along the terminal's right edge.
enum QuickKeyPlacement: String, CaseIterable, Sendable {
    case bottom, rightEdge

    var title: String {
        switch self {
        case .bottom: String(localized: "Bottom")
        case .rightEdge: String(localized: "Right edge")
        }
    }
}

enum CustomKeyboardPage { case agent, terminal }

enum CustomKeyboardRow: String, CaseIterable, Sendable {
    case agentEditing, agentNavigation, agentAnswer
    case utility, numbers, upperLetters, homeLetters, lowerLetters, spaceAndModifiers

    var page: CustomKeyboardPage {
        switch self {
        case .agentEditing, .agentNavigation, .agentAnswer: .agent
        default: .terminal
        }
    }

    var title: String {
        switch self {
        case .agentEditing: String(localized: "Esc, Tab, Backspace")
        case .agentNavigation: String(localized: "Left, Up, Right")
        case .agentAnswer: String(localized: "Shift-Tab, Down, Enter")
        case .utility: String(localized: "Navigation and F1–F6")
        case .numbers: String(localized: "Numbers and F7–F12")
        case .upperLetters: String(localized: "QWERTY row")
        case .homeLetters: String(localized: "Home letters")
        case .lowerLetters: String(localized: "Shift, letters, Backspace")
        case .spaceAndModifiers: String(localized: "Modifiers, Space, arrows, Enter")
        }
    }
}

enum KeyboardRowVisibility: String, CaseIterable, Sendable {
    case shown, hidden, toggle
    var title: String {
        switch self {
        case .shown: String(localized: "Shown")
        case .hidden: String(localized: "Hidden")
        case .toggle: String(localized: "Behind toggle")
        }
    }
}

/// Stable identifiers are the on-disk format. Keyboard, More and Edit are fixed controls.
struct TerminalKeyConfiguration: RawRepresentable, Equatable, Sendable {
    static let defaultsKey = "terminal.quick-keys"
    static func migrateShellRow(in defaults: UserDefaults) {
        guard defaults.object(forKey: defaultsKey) == nil,
              let saved = defaults.object(forKey: "shell-terminal.shortcut-row") as? Bool else { return }
        var keys = Self()
        keys.showsNativeRow = saved
        defaults.set(keys.rawValue, forKey: defaultsKey)
    }

    private typealias Entry = (id: String, item: InputShortcutStripItem)
    private static let defaults: [Entry] = [
        ("control", .modifier(.control)), ("option", .modifier(.option)),
        ("command", .modifier(.command)), ("shift", .modifier(.shift)), ("paste", .paste),
        ("tab", .key(.tab)), ("escape", .key(.escape)), ("shift-tab", .key(.shiftTab)),
        ("up", .key(.up)), ("down", .key(.down)), ("left", .key(.left)), ("right", .key(.right)),
        ("backspace", .key(.backspace)), ("shift-enter", .key(.shiftEnter)), ("enter", .key(.enter))
    ]
    private static let additional: [Entry] = [
        ("home", .key(.home)), ("end", .key(.end)), ("page-up", .key(.pageUp)), ("page-down", .key(.pageDown)),
        ("insert", .key(.insert)), ("delete-forward", .key(.forwardDelete)), ("space", .key(.character(" ")))
    ] + TerminalFunctionKey.allCases.map { ("f\($0.rawValue)", .key(.function($0))) }
    private static let catalog = defaults + additional
    static let available = catalog.map(\.item)
    private(set) var items: [InputShortcutStripItem]

    var showsNativeRow = true
    var showsCustomRow = false
    var navigationAtTopWhileTyping = true
    var keyboardHeight = CustomKeyboardHeight.standard
    var placement = QuickKeyPlacement.bottom
    private var rowVisibility: [CustomKeyboardRow: KeyboardRowVisibility] = [:]

    func showsKeyRow(custom: Bool) -> Bool { custom ? showsCustomRow : showsNativeRow }

    func showsBottomRow(custom: Bool) -> Bool { placement == .bottom && showsKeyRow(custom: custom) }

    func showsEdgeColumn(custom: Bool) -> Bool { placement == .rightEdge && showsKeyRow(custom: custom) }

    mutating func setKeyRow(_ shown: Bool, custom: Bool) {
        if custom { showsCustomRow = shown } else { showsNativeRow = shown }
    }

    mutating func hideKeyRow(after drag: CGSize, custom: Bool) {
        guard drag.height >= 18, drag.height > abs(drag.width) else { return }
        setKeyRow(false, custom: custom)
    }

    mutating func hideKeyColumn(after drag: CGSize, custom: Bool) {
        guard drag.width >= 26, drag.width > abs(drag.height) else { return }
        setKeyRow(false, custom: custom)
    }

    func visibility(of row: CustomKeyboardRow) -> KeyboardRowVisibility { rowVisibility[row] ?? .shown }

    mutating func setVisibility(_ visibility: KeyboardRowVisibility, of row: CustomKeyboardRow) {
        rowVisibility[row] = visibility == .shown ? nil : visibility
    }

    func visibleRows(in page: CustomKeyboardPage, expanded: Bool) -> [CustomKeyboardRow] {
        CustomKeyboardRow.allCases.filter { row in
            row.page == page && (visibility(of: row) == .shown || (expanded && visibility(of: row) == .toggle))
        }
    }

    func hasRowToggle(in page: CustomKeyboardPage) -> Bool {
        rowVisibility.contains { $0.key.page == page && $0.value == .toggle }
    }

    init() { items = Self.defaults.map(\.item) }

    init(rawValue: String) {
        items = []
        // The first section remains the original ordered shortcut IDs.
        let sections = rawValue.components(separatedBy: "|")
        for id in sections[0].split(separator: ",") {
            if let entry = Self.catalog.first(where: { $0.id == id }) { add(entry.item) }
        }
        for setting in sections.dropFirst() {
            switch setting {
            case "hideNative": showsNativeRow = false
            case "showCustom": showsCustomRow = true
            case "bottomNav": navigationAtTopWhileTyping = false
            default:
                let pair = setting.components(separatedBy: "=")
                guard pair.count == 2 else { continue }
                if pair[0] == "height", let height = CustomKeyboardHeight(rawValue: pair[1]) {
                    keyboardHeight = height
                } else if pair[0] == "placement", let placement = QuickKeyPlacement(rawValue: pair[1]) {
                    self.placement = placement
                } else if let row = CustomKeyboardRow(rawValue: pair[0]), let mode = KeyboardRowVisibility(rawValue: pair[1]) {
                    setVisibility(mode, of: row)
                }
            }
        }
    }

    var rawValue: String {
        let ids = items.compactMap { item in Self.catalog.first { $0.item == item }?.id }
        var sections = [ids.joined(separator: ",")]
        if !showsNativeRow { sections.append("hideNative") }
        if showsCustomRow { sections.append("showCustom") }
        if !navigationAtTopWhileTyping { sections.append("bottomNav") }
        if keyboardHeight != .standard { sections.append("height=" + keyboardHeight.rawValue) }
        if placement != .bottom { sections.append("placement=" + placement.rawValue) }
        for row in CustomKeyboardRow.allCases {
            if let value = rowVisibility[row] { sections.append(row.rawValue + "=" + value.rawValue) }
        }
        return sections.joined(separator: "|")
    }

    mutating func add(_ item: InputShortcutStripItem) {
        guard Self.available.contains(item), !items.contains(item) else { return }
        items.append(item)
    }
    mutating func remove(_ item: InputShortcutStripItem) { items.removeAll { $0 == item } }
    mutating func move(from offsets: IndexSet, to destination: Int) {
        items.move(fromOffsets: offsets, toOffset: destination)
    }
}

struct TerminalKeyMetrics: Equatable {
    let face: CGFloat
    let target: CGFloat
    let symbol: CGFloat
    let radius: CGFloat
    static let gap: CGFloat = 2

    init(percent: Int) {
        face = min(48, max(34, 40 * CGFloat(percent) / 100))
        target = max(44, face)
        symbol = face * 0.42
        radius = face * 0.2
    }

}

/// Named layout constants for the five input chromes. Raw pixel widths stay
/// here so the views do not embed magic numbers.
enum InputChromeLayout {
    /// Shortcut row and its key caps. Matches the pre-iPad compact height.
    static let shortcutRowHeight: CGFloat = 44

    static let compactEscapeTabWidth: CGFloat = 38
    static let compactShiftTabWidth: CGFloat = 46
    static let compactShiftEnterWidth: CGFloat = 54
    static let compactEnterWidth: CGFloat = 42
    static let compactArrowWidth: CGFloat = 30
    /// Backspace and other wide utility caps on the compact strip.
    static let compactWideKeyWidth: CGFloat = 72
    static let compactMoreWidth: CGFloat = compactArrowWidth
    /// `UIPasteControl` disables itself below this side length.
    static let pasteControlSide: CGFloat = 34
    /// Visual width after scaling the paste control down to the key-cap size.
    static let pasteVisualWidth: CGFloat = 30
    /// The Shell Terminal input row's paste control after scaling, so its
    /// glyph matches the row's 12-point symbols.
    static let shellPasteVisualSide: CGFloat = 26
    static let pinnedFadeWidth: CGFloat = 8

    /// Caps Agent and Skills keyboard wells and centers them in wider windows.
    /// The full Terminal keyboard adapts to the entire dock width separately.
    static let maxKeyboardContentWidth: CGFloat = 768

    /// Context-menu skill preview has no parent width. This is the card cap
    /// so a short description still reads as a card, not a 370 pt iPhone well.
    static let skillPreviewMaxWidth: CGFloat = 420

    static let shellAccessoryButtonWidth: CGFloat = 44
    /// Compact Text/Keys segmented control. Unchanged from the iPhone row.
    static let compactModePickerMaxWidth: CGFloat = 184
    /// Regular Text/Keys control. Grows for iPad but does not span the row.
    static let regularModePickerMaxWidth: CGFloat = 360

    /// Page-dot cluster on the Agent tools pager.
    static let keyboardPageIndicatorWidth: CGFloat = 15

    static func compactWidth(for key: AgentQuickKey) -> CGFloat {
        switch key {
        case .escape, .tab:
            compactEscapeTabWidth
        case .shiftTab:
            compactShiftTabWidth
        case .shiftEnter:
            compactShiftEnterWidth
        case .enter:
            compactEnterWidth
        case .left, .up, .down, .right:
            compactArrowWidth
        case .backspace, .home, .end, .pageUp, .pageDown,
            .insert, .forwardDelete, .function, .character:
            compactWideKeyWidth
        }
    }

    static func compactWidth(for item: InputShortcutStripItem) -> CGFloat {
        switch item {
        case .key(let key):
            compactWidth(for: key)
        case .modifier:
            shortcutRowHeight
        case .paste:
            pasteVisualWidth
        case .more, .edit:
            compactMoreWidth
        }
    }

    static func modePickerMaxWidth(
        for sizeClass: InputShortcutStripPresentation.SizeClass
    ) -> CGFloat {
        switch sizeClass {
        case .compact: compactModePickerMaxWidth
        case .regular: regularModePickerMaxWidth
        }
    }
}
