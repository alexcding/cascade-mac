import AppKit
import WebKit

/// The task's right pane has one live rendering size. Its surface is hosted
/// either inside the Mac's scrollable pane or in a private offscreen window.
@MainActor final class BrowserViewport {
    private let owner: String
    private let stream: String?
    static let disconnectGrace: Duration = .seconds(30)
    let tab: String
    private weak var context: WorkspaceContext?
    private weak var page: BrowserPage?
    private weak var capturedTerminal: TerminalSession?
    /// The Simulator tab's own page, which is clicked to pick a device; what a device shows is touched on a line of its own.
    private weak var devices: WKWebView?
    private let window: NSWindow
    let surface: NSView
    /// A tab that is no web page is drawn by a body of its own, held while it is watched.
    private var body: WorkspaceBodyController?
    private let encoder = BrowserEncoder()
    private var cursor: String?
    private var document = UUID().uuidString
    /// The last pictures of `document`, the newest last.
    private var pictures = [String]()
    private var address: URL?
    private var expiry: Task<Void, Never>?
    private var capturing = false
    private let original: CGRect
    private let originalZoom: CGFloat
    /// How far a viewer can zoom in; out, never past the page as it is laid out.
    private static let zooms: ClosedRange<CGFloat> = 1...4
    private let autoresizing: NSView.AutoresizingMask

    private init(owner: String, stream: String?, context: WorkspaceContext, selected: WorkspaceTab, size: CGSize) throws {
        self.owner = owner
        self.stream = stream
        self.context = context
        tab = selected.id
        switch selected {
        case .page(let page):
            let web = page.materialize()
            guard web.superview == nil || web.superview is BrowserSurfaceHost else {
                throw BackendError.operation(String(localized: "Exit full screen on the Mac to view this tab."))
            }
            self.page = page
            surface = web
            Self.animate(web, always: true)
            originalZoom = web.pageZoom
            web.pageZoom = 1
        default:
            guard let model = context.workspaceViewModel else { throw Self.stale }
            if case .tool(let tool) = selected, tool.tool == .terminal {
                capturedTerminal = model.shell(for: tool)
            }
            if case .tool(let tool) = selected, tool.tool == .simulator { devices = model.simulator?.webView }
            let body = WorkspaceBodyController(context: context, model: model, pinned: selected)
            self.body = body
            surface = body.view
            originalZoom = 1
        }
        original = surface.frame
        autoresizing = surface.autoresizingMask
        window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless,
                          backing: .buffered, defer: false)
        capturedTerminal?.captureViewport = self
        capturedTerminal?.applyPresentation(focus: false)
        window.isReleasedWhenClosed = false
        window.isExcludedFromWindowsMenu = true
        // On screen but clear, behind everything.
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        surface.removeFromSuperview()
        surface.isHidden = false
        surface.frame = CGRect(origin: .zero, size: size)
        window.contentView = surface
        surface.autoresizingMask = []
        show()
    }

    /// The page keeps the focus it has: a window that picks its first view by itself has WebKit go to the page's first field.
    private func show() {
        if let web = page?.webView { window.makeFirstResponder(web) }
        window.orderBack(nil)
    }

    func attach(to host: NSScrollView) {
        guard context?.remotePanel === self, host.documentView !== surface else { return }
        let size = surface.frame.size
        if window.contentView === surface { window.contentView = nil }
        window.orderOut(nil)
        host.documentView = surface
        surface.autoresizingMask = []
        surface.setFrameSize(size)
    }

    func detach(from host: NSScrollView) {
        guard context?.remotePanel === self, host.documentView === surface else { return }
        window.setContentSize(surface.frame.size)
        host.documentView = nil
        window.contentView = surface
        surface.autoresizingMask = []
        show()
    }

    func end() {
        guard let context, context.remotePanel === self else { return }
        expiry?.cancel()
        // First, or a terminal still in it is taken for one on screen, and goes on drawing.
        window.orderOut(nil)
        if let terminal = capturedTerminal, terminal.captureViewport === self {
            terminal.captureViewport = nil
            terminal.applyPresentation(focus: false)
        }
        if window.contentView === surface { window.contentView = nil }
        else if let host = surface.enclosingScrollView, host.documentView === surface { host.documentView = nil }
        surface.autoresizingMask = autoresizing
        if let page, page.remoteViewport === self {
            surface.frame = original
            page.webView?.pageZoom = originalZoom
            // Zoomed by the viewer alone: nothing here zooms so, and could not zoom it back. WebKit leaves it at its
            // top, so where it stood is asked first and put back, but not waited for: the page may not answer.
            if let web = page.webView, web.magnification != 1 {
                web.evaluateJavaScript("[scrollX, scrollY]", in: nil, in: .defaultClient) { [weak web] answer in
                    guard let web, let place = try? answer.get() as? [Double], place.count == 2 else { return }
                    web.callAsyncJavaScript("scrollTo({ left, top, behavior: 'instant' })", arguments: ["left": place[0], "top": place[1]],
                                            in: nil, in: .defaultClient)
                }
                web.setMagnification(1, centeredAt: .zero)
            }
            page.webView.map { Self.animate($0, always: false) }
            page.remoteViewport = nil
        }
        context.remotePanel = nil
        context.workspaceViewModel?.documentStateChanged()
    }

    /// WebKit runs a page's timers once a second and its animation frames never while other windows cover its own,
    /// as they do this one: `always` has it not look.
    private static func animate(_ web: WKWebView, always: Bool) {
        let detect = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
        guard web.responds(to: detect) else { return }
        typealias Set = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(web.method(for: detect), to: Set.self)(web, detect, !always)
    }

    func navigationStarted() {
        document = UUID().uuidString
        pictures = []
        address = nil
    }

    /// The tabs a paired device may see: an empty start page, a Terminal with no shell, a Chat with no chat and a Simulator with no device are none.
    static func shared(_ context: WorkspaceContext) -> [WorkspaceTab] {
        context.tabs.filter { tab in
            if case .page(let page) = tab { return safeWebURL(page.url) != nil && page.isOwned() }
            guard let model = context.workspaceViewModel else { return false }
            // A build's log and its remote tests are this Mac's to read.
            if case .tool(let tool) = tab, tool.tool == .output || tool.tool == .tests { return false }
            if case .tool(let tool) = tab, tool.tool == .terminal { return !context.isBlank(tab) }
            if case .tool(let tool) = tab, tool.tool == .chat { return context.chatThread(for: tool) != nil }
            if case .tool(let tool) = tab, tool.tool == .simulator { return !context.isBlank(tab) }
            return true
        }
    }

    static func frame(in context: WorkspaceContext, viewer: String, request: RemoteBrowserRequest,
                      prepare: (WorkspaceTab) -> Void = { _ in }) async throws -> RemoteBrowserFrame {
        if request.close == true {
            if let stream = request.stream, let old = context.remotePanel,
               old.owner == viewer, old.stream == stream { old.end() }
            return RemoteBrowserFrame(cursor: "", tab: "", tabs: [])
        }
        let available = shared(context)
        let selectedID = request.tab ?? context.activeID
        guard let selected = available.first(where: { $0.id == selectedID }) ?? (request.tab == nil ? available.first : nil) else {
            throw BackendError.operation(String(localized: "Open a tab in this task on the Mac."))
        }
        let size = CGSize(width: request.width, height: request.height)
        if let old = context.remotePanel {
            guard old.owner == viewer else {
                throw BackendError.operation(String(localized: "Another device is using this task’s panel."))
            }
            guard !old.capturing else { throw stale }
            if old.tab != selected.id || old.stream != request.stream {
                guard request.cursor == nil, request.input == nil else { throw stale }
                old.end()
            }
        }
        if context.remotePanel == nil {
            guard request.input == nil, request.cursor == nil else { throw stale }
            let viewport = try BrowserViewport(owner: viewer, stream: request.stream, context: context, selected: selected, size: size)
            context.remotePanel = viewport
            viewport.page?.remoteViewport = viewport
            if context.activeID != selected.id || context.pane == .off { context.select(selected) }
            prepare(selected)
            context.workspaceViewModel?.documentStateChanged()
        }
        guard let viewport = context.remotePanel else { throw stale }
        return try await viewport.capture(context, size: size, request: request, tabs: available.map { named($0, in: context) })
    }

    /// `tab` as a paired device lists it.
    static func named(_ tab: WorkspaceTab, in context: WorkspaceContext) -> RemoteBrowserFrame.Tab {
        var told = named(tab)
        // One is being chosen: a phone has nothing to look at yet.
        if case .tool(let tool) = tab, tool.tool == .simulator, context.workspaceViewModel?.simulator?.attachedDeviceUdid == nil { told.empty = true }
        return told
    }
    private static func named(_ tab: WorkspaceTab) -> RemoteBrowserFrame.Tab {
        switch tab {
        case .page(let page): named(.init(id: page.id, url: page.url, title: page.title))
        case .tool(let tool): named(tool)
        case .file: named(file: tab.id, tab.title)
        }
    }
    static func named(_ page: WebPageRecord) -> RemoteBrowserFrame.Tab {
        .init(id: page.id, title: page.title.isEmpty ? URL(string: page.url)?.host ?? "Browser" : String(page.title.prefix(120)), kind: "page")
    }
    static func named(file id: String, _ title: String) -> RemoteBrowserFrame.Tab {
        .init(id: id, title: String(title.prefix(120)), kind: "file")
    }
    static func named(_ tool: WorkspaceToolTab) -> RemoteBrowserFrame.Tab {
        .init(id: tool.id, title: tool.number > 1 ? "\(tool.tool.title) \(tool.number)" : tool.tool.title, kind: tool.tool.rawValue,
              // A file opens in a tab of its own, so a Files tab never has one.
              empty: tool.tool == .files ? true : nil)
    }

    private static var stale: BackendError {
        .operation(String(localized: "The panel changed. Reconnect to see its current state."))
    }

    private func renew() {
        expiry?.cancel()
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: Self.disconnectGrace) } catch { return }
            self?.end()
        }
    }

    private func capture(_ context: WorkspaceContext, size: CGSize, request: RemoteBrowserRequest,
                         tabs: [RemoteBrowserFrame.Tab]) async throws -> RemoteBrowserFrame {
        capturing = true
        // A stalled web process must also eventually release the pane.
        renew()
        defer {
            capturing = false
            if context.remotePanel === self { renew() }
        }
        let view = surface as? WKWebView
        let resize = surface.bounds.size != size
        let restart = resize || cursor == nil || request.cursor != cursor
        if restart && request.input != nil { throw Self.stale }
        if resize {
            window.setContentSize(size)
            surface.setFrameSize(size)
        }
        guard surface.bounds.size == size else { throw Self.stale }
        let lowData = request.lowData == true
        let backing = surface.window?.backingScaleFactor ?? 1
        // As the encoder makes it.
        let scale = min(backing, 2048 / max(size.width, size.height))
        func snapshot(_ view: WKWebView) async throws -> CGImage {
            let config = WKSnapshotConfiguration()
            config.afterScreenUpdates = true
            // At its own size: WebKit takes over 20 ms to scale one, and the encoder does it on the GPU.
            let image = try await view.takeSnapshot(configuration: config)
            guard let bitmap = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { throw Self.stale }
            return bitmap
        }
        var missedTap = false
        if let typed = request.input?.typed, let terminal = capturedTerminal {
            guard terminal.ready, let shell = terminal.surface.attachedPlatformView, shell.window === surface.window else { throw Self.stale }
            cursor = nil
            for stroke in typed { shell.type(stroke) }
        } else if let input = request.input, view == nil, let devices {
            cursor = nil
            // It has nothing to scroll or type in.
            if input.isTap {
                let current = try await PanelSnapshot.capture(surface, scale: scale)
                let same = try await encoder.stillShows(current, near: CGPoint(x: input.x, y: input.y), within: 44 * scale, seen: request.seen)
                missedTap = !(request.seen.map(pictures.contains) ?? true) || !same
                guard context.remotePanel === self, context.tab(tab) != nil, surface.bounds.size == size, devices.window === surface.window else { throw Self.stale }
                if !missedTap { try Self.click(devices, at: input, of: surface) }
            }
        } else if let input = request.input {
            guard let view else { throw Self.stale }
            let settled = address != nil && address == view.url && !view.isLoading && page?.dialogs.request == nil
            // A finger still scrolls as the page it scrolled leaves: there is nothing to do, and nothing wrong.
            guard settled || !(input.isTap || input.typed != nil) else { throw Self.stale }
            let url = address, seen = document
            cursor = nil
            // The host may have scrolled, or a modal may have appeared, without
            // navigation or another frame request. Never click through that change.
            if input.isTap {
                let current = try await snapshot(view)
                let known = request.seen.map(pictures.contains) ?? true
                let same = try await encoder.stillShows(current, near: CGPoint(x: input.x, y: input.y), within: 44 * scale, seen: request.seen)
                missedTap = !known || !same
                guard context.remotePanel === self, page?.webView === view, page?.isOwned() == true,
                      surface.bounds.size == size, document == seen, url == view.url,
                      !view.isLoading, page?.dialogs.request == nil else { throw Self.stale }
            }
            if settled, !missedTap { try await deliver(input, to: view) }
        }
        let capturedDocument = document
        let capturedURL = view?.isLoading == true ? nil : view?.url
        let cg: CGImage
        if let view { cg = try await snapshot(view) }
        else { cg = try await PanelSnapshot.capture(surface, scale: scale) }
        let skip = request.lowData != nil && !restart && request.input == nil && document == capturedDocument
            && (view == nil || (address != nil && address == capturedURL))
        let made = UUID().uuidString
        let packet = try await encoder.encode(cg, as: made, reset: restart, lowData: lowData, live: request.live == true, skipIdentical: skip)
        guard context.remotePanel === self, context.tab(tab) != nil, surface.bounds.size == size,
              view == nil || (page?.isOwned() == true && page?.webView === view) else { throw Self.stale }
        if packet != nil {
            cursor = made
            if capturedDocument == document { pictures = pictures.suffix(BrowserEncoder.kept - 1) + [made] }
        }
        guard let cursor else { throw Self.stale }
        address = capturedDocument == document ? capturedURL : nil
        let takesInput = view == nil ? devices != nil : address != nil && address == view?.url && page?.dialogs.request == nil
        let place = view.map { view in
            RemoteBrowserFrame.Page(address: String((view.url?.absoluteString ?? page?.url ?? "").prefix(4096)),
                                    back: view.canGoBack, forward: view.canGoForward, loading: view.isLoading)
        }
        return RemoteBrowserFrame(cursor: cursor, tab: tab, tabs: tabs, document: capturedDocument, acceptsInput: takesInput,
                                  packet: packet?.data, parameters: packet?.parameters, unchanged: packet == nil ? true : nil,
                                  missedTap: missedTap ? true : nil, zooms: view == nil ? nil : true,
                                  types: view == nil ? capturedTerminal?.ready == true : takesInput, page: place)
    }

    /// Zooms as a pinch does, what is at `x` and `y` of the view staying there. WebKit's own centring puts the page
    /// at its top, so the place is put back after it.
    private static func zoom(_ view: WKWebView, to scale: CGFloat, x: Double, y: Double) async throws {
        let place = try await view.callAsyncJavaScript("return [scrollX + x * innerWidth, scrollY + y * innerHeight]",
                                                       arguments: ["x": x, "y": y], in: nil, contentWorld: .defaultClient)
        view.setMagnification(scale, centeredAt: .zero)
        guard let place = place as? [Double], place.count == 2 else { return }
        _ = try await view.callAsyncJavaScript(
            "scrollTo({ left: left - x * innerWidth, top: top - y * innerHeight, behavior: 'instant' })",
            arguments: ["x": x, "y": y, "left": place[0], "top": place[1]], in: nil, contentWorld: .defaultClient)
    }

    /// Whether the page's focus is where words are written.
    private static let inField = """
        let at = document.activeElement;
        while (at?.shadowRoot?.activeElement) at = at.shadowRoot.activeElement;
        if (!at || at.disabled || at.readOnly) return false;
        return at.isContentEditable || at.tagName === 'TEXTAREA'
            || at.tagName === 'INPUT' && !/^(button|checkbox|color|file|image|radio|range|reset|submit)$/.test(at.type);
        """

    private func deliver(_ input: RemoteBrowserRequest.Input, to view: WKWebView) async throws {
        let seen = document
        if let typed = input.typed {
            for (index, stroke) in typed.enumerated() {
                // A Tab or a Return may have moved the page's focus: what follows waits until the page has taken what was
                // before, or a Return is lost and words are taken for keys.
                if index > 0 || stroke.text != nil {
                    let inField = try await view.callAsyncJavaScript(Self.inField, arguments: [:], in: nil, contentWorld: .defaultClient) as? Bool
                    // The page has a field just clicked before WebKit here does, and words would go to it as keys, those with no key lost.
                    if inField == true, stroke.text != nil {
                        for _ in 0..<50 where view.inputContext == nil { try await Task.sleep(for: .milliseconds(10)) }
                    }
                }
                guard document == seen, view.window === surface.window, page?.webView === view, page?.dialogs.request == nil else { throw Self.stale }
                view.type(stroke)
            }
            return
        }
        if !input.isTap {
            if let zoom = input.zoom {
                let scale = min(Self.zooms.upperBound, max(Self.zooms.lowerBound, view.magnification * zoom))
                if scale != view.magnification { try await Self.zoom(view, to: scale, x: input.x, y: input.y) }
            }
            guard input.scroll != nil || input.scrollX != nil else { return }
            // Each way scrolls the innermost container at the drag origin that scrolls that way. Zoomed in, one at its
            // end gives way to what it is in, or a finger on it could not move the page. A page as it is laid out
            // goes sideways only for a finger that mostly does, so that one going down it moves nothing else.
            _ = try await view.callAsyncJavaScript("""
                const zoomed = scale > 1, at = document.elementFromPoint(x * innerWidth, y * innerHeight);
                const right = dx * innerWidth, down = dy * innerHeight;
                const scroller = (size, room, flow, start, by) => {
                    let e = at;
                    while (e && (e[size] <= e[room] || !/auto|scroll/.test(getComputedStyle(e)[flow])
                                 || (zoomed && (by < 0 ? e[start] <= 0 : e[start] + e[room] >= e[size] - 1))))
                        e = e.parentElement;
                    return e || window;
                };
                // To a place, never by a distance: WebKit takes half of one back, at twice the size, while it is not done with the zoom before.
                const move = (at, right, down) => at === window
                    ? at.scrollTo({ left: scrollX + right, top: scrollY + down, behavior: 'instant' })
                    : at.scrollTo({ left: at.scrollLeft + right, top: at.scrollTop + down, behavior: 'instant' });
                if (down) move(scroller('scrollHeight', 'clientHeight', 'overflowY', 'scrollTop', down), 0, down);
                if (right && (zoomed || Math.abs(right) > Math.abs(down)))
                    move(scroller('scrollWidth', 'clientWidth', 'overflowX', 'scrollLeft', right), right, 0);
                """, arguments: ["x": input.x, "y": input.y, "dx": input.scrollX ?? 0, "dy": input.scroll ?? 0,
                                 "scale": view.magnification], in: nil, contentWorld: .defaultClient)
            return
        }
        try Self.click(view, at: input, of: view)
    }

    /// Clicks `view` where `input` is in `whole`, which it is in or is.
    private static func click(_ view: WKWebView, at input: RemoteBrowserRequest.Input, of whole: NSView) throws {
        // Target this web view directly, including cross-origin frames. Never post
        // to the application event queue or drive the Mac's system pointer.
        guard let window = view.window else { throw Self.stale }
        let location = whole.convert(NSPoint(x: input.x * whole.bounds.width,
                                             y: (whole.isFlipped ? input.y : 1 - input.y) * whole.bounds.height), to: nil)
        guard view.bounds.contains(view.convert(location, from: nil)) else { return }
        for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { throw Self.stale }
            if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
        }
    }
}
