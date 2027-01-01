import AppKit

struct ProjectDraft: Encodable, Equatable, Sendable {
    var name = ""
    var workspace = ""
    var repo = ""
    var jiraProjectKey = ""
    var ide = ""
    var ideCmd = ""
    var ideTarget = ""
    var worktreeSetup = ""
    var worktreeInclude = ""
    var forwardWebhooks = true
    var issuesEnabled = true
    var boardEnabled = false
    /// A new project's folder that is no git repository is made one, its files in a first commit.
    var initGit = false
    /// A new project's folder, `workspace`, is made: always a git repository with a first commit.
    var createFolder = false
    /// A new project's folder, `workspace`, is cloned from this repository (`owner/repo`, or its address).
    var cloneRepo = ""

    /// The SF Symbol the sidebar draws the project with; empty is `defaultIcon`.
    var icon = ""

    /// What a project with no icon of its own is drawn with: the sidebar's folder, a drawn mark
    /// (`SidebarIcons`), not an SF Symbol.
    static let defaultIcon = "folderClosed"

    init(_ project: Project? = nil) {
        guard let project else { return }
        name = project.name; workspace = project.workspace; repo = project.repo
        jiraProjectKey = project.jiraProjectKey ?? ""; issuesEnabled = project.issuesEnabled ?? true
        boardEnabled = project.boardEnabled ?? false
        ide = project.ide ?? ""; ideCmd = project.ideCmd ?? ""; ideTarget = project.ideTarget ?? ""
        worktreeSetup = project.worktreeSetup ?? ""; worktreeInclude = project.worktreeInclude ?? ""
        forwardWebhooks = project.forwardWebhooks ?? true
        icon = project.icon ?? ""
    }
    var validationError: String? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return String(localized: "Enter a project name.") }
        if !workspace.isEmpty && !workspace.hasPrefix("/") { return String(localized: "Choose an absolute workspace folder path.") }
        if ideTarget.hasPrefix("/") || ideTarget.split(separator: "/").contains("..") { return String(localized: "The IDE target must be a relative path inside the workspace.") }
        return nil
    }
}

protocol ProjectService: Sendable {
    func load(_ id: String) async throws -> Project
    func save(_ draft: ProjectDraft, id: String?) async throws -> Project
    func delete(_ id: String) async throws
    func detectRepository(_ path: String) async throws -> String
    /// What git records for `rel` in `workspace`, which is what a new worktree checks out.
    func trackedFile(workspace: String, rel: String) async throws -> TrackedFile?
    /// The checkout's GitHub repo and a best guess at its IDE ("" when there is no guess).
    func detect(_ path: String) async throws -> DetectedWorkspace
}

struct DetectedWorkspace: Codable, Equatable, Sendable {
    let repo: String
    let ide: String
    /// Whether the folder is a git repository; nil when the backend did not say.
    var git: Bool? = nil
}

struct TrackedFile: Decodable, Equatable, Sendable {
    let tracked: Bool
    let executable: Bool
}

extension ProjectService {
    /// Unknown by default: the setup script pick then goes by the file as it is on disk.
    func trackedFile(workspace: String, rel: String) async throws -> TrackedFile? { nil }
    /// No IDE guess by default: only the repo.
    func detect(_ path: String) async throws -> DetectedWorkspace {
        DetectedWorkspace(repo: try await detectRepository(path), ide: "")
    }
}

struct APIProjectService: ProjectService {
    let api: APIClient
    func load(_ id: String) async throws -> Project { try await api.get(Routes.project(id)) }
    func trackedFile(workspace: String, rel: String) async throws -> TrackedFile? {
        try await api.get(APIClient.query(Routes.GIT_TRACKED, ["path": workspace, "rel": rel]))
    }
    func save(_ draft: ProjectDraft, id: String?) async throws -> Project {
        // A clone takes as long as the repository is large.
        try await api.request(id.map(Routes.project) ?? Routes.PROJECTS, method: id == nil ? "POST" : "PUT", body: draft,
                              timeout: draft.cloneRepo.isEmpty ? 120 : 30 * 60)
    }
    func delete(_ id: String) async throws {
        let _: OperationOK = try await api.request(Routes.project(id), method: "DELETE", body: [String: String]())
    }
    func detectRepository(_ path: String) async throws -> String { try await detect(path).repo }
    func detect(_ path: String) async throws -> DetectedWorkspace {
        try await api.get(APIClient.query(Routes.DETECT_REPO, ["path": path]), timeout: 30)
    }
}

extension Project {
    var hasGitHub: Bool { !repo.isEmpty }
    /// A Jira project key: what the sprint board and ticket matching go by (`JiraKeys`).
    var hasJira: Bool { !JiraKeys.parse(jiraProjectKey).isEmpty }
    /// Whether the project page offers its Board tab: switched on, and a Jira key to draw it from.
    var showsBoard: Bool { hasJira && boardEnabled == true }
}

struct IDEChoice: Identifiable {
    let id: String
    let title: String
    /// Editors a project can still open in but the picker no longer offers: the AI editors.
    /// A project already set to one keeps it and shows it.
    static let retired: Set<String> = ["cursor", "windsurf"]
    static let all: [Self] = [.init(id: "", title: String(localized: "None"))]
        + ExternalTool.editors.filter { !retired.contains($0.id) }.map { .init(id: $0.id, title: $0.name) }
        + [.init(id: "custom", title: String(localized: "Custom"))]
    /// The picker's choices, plus the project's current IDE when the picker no longer offers it.
    static func choices(keeping current: String) -> [Self] {
        guard !all.contains(where: { $0.id == current }) else { return all }
        let title = ExternalTool.editors.first { $0.id == current }?.name ?? current
        return all + [.init(id: current, title: title)]
    }
}

extension Project {
    /// The project's chosen SF Symbol, or `ProjectDraft.defaultIcon` when none is chosen or this
    /// macOS has no symbol by that name, as one chosen on a newer macOS may not be.
    var symbol: String { Self.symbol(for: icon) }

    static func symbol(for icon: String?) -> String {
        guard let icon, !icon.isEmpty, NSImage(systemSymbolName: icon, accessibilityDescription: nil) != nil else {
            return ProjectDraft.defaultIcon
        }
        return icon
    }
}
