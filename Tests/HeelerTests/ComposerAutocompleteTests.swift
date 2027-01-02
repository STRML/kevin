import Foundation
import Testing

@testable import Heeler

@Suite("Composer @file and snippet autocomplete")
struct ComposerAutocompleteTests {
    @Test func detectsAtFileTriggerAndIgnoresEmailsAndWhitespace() {
        #expect(ChatFileCompletion.detect(draft: "@") == ChatFileCompletion(token: "@", query: ""))
        #expect(ChatFileCompletion.detect(draft: "Look at @Sources/Sw") == ChatFileCompletion(token: "@Sources/Sw", query: "Sources/Sw"))
        #expect(ChatFileCompletion.detect(draft: "(@App.swift") == ChatFileCompletion(token: "@App.swift", query: "App.swift"))
        #expect(ChatFileCompletion.detect(draft: "email user@example.com") == nil)
        #expect(ChatFileCompletion.detect(draft: "@foo ") == nil)
        #expect(ChatFileCompletion.detect(draft: "plain text") == nil)
        #expect(ChatFileCompletion.detect(draft: "") == nil)
    }

    @Test func ranksFileMatchesExactBasenameThenPrefixThenPathThenSubstringAndDedups() {
        let paths = [
            "docs/notes/board-guide.md",
            "Sources/Heeler/Swarm/SwarmBoardView.swift",
            "Sources/Heeler/Swarm/Board.swift",
            "Sources/Heeler/Swarm/Board.swift",
            "Sources/Heeler/Swarm/BoardHelper.swift",
            "board/README.md",
        ]
        let trigger = ChatFileCompletion(token: "@board", query: "board")
        let matches = trigger.matches(in: paths)
        #expect(matches == [
            "docs/notes/board-guide.md",
            "Sources/Heeler/Swarm/Board.swift",
            "Sources/Heeler/Swarm/BoardHelper.swift",
            "board/README.md",
            "Sources/Heeler/Swarm/SwarmBoardView.swift",
        ])

        let exact = ChatFileCompletion(token: "@Board.swift", query: "Board.swift").matches(in: paths)
        #expect(exact.first == "Sources/Heeler/Swarm/Board.swift")
        #expect(exact.count == 1)

        #expect(ChatFileCompletion.insertionText(for: "Sources/App.swift") == "@Sources/App.swift ")
        #expect(ChatFileCompletion.insertionText(for: "docs/my note.md") == "@\"docs/my note.md\" ")
    }

    @Test func extractsRecentFilePathsRelativizedToWorkspaceAndDeduplicates() {
        let editChanges = ChatFileChanges(
            files: [
                ChatFileChange(path: "/var/empty/repo/Sources/A.swift", kind: .updated, added: 1, removed: 0, lineCount: 1),
                ChatFileChange(path: "/var/empty/repo/Sources/B.swift", kind: .created, added: 5, removed: 0, lineCount: 5),
            ],
            directory: "/var/empty/repo")
        let entries: [ChatEntry] = [
            ChatEntry(
                id: ChatEntryID("1"),
                sourceOffset: 0,
                content: .tool(ChatToolActivity(
                    kind: .fileRead, name: "Read", title: "/var/empty/repo/README.md", status: .succeeded))),
            ChatEntry(
                id: ChatEntryID("2"),
                sourceOffset: 10,
                content: .tool(ChatToolActivity(
                    kind: .fileEdit, name: "Edit", title: "Edit files", status: .succeeded, fileChanges: editChanges))),
            ChatEntry(
                id: ChatEntryID("3"),
                sourceOffset: 20,
                content: .tool(ChatToolActivity(
                    kind: .fileRead, name: "Read", title: "/var/empty/repo/Sources/A.swift", status: .succeeded))),
            ChatEntry(
                id: ChatEntryID("4"),
                sourceOffset: 30,
                content: .plan(ChatPlan(text: "plan", filePath: "/var/empty/repo/docs/plan.md", status: .succeeded))),
            ChatEntry(
                id: ChatEntryID("5"),
                sourceOffset: 40,
                content: .user(ChatUserMessage(text: "see image", imagePaths: ["/var/empty/repo/shot.png"]))),
        ]

        let extracted = ChatFilePathExtractor.extractPaths(from: entries, workspaceRoot: "/var/empty/repo")
        #expect(extracted == [
            "shot.png",
            "docs/plan.md",
            "Sources/A.swift",
            "Sources/B.swift",
            "README.md",
        ])
    }

    @Test func matchesSnippetsOnLeadingSlashPreservingOrderAndRankingTitlesFirst() throws {
        let s1 = try Snippet.make(title: "Deploy check", body: "Run all deploy smoke tests")
        let s2 = try Snippet.make(title: "Review PR", body: "Check diff and deploy safety")
        let s3 = try Snippet.make(title: "", body: "deploy now")
        let catalog = [s1, s2, s3]

        #expect(ChatSnippetCompletion.matches(for: "/", in: catalog) == [s1, s2, s3])
        #expect(ChatSnippetCompletion.matches(for: "/dep", in: catalog) == [s1, s3, s2])
        #expect(ChatSnippetCompletion.matches(for: "/usr/bin", in: catalog) == nil)
        #expect(ChatSnippetCompletion.matches(for: "/dep extra", in: catalog) == nil)
        #expect(ChatSnippetCompletion.matches(for: "dep", in: catalog) == nil)
    }

    @Test func suggestionPresentationCombinesCommandsSnippetsAndFileTriggers() throws {
        let commands = ChatCommandMenu.commands(skills: [], agentIsIdle: true, program: .claude)
        let snippet = try Snippet.make(title: "Compact notes", body: "Summarize key decisions cleanly")
        let files = ["Sources/Heeler/Swarm/SwarmContent.swift", "README.md"]

        let slash = AgentComposerSuggestionPresentation.resolve(
            draft: "/comp",
            commandMenu: commands,
            skillsPhase: .loaded,
            skillTriggerPrefixes: ["$"],
            snippets: [snippet],
            filePaths: files)
        #expect(slash == .commands(commands.filter { $0.name == "compact" }, snippets: [snippet]))

        let file = AgentComposerSuggestionPresentation.resolve(
            draft: "Update @Swarm",
            commandMenu: commands,
            skillsPhase: .loaded,
            skillTriggerPrefixes: ["$"],
            snippets: [snippet],
            filePaths: files)
        #expect(file == .files(
            ChatFileCompletion(token: "@Swarm", query: "Swarm"),
            paths: ["Sources/Heeler/Swarm/SwarmContent.swift"]))

        // Unmatched @mention in prose stays quiet instead of nagging.
        let unmatched = AgentComposerSuggestionPresentation.resolve(
            draft: "Ping @nobody",
            commandMenu: commands,
            skillsPhase: .loaded,
            skillTriggerPrefixes: ["$"],
            snippets: [snippet],
            filePaths: files)
        #expect(unmatched == .none)

        // Snippets still complete on leading / even when commandMenu is nil (terminal composer).
        let terminalSnippet = AgentComposerSuggestionPresentation.resolve(
            draft: "/comp",
            commandMenu: nil,
            skillsPhase: nil,
            skillTriggerPrefixes: [],
            snippets: [snippet],
            filePaths: files)
        #expect(terminalSnippet == .commands([], snippets: [snippet]))
    }
}
