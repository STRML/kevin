import Foundation
import SwiftUI
import Testing
import UIKit

@testable import Heeler

// The expected blocks follow Foundation's Markdown parser as observed on
// macOS 27.0.1. iOS 18's parser is assumed to agree; the parser-dependent
// details are the ordinals of ordered lists, autolink detection, and which
// runs carry source positions.
@Suite("Chat Markdown")
struct ChatMarkdownTests {
    /// A block without its attributed content, for comparing structure.
    struct Shape: Sendable, Equatable, CustomStringConvertible {
        let kind: ChatMarkdownBlock.Kind
        let text: String
        let listDepth: Int
        let quoteDepth: Int

        init(_ kind: ChatMarkdownBlock.Kind, _ text: String, list: Int = 0, quote: Int = 0) {
            self.kind = kind
            self.text = text
            listDepth = list
            quoteDepth = quote
        }

        init(_ block: ChatMarkdownBlock) {
            self.init(block.kind, block.text, list: block.listDepth, quote: block.quoteDepth)
        }

        var description: String { "\(kind) \(text.debugDescription) list \(listDepth) quote \(quoteDepth)" }
    }

    struct Vector: Sendable, CustomTestStringConvertible {
        let name: String
        let source: String
        let expected: [Shape]
        var testDescription: String { name }
    }

    @Test func tablesKeepCoordinatesInlineStylesAndSafeLinks() throws {
        let source = """
            | 步骤 | 结果 | 状态 |
            | :-- | :-: | --: |
            | A\\|B | **正常** `200` | [site](https://example.com) |
            | | | |
            | 结束 | [local](file:///tmp/private) | |
            | | | |
            """
        let block = try #require(ChatMarkdown.blocks(from: source).first)
        let table = try #require(block.table)
        #expect(table.columns == [.left, .center, .right])
        #expect(table.rows.map { $0.map { String($0.characters) } } == [
            ["步骤", "结果", "状态"], ["A|B", "正常 200", "site"],
            ["", "", ""], ["结束", "local", ""], ["", "", ""],
        ])
        #expect(table.rows[1][1].runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        #expect(table.rows[1][1].runs.contains { $0.inlinePresentationIntent?.contains(.code) == true })
        #expect(table.rows[1][2].runs.first?.link == URL(string: "https://example.com"))
        #expect(table.rows[3][1].runs.allSatisfy { $0.link == nil })
        #expect(block.text == source)
    }

    @Test func tablesRetainEmptyHeadersAndDoNotChangeFencedCode() throws {
        let table = try #require(ChatMarkdown.blocks(from: "| | |\n| - | - |\n| first | second |").first?.table)
        #expect(table.rows.count == 2)
        #expect(table.rows[0].allSatisfy { $0.characters.isEmpty })
        #expect(table.rows[1].map { String($0.characters) } == ["first", "second"])
        let code = try #require(ChatMarkdown.blocks(from: "```text\n| A | B |\n| - | - |\n```").first)
        #expect(code.kind == .code(language: "text"))
        #expect(code.table == nil)
    }

    static let vectors: [Vector] = [
        Vector(
            name: "ATX headings", source: "# One\n## Two\n### Three\n#### Four\n##### Five\n###### Six",
            expected: [
                Shape(.heading(level: 1), "One"), Shape(.heading(level: 2), "Two"),
                Shape(.heading(level: 3), "Three"), Shape(.heading(level: 4), "Four"),
                Shape(.heading(level: 5), "Five"), Shape(.heading(level: 6), "Six"),
            ]),
        Vector(
            name: "Setext headings", source: "Title\n=====\n\nSub\n---",
            expected: [Shape(.heading(level: 1), "Title"), Shape(.heading(level: 2), "Sub")]),
        Vector(
            name: "Paragraphs", source: "First paragraph.\n\nSecond paragraph.",
            expected: [Shape(.paragraph, "First paragraph."), Shape(.paragraph, "Second paragraph.")]),
        Vector(
            name: "Nested bullets change marker with depth", source: "- a\n  - b\n    - c\n- d",
            expected: [
                Shape(.listItem(marker: "•"), "• a", list: 1),
                Shape(.listItem(marker: "◦"), "◦ b", list: 2),
                Shape(.listItem(marker: "▪"), "▪ c", list: 3),
                Shape(.listItem(marker: "•"), "• d", list: 1),
            ]),
        Vector(
            name: "Ordered lists keep their start number", source: "3. three\n4. four\n5. five",
            expected: [
                Shape(.listItem(marker: "3."), "3. three", list: 1),
                Shape(.listItem(marker: "4."), "4. four", list: 1),
                Shape(.listItem(marker: "5."), "5. five", list: 1),
            ]),
        Vector(
            name: "Ordered lists count up from the first number", source: "1. a\n1. b\n1) c",
            expected: [
                Shape(.listItem(marker: "1."), "1. a", list: 1),
                Shape(.listItem(marker: "2."), "2. b", list: 1),
                // A different delimiter starts a new list.
                Shape(.listItem(marker: "1."), "1. c", list: 1),
            ]),
        Vector(
            name: "Mixed nesting", source: "1. one\n   - sub\n     1. deep\n2. two",
            expected: [
                Shape(.listItem(marker: "1."), "1. one", list: 1),
                Shape(.listItem(marker: "◦"), "◦ sub", list: 2),
                Shape(.listItem(marker: "1."), "1. deep", list: 3),
                Shape(.listItem(marker: "2."), "2. two", list: 1),
            ]),
        Vector(
            name: "A list item's later paragraphs have no marker", source: "- first\n\n  second\n- next",
            expected: [
                Shape(.listItem(marker: "•"), "• first", list: 1),
                Shape(.paragraph, "second", list: 1),
                Shape(.listItem(marker: "•"), "• next", list: 1),
            ]),
        Vector(
            name: "An item that starts with code keeps its number", source: "1. ```sh\n   ls\n   ```\n2. after",
            expected: [
                Shape(.listItem(marker: "1."), "1.", list: 1),
                Shape(.code(language: "sh"), "ls", list: 1),
                Shape(.listItem(marker: "2."), "2. after", list: 1),
            ]),
        Vector(
            name: "An item that starts with a nested list keeps both markers", source: "- - nested",
            expected: [
                Shape(.listItem(marker: "•"), "•", list: 1),
                Shape(.listItem(marker: "◦"), "◦ nested", list: 2),
            ]),
        Vector(
            name: "An item that starts with a heading or quote", source: "- # Title\n- > quoted",
            expected: [
                Shape(.listItem(marker: "•"), "•", list: 1),
                Shape(.heading(level: 1), "Title", list: 1),
                Shape(.listItem(marker: "•"), "•", list: 1),
                Shape(.paragraph, "quoted", list: 1, quote: 1),
            ]),
        Vector(
            name: "A task's box takes its bullet's place", source: "- [ ] open\n- [x] done\n1. [ ] numbered",
            expected: [
                Shape(.listItem(marker: "☐"), "☐ open", list: 1),
                Shape(.listItem(marker: "☑"), "☑ done", list: 1),
                Shape(.listItem(marker: "1."), "1. [ ] numbered", list: 1),
            ]),
        Vector(
            name: "Nested quotes", source: "> outer\n>\n> > inner\n\nafter",
            expected: [
                Shape(.paragraph, "outer", quote: 1), Shape(.paragraph, "inner", quote: 2),
                Shape(.paragraph, "after"),
            ]),
        Vector(
            name: "A list inside a quote", source: "> - a\n> - b\n>\n> text",
            expected: [
                Shape(.listItem(marker: "•"), "• a", list: 1, quote: 1),
                Shape(.listItem(marker: "•"), "• b", list: 1, quote: 1),
                Shape(.paragraph, "text", quote: 1),
            ]),
        Vector(
            name: "A list item inside a quote that starts with code", source: "> 1. ```\n>    x\n>    ```",
            expected: [
                Shape(.listItem(marker: "1."), "1.", list: 1, quote: 1),
                Shape(.code(language: nil), "x", list: 1, quote: 1),
            ]),
        Vector(
            name: "Fenced code with a language", source: "```swift\nlet x = 1\nprint(x)\n```",
            expected: [Shape(.code(language: "swift"), "let x = 1\nprint(x)")]),
        Vector(
            name: "Fenced code without a language", source: "```\nplain\n```",
            expected: [Shape(.code(language: nil), "plain")]),
        Vector(
            name: "The language is the info string's first word", source: "```swift title=x\nlet a = 1\n```",
            expected: [Shape(.code(language: "swift"), "let a = 1")]),
        Vector(
            name: "Code drops only its final newline", source: "```py\nx = 1\n\n```",
            expected: [Shape(.code(language: "py"), "x = 1\n")]),
        Vector(
            name: "Tilde fences and indented code", source: "~~~\nraw\n~~~\n\n    indented\n    more\n",
            expected: [Shape(.code(language: nil), "raw"), Shape(.code(language: nil), "indented\nmore")]),
        Vector(
            name: "Code in a quote", source: "> ```js\n> x()\n> ```",
            expected: [Shape(.code(language: "js"), "x()", quote: 1)]),
        Vector(
            name: "An unclosed fence runs to the end", source: "intro\n\n```python\nprint(1)\n",
            expected: [Shape(.paragraph, "intro"), Shape(.code(language: "python"), "print(1)")]),
        Vector(
            name: "Thematic breaks", source: "above\n\n---\n\n***\n\nbelow",
            expected: [
                Shape(.paragraph, "above"), Shape(.thematicBreak, ""), Shape(.thematicBreak, ""),
                Shape(.paragraph, "below"),
            ]),
        Vector(
            name: "A raw HTML block stays verbatim", source: "<div>\nblock <b>html</b>\n</div>\n\nafter",
            expected: [Shape(.html, "<div>\nblock <b>html</b>\n</div>"), Shape(.paragraph, "after")]),
        Vector(
            name: "Adjacent HTML blocks stay separate", source: "<div>a</div>\n\n<p>b</p>",
            expected: [Shape(.html, "<div>a</div>"), Shape(.html, "<p>b</p>")]),
        Vector(
            name: "HTML at the start of a list item", source: "- <div>x</div>\n- y",
            expected: [
                Shape(.listItem(marker: "•"), "•", list: 1), Shape(.html, "<div>x</div>", list: 1),
                Shape(.listItem(marker: "•"), "• y", list: 1),
            ]),
        Vector(
            name: "Inline HTML stays text", source: "before <b>bold</b> after",
            expected: [Shape(.paragraph, "before <b>bold</b> after")]),
        Vector(
            name: "A table stays as its source lines",
            source: "| Col A | Col B |\n| ----- | ----: |\n| a1 | **b1** |\n| a2 | `b2` |\n\nafter",
            expected: [
                Shape(.table, "| Col A | Col B |\n| ----- | ----: |\n| a1 | **b1** |\n| a2 | `b2` |"),
                Shape(.paragraph, "after"),
            ]),
        Vector(
            name: "A header-only table keeps its delimiter row", source: "| a | b |\n| - | - |\n\nafter",
            expected: [Shape(.table, "| a | b |\n| - | - |"), Shape(.paragraph, "after")]),
        Vector(
            name: "A table keeps rows of empty cells",
            source: "| a | b |\n| - | - |\n| 1 | 2 |\n|   |   |\n\nafter",
            expected: [Shape(.table, "| a | b |\n| - | - |\n| 1 | 2 |\n|   |   |"), Shape(.paragraph, "after")]),
        Vector(
            name: "A table with an empty header row", source: "intro\n\n|   |   |\n| - | - |\n| 1 | 2 |\n\n---\n\nend",
            expected: [
                Shape(.paragraph, "intro"), Shape(.table, "|   |   |\n| - | - |\n| 1 | 2 |"),
                Shape(.thematicBreak, ""), Shape(.paragraph, "end"),
            ]),
        Vector(
            name: "A table between other blocks", source: "# Title\n| a |\n| - |\n| 1 |\n\n---\n\nend",
            expected: [
                Shape(.heading(level: 1), "Title"), Shape(.table, "| a |\n| - |\n| 1 |"),
                Shape(.thematicBreak, ""), Shape(.paragraph, "end"),
            ]),
        Vector(
            name: "A table ends where the next block starts", source: "| a |\n| - |\n| 1 |\n# Heading",
            expected: [Shape(.table, "| a |\n| - |\n| 1 |"), Shape(.heading(level: 1), "Heading")]),
        Vector(
            name: "A table can follow a paragraph line directly", source: "intro\n| a |\n| - |\n| 1 |",
            expected: [Shape(.paragraph, "intro"), Shape(.table, "| a |\n| - |\n| 1 |")]),
        Vector(
            name: "A table after several paragraph lines",
            source: "one\ntwo\nthree\n| a | b |\n| - | - |\n| 1 | 2 |\n\nafter",
            expected: [
                Shape(.paragraph, "one\ntwo\nthree"), Shape(.table, "| a | b |\n| - | - |\n| 1 | 2 |"),
                Shape(.paragraph, "after"),
            ]),
        Vector(
            name: "A table ends at a thematic break right below it", source: "| a |\n| - |\n| 1 |\n---\nend",
            expected: [Shape(.table, "| a |\n| - |\n| 1 |"), Shape(.thematicBreak, ""), Shape(.paragraph, "end")]),
        Vector(
            name: "A header-only aligned table after a paragraph line", source: "# H\n\npara\n| x | y |\n|:--|--:|",
            expected: [
                Shape(.heading(level: 1), "H"), Shape(.paragraph, "para"), Shape(.table, "| x | y |\n|:--|--:|"),
            ]),
        Vector(
            name: "A table after a list item's first line", source: "- item\n  | a |\n  | - |\n  | 1 |",
            expected: [
                Shape(.listItem(marker: "•"), "• item", list: 1), Shape(.table, "| a |\n| - |\n| 1 |", list: 1),
            ]),
        Vector(
            name: "A table after a quoted line", source: "> intro\n> | a |\n> | - |",
            expected: [Shape(.paragraph, "intro", quote: 1), Shape(.table, "| a |\n| - |", quote: 1)]),
        Vector(
            name: "A table before a misreported one keeps its rows",
            source: "| a |\n| - |\n| 1 |\n|   |\n\nintro\n| b |\n| - |\n| 2 |",
            expected: [
                Shape(.table, "| a |\n| - |\n| 1 |\n|   |"), Shape(.paragraph, "intro"),
                Shape(.table, "| b |\n| - |\n| 2 |"),
            ]),
        Vector(
            name: "An aligned table without outer pipes", source: "l | c | r\n:-- | :-: | --:\n1 | 2 | 3",
            expected: [Shape(.table, "l | c | r\n:-- | :-: | --:\n1 | 2 | 3")]),
        Vector(
            name: "A table in a quote loses its quote markers",
            source: "> | a | b |\n> | - | - |\n> | 1 | 2 |\n>\n> text",
            expected: [
                Shape(.table, "| a | b |\n| - | - |\n| 1 | 2 |", quote: 1), Shape(.paragraph, "text", quote: 1),
            ]),
        Vector(
            name: "A table in a list item loses its indent", source: "- item\n\n  | a | b |\n  | - | - |\n  | 1 | 2 |",
            expected: [
                Shape(.listItem(marker: "•"), "• item", list: 1),
                Shape(.table, "| a | b |\n| - | - |\n| 1 | 2 |", list: 1),
            ]),
        Vector(
            name: "Images show their alt text", source: "see ![alt text](https://example.com/a.png) here",
            expected: [Shape(.paragraph, "see alt text here")]),
        Vector(
            name: "A soft break is a line break", source: "line one\nline two\n第一行\n第二行",
            expected: [Shape(.paragraph, "line one\nline two\n第一行\n第二行")]),
        Vector(
            name: "Hard breaks are newlines", source: "line one  \nline two\\\nline three",
            expected: [Shape(.paragraph, "line one\nline two\nline three")]),
        Vector(
            name: "CJK and emoji", source: "# 标题 🎉\n\n中文段落，含**粗体**与`代码`。👍🏽 家族👨‍👩‍👧",
            expected: [Shape(.heading(level: 1), "标题 🎉"), Shape(.paragraph, "中文段落，含粗体与代码。👍🏽 家族👨‍👩‍👧")]),
        Vector(
            name: "CJK in a table", source: "| 名称 | 状态 |\n| --- | --- |\n| 构建 | ✅ |",
            expected: [Shape(.table, "| 名称 | 状态 |\n| --- | --- |\n| 构建 | ✅ |")]),
        Vector(
            name: "CRLF and CR line endings", source: "first\r\nsecond\r\n\r\n```c\r\nint x;\r\n```\r| a |\r| - |",
            expected: [
                Shape(.paragraph, "first\nsecond"), Shape(.code(language: "c"), "int x;"),
                Shape(.table, "| a |\n| - |"),
            ]),
        Vector(
            name: "Entities decode", source: "a &amp; b &lt; c",
            expected: [Shape(.paragraph, "a & b < c")]),
        Vector(name: "Empty input", source: "", expected: []),
        Vector(name: "Whitespace only", source: "  \n\n\t\n", expected: []),
    ]

    @Test("Blocks follow the document's structure", arguments: vectors)
    func structure(_ vector: Vector) {
        let shapes = ChatMarkdown.blocks(from: vector.source).map(Shape.init)
        #expect(shapes == vector.expected)
    }

    struct SpacingVector: Sendable, CustomTestStringConvertible {
        let name: String
        let source: String
        /// Each block's `blankLineBefore`, in order.
        let expected: [Bool]
        var testDescription: String { name }
    }

    // The expectations follow Claude Code 2.1.291's terminal.
    static let spacingVectors: [SpacingVector] = [
        SpacingVector(
            name: "Any number of blank lines between blocks is one", source: "one\n\ntwo\n\n\n\nthree",
            expected: [false, true, true]),
        SpacingVector(
            name: "A list right below its lead-in starts on the next line", source: "Intro:\n- a\n- b\n\nAfter",
            expected: [false, false, false, true]),
        SpacingVector(
            name: "A list after a blank line", source: "Intro:\n\n- a\n- b",
            expected: [false, true, false]),
        SpacingVector(
            name: "A heading is always followed by a blank line", source: "## Title\nBody\n\n## Next\n\n\nText",
            expected: [false, true, true, true]),
        SpacingVector(
            name: "A heading right below a paragraph starts on the next line", source: "Para\n## Heading",
            expected: [false, false]),
        SpacingVector(
            name: "One blank line between list items keeps them together", source: "- one\n\n- two\n\n\n- three",
            expected: [false, false, true]),
        SpacingVector(
            name: "An item's later paragraph follows a blank line, and the next item does not",
            source: "- first\n\n  second\n- next",
            expected: [false, true, false]),
        SpacingVector(
            name: "Nested items stay together", source: "- a\n  - b\n- c",
            expected: [false, false, false]),
        SpacingVector(
            name: "A top-level quote has blank lines around it", source: "Para\n> quote\n>\n> more\n\nafter",
            expected: [false, true, true, true]),
        SpacingVector(
            name: "A top-level table has blank lines around it", source: "intro\n| a |\n| - |\n| 1 |\n\nafter",
            expected: [false, true, true]),
        SpacingVector(
            name: "A paragraph a table interrupts keeps the blank line above it",
            source: "Intro\n\nResults:\n| a |\n| - |\n| 1 |",
            expected: [false, true, true]),
        SpacingVector(
            name: "A paragraph a table interrupts stays below a block it follows directly",
            source: "```sh\nls\n```\nResults:\n| a |\n| - |\n| 1 |",
            expected: [false, false, true]),
        SpacingVector(
            name: "A table in a list item follows the source above it, and the next item comes after a blank line",
            source: "- item\n\n  Results:\n  | a |\n  | - |\n  | 1 |\n- next",
            expected: [false, true, false, true]),
        SpacingVector(
            name: "The rest of a table's list item follows the table directly",
            source: "- Results:\n\n  | a | b |\n  |---|---|\n  | 1 | 2 |\n\n  All passed.\n- next",
            expected: [false, true, false, false]),
        SpacingVector(
            name: "A table that ends a nested item puts a blank line before the next outer item",
            source: "1. a\n   - Data:\n     | x |\n     | - |\n2. b",
            expected: [false, false, false, true]),
        SpacingVector(
            name: "A table in a quote follows the source above it",
            source: "> Intro\n>\n> Results:\n> | a |\n> | - |\n> | 1 |",
            expected: [false, true, false]),
        SpacingVector(
            name: "A table in a quote has a blank line below it", source: "> | a |\n> | - |\n> - item",
            expected: [false, true]),
        SpacingVector(
            name: "A quote in a list item follows the source", source: "- item\n  > note\n- next\n\n  > more\n\n- last",
            expected: [false, false, false, true, false]),
        SpacingVector(
            name: "Quote markers behind a nested item's indent", source: "- a\n  - b\n    > x\n    >\n    > y\n- c",
            expected: [false, false, false, true, false]),
        SpacingVector(
            name: "Code blocks follow the source", source: "Before:\n```sh\nls\n```\nAfter\n\n```\nx\n```\n\nEnd",
            expected: [false, false, false, true, true]),
        SpacingVector(
            name: "A fence left open in a list item ends at its last line with text",
            source: "1. Run:\n   ```sh\n   make\n\n\nAfter text",
            expected: [false, false, true]),
        // Claude Code's parser takes the blank line below into the code, so
        // its terminal draws "End" right below. Chat keeps the source's.
        SpacingVector(
            name: "An indented code block ends before the blank line below it", source: "Text\n\n    code\n\nEnd",
            expected: [false, true, true]),
        SpacingVector(
            name: "Thematic breaks follow the source", source: "above\n\n---\n\nbelow\n***\nafter",
            expected: [false, true, true, false, false]),
        SpacingVector(
            name: "A thematic break below a setext heading is not its underline", source: "Title\n---\n\n---\nText",
            expected: [false, true, false]),
        SpacingVector(
            name: "A thematic break as a list item is found on its own line",
            source: "- ***\n\nPara one\n\n---\n\nPara two",
            expected: [false, false, true, true, true]),
        SpacingVector(
            name: "A marker placed before an item's code takes the item's blank line",
            source: "Steps:\n\n1. ```sh\n   ls\n   ```\n2. after",
            expected: [false, true, false, false]),
        SpacingVector(
            name: "An item after an item's heading", source: "- # Title\n- next",
            expected: [false, false, true]),
        SpacingVector(
            name: "A heading that ends a list keeps no blank line below it", source: "- l\n\n  ### h\np text",
            expected: [false, true, false]),
        SpacingVector(
            name: "HTML blocks follow the source", source: "Text\n<div>a</div>\n\n<p>b</p>",
            expected: [false, false, true]),
        SpacingVector(
            name: "CRLF line endings", source: "one\r\n\r\ntwo\r\n- item",
            expected: [false, true, false]),
    ]

    @Test("Blank lines between blocks follow the terminal", arguments: spacingVectors)
    func blankLines(_ vector: SpacingVector) {
        #expect(ChatMarkdown.blocks(from: vector.source).map(\.blankLineBefore) == vector.expected)
    }

    @Test("Blocks carry no block attributes or source positions", arguments: vectors)
    func noBlockAttributes(_ vector: Vector) {
        for block in ChatMarkdown.blocks(from: vector.source) {
            for run in block.content.runs {
                #expect(run.presentationIntent == nil)
                #expect(run.markdownSourcePosition == nil)
                #expect(run.imageURL == nil)
            }
            if case .listItem = block.kind {
                continue
            }
            #expect(String(block.content.characters) == block.text)
        }
    }

    @Test("Inline styles survive as inline presentation intents")
    func inlineStyles() throws {
        let block = try #require(
            ChatMarkdown.blocks(from: "**strong** *em* `code` ~~strike~~ ***both*** plain").first)
        #expect(block.text == "strong em code strike both plain")
        #expect(intents(in: block.content) == [
            Styled("strong", .stronglyEmphasized), Styled(" "), Styled("em", .emphasized), Styled(" "),
            Styled("code", .code), Styled(" "), Styled("strike", .strikethrough), Styled(" "),
            Styled("both", [.emphasized, .stronglyEmphasized]), Styled(" plain"),
        ])
    }

    @Test("Strong emphasis is bold in the block's font, and its other styles stay intents")
    func strongEmphasisWeight() throws {
        let block = try #require(ChatMarkdown.blocks(from: "plain **strong** ***both*** **`code`** *em*").first)
        let font = Font.title3.weight(.bold)
        let bold = font.weight(.bold)
        let content = ChatMarkdownView.boldingStrongEmphasis(block.content, in: font)
        #expect(String(content.characters) == String(block.content.characters))
        let runs = content.runs.map { run in
            Drawn(
                String(content[run.range].characters), run.inlinePresentationIntent,
                run[AttributeScopes.SwiftUIAttributes.FontAttribute.self].map { $0 == bold ? "bold" : "another font" })
        }
        #expect(runs == [
            Drawn("plain ", nil, nil), Drawn("strong", nil, "bold"), Drawn(" ", nil, nil),
            Drawn("both", .emphasized, "bold"), Drawn(" ", nil, nil),
            Drawn("code", .code, "bold"), Drawn(" ", nil, nil), Drawn("em", .emphasized, nil),
        ])
    }

    @Test("Content without strong emphasis is drawn as parsed")
    func noStrongEmphasis() throws {
        let block = try #require(ChatMarkdown.blocks(from: "plain *em* `code`").first)
        #expect(ChatMarkdownView.boldingStrongEmphasis(block.content, in: .body) == block.content)
    }

    @Test("Inline code gets a background in every script and keeps its code intent and face")
    func inlineCodeTint() throws {
        let block = try #require(ChatMarkdown.blocks(from: "a `代码` **b** `swift`").first)
        let content = ChatMarkdownView.styled(block.content, in: .body)
        #expect(String(content.characters) == "a 代码 b swift")
        let tinted = content.runs.map { run in
            Styled(
                String(content[run.range].characters),
                run[AttributeScopes.SwiftUIAttributes.BackgroundColorAttribute.self] == nil ? nil : .code)
        }
        // The tint stands in the intent's place here: only code runs carry it.
        #expect(tinted == [
            Styled("a "), Styled("代码", .code), Styled(" "), Styled("b"), Styled(" "), Styled("swift", .code),
        ])
        let intents = content.runs.filter { $0.inlinePresentationIntent?.contains(.code) == true }
            .map { String(content[$0.range].characters) }
        #expect(intents == ["代码", "swift"])
        // Chat's font design would draw code in it; a run font keeps it monospaced.
        let codeFonts = content.runs.filter { $0.inlinePresentationIntent?.contains(.code) == true }
            .map { $0[AttributeScopes.SwiftUIAttributes.FontAttribute.self] }
        #expect(codeFonts == [Font.body.monospaced(), Font.body.monospaced()])
    }

    @Test("Plain text drops heading marks, task boxes, HTML blocks and breaks")
    func plainText() {
        #expect(ChatMarkdown.plainText("## Goal\n- [x] done\n- [ ] open\n\n<read-files>\na\n</read-files>") == "Goal\n• done\n• open")
        #expect(ChatMarkdown.plainText("**Turn** `x`\n\n---\n\n1. Await") == "Turn x\n1. Await")
        #expect(ChatMarkdown.plainText("Tried another fix") == "Tried another fix")
    }

    @Test("A soft break inside emphasis keeps the emphasis and loses the break intent")
    func softBreakInEmphasis() throws {
        let block = try #require(ChatMarkdown.blocks(from: "*a\nb*").first)
        let runs = Array(block.content.runs)
        #expect(runs.count == 1)
        #expect(runs.first?.inlinePresentationIntent == .emphasized)
        #expect(String(block.content.characters) == "a\nb")
    }

    @Test("A hard break leaves no break intent behind")
    func hardBreakIntent() throws {
        let block = try #require(ChatMarkdown.blocks(from: "one  \ntwo").first)
        #expect(block.content.runs.count == 1)
        #expect(block.content.runs.first?.inlinePresentationIntent == nil)
    }

    @Test("A heading keeps its inline styles")
    func headingInlineStyles() throws {
        let block = try #require(ChatMarkdown.blocks(from: "## Use `foo()` now").first)
        #expect(block.kind == .heading(level: 2))
        #expect(intents(in: block.content) == [Styled("Use "), Styled("foo()", .code), Styled(" now")])
    }

    @Test("Web links stay links; every other link keeps only its text")
    func linkPolicy() throws {
        let source = """
            [ok](https://example.com) [bad](javascript:alert(1)) [rel](docs/a.md) \
            [abs](/etc/x) [mail](mailto:a@b.c) [file](file:///etc/passwd) [own](heeler://pair) \
            [data](data:text/html,hi) [ftp](ftp://x.test/f)
            """
        let block = try #require(ChatMarkdown.blocks(from: source).first)
        #expect(block.text == "ok bad rel abs mail file own data ftp")
        #expect(links(in: block.content) == ["ok": "https://example.com"])
    }

    @Test("Autolinks to the web are links; an e-mail address is text")
    func autolinks() throws {
        let source = "see https://example.org/x?y=1 and www.example.com and <https://angle.test> and a@b.co"
        let block = try #require(ChatMarkdown.blocks(from: source).first)
        #expect(block.text == "see https://example.org/x?y=1 and www.example.com and https://angle.test and a@b.co")
        #expect(links(in: block.content) == [
            "https://example.org/x?y=1": "https://example.org/x?y=1",
            "www.example.com": "http://www.example.com",
            "https://angle.test": "https://angle.test",
        ])
    }

    @Test("An image is its alt text and is never fetched, even inside a link")
    func images() throws {
        let image = try #require(ChatMarkdown.blocks(from: "![diagram](https://example.com/a.png)").first)
        #expect(image.text == "diagram")
        #expect(image.content.runs.allSatisfy { $0.imageURL == nil && $0.link == nil })

        let linked = try #require(
            ChatMarkdown.blocks(from: "[![logo](https://x.test/l.png)](https://example.com)").first)
        #expect(linked.text == "logo")
        #expect(links(in: linked.content) == ["logo": "https://example.com"])
    }

    @Test("Paths to Host images are marked; web images, web links and commands are not")
    func imagePaths() throws {
        let source = """
            Shots: `/tmp/a.png`, [the shot](/tmp/b%20c.png), ![](shots/d.png), ![alt](/tmp/e.png) \
            and /tmp/f.png. Web: [w](https://x.test/g.png) ![web](https://x.test/h.png) `ls /tmp/i.png` \
            [![logo](/tmp/j.png)](https://example.com)
            """
        let block = try #require(ChatMarkdown.blocks(from: source).first)
        #expect(ChatImageLink.paths(in: block.content) == [
            "/tmp/a.png", "/tmp/b c.png", "shots/d.png", "/tmp/e.png", "/tmp/f.png",
        ])
        // An image without alt text reads as its file's name.
        #expect(block.text.contains(", d.png, alt and /tmp/f.png."))
        #expect(!block.text.contains("\u{FFFC}"))
        #expect(links(in: block.content) == ["w": "https://x.test/g.png", "logo": "https://example.com"])
        let marked = block.content.runs.compactMap { run in
            run[ChatImageLink.PathAttribute.self].map { (String(block.content[run.range].characters), $0) }
        }
        #expect(marked.map(\.0) == ["/tmp/a.png", "the shot", "d.png", "alt", "/tmp/f.png"])
    }

    @Test("A table cell marks its image paths")
    func imagePathInTable() throws {
        let block = try #require(ChatMarkdown.blocks(from: "| Shot |\n| - |\n| `/tmp/a.png` |").first)
        let cell = try #require(block.table?.rows[1][0])
        #expect(ChatImageLink.paths(in: cell) == ["/tmp/a.png"])
    }

    @Test("A path that opens an image is a link without code's background; elsewhere it stays code")
    func styledImagePaths() throws {
        let block = try #require(ChatMarkdown.blocks(from: "see `/tmp/a.png` and `b()`").first)
        let opening = ChatMarkdownView.styled(block.content, in: .body, opensImages: true)
        let path = try #require(opening.runs.first { $0[ChatImageLink.PathAttribute.self] != nil })
        #expect(path.link.flatMap(ChatImageLink.path(opening:)) == "/tmp/a.png")
        #expect(path.backgroundColor == nil)
        #expect(path.inlinePresentationIntent == .code)
        let code = try #require(opening.runs.first { String(opening[$0.range].characters) == "b()" })
        #expect(code.backgroundColor != nil && code.link == nil)

        let closed = ChatMarkdownView.styled(block.content, in: .body)
        #expect(closed.runs.allSatisfy { $0.link == nil })
        #expect(closed.runs.filter { $0.backgroundColor != nil }.count == 2)
    }

    @Test("A fenced block of absolute image paths marks every line, without its indent")
    func codeBlockOfImagePaths() throws {
        let source = """
            ```
            /Users/dev/Desktop/Screenshot 2026-11-11 at 10.00.00.png
              /tmp/shots/b.PNG
            ~/shots/c.webp
            ```
            """
        let block = try #require(ChatMarkdown.blocks(from: source).first)
        #expect(block.kind == .code(language: nil))
        #expect(String(block.content.characters) == block.text)
        let paths = ["/Users/dev/Desktop/Screenshot 2026-11-11 at 10.00.00.png", "/tmp/shots/b.PNG", "~/shots/c.webp"]
        #expect(ChatImageLink.paths(in: block.content) == paths)
        #expect(marked(in: block.content).map(\.text) == paths)
        #expect(block.content.runs.allSatisfy { $0.inlinePresentationIntent == nil && $0.link == nil })
    }

    @Test("A code block marks only the lines that are image paths on their own, in any language")
    func codeBlockMixingPathsAndCode() throws {
        let source = """
            ```sh
            # screenshots
            /tmp/a.png
            cp a.png b.png
            UIImage(named: "a.png")
            shots/relative.png
            /tmp/report.pdf
            /tmp/a.png
            ```
            """
        let block = try #require(ChatMarkdown.blocks(from: source).first)
        #expect(block.kind == .code(language: "sh"))
        #expect(String(block.content.characters) == block.text)
        #expect(marked(in: block.content).map(\.text) == ["/tmp/a.png", "shots/relative.png", "/tmp/a.png"])
        #expect(ChatImageLink.paths(in: block.content) == ["/tmp/a.png", "shots/relative.png"])
    }

    @Test("File paths open from prose, code and links, with a line number or anchor or not, without turning words, commands or web links into files")
    func codeBlockWithoutImagePaths() throws {
        let source = """
            Saved out/report.csv, /tmp/log and ~/out/report. See [the report](out/my%20report), `scripts/Makefile`, Sources/App.swift:12 or `Sources/App.swift:12:5`. Links: [a](src/a.ts#L12), [b](file:///tmp/x/Faqs.tsx#L65-L75), [c](CONTEXT.md:11) and [d](docs/guide.md#install), not [e](tel:123). Not report, `README.md`, `self.view`, 15 KB/s, herdr/tmux, `PreToolUse`, `0.1.24`, `/compact` or https://host/out/file.

            ```swift
            let image = UIImage(named: "a.png")
            ```

            ```
            cp a.png b.png
            pwd
            /tmp/report.pdf
            docs/README.md
            Sources/App.swift:40-52
            ```
            """
        let blocks = ChatMarkdown.blocks(from: source).map { ChatFileLink.enabling(in: $0.content, enabled: true) }
        let links = blocks.map { content in
            content.runs.compactMap { run in
                run.link.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.first?.value }
                    .map { (String(content[run.range].characters), $0) }
            }
        }
        #expect(links.map { $0.map { $0.1 } } == [
            [
                "out/report.csv", "/tmp/log", "~/out/report", "out/my report", "scripts/Makefile", "Sources/App.swift", "Sources/App.swift",
                "src/a.ts", "/tmp/x/Faqs.tsx", "CONTEXT.md", "docs/guide.md",
            ],
            [], ["/tmp/report.pdf", "docs/README.md", "Sources/App.swift"],
        ])
        #expect(links.flatMap { $0.map { $0.0 } }.filter { $0.contains(":") } == ["Sources/App.swift:12", "Sources/App.swift:12:5", "Sources/App.swift:40-52"])
        #expect(ChatMarkdown.blocks(from: source).allSatisfy { $0.content.runs.allSatisfy { $0.link?.scheme != "heeler-chat-file" } })
    }

    @Test("A code block's image path lines are links only where Chat can open images")
    func styledCodeBlock() throws {
        let block = try #require(ChatMarkdown.blocks(from: "```\nls shots\n/tmp/a.png\n```").first)
        let opening = ChatMarkdownView.codeText(block.content, opensImages: true)
        let linked = opening.runs.filter { $0.link != nil }
        #expect(linked.map { String(opening[$0.range].characters) } == ["/tmp/a.png"])
        #expect(linked.first?.link.flatMap(ChatImageLink.path(opening:)) == "/tmp/a.png")
        // The block keeps its face and background: no run font, code intent
        // or background of its own.
        #expect(opening.runs.allSatisfy { $0.font == nil && $0.backgroundColor == nil })
        #expect(opening.runs.allSatisfy { $0.inlinePresentationIntent == nil })

        let closed = ChatMarkdownView.codeText(block.content, opensImages: false)
        #expect(closed.runs.allSatisfy { $0.link == nil })
        #expect(String(closed.characters) == block.text)
    }

    @Test("A footnote reference keeps its text and loses its relative link")
    func footnote() throws {
        let blocks = ChatMarkdown.blocks(from: "text[^1]\n\n[^1]: note")
        #expect(blocks.map(\.text) == ["text^1"])
        let block = try #require(blocks.first)
        #expect(links(in: block.content).isEmpty)
    }

    @Test("A list item's content holds the text without its marker")
    func listItemContent() throws {
        let block = try #require(ChatMarkdown.blocks(from: "7. **seven**").first)
        #expect(block.kind == .listItem(marker: "7."))
        #expect(block.text == "7. seven")
        #expect(intents(in: block.content) == [Styled("seven", .stronglyEmphasized)])
    }

    @Test("Code, tables and HTML are plain text without styles")
    func verbatimBlocksArePlain() {
        let blocks = ChatMarkdown.blocks(from: "```\n**x**\n```\n\n| **a** |\n| - |\n\n<div>*y*</div>")
        #expect(blocks.map(\.text) == ["**x**", "| **a** |\n| - |", "<div>*y*</div>"])
        for block in blocks {
            #expect(block.content == AttributedString(block.text))
        }
    }

    @Test("A source over 48 KB is one plain paragraph, as written")
    func oversizedSource() throws {
        let unit = "## Heading\n\n**bold** and `code` with a [link](https://example.com).\r\n\n"
        let source = String(repeating: unit, count: 60 * 1_024 / unit.utf8.count + 1)
        #expect(source.utf8.count >= 60 * 1_024)
        let blocks = ChatMarkdown.blocks(from: source)
        #expect(blocks == [ChatMarkdownBlock(kind: .paragraph, content: AttributedString(source), text: source)])
    }

    @Test("Syntax highlighter tokenizes Swift, JSON, shell, and diff blocks cleanly")
    func codeSyntaxHighlighting() {
        #expect(ChatCodeSyntaxHighlighter.canonicalLanguage("Swift") == "swift")
        #expect(ChatCodeSyntaxHighlighter.canonicalLanguage("tsx") == "javascript")
        #expect(ChatCodeSyntaxHighlighter.canonicalLanguage("py") == "python")
        #expect(ChatCodeSyntaxHighlighter.canonicalLanguage("plaintext") == nil)
        #expect(ChatCodeSyntaxHighlighter.canonicalLanguage(nil) == nil)

        let swift = """
            @MainActor
            func compute(count: Int) -> String {
                // fast path
                return "ok \\(count)"
            }
            """
        let swiftSpans = ChatCodeSyntaxHighlighter.tokenize(swift, family: .swift)
        #expect(swiftSpans.contains { $0.kind == .attribute })
        #expect(swiftSpans.contains { $0.kind == .keyword })
        #expect(swiftSpans.contains { $0.kind == .typeName })
        #expect(swiftSpans.contains { $0.kind == .comment })
        #expect(swiftSpans.contains { $0.kind == .string })

        let highlighted = ChatCodeSyntaxHighlighter.highlight(AttributedString(swift), language: "swift")
        #expect(String(highlighted.characters) == swift)
        #expect(highlighted.runs.contains { $0.foregroundColor != nil })

        let untagged = ChatCodeSyntaxHighlighter.highlight(AttributedString(swift), language: nil)
        #expect(untagged.runs.allSatisfy { $0.foregroundColor == nil })

        let json = #"{"name": "kevin", "build": 62, "valid": true}"#
        let jsonSpans = ChatCodeSyntaxHighlighter.tokenize(json, family: .json)
        #expect(jsonSpans.contains { $0.kind == .typeName })
        #expect(jsonSpans.contains { $0.kind == .string })
        #expect(jsonSpans.contains { $0.kind == .number })
        #expect(jsonSpans.contains { $0.kind == .keyword })

        let diff = """
            @@ -1,2 +1,2 @@
            -old line
            +new line
            """
        let diffSpans = ChatCodeSyntaxHighlighter.tokenize(diff, family: .diff)
        #expect(diffSpans.map(\.kind) == [.typeName, .diffRemoved, .diffAdded])
    }

    @Test("File name syntax resolution and extended language families")
    func fileSyntaxHighlightingFamilyAndNewLanguages() {
        #expect(ChatCodeSyntaxHighlighter.family(forFileName: "AgySwarm.swift") == .swift)
        #expect(ChatCodeSyntaxHighlighter.family(forFileName: "Sources/Heeler/Chat/ChatRow.swift") == .swift)
        #expect(ChatCodeSyntaxHighlighter.family(forFileName: "Dockerfile") == .shell)
        #expect(ChatCodeSyntaxHighlighter.family(forFileName: "Dockerfile.prod") == .shell)
        #expect(ChatCodeSyntaxHighlighter.family(forFileName: "Makefile") == .shell)
        #expect(ChatCodeSyntaxHighlighter.family(forFileName: ".zshrc") == .shell)
        #expect(ChatCodeSyntaxHighlighter.family(forFileName: "Package.resolved") == .json)
        #expect(ChatCodeSyntaxHighlighter.family(forFileName: "flake.lock") == .json)
        #expect(ChatCodeSyntaxHighlighter.family(forFileName: "Gemfile") == .ruby)
        #expect(ChatCodeSyntaxHighlighter.family(forFileName: "Podfile") == .ruby)
        #expect(ChatCodeSyntaxHighlighter.family(forFileName: ".env.local") == .ini)
        #expect(ChatCodeSyntaxHighlighter.family(forFileName: "index.html") == .markup)
        #expect(ChatCodeSyntaxHighlighter.family(forFileName: "styles.scss") == .css)
        #expect(ChatCodeSyntaxHighlighter.family(forFileName: "main.tf") == .hcl)
        #expect(ChatCodeSyntaxHighlighter.family(forFileName: "init.lua") == .lua)
        #expect(ChatCodeSyntaxHighlighter.family(forFileName: "index.php") == .php)
        #expect(ChatCodeSyntaxHighlighter.family(forFileName: "config.yml") == .yaml)
        #expect(ChatCodeSyntaxHighlighter.family(forFileName: "README.md") == nil)
        #expect(ChatCodeSyntaxHighlighter.family(forFileName: "notes.txt") == nil)

        let html = "<!-- note --><div class=\"card\">Hello</div>"
        let htmlSpans = ChatCodeSyntaxHighlighter.tokenize(html, family: .markup)
        #expect(htmlSpans.contains { $0.kind == .comment })
        #expect(htmlSpans.contains { $0.kind == .keyword })
        #expect(htmlSpans.contains { $0.kind == .attribute })
        #expect(htmlSpans.contains { $0.kind == .string })

        let css = "/* theme */ @media screen { .card { color: #ff8800; padding: 12px; } }"
        let cssSpans = ChatCodeSyntaxHighlighter.tokenize(css, family: .css)
        #expect(cssSpans.contains { $0.kind == .comment })
        #expect(cssSpans.contains { $0.kind == .keyword })
        #expect(cssSpans.contains { $0.kind == .typeName })
        #expect(cssSpans.contains { $0.kind == .number })

        let ini = "# comment\n[server]\nport = 8080\nenabled = true\n"
        let iniSpans = ChatCodeSyntaxHighlighter.tokenize(ini, family: .ini)
        #expect(iniSpans.contains { $0.kind == .comment })
        #expect(iniSpans.contains { $0.kind == .typeName })
        #expect(iniSpans.contains { $0.kind == .attribute })
        #expect(iniSpans.contains { $0.kind == .number })
        #expect(iniSpans.contains { $0.kind == .keyword })

        let yaml = "service:\n  replicas: 3\n  enabled: true\n"
        let yamlSpans = ChatCodeSyntaxHighlighter.tokenize(yaml, family: .yaml)
        #expect(yamlSpans.contains { $0.kind == .typeName })
        #expect(yamlSpans.contains { $0.kind == .number })
        #expect(yamlSpans.contains { $0.kind == .keyword })
    }

    @Test("HostFilePreview computes syntax spans off-main and HostFileTextView applies them safely")
    @MainActor
    func hostFilePreviewAndTextViewSyntaxHighlighting() async {
        let source = """
            // Emoji safety: 🚀
            @MainActor
            struct AgySwarm {
                let count: Int = 42
                let title = "Kevin"
            }
            """
        let swiftDoc = await HostFilePreview.document(
            from: Data(source.utf8), portion: .whole, kind: .other, fileName: "AgySwarm.swift")
        #expect(swiftDoc.text == source)
        #expect(swiftDoc.markdown == nil)
        #expect(!swiftDoc.syntaxSpans.isEmpty)

        let font = HostFileTextView.defaultFont()
        let attributed = HostFileTextView.attributedText(for: swiftDoc.text, spans: swiftDoc.syntaxSpans, font: font)
        #expect(attributed.string == source)
        var sawNonLabelColor = false
        attributed.enumerateAttribute(
            .foregroundColor,
            in: NSRange(location: 0, length: attributed.length)
        ) { value, _, _ in
            if let color = value as? UIColor, color != UIColor.label {
                sawNonLabelColor = true
            }
        }
        #expect(sawNonLabelColor)

        let plainDoc = await HostFilePreview.document(
            from: Data("just plain text".utf8), portion: .whole, kind: .other, fileName: "notes.txt")
        #expect(plainDoc.syntaxSpans.isEmpty)

        let mdDoc = await HostFilePreview.document(
            from: Data("# Heading\n\nBody".utf8), portion: .whole, kind: .markdown, fileName: "README.md")
        #expect(mdDoc.markdown != nil)
        #expect(mdDoc.syntaxSpans.isEmpty)
    }

    @Test("Incremental streaming Markdown matches full ChatMarkdown.blocks(from:) across complex documents")
    func incrementalStreamingMarkdownMatchesFullParse() {
        let chunks: [String] = [
            String(repeating: "This is an opening analytical paragraph with **bold** and `inline_code` tokens. ", count: 9),
            "\n\n## Section Two\n\nSecond paragraph explaining the architecture with [a web link](https://example.com).",
            "\n\n```swift\nfunc fastPath() -> Int {\n    return 42\n",
            "}\n```",
            "\n\nAfter the fenced code block, streaming continues",
            " mid-paragraph with more tokens and `code`.",
            "\n\n- bullet one\n- bullet two\n  continued bullet",
            "\n\n> quoted block line\n> second quoted line",
            "\n\nFinal top-level paragraph after quote and list.",
            "\n\n| Col A | Col B |\n| --- | --- |\n| 1 | 2 |",
            "\n\nClosing paragraph after table.",
            "\n\nSee [ref] for details.\n\n[ref]: https://example.com/ref",
        ]

        var source = ""
        var state: ChatMarkdown.IncrementalState? = nil
        var usedIncrementalState = false
        for chunk in chunks {
            source += chunk
            let (incremental, nextState) = ChatMarkdown.blocksIncremental(from: source, previousState: state)
            let full = ChatMarkdown.blocks(from: source)
            #expect(incremental == full, "Mismatch after appending chunk: \(chunk.prefix(40))")
            if nextState != nil { usedIncrementalState = true }
            state = nextState
        }
        #expect(usedIncrementalState, "Expected incremental state to engage on multi-paragraph stream")
    }

    @Test("Code is colored by its language and keeps its image links")
    @MainActor
    func codeIsHighlightedByItsLanguageAndKeepsItsLinks() throws {
        func code(_ source: String, canOpenImages: Bool = false) throws -> NSAttributedString {
            let typography = ChatMarkdownNativeTypography(
                traits: .current, isMuted: false, canOpenImages: canOpenImages, canOpenFiles: false)
            let prepared = ChatMarkdownNativePreparedBlock.build(
                from: try #require(ChatMarkdown.blocks(from: source).first), payload: nil,
                fonts: ChatMarkdownNativeFontPack(typography: typography))
            guard case .code(let text, _, _) = prepared else { throw CancellationError() }
            return text
        }
        func colors(in text: NSAttributedString) -> Set<UIColor> {
            var found: Set<UIColor> = []
            text.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: text.length)) { value, _, _ in
                if let color = value as? UIColor { found.insert(color) }
            }
            return found
        }
        let body = "let path = \"/var/empty/shot.png\""
        #expect(try colors(in: code("```swift\n\(body)\n```")).count > 1)
        #expect(try colors(in: code("```\n\(body)\n```")) == [.label])

        // Only a line that is a path opens its image; a path quoted inside code stays code.
        let linked = try code("```swift\n\(body)\n/var/empty/line.png\n```", canOpenImages: true)
        var links: [String: String] = [:]
        linked.enumerateAttribute(.link, in: NSRange(location: 0, length: linked.length)) { value, range, _ in
            guard let url = value as? URL else { return }
            links[(linked.string as NSString).substring(with: range)] = ChatImageLink.opening(url)?.path
        }
        #expect(links == ["/var/empty/line.png": "/var/empty/line.png"])
    }

    @Test("A source of exactly 48 KB still parses; one byte more does not")
    func sizeBoundary() throws {
        let head = "# Head\n\n"
        let filler = String(repeating: "x", count: ChatMarkdown.maximumSourceBytes - head.utf8.count)
        let atLimit = head + filler
        #expect(atLimit.utf8.count == ChatMarkdown.maximumSourceBytes)
        #expect(ChatMarkdown.blocks(from: atLimit).first?.kind == .heading(level: 1))

        let overLimit = atLimit + "x"
        let blocks = ChatMarkdown.blocks(from: overLimit)
        #expect(blocks.count == 1)
        #expect(blocks.first?.kind == .paragraph)
        #expect(blocks.first?.text == overLimit)
    }

    @Test("OMP AWS SSO link parses, preserves empty-label links, and lays out in ChatMarkdownView")
    @MainActor
    func ompAWSSSOLinkParsesAndRendersInChatMarkdownView() throws {
        let ssoURL =
            "https://eu-west-1.signin.aws/platform/authorize?request_uri=urn%3Aietf%3Aparams%3Aoauth%3Arequest_uri%3AAAAAADmt"
            + "leS0xNTY2OTY3OTkzQQpJVy-dtdArhlSxoCjp-NpyS1vn3_pOt1RWDr_y7jhDp3ChqTQy4-lSANdlDzWlC3F8pl5UHPQNFFPvmuxbFLfxHi9kSf"
            + "m1SZDJWhqYYiaiRh19VBQashg2RwvxarTbxvC29MvZv3Kxn8jL5VpUDJ4rVBQdlKZNBjeWurajOsA0Eckk1z7u6v8hIeYaho9qVWsPEPLjVMrVT"
        let source = """
            📱 **Fresh `tt-dev` AWS SSO link** (autofills code `VTMG-WTDH`):

            \(ssoURL)
            """
        let blocks = ChatMarkdown.blocks(from: source)
        #expect(blocks.count == 2)
        #expect(blocks[1].hasAnyLinks)
        #expect(links(in: blocks[1].content) == [ssoURL: ssoURL])

        // Empty-label links like `[](https://...)` stay visible and clickable outside code.
        let emptyLabelSource = """
            Open [](https://example.com/sso?a=1) or `[](https://example.com/inline-code)`.

            ```
            [](https://example.com/fenced-code)
            ```
            """
        let emptyBlocks = ChatMarkdown.blocks(from: emptyLabelSource)
        #expect(emptyBlocks.count == 2)
        #expect(links(in: emptyBlocks[0].content) == ["https://example.com/sso?a=1": "https://example.com/sso?a=1"])
        #expect(emptyBlocks[0].text.contains("[](https://example.com/inline-code)"))
        #expect(emptyBlocks[1].text == "[](https://example.com/fenced-code)")

        // Render the exact mixed native + SwiftUI link ChatMarkdownView in a real UIHostingController
        // at iPhone width and confirm the long URL block produces real multi-line height.
        let host = UIHostingController(
            rootView: ChatMarkdownView(blocks: blocks)
                .frame(width: 360, alignment: .leading))
        host.view.frame = CGRect(x: 0, y: 0, width: 360, height: 1000)
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        let fitted = host.sizeThatFits(in: CGSize(width: 360, height: CGFloat.greatestFiniteMagnitude))
        #expect(fitted.height > 100, "Expected multi-line AWS SSO link to lay out with height > 100pt, got \(fitted.height)")
    }

    @Test("LaTeX inline and display math renders symbols, scripts, fractions, and styles")
    @MainActor
    func latexMathRendersSymbolsScriptsAndDisplayBlocks() throws {
        let screenshotReply = """
            In **2026**, Alman and Song gave an algorithm with $\\omega = 9/4$ and $N^{o(1)}$ overhead for $N \\times N$ matrices, improving $N^\\beta$ down to $N^{0.49}$.

            - **Exact bound:** **$O(N^2)$** via $N^2(1 + O(N^{-\\lambda}))$ for $Q \\le N^C$
            - **Log factor:** $O(N^2 \\log Q / \\log N)$ with $C_\\delta = \\exp(O(\\delta^{-3/2} \\log(1/\\delta)))$ and $C \\ge 184{,}801$
            - **Blocks:** $\\frac{3}{2} N^2$, $X[x\\ y]$, $B^\\top$, and $N^2 \\cdot B$
            """
        let blocks = ChatMarkdown.blocks(from: screenshotReply)
        #expect(blocks.count == 4)

        // Paragraph 0: Greek, superscripts, operators, no raw TeX delimiters.
        let p0 = blocks[0]
        #expect(p0.text.contains("ω = 9/4"))
        #expect(p0.text.contains("No(1)"))
        #expect(p0.text.contains("N × N"))
        #expect(p0.text.contains("Nβ"))
        #expect(p0.text.contains("N0.49"))
        #expect(!p0.text.contains("$"))
        #expect(!p0.text.contains("\\"))
        #expect(p0.hasAnyInlineIntent)

        let p0Superscripts = p0.content.runs
            .filter { $0[ChatMathScriptAttribute.self] == .superscript }
            .map { String(p0.content[$0.range].characters) }
        #expect(p0Superscripts == ["o(1)", "β", "0.49"])

        // List item 1: Bold `$O(N^2)$`, negative exponent, inequality.
        let li1 = blocks[1]
        #expect(li1.text.contains("O(N2)"))
        #expect(li1.text.contains("N2(1 + O(N−λ))"))
        #expect(li1.text.contains("Q ≤ NC"))
        let boldSupRuns = li1.content.runs.filter {
            $0[ChatMathScriptAttribute.self] == .superscript
                && $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true
        }
        #expect(boldSupRuns.map { String(li1.content[$0.range].characters) } == ["2"])

        // List item 2: Subscript, exp, fractional negative exponent, grouped comma.
        let li2 = blocks[2]
        #expect(li2.text.contains("O(N2 log Q / log N)"))
        #expect(li2.text.contains("Cδ = exp(O(δ−3/2 log(1/δ)))"))
        #expect(li2.text.contains("C ≥ 184,801"))
        let li2Subscripts = li2.content.runs
            .filter { $0[ChatMathScriptAttribute.self] == .subscriptLevel }
            .map { String(li2.content[$0.range].characters) }
        #expect(li2Subscripts == ["δ"])

        // List item 3: Fraction, explicit backslash-space, transpose, cdot.
        let li3 = blocks[3]
        #expect(li3.text.contains("3/2 N2"))
        #expect(li3.text.contains("X[x y]"))
        #expect(li3.text.contains("B⊤"))
        #expect(li3.text.contains("N2 · B"))

        // Display math (`$$...$$` and `\[...\]`), compound fractions, roots, blackboard bold, inline `\(...\)`.
        let displaySource = """
            The identity is:
            $$
            \\frac{a + b}{c + d} = \\sqrt{x^2 + 1} + \\sqrt[3]{N} \\in \\mathbb{R}
            $$
            And inline \\(\\alpha_i + \\beta_j\\) plus:

            \\[E = mc^2\\]
            """
        let displayBlocks = ChatMarkdown.blocks(from: displaySource)
        #expect(displayBlocks.count == 4)
        #expect(displayBlocks[0].text == "The identity is:")
        #expect(displayBlocks[1].isDisplayMath)
        #expect(displayBlocks[1].text == "(a + b)/(c + d) = √(x2 + 1) + 3√N ∈ ℝ")
        #expect(displayBlocks[2].text == "And inline αi + βj plus:")
        #expect(displayBlocks[3].isDisplayMath)
        #expect(displayBlocks[3].text == "E = mc2")

        // GFM tables render math inside cells and keep clean plain text.
        let tableSource = """
            | Metric | Formula |
            | --- | --- |
            | Cost | $O(N^2 \\log N)$ |
            """
        let tableBlock = try #require(ChatMarkdown.blocks(from: tableSource).first)
        let table = try #require(tableBlock.table)
        let formulaCell = table.rows[1][1]
        #expect(String(formulaCell.characters) == "O(N2 log N)")
        #expect(formulaCell.runs.contains { $0[ChatMathScriptAttribute.self] == .superscript })
        #expect(!tableBlock.text.contains("\u{E000}"))
        #expect(tableBlock.text.contains("O(N2 log N)"))

        // Verify CoreText NSAttributedString applies real baselineOffset & smaller script font.
        let typography = ChatMarkdownNativeTypography(
            size: .large,
            percent: 100,
            reading: .inherited,
            chatFont: .system,
            colorScheme: .dark,
            density: AgentDisplayDensity.defaultValue,
            themeColors: .system,
            displayScale: 2,
            isMuted: false,
            usesFootnoteScale: false,
            nextLineGap: 2,
            blankLineGap: 10,
            aboveHeadingGap: 14,
            belowHeadingGap: 6,
            standardIndent: 16,
            minimumColumnWidth: 72)
        let fonts = ChatMarkdownNativeFontPack(typography: typography)
        let nativeAttr = fonts.attributedString(
            runs: ChatMarkdownBlockPayload.runs(of: li2.content),
            plainText: String(li2.content.characters),
            hasAnyInlineIntent: li2.hasAnyInlineIntent,
            baseFont: fonts.body,
            baseColor: .label)
        var sawPositiveOffset = false
        var sawNegativeOffset = false
        var sawSmallerFont = false
        nativeAttr.enumerateAttributes(in: NSRange(location: 0, length: nativeAttr.length)) { attrs, _, _ in
            if let offset = attrs[.baselineOffset] as? CGFloat {
                if offset > 0 { sawPositiveOffset = true }
                if offset < 0 { sawNegativeOffset = true }
                if let f = attrs[.font] as? UIFont, f.pointSize < fonts.body.pointSize {
                    sawSmallerFont = true
                }
            }
        }
        #expect(sawPositiveOffset)
        #expect(sawNegativeOffset)
        #expect(sawSmallerFont)

        // Verify SwiftUI Text styling paths also apply baselineOffset.
        let swiftUIStyled = ChatMarkdownView.styled(li2.content, in: .body)
        #expect(swiftUIStyled.runs.contains { ($0.baselineOffset ?? 0) > 0 })
        #expect(swiftUIStyled.runs.contains { ($0.baselineOffset ?? 0) < 0 })

        let mixedCodeAndMath = try #require(ChatMarkdown.blocks(from: "Run `bench` in $O(N^2)$ time.").first)
        let mixed = fonts.attributedString(
            runs: ChatMarkdownBlockPayload.runs(of: mixedCodeAndMath.content),
            plainText: mixedCodeAndMath.text,
            hasAnyInlineIntent: mixedCodeAndMath.hasAnyInlineIntent,
            baseFont: fonts.body,
            baseColor: .label)
        var raised = ""
        var tinted = ""
        mixed.enumerateAttributes(in: NSRange(location: 0, length: mixed.length)) { attributes, range, _ in
            let text = (mixed.string as NSString).substring(with: range)
            if let offset = attributes[.baselineOffset] as? CGFloat, offset > 0 { raised += text }
            if attributes[.backgroundColor] != nil { tinted += text }
        }
        #expect(raised == "2")
        #expect(tinted == "bench")
    }

    @Test("LaTeX math leaves currency, shell variables, escaped brackets, and code untouched")
    func latexMathIgnoresCurrencyShellVarsAndCode() throws {
        let source = """
            Costs $5 and $10 (or $5-$10, $100 total), and $50 in $O(N^2)$ time.

            Shell vars $HOME and $PATH or $HOME/$PATH and escaped \\$x^2\\$ and \\[1\\] stay literal.

            Inline `$x^2$` and fenced:

            ```tex
            $N^2 + \\omega$
            $$\\frac{1}{2}$$
            ```
            """
        let blocks = ChatMarkdown.blocks(from: source)
        #expect(blocks.count == 4)
        #expect(blocks[0].text == "Costs $5 and $10 (or $5-$10, $100 total), and $50 in O(N2) time.")
        #expect(blocks[1].text == "Shell vars $HOME and $PATH or $HOME/$PATH and escaped $x^2$ and [1] stay literal.")
        #expect(blocks[2].text == "Inline $x^2$ and fenced:")
        #expect(blocks[3].kind == .code(language: "tex"))
        #expect(blocks[3].text == "$N^2 + \\omega$\n$$\\frac{1}{2}$$")
    }

    @Test("Incremental Markdown parse matches full parse with multi-line display math")
    func incrementalParseMatchesFullParseWithDisplayMath() {
        let prefix = String(repeating: "Intro paragraph with inline $\\omega = 9/4$ and $N^2$. ", count: 14)
        let source = """
            \(prefix)

            $$
            C_\\delta = \\exp(O(\\delta^{-3/2}))

            Q \\le N^C
            $$

            Trailing paragraph with $B^\\top$.
            """
        let full = ChatMarkdown.blocks(from: source)
        let (inc, _) = ChatMarkdown.blocksIncremental(from: source, previousState: nil)
        #expect(inc.map(\.text) == full.map(\.text))
        #expect(inc.map(\.isDisplayMath) == full.map(\.isDisplayMath))
    }

    @MainActor
    @Test("Tall/wide code blocks and tables tile into <= 512x512 visible tiles, recycle on scroll, and release contents on pool reset")
    func tallCodeAndTableSliceIntoStripsAndResetForPool() throws {
        let typography = ChatMarkdownNativeTypography(
            size: .large,
            percent: 100,
            reading: .inherited,
            chatFont: .system,
            colorScheme: .dark,
            density: AgentDisplayDensity.defaultValue,
            themeColors: .system,
            displayScale: 3,
            isMuted: false,
            usesFootnoteScale: false,
            nextLineGap: 2,
            blankLineGap: 10,
            aboveHeadingGap: 14,
            belowHeadingGap: 6,
            standardIndent: 16,
            minimumColumnWidth: 72)

        let viewport = UIScrollView(frame: CGRect(x: 0, y: 0, width: 360, height: 700))
        let docView = ChatMarkdownDocumentUIView(frame: CGRect(x: 0, y: 0, width: 360, height: 100))
        viewport.addSubview(docView)

        // Long first line (1,024 chars) + 999 extra lines exercises both X and Y tiling.
        let longLine = String(repeating: "X", count: 1_024)
        let codeSource = longLine + String(repeating: "\nx", count: 999)
        let codeBlocks = ChatMarkdown.blocks(from: "```swift\n\(codeSource)\n```")

        docView.apply(blocks: codeBlocks, typography: typography)
        let codeDocSize = docView.resolveLayout(forWidth: 360)
        docView.frame = CGRect(origin: .zero, size: codeDocSize)
        viewport.contentSize = codeDocSize
        docView.layoutIfNeeded()

        let card = try #require(docView.codeCardPool.first)
        #expect(!card.isHidden)
        card.layoutIfNeeded()
        card.canvasView.layoutIfNeeded()
        #expect(card.canvasView.layer.contents == nil)

        let initialCodeTiles = card.canvasView.activeStripFrames
        #expect(!initialCodeTiles.isEmpty)
        #expect(initialCodeTiles.allSatisfy {
            $0.width > 0 && $0.width <= ChatMarkdownStripCanvasView.maxTileWidth
                && $0.height > 0 && $0.height <= ChatMarkdownStripCanvasView.maxStripHeight
        })
        let fullCodeArea = card.canvasView.bounds.width * card.canvasView.bounds.height
        let activeCodeArea = initialCodeTiles.reduce(0) { $0 + $1.width * $1.height }
        #expect(activeCodeArea < fullCodeArea * 0.25)

        // Force CoreAnimation draw and verify non-empty backing contents before recycling/reset.
        card.canvasView.displayActiveTilesIfNeeded()
        #expect(card.canvasView.hasAnyStripContents)

        // Vertical scroll recycles top tiles and mounts tiles around y = 6,000.
        viewport.contentOffset = CGPoint(x: 0, y: 6_000)
        let scrolledY = card.canvasView.activeStripFrames
        #expect(!scrolledY.isEmpty)
        #expect(scrolledY.allSatisfy { $0.minY > 0 })
        #expect(scrolledY.contains { $0.minY <= 6_000 && $0.maxY >= 6_000 })

        // Horizontal scroll recycles left tiles and mounts tiles around x = 3,000.
        let codeScrollView = try #require(card.canvasView.superview as? UIScrollView)
        codeScrollView.contentOffset = CGPoint(x: 3_000, y: 0)
        let scrolledXY = card.canvasView.activeStripFrames
        #expect(!scrolledXY.isEmpty)
        #expect(scrolledXY.allSatisfy { $0.minX > 0 })
        #expect(scrolledXY.contains { $0.minX <= 3_000 && $0.maxX >= 3_000 })
        viewport.contentOffset = .zero

        // Wide, tall table (40 columns x 80 rows) exercises 2D tiling + bounded area.
        let header = "| " + (1...40).map { "C\($0)" }.joined(separator: " | ") + " |"
        let sep = "| " + Array(repeating: "---", count: 40).joined(separator: " | ") + " |"
        let rows = (1...80).map { r in
            "| " + (1...40).map { c in "r\(r)c\(c)" }.joined(separator: " | ") + " |"
        }
        let tableBlocks = ChatMarkdown.blocks(from: ([header, sep] + rows).joined(separator: "\n"))

        docView.apply(blocks: tableBlocks, typography: typography)
        let tableDocSize = docView.resolveLayout(forWidth: 360)
        docView.frame = CGRect(origin: .zero, size: tableDocSize)
        viewport.contentSize = tableDocSize
        docView.layoutIfNeeded()

        // Code card was returned to pool and released its drawn tile contents.
        #expect(card.isHidden)
        #expect(card.frame == .zero)
        #expect(!card.hasRetainedPayload)
        #expect(!card.canvasView.hasAnyStripContents)

        let tableScroll = try #require(docView.tableScrollPool.first)
        #expect(!tableScroll.isHidden)
        tableScroll.layoutIfNeeded()
        tableScroll.gridView.layoutIfNeeded()
        #expect(tableScroll.gridView.layer.contents == nil)

        let tableTiles = tableScroll.gridView.activeStripFrames
        #expect(!tableTiles.isEmpty)
        #expect(tableTiles.allSatisfy {
            $0.width > 0 && $0.width <= ChatMarkdownStripCanvasView.maxTileWidth
                && $0.height > 0 && $0.height <= ChatMarkdownStripCanvasView.maxStripHeight
        })
        let fullTableArea = tableScroll.gridView.bounds.width * tableScroll.gridView.bounds.height
        let activeTableArea = tableTiles.reduce(0) { $0 + $1.width * $1.height }
        #expect(activeTableArea < fullTableArea * 0.25)

        tableScroll.gridView.displayActiveTilesIfNeeded()
        #expect(tableScroll.gridView.hasAnyStripContents)

        // Replacing with a plain paragraph resets the pooled table scroll and releases contents.
        let plainBlocks = ChatMarkdown.blocks(from: "Plain paragraph.")
        docView.apply(blocks: plainBlocks, typography: typography)
        let plainSize = docView.resolveLayout(forWidth: 360)
        docView.frame = CGRect(origin: .zero, size: plainSize)
        viewport.contentSize = plainSize
        docView.layoutIfNeeded()

        #expect(tableScroll.isHidden)
        #expect(tableScroll.frame == .zero)
        #expect(!tableScroll.hasRetainedPayload)
        #expect(!tableScroll.gridView.hasAnyStripContents)
    }

    @MainActor
    @Test("Moving an ancestor cell at fixed scroll offset refreshes visible tile coverage for code and tables")
    func ancestorPlacementChangeAtFixedOffsetRefreshesTileCoverage() throws {
        let typography = ChatMarkdownNativeTypography(
            size: .large,
            percent: 100,
            reading: .inherited,
            chatFont: .system,
            colorScheme: .dark,
            density: AgentDisplayDensity.defaultValue,
            themeColors: .system,
            displayScale: 3,
            isMuted: false,
            usesFootnoteScale: false,
            nextLineGap: 2,
            blankLineGap: 10,
            aboveHeadingGap: 14,
            belowHeadingGap: 6,
            standardIndent: 16,
            minimumColumnWidth: 72)

        func verifyPlacementRefresh(blocks: [ChatMarkdownBlock], canvas: (ChatMarkdownDocumentUIView) throws -> ChatMarkdownStripCanvasView) throws {
            let viewport = UIScrollView(frame: CGRect(x: 0, y: 0, width: 360, height: 850))
            let cellContainer = UIView(frame: CGRect(x: 0, y: 740, width: 360, height: 100))
            let docView = ChatMarkdownDocumentUIView(frame: CGRect(x: 0, y: 0, width: 360, height: 100))
            cellContainer.addSubview(docView)
            viewport.addSubview(cellContainer)

            docView.apply(blocks: blocks, typography: typography)
            let docSize = docView.resolveLayout(forWidth: 360)
            cellContainer.frame = CGRect(x: 0, y: 740, width: 360, height: docSize.height)
            docView.frame = CGRect(origin: .zero, size: docSize)
            viewport.contentSize = CGSize(width: 360, height: 740 + docSize.height)
            docView.layoutIfNeeded()

            let targetCanvas = try canvas(docView)
            targetCanvas.superview?.superview?.layoutIfNeeded()
            targetCanvas.layoutIfNeeded()

            let initialMaxY = targetCanvas.activeStripFrames.map(\.maxY).max() ?? 0
            #expect(initialMaxY > 0)
            #expect(initialMaxY <= ChatMarkdownStripCanvasView.maxStripHeight)

            cellContainer.frame.origin.y = 40
            #expect(viewport.contentOffset == .zero)
            let refreshedMaxY = targetCanvas.activeStripFrames.map(\.maxY).max() ?? 0
            #expect(refreshedMaxY >= 810)
        }

        let codeBlocks = ChatMarkdown.blocks(
            from: "```swift\n" + (1...120).map { "let row\($0) = \($0)" }.joined(separator: "\n") + "\n```")
        try verifyPlacementRefresh(blocks: codeBlocks) { docView in
            try #require(docView.codeCardPool.first).canvasView
        }

        let header = "| " + (1...8).map { "C\($0)" }.joined(separator: " | ") + " |"
        let sep = "| " + Array(repeating: "---", count: 8).joined(separator: " | ") + " |"
        let rows = (1...60).map { r in "| " + (1...8).map { c in "r\(r)c\(c)" }.joined(separator: " | ") + " |" }
        let tableBlocks = ChatMarkdown.blocks(from: ([header, sep] + rows).joined(separator: "\n"))
        try verifyPlacementRefresh(blocks: tableBlocks) { docView in
            try #require(docView.tableScrollPool.first).gridView
        }
    }

    /// A run's text and inline intent.
    struct Styled: Equatable, CustomStringConvertible {
        let text: String
        let intent: InlinePresentationIntent?

        init(_ text: String, _ intent: InlinePresentationIntent? = nil) {
            self.text = text
            self.intent = intent
        }

        var description: String { "\(text.debugDescription) \(intent.map { String($0.rawValue) } ?? "-")" }
    }

    /// A run's text, inline intent and font, as `Text` draws it. The test
    /// names the font, since every weighted `Font` prints the same.
    struct Drawn: Equatable, CustomStringConvertible {
        let text: String
        let intent: InlinePresentationIntent?
        let font: String?

        init(_ text: String, _ intent: InlinePresentationIntent?, _ font: String?) {
            self.text = text
            self.intent = intent
            self.font = font
        }

        var description: String {
            "\(text.debugDescription) \(intent.map { String($0.rawValue) } ?? "-") \(font ?? "-")"
        }
    }

    private func intents(in content: AttributedString) -> [Styled] {
        content.runs.map { Styled(String(content[$0.range].characters), $0.inlinePresentationIntent) }
    }

    /// The text of every run marked as an image's path, and its path.
    private func marked(in content: AttributedString) -> [(text: String, path: String)] {
        content.runs.compactMap { run in
            run[ChatImageLink.PathAttribute.self].map { (String(content[run.range].characters), $0) }
        }
    }

    /// The text of every linked run and its URL.
    private func links(in content: AttributedString) -> [String: String] {
        var result: [String: String] = [:]
        for run in content.runs {
            if let link = run.link {
                result[String(content[run.range].characters)] = link.absoluteString
            }
        }
        return result
    }
}

/// What `ChatMarkdownDocumentUIView` gives VoiceOver and a long press where a message is read block by block: a
/// GitHub body, a file preview, a plan. SwiftUI gave each of these for free.
@MainActor
@Suite("Chat Markdown document, block by block")
struct ChatMarkdownDocumentAccessibilityTests {
    private static let source = """
        # Title

        A paragraph with [a link](https://example.com) in it.

        - [ ] Open task
        - [x] Done task
        - Plain item

        > Quoted text

        ---

        ```swift
        let value = 1
        ```

        | Name | Value |
        | --- | --- |
        | Route | [exec](https://example.org/exec) |
        """
    private static let wideTable = """
        | A | B | C | D | E |
        | --- | --- | --- | --- | --- |
        | 1 | 2 | 3 | 4 | 5 |
        """

    private func typography(_ size: UIContentSizeCategory = .large) -> ChatMarkdownNativeTypography {
        ChatMarkdownNativeTypography(
            traits: UITraitCollection(preferredContentSizeCategory: size), isMuted: false, canOpenImages: false,
            canOpenFiles: false)
    }

    private func document(_ blocks: [ChatMarkdownBlock], width: CGFloat = 360) -> ChatMarkdownDocumentUIView {
        let document = ChatMarkdownDocumentUIView()
        show(blocks, in: document, width: width)
        return document
    }

    private func show(
        _ blocks: [ChatMarkdownBlock], in document: ChatMarkdownDocumentUIView, width: CGFloat = 360,
        size: UIContentSizeCategory = .large
    ) {
        document.apply(blocks: blocks, typography: typography(size))
        document.frame = CGRect(origin: .zero, size: document.resolveLayout(forWidth: width))
        document.layoutIfNeeded()
    }

    /// Everything read as text, in order, with the cells of a table that scrolls in its place.
    private func texts(_ document: ChatMarkdownDocumentUIView) -> [UIAccessibilityElement] {
        (document.accessibilityElements ?? []).flatMap { element -> [UIAccessibilityElement] in
            if let grid = element as? ChatMarkdownTableGridUIView {
                return grid.accessibilityElements as? [UIAccessibilityElement] ?? []
            }
            return (element as? UIAccessibilityElement).map { [$0] } ?? []
        }
    }

    @Test func everyBlockIsReadOnItsOwnInOrder() throws {
        let blocks = ChatMarkdown.blocks(from: Self.source)
        let document = document(blocks)
        let elements = texts(document)
        #expect(elements.map(\.accessibilityLabel) == [
            "Title", "A paragraph with a link in it.", "Unchecked, Open task", "Checked, Done task",
            blocks[4].text, "Quoted text", "swift, let value = 1", "Name, Route", "Value, exec",
        ])
        #expect(elements.map { $0.accessibilityTraits.contains(.header) } == [true] + Array(repeating: false, count: 8))

        let frames = elements.map(\.accessibilityFrameInContainerSpace)
        #expect(frames.allSatisfy { $0.width > 0 && $0.height > 0 && document.bounds.insetBy(dx: -1, dy: -1).contains($0) })
        for (index, frame) in frames.enumerated() {
            for other in frames[(index + 1)...] {
                #expect(!frame.insetBy(dx: 0.5, dy: 0.5).intersects(other), "\(frame) covers \(other)")
            }
        }
    }

    @Test func aCodeBlocksCopyButtonIsReachedBeforeItsCode() throws {
        let elements = try #require(document(ChatMarkdown.blocks(from: Self.source)).accessibilityElements)
        let button = try #require(elements.firstIndex { $0 is ChatMarkdownCodeCopyButton })
        #expect((elements[button + 1] as? UIAccessibilityElement)?.accessibilityLabel == "swift, let value = 1")
        #expect((elements[button] as? UIView)?.accessibilityLabel?.isEmpty == false)
    }

    @Test func aBlocksLinksOpenFromItsActions() throws {
        var opened: [String] = []
        let document = document(ChatMarkdown.blocks(from: Self.source))
        document.linkActions = ChatMarkdownLinkActions(
            imageOpener: nil, fileOpener: nil, hostLinkOpener: nil, openURL: { opened.append($0.absoluteString) })
        let actions = texts(document).map { $0.accessibilityCustomActions ?? [] }
        #expect(actions.map { $0.map(\.name) } == [[], ["a link"], [], [], [], [], [], [], ["exec"]])
        for action in actions.joined() {
            #expect(action.actionHandler?(action) == true)
        }
        #expect(opened == ["https://example.com", "https://example.org/exec"])
    }

    @Test func aTableWiderThanTheScreenIsReadInsideItsScrollView() throws {
        let elements = try #require(document(ChatMarkdown.blocks(from: Self.wideTable)).accessibilityElements)
        #expect(elements.count == 1)
        let grid = try #require(elements.first as? ChatMarkdownTableGridUIView)
        let cells = try #require(grid.accessibilityElements as? [UIAccessibilityElement])
        #expect(cells.map(\.accessibilityLabel) == ["A, 1", "B, 2", "C, 3", "D, 4", "E, 5"])
        #expect(cells.allSatisfy { grid.bounds.contains($0.accessibilityFrameInContainerSpace) })
        let last = try #require(cells.last)
        #expect(last.accessibilityFrameInContainerSpace.maxX > 360)
    }

    @Test func aTablesCellsSitOnTheirRowsPastAnEmptyOne() throws {
        let document = document(ChatMarkdown.blocks(from: """
            | A | B |
            | --- | --- |
            | 1 | 2 |
            |  |  |
            | 3 | 4 |
            """))
        let cells = texts(document)
        #expect(cells.map(\.accessibilityLabel) == ["A, 1", "B, 2", "A, 3", "B, 4"])
        let frames = cells.map(\.accessibilityFrameInContainerSpace)
        try #require(frames.count == 4)
        #expect(frames[0].minY > 0 && frames[0].minY == frames[1].minY)
        #expect(frames[2].minY > frames[0].maxY && frames[2].minY == frames[3].minY)
        #expect(abs(frames[3].maxY - document.bounds.height) <= 1)
    }

    /// VoiceOver loses its place when the element it is on goes away.
    @Test func aStreamedTokenKeepsTheElementsAboveIt() throws {
        let settled = ChatMarkdown.blocks(from: Self.source)
        let document = document(settled + ChatMarkdown.blocks(from: "Tail"))
        let before = texts(document)
        show(settled + ChatMarkdown.blocks(from: "Tail grows"), in: document)
        let after = texts(document)
        #expect(after.count == before.count)
        #expect(zip(before, after).dropLast().allSatisfy { $0 === $1 })
        #expect(after.last?.accessibilityLabel == "Tail grows")

        show(settled, in: document, size: .accessibilityLarge)
        let resized = texts(document)
        #expect(resized.map(\.accessibilityLabel) == after.dropLast().map(\.accessibilityLabel))
        #expect(resized[1].accessibilityFrameInContainerSpace.height > after[1].accessibilityFrameInContainerSpace.height)
    }

    @Test func aDocumentWithNothingInItHasNoHeightAndNoElements() {
        let document = document([])
        #expect(document.resolveLayout(forWidth: 360).height == 0)
        #expect(document.accessibilityElements?.isEmpty == true)
    }

    @Test func aLongPressCopiesTheBlockUnderIt() throws {
        let document = document(ChatMarkdown.blocks(from: Self.source))
        let copied = texts(document).prefix(7).map { element in
            let frame = element.accessibilityFrameInContainerSpace
            return document.copyText(at: CGPoint(x: frame.midX, y: frame.midY))
        }
        #expect(copied == [
            "Title", "A paragraph with a link in it.", "Open task", "Done task", "Plain item", "Quoted text", "let value = 1",
        ])
        #expect(document.copyText(at: CGPoint(x: 10, y: document.bounds.maxY + 50)) == nil)
    }
}
