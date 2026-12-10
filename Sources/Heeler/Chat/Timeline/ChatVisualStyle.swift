import SwiftUI
import UIKit

/// Visual design system for Kevin's Chat view only: deep Emerald OLED dark
/// surfaces paired with Warm Obsidian amber, violet, and rose accents, plus
/// adaptive light-mode counterparts.
///
/// Scoped exclusively to Chat (`AgentChatSurfaceView`, `ChatRowView`,
/// `ChatMarkdownView`, `ChatFileDiffView`, `ChatTerminalBlock`,
/// `BlockedCardView`, and Chat-mode `AgentComposerView`) so the rest of the
/// app keeps its existing styling untouched.
enum ChatVisualStyle {
    // MARK: - Core Palette Helpers

    static func adaptive(
        light: UInt32, lightAlpha: CGFloat = 1,
        dark: UInt32, darkAlpha: CGFloat = 1
    ) -> UIColor {
        UIColor { traits in
            let isDark = traits.userInterfaceStyle == .dark
            let rgb = isDark ? dark : light
            return UIColor(
                red: CGFloat((rgb >> 16) & 0xFF) / 255,
                green: CGFloat((rgb >> 8) & 0xFF) / 255,
                blue: CGFloat(rgb & 0xFF) / 255,
                alpha: isDark ? darkAlpha : lightAlpha)
        }
    }

    static func hex(_ rgb: UInt32, alpha: CGFloat = 1) -> UIColor {
        UIColor(
            red: CGFloat((rgb >> 16) & 0xFF) / 255,
            green: CGFloat((rgb >> 8) & 0xFF) / 255,
            blue: CGFloat(rgb & 0xFF) / 255,
            alpha: alpha)
    }

    // MARK: - Surfaces & Borders

    /// Deep OLED carbon canvas (#0D0D0F dark, warm editorial #F7F6F3 light).
    static let canvasUIColor = adaptive(light: 0xF7F6F3, dark: 0x0D0D0F)
    static let canvas = Color(uiColor: canvasUIColor)

    /// Elevated surface for cards, tool pills, and code blocks.
    static let surfaceElevatedUIColor = adaptive(light: 0xFFFFFF, dark: 0x161619)
    static let surfaceElevated = Color(uiColor: surfaceElevatedUIColor)

    /// User prompt bubble: Warm Obsidian charcoal (#232529 dark) with crisp hairline border.
    static let userBubbleFill = Color(uiColor: adaptive(light: 0xFFFFFF, dark: 0x232529))
    static let userBubbleBorder = Color(uiColor: adaptive(light: 0xE2DFD9, dark: 0x323236))

    /// Grouped tool row & tool summary pill.
    static let toolSurface = Color(uiColor: adaptive(light: 0xF0EFEA, dark: 0x1A1A1E))
    static let toolBorder = Color(uiColor: adaptive(light: 0xE1DFD8, dark: 0x282A2E))
    static let toolInk = Color(uiColor: adaptive(light: 0x3F3F46, dark: 0xC4C4CA))

    /// Fenced code block card & header bar.
    static let codeCardBackgroundUIColor = adaptive(light: 0xF8F7F4, dark: 0x161619)
    static let codeCardBackground = Color(uiColor: codeCardBackgroundUIColor)
    static let codeHeaderBackgroundUIColor = adaptive(light: 0xEFECE6, dark: 0x121214)
    static let codeHeaderBackground = Color(uiColor: codeHeaderBackgroundUIColor)
    static let codeBorderUIColor = adaptive(light: 0xDFDDD7, dark: 0x29292C)
    static let codeBorder = Color(uiColor: codeBorderUIColor)

    /// Inline code chip inside assistant prose (Warm Obsidian amber ink on dark pill).
    static let inlineCodeInkUIColor = adaptive(light: 0x9A5B13, dark: 0xDCAE6C)
    static let inlineCodeInk = Color(uiColor: inlineCodeInkUIColor)
    static let inlineCodeBackgroundUIColor = adaptive(light: 0xEEECE7, dark: 0x1D1D21)
    static let inlineCodeBackground = Color(uiColor: inlineCodeBackgroundUIColor)

    /// Inset diff card chrome.
    static let diffCardBackgroundUIColor = adaptive(light: 0xFAF9F6, dark: 0x141416)
    static let diffCardBackground = Color(uiColor: diffCardBackgroundUIColor)
    static let diffHeaderBackground = Color(uiColor: adaptive(light: 0xF1EFE9, dark: 0x1B1B1E))
    static let diffBorder = Color(uiColor: adaptive(light: 0xDFDDD7, dark: 0x29292C))

    /// Subtle structural divider line.
    static let dividerLine = Color(uiColor: adaptive(light: 0xDFDDD7, dark: 0x2B2B30))
    static let reasoningRail = Color(uiColor: adaptive(light: 0xD4D1C9, dark: 0x2E2E34))

    /// Deep inset terminal / command preview block inside Chat & approval cards.
    static let terminalBlockBackground = Color(uiColor: hex(0x121214))
    static let terminalBlockBorder = Color(uiColor: hex(0x2B2B30))
    static let terminalPromptGlyph = Color(uiColor: hex(0x00E976))

    // MARK: - Semantic Accents (Emerald OLED + Warm Obsidian)

    /// Primary vibrant emerald (send CTA, active status dot, shell prompt `$`).
    static let emeraldUIColor = adaptive(light: 0x0A8A4B, dark: 0x00E976)
    static let emerald = Color(uiColor: emeraldUIColor)
    static let emeraldOnAccent = Color(uiColor: adaptive(light: 0xFFFFFF, dark: 0x04140B))

    /// Soft emerald ink for `+N` diff stats and completed status pills.
    static let diffAddedInk = Color(uiColor: adaptive(light: 0x157A42, dark: 0x46E873))
    /// Warm Obsidian rose ink for `-N` diff stats and error badges.
    static let diffRemovedInk = Color(uiColor: adaptive(light: 0xC43642, dark: 0xE06C75))

    /// Emerald OLED translucent pill (`✓ Done` & `Yes` approval CTA).
    static let emeraldPillFill = Color(uiColor: adaptive(light: 0xE7F6EE, dark: 0x1D402C))
    static let emeraldPillBorder = Color(uiColor: adaptive(light: 0xB5E1C8, dark: 0x29583B))
    static let emeraldPillInkUIColor = adaptive(light: 0x146C3B, dark: 0x43C176)
    static let emeraldPillInk = Color(uiColor: emeraldPillInkUIColor)

    /// Warm Obsidian violet accents (tool-group icon badge & compacted divider mark).
    static let violetBadgeFill = Color(uiColor: adaptive(light: 0x623EB8, dark: 0x6D46C4))
    static let violetBadgeInk = Color(uiColor: adaptive(light: 0xFFFFFF, dark: 0xD6C4F3))
    static let violetSoftFill = Color(uiColor: adaptive(light: 0x623EB8, lightAlpha: 0.14, dark: 0x6D46C4, darkAlpha: 0.22))

    /// Warm Obsidian amber/gold accent (warnings, waiting badges, inline code).
    static let amberInk = Color(uiColor: adaptive(light: 0xA6620C, dark: 0xE5B567))
    static let amberPillFill = Color(uiColor: adaptive(light: 0xFEF6E7, dark: 0x2C2314))
    static let amberPillBorder = Color(uiColor: adaptive(light: 0xF0D6A8, dark: 0x4E3D1E))

    /// Warm rose pill (failed exit code / destructive action).
    static let rosePillFill = Color(uiColor: adaptive(light: 0xFDF0EF, dark: 0x2C181C))
    static let rosePillBorder = Color(uiColor: adaptive(light: 0xF2C6C2, dark: 0x522931))

    /// Emerald OLED cyan accent (types / slash commands).
    static let cyanInk = Color(uiColor: adaptive(light: 0x0B748A, dark: 0x17D3E8))

    /// Muted / secondary metadata inks tuned for high legibility on #0D0D0F.
    static let mutedInkUIColor = adaptive(light: 0x66666E, dark: 0x8C8C94)
    static let mutedInk = Color(uiColor: mutedInkUIColor)
    static let dimInkUIColor = adaptive(light: 0x8A8A92, dark: 0x707078)
    static let dimInk = Color(uiColor: dimInkUIColor)

    // MARK: - Approval / Blocked Card Chrome

    static let approvalCardBackground = Color(uiColor: adaptive(light: 0xFFFFFF, dark: 0x1D1D21))
    static let approvalCardBorder = Color(uiColor: adaptive(light: 0xDCD9D2, dark: 0x343439))
    static let approvalSecondaryFill = Color(uiColor: adaptive(light: 0xF2F1EC, dark: 0x18181B))
    static let approvalSecondaryBorder = Color(uiColor: adaptive(light: 0xDAD7D0, dark: 0x313136))
    static let approvalOptionSurface = Color(uiColor: adaptive(light: 0xF5F4F0, dark: 0x161619))

    // MARK: - Chat Composer Capsule (Chat mode only)

    static let composerPillFill = Color(uiColor: adaptive(light: 0xFFFFFF, dark: 0x1C1C1F))
    static let composerPillBorder = Color(uiColor: adaptive(light: 0xDAD7D0, dark: 0x343438))
    static let composerPlaceholder = Color(uiColor: adaptive(light: 0x8E8E96, dark: 0x8A8A92))

    // MARK: - Shapes

    /// Emerald OLED asymmetric bubble shape (subtle 5pt bottom-trailing anchor).
    static let userBubbleShape = UnevenRoundedRectangle(
        topLeadingRadius: 18,
        bottomLeadingRadius: 18,
        bottomTrailingRadius: 5,
        topTrailingRadius: 18,
        style: .continuous)

    // MARK: - Syntax Highlighting (Emerald OLED + Warm Obsidian)

    static let syntaxKeywordUIColor = adaptive(light: 0x6D28D9, dark: 0xB78BFA)
    static let syntaxTypeUIColor = adaptive(light: 0x0B748A, dark: 0x17D3E8)
    static let syntaxStringUIColor = adaptive(light: 0x157A42, dark: 0x81CA93)
    static let syntaxNumberUIColor = adaptive(light: 0xB45309, dark: 0xFEBC2E)
    static let syntaxAttributeUIColor = adaptive(light: 0x9A5B13, dark: 0xDCAE6C)
    static let syntaxDiffAddedUIColor = adaptive(light: 0x157A42, dark: 0x46E873)
    static let syntaxDiffRemovedUIColor = adaptive(light: 0xC43642, dark: 0xE06C75)

    // MARK: - Chat-Scoped ThemeColors & DiffSurface

    /// Produces a Chat-only `ThemeColors` for `colorScheme` carrying Emerald OLED's
    /// `#0D0D0F` canvas, Warm Obsidian inline code amber, and custom intra-line diff
    /// surface washes without modifying any other tab or terminal screen.
    static func themeColors(for colorScheme: ColorScheme) -> ThemeColors {
        let style: UIUserInterfaceStyle = colorScheme == .dark ? .dark : .light
        let traits = UITraitCollection(userInterfaceStyle: style)
        return ThemeColors(
            colorScheme: colorScheme,
            background: Color(uiColor: canvasUIColor.resolvedColor(with: traits)),
            raised: Color(uiColor: surfaceElevatedUIColor.resolvedColor(with: traits)),
            diffSurface: diffSurface(for: style),
            inlineCode: Color(uiColor: inlineCodeInkUIColor.resolvedColor(with: traits)))
    }

    static func diffSurface(for style: UIUserInterfaceStyle) -> DiffSurface {
        let isDark = style == .dark
        let bg = isDark ? hex(0x141416) : hex(0xFAF9F6)
        let hunk = isDark ? hex(0x183022) : hex(0xEAF5EE)
        let secondary = isDark ? hex(0x689B77) : hex(0x2F6E4A)
        let contextNum = isDark ? hex(0x707078) : hex(0x888890)
        let codeInk = isDark ? hex(0xDCE0E6) : hex(0x1E1E22)

        let standard = DiffPalette(
            added: DiffPalette.Change(
                ink: isDark ? hex(0x81CA93) : hex(0x157A42),
                line: isDark ? hex(0x173122) : hex(0xEDF8F2),
                gutter: isDark ? hex(0x13291C) : hex(0xDDF2E6),
                word: isDark ? hex(0x204D33) : hex(0xC5EBD7)),
            removed: DiffPalette.Change(
                ink: isDark ? hex(0xCF838B) : hex(0xB53232),
                line: isDark ? hex(0x361F23) : hex(0xFDF0EF),
                gutter: isDark ? hex(0x2D191D) : hex(0xF8DFDD),
                word: isDark ? hex(0x572B33) : hex(0xF8D2CE)),
            background: bg,
            code: codeInk,
            contextNumber: contextNum)

        let differentiating = DiffPalette.blueMauve.themed(
            on: bg,
            secondaryText: contextNum,
            style: style)

        return DiffSurface(
            background: bg,
            hunkBand: hunk,
            secondaryText: secondary,
            themeStyle: style,
            themedPalettes: DiffSurface.ThemedPalettes(
                standard: standard,
                differentiating: differentiating))
    }

    // MARK: - Tool Badge Color Mapping

    /// Returns a subtle badge fill + glyph ink for tool group / tool call icons,
    /// blending Warm Obsidian's violet icon badges with Emerald OLED accents.
    static func toolBadgeColors(for kind: ChatToolActivity.Kind) -> (fill: Color, ink: Color) {
        switch kind {
        case .search, .listing, .fileRead:
            (violetBadgeFill, violetBadgeInk)
        case .fileEdit, .fileWrite:
            (emeraldPillFill, emeraldPillInk)
        case .command:
            (Color(uiColor: adaptive(light: 0xE6E4DE, dark: 0x25252A)), emerald)
        case .web, .mcp:
            (Color(uiColor: adaptive(light: 0xE4F3F7, dark: 0x162930)), cyanInk)
        case .agent, .todo:
            (violetSoftFill, violetBadgeInk)
        case .question:
            (amberPillFill, amberInk)
        case .image, .other:
            (Color(uiColor: adaptive(light: 0xE8E6E0, dark: 0x242429)), mutedInk)
        }
    }
}
