import QuartzCore
import CoreImage
import SwiftUI
import Network

@MainActor @Observable final class RemoteBrowserModel {
    let display = BrowserVideoRenderer()
    @ObservationIgnored var present: (@MainActor (CIImage, @escaping BrowserVideoRenderer.Shown) throws -> Void)?
    private var presentation = UUID()
    /// How many pictures were given to the screen since `presentation` began, and the last of them it showed.
    private var drawn = 0
    private var shown = 0
    private(set) var presentedCursor: String?
    private var interactive = false
    private(set) var tabs = [RemoteBrowserFrame.Tab]()
    private(set) var tab: String?
    private(set) var error: String?
    private(set) var ready = false
    var size = CGSize.zero { didSet { if size != oldValue { look() } } }
    private(set) var cursor: String?
    private var document: String?
    var acceptsInput: Bool { interactive && presentedCursor != nil && presentedCursor == cursor }
    var viewOnly: Bool { ready && !interactive }
    var missedTap: String?
    private var rendered = CGSize.zero
    private var pending: (cursor: String, input: RemoteBrowserRequest.Input)?
    /// The last two, the newest first: a tap can be of the one before, when another came meanwhile.
    private var pictures = [(cursor: String, image: CIImage)]()
    /// Scrolling and zooming not sent yet, in points. Each request takes all there is, so a slow link takes
    /// bigger steps and never falls behind the finger.
    private var moved: (point: CGPoint, by: CGSize, zoom: CGFloat)?
    /// The Mac takes zooming and going sideways, as its pictures say; an older one refuses either.
    private var zooms = false
    private var coasting: Task<Void, Never>?
    /// A finger is down and may be about to tap: the picture it is on stays, or the tap would be of another.
    private(set) var touched = false
    private var pause: Task<Void, Never>?
    var lowData = false { didSet { if lowData != oldValue { look() } } }
    var retry = 0
    private var generation = 0
    /// Where a Mac pushes its pictures, while one does, and what was asked for on it.
    private var line: RemoteLine?
    private var view = RemoteLiveWord.View(tab: nil, width: 0, height: 0, lowData: false)
    private var looking: Task<Void, Never>?

    /// `tabs`: as they are known before the first picture tells them.
    init(tab: String? = nil, tabs: [RemoteBrowserFrame.Tab] = []) {
        self.tab = tab
        self.tabs = tabs
    }

    func select(_ id: String) {
        guard id != tab else { return }
        if error != nil { retry += 1 }
        pause?.cancel()
        reset()
        tab = id
        sayView()
    }

    /// The Mac picks the tab again: the one picked here is closed there.
    func forgetTab() {
        reset()
        tab = nil
    }

    func touch(_ down: Bool) {
        guard touched != down else { return }
        touched = down
        if down { coasting?.cancel() } else { pause?.cancel() }
        line?.say(.init(hold: down))
    }

    /// `seen` is the picture the finger went down on.
    func tap(at point: CGPoint, seen: String) {
        guard ready, interactive, pending == nil else { return }
        if let line {
            // The Mac has the pictures the finger may have seen, and looks for itself whether that is still there.
            if let input = input(at: point) { line.say(.init(input: input, seen: seen)) }
            return
        }
        guard let cursor, let input = input(at: point) else { return }
        guard looksTheSame(in: seen, at: input) else { missedTap = cursor; return }
        pending = (cursor, input)
        pause?.cancel()
    }

    /// Whether what is under the finger in picture `seen` is so in the newest one too.
    private func looksTheSame(in seen: String, at input: RemoteBrowserRequest.Input) -> Bool {
        if seen == cursor { return true }
        guard let now = pictures.first, let then = pictures.last, then.cursor == seen else { return false }
        return display.same(then.image, now.image, near: CGPoint(x: input.x, y: input.y), within: 44 / size.width)
    }

    /// Scrolls by `distance` points, down when positive.
    func scroll(at point: CGPoint, by distance: CGFloat) { move(at: point, by: CGSize(width: 0, height: distance)) }

    /// Zooms `zoom` times about `point`, then scrolls by `distance` points, to the right and down when positive.
    /// Unlike a tap it needs no picture to be of.
    func move(at point: CGPoint, by distance: CGSize, zoom: CGFloat = 1) {
        let across = zooms ? distance.width : 0, zoom = zooms && zoom.isFinite && zoom > 0 ? zoom : 1
        guard ready, interactive, across != 0 || distance.height != 0 || zoom != 1 else { return }
        let by = CGSize(width: across, height: distance.height)
        if let line {
            if let input = input(at: point, by: by, zoom: zoom) { line.say(.init(input: input)) }
            return
        }
        guard input(at: point) != nil else { return }
        moved = (point, CGSize(width: (moved?.by.width ?? 0) + across, height: (moved?.by.height ?? 0) + distance.height),
                 (moved?.zoom ?? 1) * zoom)
        pause?.cancel()
    }

    /// Goes on after a flick, slower and slower.
    func coast(at point: CGPoint, by distance: CGSize) {
        coasting?.cancel()
        guard hypot(distance.width, distance.height) > 20 else { return }
        coasting = Task { [weak self] in
            var left = distance
            while hypot(left.width, left.height) > 1 {
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                guard let self else { return }
                let step = CGSize(width: left.width * 0.09, height: left.height * 0.09)
                move(at: point, by: step)
                left = CGSize(width: left.width - step.width, height: left.height - step.height)
            }
        }
    }

    /// A tap at `point`, or with `by` what `move` does there. The Mac takes two views' worth at once, and ten times.
    private func input(at point: CGPoint, by distance: CGSize? = nil, zoom: CGFloat = 1) -> RemoteBrowserRequest.Input? {
        guard size == rendered, size.width > 0, size.height > 0 else { return nil }
        let x = point.x / size.width, y = point.y / size.height
        guard (0..<1).contains(x), (0..<1).contains(y) else { return nil }
        guard let distance else { return .init(x: x, y: y) }
        return .init(x: x, y: y, scroll: min(2, max(-2, distance.height / size.height)),
                     scrollX: distance.width == 0 ? nil : min(2, max(-2, distance.width / size.width)),
                     zoom: zoom == 1 ? nil : min(10, max(0.1, zoom)))
    }

    private func nextInput() -> RemoteBrowserRequest.Input? {
        defer { pending = nil }
        if let pending, pending.cursor == cursor { return pending.input }
        guard cursor != nil, interactive, let next = moved else { return nil }
        // The Mac takes two pages at once; the rest goes with the next.
        let step = CGSize(width: min(2 * size.width, max(-2 * size.width, next.by.width)),
                          height: min(2 * size.height, max(-2 * size.height, next.by.height)))
        moved = step == next.by ? nil
            : (next.point, CGSize(width: next.by.width - step.width, height: next.by.height - step.height), 1)
        return input(at: next.point, by: step, zoom: next.zoom)
    }

    private func reset() {
        pending = nil
        pictures = []
        moved = nil
        zooms = false
        coasting?.cancel()
        cursor = nil
        document = nil
        interactive = false
        presentation = UUID()
        (drawn, shown) = (0, 0)
        presentedCursor = nil
        ready = false
        missedTap = nil
        error = nil
    }

    /// Waits, or until there is something to send.
    private func rest(_ time: Duration) async {
        let sleeper = Task<Void, Never> { try? await Task.sleep(for: time) }
        pause = sleeper
        await withTaskCancellationHandler { await sleeper.value } onCancel: { sleeper.cancel() }
        if pause == sleeper { pause = nil }
    }

    /// Taps are taken once the screen shows the picture. It drops one now and then, and says so: a page that stands
    /// still brings no other, so the same one is drawn again, less and less often where nothing is shown at all.
    private func draw(_ image: CIImage, of cursor: String) throws {
        drawn += 1
        try draw(image, of: cursor, number: drawn, in: presentation)
    }
    private func draw(_ image: CIImage, of cursor: String, number: Int, in token: UUID, tries: Int = 0) throws {
        let done: BrowserVideoRenderer.Shown = { [weak self] made in
            guard let self, presentation == token else { return }
            if made {
                if number >= shown { (shown, presentedCursor) = (number, cursor) }
                return
            }
            guard number == drawn else { return }
            Task {
                if tries > 1 { try? await Task.sleep(for: .milliseconds(16 << min(tries, 6))) }
                guard self.presentation == token, number == self.drawn else { return }
                try? self.draw(image, of: cursor, number: number, in: token, tries: tries + 1)
            }
        }
        if let present { try present(image, done) } else { try display.show(image, done) }
    }

    /// Says on the line what is looked at now. A size still changing is said once it rests, as each begins afresh.
    private func look() {
        guard line != nil else { return }
        looking?.cancel()
        looking = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
            self?.sayView()
        }
    }
    private func sayView() {
        looking?.cancel()
        let viewport = RemoteBrowserRequest.viewport(size)
        guard let line, viewport != .zero else { return }
        let next = RemoteLiveWord.View(number: view.number, tab: tab, width: Int(viewport.width), height: Int(viewport.height), lowData: lowData)
        guard next != view else { return }
        reset()
        view = next
        view.number += 1
        rendered = size
        line.say(.init(view: view))
    }

    /// Shows what the Mac pushes. False when it has no such line: it is then asked for each picture.
    private func follow(task: String, open: RemoteLine.Open) async -> Bool {
        generation += 1
        let started = generation
        var losses = 0
        defer { if started == generation { line = nil; looking?.cancel(); presentation = UUID() } }
        while !Task.isCancelled, started == generation {
            do {
                let line = try open(task, .tabs)
                self.line = line
                reset()
                view = .init(number: view.number, tab: nil, width: 0, height: 0, lowData: false)
                sayView()
                var decoder = BrowserVideoDecoder(), decoding = view.number
                for try await told in line.told {
                    guard !Task.isCancelled, started == generation else { return true }
                    if told.refused != nil { return false }
                    if let error = told.error { throw RefusedByMac(errorDescription: error) }
                    guard let frame = told.picture, told.view == view.number else { continue }
                    if frame.unchanged == true {
                        if frame.missedTap == true { missedTap = frame.cursor }
                        if tabs != frame.tabs { tabs = frame.tabs }
                        if !frame.acceptsInput { coasting?.cancel() }
                        interactive = frame.acceptsInput
                        continue
                    }
                    if decoding != view.number { (decoder, decoding) = (BrowserVideoDecoder(), view.number) }
                    let image = try await decoder.decode(frame)
                    guard !Task.isCancelled, started == generation else { return true }
                    // Another view was asked for meanwhile.
                    guard told.view == view.number else { continue }
                    try draw(image, of: frame.cursor)
                    line.say(.init(shown: frame.cursor))
                    if frame.missedTap == true { missedTap = frame.cursor }
                    if tabs != frame.tabs { tabs = frame.tabs }
                    // The Mac's own choice, where none was made here, is no other view.
                    if tab == nil { (tab, view.tab) = (frame.tab, frame.tab) }
                    if document != frame.document || !frame.acceptsInput { coasting?.cancel() }
                    document = frame.document
                    interactive = frame.acceptsInput
                    zooms = frame.zooms == true
                    cursor = frame.cursor
                    ready = true
                    losses = 0
                }
                throw URLError(.networkConnectionLost)
            } catch {
                guard !Task.isCancelled, started == generation else { return true }
                losses += 1
                reset()
                guard losses < 6, !(error is RefusedByMac) else {
                    tab = nil
                    self.error = error.localizedDescription
                    return true
                }
                try? await Task.sleep(for: .milliseconds(100 << losses))
            }
        }
        return true
    }
    private struct RefusedByMac: LocalizedError { let errorDescription: String? }

    /// `line`: where a Mac that can pushes the pictures; `read` asks for each.
    func stream(task: String, line open: RemoteLine.Open? = nil, read: @escaping RemoteBrowserRead) async {
        if let open, await follow(task: task, open: open) { return }
        guard !Task.isCancelled else { return }
        generation += 1
        let started = generation
        let stream = UUID().uuidString
        var lastRequest: RemoteBrowserRequest?
        defer {
            if started == generation { presentation = UUID() }
            if var close = lastRequest {
                close.input = nil
                close.cursor = nil
                close.close = true
                // SwiftUI cancels this task when the viewer leaves. Finish the
                // lease independently of that cancellation.
                Task { [close] in _ = try? await read(close) }
            }
        }
        var decoder = BrowserVideoDecoder()
        var still = 0
        var openingFailures = 0
        reset()
        do {
            while !Task.isCancelled, started == generation {
                let viewport = RemoteBrowserRequest.viewport(size)
                guard viewport != .zero else {
                    try await Task.sleep(for: .milliseconds(100))
                    continue
                }
                if size != rendered { reset() }
                let asked = size
                if touched, pending == nil, moved == nil, ready, presentedCursor == cursor {
                    await rest(.milliseconds(100))
                    continue
                }
                let asking = ContinuousClock.now
                let input = nextInput()
                let request = RemoteBrowserRequest(task: task, tab: tab, width: Int(viewport.width),
                    height: Int(viewport.height), cursor: cursor, input: input, lowData: lowData, stream: stream)
                lastRequest = request
                let frame: RemoteBrowserFrame
                do {
                    frame = try await read(request)
                    openingFailures = 0
                } catch where input != nil && openingFailures < 6 && started == generation && !Task.isCancelled {
                    // The page was on its way to another. What was asked is not asked again: the stream
                    // begins afresh and shows what came of it.
                    openingFailures += 1
                    reset()
                    continue
                } catch {
                    // The previous stream's outstanding frame or close can hold
                    // the single client slot for up to six seconds. Only repeat
                    // an opening read, never a gesture or a dependent HEVC sample.
                    guard request.cursor == nil, request.input == nil, openingFailures < 6,
                          started == generation, !Task.isCancelled else { throw error }
                    let delay = 100 << openingFailures
                    openingFailures += 1
                    try await Task.sleep(for: .milliseconds(delay))
                    continue
                }
                guard !Task.isCancelled, started == generation else { return }
                guard asked == size, request.tab == tab else { reset(); continue }
                guard request.tab == nil || request.tab == frame.tab else { throw CocoaError(.coderReadCorrupt) }
                if frame.unchanged == true {
                    guard ready, frame.cursor == cursor, frame.document == document, input == nil,
                          frame.packet == nil else { throw CocoaError(.coderReadCorrupt) }
                    still = min(4, still + 1)
                } else {
                    let token = presentation
                    if request.cursor == nil { decoder = BrowserVideoDecoder() }
                    let image = try await decoder.decode(frame)
                    guard !Task.isCancelled, started == generation else { return }
                    guard presentation == token, asked == size, request.tab == tab else { reset(); continue }
                    try draw(image, of: frame.cursor)
                    still = 0
                    pictures = [(frame.cursor, image)] + pictures.prefix(1)
                }
                if frame.missedTap == true { missedTap = frame.cursor }
                else if input != nil { missedTap = nil }
                if tabs != frame.tabs { tabs = frame.tabs }
                if tab != frame.tab { tab = frame.tab }
                if document != frame.document { pictures = Array(pictures.prefix(1)) }
                if document != frame.document || !frame.acceptsInput { moved = nil; coasting?.cancel() }
                document = frame.document
                interactive = frame.acceptsInput
                zooms = frame.zooms == true
                cursor = frame.cursor
                rendered = asked
                // A tap made during the read is of the picture before.
                if let tap = pending, tap.cursor != frame.cursor {
                    let still = interactive && looksTheSame(in: tap.cursor, at: tap.input)
                    pending = still ? (frame.cursor, tap.input) : nil
                    if !still { missedTap = frame.cursor }
                }
                ready = true
                if pending == nil, moved == nil {
                    // Up to 60 pictures a second while the page changes, or 6 to save data, the trip itself counted.
                    // One that stands still costs next to nothing to ask about, so a change is soon seen.
                    let delay = .milliseconds(min(250, (lowData ? 165 : 16) << still)) - asking.duration(to: .now)
                    if delay > .zero { await rest(delay) }
                }
            }
        } catch {
            guard !Task.isCancelled, started == generation else { return }
            reset()
            tab = nil
            self.error = error.localizedDescription
        }
    }
}

struct RemoteBrowserView: View {
    let task: String
    let read: RemoteBrowserRead
    let line: RemoteLine.Open?
    @State private var model: RemoteBrowserModel
    @AppStorage("browser.lowData") private var preferLowData = false
    @State private var expensive = false
    @GestureState private var pressing = false
    @State private var touchCursor: String?
    /// How far the drag went that was scrolled already; nil while it may still be a tap.
    @State private var dragged: CGSize?
    /// Two fingers are, or were, on the picture: the drag SwiftUI makes of the first is no scroll and no tap.
    @State private var pinched = false
    #if os(iOS)
    @Environment(\.scenePhase) private var phase
    private var active: Bool { phase != .background }
    #else
    // Losing key-window status is not the end of a remote viewing session.
    private let active = true
    #endif

    /// `model`: kept by what it is shown in, which picks the tab.
    init(task: String, model: RemoteBrowserModel, line: RemoteLine.Open? = nil, read: @escaping RemoteBrowserRead) {
        self.task = task
        self.line = line
        self.read = read
        _model = State(initialValue: model)
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                BrowserVideoSurface(display: model.display.layer, pinching: {
                    pinched = true
                    model.touch(false)
                }, move: { model.move(at: $0, by: $1, zoom: $2) })
                    .opacity(active && model.ready ? 1 : 0)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).updating($pressing) { _, pressing, _ in pressing = true }.onChanged { drag in
                        if touchCursor == nil {
                            touchCursor = model.presentedCursor ?? ""
                            pinched = false
                            model.touch(true)
                        }
                        let to = drag.translation
                        guard !pinched, dragged != nil || hypot(to.width, to.height) >= 6 else { return }
                        model.touch(false)
                        model.move(at: drag.startLocation, by: Self.way(from: to, to: dragged ?? .zero))
                        dragged = to
                    }.onEnded { drag in
                        defer { touchCursor = nil; dragged = nil; pinched = false }
                        model.touch(false)
                        if pinched { return }
                        if let dragged {
                            model.move(at: drag.startLocation, by: Self.way(from: drag.translation, to: dragged))
                            model.coast(at: drag.startLocation, by: Self.way(from: drag.predictedEndTranslation, to: drag.translation))
                        } else if let touchCursor {
                            model.tap(at: drag.startLocation, seen: touchCursor)
                        }
                    })
                    // After `onEnded`, and alone when the system took the touch away.
                    .onChange(of: pressing) { _, pressing in
                        if !pressing { touchCursor = nil; dragged = nil; pinched = false; model.touch(false) }
                    }
                if let error = model.error {
                    ContentUnavailableView {
                        Label("Tab unavailable", systemImage: "square.on.square")
                    } description: {
                        Text(error)
                    } actions: {
                        Button("Try Again") { model.retry += 1 }
                    }
                } else if !model.ready || !active { ProgressView() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .bottom) {
                if let id = model.missedTap {
                    Text("Page changed. Tap again.").font(.callout)
                        .padding(10).background(.regularMaterial, in: Capsule()).padding()
                        .allowsHitTesting(false)
                        .task(id: id) {
                            do { try await Task.sleep(for: .seconds(2)) } catch { return }
                            if model.missedTap == id { model.missedTap = nil }
                        }
                }
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { model.size = $0 }
        }
        .task {
            for await path in NWPathMonitor() {
                expensive = path.isExpensive || path.isConstrained || path.usesInterfaceType(.cellular)
            }
        }
        .onChange(of: expensive || preferLowData, initial: true) { _, value in model.lowData = value }
        .task(id: active ? model.retry : -1) {
            if active { await model.stream(task: task, line: line, read: read) }
        }
    }

    /// The page goes the other way than the finger.
    private static func way(from finger: CGSize, to before: CGSize) -> CGSize {
        CGSize(width: before.width - finger.width, height: before.height - finger.height)
    }
}

/// Where, how far the page goes, and how many times larger it gets.
typealias RemoteBrowserMove = (CGPoint, CGSize, CGFloat) -> Void

#if os(macOS)
/// The picture. A trackpad's two fingers scroll the page and pinch it, as they do a web view here.
struct BrowserVideoSurface: NSViewRepresentable {
    let display: CALayer
    let pinching: () -> Void
    let move: RemoteBrowserMove

    final class Host: NSView {
        var move: RemoteBrowserMove = { _, _, _ in }

        /// From the top, as the picture is counted.
        private func place(_ event: NSEvent) -> CGPoint {
            let point = convert(event.locationInWindow, from: nil)
            return CGPoint(x: point.x, y: isFlipped ? point.y : bounds.height - point.y)
        }
        override func scrollWheel(with event: NSEvent) {
            // A wheel counts lines; a trackpad, points, and goes on by itself after a flick.
            let unit: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 16
            move(place(event), CGSize(width: -event.scrollingDeltaX * unit, height: -event.scrollingDeltaY * unit), 1)
        }
        override func magnify(with event: NSEvent) { move(place(event), .zero, 1 + event.magnification) }
    }

    func makeNSView(context: Context) -> Host {
        let view = Host()
        view.layer = display
        view.wantsLayer = true
        return view
    }
    func updateNSView(_ view: Host, context: Context) { view.move = move }
}
#else
/// The picture. Two fingers pinch the page and move it with them.
private struct BrowserVideoSurface: UIViewRepresentable {
    let display: CALayer
    let pinching: () -> Void
    let move: RemoteBrowserMove

    final class Host: UIView, UIGestureRecognizerDelegate {
        var display: CALayer?
        var pinching: () -> Void = {}
        var move: RemoteBrowserMove = { _, _, _ in }
        /// Between the fingers, as last told; nil once one is lifted, as the middle then jumps to the other.
        private var middle: CGPoint?

        override func layoutSubviews() {
            super.layoutSubviews()
            display?.frame = bounds
        }
        @objc func pinched(_ gesture: UIPinchGestureRecognizer) {
            if gesture.state == .began { pinching() }
            guard gesture.state == .began || gesture.state == .changed, gesture.numberOfTouches >= 2 else { middle = nil; return }
            let now = gesture.location(in: self)
            if let middle {
                move(middle, CGSize(width: middle.x - now.x, height: middle.y - now.y), gesture.scale)
            }
            middle = now
            gesture.scale = 1
        }
        // Beside the drag, which takes the first finger as it goes down.
        func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
    func makeUIView(context: Context) -> Host {
        let view = Host()
        view.display = display
        view.layer.addSublayer(display)
        view.isMultipleTouchEnabled = true
        let pinch = UIPinchGestureRecognizer(target: view, action: #selector(Host.pinched(_:)))
        pinch.delegate = view
        view.addGestureRecognizer(pinch)
        return view
    }
    func updateUIView(_ view: Host, context: Context) {
        view.pinching = pinching
        view.move = move
    }
}
#endif
