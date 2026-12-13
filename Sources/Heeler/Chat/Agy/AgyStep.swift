import Foundation

/// One line of an Antigravity CLI `transcript_full.jsonl`: one step of the
/// conversation, which agy writes once the step is done and never rewrites.
///
/// Every line has `step_index`, `source`, `type`, `status` and `created_at`,
/// in that order, so a line cut short still says what it was. The full file
/// records tool arguments as JSON values; the compact `transcript.jsonl`
/// beside it encodes them as strings and cuts long fields.
struct AgyStep: Sendable, Equatable {
    enum Kind: Equatable, Sendable {
        /// `USER_INPUT`: a prompt, wrapped in `<USER_REQUEST>`.
        case userInput
        /// `PLANNER_RESPONSE`: the model's thinking, text and tool calls.
        case plannerResponse
        /// `GENERIC`: one tool call's result.
        case toolResult
        /// `SYSTEM_MESSAGE`: a background task's end, a restart notice, a
        /// message from another agent or a reminder.
        case systemMessage
        /// `CHECKPOINT`: a compaction's summary.
        case checkpoint
        /// `ERROR_MESSAGE`: an error the agent carries on after.
        case errorMessage
        /// `EPHEMERAL_MESSAGE`, which issue #644 names and 1.5.3 never
        /// wrote: nothing to show.
        case ephemeral
        case unknown(String)
    }

    enum Status: Equatable, Sendable {
        case done
        /// A tool result sent to the background; its end comes in a later
        /// system message.
        case running
        case error
        case other(String)
    }

    /// One `tool_calls` element. agy records no call id: results follow
    /// their planner response in call order.
    struct Call: Sendable, Equatable {
        let name: String
        let args: JSONValue?
    }

    struct Media: Sendable, Equatable {
        let mimeType: String?
        let uri: String?
    }

    struct SystemMessage: Equatable, Sendable {
        let timestamp: Date?
        let sender: String?
        let text: String
    }

    let offset: UInt64
    let length: Int
    let isTruncated: Bool
    let stepIndex: Int?
    let kind: Kind
    let status: Status
    /// The step's start, UTC to the second.
    let createdAt: Date?
    /// The model slug recorded on a `PLANNER_RESPONSE` step (agy 1.5.9+).
    let model: String?
    /// Prompt tokens measured on a `PLANNER_RESPONSE` step (`input_tokens + cache_read_tokens`).
    let contextTokens: Int?
    let content: String?
    let thinking: String?
    let calls: [Call]
    let error: String?
    let media: [Media]

    static let thinkingContentCap = 16 * 1_024
    static let toolResultContentCap = 64 * 1_024
    static let systemMessageHeadCap = 64 * 1_024
    static let systemMessageTailCap = 4 * 1_024
    static let noticeContentCap = 64 * 1_024
    static let toolFilePayloadCap = 64 * 1_024
    static let toolCommandCap = 32 * 1_024
    static let toolFieldCap = 8 * 1_024
    static let toolSnippetCap = 1 * 1_024
    static let unknownToolStringCap = 512

    struct MemberStepSummary: Sendable {
        let stepIndex: Int?
        let kind: Kind
        let status: Status
        let error: String?
        let toolNames: [String]
        let toolActivityLabel: String?
        let thinkingHeading: String?
    }

    static func decode(_ line: ChatLine, using decoder: JSONDecoder = JSONDecoder()) -> AgyStep? {
        decode(line, maxToolResultBytes: toolResultContentCap, using: decoder)
    }

    static func decode(
        _ line: ChatLine,
        maxToolResultBytes: Int,
        using decoder: JSONDecoder = JSONDecoder()
    ) -> AgyStep? {
        if case .agy(let predecoded) = line.predecoded {
            return predecoded
        }
        return autoreleasepool {
            // A cut line still parses up to its last complete value, which keeps
            // the step's index, type and status ahead of any long field.
            let data = line.isTruncated ? CodexJSONPrefix.repaired(line.data) : line.data
            guard let data, let raw = try? decoder.decode(RawStep.self, from: data),
                let type = raw.type
            else { return nil }
            let kind = Self.kind(type)
            var calls: [Call] = []
            if let rawCalls = raw.toolCalls, !rawCalls.isEmpty {
                calls.reserveCapacity(rawCalls.count)
                for item in rawCalls {
                    guard let name = item.name else { continue }
                    calls.append(Call(name: name, args: compactArgs(item.args, forToolNamed: name)))
                }
            }
            var media: [Media] = []
            if let rawMedia = raw.media, !rawMedia.isEmpty {
                media.reserveCapacity(rawMedia.count)
                for item in rawMedia {
                    media.append(Media(mimeType: item.mimeType, uri: item.uri))
                }
            }
            let content: String? =
                switch kind {
                case .toolResult:
                    raw.content.map { capUTF8($0, bytes: maxToolResultBytes) }
                case .systemMessage:
                    raw.content.map {
                        capUTF8WithTail($0, headBytes: systemMessageHeadCap, tailBytes: systemMessageTailCap)
                    }
                case .checkpoint, .errorMessage:
                    raw.content.map { capUTF8($0, bytes: noticeContentCap) }
                case .ephemeral, .unknown:
                    nil
                case .userInput, .plannerResponse:
                    raw.content
                }
            let thinking = raw.thinking.map { capUTF8($0, bytes: thinkingContentCap) }
            let error = raw.error.map { capUTF8($0, bytes: noticeContentCap) }
            let promptTotal = (raw.inputTokens ?? 0) + (raw.cacheReadTokens ?? 0)
            let contextTokens = kind == .plannerResponse && promptTotal > 0 ? promptTotal : nil
            return AgyStep(
                offset: line.offset, length: line.length, isTruncated: line.isTruncated,
                stepIndex: raw.stepIndex, kind: kind, status: Self.status(raw.status),
                createdAt: raw.createdAt.flatMap(Self.date), model: raw.model,
                contextTokens: contextTokens,
                content: content, thinking: thinking, calls: calls,
                error: error, media: media)
        }
    }

    static func decodeMemberSummary(_ line: ChatLine, using decoder: JSONDecoder = JSONDecoder()) -> MemberStepSummary? {
        autoreleasepool {
            let data = line.isTruncated ? CodexJSONPrefix.repaired(line.data) : line.data
            guard let data, let raw = try? decoder.decode(RawMemberStep.self, from: data),
                let type = raw.type
            else { return nil }
            return MemberStepSummary(
                stepIndex: raw.stepIndex,
                kind: kind(type),
                status: status(raw.status),
                error: raw.error,
                toolNames: raw.toolNames,
                toolActivityLabel: raw.toolActivityLabel,
                thinkingHeading: raw.thinkingHeading)
        }
    }

    static func capUTF8(_ text: String, bytes limit: Int) -> String {
        guard limit >= 0 else { return "" }
        let utf8 = text.utf8
        guard utf8.count > limit else { return text }
        var index = utf8.index(utf8.startIndex, offsetBy: limit)
        while index > text.startIndex, index.samePosition(in: text) == nil {
            utf8.formIndex(before: &index)
        }
        return String(text[..<index])
    }

    private static func capUTF8WithTail(_ text: String, headBytes: Int, tailBytes: Int) -> String {
        guard text.utf8.count > headBytes + tailBytes else { return text }
        let head = capUTF8(text, bytes: headBytes)
        let utf8 = text.utf8
        var tailStart = utf8.index(utf8.endIndex, offsetBy: -tailBytes)
        while tailStart < text.endIndex, tailStart.samePosition(in: text) == nil {
            utf8.formIndex(after: &tailStart)
        }
        return head + "\n" + String(text[tailStart...])
    }

    private static func compactArgs(_ args: JSONValue?, forToolNamed name: String) -> JSONValue? {
        guard case .object(let fields)? = args else { return nil }
        var kept: [String: JSONValue] = [:]

        func keepRaw(_ key: String, maxStringBytes: Int? = nil) {
            guard let value = fields[key] else { return }
            if let limit = maxStringBytes, case .string(let text) = value {
                kept[key] = .string(capUTF8(text, bytes: limit))
            } else {
                kept[key] = value
            }
        }

        keepRaw("toolSummary", maxStringBytes: toolSnippetCap)
        keepRaw("toolAction", maxStringBytes: toolSnippetCap)
        keepRaw("IsDaemon")

        switch name {
        case "run_command":
            keepRaw("CommandLine", maxStringBytes: toolCommandCap)
        case "grep_search", "codebase_search", "code_search":
            keepRaw("Query", maxStringBytes: toolFieldCap)
            keepRaw("SearchPath", maxStringBytes: toolFieldCap)
        case "find_by_name":
            keepRaw("Pattern", maxStringBytes: toolFieldCap)
            keepRaw("SearchDirectory", maxStringBytes: toolFieldCap)
        case "list_dir":
            keepRaw("DirectoryPath", maxStringBytes: toolFieldCap)
        case "search_web":
            keepRaw("query", maxStringBytes: toolFieldCap)
            keepRaw("domain", maxStringBytes: toolSnippetCap)
        case "read_url_content", "read_url":
            keepRaw("Url", maxStringBytes: toolFieldCap)
            keepRaw("url", maxStringBytes: toolFieldCap)
        case "invoke_subagent":
            keepRaw("Role", maxStringBytes: toolSnippetCap)
            keepRaw("TypeName", maxStringBytes: toolSnippetCap)
        case "run_workflow":
            keepRaw("Description", maxStringBytes: toolFieldCap)
            keepRaw("ScriptPath", maxStringBytes: toolFieldCap)
        case "send_message":
            keepRaw("Recipient", maxStringBytes: toolSnippetCap)
        case "manage_subagents":
            keepRaw("Action", maxStringBytes: toolSnippetCap)
            keepRaw("ConversationIds")
        case "manage_task":
            keepRaw("Action", maxStringBytes: toolSnippetCap)
            keepRaw("TaskId", maxStringBytes: toolSnippetCap)
        case "swarm":
            keepRaw("action", maxStringBytes: toolSnippetCap)
            keepRaw("title", maxStringBytes: toolSnippetCap)
            keepRaw("name", maxStringBytes: toolSnippetCap)
            keepRaw("brief", maxStringBytes: toolSnippetCap)
            keepRaw("model", maxStringBytes: toolSnippetCap)
            keepRaw("channel", maxStringBytes: toolSnippetCap)
            keepRaw("op", maxStringBytes: toolSnippetCap)
            keepRaw("topic", maxStringBytes: toolSnippetCap)
        case "post_message":
            keepRaw("channel", maxStringBytes: toolSnippetCap)
            keepRaw("text", maxStringBytes: toolSnippetCap)
        case "read_board", "swarm_wait":
            keepRaw("since")
            keepRaw("channel", maxStringBytes: toolSnippetCap)
        case "schedule":
            keepRaw("DurationSeconds")
            keepRaw("CronExpression", maxStringBytes: toolSnippetCap)
            keepRaw("MaxIterations")
            keepRaw("TimerCondition", maxStringBytes: toolSnippetCap)
            keepRaw("Prompt", maxStringBytes: toolSnippetCap)
        case "ask_question":
            keepRaw("questions")
        case "generate_image":
            keepRaw("Prompt", maxStringBytes: toolFieldCap)
        case "view_file", "read_file":
            keepRaw("AbsolutePath", maxStringBytes: toolFieldCap)
            keepRaw("Path", maxStringBytes: toolFieldCap)
            keepRaw("TargetFile", maxStringBytes: toolFieldCap)
        case "write_file", "write_to_file":
            keepRaw("AbsolutePath", maxStringBytes: toolFieldCap)
            keepRaw("Path", maxStringBytes: toolFieldCap)
            keepRaw("TargetFile", maxStringBytes: toolFieldCap)
            keepRaw("Overwrite")
            keepRaw("Content", maxStringBytes: toolFilePayloadCap)
            keepRaw("CodeContent", maxStringBytes: toolFilePayloadCap)
        case "edit_file", "replace_file_content", "multi_replace_file_content":
            keepRaw("AbsolutePath", maxStringBytes: toolFieldCap)
            keepRaw("Path", maxStringBytes: toolFieldCap)
            keepRaw("TargetFile", maxStringBytes: toolFieldCap)
            keepRaw("StartLine")
            keepRaw("Target", maxStringBytes: toolFilePayloadCap)
            keepRaw("TargetContent", maxStringBytes: toolFilePayloadCap)
            keepRaw("Replacement", maxStringBytes: toolFilePayloadCap)
            keepRaw("ReplacementContent", maxStringBytes: toolFilePayloadCap)
        default:
            keepRaw("AbsolutePath", maxStringBytes: toolFieldCap)
            keepRaw("Path", maxStringBytes: toolFieldCap)
            keepRaw("TargetFile", maxStringBytes: toolFieldCap)
            for (key, value) in fields where kept[key] == nil {
                if case .string(let text) = value, !text.contains("\n"), text.utf8.count <= unknownToolStringCap {
                    kept[key] = value
                }
            }
        }
        return kept.isEmpty ? nil : .object(kept)
    }

    private struct RawCall: Decodable {
        var name: String?
        var args: JSONValue?

        private enum CodingKeys: String, CodingKey { case name, args }

        init(from decoder: any Decoder) throws {
            guard let c = try? decoder.container(keyedBy: CodingKeys.self) else { return }
            name = try? c.decodeIfPresent(String.self, forKey: .name)
            args = try? c.decodeIfPresent(JSONValue.self, forKey: .args)
        }
    }

    private struct RawMedia: Decodable {
        var mimeType: String?
        var uri: String?

        private enum CodingKeys: String, CodingKey {
            case mimeType = "mime_type"
            case uri
        }

        init(from decoder: any Decoder) throws {
            guard let c = try? decoder.container(keyedBy: CodingKeys.self) else { return }
            mimeType = try? c.decodeIfPresent(String.self, forKey: .mimeType)
            uri = try? c.decodeIfPresent(String.self, forKey: .uri)
        }
    }

    private struct RawStep: Decodable {
        var stepIndex: Int?
        var type: String?
        var status: String?
        var createdAt: String?
        var model: String?
        var inputTokens: Int?
        var cacheReadTokens: Int?
        var content: String?
        var thinking: String?
        var toolCalls: [RawCall]?
        var error: String?
        var media: [RawMedia]?

        private enum CodingKeys: String, CodingKey {
            case stepIndex = "step_index"
            case type, status
            case createdAt = "created_at"
            case model, content, thinking
            case inputTokens = "input_tokens"
            case cacheReadTokens = "cache_read_tokens"
            case toolCalls = "tool_calls"
            case error, media
        }

        init(from decoder: any Decoder) throws {
            guard let c = try? decoder.container(keyedBy: CodingKeys.self) else { return }
            guard let decodedType = try? c.decodeIfPresent(String.self, forKey: .type) else { return }
            type = decodedType
            if let intIndex = try? c.decodeIfPresent(Int.self, forKey: .stepIndex) {
                stepIndex = intIndex
            } else if let doubleIndex = try? c.decodeIfPresent(Double.self, forKey: .stepIndex) {
                stepIndex = Int(exactly: doubleIndex)
            }
            status = try? c.decodeIfPresent(String.self, forKey: .status)
            createdAt = try? c.decodeIfPresent(String.self, forKey: .createdAt)

            switch decodedType {
            case "USER_INPUT":
                content = try? c.decodeIfPresent(String.self, forKey: .content)
                media = (try? c.decodeIfPresent(CodexLossyArray<RawMedia>.self, forKey: .media))?.elements
            case "PLANNER_RESPONSE":
                model = try? c.decodeIfPresent(String.self, forKey: .model)
                inputTokens = try? c.decodeIfPresent(Int.self, forKey: .inputTokens)
                cacheReadTokens = try? c.decodeIfPresent(Int.self, forKey: .cacheReadTokens)
                content = try? c.decodeIfPresent(String.self, forKey: .content)
                thinking = try? c.decodeIfPresent(String.self, forKey: .thinking)
                toolCalls = (try? c.decodeIfPresent(CodexLossyArray<RawCall>.self, forKey: .toolCalls))?.elements
            case "GENERIC":
                error = try? c.decodeIfPresent(String.self, forKey: .error)
                content = try? c.decodeIfPresent(String.self, forKey: .content)
                media = (try? c.decodeIfPresent(CodexLossyArray<RawMedia>.self, forKey: .media))?.elements
            case "SYSTEM_MESSAGE", "ERROR_MESSAGE":
                error = try? c.decodeIfPresent(String.self, forKey: .error)
                content = try? c.decodeIfPresent(String.self, forKey: .content)
            case "CHECKPOINT":
                content = try? c.decodeIfPresent(String.self, forKey: .content)
            default:
                // EPHEMERAL_MESSAGE and unknown step types keep metadata only.
                break
            }
        }
    }

    private struct RawMemberArgs: Decodable {
        var toolSummary: String?
        var toolAction: String?
        var path: String?
        var absolutePath: String?
        var targetFile: String?
        var query: String?
        var action: String?
        var name: String?

        private enum CodingKeys: String, CodingKey {
            case toolSummary, toolAction
            case path = "Path"
            case absolutePath = "AbsolutePath"
            case targetFile = "TargetFile"
            case query = "Query"
            case action, name
        }

        init(from decoder: any Decoder) throws {
            guard let c = try? decoder.container(keyedBy: CodingKeys.self) else { return }
            toolSummary = try? c.decodeIfPresent(String.self, forKey: .toolSummary)
            toolAction = try? c.decodeIfPresent(String.self, forKey: .toolAction)
            path = try? c.decodeIfPresent(String.self, forKey: .path)
            absolutePath = try? c.decodeIfPresent(String.self, forKey: .absolutePath)
            targetFile = try? c.decodeIfPresent(String.self, forKey: .targetFile)
            query = try? c.decodeIfPresent(String.self, forKey: .query)
            action = try? c.decodeIfPresent(String.self, forKey: .action)
            name = try? c.decodeIfPresent(String.self, forKey: .name)
        }
    }

    private struct RawMemberCall: Decodable {
        var name: String?
        var args: RawMemberArgs?

        private enum CodingKeys: String, CodingKey { case name, args }

        init(from decoder: any Decoder) throws {
            guard let c = try? decoder.container(keyedBy: CodingKeys.self) else { return }
            name = try? c.decodeIfPresent(String.self, forKey: .name)
            args = try? c.decodeIfPresent(RawMemberArgs.self, forKey: .args)
        }

        var activityLabel: String? {
            guard let name else { return nil }
            switch name {
            case "": return nil
            case "swarm_wait": return String(localized: "Waiting for posts")
            case "read_board": return String(localized: "Reading the board")
            case "post_message": return String(localized: "Posting to the board")
            default: break
            }
            if let summary = cleanArg(args?.toolSummary) ?? cleanArg(args?.toolAction), !summary.isEmpty {
                return AgySwarmMemberTranscript.oneLine(summary)
            }
            if let path = cleanArg(args?.path) ?? cleanArg(args?.absolutePath) ?? cleanArg(args?.targetFile),
                !path.isEmpty
            {
                let base = URL(fileURLWithPath: path).lastPathComponent
                switch name {
                case "read_file", "view_file": return "Read \(base)"
                case "write_file", "write_to_file": return "Write \(base)"
                case "edit_file", "replace_file_content", "multi_replace_file_content": return "Edit \(base)"
                default: break
                }
            }
            if name == "grep_search" || name == "codebase_search" || name == "code_search",
                let query = cleanArg(args?.query), !query.isEmpty
            {
                return AgySwarmMemberTranscript.oneLine("Search \(query)")
            }
            if name == "swarm", let action = cleanArg(args?.action) {
                let target = cleanArg(args?.name) ?? ""
                return AgySwarmMemberTranscript.oneLine("swarm \(action) \(target)")
            }
            return name
        }

        private func cleanArg(_ raw: String?) -> String? {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
                return nil
            }
            if trimmed.count >= 2, trimmed.first == "\"", trimmed.last == "\"",
                let data = trimmed.data(using: .utf8),
                let decoded = try? JSONDecoder().decode(String.self, from: data)
            {
                return decoded
            }
            return trimmed
        }
    }

    private struct RawMemberStep: Decodable {
        var stepIndex: Int?
        var type: String?
        var status: String?
        var error: String?
        var toolNames: [String] = []
        var toolActivityLabel: String?
        var thinkingHeading: String?

        private enum CodingKeys: String, CodingKey {
            case stepIndex = "step_index"
            case type, status, error, thinking
            case toolCalls = "tool_calls"
        }

        init(from decoder: any Decoder) throws {
            guard let c = try? decoder.container(keyedBy: CodingKeys.self) else { return }
            guard let decodedType = try? c.decodeIfPresent(String.self, forKey: .type) else { return }
            type = decodedType
            if let intIndex = try? c.decodeIfPresent(Int.self, forKey: .stepIndex) {
                stepIndex = intIndex
            } else if let doubleIndex = try? c.decodeIfPresent(Double.self, forKey: .stepIndex) {
                stepIndex = Int(exactly: doubleIndex)
            }
            status = try? c.decodeIfPresent(String.self, forKey: .status)
            if decodedType == "ERROR_MESSAGE" || status == "ERROR" {
                error = (try? c.decodeIfPresent(String.self, forKey: .error)).map {
                    AgyStep.capUTF8($0, bytes: 1_024)
                }
            }
            guard decodedType == "PLANNER_RESPONSE" else { return }
            if let calls = (try? c.decodeIfPresent(CodexLossyArray<RawMemberCall>.self, forKey: .toolCalls))?.elements,
                !calls.isEmpty
            {
                let named = calls.compactMap(\.name)
                toolNames = named
                if !named.contains("swarm_wait") {
                    toolActivityLabel = calls.compactMap(\.activityLabel).last
                }
            } else if let thinking = try? c.decodeIfPresent(String.self, forKey: .thinking) {
                thinkingHeading = AgySwarmMemberTranscript.thinkingHeading(in: thinking)
            }
        }
    }

    /// Direct typed construction from a `ProjectedTranscriptRow`, skipping the
    /// synthetic `[String: Any]` -> `JSONSerialization` -> `JSONDecoder`
    /// round-trip while preserving identical capping and field semantics.
    static func fromProjected(
        offset: UInt64,
        length: Int,
        stepIndex: Int,
        resolvedType: String,
        createdAtText: String?,
        contentText: String?,
        errorText: String?,
        calls: [Call],
        media: [Media]
    ) -> AgyStep {
        let kind = Self.kind(resolvedType)
        let compactedCalls: [Call] = calls.map { call in
            Call(name: call.name, args: compactArgs(call.args, forToolNamed: call.name))
        }
        let content: String? =
            switch kind {
            case .toolResult:
                contentText.map { capUTF8($0, bytes: toolResultContentCap) }
            case .systemMessage:
                contentText.map {
                    capUTF8WithTail($0, headBytes: systemMessageHeadCap, tailBytes: systemMessageTailCap)
                }
            case .checkpoint, .errorMessage:
                contentText.map { capUTF8($0, bytes: noticeContentCap) }
            case .ephemeral, .unknown:
                nil
            case .userInput, .plannerResponse:
                contentText
            }
        let error = errorText.map { capUTF8($0, bytes: noticeContentCap) }
        let projectedStatus: Status
        if kind == .toolResult, let content, AgyTranscriptReducer.backgroundTaskID(in: content) != nil {
            projectedStatus = .running
        } else if kind == .errorMessage || error != nil {
            projectedStatus = .error
        } else {
            projectedStatus = .done
        }
        return AgyStep(
            offset: offset, length: length, isTruncated: false,
            stepIndex: stepIndex, kind: kind, status: projectedStatus,
            createdAt: createdAtText.flatMap(Self.date), model: nil,
            contextTokens: nil, content: content, thinking: nil,
            calls: compactedCalls, error: error, media: media)
    }

    private static func kind(_ type: String) -> Kind {
        switch type {
        case "USER_INPUT": .userInput
        case "PLANNER_RESPONSE": .plannerResponse
        case "GENERIC": .toolResult
        case "SYSTEM_MESSAGE": .systemMessage
        case "CHECKPOINT": .checkpoint
        case "ERROR_MESSAGE": .errorMessage
        case "EPHEMERAL_MESSAGE": .ephemeral
        default: .unknown(type)
        }
    }

    private static func status(_ text: String?) -> Status {
        switch text {
        case "DONE": .done
        case "RUNNING": .running
        case "ERROR": .error
        default: .other(text ?? "")
        }
    }

    /// `2026-11-07T15:52:19Z` (with optional fractional seconds), UTC.
    /// Fast ASCII parser handles whole-second ISO-8601 UTC timestamps without
    /// allocating Foundation's format strategy and matches Foundation
    /// bit-for-bit; falls back for fractional seconds or timezone offsets.
    static func date(_ text: String) -> Date? {
        if let fast = parseFastWholeSecondUTCISO8601(text) {
            return fast
        }
        return try? Date(text, strategy: .iso8601)
    }

    static func parseFastWholeSecondUTCISO8601(_ text: String) -> Date? {
        let bytes = Array(text.utf8)
        // Exact whole-second UTC form: "YYYY-MM-DDTHH:MM:SSZ" (20 bytes).
        guard bytes.count == 20,
            bytes[4] == 0x2D, bytes[7] == 0x2D,
            (bytes[10] == 0x54 || bytes[10] == 0x74),
            bytes[13] == 0x3A, bytes[16] == 0x3A,
            (bytes[19] == 0x5A || bytes[19] == 0x7A)
        else { return nil }

        func digits(_ start: Int, _ len: Int) -> Int? {
            var value = 0
            for i in start..<(start + len) {
                let d = Int(bytes[i]) - 48
                guard d >= 0 && d <= 9 else { return nil }
                value = value * 10 + d
            }
            return value
        }

        guard let year = digits(0, 4),
            let month = digits(5, 2), (1...12).contains(month),
            let day = digits(8, 2), day >= 1,
            let hour = digits(11, 2), (0...23).contains(hour),
            let minute = digits(14, 2), (0...59).contains(minute),
            let second = digits(17, 2), (0...59).contains(second)
        else { return nil }

        let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
        let maxDay: Int
        switch month {
        case 2: maxDay = isLeap ? 29 : 28
        case 4, 6, 9, 11: maxDay = 30
        default: maxDay = 31
        }
        guard day <= maxDay else { return nil }

        // Howard Hinnant's civil-from-days inverse: days since 2001-01-01
        // (11,323 days after 1970-01-01) so integer seconds match Foundation's
        // Date(timeIntervalSinceReferenceDate:) bit-for-bit.
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let daysSince2001 = era * 146_097 + doe - 719_468 - 11_323
        let secondsSinceRef = Int64(daysSince2001) * 86_400 + Int64(hour * 3_600 + minute * 60 + second)
        return Date(timeIntervalSinceReferenceDate: Double(secondsSinceRef))
    }

    // MARK: Content

    /// The prompt in a `USER_INPUT`: the text between `<USER_REQUEST>` and
    /// its closing tag, which agy writes on lines of their own.
    /// `isComplete` is false when the closing tag is missing, as on a cut
    /// line.
    var request: (text: String, isComplete: Bool)? {
        guard let content else { return nil }
        return Self.userRequest(in: content, truncated: isTruncated)
    }

    /// Shared by the transcript and prompt previews from an older Host Helper.
    static func userRequest(in content: String, truncated: Bool) -> (text: String, isComplete: Bool)? {
        let content = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard content.hasPrefix("<USER_REQUEST>") else {
            return content.isEmpty ? nil : (content, !truncated)
        }
        let body = content.dropFirst("<USER_REQUEST>".count)
        guard let close = body.range(of: "</USER_REQUEST>") else {
            return (body.trimmingCharacters(in: .whitespacesAndNewlines), false)
        }
        return (body[..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines), true)
    }

    /// The model and effort a `USER_INPUT`'s `<USER_SETTINGS_CHANGE>` block
    /// recorded after `</USER_REQUEST>`. Read only outside `<USER_REQUEST>` so
    /// pasted prompt text cannot impersonate a setting change.
    var modelSelection: (model: String, effort: String?)? {
        guard kind == .userInput, let content,
            let afterRequest = content.range(of: "</USER_REQUEST>")?.upperBound
        else { return nil }
        let prefix = "The user changed setting `Model Selection` from "
        var search = content[afterRequest...]
        var latest: (model: String, effort: String?)?
        while let open = search.range(of: "<USER_SETTINGS_CHANGE>"),
            let close = search[open.upperBound...].range(of: "</USER_SETTINGS_CHANGE>")
        {
            for rawLine in search[open.upperBound..<close.lowerBound].split(separator: "\n") {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard line.hasPrefix(prefix) else { continue }
                var rest = String(line.dropFirst(prefix.count))
                if let comment = rest.range(of: ". No need to comment") {
                    rest = String(rest[..<comment.lowerBound])
                } else if rest.hasSuffix(".") {
                    rest.removeLast()
                }
                guard let sep = rest.range(of: " to ") else { continue }
                let rawLabel = rest[sep.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !rawLabel.isEmpty, rawLabel != "None" else { continue }
                latest = AgyModelCatalog.resolveDisplayLabel(rawLabel, in: AgyModelCatalog.defaultChoices)
            }
            search = search[close.upperBound...]
        }
        return latest
    }

    /// The model and effort a `PLANNER_RESPONSE` step recorded in its `"model"`
    /// slug (such as `"gemini-4-carbon-high"`). Keeps long conversations whose
    /// initial `<USER_SETTINGS_CHANGE>` sits above the 256 KiB tail window
    /// reporting their active model.
    var plannerModel: (model: String, effort: String?)? {
        guard kind == .plannerResponse, let model else { return nil }
        return AgyModelCatalog.resolveModelSlug(model)
    }

    /// A tool result's text without the `Created At` and `Completed At`
    /// lines agy starts it with (swarm tools in 1.5.9 repeat the pair twice).
    var resultBody: String {
        var lines = (content ?? "")[...]
        while lines.hasPrefix("Created At: ") || lines.hasPrefix("Completed At: ") {
            if let newline = lines.firstIndex(of: "\n") {
                lines = lines[lines.index(after: newline)...]
            } else {
                lines = ""
            }
        }
        return String(lines)
    }

    /// A `<SYSTEM_MESSAGE>`: after the preamble agy puts before the tag,
    /// which names the tag too, with the `timestamp` and `sender` of a
    /// `[Message] … content=` header split out when present.
    var systemMessage: SystemMessage? {
        guard let content else { return nil }
        var body = content[...]
        if let open = body.range(of: "<SYSTEM_MESSAGE>\n") {
            body = body[open.upperBound...]
            if let close = body.range(of: "</SYSTEM_MESSAGE>", options: .backwards) {
                body = body[..<close.lowerBound]
            }
        }
        body = body.drop { $0.isNewline }
        guard body.hasPrefix("[Message]"),
            let headerEnd = body.range(of: " content="),
            !body[..<headerEnd.lowerBound].contains("\n")
        else {
            return SystemMessage(timestamp: nil, sender: nil, text: String(body))
        }
        let header = body[..<headerEnd.lowerBound]
        let timestamp = Self.headerValue("timestamp=", in: header).flatMap(Self.date)
        let sender = Self.headerValue("sender=", in: header)
        return SystemMessage(timestamp: timestamp, sender: sender, text: String(body[headerEnd.upperBound...]))
    }

    /// The text of a `<SYSTEM_MESSAGE>` after any `[Message] … content=`
    /// header.
    var systemMessageText: String? { systemMessage?.text }

    private static func headerValue(_ key: String, in header: Substring) -> String? {
        guard let start = header.range(of: key) else { return nil }
        let token = header[start.upperBound...].prefix { !$0.isWhitespace }
        return token.isEmpty ? nil : String(token)
    }
}
