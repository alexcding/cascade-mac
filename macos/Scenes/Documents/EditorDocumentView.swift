import AppKit

/// The file itself, with what went wrong over it. Its Save and status sit in the row above it (`FileBrowserController`).
final class EditorPane: NSView {
    private let model: EditorDocumentViewModel
    private let problem = NSTextField.note(font: .preferredFont(forTextStyle: .callout), color: .systemOrange)
    private lazy var retry = PressButton(String(localized: "Retry")) { [model] in model.retry() }
    private let rule = PaintedView(.separatorColor)
    private weak var editor: NSView?
    private var observing: Observing?

    init(model: EditorDocumentViewModel) {
        self.model = model
        super.init(frame: .zero)
        [problem, retry, rule].forEach(addSubview)
        observing = Observing { [weak self] in self?.update() }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }

    private func update() {
        problem.stringValue = model.error ?? ""
        problem.isHidden = model.error == nil
        rule.isHidden = problem.isHidden
        retry.isHidden = problem.isHidden || model.loaded || model.loading
        if model.editorView !== editor {
            // It may be in a new pane of this document's already.
            if editor?.superview === self { editor?.removeFromSuperview() }
            editor = model.editorView
            editor.map(addSubview)
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        var top: CGFloat = 0
        if !problem.isHidden {
            let button = retry.isHidden ? .zero : retry.fittingSize, room = max(40, bounds.width - 24 - button.width)
            problem.preferredMaxLayoutWidth = room
            let size = problem.fittingSize, tall = max(ceil(size.height), button.height), whole = min(ceil(size.width), room) + 8 + button.width
            problem.frame = NSRect(x: max(8, (bounds.width - whole) / 2), y: 8 + (tall - ceil(size.height)) / 2, width: min(ceil(size.width), room), height: ceil(size.height))
            retry.frame = NSRect(x: problem.frame.maxX + 8, y: 8 + (tall - button.height) / 2, width: button.width, height: button.height)
            rule.frame = NSRect(x: 0, y: tall + 16, width: bounds.width, height: Theme.Size.hairline)
            top = rule.frame.maxY
        }
        guard let editor, editor.superview === self else { return }
        editor.frame = NSRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - top))
    }

    isolated deinit { observing?.end() }
}
