import QuartzCore
import CoreImage
import Foundation
import CoreGraphics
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
    var viewOnly: Bool { ready && !interactive && !canType }
    var missedTap: String?
    /// Set by a view that has a keyboard to type with.
    var hasKeyboard = false
    /// The tab takes what is typed, as its pictures say.
    private var types = false
    var canType: Bool { hasKeyboard && ready && types && line == nil }
    /// Not sent yet, in order, and how much of it was typed before the tap that is `pending`.
    private var typed = [RemoteStroke]()
    private var typedBefore = 0
    /// The last tap did not land: what is typed was meant for where it was, and goes nowhere until one does.
    private var lostTap = false
    /// Another each time what was typed may not have arrived: it is never typed again by itself.
    private(set) var lostTyping = 0
    /// Where the page is, for a tab that is one.
    private(set) var page: RemoteBrowserFrame.Page?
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

    /// The one tab it ever shows, which a failure does not let go of: Remote Access's screen, which that Mac would not pick again.
    private let pinned: String?

    /// `tabs`: as they are known before the first picture tells them. `pinned`: `tab` is all it shows.
    init(tab: String? = nil, tabs: [RemoteBrowserFrame.Tab] = [], pinned: Bool = false) {
        self.tab = tab
        self.tabs = tabs
        self.pinned = pinned ? tab : nil
    }

    func select(_ id: String) {
        guard id != tab else { return }
        if error != nil { retry += 1 }
        pause?.cancel()
        reset()
        leave()
        tab = id
        sayView()
    }

    /// The Mac picks the tab again: the one picked here is closed there.
    func forgetTab() {
        reset()
        leave()
        tab = pinned
    }

    /// What was for the tab before is not for the next.
    private func leave() {
        typed = []
        typedBefore = 0
        lostTap = false
        page = nil
    }

    /// Goes with the next picture asked for. A tap made before it goes first, as a field is clicked and then typed in.
    func type(_ strokes: [RemoteStroke]) {
        guard canType, !strokes.isEmpty else { return }
        guard !lostTap else { lostTyping += 1; return }
        for stroke in strokes {
            // Words typed one after another are one stroke, unless a tap was made between them.
            if let last = typed.last?.text, let next = stroke.text, pending == nil || typed.count > typedBefore,
               last.utf8.count + next.utf8.count <= RemoteStroke.mostWords {
                typed[typed.count - 1] = .words(last + next)
            } else { typed.append(stroke) }
        }
        pause?.cancel()
    }

    private func loseTyped() {
        guard !typed.isEmpty else { return }
        typed = []
        typedBefore = 0
        lostTyping += 1
    }

    /// The tap that waits is not to be made: nor is what was typed after it typed where another was.
    private func dropTap() {
        guard pending != nil else { return }
        if typed.count > typedBefore {
            typed.removeLast(typed.count - typedBefore)
            lostTyping += 1
        }
        (pending, typedBefore, lostTap) = (nil, 0, true)
    }

    /// The tap last sent was not made there. Another may wait already, with what was typed after that.
    private func sentTapMissed() {
        let since = pending == nil ? typed.count : typedBefore
        if since > 0 {
            typed.removeFirst(since)
            lostTyping += 1
        }
        typedBefore = 0
        if pending == nil { lostTap = true }
    }

    /// As much of what was typed as a request takes, up to the tap that waits.
    private func nextTyped() -> [RemoteStroke] {
        let ready = pending == nil ? typed.count : typedBefore
        var count = 0, words = 0
        for stroke in typed.prefix(min(ready, RemoteStroke.most)) {
            words += stroke.text?.utf8.count ?? 0
            guard words <= RemoteStroke.mostWords else { break }
            count += 1
        }
        defer { typed.removeFirst(count); typedBefore = max(0, typedBefore - count) }
        return Array(typed.prefix(count))
    }

    func touch(_ down: Bool) {
        guard touched != down else { return }
        touched = down
        if down { coasting?.cancel() } else { pause?.cancel() }
        line?.say(.init(hold: down))
    }

    /// `seen` is the picture the finger went down on.
    func tap(at point: CGPoint, seen: String) {
        guard ready, interactive else {
            // A page that is loading takes none; a terminal needs none.
            if page != nil { lostTap = true }
            return
        }
        if let pending {
            // The second of a double click is where the first was. One elsewhere is not made, and has no typing of its own.
            let near = hypot(pending.input.x * size.width - point.x, pending.input.y * size.height - point.y) <= 6
            if canType, !near { (missedTap, lostTap) = (cursor, true) }
            // A Mac's screen is clicked twice there, as a double click (a page takes the one).
            if near, tab == RemoteBrowserRequest.desktop { self.pending?.input.clicks = min(3, (pending.input.clicks ?? 1) + 1) }
            return
        }
        if let line {
            // The Mac has the pictures the finger may have seen, and looks for itself whether that is still there.
            if let input = input(at: point) { line.say(.init(input: input, seen: seen)) }
            return
        }
        guard let cursor, let input = input(at: point) else { return }
        guard looksTheSame(in: seen, at: input) else { (missedTap, lostTap) = (cursor, true); return }
        pending = (cursor, input)
        lostTap = false
        typedBefore = typed.count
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
        if cursor != nil, types, case let typed = nextTyped(), !typed.isEmpty { return .init(x: 0.5, y: 0.5, typed: typed) }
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
        dropTap()
        pictures = []
        moved = nil
        zooms = false
        coasting?.cancel()
        cursor = nil
        document = nil
        interactive = false
        types = false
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
                    tab = pinned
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
                // This task is cancelled when the viewer leaves. Finish the
                // lease independently of that cancellation.
                Task { [close] in _ = try? await read(close) }
            }
        }
        var decoder = BrowserVideoDecoder()
        var still = 0
        var openingFailures = 0
        reset()
        leave()
        do {
            while !Task.isCancelled, started == generation {
                let viewport = RemoteBrowserRequest.viewport(size)
                guard viewport != .zero else {
                    try await Task.sleep(for: .milliseconds(100))
                    continue
                }
                if size != rendered { reset() }
                let asked = size
                if touched, pending == nil, moved == nil, typed.isEmpty, ready, presentedCursor == cursor {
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
                } catch where request.tab != tab && openingFailures < 6 && started == generation && !Task.isCancelled {
                    // Another was picked meanwhile, as when this one was closed.
                    openingFailures += 1
                    reset()
                    continue
                } catch where input != nil && openingFailures < 6 && started == generation && !Task.isCancelled {
                    // The page was on its way to another. What was asked is not asked again: the stream
                    // begins afresh and shows what came of it.
                    openingFailures += 1
                    // What followed was typed after words that may be missing: a line is not run without its beginning.
                    // So is what followed a tap that may not have been made.
                    if input?.typed != nil { (typed, typedBefore) = ([], 0); lostTyping += 1 } else if input?.isTap == true { loseTyped() }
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
                if frame.missedTap == true { missedTap = frame.cursor; sentTapMissed() }
                else if input != nil { missedTap = nil }
                if tabs != frame.tabs { tabs = frame.tabs }
                if tab != frame.tab { tab = frame.tab }
                if document != frame.document {
                    pictures = Array(pictures.prefix(1))
                    // What is left was for the page before, and so was a tap that missed.
                    lostTap = false
                    if document != nil { loseTyped() }
                }
                if document != frame.document || !frame.acceptsInput { moved = nil; coasting?.cancel() }
                document = frame.document
                interactive = frame.acceptsInput
                types = frame.types == true
                if !types { loseTyped() }
                if page != frame.page { page = frame.page }
                zooms = frame.zooms == true
                cursor = frame.cursor
                rendered = asked
                // A tap made during the read is of the picture before.
                if let tap = pending, tap.cursor != frame.cursor {
                    let still = interactive && looksTheSame(in: tap.cursor, at: tap.input)
                    if still { pending = (frame.cursor, tap.input) } else { dropTap(); missedTap = frame.cursor }
                }
                ready = true
                if pending == nil, moved == nil, typed.isEmpty {
                    // Up to 60 pictures a second while the page changes, or 6 to save data, the trip itself counted.
                    // One that stands still costs next to nothing to ask about, so a change is soon seen.
                    let delay = .milliseconds(min(250, (lowData ? 165 : 16) << still)) - asking.duration(to: .now)
                    if delay > .zero { await rest(delay) }
                }
            }
        } catch {
            guard !Task.isCancelled, started == generation else { return }
            reset()
            tab = pinned
            self.error = error.localizedDescription
        }
    }
}

/// Where, how far the page goes, and how many times larger it gets.
typealias RemoteBrowserMove = (CGPoint, CGSize, CGFloat) -> Void
