import SwiftUI
import UIKit

/// The face Chat's conversation is set in. Code, paths and diffs stay
/// monospaced whatever the choice: their columns are measured in it.
enum ChatFontOption: String, CaseIterable, Identifiable, Sendable {
    case system
    case rounded
    case serif
    case monospaced

    var id: Self { self }

    var title: String {
        switch self {
        case .system: String(localized: "System")
        case .rounded: String(localized: "Rounded")
        case .serif: String(localized: "Serif")
        case .monospaced: String(localized: "Monospaced")
        }
    }

    var design: Font.Design {
        switch self {
        case .system: .default
        case .rounded: .rounded
        case .serif: .serif
        case .monospaced: .monospaced
        }
    }
}

/// The same defaults entry holds the app's Chat percentage and older Dynamic Type offsets.
enum ChatTextSettings {
    static let sizeOffsetKey = "chat.text-size-offset"
    static let fontKey = "chat.font"
    static let useTerminalFontKey = "chat.use-terminal-font"

    static let percentRange = 70...160
    static let defaultPercent = 100

    static func percent(stored: Int) -> Int {
        if sizeOffsetRange.contains(stored) {
            let previous = size(system: .large, offset: stored)
            return Int((100 * bodyPointSize(at: previous) / bodyPointSize(at: .large)).rounded())
        }
        return min(max(stored, percentRange.lowerBound), percentRange.upperBound)
    }

    static func points(for style: UIFont.TextStyle, size: DynamicTypeSize, percent: Int) -> CGFloat {
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(size))
        return UIFont.preferredFont(forTextStyle: style, compatibleWith: traits).pointSize * (CGFloat(percent) / 100)
    }

    /// Two steps below the system, body 15 pt at the default Large: the
    /// conversation is dense reading, and one step barely shows.
    static let defaultSizeOffset = -2
    static let sizeOffsetRange = -3...3

    /// The system's size moved by `offset` steps, held within Dynamic Type.
    static func size(system: DynamicTypeSize, offset: Int) -> DynamicTypeSize {
        let sizes = DynamicTypeSize.allCases
        let current = sizes.firstIndex(of: system) ?? sizes.startIndex
        let clampedOffset = min(max(offset, sizeOffsetRange.lowerBound), sizeOffsetRange.upperBound)
        let index = min(max(current + clampedOffset, sizes.startIndex), sizes.index(before: sizes.endIndex))
        return sizes[index]
    }

    /// The body text's size at `size`, as Settings shows it.
    static func bodyPointSize(at size: DynamicTypeSize) -> CGFloat {
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(size))
        return UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits).pointSize
    }
}

enum AgentDisplayDensity: String, CaseIterable, Sendable {
    case comfortable, compact
    static let key = "agent.display-density"
    static let defaultValue: Self = .compact
    var toolHeight: CGFloat { self == .compact ? 28 : 36 }
    /// The least height of a tool row. Comfortable draws one that opens as a 44 pt
    /// touch target. Compact draws it at its content, one line, and routes the
    /// touches in the gaps beside it to it (`ChatTimelineController.gapTapTarget`);
    /// a row that does not open is 28 pt.
    func toolRowHeight(hasAction: Bool) -> CGFloat {
        guard hasAction else { return toolHeight }
        return self == .compact ? 0 : Self.controlHeight
    }
    func showsStatus(typing: Bool, revealed: Bool) -> Bool {
        self == .compact ? revealed : !typing
    }

    var bubbleHorizontal: CGFloat { self == .compact ? 12 : 14 }
    var bubbleVertical: CGFloat { self == .compact ? 8 : 10 }
    var codeInset: CGFloat { self == .compact ? 8 : 10 }

    /// The gap above a row. Compact keeps 6 pt within a turn and 10 pt between
    /// turns at 100 %, and follows the Chat text size from there, less `slack`:
    /// the blank room a neighbouring tap-target row already has above and below
    /// its line. Comfortable keeps the builder's own.
    func timelineGap(_ usual: CGFloat, startsTurn: Bool = false, percent: Int = 100, slack: CGFloat = 0) -> CGFloat {
        guard self == .compact, usual > 0 else { return usual }
        let base: CGFloat = startsTurn || usual >= 20 ? 10 : 6
        return max(0, base * CGFloat(percent) / 100 - slack)
    }

    /// How much blank room a tool row has above and below its line of Chat text:
    /// its height, 44 pt for a tap target and 28 pt for a plain row, around a line
    /// that grows with the text size. The gap beside such a row is counted from
    /// the line, so this comes off it.
    func toolRowSlack(_ kind: ChatToolRowKind?, percent: Int) -> CGFloat {
        guard self == .compact, let kind else { return 0 }
        let height = toolRowHeight(hasAction: kind == .actionable)
        return max(0, (height - ChatTextMetrics.standard.lineHeight * CGFloat(percent) / 100) / 2)
    }

    var title: String { self == .compact ? String(localized: "Compact") : String(localized: "Comfortable") }
    var outerInset: CGFloat { self == .compact ? 1 : 2 }
    var rowInset: CGFloat { self == .compact ? 2 : 2 }
    var inputBottomInset: CGFloat { self == .compact ? 6 : 7 }
    var horizontalInset: CGFloat { self == .compact ? 4 : 6 }
    var spacing: CGFloat { self == .compact ? 2 : 4 }
    var editorVerticalInset: CGFloat { 10 }

    /// The container already reserves the home indicator's area below the card.
    func cardBottomInset(keyboardVisible: Bool) -> CGFloat { keyboardVisible ? outerInset : 0 }

    static let controlHeight: CGFloat = 44

    func composerHeight(editor: CGFloat, switcher: CGFloat) -> CGFloat {
        max(Self.controlHeight, editor) + max(Self.controlHeight, switcher) + 2 * outerInset + rowInset + inputBottomInset
    }
}

struct ChatDensityTrait: UITraitDefinition {
    static let defaultValue = AgentDisplayDensity.defaultValue
    static let identifier = AppIdentity.qualified("chat-display-density")
}

private struct ChatDensityKey: EnvironmentKey, UITraitBridgedEnvironmentKey {
    static let defaultValue = AgentDisplayDensity.defaultValue
    static func read(from traitCollection: UITraitCollection) -> AgentDisplayDensity { traitCollection[ChatDensityTrait.self] }
    static func write(to mutableTraits: inout UIMutableTraits, value: AgentDisplayDensity) { mutableTraits[ChatDensityTrait.self] = value }
}

struct ChatPercentTrait: UITraitDefinition {
    static let defaultValue = 100
    static let identifier = AppIdentity.qualified("chat-text-percent")
}

private struct ChatPercentKey: EnvironmentKey, UITraitBridgedEnvironmentKey {
    static let defaultValue = 100
    static func read(from traitCollection: UITraitCollection) -> Int { traitCollection[ChatPercentTrait.self] }
    static func write(to mutableTraits: inout UIMutableTraits, value: Int) { mutableTraits[ChatPercentTrait.self] = value }
}

extension EnvironmentValues {
    var agentDisplayDensity: AgentDisplayDensity {
        get { self[ChatDensityKey.self] }
        set { self[ChatDensityKey.self] = newValue }
    }

    var chatTextPercent: Int {
        get { self[ChatPercentKey.self] }
        set { self[ChatPercentKey.self] = newValue }
    }
    @Entry var openAgentDisplay: (@MainActor () -> Void)? = nil
    @Entry var openFullAgentSettings: (@MainActor () -> Void)? = nil
}

/// Only Chat's mounted reading surface supplies a reading style. Other Markdown
/// consumers and the composer retain their own semantic fonts.
enum ChatReadingStyle: Hashable, Sendable {
    case inherited
    case proportional
    case terminal(TerminalFontOption, points: Int)

    func uiFont(for style: UIFont.TextStyle, traits: UITraitCollection, percent: Int) -> UIFont {
        let preferred = UIFont.preferredFont(forTextStyle: style, compatibleWith: traits)
        let scale = CGFloat(percent) / 100
        if case .terminal(let face, let points) = self {
            let defaultTraits = UITraitCollection(preferredContentSizeCategory: .large)
            let relative = UIFont.preferredFont(forTextStyle: style, compatibleWith: defaultTraits).pointSize / 17
            let pointSize = UIFontMetrics(forTextStyle: style).scaledValue(for: CGFloat(points) * relative, compatibleWith: traits) * scale
            let family = face.familyName ?? "JetBrains Mono"
            let descriptor = UIFontDescriptor(fontAttributes: [.family: family])
            return UIFont(descriptor: descriptor, size: pointSize)
        }
        let font = self == .proportional && style == .body
            ? UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: traits) : preferred
        return font.withSize(font.pointSize * scale)
    }
}

struct ChatReadingTrait: UITraitDefinition {
    static let defaultValue = ChatReadingStyle.inherited
    static let identifier = AppIdentity.qualified("chat-reading-style")
}

private struct ChatReadingKey: EnvironmentKey, UITraitBridgedEnvironmentKey {
    static let defaultValue = ChatReadingStyle.inherited
    static func read(from traits: UITraitCollection) -> ChatReadingStyle { traits[ChatReadingTrait.self] }
    static func write(to traits: inout UIMutableTraits, value: ChatReadingStyle) { traits[ChatReadingTrait.self] = value }
}

extension EnvironmentValues {
    var chatReadingStyle: ChatReadingStyle {
        get { self[ChatReadingKey.self] }
        set { self[ChatReadingKey.self] = newValue }
    }

    var chatFonts: ChatSemanticFonts {
        ChatSemanticFonts(size: dynamicTypeSize, percent: chatTextPercent, reading: chatReadingStyle)
    }
}

struct ChatSemanticFonts {
    let size: DynamicTypeSize
    let percent: Int
    var reading: ChatReadingStyle = .inherited

    func font(_ style: Font.TextStyle, _ uiStyle: UIFont.TextStyle) -> Font {
        if case .terminal = reading {
            let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(size))
            return Font(reading.uiFont(for: uiStyle, traits: traits, percent: percent))
        }
        let base = Font.system(style)
        if percent == 100 { return base }
        if #available(iOS 26.0, *) { return base.scaled(by: CGFloat(percent) / 100) }
        let points = ChatTextSettings.points(for: uiStyle, size: size, percent: percent)
        return .system(size: points, weight: style == .headline ? .semibold : .regular)
    }

    var body: Font { reading == .proportional ? font(.subheadline, .subheadline) : font(.body, .body) }

    var inlineCode: Font {
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(size))
        let body = reading.uiFont(for: .body, traits: traits, percent: percent)
        if case .terminal = reading { return Font(body.withSize(body.pointSize * 0.9)) }
        return Font(UIFont.monospacedSystemFont(ofSize: body.pointSize * 0.9, weight: .regular))
    }
    var callout: Font { font(.callout, .callout) }
    var headline: Font { font(.headline, .headline) }
    var subheadline: Font { font(.subheadline, .subheadline) }
    var footnote: Font { font(.footnote, .footnote) }
    var caption: Font { font(.caption, .caption1) }
    var caption2: Font { font(.caption2, .caption2) }
    var title2: Font { font(.title2, .title2) }
    var title3: Font { font(.title3, .title3) }
}

/// Chat's font as a UIKit trait, so the timeline's hosted cells read it
/// from their trait collection, like the text size, and a change reaches
/// every cell and re-measures it on the same path.
struct ChatFontTrait: UITraitDefinition {
    static let defaultValue = ChatFontOption.system
    static let identifier = AppIdentity.qualified("chat-font")
    static let name = "ChatFont"
}

extension UITraitCollection {
    var chatFont: ChatFontOption { self[ChatFontTrait.self] }
}

extension UIMutableTraits {
    var chatFont: ChatFontOption {
        get { self[ChatFontTrait.self] }
        set { self[ChatFontTrait.self] = newValue }
    }
}

private struct ChatFontEnvironmentKey: EnvironmentKey, UITraitBridgedEnvironmentKey {
    static let defaultValue = ChatFontOption.system

    static func read(from traitCollection: UITraitCollection) -> ChatFontOption {
        traitCollection.chatFont
    }

    static func write(to mutableTraits: inout UIMutableTraits, value: ChatFontOption) {
        mutableTraits.chatFont = value
    }
}

extension EnvironmentValues {
    var chatFont: ChatFontOption {
        get { self[ChatFontEnvironmentKey.self] }
        set { self[ChatFontEnvironmentKey.self] = newValue }
    }
}

/// Sets Chat's font on its content, from the environment the timeline's
/// cells bridge from their traits, or the monospaced design for code.
struct ChatFontDesign: ViewModifier {
    var isCode = false
    @Environment(\.chatFont) private var font
    @Environment(\.chatReadingStyle) private var reading

    @ViewBuilder func body(content: Content) -> some View {
        if case .terminal = reading { content }
        else { content.fontDesign(isCode ? .monospaced : font.design) }
    }
}
