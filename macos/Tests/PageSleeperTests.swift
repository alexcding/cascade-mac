import AppKit
import Foundation
import Network
import Testing
import WebKit
import XCTest

/// Pages to load, served on this Mac: what sleeps and wakes has to be a real page at a real address.
private final class TinyWeb: @unchecked Sendable {
    private let listener = try! NWListener(using: .tcp, on: .any)
    private let queue = DispatchQueue(label: "tiny-web")
    private var seen: [String] = []
    var asked: [String] { queue.sync { seen } }

    func start() async throws -> String {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: queue)
            read(connection, Data())
        }
        listener.start(queue: queue)
        for _ in 0..<200 where (listener.port?.rawValue ?? 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        return "http://127.0.0.1:\(try XCTUnwrap(listener.port?.rawValue))"
    }
    deinit { listener.cancel() }

    private func read(_ connection: NWConnection, _ sofar: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
            guard let self, let data else { connection.cancel(); return }
            let all = sofar + data
            guard let head = String(data: all, encoding: .utf8), head.contains("\r\n\r\n") else { read(connection, all); return }
            let words = head.split(separator: " ", maxSplits: 2).map(String.init)
            if words.count > 1, words[1] != "/favicon.ico" { seen.append("\(words[0]) \(words[1])") }
            let body = Self.page(words.count > 1 ? words[1] : "/")
            let answer = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            connection.send(content: Data(answer.utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
    }
    private static func page(_ path: String) -> String {
        switch path {
        case "/form": "<title>Form</title><textarea id=t></textarea><input type=search id=s><form method=post action=/sent><button id=b>Go</button></form>"
        case "/editor": """
            <title>Editor</title><div id=e contenteditable><p><br></p></div><script>
            e.addEventListener('paste', (event) => { event.preventDefault(); e.innerHTML = '<p>a pasted log</p>' })</script>
            """
        case "/frame": "<title>Frame</title><iframe src=/form></iframe>"
        default: "<title>Page \(path)</title><body style='height:5000px'>\(path)"
        }
    }
}

@MainActor private func eventually(_ what: String, _ condition: () -> Bool) async throws {
    for _ in 0..<500 { if condition() { return }; try await Task.sleep(for: .milliseconds(10)) }
    XCTFail("never: \(what)")
}
@MainActor private func loaded(_ page: BrowserPage, _ title: String) async throws {
    try await eventually("\(title) loads") { page.webView?.isLoading == false && page.title == title }
}
/// Lets the page go if it may: what the sweep does with one that is due.
@MainActor private func letGo(_ page: BrowserPage) async -> Bool {
    await withCheckedContinuation { answer in page.sleepUnlessEdited { answer.resume(returning: $0) } }
}
@MainActor private func script(_ page: BrowserPage, _ source: String) async throws {
    _ = try await page.webView?.evaluateJavaScript(source + "; true")
}

@MainActor @Test func theFewSeenLastStayAndNoneForLongerThanTheLimit() {
    let now = ContinuousClock.now, limits = PageSleeper.Limits()
    func due(_ pages: [(Int, PageSleeper.Hold)]) -> (go: [Int], next: ContinuousClock.Instant?) {
        PageSleeper.due(pages.map { (now - .seconds($0.0), $0.1) }, limits: limits, now: now)
    }
    #expect(due([]).go.isEmpty && due([]).next == nil, "nothing hidden: nothing to look at again")
    let five = due([(50, .none), (10, .none), (40, .none), (20, .none), (30, .none)])
    #expect(five.go.sorted() == [0, 2], "all but the three seen last")
    #expect(five.next == now - .seconds(30) + limits.hidden, "the next look is when the first of those is due")
    #expect(due([(5, .none), (1200, .none)]).go == [1], "twenty minutes unseen, however few there are")
    // One held awake neither goes nor takes a place, and is asked again.
    let held = due([(9000, .awake), (1, .none), (2, .none), (3, .none)])
    #expect(held.go.isEmpty && held.next == now + limits.again)
    // A page loading, or a popup and its opener, is spared by the count alone.
    #expect(due([(1, .none), (2, .none), (3, .none), (4, .count)]).go.isEmpty)
    #expect(due([(1300, .count)]).go == [0])
}

@MainActor private final class SleeperWorkspace: WorkspaceServing {
    func workspaceState(in context: WorkspaceContext) -> SessionWorkspaceState { SessionWorkspaceState() }
}

/// One at a time, as XCTest runs them: real pages loading all at once would take the main thread from the tests beside them.
@MainActor final class PageSleeperTests: XCTestCase {
    private func expectSleep(_ page: BrowserPage, line: UInt = #line) async {
        let slept = await letGo(page)
        XCTAssertTrue(slept && page.asleep && page.webView == nil, "it sleeps", line: line)
    }
    private func expectAwake(_ page: BrowserPage, line: UInt = #line) async {
        let slept = await letGo(page)
        XCTAssertTrue(!slept && !page.asleep && page.webView != nil, "it stays awake", line: line)
    }

    func testASleepingPageGivesItsProcessBackAndWakesWhereItWas() async throws {
        let web = TinyWeb(), base = try await web.start()
        let page = BrowserPage(.init(url: base + "/a", title: ""))
        defer { page.evict() }
        page.shown = true
        // On screen, where WebKit notes how far a page is scrolled.
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 200), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = page.materialize()
        window.showInSight()
        defer { window.close() }
        try await loaded(page, "Page /a")
        page.navigate(base + "/b")
        try await loaded(page, "Page /b")
        page.zoom(0.5)
        try await script(page, "sessionStorage.setItem('signed', 'in'); scrollTo(0, 1500)")
        try await Task.sleep(for: .milliseconds(1500))
        let process = BrowserPage.processID(of: try XCTUnwrap(page.webView))
        XCTAssertGreaterThan(process, 0)
        var hidden = 0
        page.hidden = { hidden += 1 }
        page.shown = false
        XCTAssertTrue(hidden == 1, "a page that leaves the screen says so")
        await expectSleep(page)
        XCTAssertTrue(page.asleep && page.webView == nil)
        XCTAssertTrue(page.record == .init(id: page.id, url: base + "/b", title: "Page /b"), "the tab stays as it was")
        try await eventually("its process ends") { kill(process, 0) != 0 }

        page.shown = true
        let view = try XCTUnwrap(page.webView)
        window.contentView = view
        XCTAssertTrue(!page.asleep && view.pageZoom == 1.5)
        try await loaded(page, "Page /b")
        XCTAssertTrue(view.url?.absoluteString == base + "/b" && view.canGoBack)
        var top = 0
        for _ in 0..<200 where top < 1400 {
            top = try await view.evaluateJavaScript("Math.round(scrollY)") as? Int ?? 0
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(top >= 1400, "scrolled to where it was")
        let signed = try await view.evaluateJavaScript("sessionStorage.getItem('signed')") as? String
        XCTAssertEqual(signed, "in", "still signed in")
        page.back()
        try await loaded(page, "Page /a")
    }

    func testAPageWithUnsentTextStaysAwakeUntilItIsSent() async throws {
        let web = TinyWeb(), base = try await web.start()
        let page = BrowserPage(.init(url: base + "/form", title: ""))
        defer { page.evict() }
        page.materialize()
        try await loaded(page, "Form")
        // As typing does: the field is told, as the page's own script would hear it.
        let type = "const t = document.getElementById('t'); t.focus(); document.execCommand('insertText', false, 'a long reply')"
        try await script(page, type)
        await expectAwake(page)
        // Sent: the field is emptied, as a page does.
        try await script(page, "document.getElementById('t').value = ''")
        // What is typed in a search field is not a reply.
        try await script(page, "document.getElementById('s').focus(); document.execCommand('insertText', false, 'cats')")
        await expectSleep(page)

        // An editor that puts in what is pasted itself, and another paragraph in place of the one it was pasted in.
        let editor = BrowserPage(.init(url: base + "/editor", title: ""))
        defer { editor.evict() }
        editor.materialize()
        try await loaded(editor, "Editor")
        try await script(editor, "document.querySelector('p').dispatchEvent(new ClipboardEvent('paste', { bubbles: true, cancelable: true, composed: true }))")
        let pasted = try await editor.webView?.evaluateJavaScript("document.querySelector('#e').textContent") as? String
        XCTAssertEqual(pasted, "a pasted log")
        await expectAwake(editor)

        // In a frame the page around it cannot look into.
        let framed = BrowserPage(.init(url: base + "/frame", title: ""))
        defer { framed.evict() }
        framed.materialize()
        try await loaded(framed, "Frame")
        XCTAssertTrue(framed.hold == .none)
        try await script(framed, "{ const d = frames[0].document; d.getElementById('t').focus(); d.execCommand('insertText', false, 'card') }")
        try await eventually("the frame tells") { framed.hold == .awake }
        framed.navigate(base + "/a")
        try await loaded(framed, "Page /a")
        XCTAssertTrue(framed.hold == .none, "another page: that text is gone")
    }

    func testAPageThatAnsweredAFormIsNotLoadedAgain() async throws {
        let web = TinyWeb(), base = try await web.start()
        let page = BrowserPage(.init(url: base + "/form", title: ""))
        defer { page.evict() }
        page.materialize()
        try await loaded(page, "Form")
        try await script(page, "document.getElementById('b').click()")
        try await loaded(page, "Page /sent")
        XCTAssertTrue(page.hold == .awake)
        try await script(page, "location.hash = 'end'")
        try await eventually("the link within it") { page.webView?.url?.fragment == "end" }
        // A link within the page leaves it the form's answer.
        await expectAwake(page)
        XCTAssertTrue(web.asked.filter { $0 == "POST /sent" }.count == 1)
        page.navigate(base + "/a")
        try await loaded(page, "Page /a")
        XCTAssertTrue(page.hold == .none)
    }

    func testHiddenTabsOfEverySessionSleepAndWakeWhenPicked() async throws {
        let web = TinyWeb(), base = try await web.start(), service = SleeperWorkspace()
        let limits = PageSleeper.Limits(kept: 2, hidden: .seconds(600), settle: .milliseconds(50), again: .seconds(1))
        let store = ViewerStore(pageLimits: limits)
        store.prepareContext = { $0.configureWorkspace(factory: NativeWorkspaceFeatureFactory(), service: service) }
        let one = store.select(id: "task:one", url: base + "/1", title: "")
        let first = try XCTUnwrap(one.activePage)
        try await loaded(first, "Page /1")
        let second = try XCTUnwrap(one.open(base + "/2")), third = try XCTUnwrap(one.open(base + "/3"))
        try await loaded(second, "Page /2"); try await loaded(third, "Page /3")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(first.webView != nil && second.webView != nil, "two hidden pages are within the count")
        let two = store.select(id: "task:two", url: base + "/4", title: "")
        let fourth = try XCTUnwrap(two.activePage)
        try await loaded(fourth, "Page /4")
        try await eventually("the one seen longest ago sleeps") { first.asleep }
        XCTAssertTrue(!second.asleep && !third.asleep && !fourth.asleep)
        XCTAssertTrue(one.snapshot.pages.map(\.url) == [base + "/1", base + "/2", base + "/3"], "its tab is still there")

        one.select(first)
        XCTAssertTrue(first.asleep == false, "picked, it loads")
        store.select(id: "task:one", url: "", title: "")
        try await loaded(first, "Page /1")
        XCTAssertTrue(first.webView != nil)
        await store.remove(id: "task:one"); await store.remove(id: "task:two"); await store.stop()
    }

    func testASleepingPageBehindAShutPanelWakesOnlyWhenThePanelOpens() async throws {
        let web = TinyWeb(), base = try await web.start(), service = SleeperWorkspace()
        let store = ViewerStore(pageLimits: .init(kept: 0, hidden: .seconds(600), settle: .milliseconds(50), again: .seconds(1)))
        store.prepareContext = { $0.configureWorkspace(factory: NativeWorkspaceFeatureFactory(), service: service) }
        // The Terminal: a panel beside a shell, which can be shut.
        let context = store.select(id: "scratch", url: base + "/1", title: "")
        let page = try XCTUnwrap(context.activePage)
        try await loaded(page, "Page /1")
        XCTAssertTrue(page.shown)
        try await script(page, "sessionStorage.setItem('signed', 'in')")
        context.setPane(.off)
        try await eventually("it sleeps behind the shut panel") { page.asleep }
        store.reloadLivePages()
        store.deactivate()
        store.select(id: "scratch", url: "", title: "")
        XCTAssertTrue(page.asleep, "nobody sees it: going back to its session loads nothing")
        context.setPane(.term)
        XCTAssertTrue(!page.asleep && page.webView != nil)
        try await loaded(page, "Page /1")
        let signed = try await page.webView?.evaluateJavaScript("sessionStorage.getItem('signed') === null") as? Bool
        XCTAssertEqual(signed, true, "website data cleared while it slept is gone")
        await store.remove(id: "scratch"); await store.stop()
    }

    func testASessionsPageLoadsOnlyOnceItIsOnScreen() async throws {
        let web = TinyWeb(), base = try await web.start(), service = SleeperWorkspace()
        let store = ViewerStore()
        store.prepareContext = { $0.configureWorkspace(factory: NativeWorkspaceFeatureFactory(), service: service) }
        // As a launch finds it: the panel was shut when the app was last quit.
        let context = store.restore(id: "scratch", url: base + "/1", title: "")
        context.setPane(.off)
        store.select(id: "scratch", url: "", title: "")
        let page = try XCTUnwrap(context.activePage)
        XCTAssertTrue(context.pane == .off && page.webView == nil, "behind the shut panel nothing loads")
        context.setPane(.term)
        try await loaded(page, "Page /1")

        let blank = context.openBlankPage()
        XCTAssertTrue(blank.shown && blank.webView == nil, "a New Tab has nothing to load")
        blank.navigate(base + "/2")
        try await loaded(blank, "Page /2")
        await store.remove(id: "scratch"); await store.stop()
    }

    func testLettingAPopupGoLeavesThePageThatOpenedItRunning() async throws {
        let web = TinyWeb(), base = try await web.start()
        let context = WorkspaceContext(id: "task:popup", sourceURL: base + "/a", title: "")
        let page = try XCTUnwrap(context.activePage)
        page.materialize().configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        try await loaded(page, "Page /a")
        try await script(page, "window.child = window.open('/b', 'child', 'width=300,height=300')")
        try await eventually("the popup opens") { context.pages.count == 2 }
        let popup = try XCTUnwrap(context.pages.first { $0 !== page })
        XCTAssertTrue(popup.opener === page)
        try await loaded(popup, "Page /b")
        let process = BrowserPage.processID(of: try XCTUnwrap(page.webView))
        await expectSleep(popup)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(page.error == nil && kill(process, 0) == 0)
        let answer = try await page.webView?.evaluateJavaScript("1 + 1") as? Int
        XCTAssertEqual(answer, 2, "it still answers")
        context.close(page); context.close(popup)
    }
}
