import AppKit
import WebKit

/// Where a pane's web views are drawn; they are their pages' (`BrowserPage`). Every loaded page of a panel stays in the
/// window, and switching tabs only changes which one is hidden. A web view that leaves the window drops its painted
/// layers and comes back blank until the page draws again, which is a flash on every tab switch.
final class BrowserSurfaceHost: NSView {
    /// While no page is shown: those that sleep or are closed go, and the others stay as they are, one in full screen too.
    func keep(_ webViews: [WKWebView]) {
        for case let stale as WKWebView in subviews where !webViews.contains(stale) { stale.removeFromSuperview() }
    }
    func show(_ active: WKWebView?, among webViews: [WKWebView]) {
        for stale in subviews where !webViews.contains(where: { $0 === stale }) { stale.removeFromSuperview() }
        // Only a view nobody holds, or one a previous host of this panel left behind: WebKit moves
        // a page into its own window for element fullscreen, and it must be left there.
        for view in webViews where view.superview == nil || (view.superview !== self && view.superview is BrowserSurfaceHost) {
            view.frame = bounds
            view.autoresizingMask = [.width, .height]
            addSubview(view)
        }
        let focused = window?.firstResponder as? NSView
        let handsOn = webViews.contains { view in view !== active && focused?.isDescendant(of: view) == true }
        for view in webViews { view.isHidden = view !== active }
        // Hiding a view does not take the keyboard from it: hand it on, or keys reach a page
        // nobody can see.
        if handsOn { window?.makeFirstResponder(active) }
    }
}

/// The pane's web tabs: the find bar, an error and the downloads over the selected page, or what a tab with no page
/// loaded shows. Navigation and the address are in the row above it.
@MainActor final class BrowserPaneController: NSViewController {
    private let context: WorkspaceContext
    private let workspace: SessionWorkspaceViewModel
    private let rows = NSStackView()
    private let find: BrowserFindBar
    private let failure: BrowserErrorRow
    private let surfaces = BrowserSurfaceHost()
    private let area = NSView()
    private var downloads: [BrowserDownloadRow] = []
    private var pageID: String?
    private var observing: Observing?

    /// What stands in for the page: a new one's favorites and history, or word that it is not loaded.
    private enum Stand: Equatable { case empty, web(String), unloaded }
    private var stand: Stand?
    private var standView: NSView?

    init(context: WorkspaceContext, workspace: SessionWorkspaceViewModel) {
        self.context = context
        self.workspace = workspace
        find = BrowserFindBar(context: context)
        failure = BrowserErrorRow { [weak context] in context?.activePage?.controls.retry() }
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        view = NSView()
        rows.orientation = .vertical
        rows.spacing = 0
        rows.alignment = .leading
        surfaces.fill(area)
        for part in [area, rows] {
            part.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(part)
        }
        // A pane not yet sized has room for neither.
        let foot = area.bottomAnchor.constraint(equalTo: view.bottomAnchor), empty = rows.heightAnchor.constraint(equalToConstant: 0)
        foot.priority = .defaultHigh
        empty.priority = .init(1)
        NSLayoutConstraint.activate([
            rows.topAnchor.constraint(equalTo: view.topAnchor), rows.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            rows.widthAnchor.constraint(equalTo: view.widthAnchor), empty,
            area.topAnchor.constraint(equalTo: rows.bottomAnchor), area.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            area.widthAnchor.constraint(equalTo: view.widthAnchor), foot,
        ])
        add(find)
        add(failure)
        observing = Observing { [weak self] in self?.update() }
    }

    private func add(_ row: NSView) {
        rows.addArrangedSubview(row)
        let width = row.widthAnchor.constraint(equalTo: rows.widthAnchor)
        width.priority = .required - 1
        width.isActive = true
    }

    private func update() {
        guard let page = context.activePage else {
            // Kept hidden while another tab is shown: a page that goes to sleep or is closed meanwhile goes from here too.
            return surfaces.keep(context.pages.compactMap { $0.remoteViewport == nil ? $0.webView : nil })
        }
        let controls = page.controls
        if pageID != page.id {
            pageID = page.id
            // Not from inside this update, which reads the address.
            DispatchQueue.main.async { controls.synchronizeAddress() }
        }
        find.update(controls)
        failure.message = controls.error
        if downloads.map(\.download.id) != page.downloads.map(\.id) {
            downloads.forEach { $0.removeFromSuperview() }
            downloads = page.downloads.map { download in BrowserDownloadRow(download) { [weak page] in page?.dismiss(download) } }
            downloads.forEach(add)
        }
        surfaces.show(controls.isBlank || page.remoteViewport != nil ? nil : page.webView,
                      among: context.pages.compactMap { $0.remoteViewport == nil ? $0.webView : nil })
        surfaces.setAccessibilityHidden(page.dialogs.request != nil)
        // A blank page has the favorites and this session's history until it loads one.
        let next: Stand? = page === context.emptyPage ? .empty : controls.isBlank ? .web(page.id) : page.webView == nil ? .unloaded : nil
        guard next != stand else { return }
        stand = next
        standView?.removeFromSuperview()
        standView = switch next {
        case .empty: PaneNote.web { [context] in context.workspaceViewModel?.addTab(.web) }
        case .web: BrowserWebStart(context: context, controls: controls)
        case .unloaded: UnloadedPageNote()
        case nil: nil
        }
        standView?.fill(area)
    }

    override func cancelOperation(_ sender: Any?) {
        if context.findVisible { find.close() } else { nextResponder?.tryToPerform(#selector(cancelOperation), with: sender) }
    }

    isolated deinit { observing?.end() }
}

/// Find in page: the field takes the keyboard as it is asked for.
private final class BrowserFindBar: NSStackView, NSTextFieldDelegate {
    private let context: WorkspaceContext
    private weak var controls: BrowserControlsViewModel?
    private let field = NSTextField()
    private let missing = NSTextField(labelWithString: String(localized: "No match"))
    private var asked: Bool?

    init(context: WorkspaceContext) {
        self.context = context
        super.init(frame: .zero)
        edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        field.placeholderString = String(localized: "Find in page")
        field.setAccessibilityLabel(String(localized: "Find in page"))
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = self
        let capsule = PaintedView(Theme.palette.surfaceHover.nsColor)
        capsule.radius = Theme.Size.largeControl / 2
        capsule.border = Theme.palette.border.nsColor
        field.translatesAutoresizingMaskIntoConstraints = false
        capsule.addSubview(field)
        missing.font = .preferredFont(forTextStyle: .caption1)
        missing.textColor = .secondaryLabelColor
        [capsule, missing].forEach(addArrangedSubview)
        for (title, symbol, press) in [
            (String(localized: "Previous Match"), "chevron.up", { [weak self] in self?.search(backwards: true) }),
            (String(localized: "Next Match"), "chevron.down", { [weak self] in self?.search() }),
            (String(localized: "Close Find"), "xmark", { [weak self] in self?.close() }),
        ] as [(String, String, () -> Void)] {
            addArrangedSubview(BarCluster([BarButton(title, symbol: symbol, press: press)], height: BarButton.side, inset: 0))
        }
        capsule.setContentHuggingPriority(.init(1), for: .horizontal)
        NSLayoutConstraint.activate([
            // A stack holds the insets across its direction only loosely: the rows set their own height.
            heightAnchor.constraint(equalToConstant: Theme.Size.largeControl + 16).belowRequired,
            capsule.heightAnchor.constraint(equalToConstant: Theme.Size.largeControl),
            field.leadingAnchor.constraint(equalTo: capsule.leadingAnchor, constant: 12),
            field.centerYAnchor.constraint(equalTo: capsule.centerYAnchor),
            field.trailingAnchor.constraint(equalTo: capsule.trailingAnchor, constant: -12),
        ])
    }
    @available(*, unavailable) required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(_ controls: BrowserControlsViewModel) {
        self.controls = controls
        let shown = context.findVisible
        isHidden = !shown
        missing.isHidden = controls.found != false
        if field.stringValue != context.findText { field.stringValue = context.findText }
        if shown, asked == false { window?.makeFirstResponder(field) }
        asked = shown
    }

    func close() {
        // Hidden, it would keep the keyboard.
        if field.currentEditor() != nil { window?.makeFirstResponder(context.activePage?.webView) }
        context.findVisible = false
    }

    private func search(backwards: Bool = false) { controls?.find(context.findText, backwards: backwards) }
    func controlTextDidChange(_ notification: Notification) { context.findText = field.stringValue }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        switch command {
        case #selector(insertNewline): search(); return true
        case #selector(cancelOperation): close(); return true
        default: return false
        }
    }
}

private final class BrowserErrorRow: NSStackView {
    private let label = NSTextField(wrappingLabelWithString: "")
    var message: String? {
        didSet {
            isHidden = message == nil
            label.stringValue = message ?? ""
        }
    }

    init(retry: @escaping () -> Void) {
        super.init(frame: .zero)
        edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        isHidden = true
        label.font = .preferredFont(forTextStyle: .callout)
        label.textColor = .systemOrange
        label.isSelectable = false
        label.setContentHuggingPriority(.init(1), for: .horizontal)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addArrangedSubview(label)
        addArrangedSubview(PressButton(String(localized: "Retry"), press: retry))
        heightAnchor.constraint(greaterThanOrEqualToConstant: 44).belowRequired.isActive = true
        heightAnchor.constraint(greaterThanOrEqualTo: label.heightAnchor, constant: 20).belowRequired.isActive = true
    }
    @available(*, unavailable) required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// One saved file under the address: a bar while it transfers, then where it went.
private final class BrowserDownloadRow: NSStackView {
    let download: BrowserDownload
    private let icon = NSImageView()
    private let name = NSTextField(labelWithString: "")
    private let failure = NSTextField(labelWithString: "")
    private let progress = NSProgressIndicator()
    private let reveal: PressButton
    private let dismiss: GlyphButton
    private var observing: Observing?

    init(_ download: BrowserDownload, dismiss press: @escaping () -> Void) {
        self.download = download
        reveal = PressButton(String(localized: "Show in Finder")) { download.reveal() }
        dismiss = GlyphButton("xmark", size: 13, weight: .regular, side: 20, label: String(localized: "Dismiss"), press: press)
        super.init(frame: .zero)
        spacing = 8
        edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        name.font = .preferredFont(forTextStyle: .callout)
        name.lineBreakMode = .byTruncatingMiddle
        failure.font = .preferredFont(forTextStyle: .caption1)
        failure.textColor = Theme.palette.danger.nsColor
        failure.lineBreakMode = .byTruncatingTail
        progress.isIndeterminate = false
        progress.maxValue = 1
        let width = progress.widthAnchor.constraint(equalToConstant: 160)
        width.priority = .defaultLow
        width.isActive = true
        dismiss.contentTintColor = Theme.palette.textSecondary.nsColor
        [name, failure].forEach { $0.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        [icon, name, failure, progress].forEach { addView($0, in: .leading) }
        [reveal, dismiss].forEach { addView($0, in: .trailing) }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("browser-download")
        heightAnchor.constraint(equalToConstant: 36).belowRequired.isActive = true
        observing = Observing { [weak self] in self?.update() }
    }
    @available(*, unavailable) required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func update() {
        let error = download.error
        icon.image = NSImage(systemSymbolName: error != nil ? "exclamationmark.circle" : download.finished ? "checkmark.circle" : "arrow.down.circle",
                             accessibilityDescription: nil)
        icon.contentTintColor = (error != nil ? Theme.palette.danger : Theme.palette.textSecondary).nsColor
        name.stringValue = download.filename
        failure.stringValue = error ?? ""
        failure.isHidden = error == nil
        progress.isHidden = !download.running
        progress.doubleValue = download.fraction
        reveal.isHidden = !download.finished
        let title = download.running ? String(localized: "Cancel Download") : String(localized: "Dismiss")
        dismiss.toolTip = title
        dismiss.describe(title)
    }

    isolated deinit { observing?.end() }
}

private final class UnloadedPageNote: PaneNote {
    init() {
        super.init(symbol: "globe", title: String(localized: "Page not loaded"), hint: String(localized: "Select this tab to reload it."))
    }
}

/// A line or two in the middle of the pane, for a place with nothing in it.
class PaneNote: PaintedView {
    /// What can be done about it, on a quiet button under the words.
    struct Step { let title: String, identifier: String, press: () -> Void }

    init(symbol: String? = nil, title: String, hint: String, step: Step? = nil) {
        super.init(.windowBackgroundColor)
        let name = NSTextField(wrappingLabelWithString: title), detail = NSTextField(wrappingLabelWithString: hint)
        name.font = .systemFont(ofSize: 15, weight: .semibold)
        name.textColor = .labelColor
        detail.font = .systemFont(ofSize: 13)
        detail.textColor = .secondaryLabelColor
        detail.isHidden = hint.isEmpty
        let stack = NSStackView(views: [name, detail])
        for label in [name, detail] { label.alignment = .center; label.isSelectable = false }
        stack.orientation = .vertical
        stack.spacing = 5
        if let symbol {
            let icon = NSImageView()
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            icon.symbolConfiguration = .init(pointSize: 26, weight: .regular)
            icon.contentTintColor = .secondaryLabelColor
            icon.setAccessibilityElement(false)
            stack.insertArrangedSubview(icon, at: 0)
            stack.setCustomSpacing(14, after: icon)
        }
        if let step {
            let button = CapsuleButton(step.title, identifier: step.identifier)
            button.outlined = true
            button.press = step.press
            stack.setCustomSpacing(16, after: detail)
            stack.addArrangedSubview(button)
        }
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        let width = stack.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -48)
        width.priority = .required - 1
        NSLayoutConstraint.activate([stack.centerXAnchor.constraint(equalTo: centerXAnchor), stack.centerYAnchor.constraint(equalTo: centerYAnchor),
                                     stack.widthAnchor.constraint(lessThanOrEqualToConstant: 280), width])
    }
}

extension PaneNote {
    /// A Terminal with no shell yet: where one opens, and a button that opens it.
    static func terminal(_ hint: String, open: @escaping () -> Void) -> PaneNote {
        PaneNote(symbol: PaneKind.terminal.symbol, title: String(localized: "No terminal open"), hint: hint,
                 step: .init(title: String(localized: "New Terminal"), identifier: "new-terminal", press: open))
    }
    /// Web pages with none open, and a button that opens a tab to type an address in.
    static func web(open: @escaping () -> Void) -> PaneNote {
        PaneNote(symbol: PaneKind.web.symbol, title: String(localized: "No page open"), hint: String(localized: "Open one to see it here."),
                 step: .init(title: String(localized: "New Tab"), identifier: "new-web-page", press: open))
    }
    /// A Simulator with no device yet, and a button that shows them to choose from.
    static func simulator(choose: @escaping () -> Void) -> PaneNote {
        PaneNote(symbol: PaneKind.simulator.symbol, title: String(localized: "No simulator open"), hint: String(localized: "Choose one to see it here."),
                 step: .init(title: String(localized: "Choose Simulator"), identifier: "choose-simulator", press: choose))
    }
}

extension NSLayoutConstraint {
    /// Given up, rather than broken aloud, while the view it is in has no size yet.
    var belowRequired: NSLayoutConstraint {
        priority = .required - 1
        return self
    }
}
