import AppKit

/// The chat view the Mac and the iPhone share, drawn by Rune (`crates/cascade-chat-view`, its C functions in `mac/lib.rs`):
/// a library in the app, loaded behind the launch or when the first chat is shown. The Mac's Changes diff
/// (`DiffPage`), an open pull request (`PullRequestPage`) and the file editor (`EditorPage`) are in it too.
@MainActor final class ChatViewLibrary {
    static let shared = ChatViewLibrary()
    typealias Bytes = UnsafePointer<UInt8>

    let create: @convention(c) () -> UInt32
    let frame: @convention(c) (UInt32, UnsafeMutableRawPointer, Float, Float, Float, Float) -> Bool
    let pointer: @convention(c) (UInt32, UInt8, Float, Float, Float, Float) -> Void
    let detach: @convention(c) (UInt32) -> Void
    let close: @convention(c) (UInt32) -> Void
    let folder: @convention(c) (UInt32, Bytes?, Int) -> Void
    let look: @convention(c) (UInt32, Bool, UInt32, Float) -> Void
    let cover: @convention(c) (UInt32, Float, Float) -> Void
    let end: @convention(c) (UInt32) -> Void
    let land: @convention(c) (UInt32) -> Void
    let hold: @convention(c) (UInt32) -> Void
    let older: @convention(c) (UInt32, UInt8) -> Void
    let copy: @convention(c) (UInt32, Bool) -> Bool
    let show: @convention(c) (UInt32, UnsafeMutableRawPointer, Bool) -> Void
    let diffOpen: @convention(c) (Bool, UInt32) -> UInt32
    let diffShow: @convention(c) (UInt32, UnsafeMutableRawPointer) -> Void
    let diffLook: @convention(c) (UInt32, Bool, UInt32, Float, Bytes?, Int) -> Void
    let diffReveal: @convention(c) (UInt32, Bool, UInt32) -> Void
    let reviewOpen: @convention(c) (Bool, Bytes?, Int) -> UInt32
    let caret: @convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Void
    let reviewFiles: @convention(c) (UInt32, Float, Float, Bytes?, Int) -> Bool
    let reviewLoad: @convention(c) (UInt32) -> Void
    let reviewTab: @convention(c) (UInt32, _ summary: Bool, _ visit: Bool) -> Void
    let reviewReply: @convention(c) (UInt32, UInt64, Bool, Bytes?, Int) -> Void
    let reviewPicture: @convention(c) (UInt32, Bytes?, Int, Bytes?, Int) -> Void
    let reviewLook: @convention(c) (UInt32, Bool, Bytes?, Int) -> Void
    let reviewGo: @convention(c) (UInt32, Bytes?, Int) -> Void
    let reviewKey: @convention(c) (UInt32, Bytes?, Int) -> Void
    let cursor: @convention(c) (UInt32) -> UInt8
    let editorOpen: @convention(c) (Bytes?, Int, _ path: Bytes?, Int, _ readOnly: Bool, _ look: Bytes?, Int) -> UInt32
    let editorLook: @convention(c) (UInt32, Bytes?, Int) -> Void
    let editorText: @convention(c) (UInt32, _ submit: Bool, UnsafeMutableRawPointer, @convention(c) (UnsafeMutableRawPointer?, Bytes?, Int) -> Void) -> Void
    let editorVersion: @convention(c) (UInt32) -> UInt64
    let editorDirty: @convention(c) (UInt32) -> Bool
    let editorSaved: @convention(c) (UInt32, UInt64) -> Bool
    let editorFreeze: @convention(c) (UInt32, Bool) -> Void
    let editorWritable: @convention(c) (UInt32) -> Bool
    let editorGo: @convention(c) (UInt32, UInt32, UInt32) -> Void
    let editorFocus: @convention(c) (UInt32, Bool, _ front: Bool) -> Void
    let editorKey: @convention(c) (UInt32, Bytes?, Int) -> Void
    let editorSelection: @convention(c) (UInt32, UnsafeMutablePointer<Int>) -> Void
    let editorSelect: @convention(c) (UInt32, Int, Int) -> Void
    let editorReveal: @convention(c) (UInt32, Int, Int) -> Void
    let editorMark: @convention(c) (UInt32, UnsafePointer<Int>?, Int) -> Void
    let editorReplace: @convention(c) (UInt32, Bytes?, Int) -> Void
    let editorPlace: @convention(c) (UInt32, Int, Int, UnsafeMutablePointer<Float>) -> Bool
    let editorCompare: @convention(c) (UInt32, Bytes?, Int, Bool) -> Void
    let editorStep: @convention(c) (UInt32, Bool) -> UInt32
    let editorRevert: @convention(c) (UInt32, UInt32, UInt32) -> Bool

    private init?() {
        guard let library = ChatLibrary.shared else { return nil }
        let names = ["start", "create", "frame", "pointer", "detach", "close", "caret", "review_files", "folder", "look", "cover", "end", "land", "hold", "older", "copy", "show", "diff_open", "diff_show", "diff_look", "diff_reveal",
                     "review_open", "review_load", "review_tab", "review_reply", "review_picture", "review_look", "review_go", "review_key",
                     "cursor", "editor_open", "editor_look", "editor_text", "editor_version", "editor_dirty", "editor_saved", "editor_freeze", "editor_writable", "editor_go", "editor_focus",
                     "editor_key", "editor_selection", "editor_select", "editor_reveal", "editor_mark", "editor_replace", "editor_place",
                     "editor_compare", "editor_step", "editor_revert"]
        let found = names.compactMap { name in library.symbol(name).map { (name, $0) } }
        guard found.count == names.count else { return nil }
        let functions = Dictionary(uniqueKeysWithValues: found)
        func function<T>(_ name: String, _: T.Type = T.self) -> T { unsafeBitCast(functions[name]!, to: T.self) }
        create = function("create"); frame = function("frame"); pointer = function("pointer"); detach = function("detach")
        close = function("close"); reviewFiles = function("review_files"); caret = function("caret")
        folder = function("folder"); look = function("look"); cover = function("cover"); end = function("end"); land = function("land"); hold = function("hold"); older = function("older"); copy = function("copy")
        show = function("show")
        diffOpen = function("diff_open"); diffShow = function("diff_show"); diffLook = function("diff_look"); diffReveal = function("diff_reveal")
        reviewOpen = function("review_open"); reviewLoad = function("review_load"); reviewTab = function("review_tab"); reviewReply = function("review_reply"); reviewPicture = function("review_picture")
        reviewLook = function("review_look"); reviewGo = function("review_go"); reviewKey = function("review_key")
        cursor = function("cursor"); editorOpen = function("editor_open"); editorLook = function("editor_look"); editorText = function("editor_text"); editorVersion = function("editor_version")
        editorDirty = function("editor_dirty"); editorSaved = function("editor_saved"); editorFreeze = function("editor_freeze"); editorWritable = function("editor_writable")
        editorGo = function("editor_go"); editorFocus = function("editor_focus"); editorKey = function("editor_key"); editorSelection = function("editor_selection")
        editorSelect = function("editor_select"); editorReveal = function("editor_reveal"); editorMark = function("editor_mark"); editorReplace = function("editor_replace"); editorPlace = function("editor_place")
        editorCompare = function("editor_compare"); editorStep = function("editor_step"); editorRevert = function("editor_revert")
        let start: @convention(c) (@convention(c) (UInt32, UInt8, Bytes?, Int) -> Void) -> Void = function("start")
        start { id, what, bytes, count in
            let said = String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
            // The view is still at work: it is answered after.
            DispatchQueue.main.async { SharedView.told(id, what, said) }
        }
    }
}

/// What the Edit menu asks of a view that is written in, and the key each stands for.
enum EditCommand: String, CaseIterable {
    case undo = "cmd-z", redo = "cmd-shift-z", cut = "cmd-x", copy = "cmd-c", paste = "cmd-v", selectAll = "cmd-a"
    var key: String { rawValue }
}

/// A Rust view in the app: a chat's conversation (`ChatTranscript`), the changes (`DiffPage`), a pull request
/// (`PullRequestPage`) or a file (`EditorPage`). Its model has it; a view only attaches it (`ChatSurface`).
@MainActor class SharedView {
    private struct Weak { weak var shared: SharedView? }
    private static var open: [UInt32: Weak] = [:]

    /// Its view, once it has been made.
    private(set) var view: NSView?
    /// It has been given something to show.
    fileprivate(set) var ready = false
    /// The view is there now, or has something to show.
    var onPlace: () -> Void = {}
    /// What it shows is drawn as it stays, once it is on screen.
    var drawn: Bool { ready }
    /// It is on screen with what it shows, or no longer.
    var onSight: (Bool) -> Void = { _ in }
    let library: ChatViewLibrary?
    private(set) var id: UInt32 = 0
    private(set) var dark: Bool
    private(set) var surface: UInt32

    init(review: Bool = false, canvas: RuneCanvas.Type = RuneCanvas.self, make: (ChatViewLibrary, Bool, UInt32) -> UInt32) {
        library = ChatViewLibrary.shared
        dark = NSApplication.shared.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        surface = dark ? 0 : 0xffffff
        guard let library else { return }
        id = make(library, dark, surface)
        guard id != 0 else { return }
        Self.open[id] = Weak(shared: self)
        let canvas = canvas.init(id: id, library: library, review: review)
        view = canvas
        paint()
        opened()
    }

    /// The view is there: what waited for it is given to it.
    func opened() {}
    /// Its colours changed, or it is there to take them.
    func paint() {}
    /// What the reader did in it (`mac/lib.rs`, `Told`).
    func told(_ what: UInt8, _ said: String) {}

    fileprivate static func told(_ id: UInt32, _ what: UInt8, _ said: String) {
        guard let shared = open[id]?.shared else { return }
        if what == 7 { (shared.view as? RuneCanvas)?.refresh(); return }
        if what == 10, let delay = Double(said) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak shared] in (shared?.view as? RuneCanvas)?.refresh() }
            return
        }
        guard what == 4 else { return shared.told(what, said) }
        pasteboard.clearContents()
        pasteboard.setString(said, forType: .string)
    }
    /// Where what is copied goes; a test has one of its own.
    static var pasteboard = NSPasteboard.general

    func shown() { if !ready { ready = true; onPlace() } }

    func setLook(dark: Bool, surface: String?) {
        let color = surface.flatMap { UInt32($0.dropFirst(), radix: 16) } ?? (dark ? 0 : 0xffffff)
        guard dark != self.dark || color != self.surface else { return }
        self.dark = dark; self.surface = color
        paint()
    }

    /// Edit → Copy, with the keyboard in it.
    var hasSelection: Bool { view != nil && library?.copy(id, false) == true }
    @discardableResult func copySelection() -> Bool { view != nil && library?.copy(id, true) == true }

    /// Does an Edit menu's command where the keyboard is; false in a view nothing is written in, which only copies.
    func edit(_ command: EditCommand) -> Bool { false }
    /// Whether it can be written in.
    var isEditable: Bool { false }

    /// The view is in another window, or its window was covered, shown, made key or moved to another screen.
    func hostChanged() { (view as? RuneCanvas)?.refresh() }

    /// Hidden surfaces detach from Metal while retaining their state.
    func sightChanged() {
        guard let view else { return }
        // `isHiddenOrHasHiddenAncestor` says no of a view being taken out of a hidden page, still in its window.
        let hidden = sequence(first: view, next: \.superview).filter(\.isHidden)
        // Not before it has its size: what is drawn then is empty.
        let seen = view.window != nil && hidden.isEmpty && !view.bounds.isEmpty
        // A column folded for the pane beside it is no other page.
        if view.window == nil || hidden.contains(where: { !($0.superview is NSSplitView) }) { left = true }
        if seen, left { left = false; cameIntoSight() }
        (view as? RuneCanvas)?.setVisible(seen)
        self.seen = seen
        onSight(seen && drawn)
    }
    private(set) var seen = false
    private var left = false
    /// It is about to be drawn, having been left for another page.
    func cameIntoSight() {}

    func close() {
        end()
        onPlace = {}
        onSight = { _ in }
    }
    private func end() {
        guard id != 0 else { return }
        (view as? RuneCanvas)?.setVisible(false)
        view?.removeFromSuperview()
        view = nil
        SharedView.open[id] = nil
        library?.close(id)
        id = 0
    }
    isolated deinit { end() }
}
