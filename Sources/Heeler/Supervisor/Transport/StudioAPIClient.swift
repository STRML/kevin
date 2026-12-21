import Foundation
import Synchronization

/// Where and how `StudioAPIClient` reaches the OpenAI-compatible service.
struct StudioAPIEndpoint: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    enum Authentication: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case tunnelToken(String)
        case bearerToken(String)

        var description: String {
            switch self {
            case .tunnelToken: "tunnelToken(<redacted>)"
            case .bearerToken: "bearerToken(<redacted>)"
            }
        }

        var debugDescription: String { description }
    }

    let baseURL: URL
    let authentication: Authentication

    init(tunnelBaseURL: URL, tunnelToken: String) {
        baseURL = tunnelBaseURL
        authentication = .tunnelToken(tunnelToken)
    }

    init(directBaseURL: URL, apiKey: String) {
        baseURL = directBaseURL
        authentication = .bearerToken(apiKey)
    }

    var description: String {
        "StudioAPIEndpoint(\(baseURL.absoluteString), \(authentication))"
    }

    var debugDescription: String { description }
}

/// Errors surfaced by the Coordinator transport. Descriptions never include
/// credentials, auth headers, tunnel tokens, or raw response bodies.
enum StudioAPIError: Error, Equatable, Sendable, LocalizedError, CustomStringConvertible,
    CustomDebugStringConvertible
{
    case invalidBaseURL
    case invalidCredential
    case emptyModel
    case encodingFailed
    case invalidResponse
    case unauthorized
    case redirectRefused
    case httpStatus(Int)
    case malformedStream
    case streamFailed
    case streamInterrupted
    case emptyTranscript
    case emptyAudioResponse
    case timedOut
    case watchdogExpired
    case cancelled
    case networkFailure

    var errorDescription: String? {
        switch self {
        case .invalidBaseURL:
            String(localized: "The Coordinator endpoint URL is not valid.")
        case .invalidCredential:
            String(localized: "The Coordinator credential is not valid.")
        case .emptyModel:
            String(localized: "Choose a Coordinator model.")
        case .encodingFailed:
            String(localized: "The Coordinator request could not be encoded.")
        case .invalidResponse:
            String(localized: "The Coordinator service returned a response that could not be read.")
        case .unauthorized:
            String(localized: "The Coordinator service rejected the credential.")
        case .redirectRefused:
            String(localized: "The Coordinator service redirected the request. Coordinator does not follow redirects.")
        case .httpStatus(let status):
            String(localized: "The Coordinator service returned HTTP \(status).")
        case .malformedStream:
            String(localized: "The Coordinator service sent a stream that could not be read.")
        case .streamFailed:
            String(localized: "The Coordinator service reported an error while streaming.")
        case .streamInterrupted:
            String(localized: "The Coordinator stream ended before its response was complete.")
        case .emptyTranscript:
            String(localized: "No speech was recognized.")
        case .emptyAudioResponse:
            String(localized: "The Coordinator speech service returned no audio.")
        case .timedOut:
            String(localized: "The Coordinator service took too long to answer.")
        case .watchdogExpired:
            String(localized: "The Coordinator turn timed out.")
        case .cancelled:
            String(localized: "The Coordinator request was cancelled.")
        case .networkFailure:
            String(localized: "Couldn't reach the Coordinator service.")
        }
    }

    var description: String {
        errorDescription ?? "Coordinator service error"
    }

    var debugDescription: String {
        description
    }
}

struct HTTPTransportResponse: Sendable {
    let data: Data
    let response: HTTPURLResponse
}

struct HTTPStreamingResponse: Sendable {
    let response: HTTPURLResponse
    let chunks: AsyncThrowingStream<Data, Error>
    let cancel: @Sendable () -> Void
}

/// The network boundary, so requests and streaming are tested without a
/// server. `perform` carries complete request/response bodies; `stream`
/// carries an SSE response as incremental chunks.
protocol HTTPTransport: Sendable {
    func perform(_ request: URLRequest) async throws -> HTTPTransportResponse
    func stream(_ request: URLRequest) async throws -> HTTPStreamingResponse
}

/// Ephemeral, credential-free URLSession transport that refuses redirects.
final class URLSessionHTTPTransport: HTTPTransport, @unchecked Sendable {
    private let session: URLSession
    let bypassesSystemProxies: Bool

    init(protocolClasses: [AnyClass]? = nil, bypassSystemProxies: Bool = false) {
        self.bypassesSystemProxies = bypassSystemProxies
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 120
        configuration.timeoutIntervalForResource = 600
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.waitsForConnectivity = false
        configuration.connectionProxyDictionary = bypassSystemProxies ? [:] : nil
        if let protocolClasses { configuration.protocolClasses = protocolClasses }
        session = URLSession(
            configuration: configuration,
            delegate: VoiceTranscriptionRedirectRefusal(),
            delegateQueue: nil)
    }

    deinit {
        session.finishTasksAndInvalidate()
    }

    func perform(_ request: URLRequest) async throws -> HTTPTransportResponse {
        let data: Data
        let response: URLResponse
        if let body = request.httpBody {
            var uploadRequest = request
            uploadRequest.httpBody = nil
            (data, response) = try await session.upload(for: uploadRequest, from: body)
        } else {
            (data, response) = try await session.data(for: request)
        }
        guard let http = response as? HTTPURLResponse else {
            throw StudioAPIError.invalidResponse
        }
        return HTTPTransportResponse(data: data, response: http)
    }

    func stream(_ request: URLRequest) async throws -> HTTPStreamingResponse {
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw StudioAPIError.invalidResponse
        }
        let dataTask = bytes.task
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: Data.self)
        let producer = Task {
            do {
                var buffer = Data()
                buffer.reserveCapacity(512)
                for try await byte in bytes {
                    buffer.append(byte)
                    if byte == 0x0A || buffer.count >= 4096 {
                        continuation.yield(buffer)
                        buffer.removeAll(keepingCapacity: true)
                    }
                }
                if !buffer.isEmpty {
                    continuation.yield(buffer)
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        let cancel: @Sendable () -> Void = {
            dataTask.cancel()
            producer.cancel()
        }
        continuation.onTermination = { @Sendable _ in
            dataTask.cancel()
            producer.cancel()
        }
        return HTTPStreamingResponse(response: http, chunks: stream, cancel: cancel)
    }
}

actor StudioAPIClient: StudioTransport {
    static let defaultWatchdog = Duration.seconds(45)

    private let endpoint: StudioAPIEndpoint
    private let http: any HTTPTransport
    private let relay: AuthenticatedLoopbackRelay?
    private let watchdog: Duration
    private var inFlight: [UUID: @Sendable () -> Void] = [:]

    init(
        endpoint: StudioAPIEndpoint,
        http: (any HTTPTransport)? = nil,
        relay: AuthenticatedLoopbackRelay? = nil,
        watchdog: Duration = StudioAPIClient.defaultWatchdog
    ) {
        self.endpoint = endpoint
        self.relay = relay
        self.watchdog = watchdog
        if let http {
            self.http = http
        } else {
            let bypass: Bool
            switch endpoint.authentication {
            case .tunnelToken:
                bypass = true
            case .bearerToken:
                bypass = false
            }
            self.http = URLSessionHTTPTransport(bypassSystemProxies: bypass)
        }
    }

    // MARK: - StudioTransport

    func listModels() async throws -> [StudioModelInfo] {
        let request = try await makeRequest(method: "GET", path: "models", accept: "application/json")
        let result = try await perform(request)
        try validateStatus(result.response)
        return try Self.decodeModels(result.data)
    }

    func streamChat(
        messages: [StudioChatMessage],
        tools: [StudioToolDefinition],
        model: String,
        disableReasoning: Bool,
        onEvent: @escaping @Sendable (StudioChatStreamEvent) async -> Void
    ) async throws {
        try await streamChat(
            messages: messages,
            tools: tools,
            model: model,
            disableReasoning: disableReasoning,
            cancelRelayOnCancel: true,
            onEvent: onEvent)
    }

    func streamChat(
        messages: [StudioChatMessage],
        tools: [StudioToolDefinition],
        model: String,
        disableReasoning: Bool,
        cancelRelayOnCancel: Bool,
        onEvent: @escaping @Sendable (StudioChatStreamEvent) async -> Void
    ) async throws {
        let timedOut = Mutex(false)
        let operation = Task {
            try await self.consumeChatStream(
                messages: messages,
                tools: tools,
                model: model,
                disableReasoning: disableReasoning,
                onEvent: onEvent)
        }
        let id = register { operation.cancel() }
        let relay = self.relay
        let watchdogTask = Task {
            try? await Task.sleep(for: watchdog)
            if Task.isCancelled { return }
            timedOut.withLock { $0 = true }
            operation.cancel()
            if cancelRelayOnCancel {
                await relay?.cancelActiveStreams()
            }
        }
        defer {
            watchdogTask.cancel()
            unregister(id)
        }
        do {
            try await withTaskCancellationHandler {
                try await operation.value
            } onCancel: {
                operation.cancel()
                if cancelRelayOnCancel, let relay {
                    Task.detached { await relay.cancelActiveStreams() }
                }
            }
            watchdogTask.cancel()
        } catch {
            if timedOut.withLock({ $0 }) { throw StudioAPIError.watchdogExpired }
            if Task.isCancelled {
                if cancelRelayOnCancel {
                    await relay?.cancelActiveStreams()
                }
                throw CancellationError()
            }
            if cancelRelayOnCancel,
                error is CancellationError || (error as? StudioAPIError) == .cancelled
            {
                await relay?.cancelActiveStreams()
            }
            throw Self.mapError(error)
        }
    }

    func transcribeAudio(wavData: Data, model: String, prompt: String?) async throws -> String {
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else { throw StudioAPIError.emptyModel }
        let boundary = "heeler-\(UUID().uuidString)"
        let body = Self.multipartBody(
            boundary: boundary, model: trimmedModel, prompt: prompt, audio: wavData)
        let request = try await makeRequest(
            method: "POST", path: "audio/transcriptions", accept: "application/json",
            contentType: "multipart/form-data; boundary=\(boundary)", body: body)
        let result = try await perform(request)
        try validateStatus(result.response)
        let text: String
        if let decoded = try? JSONDecoder().decode(TranscriptResponse.self, from: result.data) {
            text = decoded.text
        } else if let contentType = result.response.value(forHTTPHeaderField: "Content-Type")?
            .lowercased(), contentType.hasPrefix("text/plain"),
            let plain = String(data: result.data, encoding: .utf8)
        {
            text = plain
        } else {
            throw StudioAPIError.invalidResponse
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw StudioAPIError.emptyTranscript }
        return trimmed
    }

    func synthesizeSpeech(
        text: String, model: String, voice: String, speed: Double
    ) async throws -> Data {
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else { throw StudioAPIError.emptyModel }
        guard speed.isFinite, speed > 0 else { throw StudioAPIError.encodingFailed }
        let payload: [String: Any] = [
            "model": trimmedModel,
            "input": text,
            "voice": voice,
            "speed": speed,
            "response_format": "wav",
        ]
        let body: Data
        do {
            body = try JSONSerialization.data(withJSONObject: payload, options: [])
        } catch {
            throw StudioAPIError.encodingFailed
        }
        let request = try await makeRequest(
            method: "POST", path: "audio/speech", accept: "audio/wav",
            contentType: "application/json", body: body)
        let result = try await perform(request)
        try validateStatus(result.response)
        guard !result.data.isEmpty else { throw StudioAPIError.emptyAudioResponse }
        return result.data
    }

    func cancelInFlightRequests() async {
        let cancels = Array(inFlight.values)
        inFlight.removeAll()
        for cancel in cancels {
            cancel()
        }
        await relay?.cancelActiveStreams()
    }

    // MARK: - Request building

    private func apiRootURL() throws -> URL {
        guard let components = URLComponents(
            url: endpoint.baseURL, resolvingAgainstBaseURL: false),
            components.user == nil, components.password == nil,
            components.query == nil, components.fragment == nil,
            let host = components.host?.lowercased(), !host.isEmpty,
            let scheme = components.scheme?.lowercased()
        else { throw StudioAPIError.invalidBaseURL }
        switch endpoint.authentication {
        case .tunnelToken:
            guard scheme == "http", host == "localhost" || host == "127.0.0.1",
                let port = components.port, (1024...65535).contains(port)
            else { throw StudioAPIError.invalidBaseURL }
        case .bearerToken:
            guard scheme == "https" else { throw StudioAPIError.invalidBaseURL }
        }
        let trimmed = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmed.isEmpty {
            return endpoint.baseURL.appending(path: "v1")
        }
        return endpoint.baseURL
    }

    private func endpointURL(_ path: String) throws -> URL {
        try apiRootURL().appending(path: path)
    }

    private func authenticationHeader() async throws -> (name: String, value: String) {
        let headerName: String
        let credential: String
        let headerValue: String
        switch endpoint.authentication {
        case .tunnelToken(let token):
            headerName = "X-Heeler-Tunnel-Token"
            credential = token
            headerValue = token
        case .bearerToken(let apiKey):
            headerName = "Authorization"
            credential = apiKey
            headerValue = "Bearer \(apiKey)"
        }
        guard !credential.isEmpty else { throw StudioAPIError.invalidCredential }
        let isValid = await MainActor.run { VoiceInputSettings.isWellFormedKey(credential) }
        guard isValid else { throw StudioAPIError.invalidCredential }
        return (headerName, headerValue)
    }

    private func makeRequest(
        method: String,
        path: String,
        accept: String,
        contentType: String? = nil,
        body: Data? = nil
    ) async throws -> URLRequest {
        let url = try endpointURL(path)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 300
        request.setValue(accept, forHTTPHeaderField: "Accept")
        if let contentType {
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        let auth = try await authenticationHeader()
        request.setValue(auth.value, forHTTPHeaderField: auth.name)
        if let body {
            request.httpBody = body
        }
        return request
    }

    private func validateStatus(_ response: HTTPURLResponse) throws {
        switch response.statusCode {
        case 200..<300:
            return
        case 300..<400:
            throw StudioAPIError.redirectRefused
        case 401, 403:
            throw StudioAPIError.unauthorized
        default:
            throw StudioAPIError.httpStatus(response.statusCode)
        }
    }

    // MARK: - Cancellation registry

    private func register(_ cancel: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        inFlight[id] = cancel
        return id
    }

    private func unregister(_ id: UUID) {
        inFlight.removeValue(forKey: id)
    }

    private func perform(_ request: URLRequest) async throws -> HTTPTransportResponse {
        let task = Task { try await http.perform(request) }
        let id = register { task.cancel() }
        defer { unregister(id) }
        do {
            return try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        } catch {
            if Task.isCancelled {
                await relay?.cancelActiveStreams()
                throw CancellationError()
            }
            if error is CancellationError || (error as? StudioAPIError) == .cancelled {
                await relay?.cancelActiveStreams()
            }
            throw Self.mapError(error)
        }
    }

    nonisolated static func mapError(_ error: any Error) -> any Error {
        if let studio = error as? StudioAPIError { return studio }
        if error is CancellationError { return StudioAPIError.cancelled }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled:
                return StudioAPIError.cancelled
            case .timedOut:
                return StudioAPIError.timedOut
            default:
                return StudioAPIError.networkFailure
            }
        }
        return StudioAPIError.networkFailure
    }

    // MARK: - Chat streaming

    private func consumeChatStream(
        messages: [StudioChatMessage],
        tools: [StudioToolDefinition],
        model: String,
        disableReasoning: Bool,
        onEvent: @escaping @Sendable (StudioChatStreamEvent) async -> Void
    ) async throws {
        let body = try Self.encodeChatBody(
            messages: messages, tools: tools, model: model, disableReasoning: disableReasoning)
        let request = try await makeRequest(
            method: "POST", path: "chat/completions", accept: "text/event-stream",
            contentType: "application/json", body: body)
        let handle: HTTPStreamingResponse
        do {
            handle = try await http.stream(request)
        } catch {
            throw Self.mapError(error)
        }
        if Task.isCancelled {
            handle.cancel()
            throw StudioAPIError.cancelled
        }
        do {
            try validateStatus(handle.response)
        } catch {
            handle.cancel()
            throw error
        }
        defer { handle.cancel() }
        var processor = SSEProcessor()
        try await withTaskCancellationHandler {
            do {
                for try await chunk in handle.chunks {
                    if Task.isCancelled { throw StudioAPIError.cancelled }
                    if chunk.isEmpty { continue }
                    let events = try processor.process(chunk)
                    for event in events {
                        await onEvent(event)
                    }
                    if processor.isFinished { break }
                }
                if Task.isCancelled { throw StudioAPIError.cancelled }
                if !processor.isFinished {
                    let events = try processor.finish()
                    for event in events {
                        await onEvent(event)
                    }
                }
            } catch {
                if Task.isCancelled { throw StudioAPIError.cancelled }
                throw Self.mapError(error)
            }
        } onCancel: {
            handle.cancel()
        }
    }

    static func encodeChatBody(
        messages: [StudioChatMessage],
        tools: [StudioToolDefinition],
        model: String,
        disableReasoning: Bool
    ) throws -> Data {
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else { throw StudioAPIError.emptyModel }
        var payload: [String: Any] = [
            "model": trimmedModel,
            "stream": true,
            "messages": messages.map(messageDictionary),
        ]
        if !tools.isEmpty {
            payload["tools"] = try tools.map(toolDictionary)
        }
        if disableReasoning {
            payload["reasoning_effort"] = "none"
        }
        do {
            return try JSONSerialization.data(withJSONObject: payload, options: [])
        } catch {
            throw StudioAPIError.encodingFailed
        }
    }

    private static func messageDictionary(_ message: StudioChatMessage) -> [String: Any] {
        var dictionary: [String: Any] = ["role": message.role.rawValue]
        if let images = message.imageDataURLs, !images.isEmpty {
            var parts: [[String: Any]] = []
            if let content = message.content, !content.isEmpty {
                parts.append(["type": "text", "text": content])
            }
            for url in images {
                parts.append([
                    "type": "image_url",
                    "image_url": ["url": url],
                ])
            }
            dictionary["content"] = parts
        } else if let content = message.content {
            dictionary["content"] = content
        } else {
            dictionary["content"] = NSNull()
        }
        if let toolCalls = message.toolCalls, !toolCalls.isEmpty {
            dictionary["tool_calls"] = toolCalls.map { call in
                [
                    "id": call.id,
                    "type": "function",
                    "function": [
                        "name": call.name,
                        "arguments": call.argumentsJSON,
                    ] as [String: Any],
                ] as [String: Any]
            }
        }
        if let toolCallID = message.toolCallID {
            dictionary["tool_call_id"] = toolCallID
        }
        if let name = message.name {
            dictionary["name"] = name
        }
        return dictionary
    }

    private static func toolDictionary(_ tool: StudioToolDefinition) throws -> [String: Any] {
        let parameters: Any
        if tool.parametersSchemaJSON.isEmpty {
            parameters = [String: Any]()
        } else {
            do {
                parameters = try JSONSerialization.jsonObject(
                    with: tool.parametersSchemaJSON, options: [])
            } catch {
                throw StudioAPIError.encodingFailed
            }
        }
        guard parameters is [String: Any] else { throw StudioAPIError.encodingFailed }
        return [
            "type": "function",
            "function": [
                "name": tool.name,
                "description": tool.description,
                "parameters": parameters,
            ] as [String: Any],
        ]
    }

    // MARK: - Model listing

    private struct ModelsEnvelope: Decodable {
        let data: [ModelEntry]?
        let models: [ModelEntry]?
    }

    private struct ModelEntry: Decodable {
        let id: String
        let capabilities: [String]?
        let state: String?
        let contextLength: Int?

        enum CodingKeys: String, CodingKey {
            case id
            case name
            case capabilities
            case state
            case contextLength = "context_length"
            case camelContextLength = "contextLength"
            case contextWindow = "context_window"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            if let id = try container.decodeIfPresent(String.self, forKey: .id), !id.isEmpty {
                self.id = id
            } else {
                self.id = try container.decode(String.self, forKey: .name)
            }
            capabilities = try container.decodeIfPresent([String].self, forKey: .capabilities)
            state = try container.decodeIfPresent(String.self, forKey: .state)
            if let value = try container.decodeIfPresent(Int.self, forKey: .contextLength) {
                contextLength = value
            } else if let value = try container.decodeIfPresent(Int.self, forKey: .camelContextLength) {
                contextLength = value
            } else {
                contextLength = try container.decodeIfPresent(Int.self, forKey: .contextWindow)
            }
        }
    }

    static func decodeModels(_ data: Data) throws -> [StudioModelInfo] {
        let decoder = JSONDecoder()
        let entries: [ModelEntry]
        if let envelope = try? decoder.decode(ModelsEnvelope.self, from: data) {
            if let data = envelope.data {
                entries = data
            } else if let models = envelope.models {
                entries = models
            } else {
                throw StudioAPIError.invalidResponse
            }
        } else if let array = try? decoder.decode([ModelEntry].self, from: data) {
            entries = array
        } else {
            throw StudioAPIError.invalidResponse
        }
        return entries.map {
            StudioModelInfo(
                id: $0.id,
                capabilities: $0.capabilities ?? [],
                state: $0.state,
                contextLength: $0.contextLength)
        }
    }

    // MARK: - Transcription and speech bodies

    private struct TranscriptResponse: Decodable {
        let text: String
    }

    static func multipartBody(
        boundary: String,
        model: String,
        prompt: String?,
        audio: Data
    ) -> Data {
        var body = Data()
        body.reserveCapacity(audio.count + 512)
        func append(_ text: String) {
            body.append(Data(text.utf8))
        }
        append("--\(boundary)\r\n")
        append("Content-Disposition: form-data; name=\"model\"\r\n\r\n")
        append("\(model)\r\n")
        if let prompt, !prompt.isEmpty {
            append("--\(boundary)\r\n")
            append("Content-Disposition: form-data; name=\"prompt\"\r\n\r\n")
            append("\(prompt)\r\n")
        }
        append("--\(boundary)\r\n")
        append("Content-Disposition: form-data; name=\"file\"; filename=\"voice.wav\"\r\n")
        append("Content-Type: audio/wav\r\n\r\n")
        body.append(audio)
        append("\r\n--\(boundary)--\r\n")
        return body
    }
}

// MARK: - SSE parsing

private struct ChatStreamChunk: Decodable {
    struct Choice: Decodable {
        let delta: Delta?
        let finishReason: String?

        enum CodingKeys: String, CodingKey {
            case delta
            case finishReason = "finish_reason"
        }
    }

    struct Delta: Decodable {
        let content: String?
        let toolCalls: [ToolCallDelta]?

        enum CodingKeys: String, CodingKey {
            case content
            case toolCalls = "tool_calls"
        }
    }

    struct ToolCallDelta: Decodable {
        let index: Int?
        let id: String?
        let function: FunctionDelta?
    }

    struct FunctionDelta: Decodable {
        let name: String?
        let arguments: String?
    }

    struct ErrorMarker: Decodable {
        let isPresent: Bool

        init(from decoder: Decoder) throws {
            guard let single = try? decoder.singleValueContainer() else {
                isPresent = true
                return
            }
            if (try? single.decodeNil()) == true {
                isPresent = false
                return
            }
            if let bool = try? single.decode(Bool.self) {
                isPresent = bool
                return
            }
            if let string = try? single.decode(String.self) {
                isPresent = !string.isEmpty
                return
            }
            if let number = try? single.decode(Double.self) {
                isPresent = number != 0
                return
            }
            isPresent = true
        }
    }

    let choices: [Choice]?
    let error: ErrorMarker?
}

private struct SSEProcessor {
    private struct ToolAccumulator {
        var id = ""
        var name = ""
        var arguments = ""
    }

    private var lineBuffer: [UInt8] = []
    private var dataLines: [String] = []
    private var accumulators: [Int: ToolAccumulator] = [:]
    private(set) var isFinished = false

    mutating func process(_ chunk: Data) throws -> [StudioChatStreamEvent] {
        var events: [StudioChatStreamEvent] = []
        lineBuffer.append(contentsOf: chunk)
        while let newline = lineBuffer.firstIndex(of: 0x0A) {
            var line = Array(lineBuffer[..<newline])
            lineBuffer.removeSubrange(0...newline)
            if line.last == 0x0D { line.removeLast() }
            try processLine(line, into: &events)
            if isFinished { return events }
        }
        return events
    }

    mutating func finish() throws -> [StudioChatStreamEvent] {
        var events: [StudioChatStreamEvent] = []
        if isFinished { return events }
        if !lineBuffer.isEmpty {
            var line = lineBuffer
            lineBuffer.removeAll()
            if line.last == 0x0D { line.removeLast() }
            try processLine(line, into: &events)
            if isFinished { return events }
        }
        if !dataLines.isEmpty {
            try dispatchEvent(into: &events)
            if isFinished { return events }
        }
        throw StudioAPIError.streamInterrupted
    }

    private mutating func processLine(
        _ line: [UInt8], into events: inout [StudioChatStreamEvent]
    ) throws {
        if line.isEmpty {
            try dispatchEvent(into: &events)
            return
        }
        if line.first == 0x3A { return }
        let fieldBytes: ArraySlice<UInt8>
        let valueBytes: ArraySlice<UInt8>
        if let colon = line.firstIndex(of: 0x3A) {
            fieldBytes = line[..<colon]
            var start = line.index(after: colon)
            if start < line.endIndex, line[start] == 0x20 {
                start = line.index(after: start)
            }
            valueBytes = line[start...]
        } else {
            fieldBytes = line[...]
            valueBytes = line[line.endIndex...]
        }
        guard let field = String(bytes: fieldBytes, encoding: .utf8),
            let value = String(bytes: valueBytes, encoding: .utf8)
        else { throw StudioAPIError.malformedStream }
        if field == "data" {
            dataLines.append(value)
        }
    }

    private mutating func dispatchEvent(into events: inout [StudioChatStreamEvent]) throws {
        guard !dataLines.isEmpty else { return }
        let payload = dataLines.joined(separator: "\n")
        dataLines.removeAll()
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return }
        if trimmed == "[DONE]" {
            appendToolCalls(into: &events)
            events.append(.finished(finishReason: nil))
            isFinished = true
            return
        }
        guard let data = payload.data(using: .utf8) else { throw StudioAPIError.malformedStream }
        let chunk: ChatStreamChunk
        do {
            chunk = try JSONDecoder().decode(ChatStreamChunk.self, from: data)
        } catch {
            throw StudioAPIError.malformedStream
        }
        if chunk.error?.isPresent == true { throw StudioAPIError.streamFailed }
        guard let choice = chunk.choices?.first else { return }
        if let content = choice.delta?.content, !content.isEmpty {
            events.append(.textDelta(content))
        }
        if let deltas = choice.delta?.toolCalls {
            for (position, delta) in deltas.enumerated() {
                let index = delta.index ?? position
                var accumulator = accumulators[index] ?? ToolAccumulator()
                if let id = delta.id, !id.isEmpty { accumulator.id = id }
                if let name = delta.function?.name, !name.isEmpty, accumulator.name.isEmpty {
                    accumulator.name = name
                }
                if let arguments = delta.function?.arguments {
                    accumulator.arguments += arguments
                }
                accumulators[index] = accumulator
            }
        }
        if let reason = choice.finishReason, !reason.isEmpty {
            appendToolCalls(into: &events)
            events.append(.finished(finishReason: reason))
            isFinished = true
        }
    }

    private mutating func appendToolCalls(into events: inout [StudioChatStreamEvent]) {
        guard !accumulators.isEmpty else { return }
        events.append(.toolCalls(makeToolCalls()))
        accumulators.removeAll()
    }

    private func makeToolCalls() -> [StudioToolCall] {
        accumulators.keys.sorted().compactMap { index in
            guard let accumulator = accumulators[index] else { return nil }
            return StudioToolCall(
                id: accumulator.id,
                name: accumulator.name,
                argumentsJSON: accumulator.arguments)
        }
    }
}
