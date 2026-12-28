import AppKit

/// The chat selected, once it is drawn: until then the one before it stays, so a switch shows no empty page between the two.
/// The one screen of every chat, told each time another is gone to.
@MainActor final class ChatStage: NSViewController {
    private(set) var coordinator: ChatCoordinator
    private var page: LiveChatPage
    /// The one before, over which the new one is not seen until it is drawn.
    private var leaving: (coordinator: ChatCoordinator, page: LiveChatPage)?
    /// The one shown was seen drawn.
    private var arrived = false
    private var observing: Observing?
    private var waiting: Task<Void, Never>?

    init(_ coordinator: ChatCoordinator) {
        self.coordinator = coordinator
        page = LiveChatPage(coordinator.model.live)
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func loadView() {
        view = Page()
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.group)
        view.setAccessibilityIdentifier("chat-screen")
        page.fill(view)
        watch()
    }
    /// The page before is only looked at.
    private final class Page: NSView {}

    func show(_ next: ChatCoordinator) {
        guard next !== coordinator else { return }
        if arrived {
            drop()
            leaving = (coordinator, page)
        } else {
            // It was never seen: the one before it goes on standing.
            page.removeFromSuperview()
        }
        if leaving?.coordinator === next, let back = leaving {
            // Gone back to before the other was drawn.
            leaving = nil
            (coordinator, page) = back
        } else {
            coordinator = next
            page = LiveChatPage(next.model.live)
            page.fill(view)
        }
        arrived = false
        watch()
    }

    private func watch() {
        observing?.end()
        waiting?.cancel()
        let live = coordinator.model.live
        observing = Observing { [weak self] in
            // Read whatever stands, so each is watched.
            let drawn = live.chat.inSight, failed = live.error != nil, gone = self?.leaving?.coordinator.retired ?? false
            if drawn || failed { self?.arrive() } else if gone { self?.drop() }
            self?.dim()
        }
        // One that is long in coming is waited for on its own page.
        waiting = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            if !Task.isCancelled { self?.arrive() }
        }
    }
    private func dim() {
        page.alphaValue = leaving == nil ? 1 : 0
        page.setAccessibilityHidden(leaving != nil)
    }
    private func arrive() {
        arrived = true
        drop()
        dim()
    }
    private func drop() {
        leaving?.page.removeFromSuperview()
        leaving = nil
    }

    isolated deinit {
        observing?.end()
        waiting?.cancel()
    }
}
