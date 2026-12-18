import Foundation

/// Diagnostics snapshot passed into Auto-Dream alongside the redacted transcript.
struct CoordinatorDreamDiagnostics: Equatable, Sendable {
    var voiceTurns: Int
    var cancelledTurns: Int
    var bargeInCount: Int
    var lastTurnTimings: CoordinatorTurnTimings?
    var settingsSummary: String
    var existingMemoryKeys: [String]
    var existingSkillNames: [String]
    var recentBugFingerprints: [String]

    func renderBlock() -> String {
        var lines: [String] = [
            "voice_turns: \(voiceTurns)",
            "cancelled_turns: \(cancelledTurns)",
            "barge_in_count: \(bargeInCount)",
        ]
        if let timings = lastTurnTimings, !timings.summaryLine.isEmpty {
            lines.append("last_turn_timings: \(timings.summaryLine)")
        }
        if !settingsSummary.isEmpty {
            lines.append("settings: \(settingsSummary)")
        }
        if !existingMemoryKeys.isEmpty {
            lines.append("existing_memory_keys: \(existingMemoryKeys.joined(separator: ", "))")
        }
        if !existingSkillNames.isEmpty {
            lines.append("existing_skill_names: \(existingSkillNames.joined(separator: ", "))")
        }
        if !recentBugFingerprints.isEmpty {
            lines.append("recently_reported_bug_fingerprints: \(recentBugFingerprints.joined(separator: ", "))")
        }
        return lines.joined(separator: "\n")
    }
}

/// Summary returned after an Auto-Dream reflection pass completes.
struct CoordinatorDreamRunSummary: Equatable, Sendable {
    var appliedMemories: Int = 0
    var appliedSkills: Int = 0
    var reportedBugs: Int = 0
    var parkedProposals: Int = 0
    var skippedDuplicateBugs: Int = 0
    var summaryText: String = ""
}

/// Independent post-session reflection engine. Runs completely outside the live
/// conversation loop over the redacted transcript + diagnostics, auto-applying
/// clear improvements and auto-filing deduped high-confidence bugs while
/// parking only genuinely ambiguous items in the optional Dream Inbox.
@MainActor
final class CoordinatorAutoDreamEngine {
    struct Payload: Decodable, Sendable {
        struct MemoryItem: Decodable, Sendable {
            let key: String
            let content: String
            let confidence: String?
            let needsApproval: Bool?
        }

        struct SkillItem: Decodable, Sendable {
            let name: String
            let description: String
            let instructions: String
            let confidence: String?
            let needsApproval: Bool?
        }

        struct InstructionItem: Decodable, Sendable {
            let title: String
            let addition: String
            let summary: String?
            let needsApproval: Bool?
        }

        struct BugItem: Decodable, Sendable {
            let fingerprint: String
            let title: String
            let report: String
            let severity: String?
            let confidence: String?
            let needsApproval: Bool?
        }

        let summary: String?
        let memories: [MemoryItem]?
        let skills: [SkillItem]?
        let instructionRefinements: [InstructionItem]?
        let bugReports: [BugItem]?

        enum CodingKeys: String, CodingKey {
            case summary
            case memories
            case skills
            case instructionRefinements = "instruction_refinements"
            case bugReports = "bug_reports"
        }
    }

    static let minimumUserTurns = 2
    static let maxTranscriptChars = 24_000

    static let systemPrompt =
        "You are Kevin's independent post-session Auto-Dream reflection pass. "
        + "Review the redacted voice/chat transcript and measured diagnostics. "
        + "Output ONLY valid JSON (no markdown fences, no prose outside JSON) matching this schema:\n"
        + "{\n"
        + "  \"summary\": \"one short sentence\",\n"
        + "  \"memories\": [{\"key\": \"slug\", \"content\": \"concise preference/fact\", \"confidence\": \"high|medium|low\", \"needs_approval\": false}],\n"
        + "  \"skills\": [{\"name\": \"slug\", \"description\": \"one line\", \"instructions\": \"steps\", \"confidence\": \"high|medium|low\", \"needs_approval\": false}],\n"
        + "  \"instruction_refinements\": [{\"title\": \"short title\", \"addition\": \"rule\", \"summary\": \"why\", \"needs_approval\": true}],\n"
        + "  \"bug_reports\": [{\"fingerprint\": \"stable-short-slug\", \"title\": \"short defect title\", \"report\": \"concise repro + observed + expected\", \"severity\": \"high|medium|low\", \"confidence\": \"high|medium|low\", \"needs_approval\": false}]\n"
        + "}\n"
        + "Rules:\n"
        + "- Prefer action over prompting: set confidence='high' and needs_approval=false for clear, unambiguous user preferences, repeatable workflows, and concrete app bugs.\n"
        + "- Set needs_approval=true ONLY if something is genuinely ambiguous, speculative, or might conflict with user intent.\n"
        + "- Do NOT repeat existing_memory_keys or existing_skill_names unless meaningfully improving them.\n"
        + "- Do NOT emit any bug whose issue matches recently_reported_bug_fingerprints.\n"
        + "- Never include secrets, tokens, or speculative hallucinations. Return empty arrays when nothing stands out."

    private let transport: StudioTransport
    private let memoryStore: CoordinatorMemoryStore
    private let bridge: CoordinatorConsoleBridge
    private let settings: CoordinatorSettingsReading
    private var lastDreamedHash: Int?
    private(set) var isDreaming = false

    init(
        transport: StudioTransport,
        memoryStore: CoordinatorMemoryStore,
        bridge: CoordinatorConsoleBridge,
        settings: CoordinatorSettingsReading
    ) {
        self.transport = transport
        self.memoryStore = memoryStore
        self.bridge = bridge
        self.settings = settings
    }

    /// Runs Auto-Dream if `transcript` has enough content and hasn't already
    /// been dreamed in this exact state (unless `force` is true).
    @discardableResult
    func run(
        redactedTranscript: String,
        diagnostics: CoordinatorDreamDiagnostics,
        force: Bool = false
    ) async -> CoordinatorDreamRunSummary? {
        guard !isDreaming else { return nil }
        let trimmed = redactedTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if !force, diagnostics.voiceTurns < Self.minimumUserTurns {
            return nil
        }
        let hash = trimmed.hashValue
        if !force, lastDreamedHash == hash {
            return nil
        }
        let model = settings.snapshot.chatModelID
        guard !model.isEmpty else { return nil }

        isDreaming = true
        defer { isDreaming = false }

        let boundedTranscript = String(trimmed.prefix(Self.maxTranscriptChars))
        let userContent = """
            Session diagnostics:
            \(diagnostics.renderBlock())

            Redacted session transcript:
            \(boundedTranscript)
            """
        let messages = [
            StudioChatMessage(role: .system, content: Self.systemPrompt),
            StudioChatMessage(role: .user, content: userContent),
        ]

        var collected = ""
        do {
            try await transport.streamChat(
                messages: messages,
                tools: [],
                model: model,
                disableReasoning: true,
                onEvent: { event in
                    if case .textDelta(let delta) = event {
                        await MainActor.run {
                            collected += delta
                        }
                    }
                })
        } catch {
            return nil
        }

        guard let payload = Self.parsePayload(from: collected) else {
            return nil
        }
        lastDreamedHash = hash
        return await apply(payload: payload)
    }

    func apply(payload: Payload, now: Date = Date()) async -> CoordinatorDreamRunSummary {
        var result = CoordinatorDreamRunSummary(
            summaryText: payload.summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")

        for item in payload.memories ?? [] {
            let key = CoordinatorMemoryStore.canonicalSlug(item.key, limit: CoordinatorMemoryStore.maxKeyLength)
            let content = CoordinatorMemoryStore.sanitizedContent(item.content, limit: CoordinatorMemoryStore.maxMemoryLength)
            guard !key.isEmpty, !content.isEmpty else { continue }
            let isClear = (item.needsApproval != true) && Self.isHighConfidence(item.confidence)
            if isClear {
                let previous = memoryStore.memories.first(where: { $0.key == key })?.content
                if previous == content { continue }
                _ = memoryStore.upsertMemory(key: key, content: content)
                memoryStore.recordDreamLog(CoordinatorDreamLogEntry(
                    createdAt: now,
                    kind: .memory,
                    status: .applied,
                    title: "Memory: \(key)",
                    detail: content,
                    key: key,
                    previousContent: previous))
                result.appliedMemories += 1
            } else {
                memoryStore.enqueueDreamProposal(CoordinatorDreamProposal(
                    createdAt: now,
                    kind: .memory,
                    title: "Remember \(key)",
                    summary: content,
                    key: key,
                    content: content))
                result.parkedProposals += 1
            }
        }

        for item in payload.skills ?? [] {
            let name = CoordinatorMemoryStore.canonicalSlug(item.name, limit: CoordinatorMemoryStore.maxKeyLength)
            let desc = CoordinatorMemoryStore.sanitizedContent(
                item.description, limit: CoordinatorMemoryStore.maxSkillDescriptionLength)
            let instructions = CoordinatorMemoryStore.sanitizedContent(
                item.instructions, limit: CoordinatorMemoryStore.maxSkillInstructionsLength)
            guard !name.isEmpty, !instructions.isEmpty else { continue }
            let isClear = (item.needsApproval != true) && Self.isHighConfidence(item.confidence)
            if isClear {
                let existing = memoryStore.skills.first(where: { $0.name == name })
                if existing?.instructions == instructions, existing?.description == (desc.isEmpty ? name : desc) {
                    continue
                }
                _ = memoryStore.upsertSkill(name: name, description: desc, instructions: instructions)
                memoryStore.recordDreamLog(CoordinatorDreamLogEntry(
                    createdAt: now,
                    kind: .skill,
                    status: .applied,
                    title: "Skill: \(name)",
                    detail: desc.isEmpty ? name : desc,
                    key: name,
                    previousContent: existing?.instructions,
                    previousDescription: existing?.description))
                result.appliedSkills += 1
            } else {
                memoryStore.enqueueDreamProposal(CoordinatorDreamProposal(
                    createdAt: now,
                    kind: .skill,
                    title: "Skill: \(name)",
                    summary: desc.isEmpty ? name : desc,
                    key: name,
                    content: instructions,
                    description: desc.isEmpty ? name : desc))
                result.parkedProposals += 1
            }
        }

        for item in payload.instructionRefinements ?? [] {
            let title = CoordinatorMemoryStore.sanitizedContent(item.title, limit: 80)
            let addition = CoordinatorMemoryStore.sanitizedContent(item.addition, limit: 400)
            guard !title.isEmpty, !addition.isEmpty else { continue }
            let key = CoordinatorMemoryStore.canonicalSlug(title, limit: 64)
            let summary = CoordinatorMemoryStore.sanitizedContent(item.summary ?? addition, limit: 160)
            memoryStore.enqueueDreamProposal(CoordinatorDreamProposal(
                createdAt: now,
                kind: .instructionRefinement,
                title: title,
                summary: summary,
                key: key,
                content: addition))
            result.parkedProposals += 1
        }

        var pendingAutoReports: [(fp: String, title: String, report: String, severity: String, formatted: String)] = []

        for bug in payload.bugReports ?? [] {
            let fp = CoordinatorMemoryStore.canonicalSlug(
                bug.fingerprint.isEmpty ? bug.title : bug.fingerprint,
                limit: 96)
            let title = CoordinatorMemoryStore.sanitizedContent(bug.title, limit: 120)
            let report = CoordinatorMemoryStore.sanitizedContent(bug.report, limit: 1600)
            guard !fp.isEmpty, !title.isEmpty, !report.isEmpty else { continue }
            if memoryStore.hasRecentlyReportedBug(fingerprint: fp, now: now) {
                result.skippedDuplicateBugs += 1
                continue
            }
            let severity = bug.severity ?? "medium"
            let isClear = (bug.needsApproval != true) && Self.isHighConfidence(bug.confidence)
            let formattedNote = "[auto-dream] \(title)\nFingerprint: \(fp)\nSeverity: \(severity)\n\n\(report)"
            if isClear {
                pendingAutoReports.append((fp, title, report, severity, formattedNote))
            } else {
                memoryStore.enqueueDreamProposal(CoordinatorDreamProposal(
                    createdAt: now,
                    kind: .bugReport,
                    title: "Bug: \(title)",
                    summary: report,
                    key: fp,
                    content: formattedNote,
                    fingerprint: fp))
                result.parkedProposals += 1
            }
        }

        if !pendingAutoReports.isEmpty {
            let digestBody: String
            if pendingAutoReports.count == 1 {
                digestBody = pendingAutoReports[0].formatted
            } else {
                var sections = ["[auto-dream] Post-session bug digest (\(pendingAutoReports.count) items)"]
                for (index, item) in pendingAutoReports.enumerated() {
                    sections.append(
                        "\(index + 1). \(item.title) [\(item.severity)] (\(item.fp))\n\(item.report)")
                }
                digestBody = sections.joined(separator: "\n\n")
            }
            let delivered = await bridge.deliverBugReportPrompt(digestBody)
            if delivered {
                for item in pendingAutoReports {
                    memoryStore.markBugReported(fingerprint: item.fp, title: item.title, now: now)
                    memoryStore.recordDreamLog(CoordinatorDreamLogEntry(
                        createdAt: now,
                        kind: .bugReport,
                        status: .reported,
                        title: "Bug: \(item.title)",
                        detail: item.report,
                        key: item.fp))
                    result.reportedBugs += 1
                }
            } else {
                for item in pendingAutoReports {
                    memoryStore.enqueueDreamProposal(CoordinatorDreamProposal(
                        createdAt: now,
                        kind: .bugReport,
                        title: "Bug: \(item.title)",
                        summary: item.report,
                        key: item.fp,
                        content: item.formatted,
                        fingerprint: item.fp))
                    result.parkedProposals += 1
                }
            }
        }

        return result
    }

    static func parsePayload(from raw: String) -> Payload? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let candidate: String
        if let start = trimmed.firstIndex(of: "{"),
            let end = trimmed.lastIndex(of: "}"),
            start <= end
        {
            candidate = String(trimmed[start...end])
        } else {
            candidate = trimmed
        }
        guard let data = candidate.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(Payload.self, from: data)
    }

    private static func isHighConfidence(_ raw: String?) -> Bool {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            !raw.isEmpty
        else { return true }
        return raw == "high"
    }
}
