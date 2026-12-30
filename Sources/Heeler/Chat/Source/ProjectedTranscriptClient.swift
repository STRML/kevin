import Foundation
import zlib

// MARK: - Wire DTOs (matching plugin/helper/transcript-index/)

struct ProjectedIndexHealth: Codable, Equatable, Sendable {
    let ok: Bool
    let version: Int
    let pid: Int?
}

struct ProjectedBlobRef: Codable, Equatable, Sendable {
    let offset: UInt64
    let length: UInt64
    let bytes: Int?
}

struct ProjectedToolCall: Codable, Equatable, Sendable {
    let name: String
    let summary: String?
    let blob: ProjectedBlobRef?
}

struct ProjectedImageRef: Codable, Equatable, Sendable {
    let blob: ProjectedBlobRef
    let mimeType: String?
    let uri: String?

    init(blob: ProjectedBlobRef, mimeType: String? = nil, uri: String? = nil) {
        self.blob = blob
        self.mimeType = mimeType
        self.uri = uri
    }
}

struct ProjectedTranscriptRow: Codable, Equatable, Sendable, Identifiable {
    var id: Int { seq }

    let seq: Int
    let byteOff: UInt64
    let byteLen: UInt64
    let type: String?
    let role: String?
    let ts: String?
    let text: String?
    let tools: [ProjectedToolCall]?
    let images: [ProjectedImageRef]?
}

struct ProjectedTailResponse: Codable, Equatable, Sendable {
    let path: String
    let fileSize: UInt64
    let totalRows: Int
    let nextSeq: Int
    let rows: [ProjectedTranscriptRow]

    var hasMore: Bool {
        (rows.first?.seq ?? 0) > 0
    }

    /// Inclusive `seq` cursor to pass to `/v1/since?after=...` so the next poll
    /// neither skips nor duplicates rows (`rows.last?.seq ?? max(0, nextSeq - 1)`,
    /// or `-1` when the file is empty so row `0` is read when written).
    var nextAfterCursor: Int {
        rows.last?.seq ?? (nextSeq > 0 ? nextSeq - 1 : -1)
    }
}

struct ProjectedPageResponse: Codable, Equatable, Sendable {
    let path: String?
    let fileSize: UInt64?
    let totalRows: Int?
    let before: Int?
    let hasMore: Bool
    let rows: [ProjectedTranscriptRow]
}

struct ProjectedSinceResponse: Codable, Equatable, Sendable {
    let path: String?
    let fileSize: UInt64
    let totalRows: Int
    let nextSeq: Int
    let reset: Bool
    let rows: [ProjectedTranscriptRow]

    init(
        path: String? = nil,
        fileSize: UInt64,
        totalRows: Int,
        nextSeq: Int,
        reset: Bool = false,
        rows: [ProjectedTranscriptRow]
    ) {
        self.path = path
        self.fileSize = fileSize
        self.totalRows = totalRows
        self.nextSeq = nextSeq
        self.reset = reset
        self.rows = rows
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        path = try container.decodeIfPresent(String.self, forKey: .path)
        fileSize = try container.decode(UInt64.self, forKey: .fileSize)
        totalRows = try container.decode(Int.self, forKey: .totalRows)
        nextSeq = try container.decode(Int.self, forKey: .nextSeq)
        reset = try container.decodeIfPresent(Bool.self, forKey: .reset) ?? false
        rows = try container.decodeIfPresent([ProjectedTranscriptRow].self, forKey: .rows) ?? []
    }

    var nextAfterCursor: Int {
        rows.last?.seq ?? (nextSeq > 0 ? nextSeq - 1 : -1)
    }
}

struct ProjectedSwarmFailure: Codable, Equatable, Sendable {
    let kind: String
    let detail: String?

    init(kind: String, detail: String? = nil) {
        self.kind = kind
        self.detail = detail
    }

    init(from decoder: any Decoder) throws {
        if let container = try? decoder.container(keyedBy: CodingKeys.self) {
            kind = try container.decode(String.self, forKey: .kind)
            detail = try container.decodeIfPresent(String.self, forKey: .detail)
            return
        }
        let single = try decoder.singleValueContainer()
        let text = try single.decode(String.self)
        kind = "error"
        detail = text
    }

    private enum CodingKeys: String, CodingKey {
        case kind, detail
    }
}

struct ProjectedSwarmMember: Codable, Equatable, Sendable {
    let name: String
    let conversationId: String
    let role: String?
    let model: String?
    let workspaceMode: String?
    let wakeMode: String?
    let status: String?
    let isKilled: Bool?
    let isStuck: Bool?
    let steps: Int?
    let posts: Int?
    let unread: Int?
    let lastReadSeq: Int?
    let lastPostSeq: Int?
    let activity: String?
    let failure: ProjectedSwarmFailure?
    let channels: [String]?
    let updatedAt: String?
}

struct ProjectedSwarmChannel: Codable, Equatable, Sendable {
    let name: String
    let topic: String?
    let createdBy: String?
    let isArchived: Bool?
}

struct ProjectedSwarmPostControl: Codable, Equatable, Sendable {
    let op: String?
    let channel: String?
    let topic: String?
    let members: [String]?
}

struct ProjectedSwarmPost: Codable, Equatable, Sendable {
    let seq: Int
    let rev: Int?
    let agent: String
    let text: String
    let time: String?
    let kind: String?
    let channel: String?
    let isControl: Bool?
    let control: ProjectedSwarmPostControl?
}

struct ProjectedSwarmResponse: Codable, Equatable, Sendable {
    let brain: String?
    let swarmDir: String?
    let title: String?
    let rev: Int
    let reset: Bool
    let head: Int?
    let members: [ProjectedSwarmMember]
    let channels: [ProjectedSwarmChannel]?
    let posts: [ProjectedSwarmPost]
    let overview: JSONValue?
    let metaHash: String?
    let metaUnchanged: Bool

    init(
        brain: String? = nil,
        swarmDir: String? = nil,
        title: String? = nil,
        rev: Int,
        reset: Bool = false,
        head: Int? = nil,
        members: [ProjectedSwarmMember] = [],
        channels: [ProjectedSwarmChannel]? = nil,
        posts: [ProjectedSwarmPost] = [],
        overview: JSONValue? = nil,
        metaHash: String? = nil,
        metaUnchanged: Bool = false
    ) {
        self.brain = brain
        self.swarmDir = swarmDir
        self.title = title
        self.rev = rev
        self.reset = reset
        self.head = head
        self.members = members
        self.channels = channels
        self.posts = posts
        self.overview = overview
        self.metaHash = metaHash
        self.metaUnchanged = metaUnchanged
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        brain = try container.decodeIfPresent(String.self, forKey: .brain)
        swarmDir = try container.decodeIfPresent(String.self, forKey: .swarmDir)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        rev = try container.decode(Int.self, forKey: .rev)
        reset = try container.decodeIfPresent(Bool.self, forKey: .reset) ?? false
        head = try container.decodeIfPresent(Int.self, forKey: .head)
        members = try container.decodeIfPresent([ProjectedSwarmMember].self, forKey: .members) ?? []
        channels = try container.decodeIfPresent([ProjectedSwarmChannel].self, forKey: .channels)
        posts = try container.decodeIfPresent([ProjectedSwarmPost].self, forKey: .posts) ?? []
        overview = try container.decodeIfPresent(JSONValue.self, forKey: .overview)
        metaHash = try container.decodeIfPresent(String.self, forKey: .metaHash)
        metaUnchanged = try container.decodeIfPresent(Bool.self, forKey: .metaUnchanged) ?? false
    }
}

// MARK: - Errors & Gzip Codec

enum ProjectedTranscriptClientError: Error, Equatable, Sendable {
    case unavailable
    case invalidURL
    case invalidResponse
    case httpStatus(Int, body: String?)
    case decompressionFailed
    case decodingFailed(String)
    case blobTooLarge(UInt64)
}

enum ProjectedGzipCodec {
    static let maxBlobBytes: UInt64 = 16 * 1024 * 1024
    static let maxDecompressedBytes: Int = 32 * 1024 * 1024

    static func hasGzipMagic(_ data: Data) -> Bool {
        data.count >= 2 && data[data.startIndex] == 0x1F && data[data.index(after: data.startIndex)] == 0x8B
    }

    static func gunzip(_ data: Data, maxBytes: Int = maxDecompressedBytes) throws -> Data {
        guard !data.isEmpty else { return Data() }
        var stream = z_stream()
        let initStatus = inflateInit2_(
            &stream,
            16 + MAX_WBITS,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else {
            throw ProjectedTranscriptClientError.decompressionFailed
        }
        defer { inflateEnd(&stream) }

        var output = Data()
        let chunkSize = 16 * 1024
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        let inflateResult: Int32 = data.withUnsafeBytes { rawInput in
            guard let baseAddress = rawInput.bindMemory(to: Bytef.self).baseAddress else {
                return Z_DATA_ERROR
            }
            stream.next_in = UnsafeMutablePointer(mutating: baseAddress)
            stream.avail_in = uInt(rawInput.count)

            var status: Int32 = Z_OK
            while status == Z_OK {
                let produced: Int = buffer.withUnsafeMutableBufferPointer { outBuf in
                    guard let outPtr = outBuf.baseAddress else { return -1 }
                    stream.next_out = outPtr
                    stream.avail_out = uInt(chunkSize)
                    status = inflate(&stream, Z_NO_FLUSH)
                    return chunkSize - Int(stream.avail_out)
                }
                if produced < 0 { return Z_DATA_ERROR }
                if produced > 0 {
                    if output.count + produced > maxBytes {
                        return Z_MEM_ERROR
                    }
                    output.append(contentsOf: buffer.prefix(produced))
                }
            }
            return status
        }

        guard inflateResult == Z_STREAM_END else {
            throw ProjectedTranscriptClientError.decompressionFailed
        }
        return output
    }

    static func gzip(_ data: Data) throws -> Data {
        var stream = z_stream()
        let initStatus = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            16 + MAX_WBITS,
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else {
            throw ProjectedTranscriptClientError.decompressionFailed
        }
        defer { deflateEnd(&stream) }

        var output = Data()
        let chunkSize = max(1024, min(64 * 1024, data.count + 64))
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        let deflateResult: Int32 = data.withUnsafeBytes { rawInput in
            stream.next_in = rawInput.bindMemory(to: Bytef.self).baseAddress.map { UnsafeMutablePointer(mutating: $0) }
            stream.avail_in = uInt(rawInput.count)

            var status: Int32 = Z_OK
            repeat {
                let produced: Int = buffer.withUnsafeMutableBufferPointer { outBuf in
                    guard let outPtr = outBuf.baseAddress else { return -1 }
                    stream.next_out = outPtr
                    stream.avail_out = uInt(chunkSize)
                    status = deflate(&stream, Z_FINISH)
                    return chunkSize - Int(stream.avail_out)
                }
                if produced < 0 { return Z_DATA_ERROR }
                if produced > 0 {
                    output.append(contentsOf: buffer.prefix(produced))
                }
            } while status == Z_OK
            return status
        }

        guard deflateResult == Z_STREAM_END else {
            throw ProjectedTranscriptClientError.decompressionFailed
        }
        return output
    }
}

// MARK: - Client

/// Client for the Mac Host Helper's projected transcript index HTTP/Unix-socket API
/// (`plugin/helper/transcript-index/`). Supports direct HTTP (`URLSession` over loopback
/// or Tailscale Serve) as well as a `TransportBridge` closure (e.g., tunneled over an
/// existing SSH exec / direct-streamlocal Unix socket to `<helperDir>/transcript-index.sock`).
actor ProjectedTranscriptClient {
    /// Keys state held outside this actor. Unlike an `ObjectIdentifier`,
    /// it is never reused by a later client.
    nonisolated let identity = UUID()

    struct BridgeRequest: Equatable, Sendable {
        let method: String
        let path: String
        let queryItems: [URLQueryItem]
        let pathAndQuery: String
        let headers: [String: String]
        let timeout: TimeInterval
    }

    struct BridgeResponse: Equatable, Sendable {
        let statusCode: Int
        let headers: [String: String]
        let body: Data

        init(statusCode: Int, headers: [String: String] = [:], body: Data) {
            self.statusCode = statusCode
            self.headers = headers
            self.body = body
        }
    }

    typealias TransportBridge = @Sendable (BridgeRequest) async throws -> BridgeResponse

    enum Transport: Sendable {
        case http(baseURL: URL, session: URLSession = .shared, bearerToken: String? = nil)
        case bridge(TransportBridge)

        /// Bridges requests as raw HTTP/1.1 bytes over a socket tunnel
        /// (such as an SSH direct-streamlocal or `socat`/`nc -U` exec channel to
        /// `<helperDir>/transcript-index.sock`). Pass `keepAlive: true` when
        /// `exchange` reuses a persistent channel across requests.
        static func httpOverSocketBridge(
            bearerToken: String? = nil,
            keepAlive: Bool = false,
            exchange: @escaping @Sendable (_ rawHTTPRequest: Data, _ timeout: Duration) async throws -> Data
        ) -> Transport {
            .bridge { request in
                var headerLines = [
                    "\(request.method) \(request.pathAndQuery) HTTP/1.1",
                    "Host: localhost",
                    "Connection: \(keepAlive ? "keep-alive" : "close")",
                ]
                for (key, value) in request.headers.sorted(by: { $0.key < $1.key }) {
                    headerLines.append("\(key): \(value)")
                }
                if let bearerToken, !bearerToken.isEmpty {
                    headerLines.append("Authorization: Bearer \(bearerToken)")
                }
                let rawRequest = Data((headerLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
                let timeout = Duration.seconds(max(0.1, request.timeout))
                let rawResponse = try await exchange(rawRequest, timeout)
                return try ProjectedTranscriptClient.parseHTTP1Response(rawResponse)
            }
        }

        static func httpOverSocketBridge(
            bearerToken: String? = nil,
            keepAlive: Bool = false,
            exchange: @escaping @Sendable (_ rawHTTPRequest: Data) async throws -> Data
        ) -> Transport {
            httpOverSocketBridge(bearerToken: bearerToken, keepAlive: keepAlive) { rawRequest, _ in
                try await exchange(rawRequest)
            }
        }
    }

    struct Configuration: Sendable {
        var requestTimeout: TimeInterval = 10
        var healthTimeout: TimeInterval = 2
        var positiveHealthTTL: TimeInterval = 30
        var negativeHealthTTL: TimeInterval = 15

        init(
            requestTimeout: TimeInterval = 10,
            healthTimeout: TimeInterval = 2,
            positiveHealthTTL: TimeInterval = 30,
            negativeHealthTTL: TimeInterval = 15
        ) {
            self.requestTimeout = requestTimeout
            self.healthTimeout = healthTimeout
            self.positiveHealthTTL = positiveHealthTTL
            self.negativeHealthTTL = negativeHealthTTL
        }
    }

    private enum HealthEntry {
        case available(ProjectedIndexHealth, checkedAt: Date)
        case unavailable(checkedAt: Date)
    }

    private let transport: Transport
    private let config: Configuration
    private let now: @Sendable () -> Date
    private var cachedHealth: HealthEntry?
    private var swarmMetaCache: [String: (metaHash: String, response: ProjectedSwarmResponse)] = [:]

    private static let minimumSupportedVersion = 1

    init(
        transport: Transport,
        configuration: Configuration = Configuration(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.transport = transport
        self.config = configuration
        self.now = now
    }

    init(
        baseURL: URL,
        session: URLSession = .shared,
        bearerToken: String? = nil,
        configuration: Configuration = Configuration(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.init(
            transport: .http(baseURL: baseURL, session: session, bearerToken: bearerToken),
            configuration: configuration,
            now: now
        )
    }

    // MARK: - Availability & Health

    func invalidateHealth() {
        cachedHealth = nil
    }

    /// Marks the helper temporarily unavailable (using `negativeHealthTTL`) so an
    /// immediate reopen triggered by `.rewritten` falls back directly to SFTP.
    func markUnavailable() {
        cachedHealth = .unavailable(checkedAt: now())
    }

    func health(force: Bool = false) async -> ProjectedIndexHealth? {
        let currentDate = now()
        if !force, let cachedHealth {
            switch cachedHealth {
            case .available(let value, let checkedAt):
                if currentDate.timeIntervalSince(checkedAt) < config.positiveHealthTTL {
                    return value
                }
            case .unavailable(let checkedAt):
                if currentDate.timeIntervalSince(checkedAt) < config.negativeHealthTTL {
                    return nil
                }
            }
        }

        do {
            let result: ProjectedIndexHealth = try await performJSON(
                path: "/v1/health",
                queryItems: [],
                timeout: config.healthTimeout,
                as: ProjectedIndexHealth.self
            )
            cachedHealth = result.ok && result.version >= Self.minimumSupportedVersion
                ? .available(result, checkedAt: now())
                : .unavailable(checkedAt: now())
            return result.ok && result.version >= Self.minimumSupportedVersion ? result : nil
        } catch {
            cachedHealth = .unavailable(checkedAt: now())
            return nil
        }
    }

    func isAvailable(force: Bool = false) async -> Bool {
        await health(force: force) != nil
    }

    // MARK: - Endpoints

    func tail(path: String, limit: Int = 250) async throws -> ProjectedTailResponse {
        try await performJSON(
            path: "/v1/tail",
            queryItems: [
                URLQueryItem(name: "path", value: path),
                URLQueryItem(name: "limit", value: String(max(1, limit))),
            ],
            timeout: config.requestTimeout,
            as: ProjectedTailResponse.self
        )
    }

    func page(path: String, before: Int, limit: Int = 300) async throws -> ProjectedPageResponse {
        try await performJSON(
            path: "/v1/page",
            queryItems: [
                URLQueryItem(name: "path", value: path),
                URLQueryItem(name: "before", value: String(max(0, before))),
                URLQueryItem(name: "limit", value: String(max(1, limit))),
            ],
            timeout: config.requestTimeout,
            as: ProjectedPageResponse.self
        )
    }

    func since(path: String, after: Int, limit: Int = 400) async throws -> ProjectedSinceResponse {
        try await performJSON(
            path: "/v1/since",
            queryItems: [
                URLQueryItem(name: "path", value: path),
                URLQueryItem(name: "after", value: String(after)),
                URLQueryItem(name: "limit", value: String(max(1, limit))),
            ],
            timeout: config.requestTimeout,
            as: ProjectedSinceResponse.self
        )
    }

    func blob(path: String, offset: UInt64, length: UInt64) async throws -> Data {
        guard length <= ProjectedGzipCodec.maxBlobBytes else {
            throw ProjectedTranscriptClientError.blobTooLarge(length)
        }
        let response = try await performRaw(
            path: "/v1/blob",
            queryItems: [
                URLQueryItem(name: "path", value: path),
                URLQueryItem(name: "offset", value: String(offset)),
                URLQueryItem(name: "length", value: String(length)),
            ],
            accept: "*/*",
            timeout: config.requestTimeout
        )
        return try decodeBodyIfNeeded(response, assumeJSONMagicFallback: false)
    }

    func swarm(brain: String, afterRev: Int = 0) async throws -> ProjectedSwarmResponse {
        let clampedAfterRev = max(0, afterRev)
        var queryItems = [
            URLQueryItem(name: "brain", value: brain),
            URLQueryItem(name: "afterRev", value: String(clampedAfterRev)),
        ]
        let cached = clampedAfterRev > 0 ? swarmMetaCache[brain] : nil
        if let cached {
            queryItems.append(URLQueryItem(name: "metaHash", value: cached.metaHash))
        }
        let raw = try await performJSON(
            path: "/v1/swarm",
            queryItems: queryItems,
            timeout: config.requestTimeout,
            as: ProjectedSwarmResponse.self
        )
        if raw.metaUnchanged, let cached, !raw.reset {
            return ProjectedSwarmResponse(
                brain: raw.brain ?? cached.response.brain,
                swarmDir: raw.swarmDir ?? cached.response.swarmDir,
                title: cached.response.title,
                rev: raw.rev,
                reset: raw.reset,
                head: raw.head,
                members: cached.response.members,
                channels: cached.response.channels,
                posts: raw.posts,
                overview: cached.response.overview,
                metaHash: raw.metaHash ?? cached.metaHash,
                metaUnchanged: false
            )
        }
        if let metaHash = raw.metaHash, !metaHash.isEmpty {
            swarmMetaCache[brain] = (metaHash, raw)
        }
        return raw
    }

    // MARK: - Graceful Fallback Helpers

    func tailIfAvailable(path: String, limit: Int = 250) async -> ProjectedTailResponse? {
        guard await isAvailable() else { return nil }
        do {
            return try await tail(path: path, limit: limit)
        } catch {
            markUnavailableIfTransportFailure(error)
            return nil
        }
    }

    func pageIfAvailable(path: String, before: Int, limit: Int = 300) async -> ProjectedPageResponse? {
        guard await isAvailable() else { return nil }
        do {
            return try await page(path: path, before: before, limit: limit)
        } catch {
            markUnavailableIfTransportFailure(error)
            return nil
        }
    }

    func sinceIfAvailable(path: String, after: Int, limit: Int = 400) async -> ProjectedSinceResponse? {
        guard await isAvailable() else { return nil }
        do {
            return try await since(path: path, after: after, limit: limit)
        } catch {
            markUnavailableIfTransportFailure(error)
            return nil
        }
    }

    func blobIfAvailable(path: String, offset: UInt64, length: UInt64) async -> Data? {
        guard await isAvailable() else { return nil }
        do {
            return try await blob(path: path, offset: offset, length: length)
        } catch {
            markUnavailableIfTransportFailure(error)
            return nil
        }
    }

    func swarmIfAvailable(brain: String, afterRev: Int = 0) async -> ProjectedSwarmResponse? {
        guard await isAvailable() else { return nil }
        do {
            return try await swarm(brain: brain, afterRev: afterRev)
        } catch {
            markUnavailableIfTransportFailure(error)
            return nil
        }
    }

    // MARK: - Request Execution

    private func markUnavailableIfTransportFailure(_ error: any Error) {
        if case ProjectedTranscriptClientError.httpStatus(let code, _) = error,
           (400..<500).contains(code) {
            return
        }
        cachedHealth = .unavailable(checkedAt: now())
    }

    private func performJSON<T: Decodable>(
        path: String,
        queryItems: [URLQueryItem],
        timeout: TimeInterval,
        as type: T.Type
    ) async throws -> T {
        let response = try await performRaw(
            path: path,
            queryItems: queryItems,
            accept: "application/json",
            timeout: timeout
        )
        let payload = try decodeBodyIfNeeded(response, assumeJSONMagicFallback: true)
        do {
            return try JSONDecoder().decode(T.self, from: payload)
        } catch {
            throw ProjectedTranscriptClientError.decodingFailed(String(describing: error))
        }
    }

    private func performRaw(
        path: String,
        queryItems: [URLQueryItem],
        accept: String,
        timeout: TimeInterval
    ) async throws -> BridgeResponse {
        let headers = [
            "Accept": accept,
            "Accept-Encoding": "gzip",
        ]
        let response: BridgeResponse
        switch transport {
        case .http(let baseURL, let session, let bearerToken):
            let url = try Self.buildURL(baseURL: baseURL, path: path, queryItems: queryItems)
            var request = URLRequest(url: url, timeoutInterval: timeout)
            request.httpMethod = "GET"
            for (key, value) in headers {
                request.setValue(value, forHTTPHeaderField: key)
            }
            if let bearerToken, !bearerToken.isEmpty {
                request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
            }
            let data: Data
            let urlResponse: URLResponse
            do {
                (data, urlResponse) = try await session.data(for: request)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw ProjectedTranscriptClientError.unavailable
            }
            guard let http = urlResponse as? HTTPURLResponse else {
                throw ProjectedTranscriptClientError.invalidResponse
            }
            var responseHeaders: [String: String] = [:]
            for (rawKey, rawVal) in http.allHeaderFields {
                if let k = rawKey as? String, let v = rawVal as? String {
                    responseHeaders[k] = v
                }
            }
            response = BridgeResponse(statusCode: http.statusCode, headers: responseHeaders, body: data)

        case .bridge(let bridge):
            let pathAndQuery = try Self.buildPathAndQuery(path: path, queryItems: queryItems)
            let bridgeRequest = BridgeRequest(
                method: "GET",
                path: path,
                queryItems: queryItems,
                pathAndQuery: pathAndQuery,
                headers: headers,
                timeout: timeout
            )
            do {
                response = try await bridge(bridgeRequest)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as ProjectedTranscriptClientError {
                throw error
            } catch let error as TransportError {
                throw error
            } catch {
                throw ProjectedTranscriptClientError.unavailable
            }
        }

        guard (200..<300).contains(response.statusCode) else {
            let bodyPreview = String(data: response.body.prefix(512), encoding: .utf8)
            throw ProjectedTranscriptClientError.httpStatus(response.statusCode, body: bodyPreview)
        }
        return response
    }

    private func decodeBodyIfNeeded(_ response: BridgeResponse, assumeJSONMagicFallback: Bool) throws -> Data {
        let encoding = response.headers.first {
            $0.key.caseInsensitiveCompare("Content-Encoding") == .orderedSame
        }?.value.lowercased()

        let hasGzipHeader = encoding?.split(separator: ",").contains {
            $0.trimmingCharacters(in: .whitespaces) == "gzip"
        } ?? false

        if hasGzipHeader {
            // URLSession strips Content-Encoding when it decompresses, or keeps raw data in custom protocols.
            if ProjectedGzipCodec.hasGzipMagic(response.body) {
                return try ProjectedGzipCodec.gunzip(response.body)
            }
            return response.body
        }

        if assumeJSONMagicFallback, ProjectedGzipCodec.hasGzipMagic(response.body) {
            return try ProjectedGzipCodec.gunzip(response.body)
        }
        return response.body
    }

    // MARK: - URL & HTTP/1.1 Framing Helpers

    static func buildPathAndQuery(path: String, queryItems: [URLQueryItem]) throws -> String {
        var components = URLComponents()
        components.path = path
        components.queryItems = queryItems.isEmpty ? nil : queryItems
        guard let result = components.string else {
            throw ProjectedTranscriptClientError.invalidURL
        }
        return result
    }

    static func buildURL(baseURL: URL, path: String, queryItems: [URLQueryItem]) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw ProjectedTranscriptClientError.invalidURL
        }
        let basePath = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        let normalizedPath = path.hasPrefix("/") ? path : "/\(path)"
        components.path = basePath + normalizedPath
        components.queryItems = queryItems.isEmpty ? nil : queryItems
        guard let url = components.url else {
            throw ProjectedTranscriptClientError.invalidURL
        }
        return url
    }

    static func parseHTTP1Response(_ raw: Data) throws -> BridgeResponse {
        let crlfSeparator = Data("\r\n\r\n".utf8)
        let lfSeparator = Data("\n\n".utf8)
        let headerRange: Range<Data.Index>
        let lineSeparator: String
        if let range = raw.range(of: crlfSeparator) {
            headerRange = range
            lineSeparator = "\r\n"
        } else if let range = raw.range(of: lfSeparator) {
            headerRange = range
            lineSeparator = "\n"
        } else {
            throw ProjectedTranscriptClientError.invalidResponse
        }

        let headerData = raw[raw.startIndex..<headerRange.lowerBound]
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            throw ProjectedTranscriptClientError.invalidResponse
        }
        let lines = headerText.components(separatedBy: lineSeparator)
        guard let statusLine = lines.first else {
            throw ProjectedTranscriptClientError.invalidResponse
        }
        let statusParts = statusLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard statusParts.count >= 2, statusParts[0].hasPrefix("HTTP/"), let statusCode = Int(statusParts[1]) else {
            throw ProjectedTranscriptClientError.invalidResponse
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }

        let rawBody = Data(raw[headerRange.upperBound...])
        let transferEncoding = headers.first {
            $0.key.caseInsensitiveCompare("Transfer-Encoding") == .orderedSame
        }?.value.lowercased()

        let body: Data
        if transferEncoding?.contains("chunked") == true {
            body = try decodeChunkedBody(rawBody)
        } else if let contentLengthRaw = headers.first(where: {
            $0.key.caseInsensitiveCompare("Content-Length") == .orderedSame
        })?.value, let contentLength = Int(contentLengthRaw.trimmingCharacters(in: .whitespaces)), contentLength >= 0 {
            guard rawBody.count >= contentLength else {
                throw ProjectedTranscriptClientError.invalidResponse
            }
            body = Data(rawBody.prefix(contentLength))
        } else {
            body = rawBody
        }

        return BridgeResponse(statusCode: statusCode, headers: headers, body: body)
    }

    static func isCompleteHTTP1Response(_ raw: Data) -> Bool {
        completeHTTP1ResponseLength(raw) != nil
    }

    /// Returns the exact byte length of the first complete HTTP/1.1 response in `raw`,
    /// or `nil` if more bytes are needed. Used by keep-alive socket pools to slice
    /// consecutive responses cleanly without closing the SSH streamlocal channel.
    static func completeHTTP1ResponseLength(_ raw: Data) -> Int? {
        let crlfSeparator = Data("\r\n\r\n".utf8)
        let lfSeparator = Data("\n\n".utf8)
        let headerRange: Range<Data.Index>
        let lineSeparator: String
        if let range = raw.range(of: crlfSeparator) {
            headerRange = range
            lineSeparator = "\r\n"
        } else if let range = raw.range(of: lfSeparator) {
            headerRange = range
            lineSeparator = "\n"
        } else {
            return nil
        }
        guard let headerText = String(data: raw[raw.startIndex..<headerRange.lowerBound], encoding: .utf8) else {
            return nil
        }
        let lines = headerText.components(separatedBy: lineSeparator)
        var transferEncoding: String?
        var contentLength: Int?
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if key.caseInsensitiveCompare("Transfer-Encoding") == .orderedSame {
                transferEncoding = value.lowercased()
            } else if key.caseInsensitiveCompare("Content-Length") == .orderedSame {
                contentLength = Int(value)
            }
        }
        let headerByteCount = raw.distance(from: raw.startIndex, to: headerRange.upperBound)
        let rawBody = raw[headerRange.upperBound...]
        if transferEncoding?.contains("chunked") == true {
            guard let consumed = chunkedEncodedLength(Data(rawBody)) else { return nil }
            return headerByteCount + consumed
        }
        if let contentLength, contentLength >= 0 {
            guard rawBody.count >= contentLength else { return nil }
            return headerByteCount + contentLength
        }
        return nil
    }

    static func http1ResponseRequestsClose(_ raw: Data) -> Bool {
        let sep = raw.range(of: Data("\r\n\r\n".utf8)) ?? raw.range(of: Data("\n\n".utf8))
        guard let sep,
            let headerText = String(data: raw[raw.startIndex..<sep.lowerBound], encoding: .utf8)
        else { return true }
        for line in headerText.split(whereSeparator: \.isNewline).dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            if key.caseInsensitiveCompare("Connection") == .orderedSame {
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces).lowercased()
                return value.contains("close")
            }
        }
        return false
    }

    private static func chunkedEncodedLength(_ data: Data) -> Int? {
        var cursor = data.startIndex
        let crlf = Data("\r\n".utf8)
        while cursor < data.endIndex {
            guard let lineEnd = data.range(of: crlf, in: cursor..<data.endIndex) else {
                return nil
            }
            let sizeText = String(data: data[cursor..<lineEnd.lowerBound], encoding: .utf8)?
                .split(separator: ";", maxSplits: 1).first?
                .trimmingCharacters(in: .whitespaces) ?? ""
            guard let chunkSize = Int(sizeText, radix: 16), chunkSize >= 0 else {
                return nil
            }
            cursor = lineEnd.upperBound
            if chunkSize == 0 {
                guard data[cursor...].starts(with: crlf) else { return nil }
                cursor = data.index(cursor, offsetBy: crlf.count)
                return data.distance(from: data.startIndex, to: cursor)
            }
            guard let chunkEnd = data.index(cursor, offsetBy: chunkSize, limitedBy: data.endIndex) else {
                return nil
            }
            cursor = chunkEnd
            guard data[cursor...].starts(with: crlf) else { return nil }
            cursor = data.index(cursor, offsetBy: crlf.count)
        }
        return nil
    }

    private static func decodeChunkedBody(_ data: Data) throws -> Data {
        var result = Data()
        var cursor = data.startIndex
        let crlf = Data("\r\n".utf8)
        while cursor < data.endIndex {
            guard let lineEnd = data.range(of: crlf, in: cursor..<data.endIndex) else {
                throw ProjectedTranscriptClientError.invalidResponse
            }
            let sizeText = String(data: data[cursor..<lineEnd.lowerBound], encoding: .utf8)?
                .split(separator: ";", maxSplits: 1).first?
                .trimmingCharacters(in: .whitespaces) ?? ""
            guard let chunkSize = Int(sizeText, radix: 16), chunkSize >= 0 else {
                throw ProjectedTranscriptClientError.invalidResponse
            }
            cursor = lineEnd.upperBound
            if chunkSize == 0 {
                return result
            }
            guard let chunkEnd = data.index(cursor, offsetBy: chunkSize, limitedBy: data.endIndex) else {
                throw ProjectedTranscriptClientError.invalidResponse
            }
            result.append(data[cursor..<chunkEnd])
            cursor = chunkEnd
            if data[cursor...].starts(with: crlf) {
                cursor = data.index(cursor, offsetBy: crlf.count)
            }
        }
        throw ProjectedTranscriptClientError.invalidResponse
    }
}
