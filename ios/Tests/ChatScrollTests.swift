import Testing
import SwiftUI
import UIKit
@testable import Cascade

/// How a chat moves on screen, frame by frame: with a window of its own and the chat view the app ships.
@MainActor @Suite(.serialized)
struct ChatScrollTests {
    /// Where the page was at each frame, and how far its end was.
    private final class Film: NSObject {
        struct Frame { let y: CGFloat, end: CGFloat, content: CGFloat }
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
            frames.append(.init(y: scroller.contentOffset.y, end: scroller.contentSize.height + scroller.contentInset.bottom - scroller.bounds.height, content: scroller.contentSize.height))
        }
        func cut() -> [Frame] { defer { frames = [] }; return frames }
        func stop() { link?.invalidate() }
    }

    private struct Stage { let window: UIWindow, page: ChatRowsController, scroller: UIScrollView, film: Film }

    private func stage() async throws -> Stage {
        let gpui = try #require(GPUIChat.shared)
        let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        let page = ChatRowsController(gpui: gpui)
        window.rootViewController = page
        window.isHidden = false
        for _ in 0..<100 where gpui.controller == nil { try await Task.sleep(for: .milliseconds(50)) }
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

    private static func thread(_ id: String, turns: Int, more: [String] = [], works: Bool = false) -> String {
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
        let all: [String: Any] = ["snapshotSequence": 1, "thread": ["id": id, "messages": messages, "activities": [],
                                                                  "session": works ? ["status": "running", "activeTurnId": "x"] : ["status": "ready"],
                                                                  "latestTurn": works ? ["turnId": "x", "startedAt": "2026-10-05T10:00:00.000Z"] : NSNull()]]
        return String(decoding: try! JSONSerialization.data(withJSONObject: all), as: UTF8.self)
    }

    /// Whether the page is at its end in every frame.
    private func atEnd(_ frames: [Film.Frame]) -> Bool { frames.allSatisfy { abs($0.y - $0.end) < 1 } }

    @Test func aChatOpensAtItsEndAndStaysThereAsTheRestIsLaidOut() async throws {
        let stage = try await stage()
        defer { strike(stage) }
        stage.page.take(thread: "long", snapshot: Self.thread("long", turns: 120), revision: "1", sending: [])
        try await Task.sleep(for: .seconds(3))
        let frames = stage.film.cut()
        let first = try #require(frames.first), last = try #require(frames.last)
        #expect(atEnd(frames))
        // It opened with a few screens, and has all of it now.
        #expect(first.content < 20_000)
        #expect(last.content > first.content * 5)

        // The next chat, and back: at its end from the first frame on.
        for (id, turns) in [("short", 30), ("long", 120)] {
            stage.page.take(thread: id, snapshot: Self.thread(id, turns: turns), revision: "1", sending: [])
            try await Task.sleep(for: .seconds(1))
            #expect(atEnd(stage.film.cut()))
        }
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

    @Test func aFingerThatRestsOnTextSelectsIt() async throws {
        let stage = try await stage()
        defer { strike(stage) }
        let gpui = try #require(GPUIChat.shared)
        stage.page.take(thread: "words", snapshot: Self.thread("words", turns: 10), revision: "1", sending: [])
        try await Task.sleep(for: .seconds(1.5))
        #expect(!gpui.select(0, 1, 2))
        let y = Float(stage.scroller.bounds.height - 260)
        let x = try #require(stride(from: Float(40), to: 200, by: 12).first { gpui.select(0, $0, y) || gpui.select(0, $0, y + 14) })
        _ = gpui.select(2, x, y)
        try await Task.sleep(for: .milliseconds(200))
        let word = gpui.selectedText
        #expect(!word.isEmpty && !word.contains(" "))
        let frame = try #require(gpui.selectionFrame)
        #expect(frame.width > 4 && frame.height > 10)
        // Its end is dragged on, and all of the message is taken.
        #expect(gpui.selectHandle(Float(frame.maxX), Float(frame.maxY + 4)) == 1)
        gpui.selectDrag(0, true, Float(frame.maxX), Float(frame.maxY + 4))
        gpui.selectDrag(1, true, Float(frame.maxX), Float(frame.maxY + 80))
        gpui.selectDrag(2, true, Float(frame.maxX), Float(frame.maxY + 80))
        try await Task.sleep(for: .milliseconds(200))
        #expect(gpui.selectedText.count > word.count + 20)
        gpui.selectAll(true)
        try await Task.sleep(for: .milliseconds(200))
        #expect(gpui.selectedText.hasPrefix("Paragraph 0"))
        gpui.selectAll(false)
        #expect(gpui.selectedText.isEmpty)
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
