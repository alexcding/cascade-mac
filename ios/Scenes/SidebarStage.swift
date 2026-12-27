import SwiftUI
import UIKit

/// The list of tasks over the chat, which goes back and blurs behind it. Core Animation has all of the motion, so it keeps the
/// screen's own rate whatever the app is busy with, and a finger has it one to one: the list is where the finger takes it.
struct SidebarStage<Chat: View, List: View, Bar: View>: UIViewControllerRepresentable {
    @Binding var open: Bool
    /// The list has its rows.
    let listed: Bool
    let chat: Chat, list: List, bar: Bar
    @Environment(\.accessibilityReduceMotion) private var still

    func makeUIViewController(context: Context) -> SidebarStageController<Chat, List, Bar> { .init(chat: chat, list: list, bar: bar, open: open) }

    // The blur covers the entire proposed viewport even when the list has only one row.
    func sizeThatFits(_ proposal: ProposedViewSize, uiViewController: SidebarStageController<Chat, List, Bar>, context: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height, width.isFinite, height.isFinite else { return nil }
        return CGSize(width: width, height: height)
    }

    func updateUIViewController(_ stage: SidebarStageController<Chat, List, Bar>, context: Context) {
        stage.still = still
        stage.turned = { if open != $0 { open = $0 } }
        stage.chat.rootView = chat
        stage.list.rootView = list
        stage.bar.rootView = bar
        stage.show(open)
        if listed { stage.build() }
    }
}

/// It goes as it came, in the other order: the chat goes back and blurs, the list is there a little after, and its words come up
/// last; the words go first, then the list, and the chat comes clear a little after. How far is measured off ChatGPT's.
private enum Motion {
    static let first: TimeInterval = 0.3, last: TimeInterval = 0.36
    static let words: TimeInterval = 0.3, wait: TimeInterval = 0.03
    /// How far the list comes, of the screen's width, and how far back the chat goes.
    static let way: CGFloat = 1 / 3, back: CGFloat = 0.05
}

final class SidebarStageController<Chat: View, List: View, Bar: View>: UIViewController, UIGestureRecognizerDelegate {
    let chat: UIHostingController<Chat>, list: UIHostingController<List>, bar: UIHostingController<Bar>
    private let veil = UIHostingController(rootView: SidebarVeil())
    private let blur = ProgressiveBlurView()
    /// What is moved: not the hosted views themselves, which would lay themselves out again for where they went.
    private let behind = UIView(), over = UIView()
    private(set) var open: Bool
    var still = false
    var turned: (Bool) -> Void = { _ in }
    /// How far out the list is: 0 is away, 1 is there.
    private var out: CGFloat = 0 { didSet { blur.out = out } }
    /// Counts the ways it was sent, so only the last one's end counts.
    private var sent = 0
    private var held: CGFloat = 0
    /// The hold the same finger began, let go of once it takes the list.
    private weak var hold: UIGestureRecognizer?

    init(chat: Chat, list: List, bar: Bar, open: Bool) {
        self.chat = UIHostingController(rootView: chat)
        self.list = UIHostingController(rootView: list)
        self.bar = UIHostingController(rootView: bar)
        self.open = open
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        for host in [chat, veil, list, bar] as [UIViewController] { addChild(host); host.view.backgroundColor = .clear }
        for (part, inside) in [(behind, chat.view!), (over, list.view!)] { fill(part, with: inside) }
        fill(view, with: behind)
        veil.safeAreaRegions = []
        veil.view.isUserInteractionEnabled = false
        // The bar keeps over the keyboard by itself, and has no edges of the screen to mind.
        bar.sizingOptions = .intrinsicContentSize
        bar.safeAreaRegions = []
        for host in [chat, veil, list, bar] as [UIViewController] { host.didMove(toParent: self) }
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        view.addGestureRecognizer(pan)
        if open { turn(true) }
        place(open ? 1 : 0)
    }

    private func fill(_ outer: UIView, with inner: UIView) {
        outer.addSubview(inner)
        // What is moved is sized here at each layout: resized by itself it goes by its frame, which has how far back it
        // went in it, and the chat was left narrower than the screen.
        if outer === view { size(inner) } else {
            inner.frame = outer.bounds
            inner.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        }
    }
    private func size(_ part: UIView) {
        part.bounds.size = view.bounds.size
        part.center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        for part in [behind, blur, veil.view!, over] where part.superview === view && part.bounds.size != view.bounds.size { size(part) }
    }

    /// Over the chat only while it is seen: away, it costs nothing.
    private func put() {
        guard over.superview == nil else { return }
        for part in [blur, veil.view!, over] { fill(view, with: part) }
        let bar = bar.view!
        bar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bar)
        NSLayoutConstraint.activate([bar.leadingAnchor.constraint(equalTo: view.leadingAnchor), bar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                                     bar.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor)])
        view.layoutIfNeeded()
        place(out)
    }
    private func take() { for part in [blur, veil.view!, over, bar.view!] { part.removeFromSuperview() } }

    /// Drawn once out of sight as soon as it has its rows, which took a tenth of a second of the first opening.
    func build() {
        guard !built else { return }
        built = true
        DispatchQueue.main.async { [self] in
            guard !open, over.superview == nil else { return }
            put()
            take()
        }
    }
    private var built = false

    // MARK: Motion

    private enum Group { case chat, list, words }
    private struct Part { let layer: CALayer, path: String, at: (CGFloat) -> CGFloat, group: Group }
    private var parts: [Part] {
        let way = view.bounds.width * Motion.way
        var parts = [Part(layer: behind.layer, path: "transform.scale", at: { 1 - Motion.back * $0 }, group: .chat),
                     Part(layer: veil.view.layer, path: "opacity", at: { $0 }, group: .chat),
                     Part(layer: over.layer, path: "transform.translation.x", at: { ($0 - 1) * way }, group: .list),
                     Part(layer: over.layer, path: "opacity", at: { $0 }, group: .words),
                     Part(layer: bar.view.layer, path: "opacity", at: { $0 }, group: .words)]
        parts += blur.parts.map { Part(layer: $0.layer, path: $0.path, at: $0.at, group: .chat) }
        return parts
    }

    /// There at once: where a finger has it.
    private func place(_ to: CGFloat) {
        out = to
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for part in parts {
            part.layer.removeAnimation(forKey: part.path)
            part.layer.setValue(part.at(to), forKeyPath: part.path)
        }
        CATransaction.commit()
    }

    /// On its way there from where it is seen now, as fast as a finger left it.
    private func send(_ to: CGFloat, speed: CGFloat = 0) {
        sent += 1
        let this = sent, from = out
        out = to
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, this == sent, out == 0 else { return }
            take()
        }
        for part in parts {
            let now = part.layer.presentation()?.value(forKeyPath: part.path) ?? part.layer.value(forKeyPath: part.path)
            let motion: CABasicAnimation
            if part.group == .words, from == 1 - to {
                motion = CABasicAnimation(keyPath: part.path)
                motion.duration = Motion.words
                motion.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                if to == 1 {
                    motion.beginTime = part.layer.convertTime(CACurrentMediaTime(), from: nil) + Motion.wait
                    motion.fillMode = .backwards
                }
            } else {
                let spring = CASpringAnimation(perceptualDuration: (part.group == .chat) == (to == 1) ? Motion.first : Motion.last, bounce: 0)
                if abs(to - from) > 0.01 { spring.initialVelocity = speed / (to - from) }
                spring.duration = spring.settlingDuration
                motion = spring
            }
            motion.keyPath = part.path
            motion.fromValue = now
            motion.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
            part.layer.setValue(part.at(to), forKeyPath: part.path)
            part.layer.add(motion, forKey: part.path)
        }
        CATransaction.commit()
    }

    func show(_ open: Bool) {
        guard isViewLoaded, open != self.open else { return }
        turn(open)
        if still { sent += 1; place(open ? 1 : 0); if !open { take() } } else { send(open ? 1 : 0) }
    }

    private func turn(_ open: Bool, speed: CGFloat = 0) {
        self.open = open
        chat.view.isUserInteractionEnabled = !open
        chat.view.accessibilityElementsHidden = open
        over.isUserInteractionEnabled = open
        bar.view.isUserInteractionEnabled = open
        view.endEditing(true)
        if open { put() }
    }

    // MARK: A finger

    /// Where the list is seen while it is on its way.
    private var seen: CGFloat {
        let way = view.bounds.width * Motion.way
        guard way > 0, over.superview != nil, let x = over.layer.presentation()?.value(forKeyPath: "transform.translation.x") as? CGFloat else { return out }
        return min(1, max(0, 1 + x / way))
    }

    @objc private func panned(_ pan: UIPanGestureRecognizer) {
        let way = view.bounds.width * Motion.way
        guard way > 0 else { return }
        switch pan.state {
        case .began:
            sent += 1
            if let hold { hold.isEnabled = false; hold.isEnabled = true }
            let now = seen
            put()
            view.endEditing(true)
            place(now)
            held = now
            pan.setTranslation(.zero, in: view)
        case .changed: place(min(1, max(0, held + pan.translation(in: view).x / way)))
        case .ended, .cancelled, .failed:
            let speed = pan.velocity(in: view).x / way
            // Where it would come to rest if it were let go on.
            let opens = pan.state == .ended ? out + speed * 0.15 > 0.5 : open
            if opens != open { turn(opens) }
            if still { place(opens ? 1 : 0); if !opens { take() } } else { send(opens ? 1 : 0, speed: speed) }
            turned(opens)
        default: break
        }
    }

    /// Remember the touch before the pan recognizer consumes its first few points of travel.
    private var fromEdge = false
    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        fromEdge = touch.location(in: view).x < SessionSidebar.swipeEdge
        return open || fromEdge
    }

    /// In from the left edge, and back from anywhere on the list.
    func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        guard let pan = gesture as? UIPanGestureRecognizer, presentedViewController == nil else { return false }
        let speed = pan.velocity(in: view)
        guard abs(speed.x) > abs(speed.y) * 1.5 else { return false }
        return open ? speed.x < 0 : speed.x > 0
    }
    /// The chat's marks at the edge take a finger as it lands: this still sees it go sideways.
    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        guard !open, other is UILongPressGestureRecognizer else { return false }
        hold = other
        return true
    }
    /// A page waits to scroll until it is known not to be this, which a finger that goes up or down says at once.
    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        guard other is UIPanGestureRecognizer, other.view is UIScrollView else { return false }
        return open || fromEdge
    }
}

/// Blurs what is under it: fully over its left quarter, then less and less to a third of that at its right, as ChatGPT's does.
/// The system's own filter of its progressive blurs, had from its blur view as BlurUIKit has it (Tim Oliver, MIT,
/// github.com/TimOliver/BlurUIKit), whose own view builds the filter anew for each radius and so cannot be animated.
final class ProgressiveBlurView: UIView {
    private static let radius: CGFloat = 21, name = "variableBlur"
    private let effect = UIVisualEffectView(effect: UIBlurEffect(style: .regular))
    private var installed = false
    /// How far out the list is, for a filter made anew.
    var out: CGFloat = 0

    /// What changes with how far out the list is.
    var parts: [(layer: CALayer, path: String, at: (CGFloat) -> CGFloat)] {
        install()
        // No such filter in this system: the system's even blur comes and goes instead.
        guard installed, let backdrop else { return [(layer, "opacity", { $0 })] }
        // It is sharp until it blurs, and coarse, which costs less, once nobody can tell.
        return [(backdrop.layer, "filters.\(Self.name).inputRadius", { $0 * Self.radius }), (backdrop.layer, "scale", Self.scale)]
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        addSubview(effect)
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (view: ProgressiveBlurView, _: UITraitCollection) in view.setNeedsLayout() }
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        effect.frame = bounds
        install()
    }

    private var backdrop: UIView? { effect.subviews.first { NSStringFromClass(type(of: $0)).lowercased().contains("backdrop") } }

    /// UIKit puts its own back whenever the look changes.
    private func install() {
        guard let backdrop else { return }
        let maker = NSSelectorFromString(["filter", "With", "Type:"].joined())
        guard let own = backdrop.layer.filters?.first as? NSObject, own.value(forKey: "name") as? String != Self.name, type(of: own).responds(to: maker), let mask = Self.mask,
              let made = (type(of: own) as AnyObject).perform(maker, with: Self.name)?.takeUnretainedValue() as? NSObject else { return }
        made.setValue(out * Self.radius, forKey: "inputRadius")
        made.setValue(mask, forKey: "inputMaskImage")
        made.setValue(true, forKey: "inputNormalizeEdges")
        made.setValue(Self.name, forKey: "name")
        backdrop.layer.filters = [made]
        backdrop.layer.setValue(Self.scale(out), forKey: "scale")
        installed = true
        for tint in effect.subviews where tint !== backdrop { tint.isHidden = true }
    }

    private static func scale(_ out: CGFloat) -> CGFloat { 1 - 0.6 * out }

    /// How much of the radius each column has, in its alpha.
    private static let mask: CGImage? = {
        guard let page = CGContext(data: nil, width: 256, height: 4, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        for x in 0..<256 {
            let along = CGFloat(x) / 255
            page.setFillColor(CGColor(gray: 0, alpha: 1 - max(0, along - 0.25) / 0.75 * 0.67))
            page.fill(CGRect(x: x, y: 0, width: 1, height: 4))
        }
        return page.makeImage()
    }()
}
