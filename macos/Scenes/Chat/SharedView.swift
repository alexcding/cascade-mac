import AppKit

/// The chat view the Mac and the iPhone share, drawn by GPUI (`crates/cascade-chat-view`, its C functions in `mac/lib.rs`):
/// a library in the app, loaded behind the launch or when the first chat is shown. The Mac's Changes diff
/// (`DiffPage`) and an open pull request (`PullRequestPage`) are in it too.
@MainActor final class ChatViewLibrary {
    static let shared = ChatViewLibrary()
    typealias Bytes = UnsafePointer<UInt8>

    typealias Open = @convention(c) (Bool, UInt32, UnsafeMutableRawPointer?, @convention(c) (UInt32, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void) -> UInt32

    let open: Open
    let close: @convention(c) (UInt32) -> Void
    let moved: @convention(c) (UnsafeMutableRawPointer) -> Void
    let seen: @convention(c) (UnsafeMutableRawPointer, Bool) -> Void
    let folder: @convention(c) (UInt32, Bytes?, Int) -> Void
    let look: @convention(c) (UInt32, Bool, UInt32, Float) -> Void
    let cover: @convention(c) (UInt32, Float, Float) -> Void
    let end: @convention(c) (UInt32) -> Void
    let land: @convention(c) (UInt32) -> Void
    let hold: @convention(c) (UInt32) -> Void
    let copy: @convention(c) (UInt32, Bool) -> Bool
    let show: @convention(c) (UInt32, UnsafeMutableRawPointer, Bool) -> Void
    let speaking: @convention(c) (UInt32, Bytes?, Int, Bool) -> Void
    let diffOpen: Open
    let diffShow: @convention(c) (UInt32, UnsafeMutableRawPointer) -> Void
    let diffLook: @convention(c) (UInt32, Bool, UInt32, Float, Bytes?, Int) -> Void
    let diffReveal: @convention(c) (UInt32, Bool, UInt32) -> Void
    let reviewOpen: @convention(c) (Bool, Bytes?, Int, UnsafeMutableRawPointer?, @convention(c) (UInt32, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void) -> UInt32
    let reviewLoad: @convention(c) (UInt32) -> Void
    let reviewTab: @convention(c) (UInt32, _ summary: Bool, _ visit: Bool) -> Void
    let reviewReply: @convention(c) (UInt32, UInt64, Bool, Bytes?, Int) -> Void
    let reviewPicture: @convention(c) (UInt32, Bytes?, Int, Bytes?, Int) -> Void
    let reviewLook: @convention(c) (UInt32, Bool, Bytes?, Int) -> Void
    let reviewGo: @convention(c) (UInt32, Bytes?, Int) -> Void
    let reviewKey: @convention(c) (UInt32, Bytes?, Int) -> Void

    private init?() {
        guard let library = ChatLibrary.shared else { return nil }
        let names = ["start", "open", "close", "moved", "seen", "folder", "look", "cover", "end", "land", "hold", "copy", "show", "speaking", "diff_open", "diff_show", "diff_look", "diff_reveal",
                     "review_open", "review_load", "review_tab", "review_reply", "review_picture", "review_look", "review_go", "review_key"]
        let found = names.compactMap { name in library.symbol(name).map { (name, $0) } }
        guard found.count == names.count else { return nil }
        let functions = Dictionary(uniqueKeysWithValues: found)
        func function<T>(_ name: String, _: T.Type = T.self) -> T { unsafeBitCast(functions[name]!, to: T.self) }
        open = function("open"); close = function("close"); moved = function("moved"); seen = function("seen")
        folder = function("folder"); look = function("look"); cover = function("cover"); end = function("end"); land = function("land"); hold = function("hold"); copy = function("copy")
        show = function("show"); speaking = function("speaking")
        diffOpen = function("diff_open"); diffShow = function("diff_show"); diffLook = function("diff_look"); diffReveal = function("diff_reveal")
        reviewOpen = function("review_open"); reviewLoad = function("review_load"); reviewTab = function("review_tab"); reviewReply = function("review_reply"); reviewPicture = function("review_picture")
        reviewLook = function("review_look"); reviewGo = function("review_go"); reviewKey = function("review_key")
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

/// A view GPUI draws in the app: a chat's conversation (`ChatTranscript`), the changes (`DiffPage`) or a pull request
/// (`PullRequestPage`). Its model has it; a view only attaches it (`ChatSurface`).
@MainActor class SharedView {
    private struct Weak { weak var shared: SharedView? }
    private static var open: [UInt32: Weak] = [:]

    /// Its view, once GPUI has made it.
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

    /// Without the library, in a test that has none, it takes what it is given and draws nothing.
    init(_ make: (ChatViewLibrary) -> (Bool, UInt32, UnsafeMutableRawPointer?, @convention(c) (UInt32, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void) -> UInt32) {
        library = ChatViewLibrary.shared
        dark = NSApplication.shared.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        surface = dark ? 0 : 0xffffff
        guard let library else { return }
        id = make(library)(dark, surface, nil) { id, _, view in
            MainActor.assumeIsolated {
                guard let shared = SharedView.open[id]?.shared else { return }
                let view = view.map { Unmanaged<NSView>.fromOpaque($0).takeUnretainedValue() }
                // GPUI is still at work: what waited goes to it after.
                DispatchQueue.main.async { shared.made(view) }
            }
        }
        Self.open[id] = Weak(shared: self)
    }

    private func made(_ view: NSView?) {
        guard id != 0, let view else { return }
        view.removeFromSuperview()
        view.autoresizingMask = []
        self.view = view
        paint()
        opened()
        onPlace()
    }

    /// The view is there: what waited for it is given to it.
    func opened() {}
    /// Its colours changed, or it is there to take them.
    func paint() {}
    /// What the reader did in it (`mac/lib.rs`, `Told`).
    func told(_ what: UInt8, _ said: String) {}

    fileprivate static func told(_ id: UInt32, _ what: UInt8, _ said: String) {
        guard let shared = open[id]?.shared else { return }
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
    func hostChanged() {
        guard let view else { return }
        library?.moved(Unmanaged.passUnretained(view).toOpaque())
    }

    /// The view may have gone out of sight or come back, by itself or with what it is in. Out of sight it pays for none
    /// of its three frames, each 23 MB on a large window; back, it is drawn at once, so it is never on screen empty.
    func sightChanged() {
        guard let view else { return }
        // `isHiddenOrHasHiddenAncestor` says no of a view being taken out of a hidden page, still in its window.
        let hidden = sequence(first: view, next: \.superview).filter(\.isHidden)
        // Not before it has its size: what is drawn then is empty.
        let seen = view.window != nil && hidden.isEmpty && !view.bounds.isEmpty
        // A column folded for the pane beside it is no other page.
        if view.window == nil || hidden.contains(where: { !($0.superview is NSSplitView) }) { left = true }
        if seen, left { left = false; cameIntoSight() }
        library?.seen(Unmanaged.passUnretained(view).toOpaque(), seen)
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
        if let view {
            // Its frames go now, and not whenever AppKit lets go of its layer.
            library?.seen(Unmanaged.passUnretained(view).toOpaque(), false)
            view.removeFromSuperview()
        }
        view = nil
        SharedView.open[id] = nil
        library?.close(id)
        id = 0
    }
    /// One nobody closed goes too: GPUI holds its window until it is told.
    isolated deinit { end() }
}
