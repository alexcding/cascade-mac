import SwiftUI
import UIKit

/// The conversation, drawn by the view the Mac shares, under everything else on the screen. The page's bars lie over it and
/// it passes behind them, blurred by the system's own soft edges.
struct ChatRowsView: UIViewControllerRepresentable {
    let thread: String
    let snapshot: String
    let revision: String
    /// What the page's bars and the keyboard cover.
    let insets: EdgeInsets
    /// It cannot be drawn: the web page has it instead.
    let failed: () -> Void
    @Binding var renderedRevision: String?
    @Binding var away: Bool
    let jumps: Int
    @ScaledMetric(relativeTo: .body) private var scale: CGFloat = 1
    @AppStorage("chat.fontSize") private var fontSize = 20
    @Environment(\.openURL) private var openURL

    init(thread: String, snapshot: String, revision: String, insets: EdgeInsets, renderedRevision: Binding<String?>, away: Binding<Bool>,
         jumps: Int, failed: @escaping () -> Void) {
        self.thread = thread
        self.snapshot = snapshot
        self.revision = revision
        self.insets = insets
        self.failed = failed
        self.jumps = jumps
        _renderedRevision = renderedRevision
        _away = away
    }

    func makeUIViewController(context: Context) -> ChatRowsController { ChatRowsController(gpui: GPUIChat.shared!) }

    func updateUIViewController(_ controller: ChatRowsController, context: Context) {
        controller.onAway = { if away != $0 { away = $0 } }
        controller.onRendered = { renderedRevision = $0 }
        controller.onFailed = failed
        controller.onLink = { openURL($0) }
        controller.fontSize = $fontSize
        controller.textSize = CGFloat(fontSize) * scale
        controller.take(insets)
        controller.take(thread: thread, snapshot: snapshot, revision: revision)
        controller.take(jumps: jumps)
    }

    static func dismantleUIViewController(_ controller: ChatRowsController, coordinator: ()) { controller.rest() }
}

/// UIKit scrolls and GPUI draws: a real scroll view has the finger, the fling, the bounce and the bars' soft edges, and
/// GPUI's view stays in its window, drawing the page where the scroll view says it is, in its own layout pass, so both reach
/// the screen in one frame. When the page follows the reply and how it glides after it are Alma's
/// (`Chat/ChatCollectionView.swift`, MIT; `crates/cascade-chat-view/SOURCES.md`).
@MainActor
final class ChatRowsController: UIViewController, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    /// How near the end counts as being there, and as having come back to it.
    private static let near: CGFloat = 48, there: CGFloat = 4
    /// The furthest a page glides, in screens; from further it goes at once.
    private static let glides: CGFloat = 0.5

    var onAway: ((Bool) -> Void)?
    var onRendered: ((String) -> Void)?
    var onFailed: (() -> Void)?
    var onLink: ((URL) -> Void)?
    var fontSize: Binding<Int>?
    var textSize: CGFloat = 20 { didSet { if textSize != oldValue { gpui.size(Float(textSize)); wake() } } }

    private final class Scroller: UIScrollView {
        var laidOut: (() -> Void)?
        override func layoutSubviews() { super.layoutSubviews(); laidOut?() }
    }

    private let gpui: GPUIChat
    private let scroller = Scroller()
    private var thread: String?, revision: String?, snapshot = ""
    private var reading: Task<Void, Never>?
    /// The rows given to the view, and those waiting for it to be this chat's.
    private var shownThread: String?
    private var waiting: (rows: String, thread: String, revision: String?)?
    private var toRender: String?
    private var jumps: Int?

    private var link: CADisplayLink?
    private var beat: CFTimeInterval = 0
    /// Time gone by that GPUI has not been told of, and whether it has a frame to draw.
    private var owed: CFTimeInterval = 0
    private var stale = true
    private var onScreen = false
    private var sent = CGPoint(x: CGFloat.nan, y: 0)

    private var follow = true, away = false, opening = true
    private var gliding = false, glideLast: CFTimeInterval = 0, velocity = 0.0
    /// The scroll view is being moved by us, not by a finger.
    private var programmatic = false
    private var laying = false
    private var lastY: CGFloat = 0, lastContent: CGFloat = 0, lastHeight: CGFloat = 0, lastInset = UIEdgeInsets.zero

    private var railHold: UILongPressGestureRecognizer?
    private var railPick: Int32 = -1
    private let railTick = UISelectionFeedbackGenerator()
    private var pinchStart = 0

    init(gpui: GPUIChat) { self.gpui = gpui; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError() }

    private var owns: Bool { gpui.controller?.parent === self }
    private var inset: UIEdgeInsets { scroller.contentInset }
    private var minY: CGFloat { -inset.top }
    private var maxY: CGFloat { max(minY, scroller.contentSize.height + inset.bottom - scroller.bounds.height) }
    private var moving: Bool { scroller.isTracking || scroller.isDragging || scroller.isDecelerating }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        scroller.frame = view.bounds
        scroller.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scroller.backgroundColor = .clear
        scroller.alwaysBounceVertical = true
        scroller.contentInsetAdjustmentBehavior = .never
        scroller.keyboardDismissMode = .interactive
        scroller.panGestureRecognizer.allowedScrollTypesMask = .all
        scroller.topEdgeEffect.style = .soft
        scroller.bottomEdgeEffect.style = .soft
        scroller.delegate = self
        scroller.laidOut = { [weak self] in self?.layOut() }
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.cancelsTouchesInView = false
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(railed(_:)))
        hold.allowableMovement = 14
        hold.delegate = self
        railHold = hold
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
        for gesture in [tap, hold, pinch] { scroller.addGestureRecognizer(gesture) }
        view.addSubview(scroller)
        claim()
        NotificationCenter.default.addObserver(self, selector: #selector(opened), name: GPUIChat.ready, object: nil)
    }

    override func viewWillAppear(_ animated: Bool) { super.viewWillAppear(animated); claim(); reread() }
    override func viewDidAppear(_ animated: Bool) { super.viewDidAppear(animated); onScreen = true; wake() }
    override func viewDidDisappear(_ animated: Bool) { super.viewDidDisappear(animated); rest() }
    func rest() { onScreen = false; link?.invalidate(); link = nil }
    @objc private func opened() { claim(); give() }

    /// GPUI has one view: the chat last shown has it.
    private func claim() {
        guard isViewLoaded, let controller = gpui.controller else { return }
        if controller.parent !== self {
            controller.willMove(toParent: nil)
            controller.view.removeFromSuperview()
            controller.removeFromParent()
            addChild(controller)
            controller.view.autoresizingMask = []
            scroller.insertSubview(controller.view, at: 0)
            controller.didMove(toParent: self)
            shownThread = nil
            sent.x = .nan
            pin()
        }
        gpui.acted = { [weak self] in self?.did($0) }
        gpui.stirred = { [weak self] in self?.wake() }
        gpui.size(Float(textSize))
        gpui.cover(Float(inset.top), Float(inset.bottom))
    }

    private func pin() {
        guard owns, let drawn = gpui.controller?.view else { return }
        let frame = CGRect(origin: scroller.contentOffset, size: scroller.bounds.size)
        if drawn.frame != frame { UIView.performWithoutAnimation { drawn.frame = frame } }
    }

    // MARK: What it is given

    func take(thread: String, snapshot: String, revision: String) {
        guard self.thread != thread || self.revision != revision else { return }
        self.thread = thread
        self.snapshot = snapshot
        self.revision = revision
        read()
    }

    /// Reads the snapshot into rows, off the main thread; only the newest one's are shown.
    private func read() {
        guard let thread, let revision else { return }
        let snapshot = snapshot
        reading?.cancel()
        reading = Task { [weak self] in
            let rows = await ChatRows.shared.load(snapshot)
            guard !Task.isCancelled, let self else { return }
            guard let rows else { onFailed?(); return }
            waiting = (rows, thread, revision)
            give()
        }
    }
    /// Another chat had the view, and the script, since.
    private func reread() { if thread != nil, shownThread != thread, waiting == nil { read() } }

    private func give() {
        guard owns, let next = waiting else { return }
        waiting = nil
        let fresh = shownThread != next.thread
        shownThread = next.thread
        if fresh { opening = true; gliding = false; follow = true; setAway(false) }
        gpui.show(next.rows, fresh: fresh)
        if let revision = next.revision { toRender = revision }
        if !fresh, !follow { hold() }
        wake()
    }

    /// The page stays on what is being read when rows over it came or went: the view knows where that is now.
    private func hold() {
        guard !opening, sent.y == 0, scroller.bounds.height > 0 else { return }
        _ = gpui.frame(0)
        let height = CGFloat(gpui.content()), y = CGFloat(gpui.offset())
        guard height > 0 else { return }
        programmatic = true
        scroller.contentSize = CGSize(width: scroller.bounds.width, height: height)
        // Over the first row the view stands at 0 while the page is under its bar.
        if scroller.contentOffset.y > 0, abs(scroller.contentOffset.y - y) > 0.5 { scroller.contentOffset.y = min(maxY, y); lastY = scroller.contentOffset.y }
        programmatic = false
        lastContent = height
    }

    private func did(_ act: GPUIChat.Act) {
        guard owns else { return }
        switch act {
        case .toggle(let key):
            // What was pressed stays under the finger.
            follow = false
            gliding = false
            let thread = shownThread
            Task { [weak self] in
                guard let rows = await ChatRows.shared.toggle(key), let self, let thread, shownThread == thread else { return }
                waiting = (rows, thread, nil)
                give()
            }
        case .link(let address):
            if let url = URL(string: address), ["https", "http"].contains(url.scheme?.lowercased() ?? "") { onLink?(url) }
        case .copied: UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
    }

    func take(jumps: Int) {
        defer { self.jumps = jumps }
        guard let was = self.jumps, was != jumps else { return }
        gliding = false
        follow = true
        move(to: maxY, animated: !UIAccessibility.isReduceMotionEnabled)
    }

    func take(_ insets: EdgeInsets) {
        loadViewIfNeeded()
        let next = UIEdgeInsets(top: insets.top, left: 0, bottom: insets.bottom, right: 0)
        guard abs(next.top - inset.top) > 0.5 || abs(next.bottom - inset.bottom) > 0.5 else { return }
        let y = scroller.contentOffset.y
        programmatic = true
        scroller.contentInset = next
        scroller.verticalScrollIndicatorInsets = next
        if !opening, scroller.contentOffset.y != y, y >= minY, y <= maxY { scroller.contentOffset.y = y }
        programmatic = false
        if owns { gpui.cover(Float(next.top), Float(next.bottom)) }
        wake()
    }

    // MARK: The beat

    /// The display link runs while there is something to move or draw.
    private func wake() {
        stale = true
        if isViewLoaded { scroller.setNeedsLayout() }
        guard onScreen else { return }
        if let link {
            if link.isPaused { beat = CACurrentMediaTime(); link.isPaused = false }
            return
        }
        let link = CADisplayLink(target: Beat(self), selector: #selector(Beat.tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        beat = CACurrentMediaTime()
        self.link = link
    }

    private final class Beat: NSObject {
        weak var page: ChatRowsController?
        init(_ page: ChatRowsController) { self.page = page }
        @MainActor @objc func tick(_ link: CADisplayLink) { if let page { page.tick(link) } else { link.invalidate() } }
    }

    private func tick(_ link: CADisplayLink) {
        guard owns else { return }
        owed += max(0, min(0.1, link.targetTimestamp - beat))
        beat = link.targetTimestamp
        if gliding { glide(link.targetTimestamp) }
        guard stale || gliding || moving else { link.isPaused = true; return }
        stale = true
        scroller.setNeedsLayout()
    }

    /// GPUI is told where the page is, on a whole pixel, and draws.
    private func draw() {
        let y = scroller.contentOffset.y
        let on = min(max(0, scroller.contentSize.height - scroller.bounds.height), max(0, y))
        let pixels = max(1, traitCollection.displayScale)
        let to = CGPoint(x: (on * pixels).rounded() / pixels, y: ((y - on) * pixels).rounded() / pixels)
        if to != sent { sent = to; gpui.scroll(Float(to.x), Float(to.y)) }
        let past = owed
        owed = 0
        stale = gpui.frame(Float(past))
    }

    private func layOut() {
        guard owns, !laying, scroller.bounds.height > 0 else { return }
        laying = true
        defer { laying = false }
        pin()
        guard shownThread != nil else { return }
        draw()
        let height = CGFloat(gpui.content())
        guard height > 0 else { return }
        let size = CGSize(width: scroller.bounds.width, height: height)
        if abs(height - scroller.contentSize.height) > 0.25 || scroller.contentSize.width != size.width {
            programmatic = true
            scroller.contentSize = size
            programmatic = false
        }
        let y = scroller.contentOffset.y
        keepUp()
        // Put somewhere else in this very pass: drawn there.
        // Of two frames drawn in one pass the screen may show the first, so the next beat draws it again.
        if scroller.contentOffset.y != y || sent.x.isNaN { pin(); draw(); stale = true }
        if let revision = toRender {
            toRender = nil
            DispatchQueue.main.async { [weak self] in self?.onRendered?(revision) }
        }
    }

    // MARK: Following

    private func keepUp() {
        let content = scroller.contentSize.height, height = scroller.bounds.height
        let refitted = abs(height - lastHeight) > 0.5 || abs(inset.top - lastInset.top) > 0.5 || abs(inset.bottom - lastInset.bottom) > 0.5
        let grew = content > lastContent + 0.5
        let changed = abs(content - lastContent) > 0.5 || refitted
        lastContent = content; lastHeight = height; lastInset = inset
        if opening {
            opening = false
            move(to: maxY)
            return
        }
        guard changed, !moving else { return }
        if follow {
            let to = maxY, far = to - scroller.contentOffset.y
            if grew, !refitted, far > 0, far <= height * Self.glides, !UIAccessibility.isReduceMotionEnabled {
                guard !gliding else { return }
                gliding = true
                glideLast = CACurrentMediaTime()
                velocity = 0
                wake()
            } else {
                gliding = false
                move(to: to)
            }
        } else if scroller.contentOffset.y > maxY + 1 { move(to: maxY) } else if scroller.contentOffset.y < minY - 1 { move(to: minY) }
        setAway(!follow && maxY - scroller.contentOffset.y > Self.near)
    }

    private func glide(_ now: CFTimeInterval) {
        let to = maxY, y = scroller.contentOffset.y
        guard follow, !moving, to > y else { gliding = false; return }
        let next = min(maxY, max(minY, gpui.spring(y, &velocity, to, false, min(0.05, now - glideLast))))
        glideLast = now
        programmatic = true
        scroller.contentOffset.y = next
        lastY = next
        programmatic = false
        if next >= to { gliding = false }
    }

    private func move(to y: CGFloat, animated: Bool = false) {
        let y = min(maxY, max(minY, y))
        guard abs(scroller.contentOffset.y - y) > 0.5 else { return }
        programmatic = true
        scroller.setContentOffset(CGPoint(x: 0, y: y), animated: animated)
        lastY = y
        if !animated { programmatic = false }
        wake()
    }

    private func setAway(_ now: Bool) {
        guard away != now else { return }
        away = now
        DispatchQueue.main.async { [weak self] in self?.onAway?(now) }
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        gliding = false
        programmatic = false
        follow = false
        wake()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        let y = scrollView.contentOffset.y, left = maxY - y
        let fitting = opening || laying || abs(scrollView.contentSize.height - lastContent) > 0.5 || abs(scrollView.bounds.height - lastHeight) > 0.5
        if !fitting { setAway(left > Self.near && !gliding && !follow) }
        if !programmatic, !fitting, y < lastY - 1, left > Self.there { follow = false }
        lastY = y
        pin()
        wake()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate: Bool) { if !willDecelerate { cameToRest() } }
    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { cameToRest() }
    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        programmatic = false
        lastY = scrollView.contentOffset.y
        if follow, !moving { move(to: maxY) }
        setAway(!follow && maxY - scrollView.contentOffset.y > Self.near)
    }
    private func cameToRest() { if maxY - scroller.contentOffset.y <= Self.there { follow = true; setAway(false) } }

    // MARK: Fingers

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        view.window?.endEditing(true)
        guard owns, let drawn = gpui.controller?.view else { return }
        let at = gesture.location(in: drawn)
        gpui.tap(Float(at.x), Float(at.y))
        wake()
    }

    @objc private func pinched(_ gesture: UIPinchGestureRecognizer) {
        guard let fontSize else { return }
        switch gesture.state {
        case .began: pinchStart = fontSize.wrappedValue
        case .changed, .ended:
            let next = ChatTextSize.pinched(pinchStart, scale: gesture.scale)
            if fontSize.wrappedValue != next { fontSize.wrappedValue = next }
        case .cancelled: fontSize.wrappedValue = pinchStart
        default: break
        }
    }

    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gesture === railHold else { return true }
        guard owns, let drawn = gpui.controller?.view else { return false }
        var at = [Float](repeating: 0, count: 4)
        guard gpui.rail(&at) else { return false }
        let point = touch.location(in: drawn)
        let strip = CGRect(x: CGFloat(at[0]), y: CGFloat(at[1]), width: CGFloat(at[2]), height: CGFloat(at[3]))
        guard strip.contains(point) else { return false }
        // On the bars themselves a drag takes them at once, as the Mac's pointer does; beside them, over the text's edge, after a hold.
        railHold?.minimumPressDuration = point.x < strip.minX + 20 ? 0 : 0.22
        return true
    }

    @objc private func railed(_ gesture: UILongPressGestureRecognizer) {
        guard owns, let drawn = gpui.controller?.view else { return }
        let phase: UInt8
        switch gesture.state {
        case .began:
            phase = 0
            // The finger is the rail's from here, not the page's.
            scroller.panGestureRecognizer.isEnabled = false
            scroller.panGestureRecognizer.isEnabled = true
            railTick.prepare()
        case .changed: phase = 1
        case .ended: phase = 2
        default: phase = 3
        }
        let at = gesture.location(in: drawn), was = railPick
        let to = gpui.railTouch(phase, Float(at.x), Float(at.y), &railPick)
        if phase < 2, railPick != was, railPick >= 0 { railTick.selectionChanged() }
        if to >= 0 {
            gliding = false
            follow = false
            move(to: CGFloat(to), animated: !UIAccessibility.isReduceMotionEnabled)
        }
        wake()
    }
}
