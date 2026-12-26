import AppKit

/// The chat view the Mac and the iPhone share, drawn by GPUI (`crates/cascade-chat-view`, its C functions in `mac/lib.rs`):
/// a library in the app, loaded when the first chat is shown.
@MainActor private final class ChatViewLibrary {
    static let shared = ChatViewLibrary()
    typealias Bytes = UnsafePointer<UInt8>

    let open: @convention(c) (Bool, UInt32, UnsafeMutableRawPointer?, @convention(c) (UInt32, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void) -> UInt32
    let close: @convention(c) (UInt32) -> Void
    let moved: @convention(c) (UnsafeMutableRawPointer) -> Void
    let folder: @convention(c) (UInt32, Bytes?, Int) -> Void
    let look: @convention(c) (UInt32, Bool, UInt32, Float) -> Void
    let cover: @convention(c) (UInt32, Float, Float) -> Void
    let end: @convention(c) (UInt32) -> Void
    let hold: @convention(c) (UInt32) -> Void
    let copy: @convention(c) (UInt32, Bool) -> Bool
    let show: @convention(c) (UInt32, UnsafeMutableRawPointer, Bool) -> Void
    let speaking: @convention(c) (UInt32, Bytes?, Int, Bool) -> Void

    private init?() {
        guard let library = ChatLibrary.shared else { return nil }
        let names = ["start", "open", "close", "moved", "folder", "look", "cover", "end", "hold", "copy", "show", "speaking"]
        let found = names.compactMap { name in library.symbol(name).map { (name, $0) } }
        guard found.count == names.count else { return nil }
        let functions = Dictionary(uniqueKeysWithValues: found)
        func function<T>(_ name: String, _: T.Type = T.self) -> T { unsafeBitCast(functions[name]!, to: T.self) }
        open = function("open"); close = function("close"); moved = function("moved");
        folder = function("folder"); look = function("look"); cover = function("cover"); end = function("end"); hold = function("hold"); copy = function("copy")
        show = function("show"); speaking = function("speaking")
        let start: @convention(c) (@convention(c) (UInt32, UInt8, Bytes?, Int) -> Void) -> Void = function("start")
        start { id, what, bytes, count in
            let said = String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
            // The view is still at work: it is answered after.
            DispatchQueue.main.async { ChatTranscript.told(id, what, said) }
        }
    }
}

/// A chat's conversation as the shared chat view draws it, filling its view with the rows it is given. `TerminalChat` has it; a
/// view only attaches it.
@MainActor final class ChatTranscript {
    /// The library, in the app; a test has the built app's.
    static var library: String? {
        get { ChatLibrary.path }
        set { ChatLibrary.path = newValue }
    }
    static var available: Bool { library.map(FileManager.default.fileExists(atPath:)) ?? false }

    private struct Weak { weak var transcript: ChatTranscript? }
    private static var open: [UInt32: Weak] = [:]

    /// Its view, once GPUI has made it.
    private(set) var view: NSView?
    /// It has been given a conversation.
    private(set) var ready = false
    /// The view is there now, or has something to show.
    var onPlace: () -> Void = {}
    /// What the reader did: `toggle`, `link`, `atEnd` or `speak`.
    var tell: (JSONValue) -> Void = { _ in }
    private let library: ChatViewLibrary?
    private var id: UInt32 = 0
    /// The last rows that came before there was a view.
    private var waitingRows: (rows: ChatRows.Rows, fresh: Bool)?
    /// What the message box covers of its foot.
    private(set) var foot: CGFloat = 0
    private var folder = ""
    private var dark: Bool
    private var surface: UInt32
    private var zoom: CGFloat = 1
    private var atEnd = true

    /// Without the library, in a test that has none, it takes what it is given and draws nothing.
    init() {
        library = ChatViewLibrary.shared
        dark = NSApplication.shared.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        surface = dark ? 0 : 0xffffff
        guard let library else { return }
        id = library.open(dark, surface, nil) { id, _, view in
            MainActor.assumeIsolated {
                guard let transcript = ChatTranscript.open[id]?.transcript else { return }
                let view = view.map { Unmanaged<NSView>.fromOpaque($0).takeUnretainedValue() }
                // GPUI is still at work: what waited goes to it after.
                DispatchQueue.main.async { transcript.opened(view) }
            }
        }
        Self.open[id] = Weak(transcript: self)
    }

    private func opened(_ view: NSView?) {
        guard id != 0, let view else { return }
        view.removeFromSuperview()
        view.autoresizingMask = []
        self.view = view
        paint()
        placed()
        if let (rows, fresh) = waitingRows { waitingRows = nil; give(rows, fresh: fresh) }
        onPlace()
    }

    fileprivate static func told(_ id: UInt32, _ what: UInt8, _ said: String) {
        guard let transcript = open[id]?.transcript else { return }
        switch what {
        case 0: transcript.tell(["kind": "toggle", "key": .string(said)])
        case 1: transcript.tell(["kind": "link", "url": .string(said)])
        case 3:
            transcript.atEnd = said == "1"
            transcript.tell(["kind": "atEnd", "atEnd": .bool(transcript.atEnd)])
        case 4:
            pasteboard.clearContents()
            pasteboard.setString(said, forType: .string)
        case 5:
            guard let cut = said.firstIndex(of: "\n") else { return }
            transcript.tell(["kind": "speak", "id": .string(String(said[..<cut])), "text": .string(String(said[said.index(after: cut)...]))])
        default: break
        }
    }
    /// Where what is copied goes; a test has one of its own.
    static var pasteboard = NSPasteboard.general

    /// The conversation's rows; `fresh` opens it at its end.
    func show(_ rows: ChatRows.Rows, fresh: Bool, folder: String) {
        if self.folder != folder {
            self.folder = folder
            if view != nil { give(folder: folder) }
        }
        if view == nil { waitingRows = (rows, fresh || waitingRows?.fresh == true) } else { give(rows, fresh: fresh) }
        if !ready { ready = true; onPlace() }
    }
    private func give(_ rows: ChatRows.Rows, fresh: Bool) { if let items = rows.take() { library?.show(id, items, fresh) } }

    func setFoot(_ foot: CGFloat) {
        guard foot != self.foot else { return }
        self.foot = foot
        placed()
    }

    private func give(folder: String) {
        var folder = folder
        folder.withUTF8 { library?.folder(id, $0.baseAddress, $0.count) }
    }

    func setLook(dark: Bool, surface: String?) {
        let color = surface.flatMap { UInt32($0.dropFirst(), radix: 16) } ?? (dark ? 0 : 0xffffff)
        guard dark != self.dark || color != self.surface else { return }
        self.dark = dark; self.surface = color
        paint()
    }

    func setZoom(_ zoom: CGFloat) {
        guard zoom != self.zoom else { return }
        self.zoom = zoom
        paint(); placed()
    }

    private func paint() {
        guard view != nil else { return }
        library?.look(id, dark, surface, Float(Self.textSize * zoom))
        give(folder: folder)
    }
    private func placed() {
        guard view != nil else { return }
        library?.cover(id, 0, Float(foot))
    }
    /// The shared view's text on a Mac (`Metrics::MAC`).
    private static let textSize: CGFloat = 16

    func toEnd() { library?.end(id) }
    /// The reply of it read aloud, none when nil; `waits` until its voice is heard.
    func setSpeaking(_ reply: String?, waits: Bool) {
        guard id != 0 else { return }
        var reply = reply ?? ""
        reply.withUTF8 { library?.speaking(id, $0.baseAddress, $0.count, waits) }
    }
    /// A row is about to open or close: the page stays with it.
    func hold() { library?.hold(id) }

    /// Edit → Copy, with the keyboard in the conversation.
    var hasSelection: Bool { view != nil && library?.copy(id, false) == true }
    @discardableResult func copySelection() -> Bool { view != nil && library?.copy(id, true) == true }

    /// The view is in another window, or its window was covered, shown, made key or moved to another screen.
    func hostChanged() {
        guard let view else { return }
        library?.moved(Unmanaged.passUnretained(view).toOpaque())
    }

    func close() {
        guard id != 0 else { return }
        view?.removeFromSuperview()
        view = nil
        Self.open[id] = nil
        library?.close(id)
        id = 0
        onPlace = {}; tell = { _ in }
    }
}
