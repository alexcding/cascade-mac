import Foundation

struct TrayPR: Decodable, Identifiable, Equatable, Sendable {
    struct CI: Decodable, Equatable, Sendable {
        let status: String?
        let conclusion: String?
    }
    struct Author: Decodable, Equatable, Sendable { let login: String? }
    let url: String
    let repo: String
    let number: Int
    let title: String
    let state: String
    let category: String
    let awaitingMyReview: Bool?
    var reviewPending: Bool?
    var requestedAt: String? = nil
    let projectName: String?
    var projectId: String? = nil
    var headRefName: String? = nil
    var jiraKeys: [String]? = nil
    let ci: CI?
    var author: Author? = nil
    var id: String { "\(repo)#\(number)" }
    var pendingReview: Bool { state == "OPEN" && category == "review" && reviewPending == true }
    var webURL: URL? { safeWebURL(url) }
    var ciLabel: String {
        if ci?.status == "in_progress" { return String(localized: "CI running") }
        switch ci?.conclusion {
        case "success": return String(localized: "CI passed")
        case "failure": return String(localized: "CI failed")
        default: return String(localized: "No CI status")
        }
    }
}

func safeWebURL(_ value: String) -> URL? {
    guard let url = URL(string: value), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
          url.host != nil, url.user == nil, url.password == nil else { return nil }
    return url
}

/// What someone typed into an address field, as a web URL. A full http(s) URL passes through;
/// an address without a scheme (`example.com`, `www.example.com/path`, `localhost:3000`,
/// `192.168.1.5:8080`) gets `https://`, or `http://` for local hosts. Anything else, including
/// other schemes such as `file:` and `javascript:`, is not a web address.
func webAddress(_ input: String) -> URL? {
    let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
    if let url = safeWebURL(text) { return url }
    guard !text.isEmpty, !text.contains("://"), !text.contains(where: \.isWhitespace),
          let url = URL(string: "http://" + text), let host = url.host?.lowercased(), !host.isEmpty else { return nil }
    let ipv4 = host.split(separator: ".").count == 4 && host.allSatisfy { $0.isNumber || $0 == "." }
    let local = host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") || ipv4 || host.contains(":")
    // A bare word ("notes") is not an address; a scheme-shaped prefix ("javascript:x") parses as
    // host plus a non-numeric port and is rejected by URL itself.
    guard local || host.contains(".") else { return nil }
    return safeWebURL((local ? "http://" : "https://") + text)
}

public enum AppAppearance: String, CaseIterable, Identifiable, Sendable {
    case system = "auto", light, dark
    public var id: String { rawValue }
    var title: String {
        switch self {
        case .system: String(localized: "System")
        case .light: String(localized: "Light")
        case .dark: String(localized: "Dark")
        }
    }
}

struct GitHubProfile: Codable, Equatable, Sendable {
    let login: String
    let name: String?
    private let avatarURL: String?
    private let htmlURL: String?

    enum CodingKeys: String, CodingKey {
        case login, name, avatarURL = "avatar_url", htmlURL = "html_url"
    }

    var displayName: String {
        let title = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return title.isEmpty ? login : title
    }

    var avatar: URL? {
        guard let avatarURL, let url = safeWebURL(avatarURL), url.scheme == "https",
              url.host == "avatars.githubusercontent.com", url.port == nil else { return nil }
        return url.appending(queryItems: [URLQueryItem(name: "s", value: "80")])
    }

    var page: URL? {
        guard let htmlURL, let url = safeWebURL(htmlURL), url.scheme == "https", url.host == "github.com",
              url.port == nil, url.path == "/" + login else { return nil }
        return url
    }
}

struct UsageSnapshot: Decodable, Equatable, Sendable {
    struct Day: Decodable, Equatable, Sendable { let date: String; let tokens: Double; let cost: Double }
    struct Agent: Decodable, Equatable, Sendable {
        let tokens: Double
        let cost: Double
        /// The last 30 days, oldest first, today last.
        var history: [Day]? = nil
        var topModel: String? = nil
    }
    struct Window: Decodable, Equatable, Sendable {
        let usedPct: Double
        let resetsAt: String?
        let label: String?
        var remaining: Double { max(0, min(100, 100 - usedPct)) }
        func paceRemaining(duration: TimeInterval, now: Date) -> Double? {
            // A reset further off than the window is long means the window is not the length assumed
            // (Codex reports its weekly allowance as "session"), so there is no honest pace to draw.
            guard duration > 0, let resetsAt, let reset = backendTimestamp(resetsAt),
                  reset.timeIntervalSince(now) <= duration else { return nil }
            return max(0, min(100, reset.timeIntervalSince(now) / duration * 100))
        }
    }
    struct Limits: Decodable, Equatable, Sendable {
        let session: Window?
        let weekly: Window?
        let scoped: [Window]?
        var source: String? = nil
        var fromSessionLog: Bool { source == "sessionLog" }
    }
    /// One agent CLI's figures: its use, and its plan's allowance windows.
    struct AgentUsage: Decodable, Equatable, Sendable {
        var usage: Agent? = nil
        var limits: Limits? = nil
    }
    /// Each agent CLI's, under its id (`usage::empty` in the backend).
    var agents: [String: AgentUsage]? = nil
    let asOf: String?

    func usage(of cli: String) -> Agent? { agents?[cli]?.usage }
    func limits(of cli: String) -> Limits? { agents?[cli]?.limits }
}
