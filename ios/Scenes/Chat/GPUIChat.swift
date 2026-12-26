import UIKit

/// The chat view the Mac and the iPhone share, drawn by GPUI (`crates/cascade-chat-view`, its C functions in `ios/lib.rs`).
/// It is a framework the app loads when a chat is first shown; without it the chat is Synara's page in a web view.
/// There is one view of it, and the chat on screen has it.
@MainActor
final class GPUIChat {
    static let shared = GPUIChat()
    static let ready = Notification.Name("GPUIChatReady")

    /// GPUI's view, once it has opened (`ready`).
    private(set) var controller: UIViewController?
    /// What the reader did in it.
    enum Act { case toggle(String), link(String), copied }
    var acted: ((Act) -> Void)?
    /// It has something to draw though nobody asked: text that was read, a clock that went on.
    var stirred: (() -> Void)?
    private var stirring = false

    typealias Bytes = UnsafePointer<UInt8>
    private let setItems: @convention(c) (Bytes?, Int, Bool) -> Void
    let scroll: @convention(c) (Float, Float) -> Void
    /// How tall the chat is, and where in it the view stands.
    let content: @convention(c) () -> Float
    let offset: @convention(c) () -> Float
    /// One beat, that long after the last; true while there is more to draw.
    let frame: @convention(c) (Float) -> Bool
    let tap: @convention(c) (Float, Float) -> Void
    let spring: @convention(c) (Double, UnsafeMutablePointer<Double>, Double, Bool, Double) -> Double
    let cover: @convention(c) (Float, Float) -> Void
    let rail: @convention(c) (UnsafeMutablePointer<Float>) -> Bool
    let railTouch: @convention(c) (UInt8, Float, Float, UnsafeMutablePointer<Int32>) -> Float
    let size: @convention(c) (Float) -> Void

    private init?() {
        guard let frameworks = Bundle.main.privateFrameworksPath,
              let library = dlopen(frameworks + "/CascadeChatView.framework/CascadeChatView", RTLD_NOW) else { return nil }
        let names = ["start", "items", "on_act", "scroll", "content", "offset", "frame", "tap", "spring", "cover", "rail", "rail_touch", "size", "page", "on_wake"]
        let found = names.compactMap { name in dlsym(library, "gpui_chat_" + name).map { (name, $0) } }
        guard found.count == names.count else { return nil }
        let functions = Dictionary(uniqueKeysWithValues: found)
        func function<T>(_ name: String, _: T.Type = T.self) -> T { unsafeBitCast(functions[name]!, to: T.self) }
        setItems = function("items"); scroll = function("scroll"); content = function("content"); offset = function("offset")
        frame = function("frame"); tap = function("tap"); spring = function("spring"); cover = function("cover")
        rail = function("rail"); railTouch = function("rail_touch"); size = function("size")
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
                GPUIChat.shared?.acted?(what == 0 ? .toggle(said) : what == 1 ? .link(said) : .copied)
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
    func show(_ rows: String, fresh: Bool) {
        var rows = rows
        rows.withUTF8 { setItems($0.baseAddress, $0.count, fresh) }
    }
}
