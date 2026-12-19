import Foundation
import Synchronization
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
        let resourceValues = try fileURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(resourceValues.isExcludedFromBackup == true)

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

        // 4. Host retention and forgetRemovedHost purge on-disk drafts even without active projections.
        let removedHostID = UUID()
        let keptHostID = UUID()
        store3.setDraft("Stale removed host draft", for: removedHostID, paneID: "p1")
        store3.setDraft("Kept host draft", for: keptHostID, paneID: "p1")
        store3.retainHosts([keptHostID])
        store3.flush()
        let afterRetain = ComposerDraftStore(fileURL: fileURL)
        #expect(afterRetain.draft(for: removedHostID, paneID: "p1") == nil)
        #expect(afterRetain.draft(for: keptHostID, paneID: "p1") == "Kept host draft")

        let console3 = ConsoleStore(composerDrafts: afterRetain)
        await console3.forgetRemovedHost(keptHostID)
        console3.flushDrafts()
        #expect(ComposerDraftStore(fileURL: fileURL).draft(for: keptHostID, paneID: "p1") == nil)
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

    @Test func retiredComposerDetachesPersistenceAgainstLateRefusedSend() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "ComposerDraftRetireTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appending(path: "drafts.json")

        let hostID = UUID()
        let draftStore = ComposerDraftStore(fileURL: fileURL, saveDebounce: .seconds(10))
        let composer = AgentComposerStore(target: "w1:p9") { _ in
            throw TransportError.cancelled
        }
        composer.onDraftChanged = { text in
            draftStore.setDraft(text, for: hostID, paneID: "w1:p9")
        }
        composer.replaceDraft(with: "Draft before pane close")
        draftStore.flush()

        var policy = ComposerDeliveryPolicy.terminal
        policy.preflight = { _ in
            // Simulate the pane closing/retiring while Send is awaiting preflight.
            composer.retireDraft()
            draftStore.clearDraft(for: hostID, paneID: "w1:p9")
            draftStore.flush()
            return .inputNotReady("Pane closed")
        }

        let result = await composer.send(policy: policy)
        #expect(result == .refused(.inputNotReady("Pane closed")))
        draftStore.flush()

        // Even though the refused send returned text to the retired composer,
        // disk persistence stayed detached and empty.
        #expect(ComposerDraftStore(fileURL: fileURL).draft(for: hostID, paneID: "w1:p9") == nil)
    }

    @Test func composerDraftStoreEnforcesBoundsAndRetriesAfterWriteFailure() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "ComposerDraftBoundsTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appending(path: "drafts.json")

        let hostID = UUID()
        let shouldFail = Mutex(true)
        let writeAttempts = Mutex(0)
        struct DiskFullError: Error {}

        let boundedStore = ComposerDraftStore(
            fileURL: fileURL,
            saveDebounce: .seconds(10),
            maxDraftUTF8Bytes: 12,
            maxEntries: 2,
            maxFileBytes: 256,
            writeData: { data, url in
                writeAttempts.withLock { $0 += 1 }
                if shouldFail.withLock({ $0 }) {
                    throw DiskFullError()
                }
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
            }
        )

        // Single-draft byte clamping and LRU entry cap (maxEntries = 2).
        boundedStore.setDraft("0123456789ABCDEF", for: hostID, paneID: "p1")
        #expect(boundedStore.draft(for: hostID, paneID: "p1") == "0123456789AB")
        boundedStore.setDraft("second", for: hostID, paneID: "p2")
        boundedStore.setDraft("third", for: hostID, paneID: "p3")
        #expect(boundedStore.entryCount == 2)
        #expect(boundedStore.draft(for: hostID, paneID: "p1") == nil)
        #expect(boundedStore.draft(for: hostID, paneID: "p2") == "second")
        #expect(boundedStore.draft(for: hostID, paneID: "p3") == "third")

        // Failed flush retains dirty state for retry.
        #expect(boundedStore.flush() == false)
        #expect(boundedStore.hasPendingWrite == true)
        #expect(writeAttempts.withLock { $0 } == 1)

        // Subsequent flush retries and persists cleanly once I/O recovers.
        shouldFail.withLock { $0 = false }
        #expect(boundedStore.flush() == true)
        #expect(boundedStore.hasPendingWrite == false)
        #expect(writeAttempts.withLock { $0 } == 2)

        let reloaded = ComposerDraftStore(fileURL: fileURL, maxDraftUTF8Bytes: 12, maxEntries: 2, maxFileBytes: 256)
        #expect(reloaded.draft(for: hostID, paneID: "p2") == "second")
        #expect(reloaded.draft(for: hostID, paneID: "p3") == "third")

        // Oversized file on disk (> maxFileBytes) is refused cleanly on synchronous load.
        let oversizedURL = dir.appending(path: "oversized.json")
        try Data(repeating: UInt8(ascii: " "), count: 1024).write(to: oversizedURL)
        let skipped = ComposerDraftStore(fileURL: oversizedURL, maxFileBytes: 128)
        #expect(skipped.entryCount == 0)

        // Heavy JSON-escaped content (backslashes double in size when encoded) stays within maxFileBytes on disk and reloads cleanly.
        let escapedURL = dir.appending(path: "escaped.json")
        let escapedStore = ComposerDraftStore(
            fileURL: escapedURL,
            saveDebounce: .seconds(10),
            maxDraftUTF8Bytes: 120,
            maxEntries: 10,
            maxFileBytes: 200)
        escapedStore.setDraft(String(repeating: "\\", count: 80), for: hostID, paneID: "b1")
        escapedStore.setDraft(String(repeating: "\\", count: 80), for: hostID, paneID: "b2")
        #expect(escapedStore.flush() == true)
        let encodedBytes = try Data(contentsOf: escapedURL).count
        #expect(encodedBytes <= 200)
        let reloadedEscaped = ComposerDraftStore(
            fileURL: escapedURL,
            maxDraftUTF8Bytes: 120,
            maxEntries: 10,
            maxFileBytes: 200)
        #expect(reloadedEscaped.entryCount >= 1)
    }

    @Test func chatReconnectCoalescesRepeatTapsPerHost() async throws {
        let host = Host(address: "MacBook", username: "dev", serverKind: .cmux)
        let console = ConsoleStore()
        console.setHosts([host])
        defer { console.setHosts([]) }

        // While actively dialing (.connecting), chat reconnect taps are gated.
        #expect(console.requestChatReconnect(for: host.id) == false)

        // Once suspended out of .connecting, the first tap starts one retry task and an immediate repeat is coalesced.
        await console.suspend()
        #expect(console.requestChatReconnect(for: host.id) == true)
        #expect(console.requestChatReconnect(for: host.id) == false)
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

        // Leading `/mod` with no command match stays closed when skills are loaded/idle
        // (never falls through to AgentComposerSkillSuggestions description matching).
        let claudeSkills = [
            AgentSkill(scope: .global, name: "review", description: "Code review mode", commandPrefix: "/"),
        ]
        let claudeCommands = ChatCommandMenu.commands(skills: claudeSkills, agentIsIdle: true, program: .claude)
        let unmatchedLeadingSlash = AgentComposerSuggestionPresentation.resolve(
            draft: "/mod",
            commandMenu: claudeCommands,
            skillsPhase: .loaded,
            skillTriggerPrefixes: ["/"])
        #expect(unmatchedLeadingSlash == .none)

        // Typing `/skill` mid-message in Claude Chat falls through to inline skill suggestions.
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

    @Test func ompCommandValidationAndScrollbackAnchorRejectInjectionAndSpoofing() {
        // Valid single-token model IDs and known thinking levels produce commands.
        #expect(OMPSessionScreen.modelCommand(for: "opus") == "/model opus")
        #expect(OMPSessionScreen.modelCommand(for: "anthropic/claude-opus-4-6") == "/model anthropic/claude-opus-4-6")
        #expect(OMPSessionScreen.thinkingCommand(for: "xhigh") == "/thinking xhigh")
        #expect(OMPSessionScreen.isSafeCommand("/model gpt-5.4") == true)
        #expect(OMPSessionScreen.isSafeCommand("/thinking high") == true)

        // Scraped display labels with spaces/parens and control/multiline strings are rejected.
        #expect(OMPSessionScreen.isDisplaySafeModelLabel("GPT-5.6 Luna (ZenMux)") == true)
        #expect(OMPSessionScreen.modelCommand(for: "GPT-5.6 Luna (ZenMux)") == nil)
        #expect(OMPSessionScreen.modelCommand(for: "opus\n!id") == nil)
        #expect(OMPSessionScreen.modelCommand(for: "opus\r!id") == nil)
        #expect(OMPSessionScreen.modelCommand(for: "opus\u{1B}[2J") == nil)
        #expect(OMPSessionScreen.modelCommand(for: "!whoami") == nil)
        #expect(OMPSessionScreen.thinkingCommand(for: "turbo") == nil)
        #expect(OMPSessionScreen.thinkingCommand(for: "high\n!id") == nil)
        #expect(OMPSessionScreen.isSafeCommand("/model opus\n!id") == false)
        #expect(OMPSessionScreen.isSafeCommand("!id") == false)

        // Scrollback Markdown table above the prompt does not spoof the status band.
        let spoofedScrollback = ANSIScreenDecoder.decode(
            "SpoofedModel | 50% | ────\r\nnormal assistant output\r\n\r\n╰─ "
        )
        #expect(OMPSessionScreen.footerSettings(onScreen: spoofedScrollback) == nil)
    }

    @Test func composerDraftStoreTypingSkipsJSONEncodingOnKeystrokes() throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "ComposerDraftStorePerfTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appending(path: "composer-drafts.json")
        let hostID = Host.ID()

        let store = ComposerDraftStore(fileURL: fileURL, saveDebounce: .seconds(30))
        for index in 0..<ComposerDraftStore.defaultMaxEntries {
            store.setDraft(String(repeating: "a", count: 512), for: hostID, paneID: "p\(index)")
        }
        var typed = ""
        for index in 0..<100 {
            typed.append(Character(UnicodeScalar(97 + (index % 26))!))
            store.setDraft(typed, for: hostID, paneID: "p0")
        }
        #expect(store.jsonBoundEncodeCount == 0)
        #expect(store.draft(for: hostID, paneID: "p0") == typed)
        #expect(store.flush() == true)
        #expect(store.jsonBoundEncodeCount == 0)

        // When worst-case JSON size exceeds maxFileBytes, flush still enforces exact byte bounds.
        let escapedURL = dir.appending(path: "escaped-perf.json")
        let tightStore = ComposerDraftStore(
            fileURL: escapedURL,
            saveDebounce: .seconds(30),
            maxDraftUTF8Bytes: 120,
            maxEntries: 10,
            maxFileBytes: 200)
        tightStore.setDraft(String(repeating: "\\", count: 80), for: hostID, paneID: "b1")
        tightStore.setDraft(String(repeating: "\\", count: 80), for: hostID, paneID: "b2")
        #expect(tightStore.jsonBoundEncodeCount == 0)
        #expect(tightStore.flush() == true)
        #expect(tightStore.jsonBoundEncodeCount > 0)
        #expect(try Data(contentsOf: escapedURL).count <= 200)
    }

    @MainActor @Test func composerDraftStoreDebouncedSaveStaysWithinFileByteBound() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "ComposerDraftStoreDebounceTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appending(path: "composer-drafts.json")
        let hostID = Host.ID()
        let store = ComposerDraftStore(
            fileURL: fileURL,
            saveDebounce: .milliseconds(20),
            maxDraftUTF8Bytes: 120,
            maxEntries: 10,
            maxFileBytes: 200)
        store.setDraft(String(repeating: "\\", count: 80), for: hostID, paneID: "b1")
        store.setDraft(String(repeating: "\\", count: 80), for: hostID, paneID: "b2")

        var written: Data?
        for _ in 0..<200 where written == nil {
            try await Task.sleep(for: .milliseconds(10))
            written = try? Data(contentsOf: fileURL)
        }
        let data = try #require(written)
        #expect(data.count <= 200)
        #expect(store.jsonBoundEncodeCount > 0)
    }
}
