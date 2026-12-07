import Foundation
import Testing

@testable import Heeler

@MainActor
@Suite("Build 84 chat usability upgrades")
struct Build84UsabilityTests {
    // MARK: - Composer Draft Persistence

    @Test func composerDraftPersistenceRoundTripHydratesAndClearsOnSend() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "ComposerDraftStoreTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appending(path: "drafts.json")

        let host = Host.fixture(name: "workstation")
        let agent = ConsoleAgent(
            hostID: host.id,
            hostName: host.displayName,
            agent: Agent(
                terminalID: "term_w1:p1",
                kind: "claude",
                title: "Refactor",
                status: .idle,
                workspaceID: "w1",
                tabID: "w1:t1",
                paneID: "w1:p1",
                cwd: "/tmp/proj",
                revision: 1),
            workspaceLabel: nil,
            repositoryCheckout: nil,
            hostUsername: "dev")

        // 1. Type a draft in session 1 and flush before simulated background eviction.
        let store1 = ComposerDraftStore(fileURL: fileURL, saveDebounce: .seconds(10))
        let console1 = ConsoleStore(composerDrafts: store1)
        let session1 = console1.composerSession(for: agent)
        session1.composer.replaceDraft(with: "Remember to check Swift 6 concurrency")
        console1.flushDrafts()

        // 2. Cold restart with a fresh ComposerDraftStore & ConsoleStore hydrates the draft.
        let store2 = ComposerDraftStore(fileURL: fileURL, saveDebounce: .seconds(10))
        #expect(store2.draft(for: host.id, paneID: "w1:p1") == "Remember to check Swift 6 concurrency")

        let console2 = ConsoleStore(composerDrafts: store2)
        let session2 = console2.composerSession(for: agent)
        #expect(session2.composer.draft == "Remember to check Swift 6 concurrency")

        // 3. Clearing the draft (or sending) removes the persisted entry.
        session2.composer.clearDraft()
        console2.flushDrafts()

        let store3 = ComposerDraftStore(fileURL: fileURL, saveDebounce: .seconds(10))
        #expect(store3.draft(for: host.id, paneID: "w1:p1") == nil)
    }

    @Test func composerDraftStoreClearsEntryAfterSuccessfulSendAndPanePruning() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "ComposerDraftSendTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appending(path: "drafts.json")

        let hostID = UUID()
        let draftStore = ComposerDraftStore(fileURL: fileURL, saveDebounce: .milliseconds(20))
        let transport = ScriptedTransport()
        let composer = AgentComposerStore(target: "w1:p2") { params in
            try await transport.promptAgent(params)
        }
        composer.onDraftChanged = { text in
            draftStore.setDraft(text, for: hostID, paneID: "w1:p2")
        }

        composer.replaceDraft(with: "Ship build 84")
        draftStore.flush()
        #expect(ComposerDraftStore(fileURL: fileURL).draft(for: hostID, paneID: "w1:p2") == "Ship build 84")

        let result = await composer.send()
        #expect(result == .deliveredViaPrompt)
        draftStore.flush()
        #expect(ComposerDraftStore(fileURL: fileURL).draft(for: hostID, paneID: "w1:p2") == nil)

        // Pane pruning removes departed panes while keeping live panes intact.
        draftStore.setDraft("Keep me", for: hostID, paneID: "live-pane")
        draftStore.setDraft("Drop me", for: hostID, paneID: "gone-pane")
        draftStore.pruneAbsentPanes(on: hostID, keeping: ["live-pane"])
        draftStore.flush()

        let reloaded = ComposerDraftStore(fileURL: fileURL)
        #expect(reloaded.draft(for: hostID, paneID: "live-pane") == "Keep me")
        #expect(reloaded.draft(for: hostID, paneID: "gone-pane") == nil)
    }

    // MARK: - Chat Skill Suggestion Fallthrough

    @Test func chatSuggestionsPreserveLeadingSlashCommandsAndFallThroughForDollarAndMidMessageSkills() {
        let codexSkills = [
            AgentSkill(scope: .global, name: "pdf", description: "Read PDFs", commandPrefix: "$"),
            AgentSkill(scope: .project, name: "review", description: "Review diff", commandPrefix: "$"),
        ]
        let codexCommands = ChatCommandMenu.commands(skills: codexSkills, agentIsIdle: true, program: .codex)

        // Leading `/` keeps Chat's command menu.
        let leadingSlash = AgentComposerSuggestionPresentation.resolve(
            draft: "/com",
            commandMenu: codexCommands,
            skillsPhase: .loaded,
            skillTriggerPrefixes: ["$"])
        #expect(leadingSlash == .commands([codexCommands[0]]))

        // Leading `/unknown` while skills are still loading keeps Chat's command menu open.
        let loadingSlash = AgentComposerSuggestionPresentation.resolve(
            draft: "/unloaded",
            commandMenu: codexCommands,
            skillsPhase: .loading,
            skillTriggerPrefixes: ["$"])
        #expect(loadingSlash == .commands([]))

        // Typing `$skill` in Codex Chat falls through to inline skill suggestions.
        let codexDollar = AgentComposerSuggestionPresentation.resolve(
            draft: "$pd",
            commandMenu: codexCommands,
            skillsPhase: .loaded,
            skillTriggerPrefixes: ["$"])
        #expect(codexDollar == .skills(SkillSuggestionTrigger(token: "$pd", prefix: "$")))

        // Typing `$skill` mid-message in Codex Chat also falls through.
        let codexMidDollar = AgentComposerSuggestionPresentation.resolve(
            draft: "Please inspect with $rev",
            commandMenu: codexCommands,
            skillsPhase: .loaded,
            skillTriggerPrefixes: ["$"])
        #expect(codexMidDollar == .skills(SkillSuggestionTrigger(token: "$rev", prefix: "$")))

        // Typing `/skill` mid-message in Claude Chat falls through to inline skill suggestions.
        let claudeSkills = [
            AgentSkill(scope: .global, name: "review", description: "Code review", commandPrefix: "/"),
        ]
        let claudeCommands = ChatCommandMenu.commands(skills: claudeSkills, agentIsIdle: true, program: .claude)
        let midSlash = AgentComposerSuggestionPresentation.resolve(
            draft: "Can you run /rev",
            commandMenu: claudeCommands,
            skillsPhase: .loaded,
            skillTriggerPrefixes: ["/"])
        #expect(midSlash == .skills(SkillSuggestionTrigger(token: "/rev", prefix: "/")))

        // Completing a mid-message suggestion replaces only the trailing token.
        let composer = AgentComposerStore(target: "w1:p1") { _ in throw TransportError.cancelled }
        composer.replaceDraft(with: "Can you run /rev")
        composer.replaceTrailingToken("/rev", with: claudeSkills[0].insertionText)
        #expect(composer.draft == "Can you run /review ")
    }

    // MARK: - OMP Screen Footer Parsing

    @Test func ompScreenFooterParsesNerdUnicodeAndExplicitEfforts() {
        // Nerd Font preset (low thinking slice glyph U+F0A9F).
        let nerdLow = ANSIScreenDecoder.decode(
            "\u{1B}[48;2;15;18;22m\u{E0B6} \u{F0D57} \u{E0B1} \u{F0A9F} GPT-6 Astra \u{E0B1} \u{F014} proj \u{E0B1} \u{F126} main \u{E0B0}\u{1B}[0m──3%────272K─\r\n╰─ "
        )
        let parsedLow = OMPSessionScreen.footerSettings(onScreen: nerdLow)
        #expect(parsedLow?.model == "GPT-6 Astra")
        #expect(parsedLow?.effort == "low")

        // Nerd Font preset (high thinking slice glyph U+F0AA3).
        let nerdHigh = ANSIScreenDecoder.decode(
            "\u{1B}[48;2;15;18;22m\u{E0B6} \u{F0D57} \u{E0B1} \u{F0AA3} GPT-6-Astra \u{E0B1} \u{F014} proj \u{E0B0}\u{1B}[0m──4%────272K─\r\n╰─ "
        )
        let parsedHigh = OMPSessionScreen.footerSettings(onScreen: nerdHigh)
        #expect(parsedHigh?.model == "GPT-6-Astra")
        #expect(parsedHigh?.effort == "high")

        // Unicode preset with low thinking circle glyph (◒).
        let unicodeLow = ANSIScreenDecoder.decode(
            "\u{1B}[48;2;15;18;22m π > ◒ Mock Model > 📁 ~/workspace/repo ▶\u{1B}[0m───8%──128K─\r\n╰─ "
        )
        let parsedUnicode = OMPSessionScreen.footerSettings(onScreen: unicodeLow)
        #expect(parsedUnicode?.model == "Mock Model")
        #expect(parsedUnicode?.effort == "low")

        // Unicode preset with provider suffix preserves `(ZenMux)` as part of the model name.
        let providerModel = ANSIScreenDecoder.decode(
            "\u{1B}[48;2;15;18;22m π-hwa > ⬢ GPT-5.6 Luna (ZenMux) > 📁 ~/proj ▶\u{1B}[0m──4%──200K─\r\n╰─ "
        )
        let parsedProvider = OMPSessionScreen.footerSettings(onScreen: providerModel)
        #expect(parsedProvider?.model == "GPT-5.6 Luna (ZenMux)")
        #expect(parsedProvider?.effort == nil)

        // Explicit inline effort suffix `(high)`.
        let explicitEffort = ANSIScreenDecoder.decode(
            "\u{1B}[48;2;15;18;22m π > Claude Opus 4.6 (high) > 📁 ~/proj ▶\u{1B}[0m──12%──200K─\r\n╰─ "
        )
        let parsedExplicit = OMPSessionScreen.footerSettings(onScreen: explicitEffort)
        #expect(parsedExplicit?.model == "Claude Opus 4.6")
        #expect(parsedExplicit?.effort == "high")

        // Narrow pane with model segment elided returns nil.
        let narrow = ANSIScreenDecoder.decode(
            "\u{1B}[48;2;15;18;22m\u{E0B6} \u{F0D57} \u{E0B1} \u{F014} …/proj \u{E0B0}\u{1B}[0m─3%──272K─\r\n╰─ "
        )
        #expect(OMPSessionScreen.footerSettings(onScreen: narrow) == nil)

        // Switch outcome detects live footer transitions once command leaves the input box.
        let unsubmitted = ANSIScreenDecoder.decode(
            "\u{1B}[48;2;15;18;22m\u{E0B6} \u{F0D57} \u{E0B1} \u{F0A9F} GPT-6 Astra \u{E0B1} \u{F014} proj \u{E0B0}\u{1B}[0m──3%────272K─\r\n╰─ /thinking high"
        )
        #expect(OMPSessionScreen.switchOutcome(since: nerdLow, command: "/thinking high", on: unsubmitted) == nil)
        let switched = OMPSessionScreen.switchOutcome(since: nerdLow, command: "/thinking high", on: nerdHigh)
        #expect(switched?.model == "GPT-6-Astra")
        #expect(switched?.effort == "high")
    }
}
