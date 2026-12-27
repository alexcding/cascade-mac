import UIKit

/// The chat view the Mac and the iPhone share, drawn by GPUI (`crates/cascade-chat-view`, its C functions in `ios/lib.rs`).
/// It is a framework the app loads when a chat is first shown; without it a chat has nothing to show.
/// There is one view of it, and the chat on screen has it.
@MainActor
final class GPUIChat {
    static let shared = GPUIChat()
    static let ready = Notification.Name("GPUIChatReady")

    /// GPUI's view, once it has opened (`ready`).
    private(set) var controller: UIViewController?
    /// What the reader did in it.
    enum Act { case toggle(String), link(String), copied, speak(id: String, markdown: String) }
    var acted: ((Act) -> Void)?
    /// It has something to draw though nobody asked: text that was read, a clock that went on.
    var stirred: (() -> Void)?
    private var stirring = false

    typealias Bytes = UnsafePointer<UInt8>
    private let setItems: @convention(c) (UnsafeMutableRawPointer, Bool) -> Void
    let scroll: @convention(c) (Float, Float) -> Void
    /// How tall the chat is, and where in it the view stands.
    let content: @convention(c) () -> Float
    let offset: @convention(c) () -> Float
    let reading: @convention(c) () -> Bool
    /// One beat, that long after the last; true while there is more to draw.
    let frame: @convention(c) (Float) -> Bool
    let tap: @convention(c) (Float, Float) -> Void
    let spring: @convention(c) (Double, UnsafeMutablePointer<Double>, Double, Bool, Double) -> Double
    let cover: @convention(c) (Float, Float) -> Void
    let rail: @convention(c) (UnsafeMutablePointer<Float>) -> Bool
    let railTouch: @convention(c) (UInt8, Float, Float, UnsafeMutablePointer<Int32>) -> Float
    let size: @convention(c) (Float) -> Void
    /// Lays out some more over what the chat opened with, or all: how much taller that made it, -1 when there is no more.
    let more: @convention(c) (Bool) -> Float
    /// Selecting text: a finger that rested on it (0), moves (1) and lets go (2); which handle is under one, and dragging it.
    let select: @convention(c) (UInt8, Float, Float) -> Bool
    let selectHandle: @convention(c) (Float, Float) -> Int32
    let selectDrag: @convention(c) (UInt8, Bool, Float, Float) -> Void
    let selectAll: @convention(c) (Bool) -> Void
    private let selection: @convention(c) (UnsafeMutablePointer<Float>) -> Bool
    private let selected: @convention(c) (@convention(c) (Bytes?, Int) -> Void) -> Void
    private let speaking: @convention(c) (Bytes?, Int, Bool) -> Void
    private var words = ""

    private init?() {
        guard let library = ChatLibrary.shared else { return nil }
        let names = ["start", "items", "on_act", "scroll", "content", "offset", "reading", "frame", "tap", "spring", "cover", "rail", "rail_touch", "size", "page", "on_wake",
                     "more", "select", "select_handle", "select_drag", "select_all", "selection", "selected", "speaking"]
        let found = names.compactMap { name in library.symbol(name).map { (name, $0) } }
        guard found.count == names.count else { return nil }
        let functions = Dictionary(uniqueKeysWithValues: found)
        func function<T>(_ name: String, _: T.Type = T.self) -> T { unsafeBitCast(functions[name]!, to: T.self) }
        setItems = function("items"); scroll = function("scroll"); content = function("content"); offset = function("offset"); reading = function("reading")
        frame = function("frame"); tap = function("tap"); spring = function("spring"); cover = function("cover")
        rail = function("rail"); railTouch = function("rail_touch"); size = function("size")
        more = function("more"); select = function("select"); selectHandle = function("select_handle"); selectDrag = function("select_drag")
        selectAll = function("select_all"); selection = function("selection"); selected = function("selected")
        speaking = function("speaking")
        let page: @convention(c) (UInt32, UInt32) -> Void = function("page")
        page(0xffffff, 0x000000)
        let start: @convention(c) (@convention(c) (UnsafeMutableRawPointer?) -> Void) -> Void = function("start")
        start { view in
            guard let view else { return }
            let controller = Unmanaged<UIViewController>.fromOpaque(view).takeUnretainedValue()
            MainActor.assumeIsolated {
                GPUIChat.shared?.controller = controller
                NotificationCenter.default.post(name: GPUIChat.ready, object: nil)
            }
        }
        let onWake: @convention(c) (@convention(c) () -> Void) -> Void = function("on_wake")
        onWake { MainActor.assumeIsolated { GPUIChat.shared?.stir() } }
        let onAct: @convention(c) (@convention(c) (UInt8, Bytes?, Int) -> Void) -> Void = function("on_act")
        onAct { what, bytes, count in
            let said = String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
            // The view is still at work: it is answered after.
            DispatchQueue.main.async {
                let act: Act
                switch what {
                case 0: act = .toggle(said)
                case 1: act = .link(said)
                case 3:
                    guard let cut = said.firstIndex(of: "\n") else { return }
                    act = .speak(id: String(said[..<cut]), markdown: String(said[said.index(after: cut)...]))
                default: act = .copied
                }
                GPUIChat.shared?.acted?(act)
            }
        }
    }

    /// The view is still at work: it is asked after.
    private func stir() {
        guard !stirring else { return }
        stirring = true
        DispatchQueue.main.async { [self] in stirring = false; stirred?() }
    }

    /// The chat's rows; `fresh` opens it at its end, else what changed is drawn again.
    func show(_ rows: ChatRows.Rows, fresh: Bool) { if let items = rows.take() { setItems(items, fresh) } }

    /// The reply read aloud, none when nil.
    func speak(_ reply: ReplyReader.Reply?) {
        var id = reply?.id ?? ""
        id.withUTF8 { speaking($0.baseAddress, $0.count, reply?.waits == true) }
    }

    /// Where the selected text is in the view, while some of it is in sight.
    var selectionFrame: CGRect? {
        var at = [Float](repeating: 0, count: 4)
        return selection(&at) ? CGRect(x: CGFloat(at[0]), y: CGFloat(at[1]), width: CGFloat(at[2]), height: CGFloat(at[3])) : nil
    }
    var selectedText: String {
        selected { bytes, count in
            let said = String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
            MainActor.assumeIsolated { GPUIChat.shared?.words = said }
        }
        return words
    }
}
