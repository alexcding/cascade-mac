import SwiftUI
import UIKit

/// The conversation, drawn by the view the Mac shares, under everything else on the screen. The page's bars lie over it and
/// it passes behind them, blurred by the system's own soft edges.
struct ChatRowsView: UIViewControllerRepresentable {
    let thread: String
    /// Nil until it is known.
    let snapshot: String?
    let revision: String
    /// Sent and not in the snapshot yet, and how many were ever sent from here.
    let sending: [SentMessage], sends: Int
    /// What the page's bars and the keyboard cover.
    let insets: EdgeInsets
    /// Something is over it until this chat is there, which is told.
    let covered: Bool, arrived: () -> Void
    /// Whether the Mac has more of it, before the first message here.
    enum Older { case none, more, loading, failed }
    let older: Older, loadOlder: () -> Void
    let steps: ChatSteps?
    /// It cannot be drawn.
    let failed: () -> Void
    @Binding var renderedRevision: String?
    @Binding var away: Bool
    let jumps: Int
    @ScaledMetric(relativeTo: .body) private var scale: CGFloat = 1
    @AppStorage("chat.fontSize") private var fontSize = 17
    @Environment(\.openURL) private var openURL

    init(thread: String, snapshot: String?, revision: String, sending: [SentMessage], sends: Int, insets: EdgeInsets, covered: Bool = false, arrived: @escaping () -> Void = {}, older: Older = .none, loadOlder: @escaping () -> Void = {}, steps: ChatSteps? = nil, renderedRevision: Binding<String?>, away: Binding<Bool>,
         jumps: Int, failed: @escaping () -> Void) {
        self.thread = thread
        self.snapshot = snapshot
        self.revision = revision
        self.sending = sending
        self.sends = sends
        self.insets = insets
        self.covered = covered
        self.arrived = arrived
        self.older = older
        self.loadOlder = loadOlder
        self.steps = steps
        self.failed = failed
        self.jumps = jumps
        _renderedRevision = renderedRevision
        _away = away
    }

    func makeUIViewController(context: Context) -> ChatRowsController { ChatRowsController(rune: RuneChat.shared!) }

    func updateUIViewController(_ controller: ChatRowsController, context: Context) {
        controller.onAway = { if away != $0 { away = $0 } }
        controller.onRendered = { [thread] in if $0 == thread { renderedRevision = $1 } }
        controller.onFailed = failed
        controller.onLink = { openURL($0) }
        controller.steps = steps
        controller.fontSize = $fontSize
        controller.textSize = CGFloat(fontSize) * scale
        controller.take(insets)
        controller.take(jumps: jumps, sends: sends, of: thread)
        controller.onArrived = { [thread] in if $0 == thread { arrived() } }
        if covered { controller.covered = true }
        controller.take(thread: thread, snapshot: snapshot, revision: revision, sending: sending)
        controller.covered = covered
        controller.onOlder = loadOlder
        controller.older = older
    }

    static func dismantleUIViewController(_ controller: ChatRowsController, coordinator: ()) { controller.rest() }
}

/// UIKit scrolls and Rune draws: a real scroll view has the finger, the fling, the bounce and the bars' soft edges, and
/// Rune's view stays in its window, drawing the page at the final scroll offset before UIKit commits, so both reach
/// the screen in one frame. When the page follows the reply and how it glides after it are Alma's
/// (`Chat/ChatCollectionView.swift`, MIT; `crates/cascade-chat-view/SOURCES.md`).
@MainActor
final class ChatRowsController: UIViewController, UIScrollViewDelegate, UIGestureRecognizerDelegate, @MainActor UIEditMenuInteractionDelegate {
    /// How near the end counts as being there, and as having come back to it.
    private static let near: CGFloat = 48, there: CGFloat = 4
    /// The furthest a page glides, in screens; from further it goes at once.
    private static let glides: CGFloat = 0.5
    /// After a message was sent it glides from further: that many screens, and from beyond them over the last of the way
    /// (Alma's `scrollToEnd`).
    private static let sentGlides: CGFloat = 1.5, sentRest: CGFloat = 0.4
    /// A chat that opened is put at its end, not glided there, for as long as its bars and its text take to settle.
    private static let settles: CFTimeInterval = 0.6
    /// How long after it opened what the Mac answers is what was written while it was not looked at.
    private static let catchesUp: CFTimeInterval = 3
    /// How many screens of older messages are kept laid out over what is on screen.
    private static let ahead: CGFloat = 3

    var onAway: ((Bool) -> Void)?
    var onRendered: ((_ thread: String, _ revision: String) -> Void)?
    var onFailed: (() -> Void)?
    var onArrived: ((_ thread: String) -> Void)?
    /// While it is covered the chat before stays, so there is no empty page behind what covers it.
    var covered = false { didSet { if oldValue, !covered, shownThread == nil || revealing { scroller.alpha = 0 } } }
    var onLink: ((URL) -> Void)?
    /// Those of the chat shown.
    var steps: ChatSteps?
    /// Older messages are asked for as the reader comes near the first; they are waited for over it, with a wheel once that takes long enough to see it.
    var onOlder: (() -> Void)?
    var older = ChatRowsView.Older.none {
        didSet {
            guard older != oldValue else { return }
            slow?.cancel()
            slow = older == .loading ? Task { [weak self] in
                try? await Task.sleep(for: ChatSteps.late)
                if !Task.isCancelled { self?.wheel.alpha = 1 }
            } : nil
            // Not `isHidden`, which it sets itself as it starts to turn.
            wheel.alpha = 0
            wake()
        }
    }
    private var slow: Task<Void, Never>?
    private let wheel = UIActivityIndicatorView(style: .medium), again = UIButton(configuration: .plain())
    private var bars = UIEdgeInsets.zero, room: CGFloat = 0
    var fontSize: Binding<Int>?
    var textSize: CGFloat = 17 { didSet { if textSize != oldValue { rune.size(Float(textSize)); wake() } } }

    private final class Scroller: UIScrollView {
        var laidOut: (() -> Void)?
        override func layoutSubviews() { super.layoutSubviews(); laidOut?() }
    }

    private let rune: RuneChat
    private let scroller = Scroller()
    private var thread: String?, revision: String?, snapshot: String?, sending: [SentMessage] = []
    private var reading: Task<Void, Never>?
    /// The rows given to the view, and those waiting for it to be this chat's.
    private var shownThread: String?, shownRevision: String?
    private var waiting: (rows: ChatRowsBridge.Rows, thread: String, revision: String?)?
    private var toRender: String?
    private var jumps: Int?, sends: (count: Int, thread: String)?
    private var openedAt: CFTimeInterval = 0, sentAt: CFTimeInterval = 0
    /// There may be more of the chat over what is laid out.
    private var filling = false
    /// A chat that opened is drawn, and seen from the next beat on: until then the screen may still have the one before.
    private var revealing = false

    private var link: UIUpdateLink?
    private var beat: CFTimeInterval = 0
    /// Time gone by that Rune has not been told of, and whether it has a frame to draw.
    private var owed: CFTimeInterval = 0
    private var stale = true
    #if DEBUG
    var onFrame: (() -> Void)?
    #endif
    private var onScreen = false
    private var sent = CGPoint(x: CGFloat.nan, y: 0)

    private var follow = true, away = false, opening = true
    /// The chat opened as last seen here and the Mac has yet to say how it is now; and that is what is being laid out.
    private var behind = false, catching = false
    private var gliding = false, glideLast: CFTimeInterval = 0, glideAt: CGFloat = 0, velocity = 0.0
    /// The scroll view is being moved by us, not by a finger.
    private var programmatic = false
    private var laying = false
    private var lastY: CGFloat = 0, lastContent: CGFloat = 0, lastHeight: CGFloat = 0, lastInset = UIEdgeInsets.zero

    private var railHold: UILongPressGestureRecognizer?
    private var railAnimating = false
    private var railPick: Int32 = -1
    private let railTick = UISelectionFeedbackGenerator()
    private var pinchStart = 0

    private lazy var menu = UIEditMenuInteraction(delegate: self)
    private var grip: UILongPressGestureRecognizer?, holding: UILongPressGestureRecognizer?
    /// Which end of the selected text a finger has: nil none, or it is still selecting; and where the finger is.
    private var end: Bool?, finger: CGPoint?
    private var selecting = false
    private var loupe: UITextLoupeSession?
    private let picked = UIImpactFeedbackGenerator(style: .light)

    init(rune: RuneChat) { self.rune = rune; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError() }

    private var owns: Bool { rune.controller?.parent === self }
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
        // The chat is blurred under the top bar alone.
        scroller.bottomEdgeEffect.isHidden = true
        scroller.delegate = self
        scroller.laidOut = { [weak self] in self?.scrolled() }
        wheel.accessibilityLabel = "Loading older messages"
        wheel.alpha = 0
        scroller.addSubview(wheel)
        // The words the Mac's has.
        again.setTitle("Couldn’t load older messages. Try again", for: .normal)
        again.configuration?.baseForegroundColor = .secondaryLabel
        again.configuration?.titleTextAttributesTransformer = .init { var words = $0; words.font = .preferredFont(forTextStyle: .footnote); return words }
        again.titleLabel?.adjustsFontSizeToFitWidth = true
        again.titleLabel?.numberOfLines = 1
        again.isHidden = true
        again.addAction(UIAction { [weak self] _ in self?.askOlder() }, for: .touchUpInside)
        scroller.addSubview(again)
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.cancelsTouchesInView = false
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(railed(_:)))
        hold.allowableMovement = 14
        hold.delegate = self
        railHold = hold
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
        let grip = UILongPressGestureRecognizer(target: self, action: #selector(gripped(_:)))
        grip.minimumPressDuration = 0
        grip.delegate = self
        self.grip = grip
        let holding = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
        holding.minimumPressDuration = 0.4
        holding.delegate = self
        self.holding = holding
        // UIKit keeps vertical scroll physics. Only horizontal drags are
        // delivered to Rune's code and table viewports.
        let horizontal = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        horizontal.maximumNumberOfTouches = 1
        horizontal.delegate = self
        scroller.panGestureRecognizer.require(toFail: horizontal)
        for gesture in [tap, hold, pinch, grip, holding, horizontal] { scroller.addGestureRecognizer(gesture) }
        view.addSubview(scroller)
        view.addInteraction(menu)
    }

    // A split view can load a temporary detail while resizing. Only a chat that appears takes the shared canvas.
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        claim()
        give()
        reread()
    }
    /// From the first of its way in: a chat pushed over the list is seen as it comes, not once it is there.
    override func viewIsAppearing(_ animated: Bool) { super.viewIsAppearing(animated); onScreen = true; wake() }
    override func viewDidAppear(_ animated: Bool) { super.viewDidAppear(animated); onScreen = true; wake() }
    /// A swipe back to the list that began on the bars at the edge takes the finger from them.
    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if let railHold { railHold.isEnabled = false; railHold.isEnabled = true }
    }
    override func viewDidDisappear(_ animated: Bool) { super.viewDidDisappear(animated); rest() }
    func rest() { onScreen = false; link?.isEnabled = false; link = nil }

    /// Rune has one view: the chat last shown has it.
    private func claim() {
        guard isViewLoaded, let controller = rune.controller else { return }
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
        rune.acted = { [weak self] in self?.did($0) }
        rune.stirred = { [weak self] in self?.wake() }
        rune.size(Float(textSize))
        rune.cover(Float(bars.top), Float(bars.bottom))
    }

    private func pin() {
        guard owns, let drawn = rune.controller?.view else { return }
        let frame = CGRect(origin: scroller.contentOffset, size: scroller.bounds.size)
        if drawn.frame != frame { UIView.performWithoutAnimation { drawn.frame = frame } }
    }

    // MARK: What it is given

    func take(thread: String, snapshot: String?, revision: String, sending: [SentMessage]) {
        guard self.thread != thread || self.revision != revision || self.sending != sending || (self.snapshot == nil) != (snapshot == nil) else { return }
        if self.thread != thread { clear() }
        self.thread = thread
        self.snapshot = snapshot
        self.revision = revision
        self.sending = sending
        if snapshot != nil { read() } else { clear() }
    }

    /// Another chat was picked, or this one has nothing any more: what is shown goes, at once unless it is covered, and what
    /// comes is loaded from nothing.
    private func clear() {
        cancelRailJump()
        reading?.cancel()
        waiting = nil
        shownThread = nil
        revealing = false
        gliding = false
        filling = false
        deselect()
        if !covered { scroller.alpha = 0 }
    }

    /// Reads the snapshot into rows, off the main thread; only the newest one's are shown.
    private func read() {
        guard let thread, let revision, let snapshot else { return }
        let sending = sending
        reading?.cancel()
        reading = Task { [weak self] in
            let rows = await ChatRowsBridge.shared.load(snapshot, revision: revision, of: thread, sending: sending)
            guard !Task.isCancelled, let self else { return }
            guard let rows else { onFailed?(); return }
            waiting = (rows, thread, revision)
            give()
            await askForSteps(of: thread)
        }
    }
    /// What is in the steps that were opened comes into them once it is here.
    private func askForSteps(of thread: String) async {
        await steps?.ask(for: thread) { [weak self] made in
            Task { [weak self] in
                guard let rows = await made(), let self, shownThread == thread else { return }
                waiting = (rows, thread, nil)
                give()
            }
        }
    }
    /// Another chat had the view, and the script, since.
    private func reread() { if thread != nil, shownThread != thread, waiting == nil { read() } }

    private func give() {
        guard owns, let next = waiting else { return }
        waiting = nil
        let fresh = shownThread != next.thread
        shownThread = next.thread
        if fresh { open() } else if let revision = next.revision, revision != shownRevision { catchUp() }
        if let revision = next.revision { shownRevision = revision }
        // It keeps its place over what changes: that is where the page is now, not where it was last drawn, a fling ago.
        if !fresh, !follow, !opening { place() }
        rune.show(next.rows, fresh: fresh)
        filling = true
        if let revision = next.revision { toRender = revision }
        if !fresh, !follow { hold() }
        wake()
    }

    /// A chat is loaded: it is there at its end, with nothing moving.
    private func open() {
        deselect()
        opening = true
        behind = true
        catching = false
        gliding = false
        follow = true
        openedAt = CACurrentMediaTime()
        sent.x = .nan
        setAway(false)
        // A fling in the chat before would go on in this one, and leave it somewhere over its end.
        scroller.stopScrollingAndZooming()
        programmatic = false
        if scroller.isDragging { scroller.panGestureRecognizer.isEnabled = false; scroller.panGestureRecognizer.isEnabled = true }
    }

    /// What was written while the chat was not looked at belongs to how it opens: it is at its new end at once, not glided there.
    private func catchUp() {
        guard behind else { return }
        behind = false
        catching = follow && !moving && CACurrentMediaTime() - openedAt < Self.catchesUp && CACurrentMediaTime() - sentAt > 1
        if catching { gliding = false }
    }

    /// Lays out more of the chat over what it has; what is on screen stays there.
    private func fill(all: Bool = false) {
        guard filling, owns, shownThread != nil, !opening else { return }
        let added = CGFloat(rune.more(all))
        guard added >= 0 else { filling = false; return }
        programmatic = true
        // A page shorter than the screen stands at its top: with more over it, it is at its end.
        let short = maxY <= minY
        var y = scroller.contentOffset.y + added
        scroller.contentSize.height += added
        if short { y = maxY }
        scroller.contentOffset.y = y
        lastY = y
        lastContent = scroller.contentSize.height
        programmatic = false
        sent.x = .nan
        stale = true
    }

    /// The page stays on what is being read when rows over it came or went: the view knows where that is now.
    private func hold() {
        guard !opening, sent.y == 0, scroller.bounds.height > 0 else { return }
        _ = rune.frame(0)
        let height = CGFloat(rune.content()), y = CGFloat(rune.offset())
        guard height > 0 else { return }
        programmatic = true
        scroller.contentSize = CGSize(width: scroller.bounds.width, height: height)
        // Over the first row the view stands at 0 while the page is under its bar.
        if scroller.contentOffset.y > 0, abs(scroller.contentOffset.y - y) > 0.5 { scroller.contentOffset.y = min(maxY, y); lastY = scroller.contentOffset.y }
        programmatic = false
        lastContent = height
    }

    private func did(_ act: RuneChat.Act) {
        guard owns else { return }
        switch act {
        case .toggle(let key):
            // A turn's changes are looked at on the Mac.
            if key.hasPrefix("review:") { return }
            // What was pressed stays under the finger.
            follow = false
            gliding = false
            let thread = shownThread
            Task { [weak self] in
                guard let thread, let rows = await ChatRowsBridge.shared.toggle(key, of: thread), let self, shownThread == thread else { return }
                waiting = (rows, thread, nil)
                give()
                await askForSteps(of: thread)
            }
        case .link(let address):
            if let url = URL(string: address), ["https", "http"].contains(url.scheme?.lowercased() ?? "") { onLink?(url) }
        case .copied: UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
    }

    func take(jumps: Int, sends: Int, of thread: String) {
        defer { self.jumps = jumps; self.sends = (sends, thread) }
        if let was = self.sends, was.thread == thread, was.count != sends { sentNow() }
        guard let was = self.jumps, was != jumps else { return }
        cancelRailJump()
        gliding = false
        follow = true
        move(to: maxY, animated: !UIAccessibility.isReduceMotionEnabled)
    }

    /// To the end with what was sent, wherever the reader was.
    private func sentNow() {
        cancelRailJump()
        sentAt = CACurrentMediaTime()
        deselect()
        follow = true
        setAway(false)
        if scroller.isDecelerating { scroller.setContentOffset(scroller.contentOffset, animated: false) }
        let height = scroller.bounds.height
        if maxY - scroller.contentOffset.y > height * Self.sentGlides { move(to: maxY - height * Self.sentRest) }
        glide()
    }

    func take(_ insets: EdgeInsets) {
        loadViewIfNeeded()
        let next = UIEdgeInsets(top: insets.top, left: 0, bottom: insets.bottom, right: 0)
        guard abs(next.top - bars.top) > 0.5 || abs(next.bottom - bars.bottom) > 0.5 else { return }
        bars = next
        let y = scroller.contentOffset.y
        programmatic = true
        scroller.contentInset = UIEdgeInsets(top: next.top + room, left: 0, bottom: next.bottom, right: 0)
        scroller.verticalScrollIndicatorInsets = next
        // From where it was it glides to where its end now is.
        if !opening, scroller.contentOffset.y != y, follow || (y >= minY && y <= maxY) { scroller.contentOffset.y = y }
        programmatic = false
        if owns {
            rune.cover(Float(next.top), Float(next.bottom))
            sent.x = .nan
        }
        wake()
    }

    private func askOlder() { older = .loading; onOlder?() }

    /// Room over the first message for the wheel, or for what says that they could not be had. It goes once it is out of sight, or what the Mac last sent is shown and nothing
    /// of that is left to come over it.
    private func makeRoom() {
        let wanted: CGFloat = older == .none ? 0 : 44
        wheel.center = CGPoint(x: scroller.bounds.midX, y: -wanted / 2)
        again.isHidden = older != .failed
        if !again.isHidden { again.frame = CGRect(x: 0, y: -wanted, width: scroller.bounds.width, height: wanted) }
        guard wanted != room, wanted > 0 || scroller.contentOffset.y >= -bars.top
            || shownThread == thread && shownRevision == revision && !filling && !moving else { return }
        room = wanted
        if wanted > 0 { wheel.startAnimating() } else { wheel.stopAnimating() }
        let y = scroller.contentOffset.y
        programmatic = true
        scroller.contentInset.top = bars.top + wanted
        if scroller.contentOffset.y != y { scroller.contentOffset.y = y }
        programmatic = false
        scroller.setNeedsLayout()
    }

    // MARK: The beat

    /// Request the display's own rate. UIKit still sets the actual cadence
    /// according to input, power and thermal conditions.
    static func frameRate(for view: UIView) -> CAFrameRateRange {
        guard let screen = view.window?.windowScene?.screen else { return .default }
        let maximum = Float(screen.maximumFramesPerSecond)
        return CAFrameRateRange(minimum: min(60, maximum), maximum: maximum, preferred: maximum)
    }

    /// The beat runs while there is something to move or draw. It is UIKit's own update, where the scroll view moves too,
    /// and the last thing done before what changed goes to the screen.
    private func wake() {
        stale = true
        if isViewLoaded { scroller.setNeedsLayout() }
        guard onScreen else { return }
        if let link {
            if !link.isEnabled { beat = CACurrentMediaTime(); link.isEnabled = true }
            return
        }
        let link = UIUpdateLink(view: view)
        link.addAction(to: .beforeCATransactionCommit) { [weak self] link, info in
            if let self { tick(link, info.modelTime) } else { link.isEnabled = false }
        }
        link.preferredFrameRateRange = Self.frameRate(for: scroller)
        link.requiresContinuousUpdates = true
        link.isEnabled = true
        beat = CACurrentMediaTime()
        self.link = link
    }

    private func tick(_ link: UIUpdateLink, _ now: CFTimeInterval) {
        guard owns else { return }
        owed += max(0, min(0.1, now - beat))
        beat = now
        // Its last replies are read first: what is seen of it is all there, at its end.
        if revealing {
            revealing = false
            scroller.alpha = 1
            if let shownThread { DispatchQueue.main.async { [weak self] in self?.onArrived?(shownThread) } }
        }
        if gliding { glide(now) }
        // Its latest is all that is laid out, and what is older as the reader comes near it: at once a screen from the first of
        // it, and some screens ahead while nothing else goes on.
        let over = scroller.contentOffset.y / max(1, scroller.bounds.height)
        let short = filling && over < Self.ahead
        if short, !revealing, over < 1 || !moving && !gliding && now - openedAt > Self.settles { fill() }
        // All that is here is laid out and the first of it is within two screens, as in the Mac app: the Mac is asked for more.
        if older == .more, !filling, shownThread != nil, !opening, !revealing, over < 2 { askOlder() }
        makeRoom()
        drift()
        guard stale || gliding || moving || short || revealing || finger != nil else { link.isEnabled = false; return }
        stale = true
        layOut()
    }

    /// UIKit may lay out the scroll view several times per update, even without a drag.
    /// Keep the canvas pinned and let the update link draw the final position once.
    /// The first layout still needs to measure the page before revealing it.
    private func scrolled() {
        if link?.isEnabled == true, !opening { pin(); stale = true } else { layOut() }
    }

    /// Rune is told where the page is, on a whole pixel.
    private func place() {
        let y = scroller.contentOffset.y
        let bottom = max(-bars.top, scroller.contentSize.height + bars.bottom - scroller.bounds.height)
        let on = min(bottom, max(-bars.top, y))
        let pixels = max(1, traitCollection.displayScale)
        let to = CGPoint(x: (on * pixels).rounded() / pixels, y: ((y - on) * pixels).rounded() / pixels)
        if to != sent { sent = to; rune.scroll(Float(to.x), Float(to.y)) }
    }
    private func draw() {
        // A chat that opens stands at its end by itself; where the page still is, is where the one before was.
        if !opening { place() }
        let past = owed
        owed = 0
        stale = rune.frame(Float(past))
    }

    private func layOut() {
        guard owns, !laying, scroller.bounds.height > 0 else { return }
        laying = true
        defer { laying = false }
        pin()
        guard shownThread != nil else { return }
        draw()
        let height = CGFloat(rune.content())
        guard height > 0 else { return }
        let size = CGSize(width: scroller.bounds.width, height: height)
        if abs(height - scroller.contentSize.height) > 0.25 || scroller.contentSize.width != size.width {
            programmatic = true
            // Made shorter, the scroll view may move the page itself: it goes by what came over it from where it was.
            let was = scroller.contentOffset.y
            scroller.contentSize = size
            // A long reply is read behind the page, and is as tall as it is only then. The view stays on what it shows;
            // the page goes down by what came over that, or it would be somewhere else in the chat.
            let over = CGFloat(rune.offset()) - sent.x
            if !opening, !railAnimating, abs(over) > 0.5 {
                scroller.contentOffset.y = was + over
                lastY = scroller.contentOffset.y
                lastContent += over
                if gliding { glideAt += over }
            }
            programmatic = false
        }
        let y = scroller.contentOffset.y
        keepUp()
        catching = false
        // Put somewhere else in this very pass: drawn there.
        // Of two frames drawn in one pass the screen may show the first, so the next beat draws it again.
        if scroller.contentOffset.y != y || sent.x.isNaN { pin(); draw(); stale = true }
        #if DEBUG
        onFrame?()
        #endif
        if let revision = toRender {
            toRender = nil
            DispatchQueue.main.async { [weak self, shownThread] in if let shownThread { self?.onRendered?(shownThread, revision) } }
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
            revealing = true
            move(to: maxY)
            return
        }
        guard changed, !moving else { return }
        if follow {
            let to = maxY, far = to - scroller.contentOffset.y
            let now = CACurrentMediaTime()
            // With what it grew by, or with the bars and the keyboard as they come and go.
            let furthest = height * (now - sentAt < 1 ? Self.sentGlides : refitted ? 1 : Self.glides)
            // Measuring virtual rows can refine the end after the snapshot
            // was drawn. Stay pinned through those corrections. Only a new
            // snapshot or a change to the viewport should start a glide.
            let appended = grew && toRender != nil
            if appended || refitted, !catching, !revealing, abs(far) > 0.5, abs(far) <= furthest, now - openedAt > Self.settles { glide() } else if !gliding || abs(far) > furthest {
                gliding = false
                move(to: to)
            }
        } else if scroller.contentOffset.y > maxY + 1 { move(to: maxY) } else if scroller.contentOffset.y < minY - 1 { move(to: minY) }
        setAway(!follow && maxY - scroller.contentOffset.y > Self.near)
    }

    private func glide() {
        guard !UIAccessibility.isReduceMotionEnabled else { move(to: maxY); return }
        guard !gliding else { return }
        gliding = true
        glideAt = scroller.contentOffset.y
        glideLast = CACurrentMediaTime()
        velocity = 0
        wake()
    }

    private func glide(_ now: CFTimeInterval) {
        let to = maxY
        // The scroll view stands on whole pixels, and near the end a step is less than one: it would never get there.
        if abs(scroller.contentOffset.y - glideAt) > 1 { glideAt = scroller.contentOffset.y }
        let y = glideAt
        guard follow, !moving, abs(to - y) > 0.01 else {
            // What was sent is still on its way in.
            gliding = follow && !moving && now - sentAt < 0.25
            glideLast = now
            return
        }
        var next = rune.spring(y, &velocity, to, false, min(0.05, now - glideLast))
        if (next - to) * (y - to) <= 0 || abs(next - to) < 0.25 { next = to }
        glideLast = now
        glideAt = next
        programmatic = true
        scroller.contentOffset.y = next
        lastY = next
        programmatic = false
        if next == to { gliding = false }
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
        railAnimating = false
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
        if railAnimating {
            railAnimating = false
            if owns, !moving {
                let corrected = rune.finishRail()
                if corrected >= 0 {
                    sent.x = .nan
                    scroller.contentSize.height = CGFloat(rune.content())
                    move(to: CGFloat(corrected))
                    wake()
                }
            }
        } else if follow, !moving { move(to: maxY) }
        setAway(!follow && maxY - scrollView.contentOffset.y > Self.near)
    }
    private func cameToRest() {
        offerMenu()
        if maxY - scroller.contentOffset.y <= Self.there { follow = true; setAway(false) }
    }

    // MARK: Fingers

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        if selecting { deselect(); return }
        view.window?.endEditing(true)
        guard owns, let drawn = rune.controller?.view else { return }
        let at = gesture.location(in: drawn)
        rune.tap(Float(at.x), Float(at.y))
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

    func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        guard let pan = gesture as? UIPanGestureRecognizer else { return true }
        let velocity = pan.velocity(in: scroller)
        return abs(velocity.x) > abs(velocity.y)
    }

    /// The way back to the list, in the navigation the chat is pushed in.
    private func goesBack(_ gesture: UIGestureRecognizer) -> Bool {
        var navigation = navigationController
        while let one = navigation {
            if one.interactivePopGestureRecognizer === gesture || one.interactiveContentPopGestureRecognizer === gesture { return true }
            navigation = one.navigationController
        }
        return false
    }
    /// The bars at the edge take a finger as it lands: the way back still sees it go sideways.
    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        gesture === railHold && goesBack(other)
    }
    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldRequireFailureOf other: UIGestureRecognizer) -> Bool {
        // Further in, a finger that goes sideways moves a table or a block of code.
        gesture is UIPanGestureRecognizer && gesture.location(in: view).x < SessionSidebar.swipeEdge && goesBack(other)
    }

    @objc private func panned(_ pan: UIPanGestureRecognizer) {
        guard owns, let drawn = rune.controller?.view else { return }
        let at = pan.location(in: drawn)
        rune.pan(Float(at.x), Float(at.y), Float(pan.translation(in: drawn).x))
        pan.setTranslation(.zero, in: drawn)
        wake()
    }

    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if gesture === grip || gesture === holding {
            guard owns, let drawn = rune.controller?.view else { return false }
            let at = touch.location(in: drawn)
            let on = selecting ? rune.selectHandle(Float(at.x), Float(at.y)) : -1
            if gesture === grip { end = on >= 0 ? on == 1 : nil }
            return gesture === grip ? on >= 0 : on < 0
        }
        guard gesture === railHold else { return true }
        guard owns, let drawn = rune.controller?.view else { return false }
        var at = [Float](repeating: 0, count: 4)
        guard rune.rail(&at) else { return false }
        let point = touch.location(in: drawn)
        let strip = CGRect(x: CGFloat(at[0]), y: CGFloat(at[1]), width: CGFloat(at[2]), height: CGFloat(at[3]))
        guard strip.contains(point) else { return false }
        // On the bars themselves a drag takes them at once, as the Mac's pointer does; beside them, over the text's edge, after a hold.
        railHold?.minimumPressDuration = point.x < strip.minX + 20 ? 0 : 0.22
        return true
    }

    @objc private func railed(_ gesture: UILongPressGestureRecognizer) {
        guard owns, let drawn = rune.controller?.view else { return }
        railTouch(gesture.state, at: gesture.location(in: drawn))
    }

    func railTouch(_ state: UIGestureRecognizer.State, at: CGPoint) {
        let phase: UInt8
        switch state {
        case .began:
            phase = 0
            cancelRailJump()
            // The finger is the rail's from here, not the page's.
            stopPan()
            railTick.prepare()
            // Any message may be gone to.
            fill(all: true)
        case .changed: phase = 1
        case .ended: phase = 2
        default: phase = 3
        }
        let was = railPick
        let to = rune.railTouch(phase, Float(at.x), Float(at.y), &railPick)
        if phase < 2, railPick != was, railPick >= 0 { railTick.selectionChanged() }
        if to >= 0 { jumpToRail(CGFloat(to)) }
        wake()
    }

    private func cancelRailJump() {
        guard railAnimating else { return }
        railAnimating = false
        scroller.stopScrollingAndZooming()
        programmatic = false
    }

    private func jumpToRail(_ target: CGFloat) {
        gliding = false
        follow = false
        // UIKit animates to the initial estimate. Re-resolve the key only
        // on completion, since changing contentOffset mid-flight stops it.
        sent.x = .nan
        scroller.contentSize.height = CGFloat(rune.content())
        let y = min(maxY, max(minY, target))
        railAnimating = !UIAccessibility.isReduceMotionEnabled && abs(scroller.contentOffset.y - y) > 0.5
        move(to: y, animated: railAnimating)
    }

    private func stopPan() {
        scroller.panGestureRecognizer.isEnabled = false
        scroller.panGestureRecognizer.isEnabled = true
    }

    // MARK: Selecting text. The view selects and draws the ends; the magnifier and the menu are the system's.

    /// A finger that rests on text selects the word, and more as it moves.
    @objc private func held(_ gesture: UILongPressGestureRecognizer) {
        guard owns, let drawn = rune.controller?.view else { return }
        let at = gesture.location(in: drawn)
        switch gesture.state {
        case .began:
            menu.dismissMenu()
            selecting = rune.select(0, Float(at.x), Float(at.y))
            guard selecting else { return }
            begin(at, in: drawn)
        case .changed where finger != nil:
            finger = at
            _ = rune.select(1, Float(at.x), Float(at.y))
            loupe?.move(to: at, withCaretRect: .null, trackingCaret: false)
        case .ended, .cancelled, .failed:
            guard finger != nil else { return }
            selecting = rune.select(2, Float(at.x), Float(at.y))
            letGo()
        default: break
        }
        wake()
    }

    /// One of its two ends is dragged.
    @objc private func gripped(_ gesture: UILongPressGestureRecognizer) {
        guard owns, let drawn = rune.controller?.view, let end else { return }
        let at = gesture.location(in: drawn)
        switch gesture.state {
        case .began:
            menu.dismissMenu()
            rune.selectDrag(0, end, Float(at.x), Float(at.y))
            begin(at, in: drawn)
        case .changed:
            finger = at
            rune.selectDrag(1, end, Float(at.x), Float(at.y))
            loupe?.move(to: at, withCaretRect: .null, trackingCaret: false)
        default:
            rune.selectDrag(2, end, Float(at.x), Float(at.y))
            self.end = nil
            letGo()
        }
        wake()
    }

    private func begin(_ at: CGPoint, in drawn: UIView) {
        stopPan()
        follow = false
        gliding = false
        finger = at
        picked.impactOccurred()
        loupe = UITextLoupeSession.begin(at: at, fromSelectionWidgetView: nil, in: drawn)
    }

    private func letGo() {
        finger = nil
        loupe?.invalidate()
        loupe = nil
        // Where it ended up is known once it is drawn.
        DispatchQueue.main.async { [weak self] in self?.offerMenu() }
    }

    /// A finger that selects near an edge takes the page along.
    private func drift() {
        guard let finger, !moving else { return }
        let top = bars.top + 44, bottom = scroller.bounds.height - inset.bottom - 44
        let by = finger.y < top ? max(-12, (finger.y - top) / 4) : finger.y > bottom ? min(12, (finger.y - bottom) / 4) : 0
        guard by != 0 else { return }
        move(to: scroller.contentOffset.y + by)
        if let end { rune.selectDrag(1, end, Float(finger.x), Float(finger.y)) } else { _ = rune.select(1, Float(finger.x), Float(finger.y)) }
    }

    private func deselect() {
        guard selecting else { return }
        selecting = false
        menu.dismissMenu()
        rune.selectAll(false)
        wake()
    }

    private func offerMenu() {
        guard selecting, finger == nil, owns, let drawn = rune.controller?.view else { return }
        scroller.setNeedsLayout()
        scroller.layoutIfNeeded()
        guard let frame = rune.selectionFrame else { return }
        let at = view.convert(CGPoint(x: frame.midX, y: frame.minY), from: drawn)
        menu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: at))
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration, suggestedActions: [UIMenuElement]) -> UIMenu? {
        UIMenu(children: [
            UIAction(title: String(localized: "Copy")) { [weak self] _ in
                guard let self else { return }
                let words = rune.selectedText
                if !words.isEmpty { UIPasteboard.general.string = words }
                deselect()
            },
            UIAction(title: String(localized: "Select All")) { [weak self] _ in
                guard let self else { return }
                rune.selectAll(true)
                wake()
                DispatchQueue.main.async { self.offerMenu() }
            },
        ])
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, targetRectFor configuration: UIEditMenuConfiguration) -> CGRect {
        guard let drawn = rune.controller?.view, let frame = rune.selectionFrame else { return .null }
        // Clear of the ends' knobs.
        return view.convert(frame.insetBy(dx: 0, dy: -14), from: drawn)
    }
}
