import AppKit

/// The Pull Requests page: the list, and beside it the pull request open; one of the two where there is no room for both.
@MainActor final class PullRequestsController: NSViewController {
    let model: PullRequestsViewModel
    let list: PullRequestListView
    let detail: PullRequestDetailView
    private let divider = PaintedView(Theme.palette.border.nsColor)
    private let handle = Handle()
    private let notice = NoticeCard()
    private var observing: [Observing] = []
    private var asked: PullRequestsViewModel.Confirmation?
    private var closeAlert: () -> Void = {}

    static let listMinimum: CGFloat = 304, detailMinimum: CGFloat = 420

    init(model: PullRequestsViewModel) {
        self.model = model
        list = PullRequestListView(model: model)
        detail = PullRequestDetailView(model: model)
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let root = Root(.windowBackgroundColor)
        root.controller = self
        view = root
        root.setAccessibilityIdentifier("pull-requests")
        [list, detail, divider, handle, notice].forEach(root.addSubview)
        handle.drag = { [weak self] in self?.drag(to: $0) }
        notice.dismiss = { [model] in model.dismissNotice() }
        observing = [
            Observing { [weak self] in
                guard let self else { return }
                _ = (model.opened, model.listWidth)
                view.needsLayout = true
            },
            Observing { [weak self] in
                guard let self else { return }
                notice.show(model.notice)
                view.needsLayout = true
            },
            Observing(reading: { [weak self] in self?.model.confirming }) { [weak self] in self?.ask($0) },
        ]
    }
    isolated deinit { observing.forEach { $0.end() } }

    override func viewDidAppear() { super.viewDidAppear(); model.shown = true }
    override func viewWillDisappear() {
        super.viewWillDisappear()
        // What is being typed in the title ends first.
        if let editor = view.window?.firstResponder as? NSView, editor.isDescendant(of: detail) { view.window?.makeFirstResponder(nil) }
        closeAlert()
        model.shown = false
    }
    override func viewDidDisappear() { super.viewDidDisappear(); if view.window == nil { detail.leave() } }

    // MARK: Layout

    private func drag(to x: CGFloat) { model.listWidth = min(max(x, Self.listMinimum), view.bounds.width - Self.detailMinimum) }

    fileprivate func layout() {
        let size = view.bounds.size
        let both = size.width >= Self.listMinimum + Self.detailMinimum
        let wide = both ? min(model.listWidth ?? min(size.width * 0.32, 416), size.width - Self.detailMinimum) : size.width
        let left = max(wide, both ? Self.listMinimum : 0).rounded()
        list.isHidden = !both && model.opened != nil
        detail.isHidden = !both && model.opened == nil
        detail.alone = !both
        [divider, handle].forEach { $0.isHidden = !both }
        list.frame = NSRect(x: 0, y: 0, width: left, height: size.height)
        divider.frame = NSRect(x: left, y: 0, width: 1, height: size.height)
        handle.frame = NSRect(x: left - 3, y: 0, width: 7, height: size.height)
        detail.frame = both ? NSRect(x: left + 1, y: 0, width: size.width - left - 1, height: size.height) : view.bounds
        let card = notice.size(in: size.width - 48)
        notice.frame = NSRect(x: ((size.width - card.width) / 2).rounded(), y: size.height - card.height - 20, width: card.width, height: card.height)
    }

    private final class Root: PaintedView {
        weak var controller: PullRequestsController?
        override func layout() { super.layout(); controller?.layout() }
    }
    /// The divider, to take hold of.
    private final class Handle: NSView {
        var drag: (CGFloat) -> Void = { _ in }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }
        override func mouseDown(with event: NSEvent) {}
        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityRole() -> NSAccessibility.Role? { .splitter }
        override func accessibilityPerformIncrement() -> Bool { drag(frame.midX + 16); return true }
        override func accessibilityPerformDecrement() -> Bool { drag(frame.midX - 16); return true }
        override func mouseDragged(with event: NSEvent) { if let superview { drag(superview.convert(event.locationInWindow, from: nil).x) } }
    }

    // MARK: Asking first

    private func ask(_ confirmation: PullRequestsViewModel.Confirmation?) {
        guard confirmation != asked else { return }
        closeAlert()
        guard let confirmation, let opened = model.opened, let detail = opened.detail, let window = view.window, window.attachedSheet == nil else {
            if confirmation != nil { model.confirming = nil }
            return
        }
        let alert = NSAlert(), number = String(opened.pull.number)
        let press: String
        switch confirmation {
        case .close:
            alert.messageText = String(localized: "Close pull request?")
            alert.informativeText = String(localized: "This will close #\(number) without merging it.")
            press = String(localized: "Close pull request")
        case .merge(let method):
            if let stack = detail.stack {
                alert.messageText = String(localized: "Merge this stack?")
                alert.informativeText = String(localized: "This merges every open pull request through #\(number) into \(stack.baseBranch): \(stack.assessment.targets) in all (\(method.title)).")
                    + (stack.position < stack.size ? " " + String(localized: "Those above it stay open, and GitHub retargets them.") : "")
            } else {
                alert.messageText = String(localized: "Merge pull request?")
                alert.informativeText = String(localized: "This merges #\(number) into \(detail.baseBranch ?? "") (\(method.title)).")
            }
            press = String(localized: "Merge")
        }
        let button = alert.addButton(withTitle: press)
        // Neither is taken back: Return does not press it.
        button.keyEquivalent = ""
        button.hasDestructiveAction = confirmation == .close
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
        asked = confirmation
        closeAlert = { [weak self, weak window] in
            self?.asked = nil
            self?.closeAlert = {}
            if alert.window.sheetParent != nil { window?.endSheet(alert.window, returnCode: .abort) }
        }
        alert.beginSheetModal(for: window) { [weak self] response in
            // Closed by the page, not answered.
            guard let self, asked == confirmation else { return }
            asked = nil
            closeAlert = {}
            // Of the pull request it was asked about, and no other.
            if response == .alertFirstButtonReturn, model.opened === opened { model.confirm(confirmation) } else { model.confirming = nil }
        }
    }
}

/// What came of something done, over the foot of the page.
private final class NoticeCard: NSView {
    var dismiss: () -> Void = {}
    private let face = PaintedView(.windowBackgroundColor)
    private let icon = NSImageView()
    private let label = NSTextField(wrappingLabelWithString: "")
    private lazy var close = GlyphButton("xmark", size: 10, side: 22, label: String(localized: "Close")) { [weak self] in self?.dismiss() }

    init() {
        super.init(frame: .zero)
        isHidden = true
        wantsLayer = true
        shadow = { let shadow = NSShadow(); shadow.shadowBlurRadius = 12; shadow.shadowOffset = NSSize(width: 0, height: -3); shadow.shadowColor = .black.withAlphaComponent(0.2); return shadow }()
        face.radius = 10
        face.border = Theme.palette.border.nsColor
        face.fill(self)
        label.font = .systemFont(ofSize: 12)
        label.isSelectable = true
        [icon, label, close].forEach(addSubview)
        setAccessibilityIdentifier("pull-requests-notice")
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }

    func show(_ notice: PullRequestsViewModel.Notice?) {
        isHidden = notice == nil
        guard let notice else { return }
        icon.image = NSImage(systemSymbolName: notice.failed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill", accessibilityDescription: nil)
        icon.contentTintColor = notice.failed ? Theme.palette.danger.nsColor : Theme.palette.success.nsColor
        let text = NSMutableAttributedString(string: notice.title, attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.labelColor])
        if let detail = notice.detail { text.append(NSAttributedString(string: "\n" + detail, attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: Theme.palette.ink3.nsColor])) }
        label.attributedStringValue = text
        needsLayout = true
        NSAccessibility.post(element: label, notification: .announcementRequested, userInfo: [.announcement: text.string, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }
    func size(in width: CGFloat) -> NSSize {
        guard !isHidden else { return .zero }
        let words = label.cell!.cellSize(forBounds: NSRect(x: 0, y: 0, width: max(80, min(width, 420) - 76), height: .greatestFiniteMagnitude))
        return NSSize(width: ceil(words.width) + 76, height: ceil(words.height) + 20)
    }
    override func layout() {
        super.layout()
        icon.frame = NSRect(x: 12, y: 10, width: 16, height: 16)
        label.frame = NSRect(x: 36, y: 10, width: max(0, bounds.width - 76), height: max(0, bounds.height - 20))
        close.frame = NSRect(x: bounds.width - 30, y: 7, width: 22, height: 22)
    }
}
