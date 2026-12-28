import AppKit
import Observation

/// Keeps an AppKit view as its `@Observable` models say: `apply` runs now, and again on the main queue's next turn after
/// anything it read has changed. It ends with the value returned, which the view or its controller holds.
/// What a view made inside `apply` follows by itself counts as read by `apply` too, for that one run: make such a view once, or only
/// when what it is for changes. Made anew on every run, it has the whole of it run for each change the view alone should follow.
@MainActor final class Observing {
    private let tracked: () -> (() -> Void)?
    /// Watched beside what `apply` reads: a change is the one way to have Observation let go of all it watches. Left there, a page gone
    /// is told of every change a model that outlives it makes, and each time a page is shown adds to them.
    @Observable @MainActor final class End { var reached = false }
    private(set) var ending: End? = End()

    convenience init(_ apply: @escaping () -> Void) { self.init(tracked: { apply(); return nil }) }

    private init(tracked: @escaping () -> (() -> Void)?) {
        self.tracked = tracked
        run()
    }

    /// `apply` changes models itself, so only what `read` does is watched.
    convenience init<Value>(reading read: @escaping () -> Value, then apply: @escaping (Value) -> Void) {
        self.init(tracked: { let value = read(); return { apply(value) } })
    }

    /// For what is done once for each value of `read`: what it reads is often told changed with the value the same.
    convenience init<Value: Equatable>(changed read: @escaping () -> Value, then apply: @escaping (Value) -> Void) {
        var last: Value?
        self.init(tracked: {
            let value = read()
            return {
                guard last != value else { return }
                last = value
                apply(value)
            }
        })
    }

    private func run() {
        guard let ending else { return }
        let then = withObservationTracking {
            _ = ending.reached
            return tracked()
        } onChange: { [weak self, ending] in
            // Held for as long as this is watched.
            _ = ending
            // Not at once: the change is told before it is made.
            DispatchQueue.main.async { [weak self] in
                self?.run()
            }
        }
        // Ended by what it did, before it was watched.
        if self.ending == nil { ending.reached.toggle() }
        then?()
    }

    func end() {
        let ending = ending
        self.ending = nil
        ending?.reached.toggle()
    }
    isolated deinit { end() }
}

extension NSView {
    /// Fills `view`, by its bounds.
    func fill(_ view: NSView) {
        frame = view.bounds
        // A split view turns it off for what it holds, and a view taken out of one would keep its old size.
        translatesAutoresizingMaskIntoConstraints = true
        autoresizingMask = [.width, .height]
        view.addSubview(self)
    }
}

/// A view painted in one colour, resolved again as the appearance changes.
class PaintedView: NSView {
    var color: NSColor? { didSet { if color != oldValue { needsDisplay = true } } }
    var radius: CGFloat = 0 { didSet { if radius != oldValue { needsDisplay = true } } }
    var border: NSColor? { didSet { if border != oldValue { needsDisplay = true } } }
    /// Its border is one pixel of the display, not a point.
    var fine = false
    /// Its border's width, where it is neither a hairline nor a pixel.
    var thick: CGFloat?
    override var wantsUpdateLayer: Bool { true }
    override var isFlipped: Bool { true }

    init(_ color: NSColor? = nil) {
        self.color = color
        super.init(frame: .zero)
        wantsLayer = true
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateLayer() {
        layer?.backgroundColor = color?.cgColor
        layer?.borderColor = border?.cgColor
        layer?.borderWidth = border == nil ? 0 : thick ?? (fine ? 1 / (window?.backingScaleFactor ?? 2) : Theme.Size.hairline)
        layer?.cornerRadius = radius
    }
}

extension NSAppearance {
    var isDark: Bool { bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }
}

extension NSColor {
    /// The colour as much fainter, in each appearance.
    func faded(_ by: CGFloat) -> NSColor {
        NSColor(name: nil) { look in
            var color = self
            look.performAsCurrentDrawingAppearance { color = self.usingColorSpace(.sRGB) ?? self }
            return color.withAlphaComponent(color.alphaComponent * by)
        }
    }
}
