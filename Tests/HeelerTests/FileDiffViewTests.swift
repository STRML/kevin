import Foundation
import SwiftUI
import Testing
import UIKit

@testable import Heeler

@MainActor
@Suite("File diff view", .timeLimit(.minutes(1)))
struct FileDiffViewTests {
    /// Signs and line numbers sit on the line's and the gutter's washes;
    /// code in the label colour sits on the line's and a changed word's.
    /// Both palettes, as Differentiate Without Color switches between them.
    @Test func diffInksHaveReadableContrastInLightAndDarkMode() {
        for (name, palette) in [("GitHub", DiffPalette.github), ("blue and mauve", .blueMauve)] {
            for style in [UIUserInterfaceStyle.light, .dark] {
                for kind in [DiffLine.Kind.added, .removed] {
                    guard let change = palette.change(kind) else {
                        Issue.record("\(name) has no \(kind) colours")
                        continue
                    }
                    let pairs: [(String, UIColor, UIColor)] = [
                        ("ink on line", change.ink, change.line),
                        ("ink on gutter", change.ink, change.gutter),
                        ("code on line", palette.code, change.line),
                        ("code on word", palette.code, change.word),
                    ]
                    for (pair, foreground, background) in pairs {
                        let contrast = Self.contrast(foreground, on: background, style: style)
                        #expect(
                            contrast >= 4.5,
                            "\(name) \(kind) \(pair) in \(style) has contrast \(contrast)")
                    }
                }
                for (pair, foreground) in [
                    ("context numbers", palette.contextNumber), ("code", palette.code),
                ] {
                    let contrast = Self.contrast(foreground, on: DiffSurface.system.background, style: style)
                    #expect(contrast >= 4.5, "\(pair) in \(style) has contrast \(contrast)")
                }
                let band = Self.contrast(DiffSurface.system.secondaryText, on: DiffSurface.system.hunkBand, style: style)
                #expect(band >= 4.5, "hunk band in \(style) has contrast \(band)")
            }
        }
    }

    @Test func differentiateWithoutColorSwitchesToBlueAndMauve() {
        let dark = UITraitCollection(userInterfaceStyle: .dark)
        func hex(_ color: UIColor) -> String {
            var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
            color.resolvedColor(with: dark).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
            return String(
                format: "%02X%02X%02X", Int(round(red * 255)), Int(round(green * 255)),
                Int(round(blue * 255)))
        }
        #expect(hex(DiffPalette.current(differentiatingWithoutColor: false, on: .system).added.ink) == "3FB950")
        #expect(hex(DiffPalette.current(differentiatingWithoutColor: true, on: .system).added.ink) == "9ECDFB")
        #expect(hex(DiffPalette.current(differentiatingWithoutColor: true, on: .system).removed.ink) == "F1B5D8")
    }

    @Test func preparedDocumentHighlightsSwiftTypeScriptAndPythonAndPreservesIntralineChanges() throws {
        let swiftFile = DiffFile(
            id: 0, oldPath: "Sources/Model.swift", newPath: "Sources/Model.swift",
            summary: nil, isBinary: false,
            hunks: [
                DiffHunk(
                    id: 0, oldStart: 1, oldCount: 2, newStart: 1, newCount: 2, section: "",
                    lines: [
                        DiffLine(id: 0, kind: .removed, oldNumber: 1, newNumber: nil, text: "    let oldValue: String = \"a\""),
                        DiffLine(id: 1, kind: .added, oldNumber: nil, newNumber: 1, text: "    let newValue: String = \"b\""),
                    ])
            ])
        let tsFile = DiffFile(
            id: 1, oldPath: "web/app.ts", newPath: "web/app.ts",
            summary: nil, isBinary: false,
            hunks: [
                DiffHunk(
                    id: 1, oldStart: 1, oldCount: 1, newStart: 1, newCount: 1, section: "",
                    lines: [
                        DiffLine(id: 2, kind: .added, oldNumber: nil, newNumber: 1, text: "export const limit = 42;"),
                    ])
            ])
        let deletedPy = DiffFile(
            id: 2, oldPath: "scripts/old.py", newPath: nil,
            summary: nil, isBinary: false,
            hunks: [
                DiffHunk(
                    id: 2, oldStart: 1, oldCount: 1, newStart: 0, newCount: 0, section: "",
                    lines: [
                        DiffLine(id: 3, kind: .removed, oldNumber: 1, newNumber: nil, text: "def run(): return True # ok"),
                    ])
            ])

        let prepared = FileDiffPreparedDocument(
            patch: FilePatch(files: [swiftFile, tsFile, deletedPy], isTruncated: false))

        let swiftSpans = try #require(prepared.syntaxSpans[1])
        #expect(swiftSpans.contains { $0.kind == .keyword })
        #expect(swiftSpans.contains { $0.kind == .typeName })
        #expect(swiftSpans.contains { $0.kind == .string })
        #expect(prepared.wordChanges[0] != nil)
        #expect(prepared.wordChanges[1] != nil)

        let tsSpans = try #require(prepared.syntaxSpans[2])
        #expect(tsSpans.contains { $0.kind == .keyword })
        #expect(tsSpans.contains { $0.kind == .number })

        let pySpans = try #require(prepared.syntaxSpans[3])
        #expect(pySpans.contains { $0.kind == .keyword })
        #expect(pySpans.contains { $0.kind == .comment })
    }

    @Test func preparedDocumentSkipsUnknownExtensionsOversizedLinesAndLargePatches() {
        let unknownPatch = FilePatch(
            files: [
                DiffFile(
                    id: 0, oldPath: "README.plain", newPath: "README.plain",
                    summary: nil, isBinary: false,
                    hunks: [
                        DiffHunk(
                            id: 0, oldStart: 1, oldCount: 1, newStart: 1, newCount: 1, section: "",
                            lines: [DiffLine(id: 0, kind: .added, oldNumber: nil, newNumber: 1, text: "let x = 1")])
                    ])
            ],
            isTruncated: false)
        #expect(FileDiffPreparedDocument(patch: unknownPatch).syntaxSpans.isEmpty)

        let longText = "let s = \"" + String(repeating: "x", count: DiffSyntaxHighlighter.maximumLineUTF16) + "\""
        let longLinePatch = FilePatch(
            files: [
                DiffFile(
                    id: 0, oldPath: "Long.swift", newPath: "Long.swift",
                    summary: nil, isBinary: false,
                    hunks: [
                        DiffHunk(
                            id: 0, oldStart: 1, oldCount: 0, newStart: 1, newCount: 2, section: "",
                            lines: [
                                DiffLine(id: 0, kind: .added, oldNumber: nil, newNumber: 1, text: longText),
                                DiffLine(id: 1, kind: .added, oldNumber: nil, newNumber: 2, text: "return true"),
                            ])
                    ])
            ],
            isTruncated: false)
        let preparedLong = FileDiffPreparedDocument(patch: longLinePatch)
        #expect(preparedLong.syntaxSpans[0] == nil)
        #expect(preparedLong.syntaxSpans[1]?.contains { $0.kind == .keyword } == true)

        let hugeCount = DiffSyntaxHighlighter.maximumDiffLines + 1
        let hugeLines = (0..<hugeCount).map { idx in
            DiffLine(id: idx, kind: .added, oldNumber: nil, newNumber: idx + 1, text: "let n = \(idx)")
        }
        let hugePatch = FilePatch(
            files: [
                DiffFile(
                    id: 0, oldPath: "Huge.swift", newPath: "Huge.swift",
                    summary: nil, isBinary: false,
                    hunks: [
                        DiffHunk(
                            id: 0, oldStart: 0, oldCount: 0, newStart: 1, newCount: hugeCount,
                            section: "", lines: hugeLines)
                    ])
            ],
            isTruncated: false)
        #expect(FileDiffPreparedDocument(patch: hugePatch).syntaxSpans.isEmpty)
    }

    @Test func diffCodeTextPreservesExactTextShiftsIndentAndAdaptsThemeColors() throws {
        let lineText = "    let 🚀 = \"hello\" // note"
        let spans = DiffSyntaxHighlighter.spans(for: lineText, family: .swift)
        let parts = DiffCodeText.split(lineText)
        #expect(parts.indent == "    ")
        #expect(parts.code == "let 🚀 = \"hello\" // note")

        let shifted = DiffCodeText.shiftSpans(
            spans, indentUTF16: parts.indent.utf16.count, codeUTF16Count: parts.code.utf16.count)
        let attributed = DiffCodeText.attributedCode(parts.code, syntaxSpans: shifted)
        #expect(String(attributed.characters) == parts.code)

        let coloredTexts = attributed.runs.compactMap { run -> String? in
            run.foregroundColor != nil ? String(attributed[run.range].characters) : nil
        }
        #expect(coloredTexts == ["let", "\"hello\"", "// note"])

        // Intraline word changes compose cleanly with syntax-highlighted attributed slices.
        let changes = try #require(
            DiffWordChanges.ranges(old: "    let 🚀 = \"old\" // note", new: lineText))
        let shiftedChanges = changes.new.compactMap { range -> Range<Int>? in
            let lo = max(range.lowerBound - parts.indent.count, 0)
            let hi = range.upperBound - parts.indent.count
            return hi > lo ? lo..<hi : nil
        }
        #expect(!shiftedChanges.isEmpty)
        let _ = DiffCodeText.text(parts.code, changes: shiftedChanges, syntaxSpans: shifted)

        // Explicit Light vs Dark terminal theme styles resolve distinct syntax tints.
        let lightAttr = DiffCodeText.attributedCode(parts.code, syntaxSpans: shifted, themeStyle: .light)
        let darkAttr = DiffCodeText.attributedCode(parts.code, syntaxSpans: shifted, themeStyle: .dark)
        let lightKeyword = try #require(lightAttr.runs.first?.foregroundColor)
        let darkKeyword = try #require(darkAttr.runs.first?.foregroundColor)
        #expect(lightKeyword != darkKeyword)
    }

    /// Composites a translucent foreground over its background before
    /// comparing, as the screen does.
    static func contrast(
        _ foreground: UIColor, on background: UIColor, style: UIUserInterfaceStyle
    ) -> CGFloat {
        let traits = UITraitCollection(userInterfaceStyle: style)
        var fr: CGFloat = 0, fg: CGFloat = 0, fb: CGFloat = 0, fa: CGFloat = 0
        var br: CGFloat = 0, bg: CGFloat = 0, bb: CGFloat = 0, ba: CGFloat = 0
        foreground.resolvedColor(with: traits).getRed(&fr, green: &fg, blue: &fb, alpha: &fa)
        background.resolvedColor(with: traits).getRed(&br, green: &bg, blue: &bb, alpha: &ba)
        let composite = UIColor(
            red: fr * fa + br * (1 - fa), green: fg * fa + bg * (1 - fa),
            blue: fb * fa + bb * (1 - fa), alpha: 1)
        let front = luminance(composite, style: style)
        let back = luminance(background, style: style)
        return (max(front, back) + 0.05) / (min(front, back) + 0.05)
    }

    private static func luminance(_ color: UIColor, style: UIUserInterfaceStyle) -> CGFloat {
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        color.resolvedColor(with: UITraitCollection(userInterfaceStyle: style))
            .getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        let linear = [red, green, blue].map { value in
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
    }
}
