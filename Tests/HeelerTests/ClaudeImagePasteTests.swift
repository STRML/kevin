import Testing

@testable import Heeler

/// The expected text is what Claude Code 2.1.319's input box showed for
/// the paste, with each `[Image #N]` back as its path: most shapes were
/// pasted live (2026-11-10), the rest follow its paste handler.
@Suite("Claude image paste")
struct ClaudeImagePasteTests {
    @Test func aPathAloneOnItsLineRunsIntoTheTextBelowIt() {
        #expect(ClaudeImagePaste.recordedText("/tmp/a.png \nwhat changed here ") == "/tmp/a.pngwhat changed here")
        #expect(ClaudeImagePaste.recordedText("/tmp/a.png\nwhat changed here") == "/tmp/a.pngwhat changed here")
    }

    @Test func aPathWithWordsAfterItOnItsLineStaysText() {
        #expect(ClaudeImagePaste.recordedText("/tmp/a.png what changed here ") == nil)
        #expect(ClaudeImagePaste.recordedText("see /tmp/a.png\nhere") == nil)
        #expect(ClaudeImagePaste.recordedText("no image\nat all") == nil)
    }

    @Test func imagesGoBeforeTheTextJoinedBySpaces() {
        #expect(ClaudeImagePaste.recordedText("intro line\n/tmp/a.png\nafter line") == "/tmp/a.pngintro line\nafter line")
        #expect(ClaudeImagePaste.recordedText("hello line\n/tmp/a.png ") == "/tmp/a.pnghello line")
        #expect(ClaudeImagePaste.recordedText("/tmp/a.png \n/tmp/b.jpg \nhello") == "/tmp/a.png /tmp/b.jpghello")
        #expect(ClaudeImagePaste.recordedText("/tmp/a.png /tmp/b.jpg\nhello") == "/tmp/a.png /tmp/b.jpghello")
    }

    @Test func blankLinesGoAndOtherLinesKeepTheirIndent() {
        #expect(
            ClaudeImagePaste.recordedText("/tmp/a.png\n\nhello line\n\n  indented line ")
                == "/tmp/a.pnghello line\n  indented line")
    }

    @Test func anotherPathOnAnImageLineBecomesALineOfText() {
        #expect(ClaudeImagePaste.recordedText("/tmp/a.png /tmp/notes.txt\nhello") == "/tmp/a.png/tmp/notes.txt\nhello")
    }

    @Test func aQuotedOrEscapedPathIsRecordedAsTheFileItNames() {
        #expect(ClaudeImagePaste.recordedText("'/tmp/a shot.png'\nhello") == "/tmp/a shot.pnghello")
        #expect(ClaudeImagePaste.recordedText(#"/tmp/a\ shot.PNG"# + "\nhello") == "/tmp/a shot.PNGhello")
    }

    @Test func parseExtractsImagePathsInPlaceholderOrder() {
        let staged = "/var/folders/rm/2k0dww5x7w145cb1qctpswr80000gn/T//heeler.0puL6rLo/stage-ab86ed77/image.jpg"
        #expect(
            ClaudeImagePaste.parse("\(staged) ")
                == ClaudeImagePaste.Paste(imagePaths: [staged], recordedText: staged))
        #expect(
            ClaudeImagePaste.parse("看看这个报错\n\(staged) /tmp/second.png ")
                == ClaudeImagePaste.Paste(
                    imagePaths: [staged, "/tmp/second.png"],
                    recordedText: "\(staged) /tmp/second.png看看这个报错",
                    remainingLines: ["看看这个报错"]))
        #expect(ClaudeImagePaste.parse("看看这个报错 \(staged) ") == nil)
    }
}

@Suite("Claude input box draft")
struct ClaudeBoxDraftTests {
    private let path = "/Users/me/staged/a.png"

    private func shows(_ pasted: String, onto before: [String] = [], rows: [String], width: Int = 48) -> Bool {
        guard let expected = ClaudeBoxDraft.expectation(afterPasting: pasted, onto: before, program: .claude) else {
            return false
        }
        return ClaudeBoxDraft.matches(expected, rows: rows, width: width)
    }

    private func literal(_ text: String) -> ClaudeBoxDraft.Expectation {
        ClaudeBoxDraft.Expectation(alternatives: [text.map { .character($0) }])
    }

    @Test func textAfterAPathIsComparedExactlyIncludingItsSpaces() {
        #expect(shows("\(path)\necho a b", rows: ["[Image #1] echo a b"]))
        #expect(!shows("\(path)\necho a b", rows: ["[Image #1] echo ab"]))
        #expect(!shows("\(path)\necho ab", rows: ["[Image #1] echo a b"]))
        #expect(shows("\(path)\none\ntwo", rows: ["[Image #1] one", "two"]))
        #expect(!shows("\(path)\none\ntwo", rows: ["[Image #1] onetwo"]))
        #expect(shows("\(path)\n  one  \n\n two ", rows: ["[Image #1] one", "two"]))
    }

    @Test func aRowBreakIsOnlyAWrapWhereTheRowWidthProvesIt() {
        func wraps(_ text: String, _ rows: [String], width: Int) -> Bool {
            ClaudeBoxDraft.matches(literal(text), rows: rows, width: width)
        }
        #expect(wraps("abcdefghijklm", ["abcdefghij", "klm"], width: 10))
        #expect(!wraps("abcdefklm", ["abcdef", "klm"], width: 10))
        #expect(wraps("hello world foo", ["hello world", "foo"], width: 12))
        #expect(!wraps("hello world foo", ["hello world", "foo"], width: 20))
        #expect(wraps("one\ntwo", ["one", "two"], width: 20))
        #expect(!wraps("onetwo", ["one", "two"], width: 20))
    }

    @Test func aPathAloneBecomesOneChipAndTheChipsThatWereThereKeepTheirNumbers() {
        #expect(shows(path, rows: ["[Image #1]"]))
        #expect(shows(path, rows: ["[Image #12]"]))
        #expect(!shows(path, rows: ["[Image]"]))
        #expect(shows(path, onto: ["[Image #1]"], rows: ["[Image #1] [Image #2]"]))
        #expect(!shows(path, onto: ["[Image #1]"], rows: ["[Image #2] [Image #3]"]))
        #expect(!shows(path, onto: ["[Image #1]"], rows: ["[Image #1]"]))
        #expect(!shows(path, rows: ["stranger [Image #1]"]))
        #expect(!shows(path, rows: []))
    }

    @Test func aChipMayWrapAtItsSpaceWhereTheRowProvesIt() {
        #expect(shows(path, rows: ["[Image", "#1]"], width: 8))
        #expect(!shows(path, rows: ["[Image", "#1]"], width: 48))
    }

    @Test func textAfterAPathFollowsItsChip() {
        let paste = "\(path)\nwhat is this"
        #expect(shows(paste, rows: ["[Image #1]what is this"]))
        #expect(shows(paste, rows: ["[Image #1] what is this"]))
        #expect(!shows(paste, rows: ["what is this [Image #1]"]))
    }

    @Test func onlyAnImageSendHasAnExpectedBox() {
        #expect(ClaudeBoxDraft.expectation(afterPasting: "some pasted text", onto: [], program: .claude) == nil)
        #expect(ClaudeBoxDraft.expectation(afterPasting: String(repeating: "x ", count: 900), onto: [], program: .claude) == nil)
        #expect(ClaudeBoxDraft.expectation(afterPasting: "Please inspect cat.png", onto: [], program: .claude) == nil)
        #expect(ClaudeBoxDraft.expectation(afterPasting: path, onto: [], program: .codex) == nil)
        #expect(ClaudeBoxDraft.expectation(afterPasting: " \n ", onto: [], program: .claude) == nil)
    }
}
