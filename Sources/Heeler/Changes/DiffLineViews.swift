import SwiftUI
import UIKit

/// One line beside its gutter: the line numbers on the gutter's wash, the
/// sign, and the code on the line's wash. A unified row shows both numbers;
/// a side-by-side cell shows its own side's.
struct DiffLineRow: View {
    let line: DiffLine
    let numbers: [Int?]
    let numberDigits: Int
    /// Space before the first line number, inside the gutter.
    let gutterLeading: CGFloat
    let wordChanges: [Range<Int>]
    /// Precomputed syntax highlight spans (UTF-16 offsets into `line.text`).
    var syntaxSpans: [ChatCodeSyntaxHighlighter.Span] = []
    /// A side-by-side cell stretches to its taller neighbour.
    var fillsHeight = false
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.diffSurface) private var surface
    @ScaledMetric(relativeTo: .caption2) private var digitWidth: CGFloat =
        DiffLayoutPolicy.defaultDigitWidth
    @ScaledMetric(relativeTo: .footnote) private var glyphWidth: CGFloat =
        DiffLayoutPolicy.defaultGlyphWidth

    var body: some View {
        let palette = DiffPalette.current(
            differentiatingWithoutColor: differentiateWithoutColor, on: surface)
        let ink = Color(uiColor: palette.ink(for: line.kind))
        let numberWidth = digitWidth * CGFloat(max(numberDigits, 1))
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: DiffLayoutPolicy.numberSpacing) {
                ForEach(Array(numbers.enumerated()), id: \.offset) { @Sendable _, number in
                    // The digit width is an estimate the font can exceed by
                    // a hair, which must not wrap a number onto two lines.
                    Text(verbatim: number.map(String.init) ?? "")
                        .font(.caption2.monospaced())
                        .fixedSize()
                        .frame(width: numberWidth, alignment: .trailing)
                }
            }
            .padding(.leading, gutterLeading)
            .padding(.trailing, DiffLayoutPolicy.numberSpacing)
            .foregroundStyle(ink)
            Text(verbatim: line.glyph)
                .font(.footnote.monospaced().weight(.semibold))
                .foregroundStyle(ink)
                .frame(width: glyphWidth)
            DiffCodeText(
                line: line,
                wordChanges: wordChanges,
                palette: palette,
                syntaxSpans: syntaxSpans,
                themeStyle: surface.themeStyle)
                .padding(.trailing, DiffLayoutPolicy.trailingPadding)
        }
        .padding(.vertical, 0.5)
        .frame(
            maxWidth: .infinity, maxHeight: fillsHeight ? .infinity : nil, alignment: .topLeading)
        .background(alignment: .leading) {
            HStack(spacing: 0) {
                Color(uiColor: palette.gutter(for: line.kind))
                    .frame(
                        width: DiffLayoutPolicy.gutterWidth(
                            leading: gutterLeading, numberWidth: numberWidth,
                            numbers: numbers.count))
                Color(uiColor: palette.background(for: line.kind))
            }
        }
    }
}

/// A line's leading whitespace, then its code, which wraps under its own
/// first character. The whitespace takes at most half the width, so deep
/// indentation in a narrow column or at a large text size still leaves the
/// code room; the whitespace draws nothing, so it may overlap the code.
struct DiffHangingIndentLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let code = subviews.last else { return .zero }
        let indent = indentWidth(of: subviews, within: proposal.width)
        let size = code.sizeThatFits(ProposedViewSize(width: proposal.width.map { max($0 - indent, 0) }, height: nil))
        return CGSize(width: indent + size.width, height: size.height)
    }

    func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) {
        guard let code = subviews.last else { return }
        let indent = indentWidth(of: subviews, within: bounds.width)
        if subviews.count > 1 {
            subviews[0].place(at: bounds.origin, proposal: .unspecified)
        }
        code.place(
            at: CGPoint(x: bounds.minX + indent, y: bounds.minY),
            proposal: ProposedViewSize(width: max(bounds.width - indent, 0), height: nil))
    }

    /// The whitespace's width: as written, but no more than half of
    /// `width`.
    static func indentWidth(_ written: CGFloat, within width: CGFloat?) -> CGFloat {
        guard let width, width.isFinite else { return written }
        return min(written, (width / 2).rounded(.down))
    }

    private func indentWidth(of subviews: Subviews, within width: CGFloat?) -> CGFloat {
        guard subviews.count > 1 else { return 0 }
        return Self.indentWidth(subviews[0].sizeThatFits(.unspecified).width, within: width)
    }
}

/// Bounded syntax highlighting helpers shared by Chat and Changes diff models
/// and row renderers. Tokenization runs off `@MainActor` inside diff builders.
enum DiffSyntaxHighlighter {
    /// Maximum UTF-16 length of a single diff line that receives syntax tokens.
    static let maximumLineUTF16 = 1_024
    /// Maximum total diff lines in a file/patch before skipping syntax tokens.
    static let maximumDiffLines = 2_000

    nonisolated static func family(forFileName fileName: String?) -> ChatCodeSyntaxHighlighter.Family? {
        guard let fileName, !fileName.isEmpty else { return nil }
        guard let family = ChatCodeSyntaxHighlighter.family(forFileName: fileName) else { return nil }
        // Diff views already render gutters and washes for +/- lines; avoid
        // re-highlighting raw diff prefixes inside `.diff`/`.patch` files.
        return family == .diff ? nil : family
    }

    nonisolated static func spans(
        for lineText: String,
        family: ChatCodeSyntaxHighlighter.Family
    ) -> [ChatCodeSyntaxHighlighter.Span] {
        guard !lineText.isEmpty, lineText.utf16.count <= maximumLineUTF16 else { return [] }
        return ChatCodeSyntaxHighlighter.tokenize(lineText, family: family)
    }

    /// Resolves a syntax token's foreground color for Light/Dark adaptation,
    /// matching an explicit terminal theme polarity when `themeStyle` is set.
    nonisolated static func color(
        for kind: ChatCodeSyntaxHighlighter.TokenKind,
        themeStyle: UIUserInterfaceStyle?
    ) -> Color {
        guard let themeStyle else {
            return ChatCodeSyntaxHighlighter.color(for: kind)
        }
        let resolved = ChatCodeSyntaxHighlighter.uiColor(for: kind)
            .resolvedColor(with: UITraitCollection(userInterfaceStyle: themeStyle))
        return Color(uiColor: resolved)
    }
}

/// A line's code in the label colour. Leading indentation is a fixed prefix,
/// so a long line wraps under its own first character rather than the
/// margin. Changed words carry a fill and a 1 pt outline.
struct DiffCodeText: View {
    let line: DiffLine
    let wordChanges: [Range<Int>]
    let palette: DiffPalette
    /// Precomputed syntax highlight spans (UTF-16 offsets into `line.text`).
    var syntaxSpans: [ChatCodeSyntaxHighlighter.Span] = []
    /// Explicit Light/Dark style when drawn on a themed Chat surface; nil on system.
    var themeStyle: UIUserInterfaceStyle? = nil
    /// Deeper indentation wraps with the text instead of starving it.
    nonisolated static let maximumHangingIndent = 32

    var body: some View {
        let parts = Self.split(line.text)
        VStack(alignment: .leading, spacing: 3) {
            DiffHangingIndentLayout {
                if !parts.indent.isEmpty {
                    Text(verbatim: parts.indent)
                        .fixedSize()
                }
                code(parts)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if line.missingNewline {
                Text("No newline at end of file")
                    .font(.caption2)
                    .foregroundStyle(Color(uiColor: palette.contextNumber))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(.quaternary))
            }
        }
        .font(.footnote.monospaced())
        .foregroundStyle(Color(uiColor: palette.code))
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func code(_ parts: (indent: String, code: String)) -> some View {
        let offset = parts.indent.count
        let changes = wordChanges.compactMap { range -> Range<Int>? in
            let lower = max(range.lowerBound - offset, 0)
            let upper = range.upperBound - offset
            return upper > lower ? lower..<upper : nil
        }
        let shiftedSpans = Self.shiftSpans(
            syntaxSpans, indentUTF16: parts.indent.utf16.count, codeUTF16Count: parts.code.utf16.count)
        if let change = palette.change(line.kind), !changes.isEmpty {
            Self.text(parts.code, changes: changes, syntaxSpans: shiftedSpans, themeStyle: themeStyle)
                .textRenderer(DiffWordRenderer(
                    fill: Color(uiColor: change.word),
                    outline: Color(uiColor: change.ink).opacity(0.7)))
        } else if !shiftedSpans.isEmpty {
            Text(Self.attributedCode(parts.code, syntaxSpans: shiftedSpans, themeStyle: themeStyle))
        } else {
            Text(verbatim: parts.code.isEmpty && parts.indent.isEmpty ? " " : parts.code)
        }
    }

    /// The leading run of spaces and tabs, capped, and the rest of the line.
    nonisolated static func split(_ text: String) -> (indent: String, code: String) {
        let indent = text.prefix { $0 == " " || $0 == "\t" }.prefix(maximumHangingIndent)
        // A blank line keeps its whitespace as code so the row keeps its height.
        guard indent.count < text.count else { return ("", text) }
        return (String(indent), String(text.dropFirst(indent.count)))
    }

    /// Shifts UTF-16 syntax spans past a line's hanging indent prefix and clamps
    /// them to `codeUTF16Count`.
    nonisolated static func shiftSpans(
        _ spans: [ChatCodeSyntaxHighlighter.Span],
        indentUTF16: Int,
        codeUTF16Count: Int
    ) -> [ChatCodeSyntaxHighlighter.Span] {
        guard !spans.isEmpty, codeUTF16Count > 0 else { return [] }
        return spans.compactMap { span in
            let lower = max(span.lowerUTF16 - indentUTF16, 0)
            let upper = min(span.upperUTF16 - indentUTF16, codeUTF16Count)
            guard lower < upper else { return nil }
            return ChatCodeSyntaxHighlighter.Span(lowerUTF16: lower, upperUTF16: upper, kind: span.kind)
        }
    }

    /// Builds an `AttributedString` for `code` with syntax foreground colors
    /// applied from UTF-16 `syntaxSpans` (already shifted relative to `code`).
    nonisolated static func attributedCode(
        _ code: String,
        syntaxSpans: [ChatCodeSyntaxHighlighter.Span],
        themeStyle: UIUserInterfaceStyle? = nil
    ) -> AttributedString {
        var result = AttributedString(code)
        guard !code.isEmpty, !syntaxSpans.isEmpty else { return result }
        let utf16 = code.utf16
        let utf16Count = utf16.count
        let utf16Start = utf16.startIndex
        var cursorOffset = 0
        var cursorIndex = utf16Start
        for span in syntaxSpans {
            guard span.lowerUTF16 >= 0,
                  span.upperUTF16 <= utf16Count,
                  span.lowerUTF16 < span.upperUTF16
            else { continue }
            let loUTF16: String.UTF16View.Index
            if span.lowerUTF16 >= cursorOffset {
                loUTF16 = utf16.index(cursorIndex, offsetBy: span.lowerUTF16 - cursorOffset)
            } else {
                loUTF16 = utf16.index(utf16Start, offsetBy: span.lowerUTF16)
            }
            let hiUTF16 = utf16.index(loUTF16, offsetBy: span.upperUTF16 - span.lowerUTF16)
            cursorIndex = hiUTF16
            cursorOffset = span.upperUTF16
            guard let loStr = loUTF16.samePosition(in: code),
                  let hiStr = hiUTF16.samePosition(in: code),
                  let loAttr = AttributedString.Index(loStr, within: result),
                  let hiAttr = AttributedString.Index(hiStr, within: result),
                  loAttr < hiAttr
            else { continue }
            result[loAttr..<hiAttr].foregroundColor = DiffSyntaxHighlighter.color(
                for: span.kind, themeStyle: themeStyle)
        }
        return result
    }

    /// The code with each changed range marked for `DiffWordRenderer` and optional
    /// syntax token foreground colors preserved across both unchanged and changed ranges.
    static func text(
        _ code: String,
        changes: [Range<Int>],
        syntaxSpans: [ChatCodeSyntaxHighlighter.Span] = [],
        themeStyle: UIUserInterfaceStyle? = nil
    ) -> Text {
        guard !syntaxSpans.isEmpty else {
            let characters = Array(code)
            var result = Text(verbatim: "")
            var cursor = 0
            var groupID = 0
            for range in changes where range.lowerBound >= cursor {
                let upper = min(range.upperBound, characters.count)
                guard range.lowerBound < upper else { continue }
                if range.lowerBound > cursor {
                    let plain = Text(verbatim: String(characters[cursor..<range.lowerBound]))
                    result = Text("\(result)\(plain)")
                }
                let word = Text(verbatim: String(characters[range.lowerBound..<upper]))
                    .customAttribute(DiffWordAttribute(groupID: groupID))
                groupID += 1
                result = Text("\(result)\(word)")
                cursor = upper
            }
            if cursor < characters.count {
                let plain = Text(verbatim: String(characters[cursor...]))
                result = Text("\(result)\(plain)")
            }
            return result
        }

        let attributed = attributedCode(code, syntaxSpans: syntaxSpans, themeStyle: themeStyle)
        guard !changes.isEmpty else { return Text(attributed) }

        var result = Text(verbatim: "")
        var charOffset = 0
        var strCursor = code.startIndex
        let charCount = code.count
        var groupID = 0

        func advance(to targetOffset: Int) -> String.Index {
            let delta = targetOffset - charOffset
            if delta > 0 {
                strCursor = code.index(strCursor, offsetBy: delta)
                charOffset = targetOffset
            }
            return strCursor
        }

        func sliceText(_ start: String.Index, _ end: String.Index) -> Text {
            if let lo = AttributedString.Index(start, within: attributed),
               let hi = AttributedString.Index(end, within: attributed),
               lo < hi
            {
                return Text(AttributedString(attributed[lo..<hi]))
            }
            return Text(verbatim: String(code[start..<end]))
        }

        for range in changes where range.lowerBound >= charOffset {
            let upper = min(range.upperBound, charCount)
            guard range.lowerBound < upper else { continue }
            if range.lowerBound > charOffset {
                let plainStart = strCursor
                let plainEnd = advance(to: range.lowerBound)
                let plain = sliceText(plainStart, plainEnd)
                result = Text("\(result)\(plain)")
            }
            let wordStart = strCursor
            let wordEnd = advance(to: upper)
            let word = sliceText(wordStart, wordEnd)
                .customAttribute(DiffWordAttribute(groupID: groupID))
            groupID += 1
            result = Text("\(result)\(word)")
        }
        if strCursor < code.endIndex {
            let plain = sliceText(strCursor, code.endIndex)
            result = Text("\(result)\(plain)")
        }
        return result
    }
}

/// Marks a changed word for `DiffWordRenderer`.
struct DiffWordAttribute: TextAttribute, Equatable, Sendable {
    var groupID: Int = 0
}

/// Draws a rounded fill and outline behind each changed word, then the text.
/// The outline is the second channel beside colour. Contiguous runs belonging to
/// the same changed word (split by syntax colors) merge into one box per line.
struct DiffWordRenderer: TextRenderer {
    let fill: Color
    let outline: Color

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        for line in layout {
            var activeGroup: Int?
            var activeRect: CGRect?
            for run in line {
                if let attr = run[DiffWordAttribute.self] {
                    let rect = run.typographicBounds.rect
                    if activeGroup == attr.groupID, let existing = activeRect {
                        activeRect = existing.union(rect)
                    } else {
                        if let existing = activeRect {
                            drawHighlight(existing, in: &context)
                        }
                        activeGroup = attr.groupID
                        activeRect = rect
                    }
                } else if let existing = activeRect {
                    drawHighlight(existing, in: &context)
                    activeGroup = nil
                    activeRect = nil
                }
            }
            if let existing = activeRect {
                drawHighlight(existing, in: &context)
            }
        }
        for line in layout {
            context.draw(line)
        }
    }

    private func drawHighlight(_ rect: CGRect, in context: inout GraphicsContext) {
        let shape = Path(
            roundedRect: rect.insetBy(dx: -1, dy: 0),
            cornerRadius: 2)
        context.fill(shape, with: .color(fill))
        context.stroke(shape, with: .color(outline), lineWidth: 1)
    }
}

/// A side-by-side cell with no line: diagonals phased to the scroll content,
/// so a run of blank cells reads as one hatched block with no seams.
struct DiffHatch: View {
    /// The diff's scrolling content, which every blank cell measures against.
    static let coordinateSpace = "file-diff-content"
    private static let period: CGFloat = 7
    @Environment(\.diffSurface) private var surface

    var body: some View {
        GeometryReader { proxy in
            let origin = proxy.frame(in: .named(Self.coordinateSpace)).origin
            Canvas { context, size in
                // Lines where x + y is a multiple of the period in content
                // coordinates, from the top-right towards the bottom-left.
                var start = (-(origin.x + origin.y)).truncatingRemainder(dividingBy: Self.period)
                if start < 0 { start += Self.period }
                var path = Path()
                var constant = start
                while constant <= size.width + size.height {
                    path.move(to: CGPoint(x: constant, y: 0))
                    path.addLine(to: CGPoint(x: constant - size.height, y: size.height))
                    constant += Self.period
                }
                context.stroke(path, with: .color(Color(uiColor: DiffPalette.hatch)), lineWidth: 1)
            }
        }
        .background(Color(uiColor: surface.background))
        .accessibilityHidden(true)
    }
}

/// A hunk's band: its range and section context, and how many unchanged
/// lines precede it. When the row is narrow the count wraps under them; at
/// accessibility sizes the range hides. VoiceOver reads the full header.
struct FileDiffHunkBand: View {
    let hunk: DiffHunk
    let unchangedLinesBefore: Int?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.displayScale) private var displayScale
    @Environment(\.diffSurface) private var surface

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                heading
                if hunk.section.isEmpty {
                    Spacer(minLength: 0)
                }
                count
            }
            VStack(alignment: .leading, spacing: 2) {
                heading
                count
            }
        }
        .foregroundStyle(Color(uiColor: surface.secondaryText))
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: surface.hunkBand))
        .overlay(alignment: .top) { hairline }
        .overlay(alignment: .bottom) { hairline }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(hunk.title)
        .accessibilityValue(unchangedLinesBefore.map(Self.unchangedSummary) ?? "")
    }

    static func unchangedSummary(_ count: Int) -> String {
        let text = count.formatted()
        return count == 1
            ? String(localized: "\(text) unchanged line")
            : String(localized: "\(text) unchanged lines")
    }

    private var heading: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if !dynamicTypeSize.isAccessibilitySize {
                Text(verbatim: hunk.range)
                    .font(.caption2.monospaced())
                    .fixedSize()
            }
            if !hunk.section.isEmpty {
                Text(verbatim: hunk.section)
                    .font(.caption.monospaced())
                    .lineLimit(1)
                    .truncationMode(.tail)
                    // Measured narrow, so a long section truncates beside
                    // the count before the count wraps.
                    .frame(minWidth: 44, idealWidth: 44, maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    @ViewBuilder
    private var count: some View {
        if let unchangedLinesBefore {
            Text(Self.unchangedSummary(unchangedLinesBefore))
                .font(.caption2)
                .monospacedDigit()
                .fixedSize()
        }
    }

    private var hairline: some View {
        Rectangle()
            .fill(Color(uiColor: .separator))
            .frame(height: 1 / displayScale)
    }
}

/// One file of a patch: its change letter, its kind and staging, the
/// patch's own notes (a rename, a mode change, a binary file), and its
/// totals. The label is the path, as the Files rotor names it.
struct FileDiffFileBar: View {
    let path: String
    let kind: ChangedFile.Kind
    let detail: String
    let summary: String?
    let lineCounts: LineCounts?
    /// Shown when a patch holds more than one file, so each is named.
    let showsPath: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            ChangeKindBadge(kind: kind)
            VStack(alignment: .leading, spacing: 2) {
                if showsPath {
                    Text(verbatim: path)
                        .font(.footnote.monospaced().weight(.semibold))
                }
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if let summary {
                    Text(summary)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            if let lineCounts {
                ChangesLineCounts(counts: lineCounts)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(path)
        .accessibilityValue(
            [detail, summary, lineCounts?.accessibilityLabel].compactMap(\.self)
                .joined(separator: ", "))
    }
}

/// A file's change letter in a rounded outline, in its kind's colour.
struct ChangeKindBadge: View {
    let kind: ChangedFile.Kind
    @ScaledMetric(relativeTo: .caption) private var size: CGFloat = 18

    var body: some View {
        let color = Color(uiColor: ChangeKindPalette.color(for: kind))
        Text(verbatim: kind.symbol)
            .font(.caption.monospaced().weight(.bold))
            .foregroundStyle(color)
            .frame(width: size, height: size)
            .overlay {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(color, lineWidth: 1.5)
            }
            .accessibilityHidden(true)
    }
}

/// Change letters in VS Code's and GitHub's colours. Each letter is its own
/// glyph, so colour is never the only channel.
enum ChangeKindPalette {
    static func color(for kind: ChangedFile.Kind) -> UIColor {
        switch kind {
        case .modified: DiffPalette.adaptive(light: 0x8A5C00, dark: 0xE2C08D)
        case .added: DiffPalette.github.added.ink
        case .deleted: DiffPalette.github.removed.ink
        case .renamed: DiffPalette.adaptive(light: 0x0969DA, dark: 0x79C0FF)
        case .untracked: DiffPalette.adaptive(light: 0x1A7F37, dark: 0x56D364)
        case .conflicted: DiffPalette.adaptive(light: 0x8250DF, dark: 0xD2A8FF)
        }
    }
}
