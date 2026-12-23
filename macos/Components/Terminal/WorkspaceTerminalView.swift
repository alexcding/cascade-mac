import AppKit
import GhosttyTerminal

// The package's SwiftUI state does not adopt its URL delegate. Interpose at
// its supported platform-view factory, forwarding every state/lifecycle/input
// callback the state currently adopts. The emulator and its input path stay intact.
@MainActor final class WorkspaceTerminalView: TerminalView,
    TerminalSurfaceOpenURLDelegate, TerminalSurfaceHoverLinkDelegate, TerminalSurfaceTitleDelegate,
    TerminalSurfaceGridResizeDelegate, TerminalSurfaceFocusDelegate,
    TerminalSurfaceCloseDelegate, TerminalSurfaceBellDelegate,
    TerminalSurfaceDesktopNotificationDelegate, TerminalSurfacePwdDelegate,
    TerminalSurfaceScrollbarDelegate, TerminalSurfaceCommandFinishedDelegate,
    TerminalSurfaceLifecycleDelegate, TerminalSurfaceClipboardConfirmationDelegate,
    TerminalSurfaceColorChangeDelegate, TerminalSurfaceFontSizeDelegate {
    private weak var recipient: (any TerminalSurfaceViewDelegate)?
    var openLink: (String, String?, Bool) -> Void = { _, _, _ in }
    private weak var linkSurface: TerminalSurface?
    private var hoveredLink: String?
    private var optionClick: (url: String, point: NSPoint, dragged: Bool)?
    /// Hidden or shown again, directly or with an ancestor: a session the workspace deck is not
    /// showing keeps its terminal in the window, so this, not leaving it, says it is off screen.
    var visibilityChanged: () -> Void = {}
    /// Covered by the session's chat: keys typed there must not land in a terminal nobody sees,
    /// however focus is asked for — a shortcut, the shell becoming ready, or the surface itself.
    var refusesFocus: () -> Bool = { false }
    override func becomeFirstResponder() -> Bool { refusesFocus() ? false : super.becomeFirstResponder() }

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes(TerminalDrop.types)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidHide() {
        super.viewDidHide()
        if shownEarly { shownEarly = false; applyVisible() }
        visibilityChanged()
    }

    /// Ghostty emptied its frame when it was hidden, and the host says it is visible only after this
    /// update: drawn now, a session switched to is never on screen without its text.
    override func viewDidUnhide() {
        super.viewDidUnhide()
        // AppKit says this too of a view being taken out of a hidden page, still in its window and by
        // `isHiddenOrHasHiddenAncestor` not hidden: only the views it hangs from tell it is.
        let hidden = sequence(first: self as NSView, next: \.superview).contains(where: \.isHidden)
        if !hostVisible, !released, !hidden, let window, isOnScreen(window) {
            shownEarly = true
            showDrawn()
        }
        visibilityChanged()
    }

    /// Whether a window can be seen, as the host judges it (`TerminalSession.applyPresentation`):
    /// in one that cannot, the host would never follow a terminal shown early.
    var isOnScreen: (NSWindow) -> Bool = { $0.occlusionState.contains(.visible) }
    /// Said to be visible ahead of the host, until the host speaks or it is hidden again.
    private var shownEarly = false

    /// How long out of a window before it lets its frames go: SwiftUI takes a view out and puts it
    /// back in one update.
    var detachedLifetime = Duration.seconds(1)
    private var release: Task<Void, Never>?
    private var released = false
    /// What the host last said, given back with the window.
    private var hostVisible = true

    override func setSurfaceVisible(_ visible: Bool) {
        hostVisible = visible
        shownEarly = false
        applyVisible()
    }

    private func applyVisible() { super.setSurfaceVisible((hostVisible || shownEarly) && !released) }

    /// Visible, and drawn before this returns. Ghostty rebuilds no text while out of sight: its
    /// render thread does as it hears the terminal is visible, then draws. That frame is waited for,
    /// or the one put up here could show what was there when it was hidden. A terminal whose surface
    /// is already freed has nothing to draw with.
    private func showDrawn() {
        let before = linkSurface?.submittedFrameCount
        applyVisible()
        guard let before, !bounds.isEmpty else { return }
        // In a window nobody can see no frame need come, and nobody sees which text is drawn.
        let deadline = ContinuousClock.now + .milliseconds(window.map(isOnScreen) == true ? 30 : 0)
        while linkSurface?.submittedFrameCount == before, ContinuousClock.now < deadline { usleep(200) }
        layer?.display()
    }

    /// The package tells Ghostty a terminal in no window is visible, so one kept running with no
    /// screen would hold its three frames, some 70 MB on a large window. Said to be out of sight, it
    /// frees them.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        release?.cancel(); release = nil
        if window == nil {
            release = Task { [weak self, detachedLifetime] in
                try? await Task.sleep(for: detachedLifetime)
                guard !Task.isCancelled, let self, window == nil else { return }
                released = true
                applyVisible()
            }
        } else if released {
            released = false
            if hostVisible || shownEarly, !isHiddenOrHasHiddenAncestor { showDrawn() } else { applyVisible() }
        }
    }

    // Ask Ghostty to hit-test the actual click position, not a stale hover. The
    // Command requests link recognition. Shift also releases TUI mouse capture
    // when Ghostty permits it; Command alone does not bypass mouse reporting.
    private func link(at event: NSEvent) -> String? {
        guard let surface = linkSurface else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        let modifiers: TerminalInputModifiers = surface.isMouseCaptured ? [.super_, .shift] : .super_
        surface.sendMousePos(x: -1, y: -1, modifiers: modifiers)
        hoveredLink = nil
        surface.sendMousePos(x: point.x, y: bounds.height - point.y, modifiers: modifiers)
        return hoveredLink
    }
    override func mouseDown(with event: NSEvent) {
        optionClick = nil
        if event.modifierFlags.contains(.option), let url = link(at: event) {
            window?.makeFirstResponder(self)
            optionClick = (url, event.locationInWindow, false)
            return
        }
        super.mouseDown(with: event)
    }
    override func mouseDragged(with event: NSEvent) {
        if var click = optionClick {
            if hypot(event.locationInWindow.x - click.point.x, event.locationInWindow.y - click.point.y) > 4 {
                click.dragged = true; optionClick = click
            }
            return
        }
        super.mouseDragged(with: event)
    }
    override func mouseUp(with event: NSEvent) {
        if let click = optionClick {
            optionClick = nil
            if !click.dragged, event.modifierFlags.contains(.option), link(at: event) == click.url {
                openLink(click.url, directory, true)
            }
            return
        }
        super.mouseUp(with: event)
    }
    func terminalDidUpdateHoverLink(_ url: String?) {
        hoveredLink = url
        (recipient as? any TerminalSurfaceHoverLinkDelegate)?.terminalDidUpdateHoverLink(url)
    }
    private(set) var directory: String?

    override var delegate: (any TerminalSurfaceViewDelegate)? {
        get { recipient }
        set { recipient = newValue; super.delegate = newValue == nil ? nil : self }
    }
    func terminalDidRequestOpenURL(_ url: String, kind: TerminalOpenURLKind) {
        // Returning through this delegate suppresses Ghostty's /usr/bin/open
        // fallback even when the host refuses an unsupported URI scheme.
        openLink(url, directory, false)
    }
    func terminalDidChangeTitle(_ title: String) { (recipient as? any TerminalSurfaceTitleDelegate)?.terminalDidChangeTitle(title) }
    func terminalDidResize(_ size: TerminalGridMetrics) { (recipient as? any TerminalSurfaceGridResizeDelegate)?.terminalDidResize(size) }
    func terminalDidChangeFocus(_ focused: Bool) { (recipient as? any TerminalSurfaceFocusDelegate)?.terminalDidChangeFocus(focused) }
    func terminalDidClose(processAlive: Bool) { (recipient as? any TerminalSurfaceCloseDelegate)?.terminalDidClose(processAlive: processAlive) }
    func terminalDidRingBell() { (recipient as? any TerminalSurfaceBellDelegate)?.terminalDidRingBell() }
    func terminalDidRequestDesktopNotification(title: String, body: String) {
        (recipient as? any TerminalSurfaceDesktopNotificationDelegate)?.terminalDidRequestDesktopNotification(title: title, body: body)
    }
    func terminalDidChangeWorkingDirectory(_ path: String) {
        if path.isEmpty { directory = nil }
        else if path.hasPrefix("/"), !path.contains("\0") { directory = path }
        (recipient as? any TerminalSurfacePwdDelegate)?.terminalDidChangeWorkingDirectory(path)
    }
    func terminalDidUpdateScrollbar(_ scrollbar: TerminalScrollbar) { (recipient as? any TerminalSurfaceScrollbarDelegate)?.terminalDidUpdateScrollbar(scrollbar) }
    func terminalDidFinishCommand(exitCode: Int?, durationNanos: UInt64) {
        (recipient as? any TerminalSurfaceCommandFinishedDelegate)?.terminalDidFinishCommand(exitCode: exitCode, durationNanos: durationNanos)
    }
    func terminalDidAttachSurface(_ surface: TerminalSurface) { linkSurface = surface; (recipient as? any TerminalSurfaceLifecycleDelegate)?.terminalDidAttachSurface(surface) }
    func terminalDidDetachSurface() { linkSurface = nil; hoveredLink = nil; optionClick = nil; (recipient as? any TerminalSurfaceLifecycleDelegate)?.terminalDidDetachSurface() }
    func terminalDidChangeColor(_ change: TerminalColorChange) {
        (recipient as? any TerminalSurfaceColorChangeDelegate)?.terminalDidChangeColor(change)
    }
    func terminalDidChangeFontSize(_ fontSize: Float) {
        (recipient as? any TerminalSurfaceFontSizeDelegate)?.terminalDidChangeFontSize(fontSize)
    }
    func terminalDidRequestClipboardConfirmation(_ request: TerminalClipboardConfirmationRequest) {
        if let recipient = recipient as? any TerminalSurfaceClipboardConfirmationDelegate {
            recipient.terminalDidRequestClipboardConfirmation(request)
        } else { request.respond(allow: false) }
    }
}
