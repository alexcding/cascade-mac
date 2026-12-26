import Foundation
import WebKit

/// Lets hidden web tabs go, as Alma does (`bp_sleep.go`): each page is a web process of its own, hundreds of
/// megabytes and gigabytes for a heavy one, and every tab of every session kept its page until it was closed. Now a
/// tab nobody sees keeps its page only while it is one of the few seen last, and for a while at most. Then its page
/// sleeps (`BrowserPage.sleep`): the tab stays, and showing it loads the page again where it was.
///
/// Nothing runs while no page is hidden: a page hidden asks for a look, and a look asks for the next.
@MainActor final class PageSleeper {
    struct Limits {
        /// How many hidden pages stay, those seen last, across every session.
        var kept = 3
        /// How long a hidden page stays, one of those or not.
        var hidden: Duration = .seconds(20 * 60)
        /// How long after a page is hidden the first look comes, so going back and forth costs nothing.
        var settle: Duration = .seconds(5)
        /// How long until a page that could not sleep is asked again.
        var again: Duration = .seconds(60)
    }
    /// What keeps a hidden page awake.
    enum Hold {
        case none
        /// Over the count, but not for ever: a page still loading, or a sign-in popup and the page it answers to.
        case count
        /// For as long as it lasts: sound, a call, a download, a dialog, a paired device watching, unsent text.
        case awake
    }

    private let limits: Limits
    private let pages: () -> [BrowserPage]
    private var timer: Task<Void, Never>?
    private var wakes: ContinuousClock.Instant?

    init(limits: Limits = Limits(), pages: @escaping () -> [BrowserPage]) {
        self.limits = limits; self.pages = pages
    }

    func pageHidden() { look(at: .now + limits.settle) }
    func stop() { timer?.cancel(); timer = nil; wakes = nil }

    /// Which of the hidden pages are to go now, and when the first of the others is due.
    static func due(_ hidden: [(seen: ContinuousClock.Instant, hold: Hold)], limits: Limits,
                    now: ContinuousClock.Instant) -> (go: [Int], next: ContinuousClock.Instant?) {
        var go: [Int] = [], next: ContinuousClock.Instant?
        func ask(_ time: ContinuousClock.Instant) { next = min(next ?? time, time) }
        var place = 0
        for index in hidden.indices.sorted(by: { hidden[$0].seen > hidden[$1].seen }) {
            let page = hidden[index], due = page.seen + limits.hidden
            // One held awake takes no place from the others.
            if page.hold == .awake { ask(now + limits.again); continue }
            defer { place += 1 }
            if now >= due || (place >= limits.kept && page.hold == .none) { go.append(index); continue }
            ask(place >= limits.kept ? min(due, now + limits.again) : due)
        }
        return (go, next)
    }

    func look() {
        timer?.cancel(); timer = nil; wakes = nil
        let live = pages().filter { $0.webView != nil }
        let openers = Set(live.compactMap { $0.opener.map(ObjectIdentifier.init) })
        let hidden = live.filter { !$0.shown }
        let now = ContinuousClock.now
        let (go, next) = Self.due(hidden.map { page in
            let hold = page.hold
            let linked = page.opener?.webView != nil || openers.contains(ObjectIdentifier(page))
            return (page.seen, hold == .none && linked ? .count : hold)
        }, limits: limits, now: now)
        if let next { look(at: next) }
        for page in go.map({ hidden[$0] }) {
            page.sleepUnlessEdited { [weak self] slept in
                guard let self, !slept else { return }
                look(at: .now + limits.again)
            }
        }
    }

    private func look(at time: ContinuousClock.Instant) {
        if let wakes, wakes <= time { return }
        timer?.cancel()
        wakes = time
        timer = Task { [weak self] in
            // The Mac's own sleep counts: hours with the lid shut are hours nobody looked.
            try? await Task.sleep(until: time, tolerance: .seconds(1), clock: .continuous)
            guard !Task.isCancelled else { return }
            self?.look()
        }
    }
}

/// Knows whether something was typed in a page that is still there, so a page with unsent text is never let go.
/// It runs in a script world of the app's own: the page sees nothing of it, and it tells only that there is text,
/// never what it is.
@MainActor final class PageEdits: NSObject, WKScriptMessageHandler {
    private static let shared = PageEdits()
    private static let world = WKContentWorld.world(name: "cascade-edits")
    private static let handler = "cascadeEdited"
    /// A field counts while it is in the page and holds text: one sent is emptied or gone. What a frame holds cannot
    /// be asked from the page around it, so a frame says once that it was typed in.
    private static let source = """
    (() => {
      const typed = new Set();
      const text = (field) => field.isContentEditable ? field.textContent : field.value;
      globalThis.cascadeHoldsText = () => {
        for (const field of typed) if (!field.isConnected) typed.delete(field);
        return [...typed].some((field) => (text(field) || "").trim() !== "");
      };
      const others = ["button", "checkbox", "color", "file", "hidden", "image", "radio", "range", "reset", "search", "submit"];
      let told = false;
      const heard = (event) => {
        let field = event.composedPath()[0];
        if (!(field instanceof Element)) return;
        // The editor itself, not the paragraph in it, which it may put another in place of.
        while (field.isContentEditable && field.parentElement?.isContentEditable) field = field.parentElement;
        if (!field.isContentEditable && !(field instanceof HTMLTextAreaElement)
            && !(field instanceof HTMLInputElement && !others.includes(field.type))) return;
        if (window === top) { typed.add(field); return; }
        if (told) return;
        told = true;
        webkit.messageHandlers.\(handler).postMessage(null);
      };
      // An editor that puts in what is pasted or dropped by itself has no `input` for it.
      for (const kind of ["input", "beforeinput", "paste", "drop"]) addEventListener(kind, heard, true);
    })();
    """

    /// For a page's own configuration. A popup's comes from the page that opened it, and has this already.
    static func watch(_ configuration: WKWebViewConfiguration) {
        let content = configuration.userContentController
        content.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world))
        content.add(shared, contentWorld: world, name: handler)
    }
    /// A page that cannot answer has crashed, and holds nothing.
    static func holdsText(_ view: WKWebView, answer: @escaping @MainActor (Bool) -> Void) {
        view.evaluateJavaScript("typeof cascadeHoldsText === 'function' && cascadeHoldsText()", in: nil, in: world) { result in
            answer((try? result.get()) as? Bool ?? false)
        }
    }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        (message.webView?.navigationDelegate as? BrowserPage)?.editedInFrame()
    }
}
