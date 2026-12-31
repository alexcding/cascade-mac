import Testing
import SwiftUI
import UIKit
@testable import Cascade

/// How a chat moves on screen, frame by frame: with a window of its own and the chat view the app ships.
@MainActor @Suite(.serialized)
struct ChatScrollTests {
    /// Where the page was at each frame, and how far its end was.
    private final class Film: NSObject {
        struct Frame { let y: CGFloat, end: CGFloat, content: CGFloat, alpha: CGFloat }
        private(set) var frames = [Frame]()
        private let scroller: UIScrollView
        private var link: CADisplayLink?
        init(_ scroller: UIScrollView) {
            self.scroller = scroller
            super.init()
            link = CADisplayLink(target: self, selector: #selector(tick))
            link?.add(to: .main, forMode: .common)
        }
        @objc private func tick() {
            guard scroller.contentSize.height > 0 else { return }
            frames.append(.init(y: scroller.contentOffset.y, end: scroller.contentSize.height + scroller.contentInset.bottom - scroller.bounds.height, content: scroller.contentSize.height,
                                alpha: scroller.alpha))
        }
        func cut() -> [Frame] { defer { frames = [] }; return frames }
        func stop() { link?.invalidate() }
    }

    private struct Stage { let window: UIWindow, page: ChatRowsController, scroller: UIScrollView, film: Film }

    private func stage() async throws -> Stage {
        let rune = try #require(RuneChat.shared)
        let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        let page = ChatRowsController(rune: rune)
        window.rootViewController = page
        window.isHidden = false
        for _ in 0..<100 where rune.controller == nil { try await Task.sleep(for: .milliseconds(50)) }
        page.take(EdgeInsets(top: 100, leading: 0, bottom: 120, trailing: 0))
        let scroller = try #require(page.view.subviews.first { $0 is UIScrollView } as? UIScrollView)
        return Stage(window: window, page: page, scroller: scroller, film: Film(scroller))
    }
    private func strike(_ stage: Stage) {
        stage.film.stop()
        stage.page.rest()
        stage.window.isHidden = true
        stage.window.rootViewController = nil
    }

    private static func thread(_ id: String, turns: Int, from: Int = 0, more: [String] = [], works: Bool = false) -> String {
        var messages = [[String: Any]]()
        func add(_ role: String, _ text: String) {
            let n = messages.count
            messages.append(["id": "m\(n)", "role": role, "text": text, "createdAt": String(format: "2026-10-05T%02d:%02d:%02d.000Z", n / 3600, n / 60 % 60, n % 60)])
        }
        for turn in 0..<turns {
            add("user", "Question \(turn) of \(id)")
            // Some of them longer than what the text view reads at once by default.
            add("assistant", (0..<(turn % 5 == 4 ? 90 : 6)).map { "Paragraph \($0) of answer \(turn), with **bold** words, `code` and enough of them to take up more than a single line on a phone." }.joined(separator: "\n\n"))
        }
        for text in more { add("user", text) }
        messages.removeFirst(from * 2)
        let all: [String: Any] = ["snapshotSequence": 1, "thread": ["id": id, "messages": messages, "activities": [],
                                                                  "session": works ? ["status": "running", "activeTurnId": "x"] : ["status": "ready"],
                                                                  "latestTurn": works ? ["turnId": "x", "startedAt": "2026-10-05T10:00:00.000Z"] : NSNull()]]
        return String(decoding: try! JSONSerialization.data(withJSONObject: all), as: UTF8.self)
    }

    /// Whether the page is at its end in every frame.
    private func atEnd(_ frames: [Film.Frame]) -> Bool { frames.allSatisfy { abs($0.y - $0.end) < 1 } }

    @Test func resizingKeepsTheDetail() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        guard scene.traitCollection.horizontalSizeClass == .regular else { return }
        let remote = Remote()
        remote.events.continuation.yield(RemoteChanges(full: true))
        await remote.have(turns: [Self.thread("s", turns: 30)])
        await remote.setState(SessionState(live: true, busy: true, needsInput: false, runId: "live", said: "", active: nil))
        let microphone = Microphone()
        let voice = DictationCapture(microphone: microphone)
        var attached = false
        let container = AppContainer(remote: remote, store: Store(), discovery: Discovery(), reach: ReachStore(),
                                     makeDictation: { attached = true; return voice })
        let connections = container.connections()
        await connections.load()
        let app = AppCoordinator()
        app.focus(try #require(connections.macs.first))
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: SessionsView(connections: connections, app: app, container: container)
            .environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        let rune = try #require(RuneChat.shared)
        func settle(at location: SourceLocation = #_sourceLocation, _ ready: () -> Bool) async throws {
            for _ in 0..<100 where !ready() { try await Task.sleep(for: .milliseconds(50)) }
            try #require(ready(), sourceLocation: location)
        }

        let short = min(window.bounds.width, window.bounds.height)
        let long = max(window.bounds.width, window.bounds.height)
        window.bounds.size = CGSize(width: short, height: long)
        try await settle { rune.controller?.view.window === window }
        let page = try #require(rune.controller?.parent as? ChatRowsController)
        let split = try #require(page.splitViewController)
        let detail = try #require(page.navigationController?.view)
        try await settle { split.transitionCoordinator == nil && split.displayMode == .secondaryOnly }
        let scroller = try #require(page.view.subviews.first { $0 is UIScrollView } as? UIScrollView)
        try await settle { scroller.contentOffset.y > long }
        try #require(attached)
        voice.start(exchange: { _ in "" }, insert: { _ in })
        defer { voice.cancel() }
        try await settle { voice.phase == .listening }
        page.scrollViewWillBeginDragging(scroller)
        scroller.contentOffset.y -= long
        page.scrollViewDidEndDragging(scroller, willDecelerate: false)
        split.show(.primary)
        try await settle { split.transitionCoordinator == nil && split.displayMode == .oneOverSecondary && detail.accessibilityElementsHidden }

        window.bounds.size = CGSize(width: long, height: short)
        try await settle { split.transitionCoordinator == nil && split.displayMode == .oneBesideSecondary && !detail.accessibilityElementsHidden }
        #expect(rune.controller?.parent === page)
        try await settle { scroller.bounds.width < long && scroller.bounds.height <= short }
        #expect(scroller.contentOffset.y + scroller.bounds.height < scroller.contentSize.height)
        split.hide(.primary)
        try await settle { split.transitionCoordinator == nil && split.displayMode == .secondaryOnly }
        #expect(!detail.accessibilityElementsHidden)

        window.bounds.size = CGSize(width: short, height: long)
        try await settle { split.transitionCoordinator == nil && split.preferredSplitBehavior == .overlay }
        split.show(.primary)
        try await settle { split.transitionCoordinator == nil && split.displayMode == .oneOverSecondary && detail.accessibilityElementsHidden }
        split.hide(.primary)
        try await settle { split.transitionCoordinator == nil && split.displayMode == .secondaryOnly && !detail.accessibilityElementsHidden }
        #expect(rune.controller?.parent === page)
        try await settle { scroller.bounds.height > short }
        #expect(scroller.contentOffset.y + scroller.bounds.height < scroller.contentSize.height)
        #expect(voice.phase == .listening && !microphone.stopped)
    }

    @Test func loadingAnOffscreenDetailLeavesTheCanvasWithTheVisibleChat() throws {
        let rune = try #require(RuneChat.shared)
        let visible = ChatRowsController(rune: rune)
        visible.loadViewIfNeeded()
        visible.beginAppearanceTransition(true, animated: false)
        visible.endAppearanceTransition()
        defer {
            visible.beginAppearanceTransition(false, animated: false)
            visible.endAppearanceTransition()
        }
        let temporary = ChatRowsController(rune: rune)
        temporary.loadViewIfNeeded()
        #expect(rune.controller?.parent === visible)
    }

    @Test func aChatOpensAtItsEndAndTheRestComesAsItIsNeared() async throws {
        let stage = try await stage()
        defer { strike(stage) }
        stage.page.take(thread: "long", snapshot: Self.thread("long", turns: 120), revision: "1", sending: [])
        // A cold simulator may still be loading the renderer. Keep every
        // frame, including the first, and observe three seconds of drawing.
        for _ in 0..<200 where stage.film.frames.isEmpty {
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(!stage.film.frames.isEmpty)
        try await Task.sleep(for: .seconds(3))
        let frames = stage.film.cut()
        let first = try #require(frames.first), last = try #require(frames.last)
        #expect(atEnd(frames))
        // It opened with a few screens and stays with them: nobody went up.
        #expect(first.content < 20_000 && last.content < 20_000)
        // Its older messages come as they are neared, up to the first.
        stage.page.scrollViewWillBeginDragging(stage.scroller)
        for _ in 0..<1200 where stage.scroller.contentOffset.y > -100 {
            stage.scroller.contentOffset.y = max(-100, stage.scroller.contentOffset.y - 400)
            try await Task.sleep(for: .milliseconds(8))
        }
        stage.page.scrollViewDidEndDragging(stage.scroller, willDecelerate: false)
        #expect(stage.scroller.contentSize.height > first.content * 5)
        _ = stage.film.cut()

        // The next chat, and back: at its end from the first frame on.
        for (id, turns) in [("short", 30), ("long", 120)] {
            stage.page.take(thread: id, snapshot: Self.thread(id, turns: turns), revision: "1", sending: [])
            try await Task.sleep(for: .seconds(1))
            let seen = stage.film.cut().filter { $0.alpha == 1 }
            #expect(!seen.isEmpty && atEnd(seen))
        }
    }

    /// From a chat scrolled up to one the Mac has more of by now, a little or a lot, soon or late: it is at its new end at once.
    @Test(arguments: [0.3, 0.9], [1, 9]) func whatWasWrittenMeanwhileIsNotScrolledTo(after: Double, more: Int) async throws {
        let stage = try await stage()
        defer { strike(stage) }
        let page = stage.page, scroller = stage.scroller
        page.take(thread: "one", snapshot: Self.thread("one", turns: 30), revision: "1", sending: [])
        try await Task.sleep(for: .seconds(1.5))
        page.scrollViewWillBeginDragging(scroller)
        scroller.contentOffset.y -= scroller.bounds.height * 1.5
        page.scrollViewDidEndDragging(scroller, willDecelerate: false)
        try await Task.sleep(for: .milliseconds(300))

        // No other was picked: it stays where it is read, whatever the Mac says.
        let read = try #require(stage.film.cut().last)
        page.take(thread: "one", snapshot: Self.thread("one", turns: 30, more: ["And?"]), revision: "2", sending: [])
        try await Task.sleep(for: .milliseconds(300))
        // More of it may be laid out over what is read, which moves both; what came is under it.
        let still = stage.film.cut()
        #expect(!still.isEmpty && still.allSatisfy { $0.alpha == 1 && $0.end - $0.y >= read.end - read.y - 1 })

        // Another was: the one before goes at once, and it is there whole and at its end, with nothing in between.
        page.take(thread: "two", snapshot: Self.thread("two", turns: 3), revision: "1", sending: [])
        #expect(scroller.alpha == 0)
        try await Task.sleep(for: .seconds(after))
        let opened = stage.film.cut()
        #expect(opened.allSatisfy { $0.alpha == 0 || $0.alpha == 1 })
        #expect(atEnd(opened.filter { $0.alpha == 1 }))
        let beforeUpdate = try #require(opened.last)
        #expect(beforeUpdate.alpha == 1)
        page.take(thread: "two", snapshot: Self.thread("two", turns: 3, more: (1...more).map { "And question \($0)?" }), revision: "2", sending: [])
        try await Task.sleep(for: .milliseconds(500))
        let frames = stage.film.cut()
        #expect(atEnd(frames))
        // The first frame after take may already include the new messages.
        #expect(try #require(frames.last).content > beforeUpdate.content + 30)
        #expect(frames.allSatisfy { $0.alpha == 1 })
    }

    /// Under the sidebar the chat before stays until the next is there, which is told once. One still waited for as the sidebar
    /// goes leaves an empty page, never another's chat.
    @Test func aCoveredChatGivesWayToTheNextWithNoEmptyPage() async throws {
        let stage = try await stage()
        defer { strike(stage) }
        let page = stage.page
        var told = [String]()
        page.onArrived = { told.append($0) }
        page.take(thread: "under", snapshot: Self.thread("under", turns: 30), revision: "1", sending: [])
        for _ in 0..<200 where told.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(told == ["under"])
        _ = stage.film.cut()

        page.covered = true
        page.take(thread: "over", snapshot: nil, revision: "", sending: [])
        try await Task.sleep(for: .milliseconds(100))
        page.take(thread: "over", snapshot: Self.thread("over", turns: 40), revision: "1", sending: [])
        for _ in 0..<200 where told.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        page.covered = false
        try await Task.sleep(for: .milliseconds(300))
        let frames = stage.film.cut()
        #expect(told == ["under", "over"])
        #expect(!frames.isEmpty && frames.allSatisfy { $0.alpha == 1 })
        #expect(atEnd(Array(frames.suffix(10))))

        page.covered = true
        page.take(thread: "late", snapshot: nil, revision: "", sending: [])
        #expect(stage.scroller.alpha == 1)
        page.covered = false
        #expect(stage.scroller.alpha == 0)
        page.take(thread: "late", snapshot: Self.thread("late", turns: 5), revision: "1", sending: [])
        for _ in 0..<200 where told.count < 3 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(stage.scroller.alpha == 1 && told.last == "late")
    }

    /// Back and forth between chats, each scrolled and flung about before the next: every one opens at its end and stays there.
    @Test func everyChatSwitchedToIsAtItsEnd() async throws {
        let stage = try await stage()
        defer { strike(stage) }
        let page = stage.page, scroller = stage.scroller, rune = try #require(RuneChat.shared)
        let code = Markdown.long.reply + "\n\n" + Markdown.code.reply
        func chat(_ id: String, _ more: Int) -> String {
            let messages = (0..<14 + more).flatMap { turn in
                [["id": "u\(turn)", "role": "user", "text": "Question \(turn) of \(id)", "createdAt": String(format: "2026-10-05T10:%02d:00.000Z", turn)],
                 ["id": "a\(turn)", "role": "assistant", "text": turn % 4 == 1 ? code : Markdown.text.reply, "createdAt": String(format: "2026-10-05T10:%02d:30.000Z", turn)]]
            }
            let all: [String: Any] = ["snapshotSequence": 1, "thread": ["id": id, "messages": messages, "activities": [], "session": ["status": "ready"], "latestTurn": NSNull()]]
            return String(decoding: try! JSONSerialization.data(withJSONObject: all), as: UTF8.self)
        }
        let first = chat("a", 0), second = chat("a", 1), other = Self.thread("b", turns: 4), third = chat("c", 0)
        for round in 0..<12 {
            let (id, was, now) = [("a", first, second), ("b", other, other), ("c", third, chat("c", 2))][round % 3]
            page.take(thread: id, snapshot: was, revision: "1", sending: [])
            try await Task.sleep(for: .milliseconds([120, 400, 900, 1500][round % 4]))
            page.take(thread: id, snapshot: now, revision: "2", sending: [])
            try await Task.sleep(for: .milliseconds([200, 700, 1400][round / 2 % 3]))
            let frames = stage.film.cut().filter { $0.alpha == 1 }
            let off = frames.filter { abs($0.y - $0.end) >= 1 }
            #expect(!frames.isEmpty && off.isEmpty, "round \(round) of \(id): \(off.count) of \(frames.count) frames off the end, by \(off.map { Int($0.end - $0.y) }.max() ?? 0)")
            #expect(abs(CGFloat(rune.offset()) - scroller.contentOffset.y) < 130, "round \(round) of \(id): drawn at \(rune.offset()), the page is at \(scroller.contentOffset.y)")
            page.scrollViewWillBeginDragging(scroller)
            for _ in 0..<8 { scroller.contentOffset.y -= 160; try await Task.sleep(for: .milliseconds(16)) }
            page.scrollViewDidEndDragging(scroller, willDecelerate: false)
            // Older messages come over what is read, some of them long after: that stays where it is.
            _ = stage.film.cut()
            try await Task.sleep(for: .milliseconds(round % 2 == 0 ? 60 : 900))
            let still = stage.film.cut(), from = still.first.map { $0.end - $0.y } ?? 0
            #expect(still.allSatisfy { abs($0.end - $0.y - from) < 1 }, "round \(round) of \(id): moved by \(still.map { Int($0.end - $0.y - from) }.filter { $0 != 0 })")
        }
    }

    /// A diagram is as tall as it is only once it is drawn, less than was made room for, and an iPhone's chat opens while it is
    /// still pushed in, before the beat runs.
    @Test func aChatOfDiagramsOpensAtItsEndBeforeItAppears() async throws {
        let stage = try await stage()
        defer { strike(stage) }
        stage.page.take(thread: "words", snapshot: Self.thread("words", turns: 10), revision: "1", sending: [])
        try await Task.sleep(for: .milliseconds(400))
        stage.page.rest()
        _ = stage.film.cut()
        // Drawn by no test before it.
        let mix = ChatPages.mix.replacingOccurrences(of: "Ready?", with: "Drawn yet?")
        stage.page.take(thread: "diagrams", snapshot: mix, revision: "1", sending: [])
        try await Task.sleep(for: .seconds(1.5))
        let frames = stage.film.cut()
        #expect(frames.last.map { abs($0.y - $0.end) < 1 } == true, "\(frames.last.map { $0.end - $0.y } ?? -1) from its end")
    }

    /// A chat pushed over the list has its messages while it still comes in.
    @Test func aPushedChatIsSeenAsItComes() async throws {
        let stage = try await stage()
        defer { strike(stage) }
        let page = stage.page
        page.take(thread: "before", snapshot: Self.thread("before", turns: 4), revision: "1", sending: [])
        try await Task.sleep(for: .milliseconds(400))
        let navigation = UINavigationController(rootViewController: UIViewController())
        stage.window.rootViewController = navigation
        try await Task.sleep(for: .milliseconds(200))
        // Picked in the list, and pushed in the same go.
        page.take(thread: "pushed", snapshot: Self.thread("pushed", turns: 4), revision: "1", sending: [])
        navigation.pushViewController(page, animated: true)
        var seen = false
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(8))
            guard navigation.transitionCoordinator != nil else { break }
            if stage.scroller.alpha == 1 { seen = true; break }
        }
        #expect(seen, "it came in empty")
    }

    /// A long chat has its latest messages alone. The Mac is asked for older ones, once at a time, as the first is neared, and
    /// they come over it without moving what is read.
    /// `late`: that there are no more is known some frames before the last of them are read.
    @Test(arguments: [false, true]) func olderMessagesAreAskedForAtTheTopAndMoveNothing(late: Bool) async throws {
        let stage = try await stage()
        defer { strike(stage) }
        let page = stage.page, scroller = stage.scroller
        var asked = 0
        page.onOlder = { asked += 1 }
        page.older = .more
        page.take(thread: "parts", snapshot: Self.thread("parts", turns: 60, from: 40), revision: "1#40", sending: [])
        try await Task.sleep(for: .seconds(1.5))
        #expect(asked == 0, "nobody went up")
        for (from, more) in [(20, true), (0, false)] {
            page.scrollViewWillBeginDragging(scroller)
            let top = -scroller.contentInset.top
            for _ in 0..<1500 where scroller.contentOffset.y > top {
                scroller.contentOffset.y = max(top, scroller.contentOffset.y - 200)
                try await Task.sleep(for: .milliseconds(8))
            }
            page.scrollViewDidEndDragging(scroller, willDecelerate: false)
            try await Task.sleep(for: .milliseconds(300))
            #expect(asked == 1)
            let wheel = try #require(scroller.subviews.compactMap { $0 as? UIActivityIndicatorView }.first)
            #expect(scroller.contentInset.top == 144 && wheel.alpha == 1, "room for the wheel")
            // They could not be had: that stands in the same room, is not asked for again by itself, and is when it is pressed.
            page.older = .failed
            try await Task.sleep(for: .milliseconds(200))
            let again = try #require(scroller.subviews.compactMap { $0 as? UIButton }.first)
            #expect(asked == 1 && !again.isHidden && scroller.contentInset.top == 144 && again.frame.maxY <= 0 && again.frame.height == 44)
            again.sendActions(for: .touchUpInside)
            #expect(asked == 2 && page.older == .loading)
            try await Task.sleep(for: .milliseconds(100))
            #expect(again.isHidden && wheel.alpha == 0, "nothing is said of what may come at once")
            try await Task.sleep(for: .milliseconds(200))
            #expect(wheel.alpha == 1)
            asked = 0
            _ = stage.film.cut()
            let tall = scroller.contentSize.height, y = scroller.contentOffset.y
            let all = Self.thread("parts", turns: 60, from: from)
            // Big ones that are read first keep this one waiting.
            if late { for n in 0..<60 { Task { [big = ChatPages.mix] in await ChatRowsBridge.shared.load(big, revision: "1", of: "big\(from)-\(n)") } } }
            page.take(thread: "parts", snapshot: all, revision: "1#\(from)", sending: [])
            page.older = more ? .more : .none
            try await Task.sleep(for: .seconds(1.5))
            let frames = stage.film.cut(), left = tall - y
            #expect(scroller.contentSize.height > tall + 500, "they came")
            #expect(frames.allSatisfy { abs($0.content - $0.y - left) < 1 }, "moved by \(frames.map { Int($0.content - $0.y - left) }.filter { $0 != 0 })")
        }
        #expect(scroller.contentInset.top == 100, "and it is gone with the last of them")
    }

    /// A task with nothing in it yet takes the chat before off the screen, and that one is there again on the way back.
    @Test func aChatIsThereAgainAfterOneWithNothingInIt() async throws {
        let stage = try await stage()
        defer { strike(stage) }
        let page = stage.page, chat = Self.thread("back", turns: 3)
        for _ in 0..<2 {
            page.take(thread: "back", snapshot: chat, revision: "1", sending: [])
            try await Task.sleep(for: .seconds(1))
            #expect(stage.scroller.alpha == 1)
            page.take(thread: "new", snapshot: nil, revision: "", sending: [])
            try await Task.sleep(for: .seconds(1))
            #expect(stage.scroller.alpha == 0)
        }
        // Its first message shows before the Mac has it.
        page.take(thread: "new", snapshot: #"{"id":""}"#, revision: "", sending: [SentMessage(text: "First", had: 0)])
        try await Task.sleep(for: .seconds(1))
        #expect(stage.scroller.alpha == 1 && stage.scroller.contentSize.height > 30)
        // Cleared, it goes too.
        page.take(thread: "new", snapshot: nil, revision: "2", sending: [])
        try await Task.sleep(for: .seconds(1))
        #expect(stage.scroller.alpha == 0)
    }

    @Test func aMessageSentGlidesInAndTheMacsOwnTakesItsPlace() async throws {
        let stage = try await stage()
        defer { strike(stage) }
        let page = stage.page
        page.take(jumps: 0, sends: 0, of: "chat")
        page.take(thread: "chat", snapshot: Self.thread("chat", turns: 10), revision: "1", sending: [])
        try await Task.sleep(for: .seconds(1.5))
        let first = try #require(stage.film.cut().last)
        let message = SentMessage(text: "And this one?")
        page.take(jumps: 0, sends: 1, of: "chat")
        page.take(thread: "chat", snapshot: Self.thread("chat", turns: 10), revision: "1", sending: [message])
        try await Task.sleep(for: .seconds(1))
        let frames = stage.film.cut()
        let last = try #require(frames.last)
        #expect(last.content > first.content + 30)
        #expect(abs(last.y - last.end) < 1)
        // Never back, and over more than a few frames.
        let steps = zip(frames, frames.dropFirst()).map { $1.y - $0.y }
        #expect(steps.allSatisfy { $0 >= -0.5 && $0 < (last.y - first.y) * 0.6 })
        #expect(steps.filter { $0 > 0.2 }.count > 5)

        page.take(thread: "chat", snapshot: Self.thread("chat", turns: 10, more: [message.text]), revision: "2", sending: [message])
        try await Task.sleep(for: .seconds(1))
        let after = stage.film.cut()
        // The same bubble with a time under it: nothing jumps.
        #expect(abs(after.last!.content - last.content) < 40)
        #expect(zip(after, after.dropFirst()).allSatisfy { abs($1.y - $0.y) < 20 })
    }

    @Test func railJumpsStayOnTheChosenMessageAsRepliesAreMeasured() async throws {
        let stage = try await stage()
        defer { strike(stage) }
        let rune = try #require(RuneChat.shared)
        let replies = (0..<200).map { i in
            ("Question \(i)", String(repeating: "Paragraph of reply \(i).\n\n", count: 3 + i % 9))
        }
        stage.page.take(thread: "rail", snapshot: ChatPages.thread("rail", replies), revision: "1", sending: [])
        try await Task.sleep(for: .seconds(1))
        var rect = [Float](repeating: 0, count: 4)
        try #require(rune.rail(&rect))
        for part: CGFloat in [0.2, 0.8, 0.3, 0.7] {
            let point = CGPoint(x: 4, y: CGFloat(rect[1]) + part * CGFloat(rect[3]))
            stage.page.railTouch(.began, at: point)
            stage.page.railTouch(.ended, at: point)
            try await Task.sleep(for: .milliseconds(750))
            let y = stage.scroller.contentOffset.y
            #expect(abs(CGFloat(rune.offset()) - y) < 1)
            // With the intervening replies measured, the same mark should
            // now resolve to the current position.
            var pick: Int32 = -1
            _ = rune.railTouch(0, Float(point.x), Float(point.y), &pick)
            try #require(pick >= 0)
            let expected = rune.railTouch(2, Float(point.x), Float(point.y), &pick)
            #expect(abs(CGFloat(expected) - y) < 1, "mark \(part) landed at \(y), expected \(expected)")
        }
    }

    @Test func changingTheTopInsetLeavesRuneAtTheScrollViewsOffset() async throws {
        let stage = try await stage()
        defer { strike(stage) }
        let rune = try #require(RuneChat.shared)
        let page = stage.page, scroller = stage.scroller
        page.take(thread: "inset", snapshot: Self.thread("inset", turns: 10), revision: "1", sending: [])
        try await Task.sleep(for: .seconds(1))
        page.scrollViewWillBeginDragging(scroller)
        scroller.contentOffset.y -= 500
        page.scrollViewDidEndDragging(scroller, willDecelerate: false)
        try await Task.sleep(for: .milliseconds(200))
        let y = scroller.contentOffset.y
        page.take(EdgeInsets(top: 150, leading: 0, bottom: 120, trailing: 0))
        try await Task.sleep(for: .milliseconds(200))
        #expect(abs(scroller.contentOffset.y - y) < 1)
        #expect(abs(CGFloat(rune.offset()) - y) < 1)
        scroller.contentOffset.y += 1
        try await Task.sleep(for: .milliseconds(100))
        #expect(abs(CGFloat(rune.offset()) - y - 1) < 0.5)
    }

    @Test func theKeyboardAndTheBoxMoveTheEndSmoothly() async throws {
        let stage = try await stage()
        defer { strike(stage) }
        stage.page.take(thread: "keys", snapshot: Self.thread("keys", turns: 10), revision: "1", sending: [])
        try await Task.sleep(for: .seconds(1.5))
        for bottom in [430.0, 120.0] {
            _ = stage.film.cut()
            stage.page.take(EdgeInsets(top: 100, leading: 0, bottom: bottom, trailing: 0))
            try await Task.sleep(for: .seconds(1))
            let frames = stage.film.cut()
            let steps = zip(frames, frames.dropFirst()).map { abs($1.y - $0.y) }
            #expect(steps.allSatisfy { $0 < 160 })
            #expect(abs(frames.last!.y - frames.last!.end) < 1)
        }
    }

    /// The box a point taller: the last of the way is less than a pixel at a time.
    @Test func theEndIsReachedFromAPointAway() async throws {
        let stage = try await stage()
        defer { strike(stage) }
        stage.page.take(thread: "point", snapshot: Self.thread("point", turns: 10), revision: "1", sending: [])
        try await Task.sleep(for: .seconds(1.5))
        stage.page.take(EdgeInsets(top: 100, leading: 0, bottom: 121, trailing: 0))
        try await Task.sleep(for: .seconds(1))
        let last = try #require(stage.film.cut().last)
        #expect(abs(last.y - last.end) < 0.4, "\(last)")
    }

    @Test func aFingerThatRestsOnTextSelectsIt() async throws {
        let stage = try await stage()
        defer { strike(stage) }
        let rune = try #require(RuneChat.shared)
        stage.page.take(thread: "words", snapshot: Self.thread("words", turns: 10), revision: "1", sending: [])
        try await Task.sleep(for: .seconds(1.5))
        #expect(!rune.select(0, 1, 2))
        let y = Float(stage.scroller.bounds.height - 260)
        let x = try #require(stride(from: Float(40), to: 200, by: 12).first { rune.select(0, $0, y) || rune.select(0, $0, y + 14) })
        _ = rune.select(2, x, y)
        try await Task.sleep(for: .milliseconds(200))
        let word = rune.selectedText
        #expect(!word.isEmpty && !word.contains(" "))
        let frame = try #require(rune.selectionFrame)
        #expect(frame.width > 4 && frame.height > 10)
        // Its end is dragged on, and all of the message is taken.
        #expect(rune.selectHandle(Float(frame.maxX), Float(frame.maxY + 4)) == 1)
        rune.selectDrag(0, true, Float(frame.maxX), Float(frame.maxY + 4))
        rune.selectDrag(1, true, Float(frame.maxX), Float(frame.maxY + 80))
        rune.selectDrag(2, true, Float(frame.maxX), Float(frame.maxY + 80))
        try await Task.sleep(for: .milliseconds(200))
        #expect(rune.selectedText.count > word.count + 20)
        rune.selectAll(true)
        try await Task.sleep(for: .milliseconds(200))
        #expect(rune.selectedText.hasPrefix("Paragraph 0"))
        rune.selectAll(false)
        #expect(rune.selectedText.isEmpty)
    }

    /// Its last line has a light going over it for as long as the agent works.
    @Test func theLineOfAnAgentAtWorkMoves() async throws {
        let stage = try await stage()
        defer { strike(stage) }
        stage.page.take(thread: "works", snapshot: Self.thread("works", turns: 3, works: true), revision: "1", sending: [])
        try await Task.sleep(for: .seconds(1.5))
        // The word "Working" alone: the seconds after it change by themselves.
        let size = stage.window.bounds.size, foot = CGRect(x: 16, y: size.height - 170, width: 54, height: 50)
        var inks: [Int] = []
        for _ in 0..<14 {
            let picture = UIGraphicsImageRenderer(bounds: foot).image { _ in stage.window.drawHierarchy(in: stage.window.bounds, afterScreenUpdates: false) }
            inks.append(try Self.ink(of: #require(picture.cgImage)))
            try await Task.sleep(for: .milliseconds(150))
        }
        let most = try #require(inks.max()), least = try #require(inks.min())
        #expect(least > 0 && Double(least) < Double(most) * 0.8, "\(inks)")
    }

    #if targetEnvironment(simulator)
    /// Run alone for a cold font cache. Copying even one of the system font
    /// collections onto the heap used to add 59 or 133 MiB to a one-line reply.
    @Test func fallbackFontsKeepTheChatFootprintSmall() async throws {
        let stage = try await stage()
        defer { strike(stage) }
        var samples = [Double]()
        for (id, reply) in [("plain", "hello"), ("chinese", "测试中文和表情"), ("emoji", "hello 🎉"), ("back", "hello")] {
            let snapshot = ChatPages.thread(id, [("question", reply)])
            stage.page.take(thread: id, snapshot: snapshot, revision: "1", sending: [])
            try await Task.sleep(for: .seconds(1))
            #expect(stage.scroller.contentSize.height > 0)
            let mib = try #require(ChatPages.Run.footprint())
            samples.append(mib)
            print(String(format: "FONT %@ %.1f MiB", id, mib))
        }
        let first = try #require(samples.first)
        let peak = try #require(samples.max())
        #expect(peak - first < 32, "Fallback font footprint grew by \(peak - first) MiB")
    }
    #endif

    // MARK: How long a frame takes

    typealias Markdown = ChatPages.Kind
    /// All of them, or those `CASCADE_MARKDOWN` names (`TEST_RUNNER_CASCADE_MARKDOWN=tables,code xcodebuild test …`).
    private nonisolated static var asked: [Markdown] {
        let names = ProcessInfo.processInfo.environment["CASCADE_MARKDOWN"]?.split(separator: ",").map(String.init)
        return Markdown.allCases.filter { names?.contains($0.rawValue) != false }
    }

    /// iOS holds an iPhone app to 60 frames a second without it, whatever its display links ask for.
    @Test func theAppMayDrawAtTheScreensOwnRate() {
        #expect(Bundle.main.object(forInfoDictionaryKey: "CADisableMinimumFrameDurationOnPhone") as? Bool == true)
    }

    /// A page of each kind is scrolled through; what its frames took is printed, to be read from a run on an iPhone.
    @Test(arguments: asked, [false, true]) func aPageOfEachKindOfMarkdownScrollsInTime(_ kind: Markdown, big: Bool) async throws {
        // Big ones of every kind are a chat of their own, below: no reply is all of them.
        if big, kind == .everything { return }
        // What was read is kept by its chat and revision: the two are not one chat.
        let id = (big ? "big " : "") + kind.rawValue
        let replies = (0..<(big ? 2 : 8)).map { ("Question \($0)", big ? kind.big : kind.reply) }
        try await time(id, ChatPages.thread(id, replies))
    }

    /// All of them in one chat, small and big by turns, from its end up to its first message.
    @Test func aPageOfEveryKindTogetherScrollsInTime() async throws {
        try await time("mix", ChatPages.mix, step: 120, for: 12)
    }

    @Test func repeatedLayoutsDrawOnlyTheFinalScrollPosition() async throws {
        let stage = try await stage()
        defer { strike(stage) }
        let rune = try #require(RuneChat.shared)
        stage.page.take(thread: "layout", snapshot: Self.thread("layout", turns: 5), revision: "1", sending: [])
        for _ in 0..<200 where stage.scroller.alpha == 0 || stage.scroller.contentSize.height == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let start = stage.scroller.contentOffset.y
        try #require(start > 300)
        var offsets = [CGFloat]()
        stage.page.onFrame = { offsets.append(CGFloat(rune.offset())) }
        // Stay inside the content, beyond the bottom inset where UIKit bounces.
        let distance = stage.scroller.contentInset.bottom + 90
        for step in [distance / 3, distance * 2 / 3, distance] {
            stage.scroller.contentOffset.y = start - step
            stage.scroller.setNeedsLayout()
            stage.scroller.layoutIfNeeded()
        }
        #expect(offsets.isEmpty)
        for _ in 0..<100 where offsets.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let drawn = try #require(offsets.first)
        #expect(abs(drawn - (start - distance)) < 1, "drew at \(drawn), asked for \(start - distance)")
    }

    /// Many short turns exercise the message rail as earlier batches are mounted.
    /// One long reply with the same amount of text has very few rows to search.
    @Test func manyShortTurnsScrollInTime() async throws {
        let replies = (0..<150).map { i in
            ("Question \(i)", "Answer \(i) with a few **bold words**, a `code` span and a second line of text.")
        }
        try await time("short turns", ChatPages.thread("short turns", replies), step: 96, for: 7)
    }

    private func time(_ id: String, _ snapshot: String, step: CGFloat = 30, for seconds: Double = 3) async throws {
        let stage = try await stage()
        defer { strike(stage) }
        stage.page.take(thread: id, snapshot: snapshot, revision: "1", sending: [])
        try await Task.sleep(for: .seconds(2))
        #expect(stage.scroller.contentSize.height > stage.scroller.bounds.height * 2)
        let run = ChatPages.Run(stage.scroller, step: step)
        try await Task.sleep(for: .seconds(seconds))
        run.stop()
        try #require(run.times.count > 60)
        print(run.report(id))
        if id == "mix" {
            try await Task.sleep(for: .seconds(4))
            if let idle = ChatPages.Run.footprint() { print(String(format: "SCROLL mix idle footprint %.1f MiB", idle)) }
        }
        // Keep the 120 Hz target on slower devices, and tighten it on faster ones.
        #expect(run.at(0.5) < min(8.3, run.budget))
    }

    /// How much is drawn on a light page, as the sum of what is darker than it.
    private static func ink(of image: CGImage) throws -> Int {
        var bytes = [UInt8](repeating: 255, count: image.width * image.height)
        try bytes.withUnsafeMutableBytes { room in
            let page = try #require(CGContext(data: room.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width,
                                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
            page.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return bytes.reduce(0) { $0 + 255 - Int($1) }
    }
}
