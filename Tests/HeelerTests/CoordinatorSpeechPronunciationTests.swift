import Testing

@testable import Heeler

struct CoordinatorSpeechPronunciationTests {
    @Test func fencedCodeBlockIsSilentWhileOutcomeSurvives() {
        let reply = """
            Tests pass on main.
            ```swift
            let total = values.reduce(0, +)
            print(total)
            ```
            The card has the snippet.
            """
        #expect(CoordinatorSpeechPronunciation.normalizeForSpeech(reply) == "Tests pass on main.\nThe card has the snippet.")
    }

    @Test func replyThatIsOnlyCodeSpeaksNothing() {
        let reply = "```\nmake test-app\n```"
        #expect(CoordinatorSpeechPronunciation.normalizeForSpeech(reply).isEmpty)
    }

    @Test func unclosedFenceHidesTheRestOfTheChunk() {
        let reply = "Here is the failing line.\n~~~\nfatalError(\"boom\")"
        #expect(CoordinatorSpeechPronunciation.normalizeForSpeech(reply) == "Here is the failing line.")
    }

    @Test func markdownTableRowsAndSeparatorsAreStripped() {
        let reply = """
            Two sessions are blocked.
            | Session | State |
            | --- | :---: |
            | heeler | blocked |
            --- | ---
            Approve them from the card.
            """
        #expect(CoordinatorSpeechPronunciation.normalizeForSpeech(reply) == "Two sessions are blocked.\nApprove them from the card.")
    }

    @Test func unifiedDiffHeadersAreStripped() {
        let reply = """
            The fix is one line.
            diff --git a/App.swift b/App.swift
            --- a/App.swift
            +++ b/App.swift
            @@ -1,3 +1,3 @@
            Build is green.
            """
        #expect(CoordinatorSpeechPronunciation.normalizeForSpeech(reply) == "The fix is one line.\nBuild is green.")
    }

    @Test func prosePunctuationAndListsSurviveAndStillGetPhonetics() {
        let reply = "- Your omp session is idle.\n---\nThe PR is merged."
        #expect(CoordinatorSpeechPronunciation.normalizeForSpeech(reply)
            == "- Your O M P session is idle.\n---\nThe P R is merged.")
    }
}
