import AppKit
import WebKit

/// Something on screen a person could click, pick or type into, as the app's own accessibility
/// tree describes it: what VoiceOver reads. `id` names it until the next look.
struct UIElement: Equatable, Sendable, Encodable {
    let id: String
    /// Button, row, tab, text field, checkbox, menu button, link and so on, in plain words.
    let kind: String
    let label: String
    /// A field's text, a checkbox's state, a pop-up's choice; nil where it has none.
    let value: String?
    /// The window it is in, when it is not the main one.
    let window: String?
    /// Where it is in its window, from its left and its top, in hundredths: "x 4 y 31". What tells
    /// apart two of the same name, and what "the one on the right" or "the second" means.
    var at: String? = nil
    /// The start of the text around it, for a label shown more than once.
    var near: String? = nil
    /// The items of its right-click menu, a row's (a session's Rename…, Remove…), as it would open now.
    var menu: [String]? = nil

    /// The place of `frame`'s middle in `window`, both in screen coordinates.
    static func place(of frame: NSRect, in window: NSRect) -> String? {
        guard window.width > 0, window.height > 0 else { return nil }
        let x = Int(((frame.midX - window.minX) / window.width * 100).rounded())
        let y = Int(((window.maxY - frame.midY) / window.height * 100).rounded())
        return "x \(min(max(x, 0), 100)) y \(min(max(y, 0), 100))"
    }
}

/// The app working its own interface as VoiceOver does: every button, row, tab and field in its
/// windows, read from the accessibility tree and pressed, picked or typed into through it. No
/// permission is needed, since it is the app's own tree, read in its own process. SwiftUI builds
/// that tree only for an assistive client, so the first look asks for it (`AXEnhancedUserInterface`),
/// as one would; nothing is drawn differently. Each value is asked through the `NSAccessibility`
/// protocol's method when the element has it, and through the older attribute call when it does not
/// or it answers nothing: SwiftUI's hosting views give their SwiftUI contents only through the
/// method, and a list's rows their role only through the attribute. The methods are called by
/// selector, after asking whether the element has them, since one missing is a crash.
@MainActor final class AppControl {
    /// Voice control's, and `cascade-control`'s: each its own ids, so a look by one never changes
    /// what the other's ids name while it is about to act on them.
    static let voice = AppControl()
    static let program = AppControl()

    /// What the last look found, by id, for the actions that follow it.
    private var found: [String: NSObject] = [:]
    /// The pages in web views, which the accessibility tree does not reach into: ids `w1.3`.
    private let web = WebControl()
    /// What is inside the terminals on screen: ids `c1.3`.
    private let terminals = TerminalControl()
    /// The pictures the model was last sent, which `click` names places in.
    private var pictures: [VoicePicture] = []
    private static var treeOn = false

    /// Asks SwiftUI for its tree, which it builds over the next moments: done when voice control
    /// starts and before the first look a program asks for, so that look finds everything.
    /// Returns whether it was off until now.
    @discardableResult static func prepare() -> Bool {
        guard !treeOn else { return false }
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        treeOn = true
        return true
    }

    /// Voice control stopped: SwiftUI no longer keeps the tree up for it. `cascade-control`'s next
    /// request asks for it again.
    static func release() {
        guard treeOn else { return }
        NSApp.accessibilitySetValue(false, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        treeOn = false
    }

    /// What only a person presses when nobody asked just then (a task woken on its own, a program):
    /// approving, allowing, deleting, discarding. Text on screen may be written to trick the model.
    /// The words are a second line only: a prompt is known first by what it is (`inDialog`,
    /// `VoiceGuard`), since a "Yes" may approve and a label may be in another language.
    /// The app's own labels are known in every language it speaks (`personLabels`).
    static func needsPerson(_ label: String, own: NSRegularExpression? = ownPersonLabels) -> Bool {
        let label = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return hasPersonWord(label)
            || own?.firstMatch(in: label, range: NSRange(label.startIndex..., in: label)) != nil
    }

    /// Those of the language the app runs in.
    static let ownPersonLabels = Bundle.main.url(forResource: "Localizable", withExtension: "strings")
        .flatMap { NSDictionary(contentsOf: $0) as? [String: String] }.flatMap { personLabels($0) }

    /// The app's labels that only a person presses, as one language's strings say them: the English of
    /// each is its key, so its translation is known by the English words and no language needs a list
    /// of its own. A label matches whole, with anything where a name or a number goes.
    static func personLabels(_ table: [String: String]) -> NSRegularExpression? {
        let labels = table.compactMap { key, value -> String? in
            // Longer ones are explanations, which nothing presses.
            guard key.count <= 60, hasPersonWord(key) else { return nil }
            let pieces = value.replacing(/%(?:\d+\$)?(?:lld|ld|d|f|@)/, with: "\u{0}").components(separatedBy: "\u{0}")
            guard pieces.contains(where: { $0.contains(where: \.isLetter) }) else { return nil }
            return pieces.map { NSRegularExpression.escapedPattern(for: $0.replacingOccurrences(of: "%%", with: "%")) }
                .joined(separator: ".*")
        }
        guard !labels.isEmpty else { return nil }
        return try? NSRegularExpression(pattern: "^(?:" + labels.sorted().joined(separator: "|") + ")$",
                                        options: [.caseInsensitive, .dotMatchesLineSeparators])
    }

    private static func hasPersonWord(_ label: String) -> Bool {
        let words = #"\b(allow|approve|accept|confirm|grant|trust|delete|remove|discard|trash|revoke|uninstall|install|erase|"#
            + #"force|reset|always|yes|ok|okay|continue|proceed|agree|overwrite|replace|don'?t ask|"#
            + #"merge|push|commit|publish|revert|rebase|quit|sign out|log out)\b"#
        // Languages written without spaces have no word boundaries to match on.
        let unspaced = #"允许|批准|同意|确认|确定|授权|信任|删除|移除|丢弃|撤销|卸载|安装|覆盖|继续|是的|总是|合并|推送|提交|发布|退出|"#
            + #"許可|承認|削除|続行|はい|マージ|プッシュ|コミット|公開|終了|허용|승인|삭제|계속|예|병합|푸시|커밋|게시|종료"#
        return label.range(of: words, options: [.regularExpression, .caseInsensitive]) != nil
            || label.range(of: unspaced, options: .regularExpression) != nil
    }

    /// Whether it is in a dialog, a sheet or a modal window: where an app asks a person to decide.
    func inDialog(_ id: String) -> Bool {
        if let window = window(of: id),
           window.sheetParent != nil || window.isModalPanel || NSApp.modalWindow === window || window.styleMask.contains(.docModalWindow) {
            return true
        }
        var node: NSObject? = found[id]
        for _ in 0..<40 {
            guard let current = node else { break }
            let role = Self.role(current)
            let subrole = current.accessibilityAttributeValue(.subrole) as? String
            if role == NSAccessibility.Role.sheet.rawValue || subrole == "AXDialog" || subrole == "AXSystemDialog" { return true }
            node = current.accessibilityAttributeValue(.parent) as? NSObject
        }
        return false
    }

    /// Whether text typed into it goes to a terminal: a terminal's own view, or one inside it.
    func isTerminal(_ id: String) -> Bool {
        found[id].flatMap(Self.view).map(Self.isTerminal) ?? false
    }

    static func isTerminal(_ responder: NSResponder?) -> Bool {
        var view = responder as? NSView
        while let current = view {
            let kind = String(describing: Swift.type(of: current))
            if kind.localizedCaseInsensitiveContains("terminal") || kind.localizedCaseInsensitiveContains("ghostty") { return true }
            view = current.superview
        }
        return false
    }

    /// The last look's element by id.
    func element(_ id: String) -> UIElement? { lastLook[id] }
    private var lastLook: [String: UIElement] = [:]

    /// The window an element of the last look is in.
    func window(of id: String) -> NSWindow? {
        if let page = web.found[id] { return page.view?.window }
        if let terminal = terminals.found[id] { return terminal.view?.window }
        guard let element = found[id] else { return nil }
        return Self.view(of: element)?.window ?? (element.accessibilityAttributeValue(.window) as? NSWindow)
    }

    /// The interactive elements of the app's visible windows, the main one first, at most `limit`.
    /// `terminals`: what is inside the terminals too, for what a person asks aloud.
    func look(limit: Int = 300, terminals inside: Bool = false) async -> [UIElement] {
        let native = lookNative(limit: limit)
        pictures = []
        // The pages shown in the windows: the chat and its questions, the diff, web pages.
        async let shown = web.look(in: Self.windows(), limit: max(0, limit - native.count))
        var elements = native
        if inside { elements += await terminals.look(in: Self.windows()) } else { terminals.forget() }
        elements += await shown
        lastLook = Dictionary(elements.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return elements
    }

    /// The terminals and chats of the last look, which the model may be sent pictures of.
    var views: [VoiceTargets.Named] {
        terminals.views.map { .init(id: $0.id, name: "a terminal") } + web.chats.map { .init(id: $0.id, name: "a chat") }
    }

    func takePictures() async -> [VoicePicture] {
        pictures = await VoicePictures.take(terminals.views.map { ($0.id, $0.view) } + web.chats.map { ($0.id, $0.view) })
        return pictures
    }

    /// The terminal or chat a place in a picture is in, and where, from 0 to 1 from its left and top.
    private func place(_ target: String) -> (view: NSView, id: String, x: Double, y: Double)? {
        let parts = target.split(separator: " ")
        guard parts.count == 3, let x = Double(parts[1]), let y = Double(parts[2]),
              let picture = pictures.first(where: { $0.id == parts[0] }), picture.width > 0, picture.height > 0,
              let view = terminals.views.first(where: { $0.id == picture.id })?.view ?? web.chats.first(where: { $0.id == picture.id })?.view else { return nil }
        return (view, picture.id, min(1, max(0, x / Double(picture.width))), min(1, max(0, y / Double(picture.height))))
    }

    /// Clicks a place in a picture, at `words` when they are written near it.
    func click(_ target: String, words: String) async throws {
        guard let place = place(target) else { throw Failure.unknown(target) }
        if place.view is WKWebView { try await web.click(place.id, x: place.x, y: place.y, words: words) }
        else { try await terminals.click(place.id, x: place.x, y: place.y, words: words) }
    }

    /// Where a place in a picture is on screen, and its window.
    func spot(_ target: String) -> (frame: NSRect, window: NSWindow)? {
        guard let place = place(target), let window = place.view.window else { return nil }
        let bounds = place.view.bounds
        let point = NSPoint(x: bounds.minX + place.x * bounds.width, y: place.view.isFlipped ? place.y * bounds.height : bounds.height - place.y * bounds.height)
        return (window.convertToScreen(place.view.convert(NSRect(x: point.x - 1, y: point.y - 1, width: 2, height: 2), to: nil)), window)
    }

    /// Whether it acts inside a terminal: a link, a picture or a choice there, or a place in its picture.
    func inTerminal(_ command: VoiceCommand) -> Bool {
        switch command {
        case .press(let id): terminals.found[id] != nil
        case .click(let target, _): place(target).map { !($0.view is WKWebView) } ?? false
        default: false
        }
    }

    /// Whether it may answer an agent's prompt in the terminal it acts in.
    func mayAnswer(_ command: VoiceCommand) -> Bool {
        switch command {
        case .press(let id): terminals.found[id] != nil && terminals.mayAnswer(id)
        case .click(let target, _): place(target).map { !($0.view is WKWebView) && terminals.mayAnswer($0.id) } ?? false
        default: false
        }
    }

    static func windows() -> [NSWindow] {
        let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Cascade"
        return NSApp.windows.filter { $0.isVisible && !$0.isMiniaturized && $0.styleMask.contains(.titled) }
            .sorted { lhs, rhs in lhs.title == appName && rhs.title != appName }
    }

    private func lookNative(limit: Int) -> [UIElement] {
        Self.prepare()
        found = [:]
        var elements: [UIElement] = []
        let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Cascade"
        // Titled windows only (the menu bar's status items are windows too).
        for window in Self.windows() {
            let name = window.title == appName ? nil : (window.title.isEmpty ? "Window" : window.title)
            walk(window, window: name, frame: window.frame, depth: 0, into: &elements, limit: limit)
            if elements.count >= limit { break }
        }
        return elements
    }

    enum Failure: LocalizedError {
        case unknown(String), notTypable(String), nothingFocused, noMenu(String), noMenuItem(String, [String]), menuClosed(String)
        var errorDescription: String? {
            switch self {
            case .unknown(let id): String(localized: "No element \(id) on screen; look again.")
            case .notTypable(let id): String(localized: "Element \(id) does not take text.")
            case .nothingFocused: String(localized: "Nothing that takes text has the focus.")
            case .noMenu(let id): String(localized: "Element \(id) has no right-click menu.")
            case .menuClosed(let item): String(localized: "The menu closed before “\(item)” was chosen.")
            case .noMenuItem(let item, let items):
                String(localized: "Its menu has no “\(item)” now: \(items.isEmpty ? String(localized: "nothing can be chosen") : items.joined(separator: ", ")).")
            }
        }
    }

    /// Right-clicks it, anything on screen: its menu opens where it is, as a right click there opens
    /// it, and the pointer glides onto `item` and picks it (`VoiceMenuPick`). With no item the menu is
    /// left open for the person, until they choose, close it or speak. Only an item the menu offers now,
    /// enabled; a name is matched without its "…", whole first, then by its start. A submenu's item is
    /// chosen without opening the menu.
    func choose(_ item: String, inMenuOf id: String, pointer: FakeCursor? = nil) async throws {
        guard let element = found[id] else { throw web.found[id] != nil ? Failure.noMenu(id) : Failure.unknown(id) }
        guard let (menu, view, event) = Self.rightClick(on: element) else { throw Failure.noMenu(id) }
        if item.trimmingCharacters(in: .whitespaces).isEmpty {
            return VoiceMenuPick(menu: menu, item: nil, cursor: pointer).run(event, on: view)
        }
        let entries = Self.entries(of: menu)
        let wanted = Self.plain(item)
        // A submenu's item by its whole path or by its own name.
        func names(_ entry: (title: String, item: NSMenuItem), exactly: Bool) -> Bool {
            [entry.title, entry.item.title].map(Self.plain).contains { exactly ? $0 == wanted : $0.hasPrefix(wanted) }
        }
        guard !wanted.isEmpty,
              let chosen = entries.first(where: { names($0, exactly: true) }) ?? entries.first(where: { names($0, exactly: false) }),
              let owner = chosen.item.menu else {
            throw Failure.noMenuItem(item, entries.map(\.title))
        }
        guard owner === menu else { return owner.performActionForItem(at: owner.index(of: chosen.item)) }
        let pick = VoiceMenuPick(menu: menu, item: chosen.item, cursor: pointer)
        pick.run(event, on: view)
        guard pick.picked else { throw Failure.menuClosed(chosen.title) }
    }

    /// What a right click on it opens, made and not shown.
    private static func contextMenu(of element: NSObject) -> NSMenu? { rightClick(on: element)?.menu }

    /// A right click on its middle: the menu the view under it gives for one, or the nearest view
    /// above it that gives one, as AppKit asks them, with that view and the click, to open it there.
    /// The click is an event handed to `menu(for:)` and to the menu, never posted, so nothing takes
    /// it for the person's.
    private static func rightClick(on element: NSObject) -> (menu: NSMenu, view: NSView, event: NSEvent)? {
        guard let frame = frame(element),
              let window = view(of: element)?.window ?? (element.accessibilityAttributeValue(.window) as? NSWindow),
              let content = window.contentView else { return nil }
        let point = window.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY))
        guard let event = NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                             context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return nil }
        var view = content.hitTest(content.superview?.convert(point, from: nil) ?? point)
        while let current = view {
            if let menu = current.menu(for: event) {
                menu.update()
                return entries(of: menu).isEmpty ? nil : (menu, current, event)
            }
            view = current.superview
        }
        return nil
    }

    /// A menu's items that can be chosen now, a submenu's as "Parent › Item".
    private static func entries(of menu: NSMenu, under parent: String? = nil) -> [(title: String, item: NSMenuItem)] {
        menu.update()
        return menu.items.flatMap { item -> [(title: String, item: NSMenuItem)] in
            guard !item.isSeparatorItem, !item.isHidden, item.isEnabled, !item.title.isEmpty else { return [] }
            let title = parent.map { "\($0) › \(item.title)" } ?? item.title
            if let submenu = item.submenu { return entries(of: submenu, under: title) }
            return [(title, item)]
        }
    }

    private static func plain(_ title: String) -> String {
        title.replacingOccurrences(of: "…", with: "").replacingOccurrences(of: "...", with: "")
            .trimmingCharacters(in: .whitespaces).lowercased()
    }

    /// Clicks it: a button, tab, checkbox, link or menu button is pressed; a row is selected as a
    /// click selects it.
    func press(_ id: String) async throws {
        if web.found[id] != nil { return try await web.press(id) }
        if terminals.found[id] != nil { return try await terminals.press(id) }
        guard let element = found[id] else { throw Failure.unknown(id) }
        let role = Self.role(element)
        if role == NSAccessibility.Role.row.rawValue || role == NSAccessibility.Role.cell.rawValue,
           let row = role == NSAccessibility.Role.row.rawValue ? element : Self.parent(element, role: .row),
           let list = Self.parent(row, role: .outline) ?? Self.parent(row, role: .table) {
            list.accessibilitySetValue([row], forAttribute: .selectedRows)
            return
        }
        // SwiftUI's elements press through the protocol's method; AppKit's through either.
        let pressSelector = NSSelectorFromString("accessibilityPerformPress")
        if element.responds(to: pressSelector) {
            _ = element.perform(pressSelector)
        } else if !Self.perform(element, NSAccessibility.Action.press) {
            element.accessibilitySetValue(true, forAttribute: .selected)
        }
    }

    /// Types `text` into it — or, with no id, into whatever has the keyboard focus — as if typed,
    /// replacing what a field held; `submit` then presses Return.
    /// Whether what has the focus is somewhere to type: a field's editor or a text view.
    private static func takesText(_ responder: NSResponder?) -> Bool {
        responder is NSTextView || responder is NSTextField
    }

    func type(_ text: String, into id: String?, submit: Bool) async throws {
        if let id, web.found[id] != nil { return try await web.type(text, into: id, submit: submit) }
        let responder: NSResponder
        if let id {
            guard let element = found[id] else { throw Failure.unknown(id) }
            // Only somewhere that takes text: a field, a text view or a terminal. Anything else
            // that takes the focus would take the text to nowhere and report it typed.
            if let view = Self.view(of: element), view is NSTextField || view is NSTextView || Self.isTerminal(view),
               let window = view.window, window.makeFirstResponder(view) {
                window.makeKeyAndOrderFront(nil)
                responder = (view as? NSTextField)?.currentEditor() ?? view
            } else {
                // A SwiftUI field has no view of its own to hand: it is focused as a click would
                // focus it, and what then has the focus takes the text.
                (element as? NSAccessibilityProtocol)?.setAccessibilityFocused(true)
                element.accessibilitySetValue(true, forAttribute: .focused)
                if !Self.takesText(NSApp.keyWindow?.firstResponder) { _ = element.accessibilityPerformAction(.press) }
                try await Task.sleep(for: .milliseconds(80))
                guard let focused = NSApp.keyWindow?.firstResponder, Self.takesText(focused) else { throw Failure.notTypable(id) }
                responder = focused
            }
            // No text is Return alone: what the field holds stays.
            if let editor = responder as? NSTextView, !text.isEmpty { editor.selectAll(nil) }
        } else {
            guard let focused = NSApp.keyWindow?.firstResponder, !(focused is NSWindow) else { throw Failure.nothingFocused }
            responder = focused
        }
        // A terminal is written to, as Send writes to it: it takes no text from outside a key press.
        if Self.isTerminal(responder) {
            guard let writer = VoiceTerminals.writer(for: responder) else { throw Failure.notTypable(id ?? "the terminal") }
            return try await VoiceTerminals.type(text, submit: submit, with: writer)
        }
        if text.isEmpty {
            // Return alone: a prompt's highlighted choice, a field sent as it is.
        } else if let editor = responder as? NSTextView {
            editor.insertText(text, replacementRange: editor.selectedRange())
        } else {
            responder.insertText(text)
        }
        // Through the composer's own Return, which sends; `insertNewline` alone writes a line break.
        if submit, let composer = responder as? ComposerTextView { composer.doCommand(by: #selector(NSResponder.insertNewline(_:))) } else if submit { responder.insertNewline(nil) }
    }

    /// Every node of the visible windows' trees, indented, with role, label and why a node was
    /// left out of a look: for working out what an element is called, or why it is missing.
    func dump(limit: Int = 1500) -> String {
        _ = lookNative(limit: 0)
        var lines: [String] = []
        func visit(_ node: Any, depth: Int) {
            guard lines.count < limit, depth < 80, let element = node as? NSObject else { return }
            let role = Self.role(element)
            var notes: [String] = []
            if element.accessibilityAttributeValue(.hidden) as? Bool == true { notes.append("hidden") }
            if !Self.enabled(element) { notes.append("disabled") }
            if !Self.onScreen(element) { notes.append("no size") }
            let label = Self.label(of: element, role: role)
            lines.append(String(repeating: "  ", count: depth) + "\(role.isEmpty ? "?" : role) \(label) (\(Swift.type(of: element)))"
                         + (notes.isEmpty ? "" : " {\(notes.joined(separator: ", "))}") + Self.frames(element))
            for child in Self.children(element) { visit(child, depth: depth + 1) }
        }
        for window in NSApp.windows where window.isVisible { visit(window, depth: 0) }
        return lines.joined(separator: "\n")
    }

    /// Each way an element tells where it is, as it tells it, and the one taken: for the tree dump.
    private static func frames(_ element: NSObject) -> String {
        func text(_ rect: NSRect) -> String { "\(Int(rect.minX)),\(Int(rect.minY)) \(Int(rect.width))x\(Int(rect.height))" }
        var parts: [String] = []
        if let view = element as? NSView, let window = view.window {
            parts.append("view " + text(window.convertToScreen(view.convert(view.bounds, to: nil))))
        }
        if let frame = accessibilityFrame(element) { parts.append("frame " + text(frame)) }
        if let position = (element.accessibilityAttributeValue(.position) as? NSValue)?.pointValue,
           let size = (element.accessibilityAttributeValue(.size) as? NSValue)?.sizeValue {
            parts.append("position " + text(NSRect(origin: position, size: size)))
        }
        if let taken = frame(element) { parts.append("taken " + text(taken)) }
        return parts.isEmpty ? "" : " <" + parts.joined(separator: "; ") + ">"
    }

    /// Where it is on screen, in AppKit's screen coordinates, for the AI's pointer to go to.
    func frame(of id: String) async -> NSRect? {
        if web.found[id] != nil { return await web.frame(of: id) }
        if terminals.found[id] != nil { return await terminals.frame(of: id) }
        return found[id].flatMap(Self.frame)
    }

    /// Where the element last looked at whose label begins with `name` is: a session's sidebar row,
    /// a tab, for actions that name those rather than an element.
    func frame(labelled name: String) -> NSRect? {
        let wanted = name.lowercased()
        let match = found.values.first { (Self.label(of: $0, role: Self.role($0))).lowercased().hasPrefix(wanted) }
        return match.flatMap(Self.frame)
    }

    /// Where it is, in AppKit's screen coordinates (from the bottom of the main screen up). Asked
    /// in the app's own process, every source answers in those: the view's frame, the protocol's
    /// `accessibilityFrame` and the older position attribute alike (measured: a sidebar list's
    /// three agree). Only another process, through the AX API, is told them from the top down;
    /// turning them over here put a sidebar row's pointer on its mirror image.
    private static func frame(_ element: NSObject) -> NSRect? {
        if let view = element as? NSView, let window = view.window, !view.bounds.isEmpty {
            return window.convertToScreen(view.convert(view.bounds, to: nil))
        }
        if let frame = accessibilityFrame(element), frame.width > 0, frame.height > 0 { return frame }
        guard let position = (element.accessibilityAttributeValue(.position) as? NSValue)?.pointValue,
              let size = (element.accessibilityAttributeValue(.size) as? NSValue)?.sizeValue,
              size.width > 0, size.height > 0 else { return nil }
        return NSRect(origin: position, size: size)
    }

    /// The protocol's `accessibilityFrame`, called as a method: SwiftUI's elements implement it
    /// without saying they conform, so a cast to the protocol misses them.
    private static func accessibilityFrame(_ element: NSObject) -> NSRect? {
        let selector = NSSelectorFromString("accessibilityFrame")
        guard element.responds(to: selector) else { return nil }
        typealias Frame = @convention(c) (NSObject, Selector) -> NSRect
        return unsafeBitCast(element.method(for: selector), to: Frame.self)(element, selector)
    }

    // MARK: Reading the tree

    private func walk(_ node: Any, window: String?, frame: NSRect, depth: Int, into elements: inout [UIElement], limit: Int) {
        guard depth < 80, elements.count < limit, let element = node as? NSObject else { return }
        let role = Self.role(element)
        // A web page's own contents and a terminal's text are not the app's interface.
        if role == "AXWebArea" || role == NSAccessibility.Role.textArea.rawValue && Self.view(of: element) == nil { return }
        if element.accessibilityAttributeValue(.hidden) as? Bool == true { return }
        // Only a person can start a microphone or opt into controls.
        let identifier = Self.string(element, .identifier)
        if identifier == VoiceCard.identifier || identifier == VoiceMacControl.identifier || identifier?.hasPrefix("voice-privacy-") == true ||
            identifier?.hasPrefix("voice-call-") == true ||
            identifier?.hasPrefix(DictationButton.identifier) == true || identifier == VoiceControl.footerIdentifier || identifier == VoiceControl.settingsIdentifier { return }
        // The window's own close, zoom and minimise buttons are not the app's.
        if let subrole = element.accessibilityAttributeValue(.subrole) as? String, Self.windowButtons.contains(subrole) { return }
        if let kind = Self.kinds[role], Self.enabled(element), Self.onScreen(element) {
            let label = Self.label(of: element, role: role)
            let value = Self.value(of: element, role: role)
            // A row with no words of its own and a button with no name cannot be asked for.
            if !label.isEmpty || Self.typable.contains(role) {
                let id = "e\(elements.count + 1)"
                found[id] = element
                let at = Self.frame(element).flatMap { UIElement.place(of: $0, in: frame) }
                // A row's right-click menu, so "rename this session" is one step: made, never shown.
                let menu = role == NSAccessibility.Role.row.rawValue ? Self.contextMenu(of: element).map { Self.entries(of: $0).map(\.title) } : nil
                elements.append(UIElement(id: id, kind: kind, label: label, value: value, window: window, at: at, menu: menu))
            }
            // A row's cells say no more than the row; a button holds nothing to press.
            if role != NSAccessibility.Role.group.rawValue, role != NSAccessibility.Role.row.rawValue { return }
        }
        for child in Self.children(element) {
            walk(child, window: window, frame: frame, depth: depth + 1, into: &elements, limit: limit)
        }
    }

    private static let windowButtons: Set<String> = ["AXCloseButton", "AXZoomButton", "AXMinimizeButton", "AXFullScreenButton"]
    private static let typable: Set<String> = [NSAccessibility.Role.textField.rawValue, NSAccessibility.Role.textArea.rawValue,
                                               NSAccessibility.Role.comboBox.rawValue]
    private static let kinds: [String: String] = [
        NSAccessibility.Role.button.rawValue: "button",
        NSAccessibility.Role.row.rawValue: "row",
        NSAccessibility.Role.textField.rawValue: "text field",
        NSAccessibility.Role.textArea.rawValue: "text area",
        NSAccessibility.Role.checkBox.rawValue: "checkbox",
        NSAccessibility.Role.radioButton.rawValue: "tab or option",
        NSAccessibility.Role.popUpButton.rawValue: "pop-up menu",
        NSAccessibility.Role.menuButton.rawValue: "menu button",
        NSAccessibility.Role.comboBox.rawValue: "combo box",
        NSAccessibility.Role.disclosureTriangle.rawValue: "disclosure",
        NSAccessibility.Role.link.rawValue: "link",
        NSAccessibility.Role.incrementor.rawValue: "stepper",
        "AXTab": "tab",
    ]

    /// The protocol methods that answer an object, by the attribute they stand for.
    private static let methods: [NSAccessibility.Attribute: String] = [
        .role: "accessibilityRole", .title: "accessibilityTitle", .description: "accessibilityLabel",
        .help: "accessibilityHelp", .value: "accessibilityValue", .children: "accessibilityChildren",
        .parent: "accessibilityParent", .identifier: "accessibilityIdentifier",
    ]
    private static func get(_ element: NSObject, _ attribute: NSAccessibility.Attribute) -> Any? {
        if let name = methods[attribute] {
            let selector = NSSelectorFromString(name)
            if element.responds(to: selector), let answer = element.perform(selector)?.takeUnretainedValue() {
                if let list = answer as? [Any] { if !list.isEmpty { return list } } else { return answer }
            }
        }
        return element.accessibilityAttributeValue(attribute)
    }
    static func children(_ element: NSObject) -> [Any] { (get(element, .children) as? [Any]) ?? [] }
    private static func role(_ element: NSObject) -> String {
        (get(element, .role) as? String) ?? ""
    }
    private static func string(_ element: NSObject, _ attribute: NSAccessibility.Attribute) -> String? {
        guard let text = get(element, attribute) as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : String(trimmed.prefix(80))
    }
    private static func label(of element: NSObject, role: String) -> String {
        var parts = [string(element, .title), string(element, .description), string(element, .help)].compactMap { $0 }
        // A field is named by what it asks for when nothing else names it.
        if parts.isEmpty, typable.contains(role) {
            parts += [string(element, .placeholderValue), placeholder(of: element)].compactMap { $0 }
        }
        // A row or a cell is named by the text it shows.
        if parts.isEmpty || role == NSAccessibility.Role.row.rawValue {
            parts += texts(in: element, depth: 0).prefix(3)
        }
        var seen: Set<String> = []
        return parts.filter { seen.insert($0).inserted }.joined(separator: " — ")
    }
    private static func texts(in element: NSObject, depth: Int) -> [String] {
        guard depth < 6 else { return [] }
        var found: [String] = []
        if depth > 0, role(element) == NSAccessibility.Role.staticText.rawValue, let text = string(element, .value) { found.append(text) }
        for case let child as NSObject in children(element) {
            found += texts(in: child, depth: depth + 1)
            if found.count >= 3 { break }
        }
        return found
    }
    private static func placeholder(of element: NSObject) -> String? {
        if let field = view(of: element) as? NSTextField, let text = field.placeholderString, !text.isEmpty { return text }
        return nil
    }
    private static func value(of element: NSObject, role: String) -> String? {
        switch role {
        case NSAccessibility.Role.checkBox.rawValue, NSAccessibility.Role.radioButton.rawValue:
            (get(element, .value) as? NSNumber).map { $0.boolValue ? "on" : "off" }
        case NSAccessibility.Role.textField.rawValue where isSecure(element):
            // A password is never read out: only whether it holds one.
            string(element, .value) == nil ? nil : "(hidden)"
        case NSAccessibility.Role.textField.rawValue, NSAccessibility.Role.popUpButton.rawValue,
             NSAccessibility.Role.comboBox.rawValue, NSAccessibility.Role.textArea.rawValue:
            string(element, .value)
        case NSAccessibility.Role.row.rawValue:
            (element.accessibilityAttributeValue(.selected) as? Bool) == true ? "selected" : nil
        default: nil
        }
    }
    private static func isSecure(_ element: NSObject) -> Bool {
        view(of: element) is NSSecureTextField
            || (element.accessibilityAttributeValue(.subrole) as? String) == NSAccessibility.Subrole.secureTextField.rawValue
    }
    private static func enabled(_ element: NSObject) -> Bool {
        (element.accessibilityAttributeValue(.enabled) as? Bool) ?? true
    }
    private static func onScreen(_ element: NSObject) -> Bool {
        guard let size = (element.accessibilityAttributeValue(.size) as? NSValue)?.sizeValue else { return true }
        return size.width > 1 && size.height > 1
    }
    private static func parent(_ element: NSObject, role wanted: NSAccessibility.Role) -> NSObject? {
        var node = get(element, .parent) as? NSObject
        for _ in 0..<8 {
            guard let current = node else { return nil }
            if role(current) == wanted.rawValue { return current }
            node = get(current, .parent) as? NSObject
        }
        return nil
    }
    /// The view that draws it: itself, a cell's control, or the nearest view above it.
    private static func view(of element: NSObject) -> NSView? {
        if let view = element as? NSView { return view }
        if let cell = element as? NSCell { return cell.controlView }
        return nil
    }
    private static func perform(_ element: NSObject, _ action: NSAccessibility.Action) -> Bool {
        guard element.accessibilityActionNames().contains(action) else { return false }
        element.accessibilityPerformAction(action)
        return true
    }
}
