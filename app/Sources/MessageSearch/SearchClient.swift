import Foundation

// MARK: - Wire types
//
// Field names mirror README_SERVER.md exactly (snake_case, decoded verbatim so a
// contract change shows up as a decode error rather than a silently-nil field).

/// `GET /health` — README_SERVER.md §2.
struct Health: Decodable, Equatable {
    let status: String            // "loading" | "ready" | "error"
    let model: String?
    let model_loaded: Bool?
    let device: String?
    let embedding_dim: Int?
    let index_path: String?
    let index_chunks: Int?
    let index_vectors: Int?
    let index_built_at: String?
    let uptime_seconds: Double?
    let model_load_seconds: Double?   // null until loaded
    let port: Int?
    let error: String?                // non-nil when status == "error"

    var isReady: Bool { status == "ready" }
    var isLoading: Bool { status == "loading" }
    var isError: Bool { status == "error" }
}

/// One element of the `GET /search` JSON array — README_SERVER.md §3.
struct SearchResult: Decodable, Identifiable, Hashable {
    let chunk_id: Int
    let similarity: Double
    let chat_label: String
    let chat_kind: String             // "group" | "1:1"
    let chat_ids: [Int]               // real JSON array, already parsed server-side
    /// `chat.chat_identifier`, merged across the chat rows one conversation spans.
    /// The handle for 1:1, the room name for a group — see Deeplink.swift.
    let conversation_key: String
    let participants: [String]
    let start_local: String           // "YYYY-MM-DD HH:MM:SS", local, no tz suffix
    let end_local: String
    let n_messages: Int
    let text: String                  // "Sender: message" lines joined by \n
    /// `message.guid` of this chunk's first message, for `sms://open?message-guid=`
    /// (see Deeplink.swift). Absent/`null` whenever the server couldn't resolve one —
    /// no chat DB snapshot, or the message was deleted after indexing — in which case
    /// the deep link stays thread-level. Decoded as optional so an older server that
    /// doesn't send the key at all still parses.
    let anchor_guid: String?

    var id: Int { chunk_id }

    var isGroup: Bool { chat_kind == "group" }

    /// One-line preview: newlines collapsed to " / ", clipped to `Config.snippetLength`.
    var snippet: String {
        let flat = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "  /  ")
        if flat.count <= Config.snippetLength { return flat }
        return String(flat.prefix(Config.snippetLength)).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// `start_local` re-rendered for humans; falls back to the raw string.
    var displayDate: String {
        guard let d = SearchResult.wireFormatter.date(from: start_local) else { return start_local }
        return SearchResult.prettyFormatter.string(from: d)
    }

    private static let wireFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f      // no timeZone set => machine local, matching the server
    }()

    private static let prettyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMM d, yyyy · h:mm a"
        return f
    }()
}

private struct ErrorDetail: Decodable { let detail: String? }

// MARK: - Errors

enum SearchError: LocalizedError {
    /// HTTP 503 — model still loading, or failed to load. README_SERVER.md §3.
    case modelLoading(String)
    /// HTTP 400 (blank q, bad chat_kind, unparseable since/until) or 422 (validation).
    case badRequest(Int, String)
    case http(Int, String)
    case transport(String)
    case decoding(String)

    var errorDescription: String? {
        switch self {
        case .modelLoading(let m):     return m
        case .badRequest(let c, let m): return "\(c): \(m)"
        case .http(let c, let m):      return "HTTP \(c): \(m)"
        case .transport(let m):        return m
        case .decoding(let m):         return "Bad response from server: \(m)"
        }
    }
}

// MARK: - Client

/// Thin async wrapper over the two endpoints. Stateless; safe to share.
struct SearchClient: Sendable {
    let baseURL: URL

    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 30
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: cfg)
    }()

    init(baseURL: URL = Config.baseURL) { self.baseURL = baseURL }

    /// `/health` answers 200 while loading/ready and 503 when `status == "error"`,
    /// so the body is decoded on both — the caller branches on `status`.
    func health() async throws -> Health {
        let (data, response) = try await request(path: "/health", query: [:])
        guard let http = response as? HTTPURLResponse else {
            throw SearchError.transport("no HTTP response")
        }
        if let h = try? JSONDecoder().decode(Health.self, from: data) { return h }
        throw SearchError.http(http.statusCode, Self.detail(data) ?? "unreadable /health body")
    }

    /// `/search`. Returns `[]` on a normal empty match (200 with an empty array).
    func search(
        q: String,
        k: Int = Config.resultCount,
        chatKind: String? = nil,
        since: String? = nil,
        until: String? = nil
    ) async throws -> [SearchResult] {
        var query: [String: String] = ["q": q, "k": String(k)]
        // "1:1" must go over the wire percent-encoded (README_SERVER.md §5);
        // `encode` below escapes ':' explicitly.
        if let chatKind { query["chat_kind"] = chatKind }
        if let since { query["since"] = since }
        if let until { query["until"] = until }

        let (data, response) = try await request(path: "/search", query: query)
        guard let http = response as? HTTPURLResponse else {
            throw SearchError.transport("no HTTP response")
        }
        switch http.statusCode {
        case 200:
            do { return try JSONDecoder().decode([SearchResult].self, from: data) }
            catch { throw SearchError.decoding(String(describing: error)) }
        case 503:
            throw SearchError.modelLoading(Self.detail(data) ?? "model still loading")
        case 400, 422:
            throw SearchError.badRequest(http.statusCode, Self.detail(data) ?? "invalid request")
        default:
            throw SearchError.http(http.statusCode, Self.detail(data) ?? "")
        }
    }

    // MARK: - Plumbing

    private func request(path: String, query: [String: String]) async throws -> (Data, URLResponse) {
        var comps = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty {
            comps.percentEncodedQuery = query
                .sorted { $0.key < $1.key }
                .map { "\(Self.encode($0.key))=\(Self.encode($0.value))" }
                .joined(separator: "&")
        }
        guard let url = comps.url else { throw SearchError.transport("could not build URL") }
        do {
            return try await Self.session.data(from: url)
        } catch let e as URLError {
            if e.code == .cancelled { throw CancellationError() }
            throw SearchError.transport(Self.friendly(e))
        }
    }

    /// Deliberately strict: escape everything outside unreserved characters, so
    /// ':' in `chat_kind=1:1` becomes %3A as the contract requires.
    private static func encode(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    private static func detail(_ data: Data) -> String? {
        if let d = try? JSONDecoder().decode(ErrorDetail.self, from: data), let s = d.detail { return s }
        let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (raw?.isEmpty == false) ? raw : nil
    }

    private static func friendly(_ e: URLError) -> String {
        switch e.code {
        case .cannotConnectToHost, .cannotFindHost:
            return "Can't reach the search server on 127.0.0.1:\(Config.port)."
        case .timedOut:
            return "Search timed out."
        default:
            return e.localizedDescription
        }
    }
}
