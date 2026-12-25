import AppKit
import GhosttyTerminal

/// The terminals on screen, worked as a person would: the links, pictures and choices they show are
/// read from their text (`TerminalText`), and clicked through the terminal's own mouse handling, or
/// picked with the keys a prompt listens to. Only for what the person asks for aloud: a woken task and
/// `cascade-control` are never told of them (`AppControl.look`).
@MainActor final class TerminalControl {
    struct Found {
        weak var view: WorkspaceTerminalView?
        let item: TerminalText.Item
        /// The prompt a choice is of.
        var menu: TerminalText.Menu?
    }
    /// What the last look found, by id ("c1.3").
    private(set) var found: [String: Found] = [:]
    /// The terminals it looked at, by id ("c1").
    private(set) var views: [(id: String, view: WorkspaceTerminalView)] = []

    func look(in windows: [NSWindow]) async -> [UIElement] {
        found = [:]
        views = Self.shown(in: windows).enumerated().map { ("c\($0.offset + 1)", $0.element) }
        var elements: [UIElement] = []
        for (id, view) in views {
            guard let rows = await Self.rows(of: view) else { continue }
            let menu = TerminalText.menu(in: rows)
            for (index, item) in TerminalText.items(in: rows).enumerated() {
                let name = "\(id).\(index + 1)"
                found[name] = Found(view: view, item: item, menu: item.kind == .choice ? menu : nil)
                elements.append(UIElement(id: name, kind: item.kind == .choice ? "choice in the terminal" : "\(item.kind.rawValue) in the terminal",
                                          label: String(item.label.prefix(90)), value: item.marked ? "marked" : nil, window: nil,
                                          at: Self.frame(of: item, in: view, rows: rows.count).flatMap { frame in
                                              view.window.flatMap { UIElement.place(of: frame, in: $0.frame) }
                                          }))
            }
        }
        return elements
    }

    func forget() { found = [:]; views = [] }

    /// Where it is on screen.
    func frame(of id: String) async -> NSRect? {
        guard let found = found[id], let view = found.view, let rows = await Self.rows(of: view) else { return nil }
        return Self.frame(of: found.item, in: view, rows: rows.count)
    }

    func press(_ id: String) async throws {
        guard let found = found[id], let view = found.view else { throw AppControl.Failure.unknown(id) }
        guard let rows = await Self.rows(of: view) else { throw AppControl.Failure.unknown(id) }
        try Task.checkCancellation()
        // A choice only of the prompt that was seen: another may have come since whose first is "Yes" too.
        if let menu = found.menu {
            guard let now = TerminalText.menu(in: rows), now == menu, let choice = now.choices.first(where: { $0.label == found.item.label }) else {
                throw AppControl.Failure.unknown(id)
            }
            if Self.captured(view) { return try Self.click(choice, in: view, rows: rows.count, flags: []) }
            return try await pick(choice.label, of: now, in: view)
        }
        // The terminal may have written more since the look: it is found again where it is now.
        guard let now = TerminalText.items(in: rows).filter({ $0.kind == found.item.kind && $0.label == found.item.label })
            .min(by: { abs($0.row - found.item.row) < abs($1.row - found.item.row) }) else { throw AppControl.Failure.unknown(id) }
        try open(now, in: view, rows: rows.count)
    }

    /// Clicks `words` in the terminal where they are nearest to a place, `x` and `y` from 0 to 1 from
    /// its left and top. Never the place alone: what was there when the picture was taken may be gone.
    func click(_ id: String, x: Double, y: Double, words: String) async throws {
        guard let view = views.first(where: { $0.id == id })?.view, let rows = await Self.rows(of: view), !rows.isEmpty else {
            throw AppControl.Failure.unknown(id)
        }
        try Task.checkCancellation()
        let cell = Self.cell(of: view, rows: rows.count)
        let row = min(rows.count - 1, max(0, Int(y * view.bounds.height / cell.height)))
        guard let place = TerminalText.find(words, in: rows, near: row, column: max(0, Int(x * view.bounds.width / cell.width))) else {
            throw AppControl.Failure.unknown(words.isEmpty ? id : words)
        }
        // A prompt's choice is picked as when named, if it was there at the look.
        if let choice = TerminalText.menu(in: rows)?.choices.first(where: { $0.row == place.row }) {
            guard let listed = found.first(where: { $0.value.view === view && $0.value.menu != nil && $0.value.item.label == choice.label }) else {
                throw AppControl.Failure.unknown(choice.label)
            }
            return try await press(listed.key)
        }
        try open(place, in: view, rows: rows.count)
    }

    /// Opens what is there as ⌘-click does, ⇧ too where the program takes the mouse for itself; with
    /// nothing to open, such a program is clicked. No other is sent anything: an arrow key at a shell's
    /// prompt brings back an old command.
    private func open(_ item: TerminalText.Item, in view: WorkspaceTerminalView, rows: Int) throws {
        let captured = Self.captured(view), open = view.openLink
        var opened = false
        view.openLink = { opened = true; open($0, $1, $2) }
        defer { view.openLink = open }
        // Ghostty looks for a link only when the pointer comes to another cell, so it leaves first.
        (view.delegate as? TerminalViewState)?.surface?.sendMousePos(x: -1, y: -1, modifiers: captured ? [.super_, .shift] : .super_)
        try Self.click(item, in: view, rows: rows, flags: captured ? [.command, .shift] : .command)
        if opened { return }
        guard captured else { throw Failure.nothingThere }
        try Self.click(item, in: view, rows: rows, flags: [])
    }

    private static func captured(_ view: WorkspaceTerminalView) -> Bool {
        (view.delegate as? TerminalViewState)?.isMouseCaptured ?? false
    }

    /// Whether it may answer a prompt of an agent that is, or may be, asking there: anything done in
    /// that terminal but opening a link or a picture it listed.
    func mayAnswer(_ id: String) -> Bool {
        let view = found[id]?.view ?? views.first { $0.id == id }?.view
        guard let view, found[id]?.item.kind ?? .choice == .choice || Self.captured(view) else { return false }
        return VoiceTerminals.writer(for: view)?.asking() ?? false
    }

    enum Failure: LocalizedError {
        case nothingThere
        var errorDescription: String? { String(localized: "Nothing opens there in the terminal.") }
    }

    /// Moves a prompt's marker to the choice, an arrow at a time and looking after each, and presses
    /// Return only once it has been seen to come there: already on it, it goes to the next one and back.
    /// A numbered list the person is writing looks the same but has no marker that moves, and Return
    /// there would send it.
    private func pick(_ choice: String, of menu: TerminalText.Menu, in view: WorkspaceTerminalView) async throws {
        let labels = menu.choices.map(\.label)
        guard let writer = VoiceTerminals.writer(for: view), var at = menu.marked, let to = labels.firstIndex(of: choice) else { throw Failure.nothingThere }
        let beside = to + 1 < labels.count ? to + 1 : to - 1
        let way = at == to ? [beside, to] : Array(stride(from: at, to: to, by: to > at ? 1 : -1).dropFirst()) + [to]
        for next in way {
            try Task.checkCancellation()
            try await writer.write(next > at ? "\u{1b}[B" : "\u{1b}[A")
            guard await Self.comes(to: next, of: menu, in: view) else { throw Failure.nothingThere }
            at = next
        }
        try Task.checkCancellation()
        try await writer.write("\r")
    }

    /// Whether the marker comes to a choice of that same prompt, within half a second.
    private static func comes(to choice: Int, of menu: TerminalText.Menu, in view: WorkspaceTerminalView) async -> Bool {
        for _ in 0..<25 {
            do { try await Task.sleep(for: .milliseconds(20)) } catch { return false }
            if let now = await rows(of: view).flatMap(TerminalText.menu(in:)), now == menu, now.marked == choice { return true }
        }
        return false
    }

    /// Handed to the view itself, never posted, so nothing takes it for the person's.
    private static func click(_ item: TerminalText.Item, in view: WorkspaceTerminalView, rows: Int, flags: NSEvent.ModifierFlags) throws {
        guard let frame = frame(of: item, in: view, rows: rows), let window = view.window else { throw AppControl.Failure.unknown(item.label) }
        let point = window.convertPoint(fromScreen: NSPoint(x: frame.minX + min(frame.width / 2, frame.height), y: frame.midY))
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                                 pressure: type == .leftMouseDown ? 1 : 0) else { return }
            if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
        }
    }

    // MARK: The terminals

    /// Terminals showing now: in view, and not under the session's chat.
    private static func shown(in windows: [NSWindow]) -> [WorkspaceTerminalView] {
        var views: [WorkspaceTerminalView] = []
        func visit(_ view: NSView) {
            if view.isHidden { return }
            if let terminal = view as? WorkspaceTerminalView {
                if !terminal.visibleRect.isEmpty, !terminal.refusesFocus() { views.append(terminal) }
                return
            }
            view.subviews.forEach(visit)
        }
        windows.compactMap(\.contentView).forEach(visit)
        return views
    }

    private static func rows(of view: WorkspaceTerminalView) async -> [String]? {
        await VoiceTerminals.writer(for: view)?.text()?.components(separatedBy: "\n")
    }

    /// A cell's size in points, as the terminal says it; its padding, two points, is less than a cell.
    private static func cell(of view: WorkspaceTerminalView, rows: Int) -> NSSize {
        let scale = view.window?.backingScaleFactor ?? 2
        if let grid = (view.delegate as? TerminalViewState)?.surfaceSize, grid.cellWidthPixels > 0, grid.cellHeightPixels > 0 {
            return NSSize(width: CGFloat(grid.cellWidthPixels) / scale, height: CGFloat(grid.cellHeightPixels) / scale)
        }
        let height = view.bounds.height / CGFloat(max(1, rows))
        return NSSize(width: height / 2, height: height)
    }

    private static func frame(of item: TerminalText.Item, in view: WorkspaceTerminalView, rows: Int) -> NSRect? {
        guard let window = view.window else { return nil }
        let cell = cell(of: view, rows: rows)
        let top = CGFloat(item.row) * cell.height
        let rect = NSRect(x: CGFloat(item.column) * cell.width, y: view.isFlipped ? top : view.bounds.height - top - cell.height,
                          width: CGFloat(item.width) * cell.width, height: cell.height)
        return window.convertToScreen(view.convert(rect, to: nil))
    }
}
