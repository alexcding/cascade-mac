import AppKit

/// A chat's conversation as the shared chat view draws it, filling its view with the rows it is given. `TerminalChat` has it; a
/// view only attaches it.
@MainActor final class ChatTranscript: SharedView {
    /// The library, in the app; a test has the built app's.
    static var library: String? {
        get { ChatLibrary.path }
        set { ChatLibrary.path = newValue }
    }
    static var available: Bool { library.map(FileManager.default.fileExists(atPath:)) ?? false }

    /// What the reader did: `toggle`, `link`, `atEnd`, `nearTop` or `speak`.
    var tell: (JSONValue) -> Void = { _ in }
    /// The last rows that came before there was a view.
    private var waitingRows: (rows: ChatRows.Rows, fresh: Bool)?
    /// What the message box covers of its foot.
    private(set) var foot: CGFloat = 0
    /// Each it was told; for tests.
    var feet: [CGFloat] = []
    private var folder = ""
    private var zoom: CGFloat = 1
    private var atEnd = true
    /// It was laid out, with its text read, at its end: before that it moves under the reader's eyes.
    private var settled = false
    override var drawn: Bool { ready && settled }

    init() { super.init { $0.open } }

    override func opened() {
        placed()
        if let (rows, fresh) = waitingRows { waitingRows = nil; give(rows, fresh: fresh) }
    }

    override func told(_ what: UInt8, _ said: String) {
        switch what {
        case 0: tell(["kind": "toggle", "key": .string(said)])
        case 1: tell(["kind": "link", "url": .string(said)])
        case 3:
            atEnd = said == "1"
            tell(["kind": "atEnd", "atEnd": .bool(atEnd)])
        case 7:
            guard let cut = said.firstIndex(of: "\n") else { return }
            tell(["kind": "speak", "id": .string(String(said[..<cut])), "text": .string(String(said[said.index(after: cut)...]))])
        case 8: tell(["kind": "nearTop"])
        case 9: settled = true; onSight(seen && drawn)
        default: break
        }
    }

    /// The conversation's rows; `fresh` opens it at its end.
    func show(_ rows: ChatRows.Rows, fresh: Bool, folder: String) {
        if self.folder != folder {
            self.folder = folder
            if view != nil { give(folder: folder) }
        }
        if view == nil { waitingRows = (rows, fresh || waitingRows?.fresh == true) } else { give(rows, fresh: fresh) }
        shown()
    }
    private func give(_ rows: ChatRows.Rows, fresh: Bool) { if let items = rows.take() { library?.show(id, items, fresh) } }

    func setFoot(_ foot: CGFloat) {
        guard foot != self.foot else { return }
        self.foot = foot
        feet = feet.suffix(9) + [foot]
        placed()
    }

    private func give(folder: String) {
        var folder = folder
        folder.withUTF8 { library?.folder(id, $0.baseAddress, $0.count) }
    }

    func setZoom(_ zoom: CGFloat) {
        guard zoom != self.zoom else { return }
        self.zoom = zoom
        paint(); placed()
    }

    override func paint() {
        guard view != nil else { return }
        library?.look(id, dark, surface, Float(Self.textSize * zoom))
        give(folder: folder)
    }
    private func placed() {
        guard view != nil else { return }
        library?.cover(id, 0, Float(foot))
    }
    /// The shared view's text on a Mac (`Metrics::MAC`).
    private static let textSize: CGFloat = 14

    func toEnd() { library?.end(id) }
    /// A chat switched to is where it was left. One left at its end is at the end there is now, never on its way down.
    override func cameIntoSight() { if atEnd { library?.land(id) } }
    /// The reply of it read aloud, none when nil; `waits` until its voice is heard.
    func setSpeaking(_ reply: String?, waits: Bool) {
        guard id != 0 else { return }
        var reply = reply ?? ""
        reply.withUTF8 { library?.speaking(id, $0.baseAddress, $0.count, waits) }
    }
    /// A row is about to open or close: the page stays with it.
    func hold() { library?.hold(id) }

    override func close() {
        super.close()
        tell = { _ in }
    }
}
