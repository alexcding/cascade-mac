import AppKit
import Testing

@MainActor @Test func openCodeEncodesUserInputAndDiscardsDeviceReplies() async throws {
    _ = NSApplication.shared
    let state = TerminalViewState()
    let view = WorkspaceTerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
    let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.contentView = nil; window.close() }
    var input = Data()
    view.send = { input.append($0) }
    state.mount(view)
    window.contentView = view
    let worker = try #require(view.stream)
    worker.feed(Data("日本語\u{1b}[?2004h\u{1b}[6n".utf8))
    try #require(worker.drain())
    #expect(view.text()?.contains("日本語") == true)
    view.insertText("a", replacementRange: NSRange(location: NSNotFound, length: 0))
    view.paste(text: "hello")
    for _ in 0..<100 where input.count < 18 { try await Task.sleep(for: .milliseconds(10)) }
    #expect(String(decoding: input, as: UTF8.self) == "a\u{1b}[200~hello\u{1b}[201~")
}

@MainActor @Test func aTerminalUnderTheChatNeverTakesTheKeyboard() {
    _ = NSApplication.shared
    let view = WorkspaceTerminalView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
    let container = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
    container.addSubview(view)
    let window = NSWindow(contentRect: container.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.contentView = container
    var covered = true
    view.refusesFocus = { covered }
    _ = window.makeFirstResponder(view)
    #expect(window.firstResponder !== view, "Keys typed in the chat must not reach the terminal it covers")
    covered = false
    _ = window.makeFirstResponder(view)
    #expect(window.firstResponder === view)
    window.contentView = nil; window.close()
}

@MainActor @Test func workspaceTerminalViewReportsVisibilityChangesFromAHiddenAncestor() {
    _ = NSApplication.shared
    let view = WorkspaceTerminalView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
    let container = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
    container.addSubview(view)
    let window = NSWindow(contentRect: container.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.contentView = container
    var calls = 0
    view.visibilityChanged = { calls += 1 }
    #expect(!view.isHiddenOrHasHiddenAncestor)
    container.isHidden = true
    #expect(calls == 1 && view.isHiddenOrHasHiddenAncestor)
    container.isHidden = false
    #expect(calls == 2 && !view.isHiddenOrHasHiddenAncestor)
    window.contentView = nil; window.close()
}

@MainActor @Test func hiddenOpenCodeTabsGiveUpTheirLayerAndKeepTheirOwnOutput() async throws {
    _ = NSApplication.shared
    let frame = NSRect(x: 0, y: 0, width: 450, height: 220)
    let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.contentView = nil; window.close() }
    // Mirror the invisible, ordered-in window used for remote terminal captures.
    window.alphaValue = 0
    window.ignoresMouseEvents = true
    window.orderFront(nil)
    let first = WorkspaceTerminalView(frame: frame), second = WorkspaceTerminalView(frame: frame)
    let a = TerminalViewState(), b = TerminalViewState()
    a.mount(first)
    b.mount(second)
    window.contentView = first
    let worker = try #require(first.stream)
    worker.feed(Data("FIRST".utf8))
    try #require(worker.drain())
    weak let layer = first.metal
    #expect(layer != nil && first.layer !== first.metal)
    let before = try #require(await first.capture())
    a.isSurfaceVisible = false
    let count = first.submittedFrameCount
    window.contentView = second
    #expect(first.metal == nil && second.metal != nil && second.layer !== second.metal)
    second.stream?.feed(Data("SECOND".utf8))
    try #require(second.stream?.drain() == true)
    let other = try #require(await second.capture())
    // Never handed on, as it would show the first's picture in the second, nor kept: it holds a window's worth of pixels.
    for _ in 0..<100 where layer != nil { try await Task.sleep(for: .milliseconds(10)) }
    #expect(layer == nil)
    #expect(!CFEqual(before.dataProvider?.data, other.dataProvider?.data))
    worker.feed(Data(" HIDDEN".utf8))
    try #require(worker.waitForStream())
    #expect(first.submittedFrameCount == count)
    b.isSurfaceVisible = false
    window.contentView = first
    a.isSurfaceVisible = true
    try #require(worker.drain())
    let after = try #require(await first.capture())
    #expect(!CFEqual(before.dataProvider?.data, after.dataProvider?.data))
    #expect(first.text()?.contains("FIRST HIDDEN") == true)
    #expect(second.text()?.contains("SECOND") == true)
}

@MainActor @Test func openCodeCommitsMarkedTextOnceBeforeCustomBindings() async throws {
    _ = NSApplication.shared
    let state = TerminalViewState()
    let view = WorkspaceTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
    state.mount(view)
    var output = Data()
    view.send = { output.append($0) }
    let range = NSRange(location: NSNotFound, length: 0)
    view.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: range)
    #expect(view.hasMarkedText() && output.isEmpty)
    let label = try #require(view.subviews.compactMap { $0 as? NSTextField }.first)
    #expect(label.stringValue == "に" && label.frame.width > 0)
    let selection = NSRange(location: 1, length: 1)
    view.setMarkedText("日本", selectedRange: selection, replacementRange: range)
    #expect(view.selectedRange() == selection)
    var actual = range
    #expect(view.attributedSubstring(forProposedRange: selection, actualRange: &actual)?.string == "本")
    #expect(actual == selection && label.stringValue == "日本")
    view.unmarkText()
    #expect(label.superview == nil && !view.hasMarkedText() && output.isEmpty)
    view.setMarkedText("日本語", selectedRange: selection, replacementRange: range)
    view.insertText("日本語", replacementRange: range)
    let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .shift, timestamp: 0,
                                           windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                                           isARepeat: false, keyCode: 36))
    view.keyDown(with: key)
    let expected = Data("日本語\u{1b}\r".utf8)
    for _ in 0..<100 where output.count < expected.count { try await Task.sleep(for: .milliseconds(10)) }
    #expect(!view.hasMarkedText() && output == expected)
}

@MainActor @Test func terminalEditingAndFindUseTheLiveGrid() async throws {
    _ = NSApplication.shared
    let state = TerminalViewState()
    let view = WorkspaceTerminalView(frame: NSRect(x: 0, y: 0, width: 520, height: 170))
    let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.contentView = nil; window.close() }
    state.mount(view)
    window.contentView = view
    try #require(window.makeFirstResponder(view))
    let grid = try #require(view.grid)
    if window.backingScaleFactor == 2 {
        // 13 pt JetBrains Mono on the previous 520 × 170 pt surface.
        #expect(grid.cellWidthPixels == 16 && grid.cellHeightPixels == 34)
        #expect(grid.cols == 64 && grid.rows == 9)
    }
    let stream = try #require(view.stream)
    stream.feed(Data("word 1\r\nword 2".utf8))
    try #require(stream.drain())
    var bytes = Data()
    view.send = { bytes.append($0) }
    func key(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                     timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                     characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }
    let find = try key(3, "f", .command)
    try #require(view.performKeyEquivalent(with: find))
    let field = try #require(view.subviews.compactMap { $0 as? NSSearchField }.first)
    field.stringValue = "word"
    view.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
    for _ in 0..<100 where view.text(4) != "2" { try await Task.sleep(for: .milliseconds(10)) }
    #expect(view.text(4) == "2")
    let editor = try #require(field.currentEditor() as? NSTextView)
    #expect(view.control(field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
    #expect(field.superview == nil && window.firstResponder === view)
    let home = try key(123, "\u{f702}", .command)
    let end = try key(124, "\u{f703}", .command)
    #expect(view.performKeyEquivalent(with: home))
    #expect(view.performKeyEquivalent(with: end))
    view.keyDown(with: try key(123, "\u{f702}", .option))
    view.keyDown(with: try key(124, "\u{f703}", .option))
    for _ in 0..<100 where bytes.count < 6 { try await Task.sleep(for: .milliseconds(10)) }
    #expect(bytes == Data([1, 5, 27, 98, 27, 102]))
}

@MainActor @Test func terminalReturnsToPromptAndKeepsPrintableModifiers() async throws {
    _ = NSApplication.shared
    let state = TerminalViewState()
    let view = WorkspaceTerminalView(frame: NSRect(x: 0, y: 0, width: 420, height: 150))
    let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.contentView = nil; window.close() }
    state.mount(view)
    window.contentView = view
    try #require(window.makeFirstResponder(view))
    let stream = try #require(view.stream)
    var output = Data()
    view.send = { output.append($0) }
    stream.feed(Data((String(repeating: "history\r\n", count: 50) + "prompt\u{1b}[>9u").utf8))
    try #require(stream.drain())
    func key(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: text,
            charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }
    for mode in 0...2 {
        try #require(view.performKeyEquivalent(with: try key(126, "\u{f700}", .command)))
        try #require(stream.drain())
        try #require(view.text()?.contains("prompt") == false)
        switch mode {
        case 0: view.keyDown(with: try key(0, "A", .shift))
        case 1: view.keyDown(with: try key(36, "\r", .shift))
        default: view.paste(text: "paste")
        }
        try #require(stream.drain())
        #expect(view.text()?.contains("prompt") == true)
    }
    let expected = Data("\u{1b}[97;2u\u{1b}\rpaste".utf8)
    for _ in 0..<100 where output.count < expected.count { try await Task.sleep(for: .milliseconds(10)) }
    #expect(String(decoding: output, as: UTF8.self) == String(decoding: expected, as: UTF8.self))
}

@MainActor @Test func terminalWrappedLinksRespectMouseCapture() async throws {
    _ = NSApplication.shared
    let state = TerminalViewState()
    let view = WorkspaceTerminalView(frame: NSRect(x: 0, y: 0, width: 300, height: 160))
    let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.contentView = nil; window.close() }
    window.contentView = view
    state.mount(view)
    let stream = try #require(view.stream)
    let url = "https://example.org/extra/long/file.swift:12"
    stream.resize(30, 6)
    stream.feed(Data((url + "\u{1b}[?1000h\u{1b}[?1006h").utf8))
    try #require(stream.drain())
    #expect(view.text(2, 1, 0) == url)
    #expect(view.text(2, 1, 1) == url)
    var opened: [String] = [], input = Data()
    view.openLink = { link, _, external in opened.append((external ? "external " : "") + link) }
    view.send = { input.append($0) }
    func click(_ flags: NSEvent.ModifierFlags) throws {
        let point = view.convert(NSPoint(x: view.gridInset + 2, y: view.gridInset + 2), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags,
                timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
        }
    }
    try click(.command)
    #expect(opened.isEmpty)
    try click([.command, .shift])
    try click(.option)
    #expect(opened == [url, "external " + url])
    for _ in 0..<100 where input.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    #expect(String(decoding: input, as: UTF8.self).contains("\u{1b}[<"))
}
