import AppKit
import WebKit

/// The pages the app shows in web views — the chat, the diff, web pages, the device panel — worked as
/// a person would: their buttons, options, links and fields are read from the page, with where each
/// is on screen, and pressed or typed into through it. The accessibility tree does not reach into a
/// page (WebKit draws it in another process), so a page is asked for them itself, in a script world
/// of the app's own that the page's scripts cannot see.
@MainActor final class WebControl {
    struct Found {
        weak var view: WKWebView?
        let mark: String
    }
    /// What the last look found in pages, by id.
    private(set) var found: [String: Found] = [:]
    /// The chats among the pages looked at, by the id their elements begin with ("w2").
    private(set) var chats: [(id: String, view: WKWebView)] = []

    /// The interactive elements of every web view on screen, at most `limit` across them.
    func look(in windows: [NSWindow], limit: Int) async -> [UIElement] {
        found = [:]
        let views = Self.webViews(in: windows)
        chats = views.enumerated().filter { $0.element.url == ChatPageAssets.pageURL }.map { ("w\($0.offset + 1)", $0.element) }
        var elements: [UIElement] = []
        for (number, view) in views.enumerated() where elements.count < limit {
            guard let json = try? await view.evaluateJavaScript(Self.collect(limit: limit - elements.count), in: nil, contentWorld: .defaultClient) as? String,
                  let items = try? JSONDecoder().decode([Item].self, from: Data(json.utf8)) else { continue }
            let window = view.window.flatMap { $0.title == Self.appName ? nil : $0.title }
            for item in items {
                let id = "w\(number + 1).\(item.id)"
                found[id] = Found(view: view, mark: item.id)
                var at: String?
                if let x = item.x, let y = item.y, let host = view.window {
                    let pageY = view.isFlipped ? y : view.bounds.height - y
                    at = UIElement.place(of: host.convertToScreen(NSRect(origin: view.convert(NSPoint(x: x, y: pageY), to: nil), size: .zero)),
                                         in: host.frame)
                }
                elements.append(UIElement(id: id, kind: item.role, label: item.label, value: item.value, window: window,
                                          at: at, near: item.near))
            }
        }
        return elements
    }

    /// Clicks it as a pointer would: down, up and click, which React's handlers all answer.
    func press(_ id: String) async throws {
        guard let target = found[id], let view = target.view else { throw AppControl.Failure.unknown(id) }
        try VoiceGuard.check(view)
        let done = try? await view.evaluateJavaScript(Self.press(target.mark), in: nil, contentWorld: .defaultClient) as? Bool
        guard done == true else { throw AppControl.Failure.unknown(id) }
    }

    /// Clicks a place in a chat, `x` and `y` from 0 to 1 from its left and top: what is there, or what
    /// holds `words` nearest to it.
    func click(_ id: String, x: Double, y: Double, words: String) async throws {
        guard let view = chats.first(where: { $0.id == id })?.view else { throw AppControl.Failure.unknown(id) }
        try VoiceGuard.check(view)
        let done = try? await view.evaluateJavaScript(Self.click(x: x, y: y, words: words), in: nil, contentWorld: .defaultClient) as? Bool
        guard done == true else { throw AppControl.Failure.unknown(words.isEmpty ? id : words) }
    }

    /// Types into it as if typed, replacing what it held; `submit` presses Return.
    func type(_ text: String, into id: String, submit: Bool) async throws {
        guard let target = found[id], let view = target.view else { throw AppControl.Failure.unknown(id) }
        try VoiceGuard.check(view)
        view.window?.makeKeyAndOrderFront(nil)
        view.window?.makeFirstResponder(view)
        let script = Self.type(target.mark, text: text, submit: submit)
        let done = try? await view.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient) as? Bool
        guard done == true else { throw AppControl.Failure.notTypable(id) }
    }

    /// Where it is on screen, AppKit's coordinates.
    func frame(of id: String) async -> NSRect? {
        guard let target = found[id], let view = target.view, let window = view.window,
              let json = try? await view.evaluateJavaScript(Self.rect(target.mark), in: nil, contentWorld: .defaultClient) as? String,
              let rect = try? JSONDecoder().decode(Rect.self, from: Data(json.utf8)) else { return nil }
        // The page measures from its top left; a view that is not flipped measures from its bottom.
        let y = view.isFlipped ? rect.y : view.bounds.height - rect.y - rect.h
        let inWindow = view.convert(NSRect(x: rect.x, y: y, width: rect.w, height: rect.h), to: nil)
        return window.convertToScreen(inWindow)
    }

    // MARK: Pages

    private static let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Cascade"

    private struct Item: Decodable {
        let id: String
        let role: String
        let label: String
        let value: String?
        /// Its middle, in the page's coordinates.
        let x: Double?
        let y: Double?
        /// The start of the text around it, for a label the page shows more than once.
        let near: String?
    }
    private struct Rect: Decodable { let x, y, w, h: Double }

    /// Web views showing now: in a visible window, not hidden, with some of them in view.
    private static func webViews(in windows: [NSWindow]) -> [WKWebView] {
        var views: [WKWebView] = []
        func visit(_ view: NSView) {
            if view.isHidden { return }
            if let web = view as? WKWebView {
                if !web.visibleRect.isEmpty { views.append(web) }
                return
            }
            view.subviews.forEach(visit)
        }
        windows.compactMap(\.contentView).forEach(visit)
        return views
    }

    private static func quoted(_ text: String) -> String {
        let data = (try? JSONEncoder().encode(text)) ?? Data("\"\"".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    /// The page's controls in view, each marked with an id for the actions that follow.
    private static func collect(limit: Int) -> String {
        """
        (() => {
          document.querySelectorAll('[data-cascade-ax]').forEach(e => e.removeAttribute('data-cascade-ax'));
          const selector = 'button,a[href],input:not([type=hidden]),textarea,select,[role=button],[role=option],[role=radio],' +
            '[role=checkbox],[role=tab],[role=menuitem],[role=menuitemradio],[role=link],[role=switch],[role=combobox],' +
            '[contenteditable=""],[contenteditable=true],[onclick]';
          const out = [];
          let n = 0;
          // A chat's pictures too: pressing one opens it. One in a button is the button's.
          const chat = location.href === \(quoted(ChatPageAssets.pageURL.absoluteString));
          for (const el of document.querySelectorAll(selector + (chat ? ',img' : ''))) {
            const picture = el.tagName === 'IMG';
            if (picture && el.closest(selector)) continue;
            const r = el.getBoundingClientRect();
            if (r.width < 2 || r.height < 2 || r.bottom < 0 || r.right < 0 || r.top > innerHeight || r.left > innerWidth) continue;
            const style = getComputedStyle(el);
            if (style.visibility === 'hidden' || style.display === 'none' || el.disabled || el.getAttribute('aria-disabled') === 'true') continue;
            const tag = el.tagName.toLowerCase();
            // An icon is not a picture.
            if (picture && (r.width < 40 || r.height < 40)) continue;
            const typable = tag === 'textarea' || el.isContentEditable || (tag === 'input' && !['checkbox', 'radio', 'button', 'submit'].includes(el.type));
            let role = el.getAttribute('role') || (tag === 'a' ? 'link' : picture ? 'picture' : tag === 'select' ? 'pop-up' : typable ? (tag === 'input' ? 'text field' : 'text area')
              : tag === 'input' ? el.type : 'button');
            if (typable && role === 'textbox') role = 'text area';
            const text = s => (s || '').replace(/\\s+/g, ' ').trim();
            let label = text(el.getAttribute('aria-label')) || (typable ? '' : text(el.innerText)) || text(el.title) || text(el.placeholder || el.getAttribute('aria-placeholder') || el.dataset.placeholder);
            if (picture) label = text(el.alt) || 'picture';
            if (!label && typable) label = 'text box';
            if (!label) continue;
            const id = String(++n);
            el.setAttribute('data-cascade-ax', id);
            let value = null;
            // A password, a card's or a one-time code is never read out: only whether it holds one.
            const secret = el.type === 'password' || /^(cc-|one-time-code|current-password|new-password)/.test(el.getAttribute('autocomplete') || '');
            if (typable && secret) value = el.value ? '(hidden)' : null;
            else if (typable) value = text(el.value ?? el.innerText).slice(0, 60) || null;
            else if (el.getAttribute('aria-checked') || el.getAttribute('aria-selected')) value = (el.getAttribute('aria-checked') || el.getAttribute('aria-selected')) === 'true' ? 'selected' : null;
            out.push({ id, role, label: label.slice(0, 90), value, x: r.left + r.width / 2, y: r.top + r.height / 2, el });
            if (out.length >= \(limit)) break;
          }
          // A label the page shows more than once ("Copy message") is told apart by the words
          // around it: the nearest enclosing block's own text, its start.
          const counts = {};
          for (const item of out) counts[item.label] = (counts[item.label] || 0) + 1;
          for (const item of out) {
            if (counts[item.label] > 1) {
              for (let up = item.el.parentElement; up && up !== document.body; up = up.parentElement) {
                const words = (up.innerText || '').replace(/\\s+/g, ' ').trim();
                if (words.length > item.label.length + 12) { item.near = words.slice(0, 60); break; }
              }
            }
            delete item.el;
          }
          return JSON.stringify(out);
        })()
        """
    }

    private static func element(_ mark: String) -> String {
        "document.querySelector('[data-cascade-ax=\"' + \(quoted(mark)) + '\"]')"
    }

    private static func press(_ mark: String) -> String {
        """
        (() => {
          const el = \(element(mark));
          if (!el) return false;
          el.scrollIntoView({ block: 'nearest' });
          const r = el.getBoundingClientRect();
          \(clicked(x: "r.left + r.width / 2", y: "r.top + r.height / 2"))
          return true;
        })()
        """
    }

    /// Clicks what is at a place of the page: the control there when it holds the words named, or the one
    /// nearest to it that does, since a place read off a picture is a little off. Never the place alone,
    /// since the page may have changed since the picture: with no words, only what shows none there.
    static func click(x: Double, y: Double, words: String) -> String {
        """
        (() => {
          const x = \(x) * innerWidth, y = \(y) * innerHeight;
          const plain = s => (s || '').replace(/\\s+/g, ' ').trim().toLowerCase();
          const words = plain(\(quoted(words)));
          const holds = el => plain(el.innerText || el.getAttribute('aria-label') || el.alt).includes(words);
          const control = 'button,a[href],input,textarea,select,summary,img,[role=button],[role=option],[role=radio],[role=checkbox],' +
            '[role=tab],[role=menuitem],[role=link],[role=switch],[onclick]';
          const there = document.elementFromPoint(x, y);
          let el = there?.closest(control);
          if (!words) {
            if (!el || plain(el.innerText)) return false;
          } else if (!el || !holds(el)) {
            // What is there and is no control may still answer a click.
            el = there && there !== document.body && there !== document.documentElement && holds(there) ? there : null;
            let best = Infinity;
            for (const one of document.querySelectorAll(control)) {
              const r = one.getBoundingClientRect();
              if (r.width < 2 || r.height < 2 || r.bottom < 0 || r.top > innerHeight || !holds(one)) continue;
              const far = Math.hypot(Math.max(r.left - x, 0, x - r.right), Math.max(r.top - y, 0, y - r.bottom));
              if (far < best) { best = far; el = one; }
            }
          }
          if (!el) return false;
          \(clicked(x: "x", y: "y"))
          return true;
        })()
        """
    }

    /// Down, up and click on `el`.
    private static func clicked(x: String, y: String) -> String {
        """
          const at = { bubbles: true, cancelable: true, composed: true, view: window, clientX: \(x), clientY: \(y), button: 0 };
          el.dispatchEvent(new PointerEvent('pointerdown', { ...at, pointerType: 'mouse', isPrimary: true }));
          el.dispatchEvent(new MouseEvent('mousedown', at));
          el.focus?.();
          el.dispatchEvent(new PointerEvent('pointerup', { ...at, pointerType: 'mouse', isPrimary: true }));
          el.dispatchEvent(new MouseEvent('mouseup', at));
          el.click();
        """
    }

    private static func type(_ mark: String, text: String, submit: Bool) -> String {
        """
        (() => {
          const el = \(element(mark));
          if (!el) return false;
          el.focus();
          // No text: Return alone, and what the field holds stays.
          const text = \(quoted(text));
          if (text !== '' && el.isContentEditable) {
            document.getSelection().selectAllChildren(el);
          } else if (text !== '' && typeof el.select === 'function') {
            el.select();
          }
          // As typed: the page's own input handlers hear it.
          if (text !== '' && !document.execCommand('insertText', false, text)) {
            const setter = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(el), 'value')?.set;
            if (!setter) return false;
            setter.call(el, text);
            el.dispatchEvent(new Event('input', { bubbles: true }));
          }
          if (\(submit)) {
            for (const type of ['keydown', 'keypress', 'keyup']) {
              el.dispatchEvent(new KeyboardEvent(type, { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true, cancelable: true }));
            }
          }
          return true;
        })()
        """
    }

    private static func rect(_ mark: String) -> String {
        """
        (() => {
          const el = \(element(mark));
          if (!el) return null;
          el.scrollIntoView({ block: 'nearest' });
          const r = el.getBoundingClientRect();
          return JSON.stringify({ x: r.left, y: r.top, w: r.width, h: r.height });
        })()
        """
    }
}
