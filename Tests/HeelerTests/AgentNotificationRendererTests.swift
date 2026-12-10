import Foundation
import Testing
import UserNotifications

@testable import Heeler

/// The service extension's whole job as a pure function: pick the right
/// Notification Key by the envelope's kid, decrypt, and rewrite the alert to
/// workspace, Agent kind, and status — or degrade to the generic fallback banner
/// on any undecryptable push (#71). Envelopes come from the shared vectors,
/// so this stays in lockstep with the plugin's encrypt direction.
@Suite("Agent notification renderer")
struct AgentNotificationRendererTests {
    private static let vectors = NotificationVectorFile.shared

    private static func record(
        forVector vector: NotificationVectorFile.Valid, named hostName: String
    ) throws -> NotificationKeyRecord {
        let key = try #require(Data(base64URLEncoded: vector.key))
        return NotificationKeyRecord(hostID: UUID(), hostName: hostName, key: key)
    }

    private static func vector(named name: String) throws -> NotificationVectorFile.Valid {
        try #require(vectors.valid.first { $0.name == name })
    }

    /// A payload from a plugin that predates the display fields: the copy
    /// degrades to the friendly Agent kind and status rather than falling
    /// back to the generic banner.
    @Test func rewritesABlockedPushWithoutDisplayFields() throws {
        let vector = try Self.vector(named: "blocked claude agent")
        let record = try Self.record(forVector: vector, named: "mac-studio")

        let alert = AgentNotificationRenderer.alert(
            userInfo: ["envelope": vector.envelope], keys: [record])

        #expect(alert.title == "Claude")
        #expect(alert.body == "Blocked — waiting for input")
    }

    @Test func anExistingHerdrTitleLeadsWithTheFolderInTheSubtitle() throws {
        let vector = try Self.vector(named: "blocked agent with a project and a task title")
        let record = try Self.record(forVector: vector, named: "mac-studio")

        let alert = AgentNotificationRenderer.alert(
            userInfo: ["envelope": vector.envelope], keys: [record])

        #expect(alert.title == "排查修复 split 按钮 UI 结构问题 · Claude")
        #expect(alert.subtitle == "Caterm")
        #expect(alert.body == "Blocked — waiting for input")
    }

    /// A herdr-core Host sends Error under the Blocked trigger. Nothing is waiting
    /// for an answer, so it does not read as Blocked.
    @Test func anErrorFromAHerdrCoreTerminalReadsAsError() throws {
        let vector = try Self.vector(named: "error agent on a herdr-core Terminal, sent under the Blocked trigger")
        let record = try Self.record(forVector: vector, named: "box")

        let alert = AgentNotificationRenderer.alert(
            userInfo: ["envelope": vector.envelope], keys: [record])

        #expect(alert.title == "app · Claude")
        #expect(alert.body == "Error")
    }

    /// The Host is the same machine on every notification and would spend the
    /// whole title on an address; it must never reach the alert.
    @Test func neverNamesTheHost() throws {
        let vector = try Self.vector(named: "blocked agent with a project and a task title")
        let record = try Self.record(forVector: vector, named: "zingerbee@192.168.31.64")

        let alert = AgentNotificationRenderer.alert(
            userInfo: ["envelope": vector.envelope], keys: [record])

        #expect(!alert.title.contains("zingerbee"))
        #expect(!alert.body.contains("zingerbee"))
    }

    @Test func doesNotRenderTheTerminalTask() {
        let alert = AgentNotificationRenderer.alert(
            workspace: "Heeler", agentKind: "codex", status: .done)

        #expect(alert == AgentNotificationAlert(title: "Heeler · Codex", body: "Done"))
    }

    @Test func namesMuseFriendly() {
        let alert = AgentNotificationRenderer.alert(
            workspace: "Heeler", agentKind: "muse", status: .done)

        #expect(alert.title == "Heeler · Muse")
    }

    /// Every kind New Agent can launch gets an explicit label; the raw
    /// protocol id is only the fallback for kinds Heeler does not know.
    @Test(arguments: SupportedAgentKind.allCases)
    func labelsEverySupportedKind(kind: SupportedAgentKind) {
        #expect(AgentNotificationIdentity.kindLabel(kind.rawValue) != kind.rawValue)
    }

    /// Best-effort fields: whitespace-only is the same as absent, so a Host
    /// that resolved a blank never renders a dangling separator.
    @Test func treatsBlankDisplayFieldsAsAbsent() {
        let alert = AgentNotificationRenderer.alert(
            workspace: "  ", agentKind: "claude", status: .blocked)

        #expect(alert.title == "Claude")
        #expect(alert.body == "Blocked — waiting for input")
    }

    /// An unrecognized status still names itself factually.
    @Test func rendersAnUnrecognizedStatusFactually() {
        let alert = AgentNotificationRenderer.alert(
            workspace: "heeler", agentKind: "claude", status: AgentStatus(rawValue: "exited"))

        #expect(alert.body == "Status: exited")
    }

    @Test func rewritesADonePush() throws {
        let vector = try Self.vector(named: "done codex agent under a second key")
        let record = try Self.record(forVector: vector, named: "vps-1")

        let alert = AgentNotificationRenderer.alert(
            userInfo: ["envelope": vector.envelope], keys: [record])

        #expect(alert.title == "Codex")
        #expect(alert.body == "Done")
    }

    /// The status set is open on the wire; an unrecognized value must still
    /// render factually rather than fall back or crash.
    @Test func passesAnUnrecognizedStatusThrough() throws {
        let vector = try Self.vector(named: "unrecognized status string passes through leniently")
        let record = try Self.record(forVector: vector, named: "mac-studio")

        let alert = AgentNotificationRenderer.alert(
            userInfo: ["envelope": vector.envelope], keys: [record])

        #expect(alert.body == "Status: exited")
    }

    /// Several registered Hosts means several Notification Keys; the kid in
    /// the cleartext header must select the right one without trial
    /// decryption. Picking the wrong key yields the generic fallback, so
    /// each envelope rendering its own payload is the proof.
    @Test func selectsTheRightKeyAmongSeveralHostsByKid() throws {
        let blocked = try Self.vector(named: "blocked claude agent")
        let done = try Self.vector(named: "done codex agent under a second key")
        let records = [
            try Self.record(forVector: blocked, named: "mac-studio"),
            try Self.record(forVector: done, named: "vps-1"),
        ]

        let blockedAlert = AgentNotificationRenderer.alert(
            userInfo: ["envelope": blocked.envelope], keys: records)
        let doneAlert = AgentNotificationRenderer.alert(
            userInfo: ["envelope": done.envelope], keys: records)

        #expect(blockedAlert.title == "Claude")
        #expect(blockedAlert.body == "Blocked — waiting for input")
        #expect(doneAlert.title == "Codex")
        #expect(doneAlert.body == "Done")
    }

    @Test func unknownKidFallsBackToTheGenericBanner() throws {
        let blocked = try Self.vector(named: "blocked claude agent")
        let done = try Self.vector(named: "done codex agent under a second key")
        // Only the *other* Host's key is registered, so the kid matches nothing.
        let records = [try Self.record(forVector: done, named: "vps-1")]

        let alert = AgentNotificationRenderer.alert(
            userInfo: ["envelope": blocked.envelope], keys: records)

        #expect(alert == AgentNotificationRenderer.fallback)
    }

    @Test func noRegisteredKeysFallsBack() throws {
        let vector = try Self.vector(named: "blocked claude agent")

        let alert = AgentNotificationRenderer.alert(
            userInfo: ["envelope": vector.envelope], keys: [])

        #expect(alert == AgentNotificationRenderer.fallback)
    }

    /// Every invalid vector — broken framing, future version, tampered
    /// material, wrong key, garbage plaintext — must degrade to the generic
    /// fallback banner even when a plausible key is registered.
    @Test(arguments: vectors.invalid)
    func undecryptableVectorFallsBack(vector: NotificationVectorFile.Invalid) throws {
        let key = try #require(Data(base64URLEncoded: vector.key))
        let record = NotificationKeyRecord(hostID: UUID(), hostName: "mac-studio", key: key)

        let alert = AgentNotificationRenderer.alert(
            userInfo: ["envelope": vector.envelope], keys: [record])

        #expect(alert == AgentNotificationRenderer.fallback, "\(vector.name)")
    }

    @Test func pushWithoutAnEnvelopeFallsBack() throws {
        let vector = try Self.vector(named: "blocked claude agent")
        let record = try Self.record(forVector: vector, named: "mac-studio")

        #expect(
            AgentNotificationRenderer.alert(userInfo: [:], keys: [record])
                == AgentNotificationRenderer.fallback)
        #expect(
            AgentNotificationRenderer.alert(userInfo: ["envelope": 42], keys: [record])
                == AgentNotificationRenderer.fallback)
    }

    /// The fallback copy mirrors the relay's generic wrap, so an intercepted
    /// or forged push never renders attacker-chosen text.
    @Test func fallbackCopyIsGeneric() {
        #expect(AgentNotificationRenderer.fallback.title == "Kevin")
        #expect(AgentNotificationRenderer.fallback.body == "Agent update")
    }

    /// The content the extension shows: the relay's wrap with the decrypted
    /// alert and the default sound, since iOS plays nothing for an alert
    /// without one (#468).
    @Test func rewrittenContentCarriesTheAlertAndTheDefaultSound() throws {
        let vector = try Self.vector(named: "blocked agent with a project and a task title")
        let record = try Self.record(forVector: vector, named: "mac-studio")

        let content = AgentNotificationRenderer.content(
            rewriting: Self.relayWrap(envelope: vector.envelope), keys: [record])

        #expect(content.title == "排查修复 split 按钮 UI 结构问题 · Claude")
        #expect(content.subtitle == "Caterm")
        #expect(content.body == "Blocked — waiting for input")
        #expect(content.sound == .default)
        #expect(content.userInfo["envelope"] as? String == vector.envelope)
    }

    /// An undecryptable push still sounds: the fallback banner is the same
    /// Agent Notification, just without its details.
    @Test func undecryptableContentFallsBackWithTheDefaultSound() {
        let content = AgentNotificationRenderer.content(
            rewriting: Self.relayWrap(envelope: "garbage"), keys: [])

        #expect(content.title == AgentNotificationRenderer.fallback.title)
        #expect(content.subtitle == "")
        #expect(content.body == AgentNotificationRenderer.fallback.body)
        #expect(content.sound == .default)
    }

    private func render(_ detail: Any? = nil, status: String = "blocked", pane: String = "%secret",
                        host: UUID = UUID(), project: String? = "Heeler", title: String? = nil,
                        kind: String = "claude", named: Any? = nil) throws -> (UNNotificationContent, AgentNotificationTarget?) {
        let key = Data(repeating: 13, count: 32)
        let record = NotificationKeyRecord(hostID: host, hostName: "work", key: key)
        var fields: [String: Any] = ["pane": pane, "kind": kind, "status": status, "ts": 1]
        fields["project"] = project
        fields["title"] = title
        fields["named"] = named
        fields["detail"] = detail
        let plain = try JSONSerialization.data(withJSONObject: fields)
        let sealed = try SealedEnvelopeCodec.seal(plain, using: key, authenticating: Data("HERDR-NOTIFY:1".utf8))
        let wrap = Self.relayWrap(envelope: String(decoding: sealed, as: UTF8.self))
        return (AgentNotificationRenderer.content(rewriting: wrap, keys: [record]),
                AgentNotificationRouting.target(userInfo: wrap.userInfo, keys: [record]))
    }

    @Test func onlyAnAuthenticatedBooleanCanPromoteACmuxSurfaceTitle() throws {
        let pane = "65dabc19-32a5-40a1-a76d-dde9ae434420"
        let detail = ["k": "question", "head": "DB", "text": "Select a database"]
        let markers: [Any?] = [nil, false, "true", 1, NSNull()]
        for marker in markers {
            let (alert, _) = try render(detail, pane: pane, project: "demo-repo", title: "old notice", named: marker)
            #expect(alert.title == "demo-repo · Claude")
            #expect(alert.subtitle == "DB")
            #expect(alert.body == "Select a database")
        }
        let (named, _) = try render(detail, pane: pane, project: "demo-repo", title: "kevin", named: true)
        #expect(named.title == "kevin · Claude")
        #expect(named.subtitle == "demo-repo · DB")
    }

    @Test func rexSidebarTitleAndTmuxKindLabelBothKeepTheirMeaning() throws {
        let (rex, _) = try render(pane: "session/block", project: "demo-repo", title: "TM backup")
        #expect(rex.title == "TM backup · Claude")
        #expect(rex.subtitle == "demo-repo")
        let (tmux, _) = try render(pane: "%12", project: "demo-repo", title: "Claude")
        #expect(tmux.title == "demo-repo · Claude")
        #expect(tmux.subtitle.isEmpty)
    }

    @Test func authenticatedTabNameLeadsAndFolderPrecedesQuestionHead() throws {
        let detail = ["k": "question", "head": "DB", "text": "Which database?"]
        let (alert, target) = try render(detail, project: "demo-repo", title: "kevin")
        #expect(alert.title == "kevin · Claude")
        #expect(alert.subtitle == "demo-repo · DB")
        #expect(alert.body == "Which database?")
        #expect(target?.checksForCard == true)

        let (plain, _) = try render(status: "done", project: "demo-repo", title: "perf-kernel")
        #expect(plain.title == "perf-kernel · Claude")
        #expect(plain.subtitle == "demo-repo")
        #expect(plain.body == "Done")
    }

    @Test func absentFolderLeavesOnlyTheDetailHeading() throws {
        let (rich, _) = try render(["k": "question", "head": "DB"], project: nil, title: "kevin")
        #expect(rich.title == "kevin · Claude")
        #expect(rich.subtitle == "DB")
        let (plain, _) = try render(project: nil, title: "kevin")
        #expect(plain.title == rich.title)
        #expect(plain.subtitle.isEmpty)
    }

    @Test(arguments: [nil, " ", "aGy", " Antigravity ", "DEMO-REPO", "\u{202E}"] as [String?])
    func missingOrRedundantTitlesKeepFolderAndHead(title: String?) throws {
        let (alert, _) = try render(["k": "permission", "head": "Bash"], project: "demo-repo", title: title, kind: "agy")
        #expect(alert.title == "demo-repo · Antigravity")
        #expect(alert.subtitle == "Bash")
        #expect(alert.body == "Blocked — waiting for input")
    }

    @Test func nameEqualToSanitizedFolderBeforeTruncationKeepsTheFolderTitle() throws {
        let folder = String(repeating: "界", count: 85)
        let (alert, _) = try render(["k": "question", "head": "DB"], project: folder, title: "  \u{202E}" + folder)
        #expect(alert.title == folder + " · Claude")
        #expect(alert.subtitle == "DB")
    }

    @Test func titlesUseSingleLineDisplayTextAndKeepJoinedGraphemes() throws {
        let name = "  π > 🧪\r\n IQ3:\u{202E} Resume\u{200B} 👩‍💻  "
        let (alert, _) = try render(project: "  local\u{2029}llm  ", title: name)
        #expect(alert.title == "π > 🧪 IQ3: Resume 👩‍💻 · Claude")
        #expect(alert.subtitle == "local llm")
        let limit = String(repeating: "e\u{301}", count: 79)
        let (long, _) = try render(project: nil, title: limit + "ab")
        #expect(long.title == limit + "… · Claude")
        let glyph = "👩‍💻"
        let (wide, _) = try render(project: nil, title: String(repeating: glyph, count: 40))
        #expect(wide.title == String(repeating: glyph, count: (320 - 3) / glyph.utf8.count) + "… · Claude")
    }

    @Test func rendersAuthenticatedQuestionAndNumberedOptions() throws {
        let (alert, target) = try render([
            "k": "question", "head": "Data\u{2028}store",
            "text": "Which 👩‍💻?\u{2029}A\u{200B}B\u{202E}C\u{0007}",
            "opts": ["Postgres", "می‌نویسم"], "future": [1, 2],
        ] as [String: Any])
        #expect(alert.title == "Heeler · Claude")
        #expect(alert.subtitle == "Data store")
        #expect(alert.body == "Which 👩‍💻?\nABC\n1. Postgres\n2. \u{2068}می‌نویسم\u{2069}")
        #expect(target?.checksForCard == true)
        #expect(alert.categoryIdentifier == AgentNotificationRenderer.category.identifier)
        #expect(AgentNotificationRenderer.category.actions.isEmpty)
        #expect(alert.userInfo["detail"] == nil)
    }

    @Test func lineBreaksAndTabsFollowTheProducerDisplayRules() throws {
        let (alert, _) = try render(["k": "question", "head": "Data \r\n store",
                                     "text": "line one\rline two\tend", "opts": ["first\nsecond"]] as [String: Any])
        #expect(alert.subtitle == "Data store")
        #expect(alert.body == "line one\nline two end\n1. first second")
    }

    @Test func rendersEachStatusMatchingKind() throws {
        for (kind, status) in [("permission", "blocked"), ("plan", "blocked"), ("done", "done"), ("error", "error")] {
            let (alert, target) = try render(["k": kind, "head": "Detail", "text": "Body"], status: status)
            #expect(alert.subtitle == "Detail")
            #expect(alert.body == "Body")
            #expect(target?.checksForCard == (status == "blocked"))
        }
    }

    @Test func malformedAndMismatchedDetailsKeepTheAuthenticatedStatusAndPane() throws {
        let malformed: [Any] = [NSNull(), 3, ["k": "done"], ["k": "other"],
                                ["k": "question", "head": NSNull()] as [String: Any],
                                ["k": "question", "opts": ["a", 7]] as [String: Any],
                                ["k": "permission", "text": 45] as [String: Any]]
        for detail in malformed {
            let (alert, target) = try render(detail)
            #expect(alert.title == "Heeler · Claude")
            #expect(alert.body == "Blocked — waiting for input")
            #expect(alert.subtitle.isEmpty)
            #expect(target?.paneID == "%secret")
            #expect(target?.checksForCard == false)
        }
    }

    @Test func clampsDisplayOnGraphemeAndByteBoundariesWithoutDroppingTheDetail() throws {
        let glyph = "👩‍💻"
        let (alert, _) = try render(["k": "done", "head": String(repeating: "a", count: 101),
                                     "text": String(repeating: glyph, count: 100)], status: "done")
        #expect(alert.subtitle == String(repeating: "a", count: 99) + "…")
        #expect(alert.body == String(repeating: glyph, count: (700 - 3) / glyph.utf8.count) + "…")
        let (question, _) = try render(["k": "question", "opts": ["a", "b", "c", "d", "e"]] as [String: Any])
        #expect(question.body == "1. a\n2. b\n3. c\n4. d")
    }

    @Test func groupsOnlyAuthenticatedAlertsByOpaqueHostAndPaneIdentity() throws {
        let host = UUID()
        let detail = ["k": "question", "text": "secret"]
        let (a, _) = try render(detail, host: host, title: "mlx-kernel")
        let (b, _) = try render(detail, host: host, title: "renamed")
        let (otherHost, _) = try render(detail, title: "mlx-kernel")
        let (otherPane, _) = try render(detail, pane: "%other", host: host, title: "TM backup")
        #expect(a.title == "mlx-kernel · Claude")
        #expect(b.title == "renamed · Claude")
        #expect(otherPane.title == "TM backup · Claude")
        #expect(!a.threadIdentifier.isEmpty && !a.threadIdentifier.contains("secret"))
        #expect(a.threadIdentifier == b.threadIdentifier)
        #expect(a.threadIdentifier != otherHost.threadIdentifier)
        #expect(a.threadIdentifier != otherPane.threadIdentifier)
        let forged = UNMutableNotificationContent()
        forged.categoryIdentifier = "forged"
        forged.threadIdentifier = "forged"
        let fallback = AgentNotificationRenderer.content(rewriting: forged, keys: [])
        #expect(fallback.categoryIdentifier.isEmpty && fallback.threadIdentifier.isEmpty)
    }

    @Test func permissionCategoryExposesAuthenticatedAllowOnceAndDestructiveDenyActions() {
        let permissionCategory = AgentNotificationRenderer.permissionCategory
        #expect(permissionCategory.identifier == "kevin.agent-permission")
        #expect(permissionCategory.actions.map(\.identifier) == [
            "kevin.action.approve",
            "kevin.action.deny",
        ])

        let approve = permissionCategory.actions[0]
        #expect(approve.title == "Allow once")
        #expect(approve.options == [.authenticationRequired])

        let deny = permissionCategory.actions[1]
        #expect(deny.title == "Deny")
        #expect(deny.options == [.authenticationRequired, .destructive])

        #expect(AgentNotificationRenderer.allCategories.contains(AgentNotificationRenderer.category))
        #expect(AgentNotificationRenderer.allCategories.contains(permissionCategory))
    }

    @Test func assignsPermissionCategoryOnlyToAuthenticatedPermissionDetails() throws {
        let (permission, _) = try render(["k": "permission", "head": "Bash", "text": "rm -rf /tmp/demo"])
        #expect(permission.categoryIdentifier == AgentNotificationRenderer.permissionCategory.identifier)

        let (question, _) = try render(["k": "question", "head": "DB", "text": "Pick one", "opts": ["SQLite", "Postgres"]])
        #expect(question.categoryIdentifier == AgentNotificationRenderer.category.identifier)

        let (plan, _) = try render(["k": "plan", "head": "Plan", "text": "Proceed?"])
        #expect(plan.categoryIdentifier == AgentNotificationRenderer.category.identifier)

        let (done, _) = try render(["k": "done", "head": "Done", "text": "Tests passed"], status: "done")
        #expect(done.categoryIdentifier == AgentNotificationRenderer.category.identifier)

        let (error, _) = try render(["k": "error", "head": "Error", "text": "Build failed"], status: "error")
        #expect(error.categoryIdentifier == AgentNotificationRenderer.category.identifier)

        let (plainBlocked, _) = try render(nil, status: "blocked")
        #expect(plainBlocked.categoryIdentifier == AgentNotificationRenderer.category.identifier)
    }

    @Test func appBadgeLedgerSyncsLiveCountAndDeduplicatesBackgroundThreads() throws {
        let suite = "app-badge-ledger-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ledger = AppBadgeLedger(defaults: defaults)

        #expect(ledger.syncLiveCount(0) == 0)
        // First background push for thread A raises badge to 1.
        #expect(ledger.recordBackgroundNotification(threadIdentifier: "thread-a") == 1)
        // Duplicate push for same thread A keeps badge at 1.
        #expect(ledger.recordBackgroundNotification(threadIdentifier: "thread-a") == 1)
        // Distinct thread B raises badge to 2.
        #expect(ledger.recordBackgroundNotification(threadIdentifier: "thread-b") == 2)
        // Unthreaded fallback push raises badge to 3.
        #expect(ledger.recordBackgroundNotification(threadIdentifier: "") == 3)
        // Foreground sync reconciles to the exact live action queue count and clears background delta.
        #expect(ledger.syncLiveCount(2) == 2)
        #expect(ledger.recordBackgroundNotification(threadIdentifier: "thread-c") == 3)
        // Clearing pending questions resets badge to 0.
        #expect(ledger.syncLiveCount(0) == 0)
    }

    /// The content iOS builds from the relay's alert push, before the
    /// extension runs.
    private static func relayWrap(envelope: String) -> UNNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = "Heeler"
        content.subtitle = "Relay subtitle"
        content.body = "Agent update"
        content.userInfo = ["envelope": envelope]
        return content
    }
}
