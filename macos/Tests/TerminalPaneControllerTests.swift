import AppKit
import Testing
@testable import Cascade

/// A session gone to asks for the keyboard before its page is in the window.
@MainActor @Test func aTerminalTakesTheKeyboardOnceItsPageIsInTheWindow() async throws {
    _ = NSApplication.shared
    let state = TerminalViewState(), view = WorkspaceTerminalView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
    state.mount(view)
    let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.contentView = nil; window.close() }
    state.requestFocus()
    window.contentView?.addSubview(view)
    for _ in 0..<50 where window.firstResponder !== view { try await Task.sleep(for: .milliseconds(10)) }
    #expect(window.firstResponder === view)

    // Not one that was not asked for, as with the sidebar's arrow keys.
    view.removeFromSuperview()
    window.makeFirstResponder(nil)
    window.contentView?.addSubview(view)
    try await Task.sleep(for: .milliseconds(50))
    #expect(window.firstResponder !== view)
}

/// A notice that has faded is out of VoiceOver's reach.
@MainActor @Test func aNoticeIsHiddenOnceItHasFaded() async throws {
    let notice = NoticeView()
    #expect(notice.isHidden)
    notice.setShown(true)
    #expect(!notice.isHidden)
    notice.setShown(false)
    for _ in 0..<100 where !notice.isHidden { try await Task.sleep(for: .milliseconds(10)) }
    #expect(notice.isHidden)
}
