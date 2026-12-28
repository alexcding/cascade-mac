import AppKit

// Placeholder screens for sidebar selections whose workspace is not active yet. They read
// live state from the root model so titles stay current; their title is in the toolbar (`Destination.windowToolbar`).

/// Lines from the page's top left.
class PlaceholderController: NSViewController {
    let column = ColumnStack(spacing: 16, insets: NSEdgeInsets(top: 28, left: 28, bottom: 28, right: 28))
    init() { super.init(nibName: nil, bundle: nil) }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func loadView() {
        view = NSView()
        view.addSubview(column)
        NSLayoutConstraint.activate([column.leadingAnchor.constraint(equalTo: view.leadingAnchor), column.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                                     column.topAnchor.constraint(equalTo: view.topAnchor)])
    }
    func say(_ text: String) { column.add(NSTextField.note(text, color: .secondaryLabelColor)) }
    func offer(_ title: String, press: @escaping () -> Void) {
        let button = PressButton(title, press: press)
        button.image = .glyph("terminal", size: 12)
        button.imagePosition = .imageLeading
        button.bezelColor = .controlAccentColor
        column.add(button, wide: false)
    }
}

/// A line saying why there is nothing here.
final class MessageController: PlaceholderController {
    private let message: String
    init(_ message: String) { self.message = message; super.init() }
    override func loadView() { super.loadView(); say(message) }
}

final class RootTerminalPlaceholderController: PlaceholderController {
    private let model: RootViewModel
    init(model: RootViewModel) { self.model = model; super.init() }
    override func loadView() {
        super.loadView()
        say(String(localized: "Open an interactive shell."))
        offer(String(localized: "Open native terminal")) { [model] in model.openTerminal() }
    }
}

final class RootSessionPlaceholderController: PlaceholderController {
    private let id: String
    private let model: RootViewModel
    private var shown: [String]?
    private var observing: Observing?
    init(id: String, model: RootViewModel) { self.id = id; self.model = model; super.init() }
    isolated deinit { observing?.end() }
    override func loadView() {
        super.loadView()
        observing = Observing { [weak self] in self?.update() }
    }
    private func update() {
        let session = model.session(id), next = session.map { [$0.title, $0.worktree, $0.branch] } ?? []
        guard shown != next else { return }
        shown = next
        column.removeAll()
        guard let session else { return say(String(localized: "Session is not available.")) }
        column.add(NSTextField.note(session.title, font: .preferredFont(forTextStyle: .headline), selectable: true))
        for (name, value) in [(String(localized: "Worktree"), session.worktree), (String(localized: "Branch"), session.branch)] {
            let words = NSTextField.line(value, color: .secondaryLabelColor, cut: .byTruncatingMiddle)
            words.isSelectable = true
            column.add(NSStackView.bar([NSTextField.line(name)], [words]))
        }
        offer(String(localized: "Open Terminal")) { [model] in model.openTerminal() }
    }
}
