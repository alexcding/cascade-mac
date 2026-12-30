import Foundation

public enum BackendError: LocalizedError, Sendable {
    case configuration(String)
    case http(Int)
    case incompatible
    case startup(String)
    case oversizedEvent
    case operation(String)

    public var errorDescription: String? {
        switch self {
        case .configuration(let message), .startup(let message), .operation(let message): message
        case .http(let status): String(localized: "The backend returned HTTP \(status).")
        case .incompatible: String(localized: "This address is not a compatible Cascade backend.")
        case .oversizedEvent: String(localized: "The backend sent an oversized stream event.")
        }
    }
}

/// How `APIClient` reaches the backend: `URLSession` over loopback HTTP, or the
/// embedded backend's in-process dispatch (`EmbeddedTransport`). Both answer with
/// an `HTTPURLResponse`, so status and JSON handling are identical either way.
public protocol BackendTransport: Sendable {
    func perform(_ request: URLRequest) async throws -> (Data, URLResponse)
}
extension URLSession: BackendTransport {
    public func perform(_ request: URLRequest) async throws -> (Data, URLResponse) { try await data(for: request) }
}

public struct BackendHealth: Decodable, Sendable {
    public let service: String
    public let `protocol`: Int
    public let pid: Int32
    public let instanceId: String?
    public let runtime: String?

    public init(service: String, protocol: Int, pid: Int32, instanceId: String?, runtime: String? = nil) {
        self.service = service; self.protocol = `protocol`; self.pid = pid
        self.instanceId = instanceId; self.runtime = runtime
    }

    public func validate(instanceID: String? = nil) throws {
        guard service == "cascade", self.protocol == 1, runtime == nil || runtime == "rust",
              instanceID == nil || instanceId == instanceID else { throw BackendError.incompatible }
    }
}

public struct Project: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let repo: String
    public let color: String?
    public let workspace: String
    var ide: String? = nil
    var ideTarget: String? = nil
    var runScheme: String? = nil
    var runSim: String? = nil
    var jiraProjectKey: String? = nil
    var ideCmd: String? = nil
    /// Run in each new worktree after its files are copied; empty runs nothing.
    var worktreeSetup: String? = nil
    /// This project's files-to-copy patterns; empty uses the default in Settings → Worktrees.
    var worktreeInclude: String? = nil
    /// Whether pull request events on the repo are forwarded to automations, which puts a webhook on it.
    var forwardWebhooks: Bool? = nil
    /// Whether the repo's GitHub issues appear in the Tickets tab; nil (an older backend) reads as on.
    var issuesEnabled: Bool? = nil
    /// Whether the project page shows its Jira sprint board as a tab; nil (an older backend) reads as off.
    var boardEnabled: Bool? = nil
    /// The SF Symbol chosen for the project; empty or nil (an older backend) is the folder.
    var icon: String? = nil
}

// Actor isolation keeps response decoding off the UI actor. Only decoded snapshots
// cross into the store; network operations remain cancellable.
public actor APIClient {
    private struct Failure: Decodable { let error: String? }
    public let baseURL: URL
    private let transport: any BackendTransport

    public init(baseURL: URL, session: URLSession = .shared) throws {
        try self.init(baseURL: baseURL, transport: session)
    }

    public init(baseURL: URL, transport: any BackendTransport) throws {
        guard let parts = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              parts.scheme == "http", ["127.0.0.1", "localhost", "[::1]"].contains(parts.host ?? ""),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/" else {
            throw BackendError.configuration(String(localized: "The backend address must be a loopback HTTP origin."))
        }
        self.baseURL = baseURL
        self.transport = transport
    }

    public func get<T: Decodable & Sendable>(_ path: String, as type: T.Type = T.self, timeout: TimeInterval = 10) async throws -> T {
        var request = URLRequest(url: try url(path))
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        return try await decoded(transport.perform(request))
    }

    public func health() async throws -> BackendHealth {
        let value: BackendHealth = try await get(Routes.BACKEND_HEALTH)
        try value.validate()
        return value
    }

    func acknowledgeReview(repo: String, number: Int) async throws {
        struct Payload: Encodable, Sendable { let repo: String; let number: Int }
        try await send(Routes.PRS_VIEWED, method: "POST", body: Payload(repo: repo, number: number))
    }

    func answerPermission(id: String, decision: String) async throws {
        struct Payload: Encodable, Sendable { let id: String; let decision: String }
        try await send(Routes.AGENT_PERMISSION, method: "POST", body: Payload(id: id, decision: decision))
    }

    /// Offers what an agent asks in its terminal alone. How it ends comes as `agent-permission-done`.
    func offerPermission(id: String, runID: String, cli: String, prompt: ScreenPrompt) async throws {
        struct Payload: Encodable, Sendable { let id, runId, cli, tool, detail, reason: String }
        try await send(Routes.AGENT_PERMISSION_SCREEN, method: "POST",
                       body: Payload(id: id, runId: runID, cli: cli, tool: prompt.tool, detail: prompt.detail, reason: prompt.reason))
    }

    /// Answers a prompt with one of the choices it offered (`AgentPrompt`).
    func answerPermission(id: String, reply: AgentPromptReply) async throws {
        struct Payload: Encodable, Sendable { let id: String; let reply: AgentPromptReply }
        try await send(Routes.AGENT_PERMISSION, method: "POST", body: Payload(id: id, reply: reply))
    }

    /// Has the backend bring the agent hooks the person installed up to date. Each update, or a
    /// failed one, arrives as activity: a toast.
    func updateAgentHooks() async throws {
        struct Nothing: Encodable, Sendable {}
        try await send(Routes.AGENT_HOOKS, method: "POST", body: Nothing())
    }

    private func send<T: Encodable & Sendable>(_ path: String, method: String, body: T) async throws {
        let (_, response) = try await transport.perform(jsonRequest(path, method: method, body: JSONEncoder().encode(body), timeout: 10))
        try Self.validate(response)
    }

    func request<Response: Decodable & Sendable, Body: Encodable & Sendable>(
        _ path: String, method: String, body: Body, timeout: TimeInterval = 120
    ) async throws -> Response {
        try await decoded(transport.perform(jsonRequest(path, method: method, body: JSONEncoder().encode(body), timeout: timeout)))
    }

    private func jsonRequest(_ path: String, method: String, body: Data, timeout: TimeInterval) throws -> URLRequest {
        var request = URLRequest(url: try url(path))
        request.httpMethod = method; request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }

    /// The answer decoded, or the backend's own message for a failure that carries one.
    private func decoded<T: Decodable>(_ reply: (Data, URLResponse)) throws -> T {
        let (data, response) = reply
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode),
           let failure = try? JSONDecoder().decode(Failure.self, from: data), let message = failure.error {
            throw BackendError.operation(message)
        }
        try Self.validate(response)
        return try JSONDecoder().decode(T.self, from: data)
    }

    /// The chats and sessions whose conversations hold every word of `query`, each with the words
    /// in context: the sidebar's Search by content (`search.rs`).
    func searchContent(_ query: String, sessions: [ContentSearchSession], chats: [String]) async throws -> ContentSearchResult {
        try await request(Routes.SEARCH, method: "POST", body: ContentSearchRequest(q: query, sessions: sessions, chats: chats), timeout: 20)
    }

    /// What was last said in each session and chat, for their rows in the sidebar (`latest.rs`).
    func latest(sessions: [ContentSearchSession], chats: [String]) async throws -> LatestResult {
        try await request(Routes.LATEST, method: "POST", body: LatestRequest(sessions: sessions, chats: chats), timeout: 20)
    }

    /// A JSON body posted as it is, answered with the body and status as they came: for a route
    /// whose failures carry a body of their own (`/api/chat/rpc`'s `{error:{message, code}}`).
    func post(_ path: String, json body: Data, timeout: TimeInterval = 120) async throws -> (Data, Int) {
        let (data, response) = try await transport.perform(jsonRequest(path, method: "POST", body: body, timeout: timeout))
        guard let http = response as? HTTPURLResponse else { throw BackendError.incompatible }
        return (data, http.statusCode)
    }

    /// A JSON body posted to an RPC route (the chat's, the device page's), answered with the reply,
    /// or nil for one that is not JSON. A failure throws its message as a `ChatRPCError`:
    /// `{error:{message, code}}`, or a plain `{error:"…"}` from the router itself.
    func postRPC(_ path: String, _ body: JSONValue, timeout: TimeInterval = 120) async throws -> JSONValue? {
        let (data, status) = try await post(path, json: body.encoded(), timeout: timeout)
        let reply = try? JSONDecoder().decode(JSONValue.self, from: data)
        guard (200..<300).contains(status) else {
            if let error = reply?["error"] {
                if let message = error["message"]?.string { throw ChatRPCError(message: message, code: error["code"]?.string) }
                if let message = error.string { throw ChatRPCError(message: message) }
            }
            throw BackendError.http(status)
        }
        return reply
    }

    nonisolated static func query(_ path: String, _ values: [String: String]) -> String {
        var components = URLComponents()
        components.path = path
        components.queryItems = values.keys.sorted().map { URLQueryItem(name: $0, value: values[$0]) }
        // URLComponents leaves "+" as it is, and the backend reads a query's "+" as a space: a file
        // named `View+Extensions.swift` was asked for as `View Extensions.swift`, and not found.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.string ?? path
    }

    func url(_ path: String) throws -> URL {
        guard path.hasPrefix("/"), !path.hasPrefix("//"),
              let url = URL(string: baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + path)
        else { throw BackendError.configuration(String(localized: "Invalid backend route.")) }
        return url
    }

    static func validate(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw BackendError.incompatible }
        guard (200..<300).contains(http.statusCode) else { throw BackendError.http(http.statusCode) }
    }
}
