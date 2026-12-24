import Foundation

/// A session for the backend to search: its agent, the worktree its transcript is kept for, and
/// the conversation when the app knows it.
struct ContentSearchSession: Encodable, Sendable {
    let id: String
    let cli: String
    let worktree: String
    var conversation: String?
}

struct ContentSearchRequest: Encodable, Sendable {
    let q: String
    let sessions: [ContentSearchSession]
    /// The chats the panel lists, so the backend's results are all ones it can show.
    let chats: [String]
}

/// What `POST /api/search` answers: the matching chats and sessions, best first, each with its
/// words in context.
struct ContentSearchResult: Decodable, Sendable {
    struct Hit: Decodable, Sendable {
        /// `chat` or `session`.
        let kind: String
        let id: String
        let snippet: String
    }
    var hits: [Hit] = []
}

struct LatestRequest: Encodable, Sendable {
    let sessions: [ContentSearchSession]
    let chats: [String]
}

/// What `POST /api/latest` answers: the last thing said in each, on one line. One nothing was said in
/// yet is left out.
struct LatestResult: Decodable, Sendable {
    struct Said: Decodable, Sendable {
        /// `chat` or `session`.
        let kind: String
        let id: String
        let text: String
        var at: String?
    }
    var latest: [Said] = []
}
