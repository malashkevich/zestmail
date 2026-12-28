import ZestAuth
import ZestCore
import Foundation
import Synchronization

/// `MailBackend` on top of the Gmail REST API. This file has reading and HTTP; changes and polling are in
/// GmailChanges.swift, actions in GmailMutations.swift, sending in GmailSending.swift, search in
/// GmailSearch.swift.
public final class GmailBackend: MailBackend {
    /// Parallel requests to Gmail: it answers 429 to too many at once. `QuotaLimiter` watches the per-minute
    /// quota.
    static let maxConcurrency = 8
    /// Retries on 429, 403 rateLimitExceeded and 5xx.
    static let maxRetries = 4
    /// If Gmail asks to wait longer, don't wait inside the request but hand the deadline to the engine at once:
    /// retrying before it is useless, and minutes of silence look like a hang.
    static let maxRetryWait: TimeInterval = 60

    let tokens: TokenProvider
    let transport: any HTTPTransport
    let pollInterval: TimeInterval
    let quota: QuotaLimiter
    let sleep: @Sendable (TimeInterval) async throws -> Void

    struct State: Sendable {
        /// historyId of the last cursor issued by `changes`: `events` counts from it.
        var lastSyncedHistoryID: UInt64?
        /// id of the draft message → the draft itself.
        var drafts: [String: KnownDraft] = [:]
    }
    let state = Mutex(State())

    /// The default pause between checks for new mail.
    public static let defaultPollInterval: TimeInterval = 20

    init(tokens: TokenProvider, transport: any HTTPTransport,
         pollInterval: TimeInterval = GmailBackend.defaultPollInterval, quota: QuotaLimiter = QuotaLimiter(),
         sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.tokens = tokens
        self.transport = transport
        self.pollInterval = pollInterval
        self.quota = quota
        self.sleep = sleep
    }

    public var capabilities: BackendCapabilities {
        BackendCapabilities(containerKind: .labels, serverThreads: true, syncScope: .account,
                            keepsSentCopy: true, customLabels: true, searchesFilenames: true,
                            managesMailboxes: true,
                            // A header costs 20 units of the 6000 a minute
                            listHeaderBatch: 25,
                            // Together with a page of headers it stays near what Gmail takes at once; more would only wait
                            // for the quota, see `QuotaLimiter.aheadLimit`
                            prefetchConcurrency: 3)
    }

    // MARK: - Containers

    public func listMailboxes() async throws -> [RemoteMailbox] {
        let list: GmailLabelList = try await get("labels", cost: GmailCost.labels)
        let labels = list.labels ?? []
        // Counters exist only in labels.get. A counter error does not fail the list.
        let wanted = labels.filter { GmailLabels.roles[$0.id] != nil || $0.type == "user" }.map(\.id)
        let fetched: [GmailLabel?] = try await concurrentMap(wanted) { id in
            do {
                let label: GmailLabel = try await self.get("labels/\(URLEncoding.escape(id))", cost: GmailCost.labels)
                return label
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return nil
            }
        }
        let counts = Dictionary(fetched.compactMap { $0 }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return GmailLabels.mailboxes(from: labels, counts: counts)
    }

    // MARK: - Page of headers

    /// The Gmail quota is about 300 headers per minute, so pages larger than 100–200 messages will cause
    /// waiting; 50 is a reasonable size.
    public func page(of mailbox: RemoteMailboxID, before token: PageToken?, limit: Int) async throws -> HeaderPage {
        let list = try await list(in: [mailbox], matching: nil, before: token, limit: limit)
        // The order is as messages.list returned it (newest first)
        return HeaderPage(headers: try await fetchHeaders(list.ids), nextToken: list.nextToken)
    }

    public func fetchHeaders(_ ids: [RemoteMessageID]) async throws -> [RemoteHeader] {
        try await headers(for: ids.map(\.rawValue)).compactMap { $0 }
    }

    public func messages(inThread thread: RemoteThreadID) async throws -> [RemoteMessageID] {
        let found: GmailThread = try await get("threads/\(URLEncoding.escape(thread.rawValue))",
                                               query: [("format", "minimal"), ("fields", "messages(id,threadId)")],
                                               cost: GmailCost.thread, interactive: true)
        return (found.messages ?? []).map { RemoteMessageID($0.id) }
    }

    /// messages.list: only ids. The part shared by `page` and `search`.
    func list(in mailboxes: [RemoteMailboxID], matching text: String?, before token: PageToken?,
              limit: Int) async throws -> SearchPage {
        var query: [(String, String)] = [("maxResults", String(min(max(limit, 1), 500)))]
        if let text { query.append(("q", text)) }
        // Several labels: messages that have all of them
        let labels = mailboxes.map(\.rawValue).filter { $0 != GmailLabels.allMail }
        query += labels.map { ("labelIds", $0) }
        if labels.contains(where: { $0 == "TRASH" || $0 == "SPAM" }) { query.append(("includeSpamTrash", "true")) }
        if let token { query.append(("pageToken", token.rawValue)) }

        let list: GmailMessageList = try await get("messages", query: query, cost: GmailCost.messagesList, interactive: true)
        return SearchPage(ids: (list.messages ?? []).map { RemoteMessageID($0.id) },
                          nextToken: list.nextPageToken.map { PageToken($0) })
    }

    /// Message headers in the order of `ids`; nil means the message is gone.
    func headers(for ids: [String]) async throws -> [RemoteHeader?] {
        let query = [("format", "metadata")] + GmailHeaderMapper.metadataHeaders.map { ("metadataHeaders", $0) }
        return try await concurrentMap(ids) { id in
            do {
                let message: GmailMessage = try await self.get("messages/\(URLEncoding.escape(id))", query: query,
                                                               cost: GmailCost.messageMetadata)
                return GmailHeaderMapper.header(from: message)
            } catch BackendError.notFound {
                return nil
            }
        }
    }

    // MARK: - Raw message

    public func fetchRaw(_ id: RemoteMessageID) async throws -> Data { try await raw(id, interactive: true) }

    public func fetchRaw(_ id: RemoteMessageID, urgency: FetchUrgency) async throws -> Data {
        try await raw(id, isAhead: urgency == .ahead)
    }

    private func raw(_ id: RemoteMessageID, interactive: Bool = false, isAhead: Bool = false) async throws -> Data {
        let message: GmailMessage = try await get("messages/\(URLEncoding.escape(id.rawValue))",
                                                  query: [("format", "raw")],
                                                  cost: GmailCost.messageRaw, interactive: interactive, isAhead: isAhead)
        guard let raw = message.raw, let data = Base64URL.decode(raw) else {
            throw BackendError.server(status: 200, message: "Gmail returned a message without raw content")
        }
        return data
    }

    // MARK: - HTTP

    func get<T: Decodable>(_ path: String, query: [(String, String)] = [], cost: Int, interactive: Bool = false,
                           isAhead: Bool = false, maxRetries: Int = GmailBackend.maxRetries) async throws -> T {
        try Self.decode(try await send(GmailRequest(path: path, query: query, cost: cost, interactive: interactive,
                                                    isAhead: isAhead, maxRetries: maxRetries)))
    }

    static func decode<T: Decodable>(_ data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            let detail = (error as? DecodingError).map(GmailLog.describe) ?? GmailLog.name(error)
            GmailLog.failure("can't read \(T.self): \(detail)")
            throw BackendError.server(status: 200, message: "Unexpected response from Gmail")
        }
    }

    static func json(_ body: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(body)
    }

    /// A request Gmail cannot fulfil. `BackendError` has no case for it; status 400 means the same as a server
    /// refusal: retrying is useless.
    static func unsupported(_ message: String) -> BackendError { .server(status: 400, message: message) }

    /// An authorized request: 401 → one token refresh and a retry; 429, 403 rateLimitExceeded and 5xx → a retry
    /// with exponential backoff (or Retry-After).
    func send(_ gmail: GmailRequest) async throws -> Data {
        let url = URLEncoding.url((gmail.isUpload ? GoogleEndpoints.gmailUpload : GoogleEndpoints.gmail) + gmail.path, query: gmail.query)
        var token = try await tokens.accessToken()
        var refreshed = false
        var attempt = 0
        while true {
            try Task.checkCancellation()
            // Failed requests spend quota too, so every attempt takes a slot
            let wait = quota.reserve(cost: gmail.cost, interactive: gmail.interactive, isAhead: gmail.isAhead)
            if wait > 0 {
                // What is downloaded in advance waits as a matter of course
                if wait > 1, !gmail.isAhead { GmailLog.event("quota: \(gmail.method) \(gmail.path) waits \(Int(wait.rounded(.up))) s") }
                try await sleep(wait)
            }

            var request = URLRequest(url: url)
            request.httpMethod = gmail.method
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            if let body = gmail.body {
                request.setValue(gmail.contentType, forHTTPHeaderField: "Content-Type")
                request.httpBody = body
                // There is no response while the body is being uploaded, and the usual 30 s would cut off a
                // large message on a slow network
                if gmail.isUpload { request.timeoutInterval = 600 }
            }

            let data: Data
            let response: HTTPURLResponse
            do {
                (data, response) = try await transport.send(request)
            } catch {
                if !gmail.repeatable, let code = (error as? URLError)?.code, Self.ambiguousFailures.contains(code) {
                    // "offline" would invite a retry, but the request may already have been performed
                    throw BackendError.server(status: 0, message: "The connection dropped before Gmail confirmed the request")
                }
                throw mapTransportError(error)
            }

            let status = response.statusCode
            if (200..<300).contains(status) { return data }
            let envelope = try? JSONDecoder().decode(GmailErrorEnvelope.self, from: data)
            let message = envelope?.error?.message ?? HTTPURLResponse.localizedString(forStatusCode: status)

            switch status {
            case 401:
                if refreshed {
                    GmailLog.failure("Gmail rejected a fresh access token: sign-in required")
                    throw BackendError.authenticationRequired
                }
                refreshed = true
                token = try await tokens.tokenRejected(token)
            case 403 where gmail.needsOwnScope && envelope?.lacksScope == true:
                throw FilterError.accessNotGranted
            case 404:
                throw BackendError.notFound
            case _ where status == 429 || (status == 403 && envelope?.isRateLimit == true) || [500, 502, 503, 504].contains(status):
                let retryAfter = response.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
                    ?? envelope?.retryAfter(now: Date())
                guard attempt < gmail.maxRetries, gmail.repeatable || status < 500, (retryAfter ?? 0) <= Self.maxRetryWait else {
                    if status >= 500 { throw BackendError.server(status: status, message: message) }
                    throw BackendError.rateLimited(retryAfter: retryAfter)
                }
                let backoff = min(32, pow(2, Double(attempt))) + Double.random(in: 0..<1)
                attempt += 1
                let pause = retryAfter ?? backoff
                GmailLog.event("retry \(attempt)/\(gmail.maxRetries) of \(gmail.method) \(gmail.path) in \(Int(pause.rounded(.up))) s")
                try await sleep(pause)
            default:
                throw BackendError.server(status: status, message: message)
            }
        }
    }

    /// Dropped connections after which it is unknown whether the server performed the request.
    private static let ambiguousFailures: Set<URLError.Code> = [.timedOut, .networkConnectionLost, .badServerResponse]

    /// A parallel map with a limited number of simultaneous tasks; the results are in input order.
    func concurrentMap<Input: Sendable, Output: Sendable>(
        _ inputs: [Input], _ transform: @escaping @Sendable (Input) async throws -> Output
    ) async throws -> [Output] {
        try await withThrowingTaskGroup(of: (Int, Output).self) { group in
            var results = [Output?](repeating: nil, count: inputs.count)
            var next = 0
            func enqueue() {
                guard next < inputs.count else { return }
                let index = next
                let input = inputs[index]
                group.addTask { (index, try await transform(input)) }
                next += 1
            }
            for _ in 0..<min(Self.maxConcurrency, inputs.count) { enqueue() }
            while let (index, output) = try await group.next() {
                results[index] = output
                enqueue()
            }
            return results.map { $0! }
        }
    }
}

struct GmailRequest: Sendable {
    var method = "GET"
    /// Relative to users/me/.
    var path: String
    var query: [(String, String)] = []
    var body: Data?
    var contentType = "application/json"
    /// The /upload address: the message is sent as is, without base64url inside JSON.
    var isUpload = false
    var cost: Int
    /// An action the user is waiting for: may use the reserved quota.
    var interactive = false
    /// Nobody is waiting for it and nothing depends on it: takes only the quota that synchronization leaves.
    var isAhead = false
    var maxRetries = GmailBackend.maxRetries
    /// The user can sign in without the permission this request needs: a refusal is `FilterError.accessNotGranted`.
    var needsOwnScope = false
    /// false means a retry would create a second message or draft, so we don't retry after 5xx.
    var repeatable = true
}
