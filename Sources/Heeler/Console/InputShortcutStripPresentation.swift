import CoreGraphics
import Foundation

/// One control on Direct Input's shortcut strip. Views project this; they do
/// not decide which keys belong on the strip.
enum InputShortcutStripItem: Hashable, Sendable {
    case keyboard
    case modifier(TerminalKeyModifiers)
    case key(AgentQuickKey)
    case paste
    case more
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

    let usesRoundKeys: Bool

    /// Keys that scroll horizontally.
    let leadingItems: [InputShortcutStripItem]
    /// Only the Shell keeps Enter pinned at the trailing edge.
    let trailingItems: [InputShortcutStripItem]

    var items: [InputShortcutStripItem] { leadingItems + trailingItems }

    private static let navigation: [InputShortcutStripItem] = [
        .key(.shiftTab), .key(.up), .key(.down), .key(.left), .key(.right),
        .key(.backspace), .key(.shiftEnter), .key(.enter)
    ]

    private static let agentKeys: [InputShortcutStripItem] = [
        .keyboard, .modifier(.control), .modifier(.option), .modifier(.command),
        .modifier(.shift), .paste, .key(.tab), .key(.escape)
    ] + navigation

    static let shellTerminalItems: [InputShortcutStripItem] = [.key(.escape), .key(.tab)] + navigation

    init(surface: Surface = .directInput) {
        usesRoundKeys = surface != .shellTerminal
        switch surface {
        case .directInput, .agentComposer:
            leadingItems = Self.agentKeys + (surface == .directInput ? [.more] : [])
            trailingItems = []
        case .shellTerminal:
            leadingItems = Array(Self.shellTerminalItems.dropLast())
            trailingItems = Array(Self.shellTerminalItems.suffix(1))
        }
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
        case .keyboard, .modifier:
            shortcutRowHeight
        case .paste:
            pasteVisualWidth
        case .more:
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
