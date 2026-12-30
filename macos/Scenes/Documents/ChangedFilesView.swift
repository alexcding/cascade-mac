import AppKit
import Observation

/// A file the working changes touch, as the list beside the diff shows it. `index` is its place
/// among the diff page's files, or among the untracked files, which is how the page finds it.
struct ChangedFile: Equatable, Identifiable {
    enum Status: String { case modified, added, deleted, renamed, untracked }
    let path: String
    let status: Status
    let index: Int
    /// By path, not place: a list redrawn after a commit keeps its selection on the same file.
    var id: String { "\(status == .untracked ? "u" : "f"):\(path)" }
    var name: String { path.split(separator: "/").last.map(String.init) ?? path }

    /// A bound on what a message may carry, well past what the page draws; the page decides how
    /// many it lists.
    static let maxEntries = 1000

    /// The page's `files` message — the files it drew, then the untracked ones it listed — or nil for
    /// anything that is not one. An entry the list cannot show, a path the page could not read, is
    /// left out, and the rest keep their places.
    static func decode(files: Any?, untracked: Any?) -> [ChangedFile]? {
        guard let items = files as? [[String: Any]], items.count <= maxEntries,
              let paths = untracked as? [String], paths.count <= maxEntries else { return nil }
        let valid = { (path: String) in !path.isEmpty && path.utf8.count <= 4096 }
        let tracked = items.enumerated().compactMap { index, item -> ChangedFile? in
            guard let path = item["path"] as? String, valid(path),
                  let status = (item["status"] as? String).flatMap(Status.init), status != .untracked else { return nil }
            return .init(path: path, status: status, index: index)
        }
        let loose = paths.enumerated().compactMap { index, path in
            valid(path) ? ChangedFile(path: path, status: .untracked, index: index) : nil
        }
        return tracked + loose
    }
}

/// A folder or file of the list beside the diff (`FileTreeNode`).
typealias ChangedFileNode = FileTreeNode<ChangedFile>

extension FileTreeNode where File == ChangedFile {
    static func tree(_ files: [ChangedFile]) -> [ChangedFileNode] { tree(files, path: \.path, id: \.id) }
}

/// What the person did in the list: its filter, the file chosen and the folders closed.
@MainActor @Observable final class ChangedFilesTree {
    var query = ""
    var selection: String?
    var expansion = FileTreeExpansion(startsOpen: true)
}

/// The changed files beside the diff, in the tree of their folders, under a field that narrows
/// them: the same panel, rows and icons as the editor's worktree files (`FileTreePanel`). Each row
/// is its icon and name alone, with no counts or status letter, so the narrow column keeps its
/// width for names; a deleted file is struck through. Choosing one scrolls the diff to it;
/// choosing it again goes back to it.
@MainActor final class ChangedFilesSource: FileTreeSource {
    private let diff: DiffViewModel
    init(_ diff: DiffViewModel) { self.diff = diff }

    /// Sorted once for each list and filter: the panel asks several times over.
    private var sorted: (text: String, files: [ChangedFile], nodes: [ChangedFileNode])?
    private var nodes: [ChangedFileNode] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines), files = diff.changedFiles
        if let sorted, sorted.text == text, sorted.files == files { return sorted.nodes }
        let nodes = ChangedFileNode.tree(text.isEmpty ? files : files.filter { $0.path.localizedCaseInsensitiveContains(text) })
        sorted = (text, files, nodes)
        return nodes
    }
    var query: String { get { diff.tree.query } set { diff.tree.query = newValue } }
    var expansion: FileTreeExpansion { get { diff.tree.expansion } set { diff.tree.expansion = newValue } }
    var selection: String? { diff.tree.selection }
    var items: [FileTreeItem] { FileTreeItem.list(nodes) { $0.status == .deleted } }
    let empty = String(localized: "No changed files")
    let name = String(localized: "Changed files"), identifier = "changed-files"
    func submit() { ChangedFileNode.firstFile(nodes).map(diff.reveal) }
    func choose(_ id: String) {
        guard let file = diff.changedFiles.first(where: { $0.id == id }) else { return }
        diff.tree.selection = id
        diff.reveal(file)
    }
}
