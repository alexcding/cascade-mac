import AppKit

/// A file being edited, drawn by the shared view (`crates/cascade-chat-view/src/editor.rs`). `RuneEditorSurface` has it.
/// Places in the text are counted as AppKit counts them, in UTF-16 units.
@MainActor final class EditorPage: SharedView {
    /// What Rust is told of the theme and the font; its `Look`.
    private struct Look: Encodable {
        let dark: Bool, family: String, size: Float
        let background, text, selection, keyword, string, comment, number, function, type: UInt32
        /// The gutter's marks of lines added, changed and taken out: the theme's success, accent and danger.
        let added, changed, removed: UInt32
    }
    private struct Replacement: Encodable { let at: Int, length: Int, text: String }

    /// The text may have changed.
    var changed: () -> Void = {}
    /// Esc, with nothing of the editor's own to leave.
    var cancelled: () -> Void = {}
    var font = CodeFont(size: 12) { didSet { if font != oldValue { paint() } } }
    var style = EditorStyle() { didSet { if style != oldValue { paint() } } }
    private var canvas: EditorCanvas? { view as? EditorCanvas }

    init(text: String, path: String, readOnly: Bool) {
        var text = text, path = path
        super.init(canvas: EditorCanvas.self) { library, _, _ in
            text.withUTF8 { text in path.withUTF8 { path in library.editorOpen(text.baseAddress, text.count, path.baseAddress, path.count, readOnly, nil, 0) } }
        }
    }
    override func opened() {
        canvas?.page = self
        shown()
    }
    override func paint() {
        guard view != nil else { return }
        let theme = style.theme(dark: dark)
        let look = Look(dark: dark, family: font.family, size: Float(font.size), background: theme.background ?? Self.paper(dark: dark), text: theme.text,
                        selection: theme.selection, keyword: theme.keyword, string: theme.string, comment: theme.comment, number: theme.number,
                        function: theme.function, type: theme.type,
                        added: Self.rgb(Theme.palette.success, dark: dark), changed: Self.rgb(Theme.palette.accent, dark: dark),
                        removed: Self.rgb(Theme.palette.danger, dark: dark))
        guard let json = try? JSONEncoder().encode(look) else { return }
        send(json) { library?.editorLook(id, $0, $1) }
    }
    private func send(_ data: Data, _ call: (ChatViewLibrary.Bytes?, Int) -> Void) {
        data.withUnsafeBytes { call($0.baseAddress?.assumingMemoryBound(to: UInt8.self), $0.count) }
    }
    private static func rgb(_ color: ThemeColor, dark: Bool) -> UInt32 { dark ? color.dark : color.light }
    /// The system's own paper, for a theme that brings none.
    private static func paper(dark: Bool) -> UInt32 {
        var value: UInt32 = dark ? 0x1E1E1E : 0xFFFFFF
        NSAppearance(named: dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
            guard let color = NSColor.textBackgroundColor.usingColorSpace(.sRGB) else { return }
            value = [color.redComponent, color.greenComponent, color.blueComponent].reduce(0) { $0 << 8 | UInt32(($1 * 255).rounded()) }
        }
        return value
    }
    override func told(_ what: UInt8, _ said: String) {
        if what == 11 { changed() }
        guard what == 12, let data = said.data(using: .utf8) else { return }
        if let count = try? JSONDecoder().decode(EditorChangeCount.self, from: data), count.type == "count" { counted(count.count) }
        else if let change = try? JSONDecoder().decode(EditorChange.self, from: data) { asked(change) }
    }
    private struct EditorChangeCount: Decodable { let type: String, count: Int }

    // Where it differs from the file as committed, marked in its gutter
    /// How many changes it marks, told as the number changes.
    var counted: (Int) -> Void = { _ in }
    /// A change's mark was clicked.
    var asked: (EditorChange) -> Void = { _ in }
    func compare(patch: String, untracked: Bool) {
        guard view != nil else { return }
        var patch = patch
        patch.withUTF8 { library?.editorCompare(id, $0.baseAddress, $0.count, untracked) }
        canvas?.refresh()
    }
    /// The caret to the next change, or the one before.
    func step(forward: Bool) { if view != nil { library?.editorStep(id, forward); canvas?.refresh() } }
    /// Puts back what the change took away, while it is where it was told.
    @discardableResult func revert(_ change: EditorChange) -> Bool {
        guard view != nil, library?.editorRevert(id, UInt32(change.index), UInt32(change.start)) == true else { return false }
        textMoved()
        canvas?.refresh()
        return true
    }

    // The text
    var version: Int { view == nil ? 0 : Int(library?.editorVersion(id) ?? 0) }
    var dirty: Bool { view != nil && library?.editorDirty(id) == true }
    var writable: Bool { view != nil && library?.editorWritable(id) == true }
    private var kept: (version: Int, text: String)?
    /// As it is edited, its lines ending in LF.
    var text: String {
        let version = version
        if let kept, kept.version == version { return kept.text }
        let text = read(submit: false)
        kept = (version, text)
        return text
    }
    /// As the file is to have it. `saved` says when it does.
    func submit() -> String { read(submit: true) }
    func saved(version: Int) -> Bool { view != nil && library?.editorSaved(id, UInt64(version)) == true }
    func freeze(_ on: Bool) { if view != nil { library?.editorFreeze(id, on) } }
    private func read(submit: Bool) -> String {
        guard view != nil, let library else { return "" }
        var text = ""
        withUnsafeMutablePointer(to: &text) { to in
            library.editorText(id, submit, to) { to, bytes, count in
                to?.assumingMemoryBound(to: String.self).pointee = String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
            }
        }
        return text
    }

    // Where the caret is
    func go(line: Int, column: Int) { if view != nil { library?.editorGo(id, UInt32(clamping: line), UInt32(clamping: column)) } }
    var selection: NSRange {
        get {
            var range = [0, 0]
            if view != nil { library?.editorSelection(id, &range) }
            return NSRange(location: range[0], length: range[1])
        }
        set { if view != nil, newValue.location != NSNotFound { library?.editorSelect(id, newValue.location, newValue.length) } }
    }
    func reveal(_ range: NSRange) { if view != nil { library?.editorReveal(id, range.location, range.length) } }
    /// In the view, from its top.
    func place(of range: NSRange) -> NSRect? {
        var place = [Float](repeating: 0, count: 4)
        guard view != nil, range.location != NSNotFound, library?.editorPlace(id, range.location, range.length, &place) == true else { return nil }
        return NSRect(x: CGFloat(place[0]), y: CGFloat(place[1]), width: CGFloat(place[2]), height: CGFloat(place[3]))
    }
    func mark(_ ranges: [NSRange]) {
        guard view != nil else { return }
        let numbers = ranges.flatMap { [$0.location, $0.length] }
        library?.editorMark(id, numbers, ranges.count)
    }

    // What is done to it
    func key(_ key: String) {
        guard view != nil else { return }
        var key = key
        let before = version
        key.withUTF8 { library?.editorKey(id, $0.baseAddress, $0.count) }
        if version != before { textMoved() }
        canvas?.refresh()
    }
    /// All of them are one step to undo. The ranges are in the text's order.
    func replace(_ ranges: [NSRange], with texts: [String]) {
        guard view != nil, let json = try? JSONEncoder().encode(zip(ranges, texts).map { Replacement(at: $0.location, length: $0.length, text: $1) }) else { return }
        send(json) { library?.editorReplace(id, $0, $1) }
        textMoved()
    }
    /// Told in the same turn as the change, before anyone reads the text again.
    var textMoved: () -> Void = {}
    override var isEditable: Bool { true }
    override func edit(_ command: EditCommand) -> Bool {
        switch command {
        case .cut: key("cut")
        case .copy: key("copy")
        case .paste: if let text = Self.pasteboard.string(forType: .string), !text.isEmpty { key("paste:" + text) }
        case .undo, .redo, .selectAll: key(command.key)
        }
        return true
    }
    /// Its caret is there while the keyboard is in it.
    func focus(_ on: Bool) {
        guard let window = view?.window else { return }
        library?.editorFocus(id, on, window.isKeyWindow)
    }
    override func hostChanged() {
        super.hostChanged()
        if let view, let window = view.window { focus(window.firstResponder === view) }
    }
    override func close() {
        super.close()
        (changed, cancelled, textMoved) = ({}, {}, {})
        (counted, asked) = ({ _ in }, { _ in })
    }
}

/// A run of lines that differ from the file as committed, its mark clicked: its place among the file's changes, the lines it
/// covers (none before `start` for lines taken out), what they were, and where its last line ends in the editor's view.
struct EditorChange: Decodable, Equatable {
    let index, of, start, count: Int
    /// `added`, `changed` or `removed`.
    let kind: String
    let old: [String]
    /// The left of the text, the foot of the change and a line's height, from the view's top.
    let place: [Double]?
}

/// The keyboard, the pointer and VoiceOver in a file. Keys come through AppKit's own bindings, a person's included.
final class EditorCanvas: RuneCanvas {
    weak var page: EditorPage?
    private var held = ""

    private static let keys: [Selector: String] = [
        #selector(moveLeft(_:)): "left", #selector(moveBackward(_:)): "left", #selector(moveRight(_:)): "right", #selector(moveForward(_:)): "right",
        #selector(moveUp(_:)): "up", #selector(moveDown(_:)): "down",
        #selector(moveWordLeft(_:)): "alt-left", #selector(moveWordBackward(_:)): "alt-left", #selector(moveWordRight(_:)): "alt-right", #selector(moveWordForward(_:)): "alt-right",
        #selector(moveToBeginningOfLine(_:)): "cmd-left", #selector(moveToLeftEndOfLine(_:)): "cmd-left", #selector(moveToBeginningOfParagraph(_:)): "cmd-left",
        #selector(moveToEndOfLine(_:)): "cmd-right", #selector(moveToRightEndOfLine(_:)): "cmd-right", #selector(moveToEndOfParagraph(_:)): "cmd-right",
        #selector(moveToBeginningOfDocument(_:)): "cmd-up", #selector(moveToEndOfDocument(_:)): "cmd-down",
        #selector(moveLeftAndModifySelection(_:)): "shift-left", #selector(moveBackwardAndModifySelection(_:)): "shift-left",
        #selector(moveRightAndModifySelection(_:)): "shift-right", #selector(moveForwardAndModifySelection(_:)): "shift-right",
        #selector(moveUpAndModifySelection(_:)): "shift-up", #selector(moveDownAndModifySelection(_:)): "shift-down",
        #selector(moveWordLeftAndModifySelection(_:)): "shift-alt-left", #selector(moveWordBackwardAndModifySelection(_:)): "shift-alt-left",
        #selector(moveWordRightAndModifySelection(_:)): "shift-alt-right", #selector(moveWordForwardAndModifySelection(_:)): "shift-alt-right",
        #selector(moveToBeginningOfLineAndModifySelection(_:)): "shift-cmd-left", #selector(moveToLeftEndOfLineAndModifySelection(_:)): "shift-cmd-left",
        #selector(moveToBeginningOfParagraphAndModifySelection(_:)): "shift-cmd-left", #selector(moveParagraphBackwardAndModifySelection(_:)): "shift-cmd-left",
        #selector(moveToEndOfLineAndModifySelection(_:)): "shift-cmd-right", #selector(moveToRightEndOfLineAndModifySelection(_:)): "shift-cmd-right",
        #selector(moveToEndOfParagraphAndModifySelection(_:)): "shift-cmd-right", #selector(moveParagraphForwardAndModifySelection(_:)): "shift-cmd-right",
        #selector(moveToBeginningOfDocumentAndModifySelection(_:)): "shift-cmd-up", #selector(moveToEndOfDocumentAndModifySelection(_:)): "shift-cmd-down",
        // Home and End, and Page Up and Page Down.
        #selector(scrollToBeginningOfDocument(_:)): "cmd-left", #selector(scrollToEndOfDocument(_:)): "cmd-right",
        #selector(scrollPageUp(_:)): "pageup", #selector(pageUp(_:)): "pageup", #selector(scrollPageDown(_:)): "pagedown", #selector(pageDown(_:)): "pagedown",
        #selector(deleteBackward(_:)): "backspace", #selector(deleteBackwardByDecomposingPreviousCharacter(_:)): "backspace", #selector(deleteForward(_:)): "delete",
        #selector(deleteWordBackward(_:)): "alt-backspace", #selector(deleteWordForward(_:)): "alt-delete",
        #selector(deleteToBeginningOfLine(_:)): "cmd-backspace", #selector(deleteToBeginningOfParagraph(_:)): "cmd-backspace",
        #selector(deleteToEndOfLine(_:)): "kill", #selector(deleteToEndOfParagraph(_:)): "kill",
        #selector(insertNewline(_:)): "enter", #selector(insertLineBreak(_:)): "enter", #selector(insertNewlineIgnoringFieldEditor(_:)): "enter",
        #selector(insertTab(_:)): "tab", #selector(insertTabIgnoringFieldEditor(_:)): "tab", #selector(insertBacktab(_:)): "shift-tab",
    ]

    override func becomeFirstResponder() -> Bool { page?.focus(true); return super.becomeFirstResponder() }
    override func resignFirstResponder() -> Bool { page?.focus(false); return super.resignFirstResponder() }

    override func keyDown(with event: NSEvent) {
        NSCursor.setHiddenUntilMouseMoves(true)
        interpretKeyEvents([event])
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // On some keyboards / is on a key with Shift.
        guard window?.firstResponder === self, event.charactersIgnoringModifiers == "/",
              event.modifierFlags.intersection([.command, .option, .control]) == .command else { return super.performKeyEquivalent(with: event) }
        page?.key("comment")
        return true
    }
    override func doCommand(by selector: Selector) {
        if let key = Self.keys[selector] { page?.key(key) }
        else if selector == #selector(cancelOperation(_:)) { page?.cancelled() }
        else { super.doCommand(by: selector) }
    }
    /// Text that comes from outside a key press, as voice control's does.
    override func insertText(_ string: Any) { insertText(string, replacementRange: NSRange(location: NSNotFound, length: 0)) }
    override func insertNewline(_ sender: Any?) { page?.key("enter") }

    // The Edit menu's two that no other page has; the rest are the host's (`ChatSurfaceHost`).
    @objc func delete(_ sender: Any?) { if page?.hasSelection == true { page?.key("backspace") } }
    @objc func pasteAsPlainText(_ sender: Any?) { _ = page?.edit(.paste) }

    // What an input method writes
    override func insertText(_ string: Any, replacementRange: NSRange) {
        let text = plain(string)
        // While something is composed the range is in that, which the text has not, and all of it gives way.
        if marked.isEmpty { page?.selection = replacementRange }
        // One character closes its bracket; more came from elsewhere, and are written as they are.
        page?.key((marked.isEmpty ? text.count == 1 ? "type:" : "paste:" : "commit:") + text)
        marked = ""
    }
    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        if marked.isEmpty { page?.selection = replacementRange }
        marked = plain(string)
        page?.key("marked:" + marked)
    }
    override func unmarkText() {
        if !marked.isEmpty { page?.key("commit:" + marked) }
        marked = ""
    }
    override func markedRange() -> NSRange { marked.isEmpty ? NSRange(location: NSNotFound, length: 0) : NSRange(location: page?.selection.location ?? 0, length: marked.utf16.count) }
    override func selectedRange() -> NSRange {
        guard let range = page?.selection else { return NSRange(location: NSNotFound, length: 0) }
        return marked.isEmpty ? range : NSRange(location: range.location + marked.utf16.count, length: 0)
    }
    override func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard let text = page?.text as NSString?, range.location <= text.length else { return nil }
        let found = NSIntersectionRange(range, NSRange(location: 0, length: text.length))
        actualRange?.pointee = found
        return NSAttributedString(string: text.substring(with: found))
    }
    override func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard marked.isEmpty, let place = page?.place(of: range) else { return super.firstRect(forCharacterRange: range, actualRange: actualRange) }
        return window?.convertToScreen(convert(place, to: nil)) ?? .zero
    }

    // The pointer
    private func hold(_ event: NSEvent?) {
        let flags = event?.modifierFlags ?? []
        let now = (flags.contains(.shift) ? "shift-" : "") + (flags.contains(.option) ? "alt-" : "")
        guard now != held else { return }
        held = now
        page?.key("held:" + now)
    }
    private func shape() { [NSCursor.arrow, .pointingHand, .iBeam][min(2, Int(library.cursor(chat)))].set() }
    override func mouseDown(with event: NSEvent) {
        hold(event)
        super.mouseDown(with: event)
    }
    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        hold(nil)
    }
    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        shape()
    }
    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        NSCursor.arrow.set()
    }
    override func rightMouseDown(with event: NSEvent) {
        // With nothing selected, what is pasted goes where the menu was asked for.
        if page?.selection.length == 0 { mouseDown(with: event); mouseUp(with: event) } else { window?.makeFirstResponder(self) }
        let menu = NSMenu()
        for (title, action) in [(String(localized: "Cut"), #selector(NSText.cut(_:))), (String(localized: "Copy"), #selector(NSText.copy(_:))),
                                (String(localized: "Paste"), #selector(NSText.paste(_:))), (String(localized: "Select All"), #selector(NSText.selectAll(_:)))] {
            if action == #selector(NSText.selectAll(_:)) { menu.addItem(.separator()) }
            menu.addItem(withTitle: title, action: action, keyEquivalent: "")
        }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }
    override func rightMouseUp(with event: NSEvent) {}

    // VoiceOver
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .textArea }
    override func accessibilityIdentifier() -> String { "native-code-editor" }
    override func accessibilityValue() -> Any? { page?.text }
    override func accessibilityNumberOfCharacters() -> Int { page?.text.utf16.count ?? 0 }
    override func accessibilityVisibleCharacterRange() -> NSRange { NSRange(location: 0, length: accessibilityNumberOfCharacters()) }
    override func accessibilitySelectedText() -> String? { attributedSubstring(forProposedRange: accessibilitySelectedTextRange(), actualRange: nil)?.string }
    override func accessibilitySelectedTextRange() -> NSRange { page?.selection ?? NSRange(location: 0, length: 0) }
    override func setAccessibilitySelectedTextRange(_ range: NSRange) { page?.selection = range }
    override func accessibilityString(for range: NSRange) -> String? { attributedSubstring(forProposedRange: range, actualRange: nil)?.string }
    override func accessibilityFrame(for range: NSRange) -> NSRect { firstRect(forCharacterRange: range, actualRange: nil) }
    override func accessibilityInsertionPointLineNumber() -> Int { accessibilityLine(for: accessibilitySelectedTextRange().location) }
    override func accessibilityLine(for index: Int) -> Int {
        (page?.text ?? "").utf16.prefix(index).lazy.filter { $0 == 10 }.count
    }
    override func accessibilityRange(forLine line: Int) -> NSRange {
        let text = (page?.text ?? "") as NSString
        var range = NSRange(location: 0, length: 0), at = 0
        for _ in 0...max(0, line) {
            guard at < text.length || at == 0 else { return NSRange(location: text.length, length: 0) }
            range = text.lineRange(for: NSRange(location: at, length: 0))
            at = NSMaxRange(range)
        }
        return range
    }
}
