import AppKit
import UniformTypeIdentifiers

/// A folder or file of a file tree, as the diff's changed files and the editor's worktree files
/// both list them. A folder holding one folder and nothing else shares its row, `Sources/App`, as
/// VS Code's compact folders do.
struct FileTreeNode<File>: Identifiable {
    let name: String
    /// A folder's path with a trailing slash, or the file's id.
    let id: String
    /// A file's path; nil for a folder.
    var path: String? = nil
    var children: [FileTreeNode]? = nil
    var file: File? = nil
    /// Every folder a shared row stands for, `Sources/` and `Sources/App/`: when the files change
    /// and the row splits or joins, a folder closed under one of those paths stays closed.
    var folders: [String] = []

    /// Folders first, then files, each in Finder's order.
    static func tree(_ files: [File], path: (File) -> String, id: (File) -> String) -> [FileTreeNode] {
        typealias Folder = FileTreeFolder<File>
        let root = Folder()
        for file in files {
            var folder = root
            for part in path(file).split(separator: "/").dropLast().map(String.init) {
                let next = folder.folders[part] ?? Folder()
                folder.folders[part] = next; folder = next
            }
            folder.files.append(file)
        }
        let ordered = { (a: String, b: String) in a.localizedStandardCompare(b) == .orderedAscending }
        func name(_ file: File) -> String { path(file).split(separator: "/").last.map(String.init) ?? path(file) }
        func nodes(_ folder: Folder, at prefix: String) -> [FileTreeNode] {
            let folders = folder.folders.keys.sorted(by: ordered).map { key -> FileTreeNode in
                var label = key, inner = folder.folders[key]!, full = prefix + key + "/", chain = [full]
                while inner.files.isEmpty, inner.folders.count == 1, let only = inner.folders.first {
                    label += "/" + only.key; full += only.key + "/"; inner = only.value; chain.append(full)
                }
                return FileTreeNode(name: label, id: full, children: nodes(inner, at: full), folders: chain)
            }
            let files = folder.files.sorted { ordered(name($0), name($1)) }
                .map { FileTreeNode(name: name($0), id: id($0), path: path($0), file: $0) }
            return folders + files
        }
        return nodes(root, at: "")
    }
}

extension FileTreeNode: Sendable where File: Sendable {}

extension FileTreeNode where File == String {
    /// A tree of paths, each its own id.
    static func tree(_ paths: [String]) -> [FileTreeNode] { tree(paths, path: { $0 }, id: { $0 }) }
}

/// A folder while a tree is being built: its folders by name, and its files.
private final class FileTreeFolder<File> {
    var folders: [String: FileTreeFolder] = [:]
    var files: [File] = []
}

/// Which folders of a tree are open. A tree that starts open keeps a folder open until it is closed
/// by hand; one that starts closed, shut until opened. While the filter holds text every folder
/// of a match is open, as the matches are few, unless closed by hand. A row that joins folders
/// follows all of them.
struct FileTreeExpansion: Equatable {
    let startsOpen: Bool
    /// The folders turned the other way from `startsOpen` by hand.
    private var turned: Set<String> = []
    private var closedWhileFiltering: Set<String> = []

    init(startsOpen: Bool) { self.startsOpen = startsOpen }

    func isOpen(_ folders: [String], filtering: Bool) -> Bool {
        if filtering { return !folders.contains(where: closedWhileFiltering.contains) }
        return startsOpen ? !folders.contains(where: turned.contains) : folders.allSatisfy(turned.contains)
    }

    mutating func set(_ folders: [String], open: Bool, filtering: Bool) {
        if filtering {
            if open { closedWhileFiltering.subtract(folders) } else { closedWhileFiltering.formUnion(folders) }
        } else if open == startsOpen {
            turned.subtract(folders)
        } else {
            turned.formUnion(folders)
        }
    }

    /// Opens the folders down to a file, so it can be seen where it is.
    mutating func reveal(_ path: String) {
        var folder = ""
        for part in path.split(separator: "/").dropLast() {
            folder += part + "/"
            set([folder], open: true, filtering: false)
        }
    }

    /// A new filter starts with every folder of its matches open.
    mutating func filterChanged() { closedWhileFiltering = [] }
}

/// A folder or file of a tree as Finder draws it, as a Git client's trees do: the icon macOS keeps
/// for its type, which needs no file on disk, so a deleted file has one too. Every file tree — the
/// worktree's and the diff's changed files — draws its rows with it. 16 pt; the image carries
/// every size and AppKit draws the sharpest.
@MainActor enum SystemFileIcon {
    /// A file's type by its extension; a file without one is plain data. An extension nothing claims
    /// still has a type, one the system makes up for it, and draws as a plain document.
    static func type(of name: String) -> UTType {
        let ext = (name as NSString).pathExtension
        return ext.isEmpty ? .data : UTType(filenameExtension: ext) ?? .data
    }

    /// One image per type: a tree draws its rows again on every keystroke in its filter, and the
    /// workspace hands out a new image each time it is asked.
    private static var icons: [UTType: NSImage] = [:]

    static func image(for type: UTType) -> NSImage {
        if let hit = icons[type] { return hit }
        let image = NSWorkspace.shared.icon(for: type)
        icons[type] = image
        return image
    }
}

extension FileTreeNode {
    /// The first file in the tree's order, folders first: what Return in the filter opens.
    static func firstFile(_ nodes: [FileTreeNode]) -> File? {
        for node in nodes {
            if let children = node.children { if let file = firstFile(children) { return file } } else if let file = node.file { return file }
        }
        return nil
    }
}
