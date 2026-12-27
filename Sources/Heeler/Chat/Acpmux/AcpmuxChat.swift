import Foundation
import SwiftUI

/// Connection to a `cmux-next` native `acpmux` conversation tab, routed through
/// `CmuxHostLoop` over the active SSH/FastEdge link.
struct AcpmuxChatConnection: Sendable {
    let sessionID: String
    let read: @Sendable (_ afterSeq: Int?) async throws -> AcpmuxReadPage
    let prompt: @Sendable (_ text: String, _ steer: Bool) async throws -> Void
    let cancel: @Sendable () async throws -> Void
    let feedReply: @Sendable (_ requestID: String, _ kind: String, _ selections: [String]?, _ mode: String?) async throws -> Void
}

/// Decoded `_acpmux/attach` / `_acpmux/events` response payload.
struct AcpmuxReadPage: Sendable, Equatable {
    let events: [AcpmuxSessionEvent]
    let lastSeq: Int

    init(events: [AcpmuxSessionEvent], lastSeq: Int? = nil) {
        self.events = events
        self.lastSeq = lastSeq ?? events.map(\.seq).max() ?? 0
    }

    static func decode(from data: Data) -> AcpmuxReadPage {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return AcpmuxReadPage(events: [], lastSeq: 0)
        }
        let rawEvents = root["events"] as? [[String: Any]] ?? []
        var parsed: [AcpmuxSessionEvent] = []
        parsed.reserveCapacity(rawEvents.count)
        for (idx, obj) in rawEvents.enumerated() {
            if let event = AcpmuxSessionEvent.parse(obj, fallbackSeq: idx + 1) {
                parsed.append(event)
            }
        }
        let session = root["session"] as? [String: Any]
        let explicitLastSeq = (root["lastSeq"] as? Int)
            ?? (session?["lastSeq"] as? Int)
            ?? parsed.map(\.seq).max()
            ?? 0
        return AcpmuxReadPage(events: parsed, lastSeq: explicitLastSeq)
    }
}

/// One normalized event from an `acpmux` session stream, serialized into `ChatLine.data`.
struct AcpmuxSessionEvent: Codable, Equatable, Sendable {
    enum EventKind: String, Codable, Sendable {
        case userMessage = "user_message"
        case assistantText = "agent_message"
        case reasoning = "agent_thought"
        case toolCall = "tool_call"
        case toolUpdate = "tool_call_update"
        case turnEnd = "turn_end"
        case notice = "notice"
    }

    let seq: Int
    let at: String?
    let kind: EventKind
    let text: String?
    let callID: String?
    let toolName: String?
    let toolTitle: String?
    let toolStatus: String?
    let outputPreview: String?
    let interrupted: Bool?

    static func parse(_ object: [String: Any], fallbackSeq: Int) -> AcpmuxSessionEvent? {
        let seq = (object["seq"] as? Int) ?? fallbackSeq
        let at = object["at"] as? String
        let rawKind = (object["kind"] as? String ?? "").lowercased()
        let msg = object["msg"] as? [String: Any] ?? object
        let method = (msg["method"] as? String ?? "").lowercased()
        let params = msg["params"] as? [String: Any] ?? msg
        let update = params["update"] as? [String: Any] ?? params
        let sessionUpdate = (update["sessionUpdate"] as? String ?? "").lowercased()

        // User prompt
        if rawKind == "user_message" || rawKind == "prompt" || method == "session/prompt"
            || sessionUpdate == "user_message_chunk" || sessionUpdate == "user_message"
        {
            let text = Self.extractText(from: update) ?? Self.extractText(from: params) ?? Self.extractText(from: msg)
            guard let text, !text.isEmpty else { return nil }
            return AcpmuxSessionEvent(
                seq: seq, at: at, kind: .userMessage, text: text,
                callID: nil, toolName: nil, toolTitle: nil, toolStatus: nil, outputPreview: nil, interrupted: nil)
        }

        // Assistant message / chunk
        if rawKind == "agent_message" || rawKind == "agent_message_chunk" || rawKind == "assistant"
            || sessionUpdate == "agent_message_chunk" || sessionUpdate == "agent_message"
        {
            let text = Self.extractText(from: update) ?? Self.extractText(from: params) ?? Self.extractText(from: msg)
            guard let text, !text.isEmpty else { return nil }
            return AcpmuxSessionEvent(
                seq: seq, at: at, kind: .assistantText, text: text,
                callID: nil, toolName: nil, toolTitle: nil, toolStatus: nil, outputPreview: nil, interrupted: nil)
        }

        // Reasoning / thought chunk
        if rawKind == "agent_thought" || rawKind == "agent_thought_chunk" || rawKind == "thought"
            || sessionUpdate == "agent_thought_chunk" || sessionUpdate == "agent_thought"
        {
            let text = Self.extractText(from: update) ?? Self.extractText(from: params) ?? Self.extractText(from: msg)
            guard let text, !text.isEmpty else { return nil }
            return AcpmuxSessionEvent(
                seq: seq, at: at, kind: .reasoning, text: text,
                callID: nil, toolName: nil, toolTitle: nil, toolStatus: nil, outputPreview: nil, interrupted: nil)
        }

        // Tool call start
        if rawKind == "tool_call" || sessionUpdate == "tool_call" {
            let callID = (update["toolCallId"] as? String) ?? (update["callId"] as? String)
                ?? (update["id"] as? String) ?? "call-\(seq)"
            let name = (update["kind"] as? String) ?? (update["name"] as? String) ?? "tool"
            let title = (update["title"] as? String) ?? name
            let status = update["status"] as? String
            return AcpmuxSessionEvent(
                seq: seq, at: at, kind: .toolCall, text: Self.extractText(from: update),
                callID: callID, toolName: name, toolTitle: title, toolStatus: status, outputPreview: nil, interrupted: nil)
        }

        // Tool call update / completion
        if rawKind == "tool_call_update" || sessionUpdate == "tool_call_update" {
            let callID = (update["toolCallId"] as? String) ?? (update["callId"] as? String)
                ?? (update["id"] as? String)
            guard let callID else { return nil }
            let status = update["status"] as? String
            let preview = Self.extractText(from: update)
            return AcpmuxSessionEvent(
                seq: seq, at: at, kind: .toolUpdate, text: nil,
                callID: callID, toolName: update["kind"] as? String,
                toolTitle: update["title"] as? String, toolStatus: status, outputPreview: preview, interrupted: nil)
        }

        // Turn end / cancel
        if rawKind == "turn_end" || rawKind == "turn_cancelled" || method == "session/cancel"
            || sessionUpdate == "turn_end"
        {
            let stopReason = (update["stopReason"] as? String ?? params["stopReason"] as? String ?? "").lowercased()
            let cancelled = rawKind == "turn_cancelled" || method == "session/cancel"
                || stopReason == "cancelled" || stopReason == "canceled"
            return AcpmuxSessionEvent(
                seq: seq, at: at, kind: .turnEnd, text: nil,
                callID: nil, toolName: nil, toolTitle: nil, toolStatus: nil, outputPreview: nil, interrupted: cancelled)
        }

        // Error / notice
        if rawKind == "error" || rawKind == "notice" {
            let text = Self.extractText(from: update) ?? (msg["message"] as? String)
            guard let text, !text.isEmpty else { return nil }
            return AcpmuxSessionEvent(
                seq: seq, at: at, kind: .notice, text: text,
                callID: nil, toolName: nil, toolTitle: nil, toolStatus: nil, outputPreview: nil, interrupted: nil)
        }

        return nil
    }

    private static func extractText(from dict: [String: Any]) -> String? {
        if let text = dict["text"] as? String, !text.isEmpty { return text }
        if let content = dict["content"] as? String, !content.isEmpty { return content }
        if let contentObj = dict["content"] as? [String: Any], let text = contentObj["text"] as? String, !text.isEmpty {
            return text
        }
        if let promptParts = dict["prompt"] as? [[String: Any]] {
            let joined = promptParts.compactMap { $0["text"] as? String }.joined(separator: "\n")
            if !joined.isEmpty { return joined }
        }
        if let contentParts = dict["content"] as? [[String: Any]] {
            let joined = contentParts.compactMap { part -> String? in
                if let text = part["text"] as? String { return text }
                if let inner = part["content"] as? [String: Any], let text = inner["text"] as? String { return text }
                return nil
            }.joined(separator: "\n")
            if !joined.isEmpty { return joined }
        }
        return nil
    }
}

/// RPC-backed transcript source for `cmux-next` native `acpmux` tabs.
struct AcpmuxRecordSource: ChatTranscriptSource {
    let sessionID: String
    var path: String { "acpmux/" + sessionID }
    var head: Data? { Data(sessionID.utf8) }
    private var lastSeq = 0
    private var seenSeqs: Set<Int> = []
    var readOffset: UInt64 { UInt64(lastSeq) }
    var windowStart: UInt64? { 0 }
    var hasUnreadRecords: Bool { false }
    var hasOlder: Bool { false }
    var olderPageLengths: (first: Int, maximum: Int) { (0, 0) }
    var automaticOlderSearch: Int? { nil }
    var olderSearchExhausted: Bool { true }

    init(sessionID: String) {
        self.sessionID = sessionID
    }

    mutating func open(_ files: ChatHostFiles) async throws -> [ChatLine]? {
        guard let acpmux = files.acpmux else {
            throw TransportError.hostFeatureUnavailable(feature: String(localized: "acpmux chat"))
        }
        let page = try await acpmux.read(nil)
        seenSeqs.removeAll(keepingCapacity: true)
        lastSeq = page.lastSeq
        return encode(page.events)
    }

    mutating func poll(_ files: ChatHostFiles) async throws -> TranscriptFollower.Change {
        guard let acpmux = files.acpmux else {
            throw TransportError.hostFeatureUnavailable(feature: String(localized: "acpmux chat"))
        }
        let page = try await acpmux.read(lastSeq > 0 ? lastSeq : nil)
        lastSeq = max(lastSeq, page.lastSeq)
        let lines = encode(page.events)
        return lines.isEmpty ? .unchanged : .appended(lines)
    }

    mutating func beginOlderSearch() {}

    mutating func loadOlder(_ files: ChatHostFiles, length: Int?, limit: Int?) async throws -> TranscriptFollower.OlderPage {
        .headReached
    }

    func line(at reference: ChatOutputReference, files: ChatHostFiles) async throws -> ChatLine? { nil }

    private mutating func encode(_ events: [AcpmuxSessionEvent]) -> [ChatLine] {
        let encoder = JSONEncoder()
        var out: [ChatLine] = []
        for event in events {
            guard seenSeqs.insert(event.seq).inserted else { continue }
            if let data = try? encoder.encode(event) {
                out.append(ChatLine(offset: UInt64(event.seq), data: data))
            }
        }
        return out
    }
}

/// Reduces normalized `AcpmuxSessionEvent` lines into a `ChatTranscript`.
struct AcpmuxTranscriptReducer: ChatTranscriptReducer {
    static let revision = 1
    private var eventsBySeq: [UInt64: AcpmuxSessionEvent] = [:]

    mutating func append(_ lines: [ChatLine]) {
        let decoder = JSONDecoder()
        for line in lines {
            guard let event = try? decoder.decode(AcpmuxSessionEvent.self, from: line.data) else { continue }
            eventsBySeq[line.offset] = event
        }
    }

    mutating func prepend(_ lines: [ChatLine]) { append(lines) }

    func transcript(_ context: ChatProjectionContext) -> ChatTranscript {
        var transcript = ChatTranscript()
        var toolIndices: [String: Int] = [:]

        for offset in eventsBySeq.keys.sorted() {
            guard let event = eventsBySeq[offset] else { continue }
            let id = ChatEntryID("acpmux:\(event.seq)")

            switch event.kind {
            case .userMessage:
                guard let text = event.text, !text.isEmpty else { continue }
                let entry = ChatEntry(id: id, sourceOffset: offset, content: .user(ChatUserMessage(text: text)))
                transcript.entries.append(entry)
                transcript.latestPromptOffset = offset
                transcript.recordedPrompts.append(.init(offset: offset, text: text, entryID: id))
                if transcript.title == nil { transcript.title = String(text.prefix(120)) }
                let date = event.at.flatMap {
                    (try? Date($0, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
                        ?? (try? Date($0, strategy: .iso8601))
                }
                transcript.turns.append(ChatTurn(firstEntryID: id, startedAt: date))

            case .assistantText:
                guard let text = event.text, !text.isEmpty else { continue }
                if let lastIdx = transcript.entries.indices.last,
                   case .assistant(var existing) = transcript.entries[lastIdx].content
                {
                    existing.text += text
                    transcript.entries[lastIdx].content = .assistant(existing)
                } else {
                    transcript.entries.append(.init(id: id, sourceOffset: offset, content: .assistant(.init(text: text))))
                }

            case .reasoning:
                guard let text = event.text, !text.isEmpty else { continue }
                if let lastIdx = transcript.entries.indices.last,
                   case .reasoning(var existing) = transcript.entries[lastIdx].content
                {
                    existing.text += text
                    transcript.entries[lastIdx].content = .reasoning(existing)
                } else {
                    transcript.entries.append(.init(id: id, sourceOffset: offset, content: .reasoning(.init(text: text))))
                }

            case .toolCall:
                let callID = event.callID ?? "call-\(event.seq)"
                let name = event.toolName ?? "tool"
                let title = event.toolTitle ?? name
                let status = Self.mapToolStatus(event.toolStatus)
                toolIndices[callID] = transcript.entries.count
                transcript.entries.append(.init(
                    id: id,
                    sourceOffset: offset,
                    content: .tool(.init(
                        kind: .other,
                        name: name,
                        title: title,
                        subtitle: event.text ?? "",
                        status: status,
                        callID: callID))))

            case .toolUpdate:
                guard let callID = event.callID,
                      let index = toolIndices[callID],
                      case .tool(var tool) = transcript.entries[index].content
                else { continue }
                if let title = event.toolTitle, !title.isEmpty { tool.title = title }
                if let rawStatus = event.toolStatus { tool.status = Self.mapToolStatus(rawStatus) }
                if let preview = event.outputPreview, !preview.isEmpty {
                    tool.preview = ChatToolPreview(text: preview, isTruncated: false, imageCount: 0)
                }
                transcript.entries[index].content = .tool(tool)

            case .turnEnd:
                if !transcript.turns.isEmpty {
                    transcript.turns[transcript.turns.count - 1].ending =
                        event.interrupted == true ? .interrupted : .completed
                }

            case .notice:
                guard let text = event.text, !text.isEmpty else { continue }
                transcript.entries.append(.init(id: id, sourceOffset: offset, content: .notice(.init(kind: .system, title: text))))
            }
        }
        return transcript
    }

    func output(of line: ChatLine, for tool: ChatToolActivity) -> ChatToolOutput? {
        guard let event = try? JSONDecoder().decode(AcpmuxSessionEvent.self, from: line.data),
              let preview = event.outputPreview, !preview.isEmpty
        else { return nil }
        return .preview(ChatToolPreview(text: preview, isTruncated: false, imageCount: 0))
    }

    private static func mapToolStatus(_ raw: String?) -> ChatToolActivity.Status {
        switch (raw ?? "").lowercased() {
        case "completed", "done", "succeeded", "success": .succeeded
        case "failed", "error": .failed
        case "cancelled", "canceled", "interrupted": .interrupted
        default: .running
        }
    }
}

extension ChatTranscriptAdapter {
    /// Transcript adapter for `cmux-next` native `acpmux` conversation tabs.
    static let acpmux = ChatTranscriptAdapter(
        revision: AcpmuxTranscriptReducer.revision,
        joinsCachedHistory: false,
        makeReducer: { _ in AcpmuxTranscriptReducer() },
        echoesByEntry: true,
        makeRecordSource: { id, _ in AcpmuxRecordSource(sessionID: id) })
}

/// Sends prompts directly to an `acpmux` conversation tab via `session/prompt`.
@MainActor
final class AcpmuxComposerSend: CheckedComposerSend {
    private let connection: AcpmuxChatConnection

    init(connection: AcpmuxChatConnection) {
        self.connection = connection
    }

    func send(
        _ text: String, route: ComposerRoute, attach: AgentAttachStore?, verifying: ComposerWriteVerification?
    ) async -> CheckedSendOutcome {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failed(String(localized: "Enter a message to send.")) }
        do {
            try await connection.prompt(text, false)
            return .submitted
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}

/// Native card for answering `cmux-next` `feed.list` pending questions and
/// denying permission dialogs (`feed.question.reply` / `feed.permission.reply`).
struct CmuxFeedDialogCardView: View {
    let dialog: CmuxFeedDialog
    let onReply: @MainActor (_ selections: [String]?, _ mode: String?) async throws -> Void

    @State private var selectedByQuestion: [String: Set<String>] = [:]
    @State private var otherText: String = ""
    @State private var isSending = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: dialog.isPermission ? "hand.raised.fill" : "questionmark.circle.fill")
                    .foregroundStyle(dialog.isPermission ? .orange : .accentColor)
                Text(dialog.title ?? (dialog.isPermission ? String(localized: "Permission Request") : String(localized: "Question")))
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                Spacer(minLength: 0)
            }

            if dialog.isQuestion {
                questionContent
            } else {
                permissionContent
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(.separator.opacity(0.45), lineWidth: 1)
        )
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
    }

    @ViewBuilder
    private var questionContent: some View {
        ForEach(dialog.questions) { question in
            VStack(alignment: .leading, spacing: 6) {
                if let header = question.header, !header.isEmpty {
                    Text(header)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                if !question.prompt.isEmpty {
                    Text(question.prompt)
                        .font(.subheadline)
                }
                if !question.options.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(question.options) { option in
                            let isSelected = selectedByQuestion[question.id]?.contains(option.label) == true
                            Button {
                                if question.multiSelect {
                                    var set = selectedByQuestion[question.id] ?? []
                                    if set.contains(option.label) { set.remove(option.label) }
                                    else { set.insert(option.label) }
                                    selectedByQuestion[question.id] = set
                                } else if dialog.questions.count == 1 {
                                    submit(selections: [option.label], mode: nil)
                                } else {
                                    selectedByQuestion[question.id] = [option.label]
                                }
                            } label: {
                                HStack {
                                    Text(option.label)
                                        .font(.subheadline)
                                        .multilineTextAlignment(.leading)
                                    Spacer(minLength: 8)
                                    if isSelected {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(
                                    (isSelected ? Color.accentColor.opacity(0.15) : Color.secondary.opacity(0.12)),
                                    in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                                )
                            }
                            .buttonStyle(.plain)
                            .disabled(isSending)
                        }
                    }
                }
                if question.allowsOther {
                    HStack(spacing: 8) {
                        TextField(String(localized: "Other answer…"), text: $otherText)
                            .textFieldStyle(.roundedBorder)
                            .font(.subheadline)
                            .disabled(isSending)
                        Button(String(localized: "Send")) {
                            let trimmed = otherText.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmed.isEmpty else { return }
                            submit(selections: [trimmed], mode: nil)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(isSending || otherText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
        if dialog.questions.count > 1 || dialog.questions.contains(where: \.multiSelect) {
            let allSelections = dialog.questions.flatMap { q in
                Array(selectedByQuestion[q.id] ?? [])
            }
            Button(String(localized: "Submit Answers")) {
                submit(selections: allSelections, mode: nil)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(isSending || allSelections.isEmpty)
        }
    }

    @ViewBuilder
    private var permissionContent: some View {
        if let tool = dialog.tool, !tool.isEmpty {
            Text(tool)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        if let command = dialog.command, !command.isEmpty {
            Text(command)
                .font(.caption.monospaced())
                .lineLimit(4)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        Text(String(localized: "Approving this permission requires confirming directly in the cmux window on the Mac."))
            .font(.caption)
            .foregroundStyle(.secondary)
        HStack(spacing: 10) {
            Button(role: .destructive) {
                submit(selections: nil, mode: "deny")
            } label: {
                Text(String(localized: "Deny"))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(isSending)
            Spacer(minLength: 0)
        }
    }

    private func submit(selections: [String]?, mode: String?) {
        errorMessage = nil
        isSending = true
        Task { @MainActor in
            defer { isSending = false }
            do {
                try await onReply(selections, mode)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
