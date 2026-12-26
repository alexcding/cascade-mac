import AppKit

/// The chat view the Mac and the iPhone share, drawn by GPUI (`crates/cascade-chat-view`, its C functions in `mac/lib.rs`):
/// a library in the app, loaded only when a chat is shown with `ChatTranscript.enabled` on. Without it a chat is
/// Synara's page alone.
@MainActor private final class ChatViewLibrary {
    static let shared = ChatViewLibrary()
    typealias Bytes = UnsafePointer<UInt8>

    let open: @convention(c) (Bool, UInt32, UnsafeMutableRawPointer?, @convention(c) (UInt32, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void) -> UInt32
    let close: @convention(c) (UInt32) -> Void
    let moved: @convention(c) (UnsafeMutableRawPointer) -> Void
    let items: @convention(c) (UInt32, Bytes?, Int, Int, Bool) -> Void
    let folder: @convention(c) (UInt32, Bytes?, Int) -> Void
    let look: @convention(c) (UInt32, Bool, UInt32, Float) -> Void
    let cover: @convention(c) (UInt32, Float, Float) -> Void
    let end: @convention(c) (UInt32) -> Void
    let copy: @convention(c) (UInt32, Bool) -> Bool
    let show: @convention(c) (UInt32, UnsafeMutableRawPointer, Bool) -> Void

    private init?() {
        guard let library = ChatLibrary.shared else { return nil }
        let names = ["start", "open", "close", "moved", "items", "folder", "look", "cover", "end", "copy", "show"]
        let found = names.compactMap { name in library.symbol(name).map { (name, $0) } }
        guard found.count == names.count else { return nil }
        let functions = Dictionary(uniqueKeysWithValues: found)
        func function<T>(_ name: String, _: T.Type = T.self) -> T { unsafeBitCast(functions[name]!, to: T.self) }
        open = function("open"); close = function("close"); moved = function("moved"); items = function("items")
        folder = function("folder"); look = function("look"); cover = function("cover"); end = function("end"); copy = function("copy")
        show = function("show")
        let start: @convention(c) (@convention(c) (UInt32, UInt8, Bytes?, Int) -> Void) -> Void = function("start")
        start { id, what, bytes, count in
            let said = String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
            // The view is still at work: it is answered after.
            DispatchQueue.main.async { ChatTranscript.told(id, what, said) }
        }
    }
}

/// A chat's conversation as the shared chat view draws it: under the chat's page, which says what it is and where
/// (`macos/web/chat/src/nativeTranscript.tsx`), or with no page, filling its own view with the rows it is given (`TerminalChat`).
/// The page's host has it (`ChatPageHost`), or that model; a view only attaches it.
@MainActor final class ChatTranscript {
    static let settingKey = "nativeChatView"
    /// Settings → General → Chat; off until someone turns it on.
    static var enabled: Bool { UserDefaults.standard.bool(forKey: settingKey) }
    /// The library, in the app; a test has the built app's.
    static var library: String? {
        get { ChatLibrary.path }
        set { ChatLibrary.path = newValue }
    }
    static var available: Bool { library.map(FileManager.default.fileExists(atPath:)) ?? false }

    /// Where the page has the conversation, in the page's points.
    struct Place: Equatable {
        var frame: CGRect
        /// What the message box covers of it.
        var foot: CGFloat
        /// The page's own things on it.
        var over: [CGRect]
        /// A menu or a panel of the page's is open over it.
        var covered: Bool

        init?(_ json: JSONValue) {
            guard let x = json["x"]?.number, let y = json["y"]?.number, let width = json["width"]?.number, let height = json["height"]?.number,
                  width > 0, height > 0 else { return nil }
            frame = CGRect(x: x, y: y, width: width, height: height)
            foot = json["foot"]?.number ?? 0
            covered = json["covered"]?.bool ?? false
            over = (json["over"]?.array ?? []).compactMap { box in
                let n = (box.array ?? []).compactMap(\.number)
                return n.count == 4 ? CGRect(x: n[0], y: n[1], width: n[2], height: n[3]) : nil
            }
        }
    }

    private struct Weak { weak var transcript: ChatTranscript? }
    private static var open: [UInt32: Weak] = [:]

    /// Its view, once GPUI has made it.
    private(set) var view: NSView?
    private(set) var place: Place?
    /// It has the conversation the page gave a place to; until then it may hold the chat before.
    private(set) var ready = false
    /// The page has the conversation somewhere else, or draws it itself, or the view is there now.
    var onPlace: () -> Void = {}
    /// What the reader did, for the page (`TranscriptNote`).
    var tell: (JSONValue) -> Void = { _ in }
    private let library: ChatViewLibrary
    private var id: UInt32 = 0
    /// What came before there was a view, for it to be given in turn; and the rows, the last alone.
    private var waiting: [Items] = []
    private var waitingRows: (rows: ChatRows.Rows, fresh: Bool)?
    /// With no page, what the message box covers of its foot.
    private var foot: CGFloat = 0
    private struct Items { var text: String, keep: Int, fresh: Bool }
    private var thread: String?
    private var folder = ""
    private var dark: Bool
    private var surface: UInt32
    private var zoom: CGFloat = 1
    private var atEnd = true

    /// None when the setting is off or the library is not there.
    static func make() -> ChatTranscript? {
        guard enabled, let library = ChatViewLibrary.shared else { return nil }
        return ChatTranscript(library: library)
    }

    private init(library: ChatViewLibrary) {
        self.library = library
        dark = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        surface = dark ? 0 : 0xffffff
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
        for items in waiting { give(items) }
        waiting = []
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
        default: break
        }
    }
    /// Where what is copied goes; a test has one of its own.
    static var pasteboard = NSPasteboard.general

    /// The conversation's items after its first `keep`, which are as they were; another chat's opens at its end.
    func show(_ items: String, keep: Int, thread: String, folder: String) {
        let fresh = thread != self.thread
        if fresh { atEnd = true }
        // A page that starts over takes the reader to be at the end; the view is where it was.
        if keep == 0 { tell(["kind": "atEnd", "atEnd": .bool(atEnd)]) }
        self.thread = thread
        if self.folder != folder {
            self.folder = folder
            if view != nil { give(folder: folder) }
        }
        let items = Items(text: items, keep: keep, fresh: fresh)
        if view == nil { waiting.append(items) } else { give(items) }
        if !ready { ready = true; onPlace() }
    }

    /// The conversation's rows, for a chat with no page; `fresh` opens it at its end.
    func show(_ rows: ChatRows.Rows, fresh: Bool, folder: String) {
        if self.folder != folder {
            self.folder = folder
            if view != nil { give(folder: folder) }
        }
        if view == nil { waitingRows = (rows, fresh || waitingRows?.fresh == true) } else { give(rows, fresh: fresh) }
        if !ready { ready = true; onPlace() }
    }
    private func give(_ rows: ChatRows.Rows, fresh: Bool) { if let items = rows.take() { library.show(id, items, fresh) } }

    func setFoot(_ foot: CGFloat) {
        guard foot != self.foot else { return }
        self.foot = foot
        placed()
    }

    private func give(_ items: Items) {
        var text = items.text
        text.withUTF8 { library.items(id, $0.baseAddress, $0.count, items.keep, items.fresh) }
    }
    private func give(folder: String) {
        var folder = folder
        folder.withUTF8 { library.folder(id, $0.baseAddress, $0.count) }
    }

    func setPlace(_ place: Place?) {
        guard place != self.place else { return }
        self.place = place
        if place == nil { ready = false }
        placed()
        onPlace()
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
        library.look(id, dark, surface, Float(Self.textSize * zoom))
        give(folder: folder)
    }
    private func placed() {
        guard view != nil else { return }
        library.cover(id, 0, Float(place.map { $0.foot * zoom } ?? foot))
    }
    /// The shared view's text on a Mac (`Metrics::MAC`).
    private static let textSize: CGFloat = 13

    func toEnd() { library.end(id) }

    /// Edit → Copy, with the keyboard in the conversation.
    var hasSelection: Bool { view != nil && library.copy(id, false) }
    @discardableResult func copySelection() -> Bool { view != nil && library.copy(id, true) }

    /// The view is in another window, or its window was covered, shown, made key or moved to another screen.
    func hostChanged() {
        guard let view else { return }
        library.moved(Unmanaged.passUnretained(view).toOpaque())
    }

    func close() {
        guard id != 0 else { return }
        view?.removeFromSuperview()
        view = nil
        Self.open[id] = nil
        library.close(id)
        id = 0
        onPlace = {}; tell = { _ in }
    }
}
