import UIKit

/// The chat view the Mac and the iPhone share, drawn by Rune (`crates/cascade-chat-view`, its C functions in `ios/lib.rs`).
/// It is a framework the app loads when a chat is first shown; without it a chat has nothing to show.
/// There is one view of it, and the chat on screen has it.
@MainActor
final class RuneChat {
    static let shared = RuneChat()

    /// The layer stays with the controller as it moves between chats.
    private(set) var controller: UIViewController?
    /// What the reader did in it.
    enum Act { case toggle(String), link(String), copied }
    var acted: ((Act) -> Void)?
    /// It has something to draw though nobody asked: text that was read, a clock that went on.
    var stirred: (() -> Void)?

    typealias Bytes = UnsafePointer<UInt8>
    private let setItems: @convention(c) (UnsafeMutableRawPointer, Bool) -> Void
    let scroll: @convention(c) (Float, Float) -> Void
    /// How tall the chat is, and where in it the view stands.
    let content: @convention(c) () -> Float
    let offset: @convention(c) () -> Float
    /// One beat, that long after the last; true while there is more to draw.
    private let draw: @convention(c) (UnsafeMutableRawPointer, Float, Float, Float, Bool, Float) -> Bool
    func frame(_ dt: Float) -> Bool {
        guard let view = controller?.view, !view.bounds.isEmpty else { return false }
        let traits = view.traitCollection
        return draw(Unmanaged.passUnretained(view.layer).toOpaque(), Float(view.bounds.width), Float(view.bounds.height),
                    Float(traits.displayScale), traits.userInterfaceStyle == .dark, dt)
    }
    let pan: @convention(c) (Float, Float, Float) -> Void
    let tap: @convention(c) (Float, Float) -> Void
    let spring: @convention(c) (Double, UnsafeMutablePointer<Double>, Double, Bool, Double) -> Double
    let cover: @convention(c) (Float, Float) -> Void
    let rail: @convention(c) (UnsafeMutablePointer<Float>) -> Bool
    let finishRail: @convention(c) () -> Float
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
    private var words = ""

    private init?() {
        guard let library = ChatLibrary.shared else { return nil }
        let names = ["items", "on_act", "scroll", "content", "offset", "frame", "pan", "tap", "spring", "cover", "rail", "rail_touch", "finish_rail", "size",
                     "more", "select", "select_handle", "select_drag", "select_all", "selection", "selected"]
        let found = names.compactMap { name in library.symbol(name).map { (name, $0) } }
        guard found.count == names.count else { return nil }
        let functions = Dictionary(uniqueKeysWithValues: found)
        func function<T>(_ name: String, _: T.Type = T.self) -> T { unsafeBitCast(functions[name]!, to: T.self) }
        setItems = function("items"); scroll = function("scroll"); content = function("content"); offset = function("offset")
        draw = function("frame"); pan = function("pan"); tap = function("tap"); spring = function("spring"); cover = function("cover")
        rail = function("rail"); railTouch = function("rail_touch"); finishRail = function("finish_rail"); size = function("size")
        more = function("more"); select = function("select"); selectHandle = function("select_handle"); selectDrag = function("select_drag")
        selectAll = function("select_all"); selection = function("selection"); selected = function("selected")
        let controller = UIViewController()
        let canvas = RuneCanvas()
        // Present the drawable with the UIScrollView bounds and the pinned
        // canvas position that were used to render it.
        (canvas.layer as? CAMetalLayer)?.presentsWithTransaction = true
        canvas.isUserInteractionEnabled = false
        controller.view = canvas
        self.controller = controller
        canvas.registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitDisplayScale.self]) { (_: RuneCanvas, _: UITraitCollection) in
            RuneChat.shared?.stirred?()
        }
        let onAct: @convention(c) (@convention(c) (UInt8, Bytes?, Int) -> Void) -> Void = function("on_act")
        onAct { what, bytes, count in RuneChat.receive(what, bytes, count) }
    }

    nonisolated private static func receive(_ what: UInt8, _ bytes: Bytes?, _ count: Int) {
        let said = String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
        // The view is still at work: it is answered after.
        DispatchQueue.main.async {
            let act: Act
            switch what {
            case 0: act = .toggle(said)
            case 1: act = .link(said)
            case 4: UIPasteboard.general.string = said; act = .copied
            case 7: RuneChat.shared?.stirred?(); return
            default: return
            }
            RuneChat.shared?.acted?(act)
        }
    }

    /// The chat's rows; `fresh` opens it at its end, else what changed is drawn again.
    func show(_ rows: ChatRowsBridge.Rows, fresh: Bool) { if let items = rows.take() { setItems(items, fresh) } }

    /// Where the selected text is in the view, while some of it is in sight.
    var selectionFrame: CGRect? {
        var at = [Float](repeating: 0, count: 4)
        return selection(&at) ? CGRect(x: CGFloat(at[0]), y: CGFloat(at[1]), width: CGFloat(at[2]), height: CGFloat(at[3])) : nil
    }
    var selectedText: String {
        selected { bytes, count in
            let said = String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
            MainActor.assumeIsolated { RuneChat.shared?.words = said }
        }
        return words
    }
}

private final class RuneCanvas: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
}
