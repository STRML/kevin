import Foundation
import UIKit

/// Priority tier for an item in the unified Action Queue.
/// Blocked prompts always lead, followed by errors, then unacknowledged done turns.
enum ActionQueueKind: Int, Hashable, Sendable, Comparable {
    case blocked = 0
    case error = 1
    case done = 2

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    init?(status: AgentStatus) {
        switch status {
        case .blocked:
            self = .blocked
        case .error:
            self = .error
        case .done:
            self = .done
        default:
            return nil
        }
    }

    /// Maps an agent's live status plus unread state to a queue tier.
    /// Agents that finished a turn and settled to `.idle` while still unread
    /// (blue dot) surface in the `.done` review tier until opened or dismissed.
    init?(status: AgentStatus, isUnread: Bool) {
        if let direct = Self(status: status) {
            self = direct
        } else if status == .idle, isUnread {
            self = .done
        } else {
            return nil
        }
    }

    var badgeTitle: String {
        switch self {
        case .blocked:
            String(localized: "Blocked")
        case .error:
            String(localized: "Error")
        case .done:
            String(
                localized: "Agent status Done",
                defaultValue: "Done",
                comment: "Agent status, not the button that closes a sheet")
        }
    }

    var inkUIColor: UIColor {
        switch self {
        case .blocked, .error:
            AgentStatusPalette.redInk
        case .done:
            AgentStatusPalette.greenInk
        }
    }

    var tintUIColor: UIColor {
        switch self {
        case .blocked, .error:
            AgentStatusPalette.red
        case .done:
            AgentStatusPalette.green
        }
    }
}

/// One verified, selectable option parsed from a live agent prompt.
struct ActionQueueChoice: Identifiable, Hashable, Sendable {
    let id: String
    let label: String
    let detail: String?
    let role: DialogOptionRole
    /// One-based ordinal inside `BlockedDialog.options`, when parsed as a known dialog.
    let ordinal: Int?
    /// Explicit numbered choice key, when parsed from a numbered or generic prompt.
    let number: Int?
    /// When non-nil, choosing this option first persists these Antigravity CLI rules into
    /// `~/.gemini/config/projects/<id>.json` before sending the terminal approval key.
    var projectAllowRules: [String]? = nil

    var isPrimary: Bool {
        switch role {
        case .approve, .trust, .submit:
            true
        default:
            false
        }
    }

    var isDestructive: Bool {
        switch role {
        case .decline, .cancel, .exitProgram:
            true
        default:
            false
        }
    }

    var isPersistentOrModeSwitch: Bool {
        switch role {
        case .approvePersistent, .approveModeSwitch:
            true
        default:
            false
        }
    }

    /// Compact label for tight Deck quick-action buttons while keeping exact meaning.
    var compactLabel: String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if let number, role == .answer {
            if trimmed.count > 24 {
                return "\(number). \(trimmed.prefix(23))…"
            }
            return "\(number). \(trimmed)"
        }
        if isPersistentOrModeSwitch, trimmed.count > 24 {
            let lowered = trimmed.lowercased()
            if lowered.contains("don't ask again") || lowered.contains("always allow") {
                return String(localized: "Always allow…")
            }
            if lowered.contains("session") {
                return String(localized: "Allow for session")
            }
            if role == .approveModeSwitch {
                return String(localized: "Auto-approve mode")
            }
            return "\(trimmed.prefix(23))…"
        }
        return label
    }
}

/// Live-screen prompt enrichment state for a blocked item.
struct ActionQueuePromptSnapshot: Equatable, Sendable {
    enum State: Equatable, Sendable {
        case idle
        case loading
        case dialog(
            title: String,
            summary: String?,
            detailText: String?,
            choices: [ActionQueueChoice],
            fingerprint: DialogFingerprint,
            program: ChatProgram,
            isMonospacedDetail: Bool,
            requiresTerminalReason: String?
        )
        case generic(
            title: String,
            excerptText: String,
            choices: [ActionQueueChoice],
            fingerprint: DialogFingerprint,
            program: ChatProgram
        )
        case needsTerminal(reason: String)
        case failed(String)
    }

    var state: State = .idle
    var readAt: Date? = nil

    static let idle = ActionQueuePromptSnapshot(state: .idle, readAt: nil)
}

/// Execution state for an inline action tapped from the Deck, Queue, Triage sheet, or Banner.
enum ActionQueueExecutionState: Equatable, Sendable {
    case idle
    case sending(choiceID: String)
    case sent(label: String)
    case failed(String)

    var isSending: Bool {
        if case .sending = self { return true }
        return false
    }

    /// True from the moment an answer is tapped until the server clears the blocked state
    /// (covering both key delivery `.sending` and post-send `.sent` waiting on the server).
    var isProcessing: Bool {
        switch self {
        case .sending, .sent: true
        case .idle, .failed: false
        }
    }

    var processingStatusText: String? {
        switch self {
        case .sending:
            String(localized: "Sending...")
        case .sent(let label):
            String(localized: "Sent “\(label)” · Waiting for server...")
        case .idle, .failed:
            nil
        }
    }
}

/// One actionable item surfaced in the Needs You Deck and Triage Sheet.
struct ActionQueueItem: Identifiable, Equatable, Sendable {
    var id: ConsoleAgent.ID { agent.id }
    let agent: ConsoleAgent
    let kind: ActionQueueKind
    let waitingSince: Date
    let lastActivityAt: Date?
    let displayTitle: String
    let harnessLabel: String
    let workspaceSubtitle: String?
    let fallbackSummary: String?
    var prompt: ActionQueuePromptSnapshot = .idle
    var execution: ActionQueueExecutionState = .idle

    var isBlocked: Bool { kind == .blocked }
    var isProcessing: Bool { execution.isProcessing }

    var sortTimestamp: Date {
        lastActivityAt ?? waitingSince
    }

    var inlineChoices: [ActionQueueChoice] {
        let raw: [ActionQueueChoice] = switch prompt.state {
        case .dialog(_, _, _, let choices, _, _, _, let requiresTerminalReason):
            requiresTerminalReason == nil ? choices : []
        case .generic(_, _, let choices, _, _):
            choices
        case .idle, .loading, .needsTerminal, .failed:
            []
        }
        return Self.orderedInlineChoices(raw)
    }

    /// Places primary approve (`Yes`) and decline (`No`) first before persistent/mode-switch options
    /// so narrow screens never push `No` offscreen behind a long persistent label.
    private static func orderedInlineChoices(_ choices: [ActionQueueChoice]) -> [ActionQueueChoice] {
        guard choices.contains(where: \.isPersistentOrModeSwitch) else { return choices }
        var ordered: [ActionQueueChoice] = []
        ordered.reserveCapacity(choices.count)
        ordered.append(contentsOf: choices.filter(\.isPrimary))
        ordered.append(contentsOf: choices.filter { $0.isDestructive && !$0.isPrimary })
        ordered.append(contentsOf: choices.filter { !$0.isPrimary && !$0.isDestructive })
        return ordered
    }

    /// Up to 3 high-signal choices for compact Deck cards: primary approve, decline, and one extra option.
    var primaryInlineChoices: [ActionQueueChoice] {
        let all = inlineChoices
        guard all.count > 3 else { return all }
        var picked: [ActionQueueChoice] = []
        if let approve = all.first(where: { $0.role == .approve || $0.role == .trust || $0.role == .submit }) {
            picked.append(approve)
        }
        if let decline = all.first(where: { $0.isDestructive }), !picked.contains(decline) {
            picked.append(decline)
        }
        for choice in all where picked.count < 3 && !picked.contains(choice) {
            picked.append(choice)
        }
        return picked
    }

    var promptTitle: String? {
        switch prompt.state {
        case .dialog(let title, _, _, _, _, _, _, _):
            title
        case .generic(let title, _, _, _, _):
            title
        case .idle, .loading, .needsTerminal, .failed:
            nil
        }
    }

    var summaryText: String {
        switch prompt.state {
        case .dialog(let title, let summary, _, _, _, _, _, _):
            if let summary, !summary.isEmpty {
                return summary
            }
            return title
        case .generic(let title, let excerptText, _, _, _):
            let firstLine = excerptText
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .first { !$0.isEmpty }
            return firstLine ?? title
        case .needsTerminal(let reason):
            return reason
        case .failed(let reason):
            return reason
        case .idle, .loading:
            if let fallbackSummary, !fallbackSummary.isEmpty {
                return fallbackSummary
            }
            switch kind {
            case .blocked:
                return String(localized: "Waiting for input")
            case .error:
                return String(localized: "Reported an error")
            case .done:
                return String(localized: "Finished turn")
            }
        }
    }

    var fullDetailText: String? {
        switch prompt.state {
        case .dialog(_, let summary, let detailText, _, _, _, _, _):
            detailText ?? summary
        case .generic(_, let excerptText, _, _, _):
            excerptText.isEmpty ? nil : excerptText
        case .needsTerminal(let reason):
            reason
        case .failed(let reason):
            reason
        case .idle, .loading:
            fallbackSummary
        }
    }

    var isMonospacedDetail: Bool {
        switch prompt.state {
        case .dialog(_, _, _, _, _, _, let isMonospaced, _):
            isMonospaced
        case .generic:
            true
        default:
            false
        }
    }

    var inlineNotice: String? {
        if case .failed(let message) = execution {
            return message
        }
        switch prompt.state {
        case .dialog(_, _, _, _, _, _, _, let reason?):
            return reason
        case .needsTerminal(let reason):
            return reason
        case .failed(let reason):
            return reason
        default:
            return nil
        }
    }
}

/// Extracts concise display summaries and verified inline choices from parsed dialogs.
enum ActionQueuePromptExtractor {
    static let permissionDialogKinds: Set<BlockedDialogKind> = [
        .claudeBash, .claudeFileEdit, .claudeFileCreate, .claudeFileRead, .claudeFetch,
        .codexExec, .codexPatch, .codexNetwork,
        .ompApproval,
        .grokPermission,
        .openCodePermission,
        .agyCommand, .agyFileEdit, .agyFileCreate, .agyFileAccess, .agySubagentApproval,
        .devinPermission, .droidPermission,
    ]

    static func snapshot(
        from result: DialogParseResult,
        screen: ANSIScreen,
        program: ChatProgram,
        canWriteInline: Bool,
        readAt: Date,
        agyProjectContext: AgyProjectConfigStore.ProjectContext? = nil,
        request: ChatPendingRequest? = nil
    ) -> ActionQueuePromptSnapshot? {
        if screen.cmuxDialogRead?.showsLiveRows == false {
            return ActionQueuePromptSnapshot(
                state: .needsTerminal(
                    reason: String(localized: "Terminal view is scrolled away from the live prompt. Open Terminal to answer.")),
                readAt: readAt)
        }
        switch result {
        case .dialog(let dialog):
            return snapshot(
                from: dialog,
                canWriteInline: canWriteInline,
                readAt: readAt,
                agyProjectContext: agyProjectContext,
                request: request)
        case .unrecognized(let excerpt):
            let lines = excerpt.displayLines ?? excerpt.rows.map(\.trimmedText)
            let excerptText = lines
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            var choices: [ActionQueueChoice] = []
            if canWriteInline {
                for number in excerpt.numbered.keys.sorted() {
                    guard let label = excerpt.numbered[number],
                        (try? DialogActionPlanner.plan(number: number, for: excerpt, program: program)) != nil
                    else { continue }
                    let (cleanLabel, shortcut) = DialogRowScanner.splitShortcut(label)
                    let role = DialogRowScanner.permissionRole(for: cleanLabel, shortcut: shortcut) ?? .answer
                    choices.append(ActionQueueChoice(
                        id: "num-\(number)",
                        label: cleanLabel.isEmpty ? label : cleanLabel,
                        detail: nil,
                        role: role,
                        ordinal: nil,
                        number: number))
                }
            }
            if choices.isEmpty {
                return ActionQueuePromptSnapshot(
                    state: .needsTerminal(
                        reason: String(localized: "This prompt needs review in Chat or Terminal.")),
                    readAt: readAt)
            }
            return ActionQueuePromptSnapshot(
                state: .generic(
                    title: String(localized: "Prompt waiting"),
                    excerptText: excerptText,
                    choices: choices,
                    fingerprint: excerpt.fingerprint,
                    program: program),
                readAt: readAt)
        case .none:
            if program == .agy, screen.cmuxDialogRead?.showsLiveRows != false {
                let agy = AgyScreen(screen)
                if agy.composer != nil && !agy.showsDialog {
                    return nil
                }
            }
            return ActionQueuePromptSnapshot(
                state: .needsTerminal(
                    reason: String(localized: "Open Chat or Terminal to view this prompt.")),
                readAt: readAt)
        }
    }

    static func snapshot(
        from dialog: BlockedDialog,
        canWriteInline: Bool,
        readAt: Date,
        agyProjectContext: AgyProjectConfigStore.ProjectContext? = nil,
        request: ChatPendingRequest? = nil
    ) -> ActionQueuePromptSnapshot {
        let content = extractContent(from: dialog)
        var requiresTerminalReason: String? = nil
        if !canWriteInline {
            requiresTerminalReason = String(localized: "Open Chat or Terminal to answer this prompt.")
        } else if dialog.answersHeld {
            requiresTerminalReason = String(localized: "The terminal composer holds focus. Open Terminal to answer.")
        } else if dialog.hasTypedText {
            requiresTerminalReason = String(localized: "Text is already typed in this prompt. Finish it in Terminal.")
        } else if dialog.isMultiSelect {
            requiresTerminalReason = String(localized: "Multi-select prompt. Open Chat to choose options.")
        } else if let page = dialog.questionPage, page.count > 1 {
            requiresTerminalReason = String(localized: "Question \(page.index) of \(page.count). Open Chat to answer all questions.")
        } else if dialog.subject.questionHeaders.count > 1 {
            requiresTerminalReason = String(localized: "Multi-question prompt. Open Chat to answer all questions.")
        }

        var choices: [ActionQueueChoice] = []
        if requiresTerminalReason == nil {
            for option in dialog.options {
                guard option.role != .otherText, option.role != .next else { continue }
                guard (try? DialogActionPlanner.plan(.choose(ordinal: option.ordinal), for: dialog)) != nil else {
                    continue
                }
                choices.append(ActionQueueChoice(
                    id: "opt-\(option.ordinal)",
                    label: option.label,
                    detail: option.detail,
                    role: option.role,
                    ordinal: option.ordinal,
                    number: option.number))
            }
            if dialog.program == .agy,
                let projectContext = agyProjectContext,
                let inference = AgyProjectPermissionRule.infer(
                    for: dialog,
                    request: request,
                    agentDirectory: projectContext.directory,
                    projectRoot: projectContext.canonicalProjectRoot),
                let approveOrdinal = BlockedCardStore.agyProjectApprovalOrdinal(
                    in: dialog, for: inference.primary.rules),
                (try? DialogActionPlanner.plan(.choose(ordinal: approveOrdinal), for: dialog)) != nil
            {
                let projectLabel = projectContext.displayName.map {
                    String(localized: "Always allow for \($0)")
                } ?? String(localized: "Always allow for project")
                let projectChoice = ActionQueueChoice(
                    id: "agy-project-allow",
                    label: projectLabel,
                    detail: inference.primary.rules.joined(separator: " · "),
                    role: .approvePersistent,
                    ordinal: approveOrdinal,
                    number: nil,
                    projectAllowRules: inference.primary.rules)
                // Insert right after the primary approve/decline choices so it is easy to reach.
                if let insertAt = choices.firstIndex(where: { $0.isPersistentOrModeSwitch }) {
                    choices.insert(projectChoice, at: insertAt)
                } else {
                    choices.append(projectChoice)
                }
            }
            if choices.isEmpty {
                requiresTerminalReason = String(localized: "This prompt requires typed input. Open Chat or Terminal.")
            }
        }

        return ActionQueuePromptSnapshot(
            state: .dialog(
                title: dialog.title,
                summary: content.summary,
                detailText: content.detailText,
                choices: choices,
                fingerprint: dialog.fingerprint,
                program: dialog.program,
                isMonospacedDetail: content.isMonospaced,
                requiresTerminalReason: requiresTerminalReason),
            readAt: readAt)
    }

    private struct ExtractedContent {
        let summary: String?
        let detailText: String?
        let isMonospaced: Bool
    }

    private static func extractContent(from dialog: BlockedDialog) -> ExtractedContent {
        let subject = dialog.subject
        if let command = nonEmpty(subject.command) {
            var parts: [String] = []
            if let desc = nonEmpty(subject.commandDescription) ?? nonEmpty(subject.reason) {
                parts.append(desc)
            }
            parts.append("$ \(command)")
            return ExtractedContent(
                summary: command,
                detailText: parts.joined(separator: "\n\n"),
                isMonospaced: true)
        }
        if let filePath = nonEmpty(subject.filePath) {
            var lines = [filePath]
            if !subject.changeLines.isEmpty {
                lines.append("")
                lines.append(contentsOf: subject.changeLines)
            }
            return ExtractedContent(
                summary: filePath,
                detailText: lines.joined(separator: "\n"),
                isMonospaced: true)
        }
        if !subject.destinations.isEmpty {
            let joined = subject.destinations.joined(separator: "\n")
            return ExtractedContent(
                summary: subject.destinations.first,
                detailText: joined,
                isMonospaced: true)
        }
        if let url = nonEmpty(subject.url) {
            var parts = [url]
            if let prompt = nonEmpty(subject.prompt) {
                parts.append(prompt)
            }
            return ExtractedContent(
                summary: url,
                detailText: parts.joined(separator: "\n\n"),
                isMonospaced: false)
        }
        if let question = nonEmpty(subject.question) {
            return ExtractedContent(
                summary: question,
                detailText: question,
                isMonospaced: false)
        }
        if !subject.reviewAnswers.isEmpty {
            let lines = subject.reviewAnswers.map { pair in
                let answer = pair.answer.isEmpty ? String(localized: "Not answered") : pair.answer
                return "\(pair.question): \(answer)"
            }
            return ExtractedContent(
                summary: lines.first,
                detailText: lines.joined(separator: "\n"),
                isMonospaced: false)
        }
        if let workspacePath = nonEmpty(subject.workspacePath) {
            let bodyLines = dialog.body.filter { !$0.isEmpty }
            return ExtractedContent(
                summary: workspacePath,
                detailText: bodyLines.isEmpty ? workspacePath : bodyLines.joined(separator: "\n"),
                isMonospaced: false)
        }
        if !subject.notes.isEmpty {
            let joined = subject.notes.joined(separator: "\n")
            return ExtractedContent(
                summary: subject.notes.first,
                detailText: joined,
                isMonospaced: true)
        }
        let bodyLines = dialog.body.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if !bodyLines.isEmpty {
            return ExtractedContent(
                summary: bodyLines.first,
                detailText: bodyLines.joined(separator: "\n"),
                isMonospaced: false)
        }
        return ExtractedContent(summary: nil, detailText: nil, isMonospaced: false)
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
