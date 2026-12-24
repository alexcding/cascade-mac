import Foundation
import Observation

/// A folder of a paired Mac's and those in it, as its app lists them (`RemoteCommand` `folders`).
struct RemoteFolders: Codable, Equatable, Sendable {
    let path: String
    /// The folder it is in; nil at the top.
    var parent: String?
    let home: String
    /// The names of the folders in it, hidden ones and packages left out.
    let folders: [String]

    /// Reads `path` on this Mac, for a paired one: off the main actor, as a folder can be slow to list.
    @concurrent static func read(_ path: String) async throws -> Self {
        let folder = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
        // A link is listed as the folder it leads to, and keeps its own path.
        let inside = try FileManager.default.contentsOfDirectory(
            at: folder.resolvingSymlinksInPath(), includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey], options: .skipsHiddenFiles)
        let names = inside.filter {
            // A link to a folder is one too.
            let values = try? $0.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            return values?.isDirectory == true && values?.isPackage != true
        }.map(\.lastPathComponent)
        return .init(path: folder.path, parent: folder.path == "/" ? nil : folder.deletingLastPathComponent().path,
                     home: NSHomeDirectory(), folders: names.sorted { $0.localizedStandardCompare($1) == .orderedAscending })
    }
}

/// A paired Mac's projects as New Project asks for them: read, made and stored there by its app, as its
/// own New Project does (`AppViewModel.performRemoteCommand`).
struct RemoteProjectService: ProjectService {
    let macName: String
    let perform: @Sendable (RemoteCommand) async throws -> JSONValue

    func folders(_ path: String?) async throws -> RemoteFolders {
        try await ask("folders", path.map { ["path": .string($0)] } ?? [:]).decode()
    }
    func detect(_ path: String) async throws -> DetectedWorkspace { try await ask("detect", ["path": .string(path)]).decode() }
    func detectRepository(_ path: String) async throws -> String { try await detect(path).repo }
    func save(_ draft: ProjectDraft, id: String?) async throws -> Project {
        guard id == nil else { throw unsupported }
        return try await ask("create-project", (JSONValue.from(draft).object ?? [:]).filter { Self.fields.contains($0.key) }).decode()
    }
    /// What New Project asks for, and all of a draft that Mac takes from here: no command it would run, a worktree
    /// setup script or a custom IDE's.
    static let fields: Set<String> = ["name", "icon", "workspace", "createFolder", "initGit", "repo", "jiraProjectKey", "ide",
                                      "forwardWebhooks", "issuesEnabled", "boardEnabled"]
    // Its projects are only made from here: their settings are that Mac's.
    func load(_ id: String) async throws -> Project { throw unsupported }
    func delete(_ id: String) async throws { throw unsupported }

    private var unsupported: BackendError { .operation(String(localized: "Change this project on \(macName).")) }
    /// What an older Cascade answers to an op it does not know (`remote/commands.rs`).
    static let refused = "Not something a paired Mac may ask"
    private func ask(_ op: String, _ args: [String: JSONValue]) async throws -> JSONValue {
        do { return try await perform(RemoteCommand(op: op, args: args)) } catch BackendError.operation(Self.refused) {
            throw BackendError.operation(String(localized: "Update Cascade on \(macName) to create projects there."))
        }
    }
}

/// New Project's folders when it is made on a paired Mac: where one is offered, and the browser its
/// Choose… buttons open, since the system's panel shows only this Mac's.
@MainActor @Observable final class RemoteFolderPicker {
    let service: RemoteProjectService
    private(set) var home = ""
    /// Shown over the sheet while a folder is chosen.
    private(set) var browser: RemoteFolderBrowser?
    @ObservationIgnored private var answer: CheckedContinuation<String?, Never>?

    var macName: String { service.macName }
    init(service: RemoteProjectService) { self.service = service }

    /// Where that Mac offers a new project's folder.
    func offered() async throws -> String {
        let folders = try await service.folders(nil)
        home = folders.home
        return folders.path
    }
    /// `~` is that Mac's home, not this one's.
    func expand(_ path: String) -> String {
        guard !home.isEmpty, path == "~" || path.hasPrefix("~/") else { return path }
        return home + path.dropFirst()
    }
    func abbreviate(_ path: String) -> String {
        guard !home.isEmpty, path == home || path.hasPrefix(home + "/") else { return path }
        return "~" + path.dropFirst(home.count)
    }

    func choose(from path: String) async -> String? {
        finish(nil)
        browser = RemoteFolderBrowser(service: service, path: path.isEmpty ? nil : expand(path))
        return await withCheckedContinuation { answer = $0 }
    }
    /// The folder chosen, or nil once the browser is closed without one.
    func finish(_ path: String?) {
        if let home = browser?.shown?.home { self.home = home }
        browser = nil
        let answer = answer
        self.answer = nil
        answer?.resume(returning: path)
    }
}

/// A paired Mac's folders, one at a time.
@MainActor @Observable final class RemoteFolderBrowser: Identifiable {
    private let service: RemoteProjectService
    private(set) var shown: RemoteFolders?
    private(set) var loading = false
    private(set) var error: String?
    /// A folder in the one shown, by name.
    var selected: String?
    @ObservationIgnored private var asked: String?
    @ObservationIgnored private var generation = 0

    var macName: String { service.macName }
    init(service: RemoteProjectService, path: String?) { self.service = service; asked = path }

    /// The one selected, or the one shown.
    var chosen: String? { shown.map { folder in selected.map { path($0, in: folder) } ?? folder.path } }

    func start() async {
        await open(asked)
        // One typed that is not there: from where that Mac offers folders instead.
        if shown == nil, asked != nil { await open(nil) }
    }
    func enter(_ name: String) async { if let shown { await open(path(name, in: shown)) } }
    func up() async { if let parent = shown?.parent { await open(parent) } }

    private func open(_ path: String?) async {
        generation += 1
        let generation = generation
        loading = true; error = nil
        do {
            let folders = try await service.folders(path)
            guard generation == self.generation else { return }
            shown = folders; selected = nil
        } catch {
            guard generation == self.generation else { return }
            self.error = error.localizedDescription
        }
        loading = false
    }
    private func path(_ name: String, in folder: RemoteFolders) -> String { (folder.path as NSString).appendingPathComponent(name) }
}
