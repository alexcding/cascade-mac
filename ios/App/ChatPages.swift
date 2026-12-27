#if DEBUG
import UIKit

/// Pages of every kind of Markdown, small and big, for timing the chat view and for looking at it: the tests scroll through
/// each, and `CASCADE_CHAT_DEMO=mix` opens the app on all of them in one chat.
enum ChatPages {
    /// What a reply is made of, one kind at a time: each a few screens of it.
    enum Kind: String, CaseIterable {
        case text, marks, headings, lists, tables, code, long, quotes, emoji, maths, diagrams, everything
        private static let words = "The view reads what is stored and draws it once for each beat of the screen so nothing waits for the network".split(separator: " ")
        private static func many(_ count: Int, _ part: (Int) -> String) -> String { (0..<count).map(part).joined(separator: "\n\n") }
        private static func sentence(_ from: Int) -> String { (0..<60).map { String(words[(from + $0) % words.count]) }.joined(separator: " ") + "." }
        var reply: String {
            switch self {
            case .text: Self.many(8) { Self.sentence($0) }
            case .marks: Self.many(8) { n in (0..<9).map { "**bold \(n)** *italic* `code_\($0)` [link](https://example.com/\($0)) word" }.joined(separator: " ") }
            case .headings: Self.many(20) { String(repeating: "#", count: 1 + $0 % 4) + " Heading \($0) of the page\n\nA short line under it." }
            case .lists: (1..<18).map { "\($0). Item \($0) with some words after it\n   - a child of it\n   - another child, a little longer than the first" }.joined(separator: "\n")
            case .tables: Self.many(3) { _ in "| File | Before | After | Notes |\n| --- | ---: | ---: | --- |\n" + (0..<12).map { "| `Part\($0).swift` | \($0 * 13) | \($0 * 7) | **faster** now |" }.joined(separator: "\n") }
            case .code: Self.many(3) { _ in "```swift\n" + (0..<5).map { "func step\($0)(_ value: Int) async throws -> String {\n    let result = try await store.load(id: value + \($0)) // step \($0)\n    guard result.isValid else { throw StoreError.missing(\"item \($0)\") }\n    return result.name\n}" }.joined(separator: "\n") + "\n```" }
            // A log or minified JSON: one line, as wide as thousands of rows.
            case .long: "```json\n{" + (0..<2500).map { "\"key_\($0)\":\"value \($0)\"" }.joined(separator: ",") + "}\n```"
            case .quotes: Self.many(8) { "> " + Self.sentence($0) + "\n>\n> > A quote within it." }
            case .emoji: Self.many(8) { _ in String(repeating: "这是一个很长的段落,用来测试中文和表情 🎉🚀✅ 的绘制速度。", count: 6) }
            case .maths: Self.many(10) { "Inline $x_\($0)^2 + y$ and a block:\n\n$$\\int_0^{\($0)} \\frac{a x^2 + b}{\\sqrt{x + \($0)}} dx = \\sum_{i=1}^{n} i^2$$" }
            case .diagrams: Self.many(3) { "```mermaid\nflowchart TD\n  A\($0)[Start] --> B\($0){Ready?}\n  B\($0) -->|yes| C\($0)[Draw]\n  B\($0) -->|no| D\($0)[Wait]\n  D\($0) --> B\($0)\n```" }
            case .everything: Self.allCases.filter { $0 != .everything }.map(\.reply).joined(separator: "\n\n")
            }
        }

        /// The same, in one piece of some 60 KB: a paragraph, an item, a cell or a line that is hundreds of rows tall. What a frame
        /// takes must go by what is on screen, never by how long the text it is part of is.
        var big: String {
            func run(_ count: Int, _ part: (Int) -> String) -> String { (0..<count).map(part).joined(separator: " ") }
            let words = run(200) { "The view reads what is stored and draws it once for each beat \($0) of the screen so nothing at all waits for the network, however long it is." }
            switch self {
            case .text: return words + " " + words
            case .marks: return run(900) { "**bold \($0)** *italic* `code_\($0)` [link](https://example.com/\($0)) word" }
            case .headings: return "## " + words
            case .lists: return "- " + words + "\n   - " + words
            case .tables: return "| File | Notes |\n| --- | --- |\n" + (0..<400).map { "| `Part\($0).swift` | **faster** now, by \($0) and some more words that wrap in their column |" }.joined(separator: "\n") + "\n| last | " + words + " |"
            case .code: return "```swift\n" + (0..<1500).map { "    let result\($0) = try await store.load(id: value + \($0)) // step \($0)" }.joined(separator: "\n") + "\n```"
            case .long: return Self.many(12) { _ in reply }
            case .quotes: return "> " + words + "\n>\n> > " + words
            case .emoji: return String(repeating: "这是一个很长的段落,用来测试中文和表情 🎉🚀✅ 的绘制速度。", count: 600)
            case .maths: return run(400) { "words and $x_{\($0)}^2 + y$ inline" }
            case .diagrams: return "```mermaid\nflowchart TD\n" + (0..<60).map { "  A\($0)[Step \($0)] --> A\($0 + 1)[Step \($0 + 1)]" }.joined(separator: "\n") + "\n```"
            case .everything: return Self.allCases.filter { $0 != .everything }.map(\.big).joined(separator: "\n\n")
            }
        }
    }

    /// A chat of `replies`, each to a question that names it.
    static func thread(_ id: String, _ replies: [(asked: String, text: String)]) -> String {
        func at(_ turn: Int, _ second: Int) -> String { String(format: "2026-10-05T%02d:%02d:%02d.000Z", 10 + turn / 60, turn % 60, second) }
        let messages = replies.enumerated().flatMap { turn, reply in
            [["id": "u\(turn)", "role": "user", "text": reply.asked, "createdAt": at(turn, 0)],
             ["id": "a\(turn)", "role": "assistant", "text": reply.text, "createdAt": at(turn, 30)]]
        }
        let all: [String: Any] = ["snapshotSequence": 1, "thread": ["id": id, "messages": messages, "activities": [], "session": ["status": "ready"], "latestTurn": NSNull()]]
        return String(decoding: (try? JSONSerialization.data(withJSONObject: all, options: .sortedKeys)) ?? Data(), as: UTF8.self)
    }

    /// Every kind in one chat, a small reply of it and a big one by turns, and a last reply with some of each: over half a megabyte.
    static let mix = thread("mix", Kind.allCases.filter { $0 != .everything }.flatMap { [("Small \($0.rawValue)", $0.reply), ("Big \($0.rawValue)", $0.big)] }
        + [("Everything", Kind.everything.reply)])

    /// Scrolls the page a step at each beat, and times what it takes to lay out and draw it there.
    @MainActor final class Run: NSObject {
        // TASK_VM_INFO counts the whole app. Sample after timing layout
        // so the measurement itself stays outside the reported step time.
        private var memory = [Double]()
        static func footprint() -> Double? {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
            let result = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            guard result == KERN_SUCCESS else { return nil }
            return Double(info.phys_footprint) / 1048576
        }
        private(set) var times = [Double]()
        private let scroller: UIScrollView
        private var link: CADisplayLink?, step: CGFloat
        private var began: CFTimeInterval?
        let budget: Double
        private weak var page: ChatRowsController?
        init(_ scroller: UIScrollView, step: CGFloat) {
            self.scroller = scroller
            self.step = -step
            let rate = ChatRowsController.frameRate(for: scroller)
            budget = 1000 / Double(rate.maximum > 0 ? rate.maximum : 60)
            super.init()
            // Layout can finish before the UI update submits its Metal frame.
            // Measure through the draw, including coalesced layout passes.
            page = scroller.superview?.next as? ChatRowsController
            page?.onFrame = { [weak self] in self?.drawn() }
            link = CADisplayLink(target: self, selector: #selector(tick))
            link?.preferredFrameRateRange = rate
            link?.add(to: .main, forMode: .common)
        }
        @objc private func tick() {
            let end = scroller.contentSize.height + scroller.contentInset.bottom - scroller.bounds.height, y = scroller.contentOffset.y
            if y + step <= -scroller.contentInset.top { step = abs(step) } else if y + step >= end { step = -abs(step) }
            if began == nil { began = CACurrentMediaTime() }
            scroller.contentOffset.y = y + step
            scroller.setNeedsLayout()
            scroller.layoutIfNeeded()
        }
        private func drawn() {
            guard let began else { return }
            self.began = nil
            times.append((CACurrentMediaTime() - began) * 1000)
            if let mib = Self.footprint() { memory.append(mib) }
        }
        func stop() { page?.onFrame = nil; link?.invalidate(); times.sort(); memory.sort() }
        func at(_ part: Double) -> Double { times[min(times.count - 1, Int(Double(times.count) * part))] }
        func report(_ name: String) -> String {
            "SCROLL " + name.padding(toLength: 15, withPad: " ", startingAt: 0)
                + String(format: "%4d frames  median %5.1f  p90 %5.1f  p99 %5.1f  most %5.1f ms  over %.2f ms %d  tall %.0f", times.count, at(0.5), at(0.9), at(0.99), at(1),
                         budget, times.filter { $0 > budget }.count, scroller.contentSize.height)
                + (memory.isEmpty ? "" : String(format: "  footprint median %.1f max %.1f MiB", memory[memory.count / 2], memory[memory.count - 1]))
        }
    }

    /// The chat on screen is scrolled through by itself and its times are printed, for a phone nobody holds: `CASCADE_CHAT_SCROLL`
    /// is how many seconds of it.
    @MainActor static func scrollIfAsked() {
        guard let seconds = ProcessInfo.processInfo.environment["CASCADE_CHAT_SCROLL"].flatMap(Double.init) else { return }
        func chat(in view: UIView) -> UIScrollView? {
            if let scroller = view as? UIScrollView, scroller.superview?.next is ChatRowsController { return scroller }
            return view.subviews.lazy.compactMap { chat(in: $0) }.first
        }
        Task {
            try await Task.sleep(for: .seconds(5))
            let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
            guard let scroller = windows.lazy.compactMap({ chat(in: $0) }).first else { print("SCROLL no chat"); return }
            let run = Run(scroller, step: 120)
            try await Task.sleep(for: .seconds(seconds))
            run.stop()
            print(run.times.isEmpty ? "SCROLL no frames" : run.report("on screen"))
        }
    }
}
#endif
